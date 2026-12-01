#!/usr/bin/env python3
"""Build and run native critical UI journeys against isolated per-simulator fixtures."""

from __future__ import annotations

import argparse
import fcntl
import glob
import json
import os
import re
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import uuid
from dataclasses import dataclass

import dev_simulator as dv
from dev_simulator import (
    DEVICE_LABELS,
    LOCKFILE_FLAG,
    MACRO_SKIP_FLAG,
    PROJECT,
    REPO_ROOT,
    UsageError,
    apple_env,
    audited_pins_match,
    developer_dir,
    env_flag_is_true,
    resolve_device,
    simctl_devices,
)

SCHEME = "CalCo-E2E"
DEFAULT_BASE_PORT = 3932
DRY_RUN_ENV = "CALCO_UI_TEST_DRY_RUN"
DEFAULT_TEST = "CalCoUITests/CalCoCriticalJourneysUITests"
UI_TESTS_BUILD_DIR = os.path.join(REPO_ROOT, "frontend-ios", "build")
UI_TESTS_CACHE = os.path.join(UI_TESTS_BUILD_DIR, "ui-tests")
UI_TESTS_LOCK = os.path.join(UI_TESTS_BUILD_DIR, ".ui-tests.lock")
FIXTURE = os.path.join(
    REPO_ROOT, "frontend-ios", "UITests", "NativeCompletionQAMockServer.py"
)
VALID_TOKENS = ", ".join(
    f"{target}:{label}"
    for target, labels in DEVICE_LABELS.items()
    for label in labels
)


class Cancelled(Exception):
    """Raised when a process cannot be spawned after cancellation."""


class ProcessGroup:
    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._stop = threading.Event()
        self._procs: list[subprocess.Popen] = []
        self.signum: int | None = None

    @property
    def stopped(self) -> bool:
        return self._stop.is_set()

    def spawn(self, command: list[str], **popen_kwargs) -> subprocess.Popen:
        with self._lock:
            if self._stop.is_set():
                raise Cancelled()
            process = subprocess.Popen(command, **popen_kwargs)
            self._procs.append(process)
        if self._stop.is_set():
            self._terminate(process)
        return process

    @staticmethod
    def _terminate(process: subprocess.Popen) -> None:
        if process.poll() is None:
            try:
                process.terminate()
            except OSError:
                pass

    def cancel(self, signum: int | None = None) -> None:
        with self._lock:
            self._stop.set()
            if self.signum is None and signum is not None:
                self.signum = signum
            processes = list(self._procs)
        for process in processes:
            self._terminate(process)

    def wait_all(self, timeout_each: float = 5) -> None:
        with self._lock:
            processes = list(self._procs)
        for process in processes:
            self._terminate(process)
            try:
                process.wait(timeout=timeout_each)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


@dataclass(frozen=True)
class DeviceRun:
    token: str
    target: str
    label: str
    device: dict
    port: int

    @property
    def stem(self) -> str:
        return f"{self.target}-{self.label}"


def parse_token(token: str) -> tuple[str, str]:
    parts = token.split(":")
    if (
        len(parts) != 2
        or parts[0] not in DEVICE_LABELS
        or parts[1] not in DEVICE_LABELS[parts[0]]
    ):
        raise UsageError(
            f"Invalid device token '{token}'. Valid tokens: {VALID_TOKENS}"
        )
    return parts[0], parts[1]


def assign_ports(base_port: int, count: int) -> list[int]:
    ports = list(range(base_port, base_port + count))
    if any(port < 1024 or port > 65535 for port in ports):
        raise UsageError("Fixture ports must all be in 1024...65535.")
    return ports


def build_command(derived_data: str, skip: bool) -> list[str]:
    command = [
        "/usr/bin/xcodebuild",
        "-project",
        PROJECT,
        "-scheme",
        SCHEME,
        "-configuration",
        "Test",
        "-destination",
        "generic/platform=iOS Simulator",
        "-derivedDataPath",
        derived_data,
    ]
    if skip:
        command += [LOCKFILE_FLAG, MACRO_SKIP_FLAG]
    return command + ["build-for-testing"]


