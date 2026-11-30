#!/usr/bin/env python3
"""Build and run the native CalCo Debug app (just recipes, not a build tool).

Used by the ``dev-frontend-ios``, ``dev-frontend-ipados`` and
``dev-frontend-macos`` just recipes. It keeps Apple tools isolated from the
Nix dev shell (which shadows xcrun and injects SDKROOT / NIX_* / LD_* flags),
resolves simulators dynamically from ``simctl`` instead of hardcoded UDIDs,
and never erases, shuts down, or otherwise changes an already-booted
simulator.

Safety / verification seams:
  * CALCO_DEV_IOS_DRY_RUN=1  resolve and print commands, execute none of them.
    Only explicit true values (1/true/yes/on, case-insensitive) enable it;
    0/false/no/off/empty/unset mean "execute" (the normal recipe path).
  * CALCO_SIMCTL_JSON=FILE   resolve against a saved ``simctl list devices -j``
                             payload instead of calling simctl (for tests).
                             A missing or malformed file is a friendly usage
                             error, not a traceback.
  * CALCO_IOS_SIM_UDID=UDID  pin an exact simulator when names are ambiguous.
  * CALCO_XCODE_DEVELOPER_DIR=PATH  override the Xcode Developer directory.
  * Macro validation is bypassed with `-skipMacroValidation` only when the
    canonical v3 Package.resolved passes schema checks and its exact graph
    matches the audited pin snapshot (AUDITED_PINS). Never via Xcode user
    defaults or the global macro trust store.

Dry-run still queries the installed device list (read-only ``simctl list
devices -j``, or the saved JSON) so resolution is real; it never boots,
installs, launches, erases or shuts down anything.

No shell is used to run commands: every subprocess gets an argument vector,
so label/UDID values cannot be interpreted as shell syntax. Signing-related
environment variables are copied by name only, and their values are never
printed (not even in dry-run output).
"""

from __future__ import annotations

import argparse
import json
import os
import shlex
import subprocess
import sys
import tempfile
from urllib.parse import urlencode

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

DEFAULT_DEVELOPER_DIR = "/Applications/Xcode.app/Contents/Developer"
DEVELOPER_DIR_ENV = "CALCO_XCODE_DEVELOPER_DIR"
UDID_ENV = "CALCO_IOS_SIM_UDID"
SIMCTL_JSON_ENV = "CALCO_SIMCTL_JSON"
DRY_RUN_ENV = "CALCO_DEV_IOS_DRY_RUN"

PROJECT = os.path.join(REPO_ROOT, "frontend-ios", "CalCo.xcodeproj")
DERIVED_DATA = os.path.join(REPO_ROOT, "frontend-ios", "build", "dev")
SCHEME = "CalCo"
CONFIGURATION = "Debug"
BUNDLE_ID = "dev.calco.CalCo"
APP_NAME = "CalCo.app"

DEVICE_LABELS = {
    "ios": {
        "mini": "iPhone 13 mini",
        "18-pro": "iPhone 18 Pro",
        "duo": "iPhone Duo",
    },
    "ipados": {
        "mini": "iPad mini (A17 Pro)",
        "air": "iPad Air 11-inch (M4)",
    },
}

JUST_COMMAND = {
    "ios": "just dev-frontend-ios LABEL",
    "ipados": "just dev-frontend-ipados LABEL",
    "macos": "just dev-frontend-macos",
}

# Signing material must survive the environment reset, but Nix linker/SDK
# variables must not. Matching by *name* keeps CODE_SIGN_STYLE and
# OTHER_CODE_SIGN_FLAGS next to CODE_SIGN_IDENTITY, and covers any
# PROVISIONING_*/KEYCHAIN_* variable without enumerating them. DEVELOPMENT_TEAM
# is added explicitly because it carries no shared prefix. Values are copied
# straight through and never printed, so secrets stay out of logs and
# dry-run output.
SIGNING_NAME_MARKERS = ("CODE_SIGN", "PROVISIONING_", "KEYCHAIN", "DEVELOPMENT_TEAM")

TRUE_FLAG_VALUES = frozenset({"1", "true", "yes", "on"})

APPLE_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"

