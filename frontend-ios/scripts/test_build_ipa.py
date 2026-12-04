"""Contract tests for the signed device IPA builder (no Xcode required).

Run with: python3 -m unittest discover -s frontend-ios/scripts -p 'test_*.py'
"""

from __future__ import annotations

import contextlib
import io
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import build_ipa as ipa
import dev_simulator as native


class ArchiveCommandTests(unittest.TestCase):
    def test_archive_uses_automatic_signing_and_fixed_team(self):
        command = ipa.archive_command(False)
        self.assertEqual(command[-1], "archive")
        self.assertIn("generic/platform=iOS", command)
        self.assertIn("Release", command)
        self.assertIn("-allowProvisioningUpdates", command)
        self.assertIn("CODE_SIGN_STYLE=Automatic", command)
        self.assertIn(f"DEVELOPMENT_TEAM={ipa.TEAM}", command)
        self.assertNotIn("CODE_SIGNING_ALLOWED=NO", command)

    def test_macro_flags_are_paired_and_ordered(self):
        plain = ipa.archive_command(False)
        audited = ipa.archive_command(True)
        for command in (plain, audited):
            self.assertEqual(
                native.MACRO_SKIP_FLAG in command,
                native.LOCKFILE_FLAG in command,
            )
        self.assertNotIn(native.LOCKFILE_FLAG, plain)
        self.assertLess(
            audited.index(native.LOCKFILE_FLAG),
            audited.index(native.MACRO_SKIP_FLAG),
        )

    def test_build_commands_archive_then_export(self):
        commands = ipa.build_commands(False)
        self.assertEqual(len(commands), 2)
        self.assertEqual(commands[0][-1], "archive")
        self.assertEqual(commands[1][1], "-exportArchive")


class ExportOptionsTests(unittest.TestCase):
    def test_signed_export_options_include_method_and_fixed_team(self):
        options = ipa.export_options("release-testing")
        self.assertEqual(options["method"], "release-testing")
        self.assertEqual(options["signingStyle"], "automatic")
        self.assertEqual(options["teamID"], ipa.TEAM)

    def test_export_command_uses_archive_and_options(self):
        command = ipa.export_command(Path("/tmp/ExportOptions.plist"))
        self.assertEqual(command[1], "-exportArchive")
        self.assertIn(str(ipa.ARCHIVE), command)
        self.assertIn(str(ipa.EXPORT_DIR), command)
        self.assertIn("/tmp/ExportOptions.plist", command)
        self.assertIn("-allowProvisioningUpdates", command)


class OutputTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.paths = {
            "OUTPUT_DIR": root / "ipa",
            "DERIVED_DATA": root / "ipa" / "DerivedData",
            "ARCHIVE": root / "ipa" / "CalCo.xcarchive",
            "EXPORT_DIR": root / "ipa" / "export",
            "EXPORT_OPTIONS": root / "ipa" / "ExportOptions.plist",
            "IPA": root / "ipa" / "CalCo.ipa",
        }
        self.patch = mock.patch.multiple(ipa, **self.paths)
        self.patch.start()
        self.addCleanup(self.patch.stop)

    def test_prepare_output_removes_stale_artifacts_and_writes_options(self):
        output_dir = self.paths["OUTPUT_DIR"]
        output_dir.mkdir(parents=True)
        for stale in ("ARCHIVE", "EXPORT_DIR"):
            self.paths[stale].mkdir(parents=True)
        self.paths["IPA"].write_text("old", encoding="utf-8")

        ipa.prepare_output(ipa.DEFAULT_EXPORT_METHOD)

        for stale in ("ARCHIVE", "EXPORT_DIR", "IPA"):
            self.assertFalse(self.paths[stale].exists())
        written = self.paths["EXPORT_OPTIONS"].read_bytes()
        self.assertIn(ipa.TEAM.encode(), written)
        self.assertIn(ipa.DEFAULT_EXPORT_METHOD.encode(), written)

    def test_finalize_signed_export_moves_and_cleans_export_dir(self):
        export = self.paths["EXPORT_DIR"]
        export.mkdir(parents=True)
        (export / "CalCo.ipa").write_bytes(b"ipa")
        (export / "Packaging.log").write_text("log", encoding="utf-8")

        ipa.finalize_signed_export()

        self.assertEqual(self.paths["IPA"].read_bytes(), b"ipa")
        self.assertFalse(export.exists())

    def test_missing_signed_export_is_an_error(self):
        self.paths["EXPORT_DIR"].mkdir(parents=True)
        with self.assertRaises(ipa.BuildError):
            ipa.finalize_signed_export()

    def test_missing_ipa_is_an_error(self):
        with (
            contextlib.redirect_stdout(io.StringIO()),
            self.assertRaises(ipa.BuildError),
        ):
            ipa.verify_ipa()


class MainDryRunTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.dev_dir = root / "Developer"
        self.dev_dir.mkdir()
        self.paths = {
            "OUTPUT_DIR": root / "ipa",
            "DERIVED_DATA": root / "ipa" / "DerivedData",
            "ARCHIVE": root / "ipa" / "CalCo.xcarchive",
            "EXPORT_DIR": root / "ipa" / "export",
            "EXPORT_OPTIONS": root / "ipa" / "ExportOptions.plist",
            "IPA": root / "ipa" / "CalCo.ipa",
        }
        self.path_patch = mock.patch.multiple(ipa, **self.paths)
        self.path_patch.start()
        self.addCleanup(self.path_patch.stop)
        self.env_patch = mock.patch.dict(os.environ, {
            native.DEVELOPER_DIR_ENV: str(self.dev_dir),
            ipa.DRY_RUN_ENV: "1",
        })
        self.env_patch.start()
        self.addCleanup(self.env_patch.stop)
        self.audit_patch = mock.patch.object(
            native, "audited_pins_match", return_value=True
        )
        self.audit_patch.start()
        self.addCleanup(self.audit_patch.stop)

    def run_main(self, args: list[str]) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with (
            mock.patch.object(
                native.subprocess, "run", side_effect=AssertionError("ran!")
            ),
            contextlib.redirect_stdout(out),
            contextlib.redirect_stderr(err),
        ):
            code = ipa.main(args)
        return code, out.getvalue(), err.getvalue()

    def test_dry_run_prints_only_signed_commands_without_output(self):
        code, out, err = self.run_main([])
        self.assertEqual(code, 0, err)
        self.assertIn("[dry-run] /usr/bin/xcodebuild", out)
        self.assertIn("archive", out)
        self.assertIn(f"DEVELOPMENT_TEAM={ipa.TEAM}", out)
        self.assertIn("-exportArchive", out)
        self.assertNotIn("CODE_SIGNING_ALLOWED=NO", out)
        self.assertIn(str(self.paths["IPA"]), out)
        self.assertIn("-skipMacroValidation", out)
        self.assertFalse(self.paths["OUTPUT_DIR"].exists())

    def test_export_method_override_is_used(self):
        code, out, err = self.run_main(
            ["--export-method", "release-testing"]
        )
        self.assertEqual(code, 0, err)
        self.assertIn("export method release-testing", out)
        self.assertNotIn("CODE_SIGNING_ALLOWED=NO", out)

    def test_unaudited_pins_leave_macro_validation_enabled(self):
        with mock.patch.object(native, "audited_pins_match", return_value=False):
            code, out, err = self.run_main([])
        self.assertEqual(code, 0, err)
        self.assertIn("left enabled", out)
        self.assertNotIn("-skipMacroValidation", out)

    def test_missing_developer_dir_is_actionable(self):
        missing = Path(self.tmp.name) / "MissingXcode"
        with mock.patch.dict(
            os.environ, {native.DEVELOPER_DIR_ENV: str(missing)}
        ):
            code, out, err = self.run_main([])
        self.assertEqual(code, 2)
        self.assertIn(str(missing), err)
        self.assertIn(native.DEVELOPER_DIR_ENV, err)
        self.assertNotIn("[dry-run]", out)


if __name__ == "__main__":
    unittest.main()
