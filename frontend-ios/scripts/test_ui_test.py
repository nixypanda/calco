"""Unit tests for the UI runner; no simulator, fixture, or network is used."""

from __future__ import annotations

import contextlib
import io
import json
import os
import signal
import subprocess
import tempfile
import threading
import time
import unittest
from unittest import mock

import dev_simulator as dv
import shard_planning
import ui_test as ui
from shard_planning import CAPTURE_TEST, DEFAULT_TEST


def simctl_file(folder: str, extra_devices: list[dict] | None = None) -> str:
    path = os.path.join(folder, "devices.json")
    devices = {
        "com.apple.CoreSimulator.SimRuntime.iOS-26-5": [
            {
                "name": "iPhone 13 mini",
                "udid": "PHONE",
                "state": "Booted",
                "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-13-mini",
            },
            {
                "name": "iPad Air 11-inch (M4)",
                "udid": "PAD",
                "state": "Booted",
                "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M4",
            },
        ]
    }
    if extra_devices:
        devices["com.apple.CoreSimulator.SimRuntime.iOS-26-5"].extend(
            extra_devices
        )
    with open(path, "w", encoding="utf-8") as handle:
        json.dump({"devices": devices}, handle)
    return path


class FakeProcess:
    def __init__(self, code: int = 0, events: list[str] | None = None) -> None:
        self.code = code
        self.done = False
        self.events = events if events is not None else []

    def poll(self):
        return self.code if self.done else None

    def terminate(self):
        self.events.append("terminate")
        self.done = True

    def wait(self, **kwargs):
        self.done = True
        return self.code

    def kill(self):
        self.done = True


class WaitingStream(io.StringIO):
    def __init__(self, waiting: threading.Event) -> None:
        super().__init__()
        self.waiting = waiting

    def write(self, value: str) -> int:
        written = super().write(value)
        if "waiting for another UI run to release" in value:
            self.waiting.set()
        return written


class ProcessGroupTests(unittest.TestCase):
    def test_signal_during_popen_is_safe_and_terminates_spawned_process(self):
        group = ui.ProcessGroup()
        process = mock.Mock()
        process.poll.return_value = None
        result = []

        def signal_during_popen(_command, **_kwargs):
            group.cancel(signal.SIGINT)
            return process

        with mock.patch.object(
            ui.subprocess, "Popen", side_effect=signal_during_popen
        ):
            worker = threading.Thread(
                target=lambda: result.append(group.spawn(["fake"])),
                daemon=True,
            )
            worker.start()
            worker.join(timeout=2)
        self.assertFalse(worker.is_alive(), "spawn deadlocked during signal handling")
        self.assertEqual(result, [process])
        process.terminate.assert_called_once_with()


class ParsingTests(unittest.TestCase):
    def test_tokens_validate_platform_label_and_shape(self):
        self.assertEqual(ui.parse_token("ios:mini"), ("ios", "mini"))
        self.assertEqual(ui.parse_token("ipados:air"), ("ipados", "air"))
        invalid = (
            "watch:mini", "ios:bogus", "iosmini", "ios:mini:extra",
            "ios:18-pro", "ios:duo", "ipados:mini",
        )
        for token in invalid:
            with self.subTest(token=token), self.assertRaises(dv.UsageError):
                ui.parse_token(token)

    def test_port_assignment_and_range(self):
        self.assertEqual(ui.assign_ports(3932, 2), [3932, 3933])
        for base, count in ((1, 1), (65535, 2), (65536, 1)):
            with self.subTest(base=base, count=count):
                with self.assertRaises(dv.UsageError):
                    ui.assign_ports(base, count)

    def test_build_and_test_vectors_couple_macro_flags(self):
        plain = ui.build_command("/r", False)
        audited = ui.build_command("/r", True)
        self.assertNotIn(dv.LOCKFILE_FLAG, plain)
        self.assertNotIn(dv.MACRO_SKIP_FLAG, plain)
        self.assertEqual(plain[plain.index("-derivedDataPath") + 1], "/r")
        self.assertIn(dv.LOCKFILE_FLAG, audited)
        self.assertIn(dv.MACRO_SKIP_FLAG, audited)
        self.assertEqual(audited[-1], "build-for-testing")
        run = ui.DeviceRun(
            "ios:mini",
            "ios",
            "mini",
            {"udid": "PHONE", "name": "iPhone 13 mini"},
            3933,
            1,
            ("testOne", "testTwo"),
        )
        command = ui.test_command("/x/test.xctestrun", run, "/r", ["A/B", "C/D"])
        self.assertIn("-only-testing:A/B", command)
        self.assertIn("-only-testing:C/D", command)
        self.assertIn("platform=iOS Simulator,id=PHONE", command)
        self.assertEqual(
            command[command.index("-derivedDataPath") + 1],
            "/r/ios-mini-shard-1-dd",
        )
        self.assertEqual(
            command[command.index("-resultBundlePath") + 1],
            "/r/ios-mini-shard-1.xcresult",
        )

    def test_env_drops_caller_nix_and_sdk_values(self):
        hostile = {"NIX_CFLAGS_COMPILE": "x", "SDKROOT": "y"}
        with mock.patch.dict(os.environ, hostile, clear=False):
            env = dv.apple_env("/Developer")
        self.assertNotIn("NIX_CFLAGS_COMPILE", env)
        self.assertNotIn("SDKROOT", env)

    def test_xctestrun_discovery_requires_exactly_one(self):
        with tempfile.TemporaryDirectory() as folder:
            products = os.path.join(folder, "Build", "Products")
            os.makedirs(products)
            with self.assertRaises(RuntimeError):
                ui.find_xctestrun(folder)
            first = os.path.join(products, "one.xctestrun")
            open(first, "w").close()
            self.assertEqual(ui.find_xctestrun(folder), first)
            open(os.path.join(products, "two.xctestrun"), "w").close()
            with self.assertRaises(RuntimeError):
                ui.find_xctestrun(folder)

    def test_summary_uses_last_executed_line(self):
        with tempfile.TemporaryDirectory() as folder:
            log = os.path.join(folder, "test.log")
            with open(log, "w", encoding="utf-8") as handle:
                handle.write(
                    "Executed 1 test, with 0 failures\n"
                    "Executed 2 tests, with 1 failure\n"
                )
            self.assertEqual(
                ui.summary_line(log), "Executed 2 tests, with 1 failure"
            )