PACKAGE_RESOLVED = os.path.join(
    REPO_ROOT, "frontend-ios", "CalCo.xcodeproj", "project.xcworkspace",
    "xcshareddata", "swiftpm", "Package.resolved",
)
LOCKFILE_FLAG = "-onlyUsePackageVersionsFromResolvedFile"
MACRO_SKIP_FLAG = "-skipMacroValidation"

# Audited snapshot of Package.resolved: identity ->
# (version, revision, kind, location). Update in the same reviewed change that
# updates Package.resolved; the helper refuses to skip macro validation until
# every pin (including its source) agrees exactly, with no repeated identity.
AUDITED_PINS = {
    "combine-schedulers": (
        "1.2.2", "114354e8c1667a2edc4993700fb9fa4f90157b56",
        "remoteSourceControl", "https://github.com/pointfreeco/combine-schedulers",
    ),
    "swift-case-paths": (
        "1.10.0", "cb4cba6a8a46a86db0d37dbe09935ead6b24c91a",
        "remoteSourceControl", "https://github.com/pointfreeco/swift-case-paths",
    ),
    "swift-clocks": (
        "1.1.1", "82440fa0a8b1c381a6d1e8e0fc7bbba53ec63204",
        "remoteSourceControl", "https://github.com/pointfreeco/swift-clocks",
    ),
    "swift-collections": (
        "1.7.6", "88754449ab766a739610b660e117762115fabc9c",
        "remoteSourceControl", "https://github.com/apple/swift-collections",
    ),
    "swift-composable-architecture": (
        "1.26.2", "377da4061db10d26337a71bb279c506bb951f50f",
        "remoteSourceControl", "https://github.com/pointfreeco/swift-composable-architecture",
    ),
    "swift-concurrency-extras": (
        "1.4.3", "8a4260f7373493435bd21194585c95b72bfdd401",
        "remoteSourceControl", "https://github.com/pointfreeco/swift-concurrency-extras",
    ),
    "swift-custom-dump": (
        "1.7.3", "4fb9e7cbb4b8f5a7354005db39447f570d6b3e19",
        "remoteSourceControl", "https://github.com/pointfreeco/swift-custom-dump",
    ),
    "swift-dependencies": (
        "1.17.2", "2f83b70a6fbf45795dd40ccaa907bad3c8d93fe1",
        "remoteSourceControl", "https://github.com/pointfreeco/swift-dependencies",
    ),
    "swift-identified-collections": (
        "1.1.1", "322d9ffeeba85c9f7c4984b39422ec7cc3c56597",
        "remoteSourceControl", "https://github.com/pointfreeco/swift-identified-collections",
    ),
    "swift-issue-reporting": (
        "2.1.2", "b23bb4493c439d3e05152bc167014235ba3d47fc",
        "remoteSourceControl", "https://github.com/pointfreeco/swift-issue-reporting",
    ),
    "swift-navigation": (
        "2.11.2", "7e95e5e9ff0a64f6ad8bca59083f8d6ba381b6ff",
        "remoteSourceControl", "https://github.com/pointfreeco/swift-navigation",
    ),
    "swift-perception": (
        "2.0.12", "597afd46249f4a71885b95d26b26cc5b893daf32",
        "remoteSourceControl", "https://github.com/pointfreeco/swift-perception",
    ),
    "swift-sharing": (
        "2.10.1", "3552faf8a6c18ce896ec5a72bd8c34755f0f03e0",
        "remoteSourceControl", "https://github.com/pointfreeco/swift-sharing",
    ),
    "swift-syntax": (
        "604.0.0", "050f1a346fbbac0ca2cfb15a95274f7bd1cf0ccf",
        "remoteSourceControl", "https://github.com/swiftlang/swift-syntax",
    ),
}

# Canonical Package.resolved shape in the deployed Xcode 27.2 toolchain:
# format v3, exactly these members, a 64-hex originHash and 40-hex revisions.
# Schema checks establish the file's shape; AUDITED_PINS still has to match the
# exact graph before macro validation may be skipped.
RESOLVED_VERSION = 3
RESOLVED_TOP_LEVEL_KEYS = frozenset({"version", "originHash", "pins"})
RESOLVED_PIN_KEYS = frozenset({"identity", "kind", "location", "state"})
RESOLVED_STATE_KEYS = frozenset({"version", "revision"})
ORIGIN_HASH_LENGTH = 64
REVISION_LENGTH = 40
HEX_DIGITS = frozenset("0123456789abcdef")