def test_command(
    xctestrun: str,
    run: DeviceRun,
    result_dir: str,
    only_testing: list[str],
) -> list[str]:
    return [
        "/usr/bin/xcodebuild",
        "test-without-building",
        "-xctestrun",
        xctestrun,
        "-destination",
        f"platform=iOS Simulator,id={run.device['udid']}",
        "-derivedDataPath",
        os.path.join(result_dir, f"{run.stem}-dd"),
        "-resultBundlePath",
        os.path.join(result_dir, f"{run.stem}.xcresult"),
        "-parallel-testing-enabled",
        "NO",
        *[f"-only-testing:{item}" for item in only_testing],
    ]


def render(command: list[str]) -> str:
    return shlex.join(command)


def find_xctestrun(derived_data: str) -> str:
    matches = glob.glob(
        os.path.join(derived_data, "Build", "Products", "*.xctestrun")
    )
    if len(matches) != 1:
        raise RuntimeError(
            f"Expected exactly one .xctestrun under "
            f"{derived_data}/Build/Products; found {len(matches)}."
        )
    return matches[0]


def remove_stale_xctestrun(derived_data: str) -> None:
    products = os.path.join(derived_data, "Build", "Products")
    for path in glob.glob(os.path.join(products, "*.xctestrun")):
        os.remove(path)


def clean_ui_cache(cache_path: str) -> None:
    repo_root = os.path.abspath(REPO_ROOT)
    frontend_ios = os.path.join(repo_root, "frontend-ios")
    build_dir = os.path.join(frontend_ios, "build")
    expected_cache = os.path.join(build_dir, "ui-tests")
    expected_real_cache = os.path.join(
        os.path.realpath(repo_root), "frontend-ios", "build", "ui-tests"
    )
    requested_cache = os.path.abspath(cache_path)
    if (
        requested_cache != expected_cache
        or os.path.realpath(requested_cache) != expected_real_cache
        or any(
            os.path.islink(path)
            for path in (frontend_ios, build_dir, expected_cache)
        )
    ):
        raise RuntimeError(
            f"Refusing to clean UI-test cache outside {expected_cache} "
            "or through a symlink."
        )
    if os.path.exists(expected_cache):
        shutil.rmtree(expected_cache)


def lock_ui_cache(group: ProcessGroup):
    lock_dir = os.path.dirname(UI_TESTS_LOCK)
    if lock_dir:
        os.makedirs(lock_dir, exist_ok=True)
    lock = open(UI_TESTS_LOCK, "a", encoding="utf-8")
    acquired = False
    waiting = False
    try:
        while True:
            if group.stopped:
                raise Cancelled()
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                acquired = True
            except BlockingIOError:
                if not waiting:
                    print(
                        "waiting for another UI run to release "
                        f"{UI_TESTS_LOCK}",
                        file=sys.stderr,
                    )
                    waiting = True
                time.sleep(0.1)
                continue
            if group.stopped:
                raise Cancelled()
            return lock
    except BaseException:
        if acquired:
            fcntl.flock(lock, fcntl.LOCK_UN)
        lock.close()
        raise


def unlock_ui_cache(lock) -> None:
    try:
        fcntl.flock(lock, fcntl.LOCK_UN)
    finally:
        lock.close()


def summary_line(log_path: str) -> str:
    try:
        with open(log_path, encoding="utf-8", errors="replace") as handle:
            matches = [
                line.strip()
                for line in handle
                if re.search(r"Executed \d+ tests?, with \d+ failures?", line)
            ]
        return matches[-1] if matches else "Executed test summary not found"
    except OSError:
        return "Executed test summary not found"


def port_available(port: int) -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.settimeout(0.25)
        return sock.connect_ex(("127.0.0.1", port)) != 0


