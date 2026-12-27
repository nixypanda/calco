"""Pure discovery, validation, and balancing for native UI-test shards."""

from __future__ import annotations

import json
import math
import os
import re

from dev_simulator import REPO_ROOT, UsageError

DEFAULT_TEST = "CalCoUITests/CalCoCriticalJourneysUITests"
TEST_SOURCE = os.path.join(
    REPO_ROOT, "frontend-ios", "UITests", "CalCoCriticalJourneysUITests.swift"
)
# Evidence captures: opt-in only, so they never join a default run and have no
# timing entries.
CAPTURE_TEST = "CalCoUITests/CalCoVisualCaptureUITests"
CAPTURE_SOURCE = os.path.join(
    REPO_ROOT, "frontend-ios", "UITests", "CalCoVisualCaptureUITests.swift"
)
TIMINGS_FILE = os.path.join(
    REPO_ROOT, "frontend-ios", "scripts", "ui_test_timings.json"
)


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
    selectors: list[str],
    source_methods: set[str],
    capture_methods: set[str] = frozenset(),
) -> list[str]:
    """Return full selectors for the critical and capture tests to run."""
    critical = {f"{DEFAULT_TEST}/{method}" for method in source_methods}
    captures = {f"{CAPTURE_TEST}/{method}" for method in capture_methods}
    if not selectors:
        return sorted(critical)

    selected = set()
    for selector in selectors:
        if selector == DEFAULT_TEST:
            selected |= critical
        elif selector in critical or selector in captures:
            selected.add(selector)
        elif selector.startswith(f"{DEFAULT_TEST}/"):
            raise UsageError(f"Unknown critical UI test selector '{selector}'.")
        elif selector == CAPTURE_TEST or selector.startswith(f"{CAPTURE_TEST}/"):
            raise UsageError(
                f"Unknown visual capture selector '{selector}'; select one of: "
                + ", ".join(sorted(captures))
            )
        else:
            raise UsageError(
                f"Only {DEFAULT_TEST} and {CAPTURE_TEST} are supported; "
                f"unsupported --only-testing selector '{selector}'."
            )
    return sorted(selected)


# More simulators at once starve the host and slow every journey down. iPads
# are heavier: with six, a full run took five minutes and journeys timed out.
MAX_PARALLEL_SIMULATORS = 6
FULL_RUN_SHARDS = {"ios": 6, "ipados": 4}


def default_shard_count(family: str, selectors: list[str]) -> int:
    return 1 if selectors else FULL_RUN_SHARDS[family]


def run_batches(runs: list) -> list[list]:
    """Run devices together when they fit on the host, else one by one."""
    if len(runs) <= MAX_PARALLEL_SIMULATORS:
        return [runs]
    by_token: dict[str, list] = {}
    for run in runs:
        by_token.setdefault(run.token, []).append(run)
    return list(by_token.values())


def tests_for_family(
    selected: list[str], family: str, selectors: list[str]
) -> list[str]:
    """Drop iPad journeys on iPhone, where they only launch and skip."""
    if family != "ios":
        return selected
    return [
        test
        for test in selected
        if not test.endswith("OnIPad") or test in selectors
    ]


def is_capture_selector(selector: str) -> bool:
    return selector.startswith(f"{CAPTURE_TEST}/")


def assign_tests(
    selectors: list[str],
    timings: dict,
    shard_count: int,
) -> list[tuple[str, ...]]:
    if shard_count < 1:
        raise UsageError("--shards-per-device must be at least 1.")
    if shard_count > len(selectors):
        raise UsageError(shard_count_error(len(selectors), shard_count))
    measured = [value for value in timings.values() if value is not None]
    average = sum(measured) / len(measured)
    duration = {}
    for selector in selectors:
        measured_time = timings.get(selector.rsplit("/", 1)[-1])
        duration[selector] = average if measured_time is None else measured_time
    assignments: list[list[str]] = [[] for _ in range(shard_count)]
    loads = [0.0] * shard_count
    for selector in sorted(selectors, key=lambda name: (-duration[name], name)):
        shard = min(range(shard_count), key=lambda index: (loads[index], index))
        assignments[shard].append(selector)
        loads[shard] += duration[selector]
    return [tuple(shard) for shard in assignments]


def shard_count_error(test_count: int, shard_count: int) -> str:
    test_label = "test" if test_count == 1 else "tests"
    return (
        f"--shards-per-device {shard_count} exceeds the {test_count} "
        f"selected UI {test_label}. Each shard must receive at least one test; "
        "an empty shard would run the entire suite. Reduce "
        "--shards-per-device or select more tests."
    )