class UsageError(Exception):
    """A bad label, missing device, bad saved JSON, or ambiguous target."""


def env_flag_is_true(name: str) -> bool:
    """Return True only for an explicit truthy value of an opt-in env flag.

    Unset, empty, 0, false, no and off all mean "not enabled". Matching is
    case-insensitive and tolerates surrounding whitespace so a stray space in
    a shell assignment cannot silently switch the recipe into execute mode.
    """
    value = os.environ.get(name)
    if value is None:
        return False
    return value.strip().lower() in TRUE_FLAG_VALUES


def is_signing_env_key(key: str) -> bool:
    """Whether an environment variable *name* carries signing material.

    Deliberately name-based: the value may be a secret, so it is only ever
    copied into the Apple-tool environment and never logged or printed.
    """
    return any(marker in key for marker in SIGNING_NAME_MARKERS)


def developer_dir() -> str:
    """Resolve the one DEVELOPER_DIR every Apple tool call will use."""
    path = os.environ.get(DEVELOPER_DIR_ENV) or DEFAULT_DEVELOPER_DIR
    if not os.path.isdir(path):
        raise UsageError(
            f"Xcode Developer directory not found: {path}\n"
            f"Set {DEVELOPER_DIR_ENV} to a valid Xcode.app/Contents/Developer "
            "directory (needed when a simulator ships with a different Xcode)."
        )
    return path


def apple_env(dev_dir: str) -> dict[str, str]:
    """A minimal Apple-tool environment; no Nix/SDK/linker contamination.

    HOME and TMPDIR are preserved (keychain, Simulator data, temp files).
    DEVELOPER_DIR is always set explicitly. Only variables whose names look
    like signing material are copied from the caller's environment, and their
    values are never printed.
    """
    env = {
        "PATH": APPLE_PATH,
        "HOME": os.environ.get("HOME") or os.path.expanduser("~"),
        "TMPDIR": os.environ.get("TMPDIR") or tempfile.gettempdir(),
        "USER": os.environ.get("USER") or "",
        "LOGNAME": os.environ.get("LOGNAME") or os.environ.get("USER") or "",
        "SHELL": "/bin/sh",
        "TERM": os.environ.get("TERM") or "dumb",
        "DEVELOPER_DIR": dev_dir,
    }
    for key, value in os.environ.items():
        if value and is_signing_env_key(key):
            env[key] = value
    return env


def validate_target_and_label(target: str, label: str | None) -> str | None:
    """Validate args, returning the exact simulator name (None for macOS)."""
    if target == "macos":
        if label is not None:
            raise UsageError(
                f"macOS takes no device label (got '{label}').\n"
                f"Usage: {JUST_COMMAND['macos']}"
            )
        return None
    labels = DEVICE_LABELS[target]
    if not label:
        raise UsageError(
            f"Missing device label for {target}.\n"
            f"Usage: {JUST_COMMAND[target]}  "
            f"(labels: {', '.join(labels)})"
        )
    if label not in labels:
        raise UsageError(
            f"Unknown {target} label '{label}'.\n"
            f"Usage: {JUST_COMMAND[target]}  "
            f"(labels: {', '.join(labels)})"
        )
    return labels[label]


def simctl_devices(dev_dir: str, simctl_json: str | None) -> dict:
    """Return the parsed ``simctl list devices -j`` payload (read-only)."""
    if simctl_json:
        try:
            with open(simctl_json, encoding="utf-8") as handle:
                return json.load(handle)
        except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise UsageError(
                f"Could not read {SIMCTL_JSON_ENV}={simctl_json}: {exc}"
            ) from exc
    try:
        proc = subprocess.run(
            ["/usr/bin/xcrun", "simctl", "list", "devices", "-j"],
            env=apple_env(dev_dir),
            check=True,
            capture_output=True,
            text=True,
        )
    except (OSError, subprocess.CalledProcessError) as exc:
        raise UsageError(
            f"Could not list simulators using DEVELOPER_DIR={dev_dir}: {exc}"
        ) from exc
    return json.loads(proc.stdout)


