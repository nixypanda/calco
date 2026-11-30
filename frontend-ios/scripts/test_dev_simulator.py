"""Focused tests for device resolution and error paths.

These never boot, install, launch, or erase a simulator: they feed a saved
simctl JSON payload to the resolver and exercise dry-run command planning.
Run with: python3 -m unittest discover -s frontend-ios/scripts -p 'test_*.py'
"""

from __future__ import annotations

import contextlib
import io
import json
import os
import tempfile
import unittest
from unittest import mock

import dev_simulator as dv

IOS_RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
WATCH_RUNTIME = "com.apple.CoreSimulator.SimRuntime.watchOS-26-5"


def device(name: str, udid: str, state: str = "Shutdown", runtime: str = IOS_RUNTIME) -> dict:
    return {"name": name, "udid": udid, "state": state, "runtime": runtime}


def payload(devices: list[dict]) -> dict:
    return {"devices": {IOS_RUNTIME: devices, WATCH_RUNTIME: [
        device("iPhone 13 mini", "WATCH-UDID", runtime=WATCH_RUNTIME),
    ]}}


class LabelValidationTests(unittest.TestCase):
    def test_exact_names_no_fallback(self):
        self.assertEqual(dv.validate_target_and_label("ios", "mini"), "iPhone 13 mini")
        self.assertEqual(dv.validate_target_and_label("ios", "18-pro"), "iPhone 18 Pro")
        self.assertNotEqual(
            dv.validate_target_and_label("ios", "18-pro"), "iPhone 17 Pro"
        )
        self.assertEqual(dv.validate_target_and_label("ios", "duo"), "iPhone Duo")
        self.assertEqual(
            dv.validate_target_and_label("ipados", "mini"), "iPad mini (A17 Pro)"
        )
        self.assertEqual(
            dv.validate_target_and_label("ipados", "air"), "iPad Air 11-inch (M4)"
        )

    def test_unknown_labels_are_rejected_with_usage(self):
        for target, label in (("ios", "bogus"), ("ipados", "17-pro"), ("ios", "")):
            with self.subTest(target=target, label=label):
                with self.assertRaises(dv.UsageError) as ctx:
                    dv.validate_target_and_label(target, label)
                message = str(ctx.exception)
                self.assertIn("Usage:", message)
                self.assertIn("labels:", message)

    def test_macos_takes_no_label(self):
        self.assertIsNone(dv.validate_target_and_label("macos", None))
        with self.assertRaises(dv.UsageError) as ctx:
            dv.validate_target_and_label("macos", "mini")
        self.assertIn("takes no device label", str(ctx.exception))


class DryRunEnvParsingTests(unittest.TestCase):
    """Only explicit true values enable dry-run; false/0/unset mean execute.

    These exercise argument parsing only — no main()/run_plan() call, so the
    launcher is never executed even when the flag resolves to False.
    """

    def test_explicit_true_values_enable_dry_run(self):
        for value in ("1", "true", "TRUE", "Yes", "yes", " on "):
            with self.subTest(value=value):
                with mock.patch.dict(os.environ, {dv.DRY_RUN_ENV: value}):
                    self.assertTrue(dv.parse_args(["ios", "mini"]).dry_run)

    def test_false_empty_and_unset_values_mean_execute(self):
        for value in ("0", "false", "FALSE", "no", "off", "", " 0 "):
            with self.subTest(value=value):
                with mock.patch.dict(os.environ, {dv.DRY_RUN_ENV: value}):
                    self.assertFalse(dv.parse_args(["ios", "mini"]).dry_run)
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertFalse(dv.parse_args(["ios", "mini"]).dry_run)

    def test_cli_flag_overrides_false_env(self):
        with mock.patch.dict(os.environ, {dv.DRY_RUN_ENV: "0"}):
            self.assertTrue(dv.parse_args(["--dry-run", "ios", "mini"]).dry_run)


