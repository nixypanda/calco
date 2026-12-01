#!/usr/bin/env python3
"""Build and run native critical UI journeys against isolated per-simulator fixtures."""

from __future__ import annotations

import argparse
import fcntl
import glob
import json
import math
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
TEST_SOURCE = os.path.join(
    REPO_ROOT, "frontend-ios", "UITests", "CalCoCriticalJourneysUITests.swift"
)
TIMINGS_FILE = os.path.join(
    REPO_ROOT, "frontend-ios", "scripts", "ui_test_timings.json"
)
OWNED_SIMULATOR_PREFIX = "CalCo UI "
OWNED_SIMULATOR_TOKENS = "|".join(
    re.escape(f"{target}-{label}")
    for target, labels in DEVICE_LABELS.items()
    for label in labels
)
OWNED_SIMULATOR_NAME = re.compile(
    rf"^{re.escape(OWNED_SIMULATOR_PREFIX)}"
    rf"(?:{OWNED_SIMULATOR_TOKENS}) (?:[2-9]|[1-9]\d+)$"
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
    shard: int
    tests: tuple[str, ...]

    @property
    def stem(self) -> str:
        return f"{self.target}-{self.label}-shard-{self.shard}"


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


def suite_test_methods(test_source: str = TEST_SOURCE) -> set[str]:
    try:
        with open(test_source, encoding="utf-8") as source:
            contents = source.read()
    except OSError as exc:
        raise UsageError(f"Could not read UI test source {test_source}: {exc}") from exc
    methods = set(re.findall(r"^\s*func\s+(test\w+)\s*\(", contents, re.MULTILINE))
    if not methods:
        raise UsageError(f"No test methods found in UI test source {test_source}.")
    return methods


def load_test_timings(
    timing_file: str = TIMINGS_FILE,
    test_source: str = TEST_SOURCE,
) -> dict:
    try:
        with open(timing_file, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise UsageError(f"Could not read UI test timings {timing_file}: {exc}") from exc

    if (
        not isinstance(data, dict)
        or data.get("schemaVersion") != 1
        or data.get("suite") != DEFAULT_TEST
        or not isinstance(data.get("deviceFamilies"), dict)
    ):
        raise UsageError(
            f"Unsupported UI test timing file {timing_file}; expected schema "
            "version 1 for " + DEFAULT_TEST + "."
        )

    source_methods = suite_test_methods(test_source)
    for family in ("ios", "ipados"):
        family_data = data["deviceFamilies"].get(family)
        timings = family_data.get("tests") if isinstance(family_data, dict) else None
        if not isinstance(timings, dict):
            raise UsageError(
                f"UI test timing file is missing deviceFamilies.{family}.tests."
            )
        timed_methods = set(timings)
        if timed_methods != source_methods:
            missing = sorted(source_methods - timed_methods)
            unexpected = sorted(timed_methods - source_methods)
            details = []
            if missing:
                details.append("missing timing entries: " + ", ".join(missing))
            if unexpected:
                details.append("no longer in source: " + ", ".join(unexpected))
            raise UsageError(
                f"UI test timing/source mismatch for {family}: "
                f"{'; '.join(details)}. Update {timing_file} after adding, "
                "removing, or renaming a test method."
            )
        numeric = []
        for method, duration in timings.items():
            if duration is None:
                continue
            if (
                isinstance(duration, bool)
                or not isinstance(duration, (int, float))
                or not math.isfinite(duration)
                or duration <= 0
            ):
                raise UsageError(
                    f"Invalid duration for {family}.{method} in {timing_file}; "
                    "use a positive number of seconds or null when not measured."
                )
            numeric.append(duration)
        if not numeric:
            raise UsageError(
                f"No measured {family} durations in {timing_file}; record at "
                "least one test before balancing shards."
            )
    return data


def select_test_methods(
    selectors: list[str], source_methods: set[str]
) -> list[str]:
    if not selectors or DEFAULT_TEST in selectors:
        return sorted(source_methods)

    selected = set()
    prefix = DEFAULT_TEST + "/"
    for selector in selectors:
        if not selector.startswith(prefix):
            raise UsageError(
                f"Only {DEFAULT_TEST} can be sharded; unsupported "
                f"--only-testing selector '{selector}'."
            )
        method = selector[len(prefix) :]
        if "/" in method or method not in source_methods:
            raise UsageError(
                f"Unknown critical UI test selector '{selector}'."
            )
        selected.add(method)
    if not selected:
        raise UsageError("No critical UI tests were selected.")
    return sorted(selected)


def assign_tests(
    methods: list[str],
    timings: dict,
    shard_count: int,
) -> list[tuple[str, ...]]:
    if shard_count < 1:
        raise UsageError("--shards-per-device must be at least 1.")
    if shard_count > len(methods):
        raise UsageError(shard_count_error(len(methods), shard_count))
    measured = [value for value in timings.values() if value is not None]
    average = sum(measured) / len(measured)
    duration = {
        method: timings[method] if timings[method] is not None else average
        for method in methods
    }
    assignments: list[list[str]] = [[] for _ in range(shard_count)]
    loads = [0.0] * shard_count
    for method in sorted(methods, key=lambda name: (-duration[name], name)):
        shard = min(range(shard_count), key=lambda index: (loads[index], index))
        assignments[shard].append(method)
        loads[shard] += duration[method]
    return [tuple(shard) for shard in assignments]


def shard_count_error(test_count: int, shard_count: int) -> str:
    test_label = "test" if test_count == 1 else "tests"
    return (
        f"--shards-per-device {shard_count} exceeds the {test_count} "
        f"selected UI {test_label}. Each shard must receive at least one test; "
        "reduce --shards-per-device or select more tests."
    )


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


def simulator_entries(data: dict) -> list[dict]:
    entries = []
    for runtime, devices in (data.get("devices") or {}).items():
        if not any(tag in runtime for tag in ("iOS", "iPadOS")):
            continue
        for device in devices:
            entries.append(
                {
                    "name": device.get("name", ""),
                    "udid": device.get("udid", ""),
                    "state": device.get("state", ""),
                    "runtime": runtime,
                    "deviceTypeIdentifier": device.get("deviceTypeIdentifier"),
                    "isAvailable": device.get("isAvailable", True),
                }
            )
    return entries


def simulator_by_udid(data: dict, udid: str) -> dict | None:
    return next(
        (device for device in simulator_entries(data) if device["udid"] == udid),
        None,
    )


def owned_clone_name(target: str, label: str, shard: int) -> str:
    return f"{OWNED_SIMULATOR_PREFIX}{target}-{label} {shard}"


def is_runner_owned_clone_name(name: str) -> bool:
    return OWNED_SIMULATOR_NAME.fullmatch(name) is not None


def resolve_shard_devices(
    target: str,
    label: str,
    shard_count: int,
    data: dict,
    dev_dir: str,
    dry_run: bool,
    clones: list[dict] | None = None,
) -> list[dict]:
    primary, note = resolve_device(target, label, data, udid_override=None)
    if note:
        print(f"Note: {note}")
    source = simulator_by_udid(data, primary["udid"])
    if (
        source is None
        or not source["deviceTypeIdentifier"]
        or not source["runtime"]
    ):
        raise UsageError(
            f"simctl did not report the device type and runtime for "
            f"{primary['name']} ({primary['udid']}); cannot create same-model "
            "shards."
        )

    resolved = [primary]
    for shard in range(2, shard_count + 1):
        name = owned_clone_name(target, label, shard)
        matches = [
            device for device in simulator_entries(data)
            if device["name"] == name
        ]
        if len(matches) > 1:
            raise UsageError(
                f"Multiple runner-owned simulators are named '{name}'; "
                "remove the duplicate manually before running."
            )
        if matches:
            clone = matches[0]
            if (
                not clone["isAvailable"]
                or clone["deviceTypeIdentifier"] != source["deviceTypeIdentifier"]
                or clone["runtime"] != source["runtime"]
            ):
                raise UsageError(
                    f"Runner-owned simulator '{name}' does not match the "
                    f"source model/runtime ({source['deviceTypeIdentifier']}, "
                    f"{source['runtime']}); remove or recreate it explicitly."
                )
        else:
            command = [
                "/usr/bin/xcrun",
                "simctl",
                "create",
                name,
                source["deviceTypeIdentifier"],
                source["runtime"],
            ]
            print(f"{'[dry-run] ' if dry_run else '+ '}{render(command)}")
            if dry_run:
                clone = {
                    **source,
                    "name": name,
                    "udid": f"planned-{target}-{label}-{shard}",
                    "state": "Shutdown",
                }
            else:
                created = subprocess.run(
                    command,
                    env=apple_env(dev_dir),
                    check=True,
                    capture_output=True,
                    text=True,
                )
                udid = created.stdout.strip()
                if not udid:
                    raise RuntimeError(
                        f"simctl create did not return a UDID for '{name}'."
                    )
                clone = {
                    **source,
                    "name": name,
                    "udid": udid,
                    "state": "Shutdown",
                }
        if clone["name"].startswith(OWNED_SIMULATOR_PREFIX) and clones is not None:
            clones.append(clone)
        resolved.append(clone)
    return resolved


def delete_runner_owned_clones(data: dict, dev_dir: str, dry_run: bool) -> bool:
    """Delete only explicitly requested simulators carrying our ownership prefix."""
    success = True
    env = apple_env(dev_dir)
    for device in simulator_entries(data):
        if not is_runner_owned_clone_name(device["name"]):
            continue
        if device["state"] == "Booted":
            shutdown = ["/usr/bin/xcrun", "simctl", "shutdown", device["udid"]]
            print(f"{'[dry-run] ' if dry_run else '+ '}{render(shutdown)}")
            if not dry_run:
                try:
                    subprocess.run(shutdown, env=env, check=True)
                except subprocess.SubprocessError as exc:
                    print(
                        f"error: could not shut down owned simulator "
                        f"{device['name']} ({device['udid']}): {exc}",
                        file=sys.stderr,
                    )
                    success = False
                    continue
        delete = ["/usr/bin/xcrun", "simctl", "delete", device["udid"]]
        print(f"{'[dry-run] ' if dry_run else '+ '}{render(delete)}")
        if not dry_run:
            try:
                subprocess.run(delete, env=env, check=True)
            except subprocess.SubprocessError as exc:
                print(
                    f"error: could not delete owned simulator "
                    f"{device['name']} ({device['udid']}): {exc}",
                    file=sys.stderr,
                )
                success = False
    return success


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


def print_shard_summary(
    run: DeviceRun,
    result_dir: str,
    outcome: tuple[int, str, float] | None,
) -> None:
    result_path = os.path.join(result_dir, f"{run.stem}.xcresult")
    if outcome is None:
        code, summary, elapsed = 1, "not run", None
    else:
        code, summary, elapsed = outcome
    status = "PASS" if code == 0 else "FAIL"
    elapsed_text = f"{elapsed:.1f}s" if elapsed is not None else "not-run"
    print(
        f"SHARD {run.token} #{run.shard} device='{run.device['name']}' "
        f"UDID={run.device['udid']} tests={len(run.tests)} "
        f"elapsed={elapsed_text} status={status} result={result_path}; {summary}"
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--base-port", type=int, default=DEFAULT_BASE_PORT)
    parser.add_argument("--result-dir")
    parser.add_argument("--clean", action="store_true")
    parser.add_argument("--shards-per-device", type=int, default=1)
    parser.add_argument(
        "--delete-clones",
        action="store_true",
        help=f"delete runner-owned simulators named with '{OWNED_SIMULATOR_PREFIX}'",
    )
    parser.add_argument("--only-testing", action="append", default=[])
    parser.add_argument("devices", nargs="+")
    args = parser.parse_args(argv)
    dry_run = args.dry_run or env_flag_is_true(DRY_RUN_ENV)
    group = ProcessGroup()
    previous_handlers = {
        signum: signal.signal(
            signum, lambda received, _frame: group.cancel(received)
        )
        for signum in (signal.SIGINT, signal.SIGTERM)
    }
    started = time.monotonic()
    runs: list[DeviceRun] = []
    cache_lock = None
    dev_dir: str | None = None
    cleanup_done = False
    cleanup_failed = False

    def interrupted() -> int:
        print(
            "Interrupted; child processes and fixtures stopped.",
            file=sys.stderr,
        )
        return 128 + (group.signum or signal.SIGINT)

    def cleanup_clones() -> bool:
        nonlocal cleanup_done, cleanup_failed
        if cleanup_done or not args.delete_clones or dev_dir is None:
            return not cleanup_failed
        if not dry_run and cache_lock is None:
            return True
        cleanup_done = True
        try:
            clone_data = simctl_devices(
                dev_dir,
                os.environ.get(dv.SIMCTL_JSON_ENV),
            )
            if not delete_runner_owned_clones(clone_data, dev_dir, dry_run):
                print(
                    "error: could not clean runner-owned simulators",
                    file=sys.stderr,
                )
                cleanup_failed = True
        except (UsageError, OSError, subprocess.SubprocessError) as exc:
            print(
                f"error: could not clean runner-owned simulators: {exc}",
                file=sys.stderr,
            )
            cleanup_failed = True
        return not cleanup_failed

    try:
        dev_dir = developer_dir()
        skip = audited_pins_match()
        if args.shards_per_device < 1:
            raise UsageError("--shards-per-device must be at least 1.")
        parsed_tokens = [parse_token(token) for token in args.devices]
        if len(set(args.devices)) != len(args.devices):
            raise UsageError("Each device token may be specified only once.")
        timing_data = load_test_timings()
        selected_tests = select_test_methods(
            args.only_testing, suite_test_methods()
        )
        if args.shards_per_device > len(selected_tests):
            raise UsageError(
                shard_count_error(
                    len(selected_tests),
                    args.shards_per_device,
                )
            )
        ports = assign_ports(
            args.base_port,
            len(parsed_tokens) * args.shards_per_device,
        )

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
        if not dry_run:
            cache_lock = lock_ui_cache(group)
        data = simctl_devices(dev_dir, os.environ.get(dv.SIMCTL_JSON_ENV))
        if not dry_run:
            for port in ports:
                if not port_available(port):
                    raise UsageError(
                        f"Fixture port {port} is already in use on 127.0.0.1."
                    )

        env = apple_env(dev_dir)
        seen = set()
        port_index = 0
        for token, (target, label) in zip(args.devices, parsed_tokens):
            family_timings = timing_data["deviceFamilies"][target]["tests"]
            assignments = assign_tests(
                selected_tests,
                family_timings,
                args.shards_per_device,
            )
            devices = resolve_shard_devices(
                target,
                label,
                args.shards_per_device,
                data,
                dev_dir,
                dry_run,
            )
            for shard, (device, tests) in enumerate(
                zip(devices, assignments),
                start=1,
            ):
                if device["udid"] in seen:
                    raise UsageError(
                        "Device tokens resolve to the same simulator UDID "
                        f"{device['udid']}."
                    )
                seen.add(device["udid"])
                runs.append(
                    DeviceRun(
                        token,
                        target,
                        label,
                        device,
                        ports[port_index],
                        shard,
                        tests,
                    )
                )
                port_index += 1

        for run in runs:
            if run.device["state"] != "Booted":
                boot = ["/usr/bin/xcrun", "simctl", "boot", run.device["udid"]]
                print(f"{'[dry-run] ' if dry_run else '+ '}{render(boot)}")
                if not dry_run:
                    subprocess.run(boot, env=env, check=True)
                    if group.stopped:
                        return interrupted()
                    bootstatus = [
                        "/usr/bin/xcrun",
                        "simctl",
                        "bootstatus",
                        run.device["udid"],
                        "-b",
                    ]
                    print(f"+ {render(bootstatus)}")
                    subprocess.run(bootstatus, env=env, check=True)
            selectors = [
                f"{DEFAULT_TEST}/{method}" for method in run.tests
            ]
            fixture_command = [
                sys.executable,
                FIXTURE,
                "--port",
                str(run.port),
            ]
            test = test_command("<xctestrun>", run, result_dir, selectors)
            print(
                f"{run.token} shard={run.shard} device='{run.device['name']}' "
                f"UDID={run.device['udid']} port={run.port} "
                f"tests={len(run.tests)}: {', '.join(run.tests)}"
            )
            print(
                f"  env TEST_RUNNER_CALCO_FIXTURE_PORT={run.port} "
                f"{render(test)}"
            )
            print(f"  fixture: {render(fixture_command)}")
        if dry_run:
            return 0 if cleanup_clones() else 1

        if group.stopped:
            return interrupted()

        os.makedirs(result_dir, exist_ok=True)
        if group.stopped:
            return interrupted()
        if args.clean:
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
                build,
                env=env,
                stdout=log,
                stderr=subprocess.STDOUT,
            )
            build_code = build_process.wait()
        print(f"Build time: {time.monotonic() - build_started:.1f}s")
        if group.stopped:
            return interrupted()
        if build_code:
            with open(build_log, encoding="utf-8", errors="replace") as log:
                print("".join(log.readlines()[-40:]), file=sys.stderr)
            for run in runs:
                print_shard_summary(run, result_dir, None)
            print(f"UI test run elapsed: {time.monotonic() - started:.1f}s")
            return 1

        xctestrun = find_xctestrun(UI_TESTS_CACHE)
        outcomes: dict[str, tuple[int, str, float]] = {}
        errors: list[Exception] = []

        def run_device(run: DeviceRun) -> None:
            worker_started = time.monotonic()
            fixture_log = open(
                os.path.join(result_dir, f"{run.stem}.fixture.log"),
                "w",
                encoding="utf-8",
            )
            process = None
            try:
                fixture_command = [
                    sys.executable,
                    FIXTURE,
                    "--port",
                    str(run.port),
                ]
                process = group.spawn(
                    fixture_command,
                    stdout=fixture_log,
                    stderr=subprocess.STDOUT,
                )
                wait_for_fixture(run.port, process, group)
                selectors = [
                    f"{DEFAULT_TEST}/{method}" for method in run.tests
                ]
                command = test_command(
                    xctestrun,
                    run,
                    result_dir,
                    selectors,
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
                outcomes[run.stem] = (
                    code,
                    summary_line(log_path),
                    time.monotonic() - worker_started,
                )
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
        if errors:
            for error in errors:
                print(f"error: {error}", file=sys.stderr)
        for run in runs:
            print_shard_summary(
                run,
                result_dir,
                outcomes.get(run.stem),
            )
        elapsed = time.monotonic() - started
        print(f"UI test run elapsed: {elapsed:.1f}s")
        cleanup_clones()
        if group.signum is not None:
            return interrupted()
        return (
            0
            if len(outcomes) == len(runs)
            and all(code == 0 for code, _, _ in outcomes.values())
            and not errors
            and not cleanup_failed
            else 1
        )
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
        cleanup_clones()
        if cache_lock is not None:
            unlock_ui_cache(cache_lock)
        for signum, handler in previous_handlers.items():
            signal.signal(signum, handler)


if __name__ == "__main__":
    sys.exit(main())