def ios_devices(data: dict) -> list[dict]:
    """Flatten iOS/iPadOS simulators; ignore watchOS/tvOS runtimes."""
    devices: list[dict] = []
    for runtime, entries in (data.get("devices") or {}).items():
        if not any(tag in runtime for tag in ("iOS", "iPadOS")):
            continue
        for entry in entries:
            devices.append(
                {
                    "name": entry.get("name", ""),
                    "udid": entry.get("udid", ""),
                    "state": entry.get("state", ""),
                    "runtime": runtime,
                }
            )
    return devices


def available_names(data: dict, target: str | None = None) -> str:
    """List installed names for one platform (iPhone vs iPad), never both.

    Resolution itself matches exact names; this is only for the actionable
    "installed simulators" hint, so it is filtered by the requested platform
    to avoid suggesting an iPad when an iPhone label failed (and vice versa).
    """
    devices = ios_devices(data)
    if target == "ios":
        devices = [d for d in devices if d["name"].startswith("iPhone")]
    elif target == "ipados":
        devices = [d for d in devices if d["name"].startswith("iPad")]
    names = sorted({d["name"] for d in devices if d["name"]})
    return ", ".join(names) if names else "(none)"


def resolve_device(
    target: str,
    label: str,
    data: dict,
    udid_override: str | None = None,
) -> tuple[dict, str]:
    """Resolve a label to one simulator and an optional explanatory note.

    Order: explicit UDID override, then a unique booted match, then a stable
    (sorted-by-UDID) choice among shutdown matches. Multiple booted matches
    are ambiguous and require an explicit UDID override.
    """
    expected_name = validate_target_and_label(target, label)
    assert expected_name is not None
    matches = [d for d in ios_devices(data) if d["name"] == expected_name]

    if udid_override:
        pinned = [d for d in matches if d["udid"] == udid_override]
        if not pinned:
            raise UsageError(
                f"{UDID_ENV}={udid_override} is not an installed "
                f"'{expected_name}' simulator for label '{label}'.\n"
                f"Installed {target} simulators: {available_names(data, target)}"
            )
        return pinned[0], f"UDID pinned via {UDID_ENV}."

    if not matches:
        hint = ""
        if label in {"18-pro", "duo"}:
            hint = (
                f"\nNo fallback model is used. Install the exact '{expected_name}' "
                "simulator with a compatible Xcode/runtime. If using another "
                f"Xcode, set {DEVELOPER_DIR_ENV} to its Developer directory."
            )
        raise UsageError(
            f"No installed simulator named '{expected_name}' for {target} "
            f"label '{label}'.{hint}\n"
            f"Installed {target} simulators: {available_names(data, target)}\n"
            f"Pin a specific device with {UDID_ENV}=<UDID> if needed."
        )

    booted = [d for d in matches if d["state"] == "Booted"]
    if len(booted) == 1:
        return booted[0], ""
    if len(booted) > 1:
        udids = ", ".join(sorted(d["udid"] for d in booted))
        raise UsageError(
            f"Multiple booted simulators named '{expected_name}' "
            f"({udids}). Pin one with {UDID_ENV}=<UDID>."
        )

    matches.sort(key=lambda d: d["udid"])
    chosen = matches[0]
    note = (
        f"{len(matches)} shut-down simulators named '{expected_name}'; chose "
        f"UDID {chosen['udid']} (lowest UDID). "
        f"Pin another with {UDID_ENV}=<UDID>."
    )
    return chosen, note


def _pin_audit_note(message: str) -> None:
    """One actionable note for a lockfile that cannot be trusted as audited."""
    print(f"Note: {message} macro validation is left enabled.", file=sys.stderr)


def _nonempty_text(value: object) -> bool:
    return isinstance(value, str) and bool(value)


def _reject_duplicate_json_members(pairs: list[tuple[str, object]]) -> dict:
    """json.load hook: reject repeated member names instead of keeping the last."""
    result: dict[str, object] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON member '{key}'")
        result[key] = value
    return result


def _is_lower_hex(value: object, length: int) -> bool:
    return (
        isinstance(value, str)
        and len(value) == length
        and all(char in HEX_DIGITS for char in value)
    )


