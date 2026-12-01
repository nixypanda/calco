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
        "an empty shard would run the entire suite. Reduce "
        "--shards-per-device or select more tests."
    )
