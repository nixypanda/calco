#!/usr/bin/env python3
"""Run the native unit suite (CalCoTests) on one simulator, formatted by xcbeautify."""

from __future__ import annotations

import argparse
import os
import re
import shlex
import shutil
import subprocess
import sys
from pathlib import Path

import dev_simulator as native
from ui_test import parse_token

TARGET = "CalCoTests"
DERIVED_DATA = os.path.join(native.REPO_ROOT, "frontend-ios", "build", "unit-tests")


def selector(value: str) -> str:
    """Expand `Suite[/test()]` to a full selector, keeping UI targets out."""
    if value == TARGET or value.startswith(f"{TARGET}/"):
        return value
    if value.startswith("CalCoUITests"):
        raise argparse.ArgumentTypeError(
            "UI tests run through `just test-frontend-ios-ui`."
        )
    return f"{TARGET}/{value}"


def known_suites() -> set[str]:
    sources = Path(native.REPO_ROOT, "frontend-ios", "Tests").rglob("*.swift")
    return {
        name
        for source in sources
        for name in re.findall(
            r"\b(?:struct|class|actor|enum) (\w+Tests)\b",
            source.read_text(encoding="utf-8"),
        )
    }


def require_known_suites(only_testing: list[str]) -> None:
    """xcodebuild reports success when a selection matches no tests."""
    suites = [item.split("/")[1] for item in only_testing if "/" in item]
    known = known_suites()
    unknown = [suite for suite in suites if suite not in known]
    if unknown:
        raise native.UsageError(
            f"Unknown suite: {', '.join(unknown)}\nSuites: {', '.join(sorted(known))}"
        )


def test_command(udid: str, only_testing: list[str], audited: bool) -> list[str]:
    command = [
        "/usr/bin/xcodebuild",
        "-project", native.PROJECT,
        "-scheme", native.SCHEME,
        "-configuration", native.CONFIGURATION,
        "-destination", f"platform=iOS Simulator,id={udid}",
        "-derivedDataPath", DERIVED_DATA,
    ]
    if audited:
        command += [native.LOCKFILE_FLAG, native.MACRO_SKIP_FLAG]
    command += [f"-only-testing:{item}" for item in only_testing or [TARGET]]
    return command + ["test"]


def run_tests(command: list[str], env: dict[str, str], formatter: str | None) -> int:
    """Return xcodebuild's status; the formatter's own status only matters if it fails.

    Only the formatter may hold the pipe's read end, or xcodebuild would block
    forever on a full pipe if the formatter died.
    """
    if formatter is None:
        return subprocess.run(command, env=env).returncode
    with subprocess.Popen(
        command, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT
    ) as build:
        with subprocess.Popen([formatter], stdin=build.stdout) as pretty:
            build.stdout.close()
            formatted = pretty.wait()
        return build.wait() or formatted


def parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(prog="unit_test.py", description=__doc__)
    parser.add_argument(
        "device", nargs="?", default="ios:mini", help="ios:mini (default) or ipados:air"
    )
    parser.add_argument(
        "--only-testing", action="append", default=[], type=selector,
        metavar="SUITE[/TEST()]", help="narrow the run; repeatable",
    )
    parser.add_argument("--raw", action="store_true", help="show plain xcodebuild output")
    parser.add_argument("--dry-run", action="store_true", help="print the command only")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        require_known_suites(args.only_testing)
        dev_dir = native.developer_dir()
        target, label = parse_token(args.device)
        device, note = native.resolve_device(
            target,
            label,
            native.simctl_devices(dev_dir, os.environ.get(native.SIMCTL_JSON_ENV)),
            os.environ.get(native.UDID_ENV),
        )
    except native.UsageError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    if note:
        print(f"Note: {note}")

    command = test_command(
        device["udid"], args.only_testing, native.audited_pins_match()
    )
    if args.dry_run:
        print(f"[dry-run] {shlex.join(command)}")
        return 0

    formatter = None if args.raw else shutil.which("xcbeautify")
    if formatter is None and not args.raw:
        print(
            "Note: xcbeautify not found (enter `nix develop`); showing raw output.",
            file=sys.stderr,
        )
    print(f"+ {shlex.join(command)}", flush=True)
    return run_tests(command, native.apple_env(dev_dir), formatter)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