class ShardPlanningTests(unittest.TestCase):
    def test_each_critical_test_is_assigned_once_per_device_family(self):
        timing_data = ui.load_test_timings()
        methods = sorted(ui.suite_test_methods())
        self.assertEqual(len(methods), 46)

        for family in ("ios", "ipados"):
            with self.subTest(family=family):
                assignments = ui.assign_tests(
                    methods,
                    timing_data["deviceFamilies"][family]["tests"],
                    2,
                )
                flattened = [
                    method for shard in assignments for method in shard
                ]
                self.assertCountEqual(flattened, methods)
                self.assertEqual(len(flattened), len(set(flattened)))
                self.assertTrue(all(assignments))

    def test_greedy_assignment_is_longest_first_balanced_and_deterministic(self):
        methods = ["a", "b", "c", "d"]
        timings = {"a": 9, "b": 8, "c": 7, "d": 6}

        assignments = ui.assign_tests(methods, timings, 2)

        self.assertEqual(assignments, [("a", "d"), ("b", "c")])
        again = ui.assign_tests(methods, timings, 2)
        self.assertEqual(again, assignments)

    def test_equal_duration_ties_are_independent_of_input_order(self):
        methods = ["testZulu", "testAlpha", "testDelta", "testCharlie"]
        timings = dict.fromkeys(methods, 1)

        forward = ui.assign_tests(methods, timings, 2)
        reverse = ui.assign_tests(list(reversed(methods)), timings, 2)

        expected = [
            ("testAlpha", "testDelta"),
            ("testCharlie", "testZulu"),
        ]
        self.assertEqual(forward, expected)
        self.assertEqual(reverse, expected)

    def test_missing_measured_duration_uses_family_average(self):
        assignments = ui.assign_tests(
            ["a", "b", "c"],
            {"a": 9, "b": None, "c": 3},
            2,
        )

        self.assertEqual(assignments, [("a",), ("b", "c")])

    def test_shard_count_cannot_exceed_selected_test_count(self):
        with self.assertRaisesRegex(
            dv.UsageError,
            r"--shards-per-device 2 exceeds the 1 selected UI test",
        ):
            ui.assign_tests(["testOne"], {"testOne": 1}, 2)

    def test_timing_source_mismatch_fails_with_update_instructions(self):
        with tempfile.TemporaryDirectory() as folder:
            source = os.path.join(folder, "journeys.swift")
            timings = os.path.join(folder, "timings.json")
            with open(source, "w", encoding="utf-8") as handle:
                handle.write("func testCurrentJourney() {}\\n")
            payload = {
                "schemaVersion": 1,
                "suite": DEFAULT_TEST,
                "deviceFamilies": {
                    family: {"tests": {"testOldJourney": 10}}
                    for family in ("ios", "ipados")
                },
            }
            with open(timings, "w", encoding="utf-8") as handle:
                json.dump(payload, handle)

            with self.assertRaisesRegex(
                dv.UsageError,
                "timing/source mismatch.*Update .* after adding",
            ):
                ui.load_test_timings(timings, source)

    def test_only_testing_can_narrow_the_source_test_list(self):
        methods = ui.suite_test_methods()
        selected = ui.select_test_methods(
            [
                f"{DEFAULT_TEST}/testNativeFirstLoginShowsDiaryAndDismissesSavePasswordPrompt"
            ],
            methods,
        )

        self.assertEqual(
            selected,
            [
                f"{DEFAULT_TEST}/testNativeFirstLoginShowsDiaryAndDismissesSavePasswordPrompt"
            ],
        )
        with self.assertRaises(dv.UsageError):
            ui.select_test_methods(
                ["CalCoUITests/OtherSuite/testSomething"],
                methods,
            )

    def test_only_a_full_run_is_sharded_by_default(self):
        self.assertEqual(ui.default_shard_count("ios", []), 6)
        self.assertEqual(ui.default_shard_count("ipados", []), 4)
        self.assertEqual(ui.default_shard_count("ipados", ["testOne"]), 1)

    def test_devices_run_in_turn_only_when_the_host_cannot_hold_them(self):
        def runs(per_device):
            return [
                mock.Mock(token=token, shard=shard)
                for token in ("ios:mini", "ipados:air")
                for shard in range(per_device)
            ]

        small = runs(3)
        self.assertEqual(ui.run_batches(small), [small])
        full = runs(6)
        self.assertEqual(ui.run_batches(full), [full[:6], full[6:]])

    def test_ipad_journeys_run_on_iphone_only_when_named(self):
        selected = ["testAnywhere", "testPanesOnIPad"]

        self.assertEqual(
            ui.tests_for_family(selected, "ios", []), ["testAnywhere"]
        )
        self.assertEqual(ui.tests_for_family(selected, "ipados", []), selected)
        self.assertEqual(
            ui.tests_for_family(selected, "ios", ["testPanesOnIPad"]), selected
        )

    def test_capture_tests_run_only_when_named(self):
        critical = {"testJourney"}
        captures = {"testTour"}

        self.assertEqual(
            ui.select_test_methods([], critical, captures),
            [f"{DEFAULT_TEST}/testJourney"],
        )
        self.assertEqual(
            ui.select_test_methods(
                [f"{CAPTURE_TEST}/testTour"], critical, captures
            ),
            [f"{CAPTURE_TEST}/testTour"],
        )
        for selector in (CAPTURE_TEST, f"{CAPTURE_TEST}/testMissing"):
            with (
                self.subTest(selector=selector),
                self.assertRaisesRegex(dv.UsageError, "select one of: .*testTour"),
            ):
                ui.select_test_methods([selector], critical, captures)

    def test_capture_environment_is_set_only_for_capture_shards(self):
        def environment(test):
            return ui.runner_environment(
                ui.DeviceRun(
                    "ios:mini", "ios", "mini", {"udid": "PHONE"}, 3932, 1, (test,)
                )
            )

        self.assertEqual(
            environment(f"{CAPTURE_TEST}/testTour"),
            {
                "TEST_RUNNER_CALCO_FIXTURE_PORT": "3932",
                "TEST_RUNNER_CALCO_VISUAL_QA": "1",
            },
        )
        self.assertEqual(
            environment(f"{DEFAULT_TEST}/testJourney"),
            {"TEST_RUNNER_CALCO_FIXTURE_PORT": "3932"},
        )

    def test_shard_stems_and_xcode_paths_are_unique(self):
        runs = [
            ui.DeviceRun(
                token=f"{target}:mini",
                target=target,
                label="mini",
                device={"name": f"{target} device", "udid": f"{target}{shard}"},
                port=3932 + (2 * family_index) + shard - 1,
                shard=shard,
                tests=(f"test{shard}",),
            )
            for family_index, target in enumerate(("ios", "ipados"))
            for shard in (1, 2)
        ]
        commands = [
            ui.test_command(
                "/cache/test.xctestrun",
                run,
                "/results",
                [f"{DEFAULT_TEST}/{run.tests[0]}"],
            )
            for run in runs
        ]
        stems = [run.stem for run in runs]
        ports = [run.port for run in runs]
        derived = [
            command[command.index("-derivedDataPath") + 1]
            for command in commands
        ]
        results = [
            command[command.index("-resultBundlePath") + 1]
            for command in commands
        ]

        self.assertEqual(len(stems), len(set(stems)))
        self.assertEqual(ports, [3932, 3933, 3934, 3935])
        self.assertEqual(len(ports), len(set(ports)))
        self.assertEqual(len(derived), len(set(derived)))
        self.assertEqual(len(results), len(set(results)))
        self.assertTrue(all("-only-testing:" in " ".join(command) for command in commands))

    def test_clone_cleanup_never_targets_non_owned_simulators(self):
        data = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-26-5": [
                    {
                        "name": "CalCo UI ios-mini 2",
                        "udid": "OWNED",
                        "state": "Booted",
                    },
                    {
                        "name": "iPhone 13 mini",
                        "udid": "PERSONAL",
                        "state": "Booted",
                    },
                    {
                        "name": "CalCo test device",
                        "udid": "OTHER",
                        "state": "Booted",
                    },
                    {
                        "name": "CalCo UI personal iPad",
                        "udid": "PERSONAL-PREFIX",
                        "state": "Booted",
                    },
                    {
                        "name": "CalCo UI ios-mini 1",
                        "udid": "PRIMARY-NOT-CLONE",
                        "state": "Booted",
                    },
                    {
                        "name": "CalCo UI ios-mini 02",
                        "udid": "NONCANONICAL",
                        "state": "Booted",
                    },
                ]
            }
        }
        commands = []

        def record(command, **_kwargs):
            commands.append(command)
            return mock.Mock()

        with mock.patch.object(ui.subprocess, "run", side_effect=record):
            success = ui.delete_runner_owned_clones(data, "/Developer", False)

        self.assertTrue(success)
        self.assertEqual(
            commands,
            [
                ["/usr/bin/xcrun", "simctl", "shutdown", "OWNED"],
                ["/usr/bin/xcrun", "simctl", "delete", "OWNED"],
            ],
        )


class MainTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.simctl = simctl_file(self.temp.name)
        self.repo_patch = mock.patch.object(ui, "REPO_ROOT", self.temp.name)
        self.build_patch = mock.patch.object(
            ui,
            "UI_TESTS_BUILD_DIR",
            os.path.join(self.temp.name, "frontend-ios", "build"),
        )
        self.shards_patch = mock.patch.object(
            shard_planning, "FULL_RUN_SHARDS", {"ios": 1, "ipados": 1}
        )
        self.repo_patch.start()
        self.build_patch.start()
        self.shards_patch.start()
        self.addCleanup(self.shards_patch.stop)
        build = ui.UI_TESTS_BUILD_DIR
        cache = os.path.join(build, "ui-tests")
        lock = os.path.join(build, ".ui-tests.lock")
        self.cache_patch = mock.patch.object(ui, "UI_TESTS_CACHE", cache)
        self.lock_patch = mock.patch.object(ui, "UI_TESTS_LOCK", lock)
        self.cache_patch.start()
        self.lock_patch.start()
        self.addCleanup(self.repo_patch.stop)
        self.addCleanup(self.build_patch.stop)
        self.addCleanup(self.cache_patch.stop)
        self.addCleanup(self.lock_patch.stop)
        env = mock.patch.dict(
            os.environ,
            {
                dv.DEVELOPER_DIR_ENV: self.temp.name,
                dv.SIMCTL_JSON_ENV: self.simctl,
            },
            clear=False,
        )
        env.start()
        self.addCleanup(env.stop)

    def prepare_run(self, name: str) -> str:
        result = os.path.join(self.temp.name, name)
        products = os.path.join(ui.UI_TESTS_CACHE, "Build", "Products")
        os.makedirs(products)
        open(os.path.join(products, "stale.xctestrun"), "w").close()
        return result

    def complete_build(self) -> FakeProcess:
        products = os.path.join(ui.UI_TESTS_CACHE, "Build", "Products")
        os.makedirs(products, exist_ok=True)
        open(os.path.join(products, "fresh.xctestrun"), "w").close()
        return FakeProcess()

    def run_main(self, argv: list[str], output: io.StringIO | None = None) -> int:
        with contextlib.redirect_stdout(output or io.StringIO()):
            return ui.main(argv)

    def run_with_clone_cleanup(self, cleanup_success: bool):
        result = self.prepare_run(f"delete-clones-{cleanup_success}")
        events: list[str] = []
        state = {"lock_held": False}
        lock = object()
        out = io.StringIO()
        err = io.StringIO()
        with open(self.simctl, encoding="utf-8") as handle:
            data = json.load(handle)

        def acquire(_group):
            events.append("lock")
            state["lock_held"] = True
            return lock

        def release(_lock):
            events.append("unlock")
            state["lock_held"] = False

        def inventory(*_args):
            events.append("inventory")
            return data

        def cleanup(*_args):
            events.append("cleanup")
            return cleanup_success

        def popen(command, **kwargs):
            if command[-1] == "build-for-testing":
                return self.complete_build()
            if "NativeCompletionQAMockServer.py" in command[1]:
                return FakeProcess()
            if command[1] == "test-without-building":
                kwargs["stdout"].write("Executed 1 test, with 0 failures\n")
                return FakeProcess()
            raise AssertionError(command)

        with (
            mock.patch.object(ui, "lock_ui_cache", side_effect=acquire),
            mock.patch.object(ui, "unlock_ui_cache", side_effect=release),
            mock.patch.object(ui, "simctl_devices", side_effect=inventory),
            mock.patch.object(
                ui, "delete_runner_owned_clones", side_effect=cleanup
            ),
            mock.patch.object(ui, "port_available", return_value=True),
            mock.patch.object(ui.subprocess, "Popen", side_effect=popen),
            mock.patch.object(ui, "wait_for_fixture"),
            contextlib.redirect_stdout(out),
            contextlib.redirect_stderr(err),
        ):
            code = ui.main(
                ["--delete-clones", "--result-dir", result, "ios:mini"]
            )
        return code, events, state, out.getvalue(), err.getvalue()

    def test_duplicate_udid_is_rejected(self):
        err = io.StringIO()
        duplicate = ({"name": "iPhone 13 mini", "udid": "PHONE",
                      "state": "Booted"}, "")
        with mock.patch.object(ui, "resolve_device", return_value=duplicate):
            with contextlib.redirect_stderr(err):
                code = ui.main(["--dry-run", "ios:mini", "ipados:air"])
        self.assertEqual(code, 2)
        self.assertIn("same simulator UDID", err.getvalue())

    def test_more_shards_than_selected_tests_has_actionable_error(self):
        err = io.StringIO()
        selector = f"{DEFAULT_TEST}/testNativeFirstLoginShowsDiaryAndDismissesSavePasswordPrompt"
        with (
            mock.patch.object(ui, "simctl_devices") as inventory,
            contextlib.redirect_stderr(err),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            code = ui.main(
                [
                    "--dry-run",
                    "--shards-per-device",
                    "2",
                    "--only-testing",
                    selector,
                    "ios:mini",
                ]
            )

        self.assertEqual(code, 2)
        self.assertIn(
            "--shards-per-device 2 exceeds the 1 selected UI test",
            err.getvalue(),
        )
        self.assertIn(
            "an empty shard would run the entire suite",
            err.getvalue(),
        )
        inventory.assert_not_called()

    def test_dry_run_prints_commands_and_executes_nothing(self):
        out = io.StringIO()
        with (
            mock.patch.object(ui.subprocess, "run") as run,
            mock.patch.object(ui.subprocess, "Popen") as popen,
            contextlib.redirect_stdout(out),
        ):
            code = ui.main(["--dry-run", "ios:mini"])
        self.assertEqual(code, 0)
        run.assert_not_called()
        popen.assert_not_called()
        self.assertIn("TEST_RUNNER_CALCO_FIXTURE_PORT=3932", out.getvalue())
        self.assertIn("NativeCompletionQAMockServer.py --port 3932", out.getvalue())
        self.assertIn(
            f"-derivedDataPath {ui.UI_TESTS_CACHE}",
            out.getvalue(),
        )

    def test_full_run_finishes_one_device_before_starting_the_next(self):
        result = self.prepare_run("devices-in-turn")
        clones = iter(["PHONE2", "PAD2"])
        events: list[str] = []

        def run(command, **_kwargs):
            if command[2] == "create":
                return subprocess.CompletedProcess(command, 0, next(clones), "")
            events.append(f"{command[2]} {command[3]}")
            return subprocess.CompletedProcess(command, 0, "", "")

        class RecordedTest(FakeProcess):
            def __init__(self, udid):
                super().__init__()
                self.udid = udid

            def wait(self, **kwargs):
                # Long enough for a device started too early to show up first.
                time.sleep(0.1)
                code = super().wait(**kwargs)
                events.append(f"done {self.udid}")
                return code

        def popen(command, **_kwargs):
            if command[-1] == "build-for-testing":
                return self.complete_build()
            if command[1] == "test-without-building":
                udid = command[command.index("-destination") + 1].split("id=")[1]
                events.append(f"test {udid}")
                return RecordedTest(udid)
            return FakeProcess()

        with (
            mock.patch.object(shard_planning, "MAX_PARALLEL_SIMULATORS", 2),
            mock.patch.object(
                shard_planning, "FULL_RUN_SHARDS", {"ios": 2, "ipados": 2}
            ),
            mock.patch.object(ui, "port_available", return_value=True),
            mock.patch.object(ui.subprocess, "run", side_effect=run),
            mock.patch.object(ui.subprocess, "Popen", side_effect=popen),
            mock.patch.object(ui, "wait_for_fixture"),
        ):
            code = self.run_main(
                ["--result-dir", result, "ios:mini", "ipados:air"], io.StringIO()
            )

        self.assertEqual(code, 0)
        first_test = min(i for i, e in enumerate(events) if e.startswith("test "))
        self.assertLess(events.index("bootstatus PAD2"), first_test)
        phones_done = max(events.index("done PHONE"), events.index("done PHONE2"))
        self.assertLess(
            phones_done, min(events.index("test PAD"), events.index("test PAD2"))
        )

    def test_full_iphone_run_uses_the_default_shards(self):
        self.shards_patch.stop()
        self.addCleanup(self.shards_patch.start)
        out = io.StringIO()

        code = self.run_main(["--dry-run", "ios:mini"], out)

        self.assertEqual(code, 0)
        self.assertIn("ios-mini-shard-6.xcresult", out.getvalue())
        self.assertNotIn("ios-mini-shard-7.xcresult", out.getvalue())

    def test_dry_run_without_result_dir_does_not_create_it(self):
        out = io.StringIO()
        with (
            mock.patch.object(ui.tempfile, "mkdtemp") as mkdtemp,
            mock.patch.object(ui.subprocess, "run") as run,
            mock.patch.object(ui.subprocess, "Popen") as popen,
            contextlib.redirect_stdout(out),
        ):
            self.assertEqual(ui.main(["--dry-run", "ios:mini"]), 0)
        mkdtemp.assert_not_called()
        run.assert_not_called()
        popen.assert_not_called()
        self.assertIn("Result directory: ", out.getvalue())
        self.assertIn(f"UI test cache: {ui.UI_TESTS_CACHE}", out.getvalue())
        self.assertIn(ui.UI_TESTS_CACHE, out.getvalue())
        self.assertFalse(os.path.exists(ui.UI_TESTS_CACHE))
        self.assertFalse(os.path.exists(ui.UI_TESTS_LOCK))

    def test_non_dry_run_locks_before_inventory_ports_and_clone_resolution(self):
        result = self.prepare_run("lock-before-inventory")
        events: list[str] = []
        lock = object()
        with open(self.simctl, encoding="utf-8") as handle:
            data = json.load(handle)

        def lock_cache(_group):
            events.append("lock")
            return lock

        def inventory(*_args):
            events.append("inventory")
            return data

        def port(_port):
            events.append("port")
            return True

        def resolve(*args, **kwargs):
            events.append("resolve")
            return original_resolve(*args, **kwargs)

        original_resolve = ui.resolve_shard_devices
        with (
            mock.patch.object(ui, "lock_ui_cache", side_effect=lock_cache),
            mock.patch.object(
                ui, "unlock_ui_cache", side_effect=lambda _lock: None
            ),
            mock.patch.object(ui, "simctl_devices", side_effect=inventory),
            mock.patch.object(ui, "port_available", side_effect=port),
            mock.patch.object(ui, "resolve_shard_devices", side_effect=resolve),
            mock.patch.object(
                ui.subprocess, "Popen", return_value=FakeProcess(1)
            ),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            code = ui.main(["--result-dir", result, "ios:mini"])

        self.assertEqual(code, 1)
        self.assertLess(events.index("lock"), events.index("inventory"))
        self.assertLess(events.index("lock"), events.index("port"))
        self.assertLess(events.index("lock"), events.index("resolve"))

    def test_dry_run_plans_clone_boot_fixtures_and_shard_commands_only(self):
        out = io.StringIO()
        with (
            mock.patch.object(ui.subprocess, "run") as run,
            mock.patch.object(ui.subprocess, "Popen") as popen,
            contextlib.redirect_stdout(out),
        ):
            code = ui.main(
                ["--dry-run", "--shards-per-device", "2", "ios:mini"]
            )

        output = out.getvalue()
        self.assertEqual(code, 0)
        run.assert_not_called()
        popen.assert_not_called()
        self.assertIn(
            "simctl create 'CalCo UI ios-mini 2' "
            "com.apple.CoreSimulator.SimDeviceType.iPhone-13-mini",
            output,
        )
        self.assertIn("simctl boot planned-ios-mini-2", output)
        self.assertIn("TEST_RUNNER_CALCO_FIXTURE_PORT=3932", output)
        self.assertIn("TEST_RUNNER_CALCO_FIXTURE_PORT=3933", output)
        self.assertIn("NativeCompletionQAMockServer.py --port 3932", output)
        self.assertIn("NativeCompletionQAMockServer.py --port 3933", output)
        self.assertIn("ios-mini-shard-1.xcresult", output)
        self.assertIn("ios-mini-shard-2.xcresult", output)
        self.assertIn("-only-testing:", output)
        self.assertFalse(os.path.exists(ui.UI_TESTS_CACHE))
        self.assertFalse(os.path.exists(ui.UI_TESTS_LOCK))

    def test_existing_runner_clone_is_reused_without_create(self):
        clone = {
            "name": "CalCo UI ios-mini 2",
            "udid": "PHONE-CLONE",
            "state": "Booted",
            "deviceTypeIdentifier": (
                "com.apple.CoreSimulator.SimDeviceType.iPhone-13-mini"
            ),
        }
        saved_simctl = simctl_file(self.temp.name, [clone])
        out = io.StringIO()
        with (
            mock.patch.dict(os.environ, {dv.SIMCTL_JSON_ENV: saved_simctl}),
            mock.patch.object(ui.subprocess, "run") as run,
            mock.patch.object(ui.subprocess, "Popen") as popen,
            contextlib.redirect_stdout(out),
        ):
            code = ui.main(
                ["--dry-run", "--shards-per-device", "2", "ios:mini"]
            )

        self.assertEqual(code, 0)
        self.assertNotIn("simctl create", out.getvalue())
        self.assertNotIn("simctl delete", out.getvalue())
        self.assertIn("UDID=PHONE-CLONE", out.getvalue())
        run.assert_not_called()
        popen.assert_not_called()

    def test_delete_clones_is_explicit_and_dry_run_only_prints_deletion(self):
        clone = {
            "name": "CalCo UI ios-mini 2",
            "udid": "PHONE-CLONE",
            "state": "Booted",
            "deviceTypeIdentifier": (
                "com.apple.CoreSimulator.SimDeviceType.iPhone-13-mini"
            ),
        }
        saved_simctl = simctl_file(self.temp.name, [clone])
        out = io.StringIO()
        with (
            mock.patch.dict(os.environ, {dv.SIMCTL_JSON_ENV: saved_simctl}),
            mock.patch.object(ui.subprocess, "run") as run,
            mock.patch.object(ui.subprocess, "Popen") as popen,
            contextlib.redirect_stdout(out),
        ):
            code = ui.main(
                [
                    "--dry-run",
                    "--shards-per-device",
                    "2",
                    "--delete-clones",
                    "ios:mini",
                ]
            )

        self.assertEqual(code, 0)
        self.assertIn("simctl shutdown PHONE-CLONE", out.getvalue())
        self.assertIn("simctl delete PHONE-CLONE", out.getvalue())
        run.assert_not_called()
        popen.assert_not_called()

    def test_clone_cleanup_runs_while_shared_lock_is_held(self):
        code, events, state, _out, _err = self.run_with_clone_cleanup(True)

        self.assertEqual(code, 0)
        self.assertLess(events.index("cleanup"), events.index("unlock"))
        self.assertFalse(state["lock_held"])

    def test_clone_cleanup_failure_is_reported_and_fails_the_run(self):
        code, _events, state, _out, err = self.run_with_clone_cleanup(False)

        self.assertEqual(code, 1)
        self.assertIn("could not clean runner-owned simulators", err)
        self.assertFalse(state["lock_held"])

    def test_delete_clones_before_lock_reports_that_cleanup_was_skipped(self):
        err = io.StringIO()
        selector = (
            f"{DEFAULT_TEST}/"
            "testNativeFirstLoginShowsDiaryAndDismissesSavePasswordPrompt"
        )
        with (
            mock.patch.object(ui, "simctl_devices") as inventory,
            mock.patch.object(ui, "delete_runner_owned_clones") as cleanup,
            contextlib.redirect_stderr(err),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            code = ui.main(
                [
                    "--delete-clones",
                    "--shards-per-device",
                    "2",
                    "--only-testing",
                    selector,
                    "ios:mini",
                ]
            )

        self.assertEqual(code, 2)
        self.assertIn("--delete-clones cleanup skipped", err.getvalue())
        inventory.assert_not_called()
        cleanup.assert_not_called()

    def test_four_shards_have_unique_paths_ports_and_complete_selectors(self):
        result = os.path.join(self.temp.name, "four-shards")
        calls: list[tuple[list[str], dict]] = []
        fixtures: list[FakeProcess] = []
        created = 0
        workers_ready = threading.Event()
        worker_count = 0
        workers_lock = threading.Lock()

        def simctl_run(command, **_kwargs):
            nonlocal created
            if len(command) > 3 and command[2] == "create":
                created += 1
                return mock.Mock(stdout=f"CLONE{created}\n")
            return mock.Mock(stdout="")

        def popen(command, **kwargs):
            if command[-1] == "build-for-testing":
                return self.complete_build()
            calls.append((command, kwargs))
            process = FakeProcess()
            if "NativeCompletionQAMockServer.py" in command[1]:
                fixtures.append(process)
            if command[1] == "test-without-building":
                kwargs["stdout"].write("Executed 11 tests, with 0 failures\n")
            return process

        def wait_for_every_fixture(_port, _process, _group):
            nonlocal worker_count
            with workers_lock:
                worker_count += 1
                if worker_count == 4:
                    workers_ready.set()
            if not workers_ready.wait(timeout=3):
                raise AssertionError("all four shard workers did not start")

        out = io.StringIO()
        with (
            mock.patch.object(ui, "port_available", return_value=True),
            mock.patch.object(ui.subprocess, "run", side_effect=simctl_run),
            mock.patch.object(ui.subprocess, "Popen", side_effect=popen),
            mock.patch.object(
                ui, "wait_for_fixture", side_effect=wait_for_every_fixture
            ),
        ):
            code = self.run_main(
                [
                    "--shards-per-device",
                    "2",
                    "--result-dir",
                    result,
                    "ios:mini",
                    "ipados:air",
                ],
                out,
            )

        self.assertEqual(code, 0)
        self.assertEqual(created, 2)
        self.assertEqual(len(fixtures), 4)
        self.assertTrue(all(process.done for process in fixtures))
        test_calls = [
            (command, kwargs)
            for command, kwargs in calls
            if command[1] == "test-without-building"
        ]
        fixture_calls = [
            command
            for command, _kwargs in calls
            if "NativeCompletionQAMockServer.py" in command[1]
        ]
        self.assertEqual(len(test_calls), 4)
        self.assertEqual(
            sorted(
                int(command[command.index("--port") + 1])
                for command in fixture_calls
            ),
            [3932, 3933, 3934, 3935],
        )

        family_by_udid = {
            "PHONE": "ios",
            "CLONE1": "ios",
            "PAD": "ipados",
            "CLONE2": "ipados",
        }
        assigned = {"ios": [], "ipados": []}
        derived_paths = set()
        result_paths = set()
        for command, _kwargs in test_calls:
            udid = command[command.index("-destination") + 1].split("id=")[1]
            family = family_by_udid[udid]
            assigned[family].extend(
                item.split("/")[-1]
                for item in command
                if item.startswith("-only-testing:")
            )
            derived_paths.add(command[command.index("-derivedDataPath") + 1])
            result_paths.add(command[command.index("-resultBundlePath") + 1])

        source_methods = ui.suite_test_methods()
        for family in ("ios", "ipados"):
            expected = ui.tests_for_family(sorted(source_methods), family, [])
            self.assertCountEqual(assigned[family], expected)
            self.assertEqual(len(assigned[family]), len(set(assigned[family])))
        self.assertEqual(len(derived_paths), 4)
        self.assertEqual(len(result_paths), 4)
        output = out.getvalue()
        self.assertEqual(output.count("SHARD "), 4)
        self.assertIn("UI test run elapsed:", output)
        self.assertIn("ios-mini-shard-1.xcresult", output)
        self.assertIn("ipados-air-shard-2.xcresult", output)

    def test_failed_shard_exit_makes_the_runner_fail(self):
        result = self.prepare_run("failed-shard-exit")
        out = io.StringIO()

        def popen(command, **kwargs):
            if command[-1] == "build-for-testing":
                return self.complete_build()
            if "NativeCompletionQAMockServer.py" in command[1]:
                return FakeProcess()
            if command[1] == "test-without-building":
                kwargs["stdout"].write("Executed 2 tests, with 1 failure\n")
                return FakeProcess(7)
            raise AssertionError(command)

        with (
            mock.patch.object(ui, "port_available", return_value=True),
            mock.patch.object(ui.subprocess, "Popen", side_effect=popen),
            mock.patch.object(ui, "wait_for_fixture"),
            contextlib.redirect_stdout(out),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            code = ui.main(["--result-dir", result, "ios:mini"])

        self.assertEqual(code, 1)
        self.assertIn("status=FAIL", out.getvalue())
        self.assertIn("Executed 2 tests, with 1 failure", out.getvalue())

    def test_stale_xctestrun_is_removed_before_build(self):
        result = self.prepare_run("stale-xctestrun")
        stale = os.path.join(
            ui.UI_TESTS_CACHE, "Build", "Products", "stale.xctestrun"
        )
        err = io.StringIO()
        with (
            mock.patch.object(ui, "port_available", return_value=True),
            mock.patch.object(
                ui.subprocess, "Popen", return_value=FakeProcess()
            ),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(err),
        ):
            code = ui.main(["--result-dir", result, "ios:mini"])
        self.assertEqual(code, 1)
        self.assertFalse(os.path.exists(stale))
        self.assertIn("found 0", err.getvalue())

    def test_clean_removes_only_the_ui_cache(self):
        result = self.prepare_run("clean-cache")
        cache_marker = os.path.join(ui.UI_TESTS_CACHE, "old-output")
        open(cache_marker, "w").close()
        dev_marker = os.path.join(os.path.dirname(ui.UI_TESTS_CACHE), "dev")
        os.makedirs(dev_marker)
        dev_file = os.path.join(dev_marker, "keep")
        open(dev_file, "w").close()
        with (
            mock.patch.object(ui, "port_available", return_value=True),
            mock.patch.object(
                ui.subprocess, "Popen", return_value=FakeProcess(1)
            ),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            code = ui.main(
                ["--clean", "--result-dir", result, "ios:mini"]
            )
        self.assertEqual(code, 1)
        self.assertFalse(os.path.exists(cache_marker))
        self.assertTrue(os.path.isfile(dev_file))

    def test_clean_refuses_symlinked_build_parent(self):
        outside = os.path.join(self.temp.name, "outside")
        outside_cache = os.path.join(outside, "ui-tests")
        os.makedirs(outside_cache)
        marker = os.path.join(outside_cache, "keep")
        open(marker, "w").close()
        os.makedirs(os.path.dirname(ui.UI_TESTS_BUILD_DIR))
        os.symlink(outside, ui.UI_TESTS_BUILD_DIR)
        with self.assertRaisesRegex(RuntimeError, "through a symlink"):
            ui.clean_ui_cache(ui.UI_TESTS_CACHE)
        self.assertTrue(os.path.isfile(marker))

    def test_occupied_port_aborts_before_boot(self):
        err = io.StringIO()
        with (
            mock.patch.object(ui, "port_available", return_value=False),
            mock.patch.object(ui.subprocess, "run") as run,
            contextlib.redirect_stderr(err),
        ):
            code = ui.main(
                ["--result-dir", os.path.join(self.temp.name, "run"), "ios:mini"]
            )
        self.assertEqual(code, 2)
        run.assert_not_called()
        self.assertIn("3932 is already in use", err.getvalue())

    def test_build_failure_does_not_start_fixture(self):
        result = os.path.join(self.temp.name, "build-failure")
        with (
            mock.patch.object(ui, "port_available", return_value=True),
            mock.patch.object(ui.subprocess, "Popen", return_value=FakeProcess(1)),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            code = ui.main(["--result-dir", result, "ios:mini"])
        self.assertEqual(code, 1)
        self.assertFalse(os.path.exists(os.path.join(result, "ios-mini.fixture.log")))

    def _cancel_at_health(self, signum: int) -> tuple[int, list[FakeProcess], list]:
        result = self.prepare_run(f"cancel-{signum}")
        fixtures: list[FakeProcess] = []
        commands: list[list[str]] = []

        def popen(command, **kwargs):
            commands.append(command)
            if command[-1] == "build-for-testing":
                return self.complete_build()
            process = FakeProcess()
            if "NativeCompletionQAMockServer.py" in command[1]:
                fixtures.append(process)
            return process

        def cancel_when_healthy(_port, _process, group):
            group.cancel(signum)

        with (
            mock.patch.object(ui, "port_available", return_value=True),
            mock.patch.object(ui.subprocess, "Popen", side_effect=popen),
            mock.patch.object(ui, "wait_for_fixture", side_effect=cancel_when_healthy),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            code = ui.main(
                [
                    "--result-dir",
                    result,
                    "ios:mini",
                    "ipados:air",
                ]
            )
        return code, fixtures, commands

    def test_cancellation_after_fixture_health_prevents_test_spawn(self):
        code, fixtures, commands = self._cancel_at_health(signal.SIGINT)
        self.assertEqual(code, 130)
        self.assertGreaterEqual(len(fixtures), 1)
        self.assertTrue(all(process.done for process in fixtures))
        self.assertFalse(
            any(command[1] == "test-without-building" for command in commands)
        )

    def test_sigterm_cancellation_returns_143(self):
        code, fixtures, _commands = self._cancel_at_health(signal.SIGTERM)
        self.assertEqual(code, 143)
        self.assertTrue(all(process.done for process in fixtures))

    def test_cancellation_cleans_every_fixture_in_a_two_shard_family(self):
        clone = {
            "name": "CalCo UI ios-mini 2",
            "udid": "PHONE-CLONE",
            "state": "Booted",
            "deviceTypeIdentifier": (
                "com.apple.CoreSimulator.SimDeviceType.iPhone-13-mini"
            ),
        }
        saved_simctl = simctl_file(self.temp.name, [clone])
        result = self.prepare_run("cancel-two-shards")
        fixtures: list[FakeProcess] = []
        commands: list[list[str]] = []
        all_ready = threading.Event()
        ready_count = 0
        ready_lock = threading.Lock()

        def popen(command, **_kwargs):
            commands.append(command)
            if command[-1] == "build-for-testing":
                return self.complete_build()
            process = FakeProcess()
            if "NativeCompletionQAMockServer.py" in command[1]:
                fixtures.append(process)
            return process

        def cancel_after_both_fixtures_are_healthy(_port, _process, group):
            nonlocal ready_count
            with ready_lock:
                ready_count += 1
                if ready_count == 2:
                    all_ready.set()
                    group.cancel(signal.SIGINT)
            if not all_ready.wait(timeout=3):
                raise AssertionError("both shard fixtures did not become healthy")

        with (
            mock.patch.dict(os.environ, {dv.SIMCTL_JSON_ENV: saved_simctl}),
            mock.patch.object(ui, "port_available", return_value=True),
            mock.patch.object(ui.subprocess, "Popen", side_effect=popen),
            mock.patch.object(
                ui, "wait_for_fixture",
                side_effect=cancel_after_both_fixtures_are_healthy,
            ),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            code = ui.main(
                [
                    "--shards-per-device",
                    "2",
                    "--result-dir",
                    result,
                    "ios:mini",
                ]
            )

        self.assertEqual(code, 130)
        self.assertEqual(len(fixtures), 2)
        self.assertTrue(all(process.done for process in fixtures))
        self.assertFalse(
            any(command[1] == "test-without-building" for command in commands)
        )

    def test_spawn_after_cancel_raises_without_calling_popen(self):
        group = ui.ProcessGroup()
        group.cancel(signal.SIGINT)
        with mock.patch.object(ui.subprocess, "Popen") as popen:
            with self.assertRaises(ui.Cancelled):
                group.spawn(["unused"])
        popen.assert_not_called()

    def test_repeated_cancel_preserves_first_signal(self):
        group = ui.ProcessGroup()
        group.cancel(signal.SIGINT)
        group.cancel(signal.SIGTERM)
        self.assertTrue(group.stopped)
        self.assertEqual(group.signum, signal.SIGINT)

    def test_two_device_ports_reach_fixture_and_test_processes(self):
        result = self.prepare_run("two-device")
        calls: list[tuple[list[str], dict]] = []
        fixtures: list[FakeProcess] = []
        workers_ready = threading.Event()
        worker_count = 0
        workers_lock = threading.Lock()

        def popen(command, **kwargs):
            if command[-1] == "build-for-testing":
                return self.complete_build()
            calls.append((command, kwargs))
            process = FakeProcess()
            if "NativeCompletionQAMockServer.py" in command[1]:
                fixtures.append(process)
            if command[1] == "test-without-building" and kwargs["stdout"]:
                kwargs["stdout"].write("Executed 1 test, with 0 failures\n")
            return process

        def wait_for_fixture(_port, _process, _group):
            nonlocal worker_count
            with workers_lock:
                worker_count += 1
                if worker_count == 2:
                    workers_ready.set()
            if not workers_ready.wait(timeout=3):
                raise AssertionError("device workers did not run in parallel")

        with (
            mock.patch.object(ui, "port_available", return_value=True),
            mock.patch.object(ui.subprocess, "Popen", side_effect=popen),
            mock.patch.object(ui, "wait_for_fixture", side_effect=wait_for_fixture),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            code = ui.main(
                [
                    "--result-dir",
                    result,
                    "ios:mini",
                    "ipados:air",
                ]
            )
        self.assertEqual(code, 0)
        tests = {
            command[command.index("-destination") + 1].split("id=")[1]:
            kwargs["env"]["TEST_RUNNER_CALCO_FIXTURE_PORT"]
            for command, kwargs in calls
            if command[1] == "test-without-building"
        }
        self.assertEqual(tests, {"PHONE": "3932", "PAD": "3933"})
        fixture_ports = {
            command[command.index("--port") + 1]
            for command, _kwargs in calls
            if "NativeCompletionQAMockServer.py" in command[1]
        }
        self.assertEqual(fixture_ports, {"3932", "3933"})
        self.assertTrue(all(process.done for process in fixtures))

    def test_worker_spawn_failure_stops_its_fixture_before_return(self):
        result = self.prepare_run("worker-error")
        events: list[str] = []
        fixtures: dict[str, FakeProcess] = {}

        def popen(command, **_kwargs):
            if command[-1] == "build-for-testing":
                return self.complete_build()
            if "NativeCompletionQAMockServer.py" in command[1]:
                port = command[command.index("--port") + 1]
                events.append(f"fixture-spawn:{port}")
                fixture = FakeProcess(events=events)
                fixtures[port] = fixture
                return fixture
            if command[1] == "test-without-building":
                destination = command[command.index("-destination") + 1]
                if "id=PHONE" in destination:
                    events.append("test-spawn-failed:3932")
                    raise OSError("mock xcodebuild spawn failure")
                events.append("test-spawn:3933")
                return FakeProcess()
            raise AssertionError(command)

        stop_process = ui.stop_process
        wait_all = ui.ProcessGroup.wait_all

        def track_worker_stop(process):
            port = next(
                port for port, fixture in fixtures.items() if fixture is process
            )
            events.append(f"worker-stop:{port}")
            stop_process(process)

        def track_outer_wait(group, timeout_each=5):
            events.append("outer-wait")
            wait_all(group, timeout_each)

        with (
            mock.patch.object(ui, "port_available", return_value=True),
            mock.patch.object(ui.subprocess, "Popen", side_effect=popen),
            mock.patch.object(ui, "wait_for_fixture"),
            mock.patch.object(ui, "stop_process", side_effect=track_worker_stop),
            mock.patch.object(
                ui.ProcessGroup, "wait_all", new=track_outer_wait
            ),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            code = ui.main(
                ["--result-dir", result, "ios:mini", "ipados:air"]
            )
        self.assertEqual(code, 1)
        self.assertLess(
            events.index("test-spawn-failed:3932"),
            events.index("worker-stop:3932"),
        )
        self.assertLess(
            events.index("worker-stop:3932"), events.index("outer-wait")
        )
        self.assertTrue(all(fixture.done for fixture in fixtures.values()))

    def test_waiting_run_does_not_clean_or_build_until_lock_releases(self):
        result = os.path.join(self.temp.name, "waiting-run")
        self.prepare_run("waiting-run-cache")
        marker = os.path.join(ui.UI_TESTS_CACHE, "keep-until-unlocked")
        open(marker, "w").close()
        waiting = threading.Event()
        stderr = WaitingStream(waiting)
        stdout = io.StringIO()
        calls: list[list[str]] = []
        codes: list[int] = []
        held_lock = ui.lock_ui_cache(ui.ProcessGroup())

        def popen(command, **_kwargs):
            calls.append(command)
            return FakeProcess(1)

        thread = threading.Thread(
            target=lambda: codes.append(
                ui.main(["--clean", "--result-dir", result, "ios:mini"])
            ),
            daemon=True,
        )
        lock_released = False
        waited_for_lock = False
        state_unchanged_while_waiting = False
        try:
            with (
                mock.patch.object(ui, "port_available", return_value=True),
                mock.patch.object(ui.subprocess, "Popen", side_effect=popen),
                mock.patch.object(ui.signal, "signal", return_value=None),
                contextlib.redirect_stdout(stdout),
                contextlib.redirect_stderr(stderr),
            ):
                thread.start()
                waited_for_lock = waiting.wait(timeout=3)
                state_unchanged_while_waiting = (
                    thread.is_alive()
                    and not calls
                    and os.path.isfile(marker)
                    and os.path.isfile(
                        os.path.join(
                            ui.UI_TESTS_CACHE,
                            "Build",
                            "Products",
                            "stale.xctestrun",
                        )
                    )
                )
                ui.unlock_ui_cache(held_lock)
                lock_released = True
                thread.join(timeout=3)
        finally:
            if not lock_released:
                ui.unlock_ui_cache(held_lock)
                thread.join(timeout=3)

        self.assertTrue(waited_for_lock)
        self.assertTrue(state_unchanged_while_waiting)
        self.assertFalse(thread.is_alive())
        self.assertEqual(codes, [1])
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][-1], "build-for-testing")
        self.assertFalse(os.path.exists(marker))
        self.assertEqual(
            stderr.getvalue().count("waiting for another UI run to release"),
            1,
        )

    def test_cancellation_while_waiting_does_not_clean_or_build(self):
        result = os.path.join(self.temp.name, "cancelled-wait")
        self.prepare_run("cancelled-wait-cache")
        marker = os.path.join(ui.UI_TESTS_CACHE, "keep-while-cancelled")
        open(marker, "w").close()
        waiting = threading.Event()
        stderr = WaitingStream(waiting)
        stdout = io.StringIO()
        codes: list[int] = []
        groups: list[ui.ProcessGroup] = []
        held_lock = ui.lock_ui_cache(ui.ProcessGroup())
        original_group = ui.ProcessGroup

        def make_group():
            group = original_group()
            groups.append(group)
            return group

        thread = threading.Thread(
            target=lambda: codes.append(
                ui.main(["--clean", "--result-dir", result, "ios:mini"])
            ),
            daemon=True,
        )
        lock_released = False
        waited_for_lock = False
        exited_while_locked = False
        no_build_while_waiting = False
        try:
            with (
                mock.patch.object(ui, "port_available", return_value=True),
                mock.patch.object(ui.subprocess, "Popen") as popen,
                mock.patch.object(ui, "ProcessGroup", side_effect=make_group),
                mock.patch.object(ui.signal, "signal", return_value=None),
                contextlib.redirect_stdout(stdout),
                contextlib.redirect_stderr(stderr),
            ):
                thread.start()
                waited_for_lock = waiting.wait(timeout=3)
                if groups:
                    groups[0].cancel(signal.SIGINT)
                thread.join(timeout=1)
                exited_while_locked = not thread.is_alive()
                no_build_while_waiting = popen.call_count == 0
                ui.unlock_ui_cache(held_lock)
                lock_released = True
                thread.join(timeout=3)
        finally:
            if not lock_released:
                ui.unlock_ui_cache(held_lock)
                thread.join(timeout=3)

        self.assertTrue(waited_for_lock)
        self.assertTrue(exited_while_locked, "cancelled lock wait did not exit promptly")
        self.assertTrue(no_build_while_waiting)
        self.assertFalse(thread.is_alive())
        self.assertEqual(codes, [130])
        self.assertTrue(os.path.isfile(marker))
        self.assertTrue(
            os.path.isfile(
                os.path.join(
                    ui.UI_TESTS_CACHE,
                    "Build",
                    "Products",
                    "stale.xctestrun",
                )
            )
        )
        self.assertEqual(
            stderr.getvalue().count("waiting for another UI run to release"),
            1,
        )


if __name__ == "__main__":
    unittest.main()
