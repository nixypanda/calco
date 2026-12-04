"""Validate exported screenshot media, unique names and the frozen pilot inventory.

Run after xcresulttool export attachments. Originals are never renamed/modified.
"""
import argparse
import hashlib
import json
import pathlib
import re
import shutil
import struct
import subprocess

BASELINE = [
    "01-login", "02-diary-today", "03-diary-scrolled-bottom", "04-date-picker",
    "05-diary-historical-day", "06-add-food-search", "07-add-food-search-query",
    "08-food-detail-top", "09-food-detail-bottom", "10-search-tab",
    "11-search-barcode-scope", "12-log-editor", "13-nutrition-details",
    "14-library-hub", "15-library-foods", "16-library-food-detail",
    "17-library-meals", "18-meal-detail", "19-settings-top", "20-settings-bottom",
]
CURRENT = [
    name for name in BASELINE
    if name not in {"09-food-detail-bottom", "19-settings-top", "20-settings-bottom"}
] + [
    "09a-portion-bottom", "09b-food-nutrition", "19a-settings-root", "19b-goals",
    "20a-slots", "20b-api-keys-empty", "20c-sign-out-confirm",
]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=pathlib.Path)
    parser.add_argument("--revision", choices=["baseline", "current"], required=True)
    args = parser.parse_args()
    root = args.directory.resolve(strict=True)
    manifest = json.loads((root / "manifest.json").read_text())
    required = set(BASELINE if args.revision == "baseline" else CURRENT)
    found = {}
    exported = set()
    errors = []
    inventory = []
    for test in manifest:
        for attachment in test["attachments"]:
            filename = attachment["exportedFileName"]
            path = (root / filename).resolve(strict=True)
            if path.parent != root or filename in exported:
                raise SystemExit("Unsafe or duplicated exported filename")
            exported.add(filename)
            name = attachment["suggestedHumanReadableName"]
            if "-FAILED" in name:
                errors.append("Failure-named attachment: " + name)
            # xcresulttool can append an extension and timestamp to named attachments.
            candidates = [
                item for item in required
                if name == item or re.fullmatch(
                    re.escape(item) + r"(?:_[0-9]+_[0-9A-Fa-f-]{36})?\.png", name
                )
            ]
            if not candidates:
                continue
            if len(candidates) != 1:
                raise SystemExit("Ambiguous screenshot name")
            item = candidates[0]
            if item in found:
                errors.append("Duplicate screenshot: " + item)
                continue
            data = path.read_bytes()
            media = subprocess.check_output(
                ["/usr/bin/file", "--brief", "--mime-type", str(path)], text=True
            ).strip()
            if media != "image/png" or data[:8] != b"\x89PNG\r\n\x1a\n" or data[12:16] != b"IHDR":
                errors.append("Not PNG media: " + item)
                continue
            if attachment["isAssociatedWithFailure"]:
                errors.append("Failure-associated screenshot: " + item)
            width, height = struct.unpack(">II", data[16:24])
            found[item] = path
            inventory.append({
                "name": item, "file": filename, "mediaType": media,
                "bytes": len(data), "width": width, "height": height,
                "sha256": hashlib.sha256(data).hexdigest(),
            })
    errors.extend("Missing screenshot: " + name for name in sorted(required - found.keys()))
    result = {"revision": args.revision, "pass": not errors, "errors": errors,
              "screenshots": sorted(inventory, key=lambda item: item["name"])}
    (root.parent / "inventory.json").write_text(json.dumps(result, indent=2) + "\n")
    if errors:
        raise SystemExit("\n".join(errors))
    destination = root.parent / "review"
    destination.mkdir()
    for name, source in found.items():
        shutil.copyfile(source, destination / (name + ".png"))
    print(f"Inventory PASS: {len(found)} unique PNG screenshots")


if __name__ == "__main__":
    main()
