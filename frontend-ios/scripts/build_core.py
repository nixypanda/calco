#!/usr/bin/env python3
"""Build the shared Rust core as the local Swift package `frontend-ios/Core`.

Run inside `nix develop`, whose Rust toolchain has the iOS targets. The package
is generated and git-ignored: a static library per platform, the C header, and
the Swift types that cross the bridge.
"""

from __future__ import annotations

import argparse
import filecmp
import os
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import dev_simulator as native

CORE = Path(native.REPO_ROOT, "frontend-core")
PACKAGE = Path(native.REPO_ROOT, "frontend-ios", "Core")
DEVICE = "aarch64-apple-ios"
SIMULATOR = "aarch64-apple-ios-sim"
DEPLOYMENT_TARGET = "26.0"

MANIFEST = """// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CalCoCore",
    platforms: [.iOS("26.0")],
    products: [.library(name: "CalCoCore", targets: ["CalCoCore", "Serde", "CalCoFFI"])],
    targets: [
        .target(name: "CalCoCore", dependencies: ["Serde"]),
        .target(name: "Serde"),
        .binaryTarget(name: "CalCoFFI", path: "CalCoFFI.xcframework"),
    ],
    swiftLanguageModes: [.v5]
)
"""


def cargo(*args: str) -> None:
    env = {**os.environ, "IPHONEOS_DEPLOYMENT_TARGET": DEPLOYMENT_TARGET}
    subprocess.run(["cargo", *args], cwd=CORE, env=env, check=True)


def build_library(target: str, profile: str) -> Path:
    # A folder per target lets cargo build both at once.
    folder = CORE / "target" / target
    cargo("rustc", "--lib", "--profile", profile, "--crate-type", "staticlib",
          "--target", target, "--target-dir", str(folder))
    return folder / target / profile / "libcalco_core.a"


def generate_types(out: Path) -> None:
    cargo("run", "--quiet", "--features", "facet_typegen", "--bin", "typegen",
          "--target-dir", str(CORE / "target" / "typegen"), "--", str(out))


def put(source: Path, target: Path) -> None:
    """Keep the timestamp of an unchanged file, so Xcode doesn't rebuild it."""
    if not target.exists() or not filecmp.cmp(source, target, shallow=False):
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, target)


def package(libraries: dict[str, Path], types: Path) -> None:
    generated = types / "CalCoCore" / "Sources"
    for source in generated.rglob("*.swift"):
        put(source, PACKAGE / "Sources" / source.relative_to(generated))
    manifest = types / "Package.swift"
    manifest.write_text(MANIFEST, encoding="utf-8")
    put(manifest, PACKAGE / "Package.swift")

    framework = PACKAGE / "CalCoFFI.xcframework"
    stamp = framework / "built"
    if stamp.exists() and stamp.read_text().split() == sorted(libraries) and all(
        filecmp.cmp(library, framework / target / library.name, shallow=False)
        for target, library in libraries.items()
    ):
        return
    shutil.rmtree(framework, ignore_errors=True)
    entries = []
    for target, library in libraries.items():
        slice_dir = framework / target
        shutil.copytree(CORE / "include", slice_dir / "Headers")
        shutil.copyfile(library, slice_dir / library.name)
        variant = (
            "<key>SupportedPlatformVariant</key><string>simulator</string>"
            if target == SIMULATOR else ""
        )
        entries.append(
            f"<dict><key>LibraryIdentifier</key><string>{target}</string>"
            f"<key>LibraryPath</key><string>{library.name}</string>"
            "<key>HeadersPath</key><string>Headers</string>"
            "<key>SupportedArchitectures</key><array><string>arm64</string></array>"
            f"<key>SupportedPlatform</key><string>ios</string>{variant}</dict>"
        )
    (framework / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>'
        f"<key>AvailableLibraries</key><array>{''.join(entries)}</array>"
        "<key>CFBundlePackageType</key><string>XFWK</string>"
        "<key>XCFrameworkFormatVersion</key><string>1.0</string></dict></plist>\n",
        encoding="utf-8",
    )
    stamp.write_text(" ".join(sorted(libraries)))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--simulator-only", action="store_true",
                        help="skip the device library, and build quickly rather than small")
    args = parser.parse_args(argv)
    if shutil.which("cargo") is None:
        print("error: cargo not found (enter `nix develop`)", file=sys.stderr)
        return 2
    targets = [SIMULATOR] if args.simulator_only else [DEVICE, SIMULATOR]
    profile = "simulator" if args.simulator_only else "release"
    types = CORE / "generated"
    shutil.rmtree(types, ignore_errors=True)
    try:
        with ThreadPoolExecutor() as pool:
            typegen = pool.submit(generate_types, types)
            libraries = dict(zip(targets, pool.map(build_library, targets, [profile] * len(targets))))
            typegen.result()
    except subprocess.CalledProcessError as error:
        return error.returncode
    package(libraries, types)
    return 0


if __name__ == "__main__":
    sys.exit(main())
