"""Contract tests for the optional native unused-code audit (no network/Xcode)."""

from pathlib import Path
import unittest
from unittest.mock import patch

import scan_unused as audit
import dev_simulator as native


class ScanUnusedTests(unittest.TestCase):
    def test_builds_test_configuration_without_running_or_launching(self):
        for _, destination in audit.VARIANTS:
            command = audit.build_command(destination, Path("/audit/derived"), False)
            self.assertEqual(command[-1], "build-for-testing")
            self.assertIn("CalCo-E2E", command)
            self.assertIn("Test", command)
            self.assertIn(destination, command)
            self.assertIn(native.LOCKFILE_FLAG, command)
            self.assertIn("COMPILER_INDEX_STORE_ENABLE=YES", command)
            self.assertNotIn(native.MACRO_SKIP_FLAG, command)
            self.assertNotIn("test", command)
            self.assertNotIn("simctl", command)

    def test_macro_bypass_requires_audit_and_preserves_locked_resolution(self):
        command = audit.build_command("generic/platform=iOS Simulator", Path("/audit"), True)
        self.assertIn(native.MACRO_SKIP_FLAG, command)
        self.assertIn(native.LOCKFILE_FLAG, command)

    def test_scan_merges_both_platforms_without_excluding_tests(self):
        command = audit.scan_command(Path("/tool/outskirts"), Path("/audit/results.json"))
        for label, _ in audit.VARIANTS:
            self.assertIn(str(audit.OUTPUT / label), command)
        self.assertNotIn("--exclude-tests", command)
        self.assertNotIn("--strict", command)
        self.assertNotIn("fix", command)

    def test_refuses_unverified_archive_before_creating_tool_directory(self):
        with (
            patch.object(Path, "exists", return_value=False),
            patch.object(audit.sys, "platform", "darwin"),
            patch.object(audit.platform, "machine", return_value="arm64"),
            patch.object(audit.subprocess, "check_output", return_value=b"wrong archive"),
            patch.object(Path, "mkdir") as mkdir,
        ):
            with self.assertRaisesRegex(RuntimeError, "checksum mismatch"):
                audit.install_tool()
            mkdir.assert_not_called()

    def test_readable_report_preserves_categories_and_escapes_markdown(self):
        report = audit.markdown_report([{
            "location": "Lib/Thing.swift:2:1",
            "kind": "function.free",
            "name": "a|b",
            "hints": ["unused"],
        }])
        self.assertIn("## unused (1)", report)
        self.assertIn("Lib/Thing.swift:2:1", report)
        self.assertIn("a\\|b", report)
        self.assertIn("not confirmed defects", report)


if __name__ == "__main__":
    unittest.main()
