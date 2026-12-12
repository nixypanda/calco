#!/usr/bin/env python3
"""Build the signed Release IPA for the configured Apple development team.

Used by the ``build-frontend-ios-ipa`` just recipe. Every build is archived and
exported with automatic signing for TEAM; there is no unsigned mode.

Apple tools run in a minimal environment so the Nix dev shell's SDKROOT/LD_*
values cannot break device builds. Macro validation is bypassed only for the
audited Package.resolved graph, using the same policy as dev_simulator.py.
"""

from __future__ import annotations

import argparse
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

import dev_simulator as native

ROOT = Path(native.REPO_ROOT) / "frontend-ios"
PROJECT = native.PROJECT
SCHEME = native.SCHEME
CONFIGURATION = "Release"
DESTINATION = "generic/platform=iOS"
APP_NAME = native.APP_NAME

# The Crocodile Pie personal team. This project builds only for this account.
TEAM = "CR2269QVDK"

OUTPUT_DIR = ROOT / "build" / "ipa"
DERIVED_DATA = OUTPUT_DIR / "DerivedData"
ARCHIVE = OUTPUT_DIR / "CalCo.xcarchive"
EXPORT_DIR = OUTPUT_DIR / "export"
EXPORT_OPTIONS = OUTPUT_DIR / "ExportOptions.plist"
IPA = OUTPUT_DIR / "CalCo.ipa"

DRY_RUN_ENV = "CALCO_IOS_IPA_DRY_RUN"
DEFAULT_EXPORT_METHOD = "debugging"

XCODEBUILD = "/usr/bin/xcodebuild"


class BuildError(Exception):
    """A build or packaging step could not produce the requested IPA."""


def archive_command(skip_macro_validation: bool) -> list[str]:
    """Archive the Release app for generic iOS devices."""
    command = [
        XCODEBUILD,
        "-project", PROJECT,
        "-scheme", SCHEME,
        "-configuration", CONFIGURATION,
        "-destination", DESTINATION,
        "-archivePath", str(ARCHIVE),
        "-derivedDataPath", str(DERIVED_DATA),
        "-quiet",
    ]
    if skip_macro_validation:
        # Audit and enforcement travel together: never resolve to a graph
        # other than the audited Package.resolved.
        command += [native.LOCKFILE_FLAG, native.MACRO_SKIP_FLAG]
    command += [
        "-allowProvisioningUpdates",
        "CODE_SIGN_STYLE=Automatic",
        f"DEVELOPMENT_TEAM={TEAM}",
        "archive",
    ]
    return command


def export_options(method: str) -> dict[str, object]:
    """The ExportOptions.plist payload for the signed archive."""
    return {
        "method": method,
        "signingStyle": "automatic",
        "teamID": TEAM,
    }


def export_command(options_path: Path) -> list[str]:
    """Export the signed archive into EXPORT_DIR."""
    return [
        XCODEBUILD,
        "-exportArchive",
        "-archivePath", str(ARCHIVE),
        "-exportPath", str(EXPORT_DIR),
        "-exportOptionsPlist", str(options_path),
        "-allowProvisioningUpdates",
        "-quiet",
    ]


def build_commands(skip_macro_validation: bool) -> list[list[str]]:
    """The archive and export commands for one signed build."""
    return [
        archive_command(skip_macro_validation),
        export_command(EXPORT_OPTIONS),
    ]


def prepare_output(method: str) -> None:
    """Replace stale generated artifacts without touching derived data."""
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    for path in (ARCHIVE, EXPORT_DIR):
        if path.is_dir():
            shutil.rmtree(path)
        elif path.exists():
            path.unlink()
    if IPA.exists():
        IPA.unlink()
    EXPORT_OPTIONS.write_bytes(
        plistlib.dumps(export_options(method))
    )


def finalize_signed_export() -> None:
    """Move xcodebuild's exported IPA to the stable output path."""
    exported = EXPORT_DIR / "CalCo.ipa"
    if not exported.is_file():
        raise BuildError(
            f"xcodebuild finished without exporting {exported.name} to "
            f"{EXPORT_DIR}."
        )
    shutil.move(exported, IPA)
    shutil.rmtree(EXPORT_DIR, ignore_errors=True)


def verify_ipa() -> None:
    if not IPA.is_file():
        raise BuildError(
            f"Build finished without producing {IPA}. Check the Xcode archive "
            f"at {ARCHIVE}."
        )
    size_mib = IPA.stat().st_size / (1024 * 1024)
    print(f"IPA: {IPA} ({size_mib:.1f} MiB)")


def parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="build_ipa.py",
        description="Build the signed Release CalCo IPA for real devices.",
    )
    parser.add_argument(
        "--export-method",
        help=f"signed export method (default: {DEFAULT_EXPORT_METHOD})",
    )
    parser.add_argument(
        "--dry-run", action="store_true", help="print commands, run none",
    )
    args = parser.parse_args(argv)
    args.dry_run = args.dry_run or native.env_flag_is_true(DRY_RUN_ENV)
    return args


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    export_method = args.export_method or DEFAULT_EXPORT_METHOD
    try:
        dev_dir = native.developer_dir()
        skip_macro_validation = native.audited_pins_match()
    except native.UsageError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    print(f"Target: {SCHEME} {CONFIGURATION} ({DESTINATION})")
    print(f"Output: {IPA}")
    print(f"DEVELOPER_DIR: {dev_dir}")
    print(f"Signing: automatic (team {TEAM}), export method {export_method}")
    print(
        "Macro validation: "
        + (
            "skipped for the audited pinned package graph "
            "(-skipMacroValidation)."
            if skip_macro_validation
            else "left enabled because the resolved pins are not audited."
        )
    )

    try:
        if not args.dry_run:
            prepare_output(export_method)
        native.run_plan(
            build_commands(skip_macro_validation),
            dev_dir,
            args.dry_run,
        )
        if not args.dry_run:
            finalize_signed_export()
            verify_ipa()
    except (BuildError, subprocess.CalledProcessError, OSError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
