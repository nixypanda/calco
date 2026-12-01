"""Unit tests for the UI runner; no simulator, fixture, or network is used."""

from __future__ import annotations

import contextlib
import io
import json
import os
import signal
import tempfile
import threading
import unittest
from unittest import mock

import dev_simulator as dv
import ui_test as ui


def simctl_file(folder: str) -> str:
    path = os.path.join(folder, "devices.json")
    devices = {
        "com.apple.CoreSimulator.SimRuntime.iOS-26-5": [
            {"name": "iPhone 13 mini", "udid": "PHONE", "state": "Booted"},
            {
                "name": "iPad mini (A17 Pro)",
                "udid": "PAD",
                "state": "Booted",
            },
        ]
    }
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
        invalid = ("watch:mini", "ios:bogus", "iosmini", "ios:mini:extra")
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
        run = ui.DeviceRun("ios:mini", "ios", "mini", {"udid": "PHONE"}, 3933)
        command = ui.test_command("/x/test.xctestrun", run, "/r", ["A/B", "C/D"])
        self.assertIn("-only-testing:A/B", command)
        self.assertIn("-only-testing:C/D", command)
        self.assertIn("platform=iOS Simulator,id=PHONE", command)
        self.assertEqual(
            command[command.index("-derivedDataPath") + 1],
            "/r/ios-mini-dd",
        )
        self.assertEqual(
            command[command.index("-resultBundlePath") + 1],
            "/r/ios-mini.xcresult",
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


class MainTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.simctl = simctl_file(self.temp.name)
        build = os.path.join(self.temp.name, "build")
        cache = os.path.join(build, "ui-tests")
        lock = os.path.join(build, ".ui-tests.lock")
        self.cache_patch = mock.patch.object(ui, "UI_TESTS_CACHE", cache)
        self.lock_patch = mock.patch.object(ui, "UI_TESTS_LOCK", lock)
        self.cache_patch.start()
        self.lock_patch.start()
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

    def test_duplicate_udid_is_rejected(self):
        err = io.StringIO()
        duplicate = ({"name": "iPhone 13 mini", "udid": "SAME",
                      "state": "Booted"}, "")
        with mock.patch.object(ui, "resolve_device", return_value=duplicate):
            with contextlib.redirect_stderr(err):
                code = ui.main(["--dry-run", "ios:mini", "ios:mini"])
        self.assertEqual(code, 2)
        self.assertIn("same simulator UDID", err.getvalue())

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
        self.assertTrue(os.path.isfile(ui.UI_TESTS_LOCK))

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
                    "ipados:mini",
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

        with (
            mock.patch.object(ui, "port_available", return_value=True),
            mock.patch.object(ui.subprocess, "Popen", side_effect=popen),
            mock.patch.object(ui, "wait_for_fixture"),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            code = ui.main(
                [
                    "--result-dir",
                    result,
                    "ios:mini",
                    "ipados:mini",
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
                ["--result-dir", result, "ios:mini", "ipados:mini"]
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

    def test_invocations_serialize_but_device_workers_remain_parallel(self):
        first_result = os.path.join(self.temp.name, "first-run")
        second_result = os.path.join(self.temp.name, "second-run")
        first_workers_ready = threading.Event()
        release_first = threading.Event()
        second_worker_started = threading.Event()
        second_lock_attempted = threading.Event()
        counts_lock = threading.Lock()
        first_worker_count = 0
        build_runs: list[str] = []
        errors: list[BaseException] = []

        def popen(command, **kwargs):
            if command[-1] == "build-for-testing":
                build_runs.append(command[command.index("-derivedDataPath") + 1])
                return self.complete_build()
            if command[1] == "test-without-building" and kwargs["stdout"]:
                kwargs["stdout"].write("Executed 1 test, with 0 failures\n")
            return FakeProcess()

        def wait_for_fixture(port, _process, _group):
            nonlocal first_worker_count
            if port in (3932, 3933):
                with counts_lock:
                    first_worker_count += 1
                    if first_worker_count == 2:
                        first_workers_ready.set()
                if not first_workers_ready.wait(timeout=3):
                    raise AssertionError("device workers did not run in parallel")
                if not release_first.wait(timeout=3):
                    raise AssertionError("first run was not released")
            else:
                second_worker_started.set()

        original_lock = ui.lock_ui_cache

        def track_lock():
            if threading.current_thread().name == "second-run":
                second_lock_attempted.set()
            return original_lock()

        def invoke(name, argv):
            try:
                code = ui.main(argv)
                if code != 0:
                    errors.append(AssertionError(f"{name} exited {code}"))
            except BaseException as exc:
                errors.append(exc)

        with (
            mock.patch.object(ui, "port_available", return_value=True),
            mock.patch.object(ui.subprocess, "Popen", side_effect=popen),
            mock.patch.object(ui, "wait_for_fixture", side_effect=wait_for_fixture),
            mock.patch.object(ui, "lock_ui_cache", side_effect=track_lock),
            mock.patch.object(ui.signal, "signal", return_value=None),
        ):
            first = threading.Thread(
                name="first-run",
                target=invoke,
                args=(
                    "first",
                    [
                        "--result-dir",
                        first_result,
                        "ios:mini",
                        "ipados:mini",
                    ],
                ),
            )
            second = threading.Thread(
                name="second-run",
                target=invoke,
                args=(
                    "second",
                    [
                        "--base-port",
                        "4000",
                        "--result-dir",
                        second_result,
                        "ios:mini",
                    ],
                ),
            )
            first.start()
            self.assertTrue(first_workers_ready.wait(timeout=3))
            second.start()
            self.assertTrue(second_lock_attempted.wait(timeout=3))
            self.assertEqual(len(build_runs), 1)
            self.assertFalse(second_worker_started.is_set())
            release_first.set()
            first.join(timeout=5)
            second.join(timeout=5)

        self.assertFalse(first.is_alive())
        self.assertFalse(second.is_alive())
        self.assertEqual(errors, [])
        self.assertEqual(build_runs, [ui.UI_TESTS_CACHE, ui.UI_TESTS_CACHE])
        self.assertTrue(second_worker_started.is_set())


if __name__ == "__main__":
    unittest.main()