class DeviceResolutionTests(unittest.TestCase):
    def test_ignores_non_ios_runtimes(self):
        data = {"devices": {WATCH_RUNTIME: [
            device("iPhone 13 mini", "WATCH-UDID", runtime=WATCH_RUNTIME),
        ]}}
        with self.assertRaises(dv.UsageError) as ctx:
            dv.resolve_device("ios", "mini", data)
        self.assertIn("No installed simulator", str(ctx.exception))

    def test_prefers_unique_booted_match(self):
        data = payload([
            device("iPad mini (A17 Pro)", "AAA-SHUTDOWN"),
            device("iPad mini (A17 Pro)", "BBB-BOOTED", state="Booted"),
        ])
        found, note = dv.resolve_device("ipados", "mini", data)
        self.assertEqual(found["udid"], "BBB-BOOTED")
        self.assertEqual(note, "")

    def test_duplicate_shutdown_names_are_deterministic(self):
        a = device("iPad mini (A17 Pro)", "AAA-LOWER")
        b = device("iPad mini (A17 Pro)", "ZZZ-HIGHER")
        first, note = dv.resolve_device("ipados", "mini", payload([a, b]))
        second, _ = dv.resolve_device("ipados", "mini", payload([b, a]))
        self.assertEqual(first["udid"], "AAA-LOWER")
        self.assertEqual(second["udid"], first["udid"])
        self.assertIn("AAA-LOWER", note)
        self.assertIn("Pin another", note)

    def test_multiple_booted_matches_require_override(self):
        data = payload([
            device("iPhone 13 mini", "BOOT-1", state="Booted"),
            device("iPhone 13 mini", "BOOT-2", state="Booted"),
        ])
        with self.assertRaises(dv.UsageError) as ctx:
            dv.resolve_device("ios", "mini", data)
        self.assertIn(dv.UDID_ENV, str(ctx.exception))

    def test_udid_override_pins_exact_device(self):
        data = payload([
            device("iPhone 13 mini", "BOOTED", state="Booted"),
            device("iPhone 13 mini", "PINNED"),
        ])
        found, note = dv.resolve_device("ios", "mini", data, udid_override="PINNED")
        self.assertEqual(found["udid"], "PINNED")
        self.assertIn(dv.UDID_ENV, note)

    def test_bad_udid_override_is_an_error(self):
        data = payload([device("iPhone 13 mini", "REAL")])
        with self.assertRaises(dv.UsageError) as ctx:
            dv.resolve_device("ios", "mini", data, udid_override="NOPE")
        self.assertIn("NOPE", str(ctx.exception))

    def test_missing_device_errors_are_actionable(self):
        data = payload([device("iPhone 13 mini", "REAL")])
        with self.assertRaises(dv.UsageError) as ctx:
            dv.resolve_device("ios", "18-pro", data)
        message = str(ctx.exception)
        self.assertIn("iPhone 18 Pro", message)
        self.assertIn("No fallback", message)
        self.assertIn(dv.DEVELOPER_DIR_ENV, message)
        self.assertIn("iPhone 13 mini", message)

        with self.assertRaises(dv.UsageError) as ctx:
            dv.resolve_device("ios", "duo", data)
        message = str(ctx.exception)
        self.assertIn("iPhone Duo", message)
        self.assertIn(dv.DEVELOPER_DIR_ENV, message)

    def test_unavailable_list_filters_by_requested_platform(self):
        mixed = payload([
            device("iPhone 13 mini", "IPH-MINI"),
            device("iPhone 18 Pro", "IPH-PRO"),
            device("iPad mini (A17 Pro)", "IPAD-MINI"),
        ])
        with self.assertRaises(dv.UsageError) as ctx:
            dv.resolve_device("ios", "duo", mixed)
        message = str(ctx.exception)
        self.assertIn("iPhone 13 mini", message)
        self.assertIn("iPhone 18 Pro", message)
        self.assertNotIn("iPad mini", message)

        with self.assertRaises(dv.UsageError) as ctx:
            dv.resolve_device("ipados", "air", mixed)
        message = str(ctx.exception)
        self.assertIn("iPad mini (A17 Pro)", message)
        self.assertNotIn("iPhone 13 mini", message)
        self.assertNotIn("iPhone 18 Pro", message)

    def test_bad_udid_override_list_is_platform_filtered(self):
        mixed = payload([
            device("iPhone 13 mini", "REAL"),
            device("iPad mini (A17 Pro)", "IPAD"),
        ])
        with self.assertRaises(dv.UsageError) as ctx:
            dv.resolve_device("ios", "mini", mixed, udid_override="NOPE")
        message = str(ctx.exception)
        self.assertIn("iPhone 13 mini", message)
        self.assertNotIn("iPad mini", message)