def wait_for_fixture(
    port: int, process: subprocess.Popen, group: ProcessGroup
) -> None:
    deadline = time.monotonic() + 15
    url = f"http://127.0.0.1:{port}/__qa/health"
    while time.monotonic() < deadline:
        if group.stopped:
            raise Cancelled()
        if process.poll() is not None:
            raise RuntimeError(
                f"Fixture on port {port} exited before becoming healthy."
            )
        try:
            with urllib.request.urlopen(url, timeout=1) as response:
                payload = json.loads(response.read())
                if response.status == 200 and payload.get(
                    "fixture"
                ) == "native-completion-qa":
                    if group.stopped:
                        raise Cancelled()
                    return
        except (OSError, urllib.error.URLError, json.JSONDecodeError):
            pass
        time.sleep(0.25)
    if group.stopped:
        raise Cancelled()
    raise RuntimeError(
        f"Fixture on port {port} did not become healthy within 15 seconds."
    )


def stop_process(process: subprocess.Popen) -> None:
    if process.poll() is None:
        try:
            process.terminate()
        except OSError:
            pass
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()


def planned_result_dir() -> str:
    return os.path.join(tempfile.gettempdir(), f"calco-ui-{uuid.uuid4().hex}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--base-port", type=int, default=DEFAULT_BASE_PORT)
    parser.add_argument("--result-dir")
    parser.add_argument("--clean", action="store_true")
    parser.add_argument("--only-testing", action="append", default=[])
    parser.add_argument("devices", nargs="+")
    args = parser.parse_args(argv)
    dry_run = args.dry_run or env_flag_is_true(DRY_RUN_ENV)
    only_testing = args.only_testing or [DEFAULT_TEST]
    group = ProcessGroup()
    previous_handlers = {
        signum: signal.signal(
            signum, lambda received, _frame: group.cancel(received)
        )
        for signum in (signal.SIGINT, signal.SIGTERM)
    }

    def interrupted() -> int:
        print(
            "Interrupted; child processes and fixtures stopped.",
            file=sys.stderr,
        )
        return 128 + (group.signum or signal.SIGINT)

    try:
        dev_dir = developer_dir()
        skip = audited_pins_match()
        parsed_tokens = [parse_token(token) for token in args.devices]
        ports = assign_ports(args.base_port, len(parsed_tokens))
        data = simctl_devices(dev_dir, os.environ.get(dv.SIMCTL_JSON_ENV))
        runs = []
        seen = set()
        for token, pair, port in zip(args.devices, parsed_tokens, ports):
            target, label = pair
            device, _ = resolve_device(
                target, label, data, udid_override=None
            )
            if device["udid"] in seen:
                raise UsageError(
                    "Device tokens resolve to the same simulator UDID "
                    f"{device['udid']}."
                )
            seen.add(device["udid"])
            runs.append(DeviceRun(token, target, label, device, port))

        if args.result_dir:
            result_dir = args.result_dir
        elif dry_run:
            result_dir = planned_result_dir()
        else:
            result_dir = tempfile.mkdtemp(prefix="calco-ui-")
        if glob.glob(os.path.join(result_dir, "*.xcresult")):
            raise UsageError(
                f"Result directory already contains an .xcresult: {result_dir}"
            )
        print(f"Result directory: {result_dir}")
        print(f"UI test cache: {UI_TESTS_CACHE}")
        build = build_command(UI_TESTS_CACHE, skip)
        print(f"Build: {render(build)}")
        for run in runs:
            fixture_command = [
                sys.executable, FIXTURE, "--port", str(run.port)
            ]
            test = test_command("<xctestrun>", run, result_dir, only_testing)
            print(f"{run.token} UDID={run.device['udid']} port={run.port}")
            print(
                f"  env TEST_RUNNER_CALCO_FIXTURE_PORT={run.port} "
                f"{render(test)}"
            )
            print(f"  fixture: {render(fixture_command)}")
        if dry_run:
            return 0

        for run in runs:
            if not port_available(run.port):
                raise UsageError(
                    f"Fixture port {run.port} is already in use on 127.0.0.1."
                )
        env = apple_env(dev_dir)
        for run in runs:
            if group.stopped:
                return interrupted()
            if run.device["state"] != "Booted":
                subprocess.run(
                    ["/usr/bin/xcrun", "simctl", "boot", run.device["udid"]],
                    env=env,
                    check=True,
                )
                if group.stopped:
                    return interrupted()
                subprocess.run(
                    [
                        "/usr/bin/xcrun",
                        "simctl",
                        "bootstatus",
                        run.device["udid"],
                        "-b",
                    ],
                    env=env,
                    check=True,
                )
        if group.stopped:
            return interrupted()

        os.makedirs(result_dir, exist_ok=True)
        cache_lock = lock_ui_cache(group)
        try:
            if group.stopped:
                return interrupted()
            if args.clean:
                if group.stopped:
                    return interrupted()
                clean_ui_cache(UI_TESTS_CACHE)
            if group.stopped:
                return interrupted()
            os.makedirs(UI_TESTS_CACHE, exist_ok=True)
            if group.stopped:
                return interrupted()
            remove_stale_xctestrun(UI_TESTS_CACHE)

            build_log = os.path.join(result_dir, "build.log")
            build_started = time.monotonic()
            with open(build_log, "w", encoding="utf-8") as log:
                build_process = group.spawn(
                    build, env=env, stdout=log, stderr=subprocess.STDOUT
                )
                build_code = build_process.wait()
            print(f"Build time: {time.monotonic() - build_started:.1f}s")
            if group.stopped:
                return interrupted()
            if build_code:
                with open(build_log, encoding="utf-8", errors="replace") as log:
                    print("".join(log.readlines()[-40:]), file=sys.stderr)
                return 1

            xctestrun = find_xctestrun(UI_TESTS_CACHE)
            outcomes: dict[str, tuple[int, str]] = {}
            errors: list[Exception] = []

            def run_device(run: DeviceRun) -> None:
                fixture_log = open(
                    os.path.join(result_dir, f"{run.stem}.fixture.log"),
                    "w",
                    encoding="utf-8",
                )
                process = None
                try:
                    fixture_command = [
                        sys.executable, FIXTURE, "--port", str(run.port)
                    ]
                    process = group.spawn(
                        fixture_command,
                        stdout=fixture_log,
                        stderr=subprocess.STDOUT,
                    )
                    wait_for_fixture(run.port, process, group)
                    command = test_command(
                        xctestrun, run, result_dir, only_testing
                    )
                    test_env = apple_env(dev_dir)
                    test_env["TEST_RUNNER_CALCO_FIXTURE_PORT"] = str(run.port)
                    log_path = os.path.join(result_dir, f"{run.stem}.log")
                    with open(log_path, "w", encoding="utf-8") as log:
                        child = group.spawn(
                            command,
                            env=test_env,
                            stdout=log,
                            stderr=subprocess.STDOUT,
                        )
                        code = child.wait()
                    outcomes[run.token] = (code, summary_line(log_path))
                except Cancelled:
                    pass
                except Exception as exc:
                    errors.append(exc)
                finally:
                    if process is not None:
                        stop_process(process)
                    fixture_log.close()

            threads = [
                threading.Thread(target=run_device, args=(run,), daemon=False)
                for run in runs
            ]
            for thread in threads:
                thread.start()
            while any(thread.is_alive() for thread in threads):
                for thread in threads:
                    thread.join(timeout=0.2)
            if group.signum is not None:
                return interrupted()
            if errors:
                for error in errors:
                    print(f"error: {error}", file=sys.stderr)
            for run in runs:
                code, summary = outcomes.get(
                    run.token, (1, "Executed test summary not found")
                )
                result_path = os.path.join(result_dir, f"{run.stem}.xcresult")
                print(
                    f"{run.token} UDID={run.device['udid']} port={run.port} "
                    f"exit={code}; {summary}; result={result_path}"
                )
            return (
                0
                if len(outcomes) == len(runs)
                and all(code == 0 for code, _ in outcomes.values())
                and not errors
                else 1
            )
        finally:
            unlock_ui_cache(cache_lock)
    except UsageError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except Cancelled:
        return interrupted()
    except (RuntimeError, OSError, subprocess.SubprocessError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    finally:
        group.wait_all()
        for signum, handler in previous_handlers.items():
            signal.signal(signum, handler)


if __name__ == "__main__":
    sys.exit(main())
