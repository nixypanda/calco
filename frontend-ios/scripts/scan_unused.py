#!/usr/bin/env python3
"""Optional, advisory Outskirts audit; builds tests but never runs the app/tests."""

from __future__ import annotations

import argparse
from collections import Counter
import hashlib
import io
import json
import platform
from pathlib import Path
import subprocess
import sys
import tarfile

import dev_simulator as native

VERSION = "3.29.0"
ARCHIVE_SHA256 = "6ce6ffcba072900030e12c053e2317ce2cda90f1c20872351704a75161dca164"
ROOT = Path(native.REPO_ROOT) / "frontend-ios"
OUTPUT = ROOT / "build" / "outskirts"
TOOL = OUTPUT / "tool" / VERSION / "outskirts"
VARIANTS = (
    ("ios", "generic/platform=iOS Simulator"),
    ("macos", "generic/platform=macOS"),
)


def install_tool() -> Path:
    """Install only the pinned, checksum-verified binary into ignored build output."""
    if TOOL.exists():
        return TOOL
    if sys.platform != "darwin" or platform.machine() != "arm64":
        raise RuntimeError("The pinned Outskirts archive requires Apple silicon macOS.")
    name = f"outskirts-{VERSION}-macos-arm64.tar.gz"
    url = f"https://github.com/tiny-earth-moon/outskirts/releases/download/{VERSION}/{name}"
    archive = subprocess.check_output(
        ["/usr/bin/curl", "--fail", "--location", "--silent", "--show-error", url]
    )
    if hashlib.sha256(archive).hexdigest() != ARCHIVE_SHA256:
        raise RuntimeError("Outskirts archive checksum mismatch; refusing to install.")
    TOOL.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:gz") as bundle:
        # Never extract arbitrary archive paths or symlinks.
        for basename in ("outskirts", "LICENSE.md"):
            matches = [
                member for member in bundle.getmembers()
                if member.isfile() and Path(member.name).name == basename
            ]
            if len(matches) != 1:
                raise RuntimeError(f"Archive must contain exactly one {basename}.")
            with bundle.extractfile(matches[0]) as source:
                (TOOL.parent / basename).write_bytes(source.read())
    TOOL.chmod(0o755)
    return TOOL


def build_command(destination: str, derived: Path, audited: bool) -> list[str]:
    command = [
        "/usr/bin/xcodebuild", "-project", native.PROJECT,
        "-scheme", "CalCo-E2E", "-configuration", "Test",
        "-destination", destination, "-derivedDataPath", str(derived),
        native.LOCKFILE_FLAG, "-quiet",
    ]
    if audited:
        command.append(native.MACRO_SKIP_FLAG)
    return command + ["COMPILER_INDEX_STORE_ENABLE=YES", "build-for-testing"]


def scan_command(tool: Path, results: Path) -> list[str]:
    return [
        str(tool), "scan", "--project-root", str(ROOT), "--skip-build",
        "--derived-data-path",
        *(str(OUTPUT / label) for label, _ in VARIANTS),
        "--write-results", str(results), "--skip-stdout-results",
    ]


def markdown_report(findings: list[dict]) -> str:
    """Keep a complete human-readable companion to the machine report."""
    lines = [
        f"# Native unused-code audit — Outskirts {VERSION}",
        "",
        "Scope: CalCo-E2E / Test, iOS Simulator + native macOS, including tests.",
        "Advisory findings, not confirmed defects or authorization to delete.",
        "Codable and Equatable/Hashable properties are conservatively retained.",
        "Release-only branches are not indexed. Test-only does not mean redundant.",
        "",
        f"Total: **{len(findings)} findings**.",
        "",
    ]
    hints = sorted({hint for finding in findings for hint in finding["hints"]})
    for hint in hints:
        group = [finding for finding in findings if hint in finding["hints"]]
        lines.extend([
            f"## {hint} ({len(group)})", "",
            "| Location (relative to frontend-ios) | Kind | Name |",
            "| --- | --- | --- |",
        ])
        for finding in sorted(group, key=lambda item: item["location"]):
            cells = [
                finding["location"], finding["kind"], finding.get("name") or "(unnamed)"
            ]
            escaped = [str(cell).replace("|", "\\|").replace("`", "'") for cell in cells]
            lines.append("| " + " | ".join(f"`{cell}`" for cell in escaped) + " |")
        lines.append("")
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--skip-build", action="store_true",
        help="Reuse this audit's existing index stores (freshness/coverage are checked).",
    )
    args = parser.parse_args()
    env = native.apple_env(native.developer_dir())
    tool = install_tool()
    actual = subprocess.check_output([str(tool), "version"], env=env, text=True).strip()
    if actual != VERSION:
        raise RuntimeError(f"Expected Outskirts {VERSION}, got {actual!r}.")
    OUTPUT.mkdir(parents=True, exist_ok=True)
    if not args.skip_build:
        audited = native.audited_pins_match()
        for label, destination in VARIANTS:
            log = OUTPUT / f"build-{label}.log"
            print(f"Building {label} index (no tests run); log: {log}", flush=True)
            with log.open("w") as handle:
                subprocess.run(
                    build_command(destination, OUTPUT / label, audited),
                    env=env, cwd=ROOT, stdout=handle, stderr=subprocess.STDOUT, check=True,
                )
    results = OUTPUT / "findings.json"
    subprocess.run(scan_command(tool, results), env=env, cwd=ROOT, check=True)
    findings = json.loads(results.read_text())
    report = OUTPUT / "findings.md"
    report.write_text(markdown_report(findings))
    print(f"Outskirts reported {len(findings)} findings: {results}")
    print(f"Full readable report: {report}")
    counts = Counter(hint for finding in findings for hint in finding["hints"])
    for hint, count in counts.most_common():
        print(f"  {hint}: {count}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        print(f"Unused-code audit failed: {error}", file=sys.stderr)
        sys.exit(1)