class EnvironmentIsolationTests(unittest.TestCase):
    def test_apple_env_drops_nix_and_sdk_flags(self):
        hostile = {
            "HOME": "/custom/home",
            "TMPDIR": "/custom/tmp",
            "USER": "tester",
            "SDKROOT": "/nix/store/SDK",
            "NIX_LDFLAGS": "-L/nix/store/lib",
            "NIX_CFLAGS_COMPILE": "-isystem /nix/store/include",
            "LD_DYLD_PATH": "/usr/lib/dyld",
            "CC": "nix-clang",
            "DEVELOPMENT_TEAM": "TEAM123",
            "CALCO_XCODE_DEVELOPER_DIR": "/ignored/by/apple_env",
            "PATH": "/nix/store/clang/bin",
        }
        with mock.patch.dict(os.environ, hostile, clear=False):
            env = dv.apple_env("/wanted/Developer")
        self.assertEqual(env["DEVELOPER_DIR"], "/wanted/Developer")
        self.assertEqual(env["PATH"], dv.APPLE_PATH)
        self.assertEqual(env["HOME"], "/custom/home")
        self.assertEqual(env["TMPDIR"], "/custom/tmp")
        self.assertEqual(env["DEVELOPMENT_TEAM"], "TEAM123")
        for key in ("SDKROOT", "NIX_LDFLAGS", "NIX_CFLAGS_COMPILE", "LD_DYLD_PATH",
                    "CC", "CALCO_XCODE_DEVELOPER_DIR"):
            self.assertNotIn(key, env)

    def test_signing_env_keys_are_matched_by_name(self):
        signing = (
            "CODE_SIGN_IDENTITY",
            "CODE_SIGN_STYLE",
            "OTHER_CODE_SIGN_FLAGS",
            "DEVELOPMENT_TEAM",
            "PROVISIONING_PROFILE_SPECIFIER",
            "PROVISIONING_PROFILE",
            "KEYCHAIN_PATH",
        )
        for key in signing:
            with self.subTest(key=key):
                self.assertTrue(dv.is_signing_env_key(key))
        for key in ("SDKROOT", "NIX_LDFLAGS", "LD_LIBRARY_PATH",
                    "DYLD_INSERT_LIBRARIES", "PATH"):
            with self.subTest(key=key):
                self.assertFalse(dv.is_signing_env_key(key))

    def test_code_sign_style_and_flags_survive_but_nix_flags_do_not(self):
        signing = {
            "CODE_SIGN_IDENTITY": "Apple Development",
            "CODE_SIGN_STYLE": "Manual",
            "OTHER_CODE_SIGN_FLAGS": "--keychain /tmp/k",
            "DEVELOPMENT_TEAM": "TEAM123",
            "PROVISIONING_PROFILE_SPECIFIER": "A Profile",
            "KEYCHAIN_PATH": "/tmp/k",
        }
        hostile = {
            "SDKROOT": "/nix/store/SDK",
            "LD_DYLD_PATH": "/usr/lib/dyld",
            "LD_LIBRARY_PATH": "/nix/store/lib",
            "DYLD_INSERT_LIBRARIES": "/nix/store/lib/x.dylib",
        }
        with mock.patch.dict(os.environ, {**signing, **hostile}, clear=False):
            env = dv.apple_env("/D")
        for key, value in signing.items():
            with self.subTest(key=key):
                self.assertEqual(env[key], value)
        for key in hostile:
            with self.subTest(key=key):
                self.assertNotIn(key, env)


class PlanTests(unittest.TestCase):
    def test_booted_device_is_never_booted_or_shut_down(self):
        commands, _ = dv.simulator_plan(device("iPhone 13 mini", "BOOTED", "Booted"))
        flat = " ".join(" ".join(c) for c in commands)
        self.assertNotIn("simctl boot", flat)
        self.assertNotIn("shutdown", flat)
        self.assertNotIn("erase", flat)
        self.assertIn("simctl install BOOTED", flat)
        self.assertIn("simctl launch BOOTED dev.calco.CalCo", flat)
        self.assertEqual(commands[-1], [
            "/usr/bin/open", "-a",
            "/Applications/Xcode.app/Contents/Applications/DeviceHub.app",
            "devices://device/open?id=BOOTED",
        ])

    def test_shutdown_target_is_booted_then_installed(self):
        commands, _ = dv.simulator_plan(device("iPad mini (A17 Pro)", "IPAD"))
        self.assertEqual(commands[1], ["/usr/bin/xcrun", "simctl", "boot", "IPAD"])

    def test_macos_plan_builds_and_opens(self):
        commands, app = dv.macos_plan()
        self.assertIn("-destination", commands[0])
        self.assertEqual(commands[0][commands[0].index("-destination") + 1],
                         "generic/platform=macOS")
        self.assertEqual(commands[-1], ["/usr/bin/open", app])

    def test_dry_run_executes_nothing(self):
        commands, _ = dv.simulator_plan(device("iPhone 13 mini", "BOOTED", "Booted"))
        out = io.StringIO()
        with mock.patch.object(dv.subprocess, "run", side_effect=AssertionError("ran!")):
            with contextlib.redirect_stdout(out):
                dv.run_plan(commands, "/D", dry_run=True)
        text = out.getvalue()
        self.assertIn("[dry-run] /usr/bin/xcodebuild", text)
        self.assertIn("[dry-run] /usr/bin/xcrun simctl install", text)
        self.assertNotIn("simctl boot", text)

    def test_device_hub_uses_selected_xcode_and_encodes_device_url(self):
        commands, _ = dv.simulator_plan(
            device("iPhone 13 mini", "ID&other=value", "Booted"),
            dev_dir="/Applications/Xcode Beta.app/Contents/Developer",
        )
        self.assertEqual(commands[-1], [
            "/usr/bin/open", "-a",
            "/Applications/Xcode Beta.app/Contents/Applications/DeviceHub.app",
            "devices://device/open?id=ID%26other%3Dvalue",
        ])

    def test_all_command_failures_remain_fatal(self):
        commands, _ = dv.simulator_plan(device("iPhone 13 mini", "BOOTED", "Booted"))
        mac_commands, _ = dv.macos_plan()
        for command in commands + mac_commands:
            with self.subTest(command=command):
                failure = dv.subprocess.CalledProcessError(1, command)
                with mock.patch.object(dv.subprocess, "run", side_effect=failure):
                    with contextlib.redirect_stdout(io.StringIO()):
                        with self.assertRaises(dv.subprocess.CalledProcessError):
                            dv.run_plan([command], "/D", dry_run=False)


class MainDryRunTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.json_path = os.path.join(self.tmp.name, "devices.json")
        with open(self.json_path, "w", encoding="utf-8") as handle:
            json.dump(payload([
                device("iPhone 13 mini", "BOOTED", "Booted"),
                device("iPad mini (A17 Pro)", "IPAD-1"),
                device("iPad mini (A17 Pro)", "IPAD-2"),
            ]), handle)
        self.env_patch = mock.patch.dict(os.environ, {
            dv.DEVELOPER_DIR_ENV: self.tmp.name,
            dv.DRY_RUN_ENV: "1",
            dv.SIMCTL_JSON_ENV: self.json_path,
        })
        self.env_patch.start()
        self.addCleanup(self.env_patch.stop)

    def test_dry_run_resolves_booted_mini_without_side_effects(self):
        out = io.StringIO()
        with mock.patch.object(dv.subprocess, "run", side_effect=AssertionError("ran!")):
            with contextlib.redirect_stdout(out):
                code = dv.main(["ios", "mini"])
        self.assertEqual(code, 0)
        text = out.getvalue()
        self.assertIn("iPhone 13 mini", text)
        self.assertIn("UDID BOOTED", text)
        self.assertIn("[dry-run] /usr/bin/xcrun simctl launch BOOTED", text)
        self.assertIn(
            os.path.normpath(
                os.path.join(self.tmp.name, "..", "Applications", "DeviceHub.app")
            ),
            text,
        )
        self.assertIn("devices://device/open?id=BOOTED", text)
        self.assertNotIn("simctl boot", text)

    def test_unavailable_target_exits_with_message(self):
        err = io.StringIO()
        with mock.patch.object(dv.subprocess, "run", side_effect=AssertionError("ran!")):
            with contextlib.redirect_stderr(err):
                with contextlib.redirect_stdout(io.StringIO()):
                    code = dv.main(["ios", "18-pro"])
        self.assertEqual(code, 2)
        self.assertIn("iPhone 18 Pro", err.getvalue())

    def test_unknown_label_exits_with_message(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            with contextlib.redirect_stdout(io.StringIO()):
                code = dv.main(["ipados", "duo"])
        self.assertEqual(code, 2)
        self.assertIn("Unknown ipados label 'duo'", err.getvalue())

    def test_macos_dry_run(self):
        out = io.StringIO()
        with mock.patch.object(dv.subprocess, "run", side_effect=AssertionError("ran!")):
            with contextlib.redirect_stdout(out):
                code = dv.main(["macos"])
        self.assertEqual(code, 0)
        self.assertIn("[dry-run] /usr/bin/xcodebuild", out.getvalue())
        self.assertIn("[dry-run] /usr/bin/open", out.getvalue())

    def test_signing_secret_is_not_printed(self):
        secret = "SUPER-SECRET-CODE-SIGN-VALUE"
        with mock.patch.dict(os.environ, {"OTHER_CODE_SIGN_FLAGS": secret}):
            out = io.StringIO()
            with mock.patch.object(dv.subprocess, "run", side_effect=AssertionError("ran!")):
                with contextlib.redirect_stdout(out):
                    code = dv.main(["ios", "mini"])
        self.assertEqual(code, 0)
        self.assertNotIn(secret, out.getvalue())


class SimctlJsonInputTests(unittest.TestCase):
    """A bad saved simctl JSON path is a friendly usage error, not a traceback."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.env_patch = mock.patch.dict(os.environ, {
            dv.DEVELOPER_DIR_ENV: self.tmp.name,
            dv.DRY_RUN_ENV: "1",
        })
        self.env_patch.start()
        self.addCleanup(self.env_patch.stop)

    def run_main(self, json_path: str) -> tuple[int, str, str]:
        err, out = io.StringIO(), io.StringIO()
        with mock.patch.object(dv.subprocess, "run", side_effect=AssertionError("ran!")):
            with contextlib.redirect_stderr(err):
                with contextlib.redirect_stdout(out):
                    code = dv.main(["ios", "mini", "--simctl-json", json_path])
        return code, err.getvalue(), out.getvalue()

    def test_missing_json_path_is_a_friendly_error(self):
        missing = os.path.join(self.tmp.name, "does-not-exist.json")
        code, err, out = self.run_main(missing)
        self.assertEqual(code, 2)
        self.assertIn(dv.SIMCTL_JSON_ENV, err)
        self.assertIn("Could not read", err)
        self.assertNotIn("Traceback", err)
        self.assertNotIn("ran!", out)

    def test_malformed_json_is_a_friendly_error(self):
        bad = os.path.join(self.tmp.name, "bad.json")
        with open(bad, "w", encoding="utf-8") as handle:
            handle.write("{not valid json")
        code, err, out = self.run_main(bad)
        self.assertEqual(code, 2)
        self.assertIn(dv.SIMCTL_JSON_ENV, err)
        self.assertIn("Could not read", err)
        self.assertNotIn("Traceback", err)
        self.assertNotIn("ran!", out)


class MacroValidationPinTests(unittest.TestCase):
    """Macro validation is bypassed only for the audited, pinned graph.

    No test here runs a build: these check the flag decision and the dry-run
    plan so the safety gate is verified without touching Xcode's trust store.
    """

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def write_resolution(self, mutate) -> str:
        with open(dv.PACKAGE_RESOLVED, encoding="utf-8") as handle:
            data = json.load(handle)
        mutate(data)
        path = os.path.join(self.tmp.name, "resolved.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(data, handle)
        return path

    def write_resolution_text(self, text: str) -> str:
        path = os.path.join(self.tmp.name, "resolved-raw.json")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        return path

    def canonical_text(self) -> str:
        with open(dv.PACKAGE_RESOLVED, encoding="utf-8") as handle:
            return handle.read()

    def duplicate_version_lockfile(self) -> str:
        text = self.canonical_text().replace(
            '  "pins" : [', '  "version" : 3,\n  "pins" : [', 1
        )
        self.assertNotEqual(text, self.canonical_text())
        return self.write_resolution_text(text)

    def assert_audit_rejects(self, path: str, note: str) -> None:
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertFalse(dv.audited_pins_match(path))
        self.assertIn(note, err.getvalue())
        self.assertIn("left enabled", err.getvalue())

    def test_checked_in_resolution_matches_audited_snapshot(self):
        self.assertTrue(dv.audited_pins_match())

    def test_pre_swift_64_issue_reporting_pin_disables_skip(self):
        def use_old_package(data):
            pin = next(p for p in data["pins"] if p["identity"] == "swift-issue-reporting")
            pin.update(
                identity="xctest-dynamic-overlay",
                location="https://github.com/pointfreeco/xctest-dynamic-overlay",
                state={
                    "version": "1.13.1",
                    "revision": "d9308ad679143c26a30dec52daefe82f54af2b82",
                },
            )

        self.assert_audit_rejects(self.write_resolution(use_old_package), "xctest-dynamic-overlay")

    def test_excessively_nested_json_leaves_macro_validation_enabled(self):
        # Decoder recursion limits differ by Python version.
        with mock.patch.object(dv.json, "load", side_effect=RecursionError):
            self.assert_audit_rejects(
                dv.PACKAGE_RESOLVED, "could not verify audited package pins"
            )

    def test_build_command_flags_are_opt_in_and_not_actions(self):
        plain = dv.build_command("dest")
        audited = dv.build_command("dest", skip_macro_validation=True)
        self.assertNotIn(dv.MACRO_SKIP_FLAG, plain)
        self.assertNotIn(dv.LOCKFILE_FLAG, plain)
        self.assertIn(dv.MACRO_SKIP_FLAG, audited)
        self.assertIn(dv.LOCKFILE_FLAG, audited)
        self.assertLess(audited.index(dv.LOCKFILE_FLAG), audited.index(dv.MACRO_SKIP_FLAG))
        self.assertEqual(audited[-1], "build")
        self.assertNotIn("defaults", " ".join(audited))

    def test_lockfile_flag_always_accompanies_the_bypass(self):
        for skip in (False, True):
            with self.subTest(skip=skip):
                command = dv.build_command("dest", skip_macro_validation=skip)
                self.assertEqual(dv.MACRO_SKIP_FLAG in command, skip)
                self.assertEqual(dv.LOCKFILE_FLAG in command, skip)

    def test_plans_thread_both_flags_only_when_requested(self):
        mini = device("iPhone 13 mini", "BOOTED", "Booted")
        for commands, _ in (
            dv.simulator_plan(mini, True),
            dv.macos_plan(True),
        ):
            self.assertIn(dv.MACRO_SKIP_FLAG, commands[0])
            self.assertIn(dv.LOCKFILE_FLAG, commands[0])
        for commands, _ in (dv.simulator_plan(mini), dv.macos_plan()):
            self.assertNotIn(dv.MACRO_SKIP_FLAG, commands[0])
            self.assertNotIn(dv.LOCKFILE_FLAG, commands[0])

    def test_no_global_trust_commands_are_planned(self):
        commands, _ = dv.simulator_plan(
            device("iPhone 13 mini", "BOOTED", "Booted"), True
        )
        flat = " ".join(" ".join(c) for c in commands).lower()
        self.assertNotIn("defaults", flat)
        self.assertNotIn("macros.json", flat)

    def test_changed_revision_disables_skip(self):
        def bump(data):
            pin = next(p for p in data["pins"] if p["identity"] == "swift-composable-architecture")
            pin["state"]["revision"] = "0" * 40

        path = self.write_resolution(bump)
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertFalse(dv.audited_pins_match(path))
        self.assertIn("swift-composable-architecture", err.getvalue())
        self.assertIn("left enabled", err.getvalue())

    def test_added_unreviewed_pin_disables_skip(self):
        def add(data):
            data["pins"].append({
                "identity": "unreviewed-package",
                "kind": "remoteSourceControl",
                "location": "https://example.invalid/unreviewed",
                "state": {"revision": "1" * 40, "version": "1.0.0"},
            })

        path = self.write_resolution(add)
        with contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertFalse(dv.audited_pins_match(path))
        self.assertIn("unreviewed-package", err.getvalue())

    def test_malformed_pin_disables_skip(self):
        def break_pin(data):
            data["pins"].append({"identity": "no-state"})

        path = self.write_resolution(break_pin)
        with contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertFalse(dv.audited_pins_match(path))
        self.assertIn("malformed pin", err.getvalue())

    def test_missing_and_malformed_resolution_disable_skip(self):
        missing = os.path.join(self.tmp.name, "does-not-exist.json")
        with contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertFalse(dv.audited_pins_match(missing))
        self.assertIn("could not verify", err.getvalue())
        self.assertNotIn("Traceback", err.getvalue())

        bad = os.path.join(self.tmp.name, "bad.json")
        with open(bad, "w", encoding="utf-8") as handle:
            handle.write("{not valid json")
        with contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertFalse(dv.audited_pins_match(bad))
        self.assertIn("could not verify", err.getvalue())
        self.assertNotIn("Traceback", err.getvalue())

    def test_main_dry_run_reflects_audit_result(self):
        devices = os.path.join(self.tmp.name, "devices.json")
        with open(devices, "w", encoding="utf-8") as handle:
            json.dump(payload([
                device("iPhone 13 mini", "BOOTED", "Booted"),
            ]), handle)
        changed = self.write_resolution(lambda data: data["pins"][4]["state"].update(
            revision="0" * 40
        ))

        env = mock.patch.dict(os.environ, {
            dv.DEVELOPER_DIR_ENV: self.tmp.name,
            dv.DRY_RUN_ENV: "1",
            dv.SIMCTL_JSON_ENV: devices,
        })
        env.start()
        self.addCleanup(env.stop)

        with mock.patch.object(dv.subprocess, "run", side_effect=AssertionError("ran!")):
            with mock.patch.object(dv, "PACKAGE_RESOLVED", changed):
                out, err = io.StringIO(), io.StringIO()
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                    code = dv.main(["ios", "mini"])
            self.assertEqual(code, 0)
            self.assertNotIn(dv.MACRO_SKIP_FLAG, out.getvalue())
            self.assertNotIn(dv.LOCKFILE_FLAG, out.getvalue())
            self.assertIn("left enabled", out.getvalue())

        with mock.patch.object(dv.subprocess, "run", side_effect=AssertionError("ran!")):
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = dv.main(["ios", "mini"])
        self.assertEqual(code, 0)
        self.assertIn(dv.MACRO_SKIP_FLAG, out.getvalue())
        self.assertIn(dv.LOCKFILE_FLAG, out.getvalue())
        build_line = next(
            line for line in out.getvalue().splitlines()
            if "[dry-run] /usr/bin/xcodebuild" in line
        )
        self.assertLess(build_line.index(dv.LOCKFILE_FLAG),
                        build_line.index(dv.MACRO_SKIP_FLAG))
        self.assertIn("skipped for the audited", out.getvalue())

    def test_duplicate_identity_disables_skip(self):
        """A repeated identity must fail closed, not overwrite an earlier pin."""
        for copy_kind in ("identical", "conflicting"):
            with self.subTest(copy_kind=copy_kind):
                def duplicate(data, copy_kind=copy_kind):
                    pin = dict(data["pins"][4])
                    if copy_kind == "conflicting":
                        pin["state"] = {**pin["state"], "revision": "0" * 40}
                    data["pins"].append(pin)

                path = self.write_resolution(duplicate)
                err = io.StringIO()
                with contextlib.redirect_stderr(err):
                    self.assertFalse(dv.audited_pins_match(path))
                self.assertIn("duplicate identity", err.getvalue())
                self.assertIn("swift-composable-architecture", err.getvalue())
                self.assertIn("left enabled", err.getvalue())

    def test_redirected_pin_source_disables_skip(self):
        """Kind and location are guarded dimensions in the canonical lockfile."""
        for field, value in (
            ("kind", "fileSystem"),
            ("location", "https://example.invalid/swift-composable-architecture"),
        ):
            with self.subTest(field=field):
                def redirect(data, field=field, value=value):
                    data["pins"][4][field] = value

                path = self.write_resolution(redirect)
                err = io.StringIO()
                with contextlib.redirect_stderr(err):
                    self.assertFalse(dv.audited_pins_match(path))
                self.assertIn("swift-composable-architecture", err.getvalue())
                self.assertIn("left enabled", err.getvalue())

    def test_invalid_guarded_pin_fields_disable_skip(self):
        mutations = (
            ("empty identity", lambda pin: pin.update(identity="")),
            ("missing identity", lambda pin: pin.pop("identity")),
            ("non-dict state", lambda pin: pin.update(state="1.26.2")),
            ("missing version", lambda pin: pin["state"].pop("version")),
            ("non-string version", lambda pin: pin["state"].update(version=1)),
            ("empty revision", lambda pin: pin["state"].update(revision="")),
            ("missing kind", lambda pin: pin.pop("kind")),
            ("empty location", lambda pin: pin.update(location="")),
        )
        for label, mutate in mutations:
            with self.subTest(label=label):
                def break_pin(data, mutate=mutate):
                    mutate(data["pins"][4])

                path = self.write_resolution(break_pin)
                err = io.StringIO()
                with contextlib.redirect_stderr(err):
                    self.assertFalse(dv.audited_pins_match(path))
                self.assertIn("malformed pin", err.getvalue())
                self.assertIn("left enabled", err.getvalue())

    def test_canonical_pins_expose_all_audited_dimensions(self):
        """The guarded fields exist in the real lockfile, not just in tests."""
        with open(dv.PACKAGE_RESOLVED, encoding="utf-8") as handle:
            data = json.load(handle)
        self.assertTrue(data["pins"])
        for pin in data["pins"]:
            with self.subTest(identity=pin.get("identity")):
                self.assertTrue({"identity", "kind", "location", "state"} <= set(pin))
                self.assertTrue({"version", "revision"} <= set(pin["state"]))

    def test_duplicate_identity_never_plans_macro_bypass(self):
        """The fail-closed decision reaches the actual build command plan."""
        devices = os.path.join(self.tmp.name, "dup-devices.json")
        with open(devices, "w", encoding="utf-8") as handle:
            json.dump(payload([device("iPhone 13 mini", "BOOTED", "Booted")]), handle)

        def duplicate(data):
            data["pins"].append(dict(data["pins"][0]))

        lockfile = self.write_resolution(duplicate)
        env = mock.patch.dict(os.environ, {
            dv.DEVELOPER_DIR_ENV: self.tmp.name,
            dv.DRY_RUN_ENV: "1",
            dv.SIMCTL_JSON_ENV: devices,
        })
        env.start()
        self.addCleanup(env.stop)
        with mock.patch.object(dv.subprocess, "run", side_effect=AssertionError("ran!")):
            with mock.patch.object(dv, "PACKAGE_RESOLVED", lockfile):
                out = io.StringIO()
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                    code = dv.main(["ios", "mini"])
        self.assertEqual(code, 0)
        self.assertNotIn(dv.MACRO_SKIP_FLAG, out.getvalue())
        self.assertNotIn(dv.LOCKFILE_FLAG, out.getvalue())
        self.assertIn("left enabled", out.getvalue())

    def test_missing_or_wrong_v3_version_disables_skip(self):
        for label, mutate in (
            ("missing", lambda data: data.pop("version")),
            ("v2", lambda data: data.update(version=2)),
            ("string", lambda data: data.update(version="3")),
            ("bool", lambda data: data.update(version=True)),
        ):
            with self.subTest(label=label):
                self.assert_audit_rejects(self.write_resolution(mutate), "schema")

    def test_malformed_or_missing_origin_hash_disables_skip(self):
        for label, mutate in (
            ("missing", lambda data: data.pop("originHash")),
            ("short", lambda data: data.update(originHash="abc")),
            ("non-hex", lambda data: data.update(originHash="z" * 64)),
            ("uppercase", lambda data: data.update(originHash="A" * 64)),
            ("wrong type", lambda data: data.update(originHash=123)),
        ):
            with self.subTest(label=label):
                self.assert_audit_rejects(self.write_resolution(mutate), "schema")

    def test_unexpected_envelope_slots_disable_skip(self):
        for label, note, mutate in (
            ("top-level", "schema", lambda data: data.update(unexpected="x")),
            ("pin", "malformed pin", lambda data: data["pins"][4].update(unexpected="x")),
            ("state", "malformed pin",
             lambda data: data["pins"][4]["state"].update(unexpected="x")),
        ):
            with self.subTest(label=label):
                self.assert_audit_rejects(self.write_resolution(mutate), note)

    def test_duplicate_json_member_names_disable_skip(self):
        text = self.canonical_text()
        cases = (
            ("top-level", '  "pins" : [', '  "version" : 3,'),
            ("pin", '      "kind" : "remoteSourceControl",',
             '      "identity" : "swift-composable-architecture",'),
            ("state", '        "version" : "1.26.2"',
             '        "revision" : "377da4061db10d26337a71bb279c506bb951f50f",'),
        )
        for label, needle, injected in cases:
            with self.subTest(label=label):
                self.assertIn(needle, text)
                path = self.write_resolution_text(
                    text.replace(needle, injected + "\n" + needle, 1)
                )
                self.assert_audit_rejects(path, "duplicate JSON member")

    def test_malformed_envelopes_never_plan_macro_flags(self):
        # Each subtest writes its mutant immediately before evaluating it:
        # write_resolution reuses one path, so prebuilding all mutants here
        # would overwrite the earlier ones with the last envelope.
        devices = os.path.join(self.tmp.name, "env-devices.json")
        with open(devices, "w", encoding="utf-8") as handle:
            json.dump(payload([device("iPhone 13 mini", "BOOTED", "Booted")]), handle)
        env = mock.patch.dict(os.environ, {
            dv.DEVELOPER_DIR_ENV: self.tmp.name,
            dv.DRY_RUN_ENV: "1",
            dv.SIMCTL_JSON_ENV: devices,
        })
        env.start()
        self.addCleanup(env.stop)
        cases = (
            ("wrong version", lambda: self.write_resolution(
                lambda data: data.update(version=2))),
            ("bad originHash", lambda: self.write_resolution(
                lambda data: data.update(originHash="z"))),
            ("unexpected slot", lambda: self.write_resolution(
                lambda data: data["pins"][4]["state"].update(unexpected="x"))),
            ("duplicate JSON member", self.duplicate_version_lockfile),
        )
        for label, make_lockfile in cases:
            with self.subTest(label=label):
                lockfile = make_lockfile()
                with mock.patch.object(
                    dv.subprocess, "run", side_effect=AssertionError("ran!")
                ):
                    with mock.patch.object(dv, "PACKAGE_RESOLVED", lockfile):
                        out = io.StringIO()
                        with contextlib.redirect_stdout(out):
                            with contextlib.redirect_stderr(io.StringIO()):
                                code = dv.main(["ios", "mini"])
                self.assertEqual(code, 0)
                self.assertNotIn(dv.MACRO_SKIP_FLAG, out.getvalue())
                self.assertNotIn(dv.LOCKFILE_FLAG, out.getvalue())
                self.assertIn("left enabled", out.getvalue())


if __name__ == "__main__":
    unittest.main()