def read_resolved_pins(resolved_path: str) -> dict[str, tuple[str, str, str, str]] | None:
    """Read a canonical v3 lockfile's pins as identity -> (version, revision, kind, location).

    Two distinct gates, both failing closed with one actionable note:

    * **Schema** — v3 with exactly originHash/version/pins at the top level, a
      64-hex originHash, and pins/state with exactly the canonical members and
      non-empty string values (40-hex revision). Repeated JSON member names at
      any depth are rejected by the decoder instead of silently overwriting.
    * **Graph** — `audited_pins_match` compares the resulting map to
      AUDITED_PINS. A schema-valid file does not by itself skip validation.

    A repeated pin identity fails closed rather than overwriting an earlier
    entry. The file is read once: this is a snapshot check, not protection
    against a concurrent rewrite between audit and build. Read-only — no Xcode
    defaults or global trust store is touched.
    """
    try:
        with open(resolved_path, encoding="utf-8") as handle:
            data = json.load(handle, object_pairs_hook=_reject_duplicate_json_members)
    except (OSError, ValueError, RecursionError) as exc:
        _pin_audit_note(f"could not verify audited package pins ({exc});")
        return None

    if not isinstance(data, dict) or set(data) != RESOLVED_TOP_LEVEL_KEYS:
        _pin_audit_note(
            "Package.resolved has an unexpected v3 schema (top-level members);"
        )
        return None
    version = data["version"]
    if (
        isinstance(version, bool)
        or not isinstance(version, int)
        or version != RESOLVED_VERSION
    ):
        _pin_audit_note(
            f"Package.resolved has an unexpected v3 schema (version={version!r});"
        )
        return None
    if not _is_lower_hex(data["originHash"], ORIGIN_HASH_LENGTH):
        _pin_audit_note("Package.resolved has an unexpected v3 schema (originHash);")
        return None
    pins = data["pins"]
    if not isinstance(pins, list):
        _pin_audit_note("Package.resolved has an unexpected v3 schema (pins);")
        return None

    resolved: dict[str, tuple[str, str, str, str]] = {}
    for pin in pins:
        if not isinstance(pin, dict) or set(pin) != RESOLVED_PIN_KEYS:
            _pin_audit_note("Package.resolved has a malformed pin;")
            return None
        state = pin["state"]
        if not isinstance(state, dict) or set(state) != RESOLVED_STATE_KEYS:
            _pin_audit_note("Package.resolved has a malformed pin;")
            return None
        identity, kind, location = pin["identity"], pin["kind"], pin["location"]
        tag, revision = state["version"], state["revision"]
        if not all(
            _nonempty_text(value)
            for value in (identity, kind, location, tag, revision)
        ):
            _pin_audit_note("Package.resolved has a malformed pin;")
            return None
        if not _is_lower_hex(revision, REVISION_LENGTH):
            _pin_audit_note("Package.resolved has a malformed pin (revision);")
            return None
        if identity in resolved:
            _pin_audit_note(f"Package.resolved has duplicate identity '{identity}';")
            return None
        resolved[identity] = (tag, revision, kind, location)
    return resolved


def audited_pins_match(resolved_path: str | None = None) -> bool:
    """Whether the canonical v3 lockfile carries exactly the audited graph.

    `read_resolved_pins` checks the file's schema; this function then requires
    every pin to equal AUDITED_PINS by identity, version, revision, kind and
    location. A schema-valid but different graph, a duplicate/malformed entry,
    or an unreadable lockfile is a "no": the caller leaves Xcode's macro
    validation enabled with an actionable note. Read-only; no Xcode defaults or
    global trust store is touched.
    """
    path = resolved_path or PACKAGE_RESOLVED
    resolved = read_resolved_pins(path)
    if resolved is None:
        return False
    if resolved == AUDITED_PINS:
        return True

    changed = sorted(
        identity
        for identity in set(resolved) | set(AUDITED_PINS)
        if resolved.get(identity) != AUDITED_PINS.get(identity)
    )
    print(
        "Note: Package.resolved differs from the audited pin snapshot "
        f"({', '.join(changed)}); macro validation is left enabled. Review the "
        "change and update AUDITED_PINS in dev_simulator.py if approved.",
        file=sys.stderr,
    )
    return False


def build_command(destination: str, skip_macro_validation: bool = False) -> list[str]:
    command = [
        "/usr/bin/xcodebuild",
        "-project",
        PROJECT,
        "-scheme",
        SCHEME,
        "-configuration",
        CONFIGURATION,
        "-destination",
        destination,
        "-derivedDataPath",
        DERIVED_DATA,
        "-quiet",
    ]
    if skip_macro_validation:
        # Audit and enforcement must travel together: no automatic
        # re-resolution to a graph other than the audited Package.resolved.
        command.append(LOCKFILE_FLAG)
        command.append(MACRO_SKIP_FLAG)
    command.append("build")
    return command


def simulator_plan(
    device: dict, skip_macro_validation: bool = False,
    dev_dir: str = DEFAULT_DEVELOPER_DIR,
) -> tuple[list[list[str]], str]:
    """Build + (only if needed) boot + install + launch + focus window."""
    udid = device["udid"]
    destination = f"platform=iOS Simulator,id={udid}"
    app = os.path.join(DERIVED_DATA, "Build", "Products", "Debug-iphonesimulator", APP_NAME)
    commands = [build_command(destination, skip_macro_validation)]
    if device["state"] != "Booted":
        commands.append(["/usr/bin/xcrun", "simctl", "boot", udid])
    commands += [
        ["/usr/bin/xcrun", "simctl", "install", udid, app],
        ["/usr/bin/xcrun", "simctl", "launch", udid, BUNDLE_ID],
        [
            "/usr/bin/open", "-a",
            os.path.normpath(os.path.join(dev_dir, "..", "Applications", "DeviceHub.app")),
            "devices://device/open?" + urlencode({"id": udid}),
        ],
    ]
    return commands, app


def macos_plan(skip_macro_validation: bool = False) -> tuple[list[list[str]], str]:
    app = os.path.join(DERIVED_DATA, "Build", "Products", "Debug", APP_NAME)
    commands = [build_command("generic/platform=macOS", skip_macro_validation)]
    commands.append(["/usr/bin/open", app])
    return commands, app


def run_plan(commands: list[list[str]], dev_dir: str, dry_run: bool) -> None:
    for command in commands:
        rendered = shlex.join(command)
        if dry_run:
            print(f"[dry-run] {rendered}")
            continue
        print(f"+ {rendered}", flush=True)
        subprocess.run(command, env=apple_env(dev_dir), check=True)


def parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="dev_simulator.py",
        description="Build and run the native CalCo Debug app.",
    )
    parser.add_argument("target", choices=("ios", "ipados", "macos"))
    parser.add_argument("label", nargs="?")
    parser.add_argument("--dry-run", action="store_true", help="print commands, run none")
    parser.add_argument("--simctl-json", help="resolve against a saved simctl JSON payload")
    parser.add_argument("--udid", help="pin an exact simulator UDID")
    args = parser.parse_args(argv)
    args.dry_run = args.dry_run or env_flag_is_true(DRY_RUN_ENV)
    args.simctl_json = args.simctl_json or os.environ.get(SIMCTL_JSON_ENV)
    args.udid = args.udid or os.environ.get(UDID_ENV)
    return args


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        dev_dir = developer_dir()
        skip_macro_validation = audited_pins_match()

        if args.target == "macos":
            validate_target_and_label("macos", args.label)
            commands, app = macos_plan(skip_macro_validation)
            target_line = f"macOS native app -> {app}"
            note = ""
        else:
            device, note = resolve_device(args.target, args.label, simctl_devices(
                dev_dir, args.simctl_json
            ), args.udid)
            commands, app = simulator_plan(device, skip_macro_validation, dev_dir)
            target_line = (
                f"{args.target} '{device['name']}' "
                f"(UDID {device['udid']}, {device['state']}) -> {app}"
            )
    except UsageError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    print(f"Target: {target_line}")
    print(f"DEVELOPER_DIR: {dev_dir}")
    print(
        "Macro validation: "
        + (
            "skipped for the audited pinned package graph (-skipMacroValidation)."
            if skip_macro_validation
            else "left enabled because the resolved pins are not audited."
        )
    )
    if note:
        print(f"Note: {note}")
    print("Debug app uses http://localhost:3001 (run `just dev-backend`); "
          "E2E Test builds use http://127.0.0.1:3002 via the CalCo-E2E scheme.")
    run_plan(commands, dev_dir, args.dry_run)
    return 0


if __name__ == "__main__":
    sys.exit(main())
