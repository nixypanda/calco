"""Source-level regression guards for the native design system."""

from __future__ import annotations

import os
import re
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
IOS_ROOT = os.path.dirname(SCRIPTS_DIR)
HOST_DIRS = ("App", "Component", "Page", "View")
UI_DIR = os.path.join(IOS_ROOT, "Ui")

STRING_RE = re.compile(r'"(?:\\.|[^"\\\n])*"')
BLOCK_COMMENT_RE = re.compile(r"/\*.*?\*/", re.DOTALL)
LINE_COMMENT_RE = re.compile(r"//[^\n]*")
OBJECT_RE = re.compile(r"(?ms)^\t\t([0-9A-F]{24})(?: /\*.*?\*/)? = \{\n(.*?)^\t\t\};")

# The remaining direct colours are intentional non-notice presentation.
STATUS_COLOUR_ALLOWLIST: dict[str, int] = {
    "Page/FoodLog/FoodLogEntry.swift": 1,  # destructive Delete label in the log editor
    "Page/Settings/SettingsApiKeys.swift": 1,  # uncertain-create heading; not a status notice
}

UI_TYPES_BY_FILE = {
    "UiAction": ["UiAction"],
    "ContentState": ["ContentState"],
    "Notice": ["Notice"],
    "PinnedActionBar": ["PinnedActionBar", "PinnedActionLabel"],
    "NutritionSummaryRow": ["NutritionSummaryRow"],
    "MacroSummary": ["MacroSummary"],
    "MacroBar": ["MacroBarStyle"],
    "Toast": ["Toast"],
}

SINGLE_HOST_EXCEPTIONS = {
    "Toast": (
        "App/WindowRoot.swift",
        "Window-level feedback must render and announce once across tabs.",
    ),
}


def swift_files(directory: str) -> list[str]:
    found: list[str] = []
    if not os.path.isdir(directory):
        return found
    for root, _, files in os.walk(directory):
        found.extend(
            os.path.join(root, name) for name in files if name.endswith(".swift")
        )
    return sorted(found)


def hosts() -> list[str]:
    return sorted(
        path
        for name in HOST_DIRS
        for path in swift_files(os.path.join(IOS_ROOT, name))
    )


def source_code(path: str) -> str:
    with open(path, encoding="utf-8") as handle:
        source = handle.read()
    # Mask string contents before comment removal, so URL slashes aren't comments.
    source = STRING_RE.sub(lambda match: " " * len(match.group()), source)
    source = BLOCK_COMMENT_RE.sub(
        lambda match: "\n" * match.group().count("\n"), source
    )
    return LINE_COMMENT_RE.sub("", source)


def location(path: str, source: str, match: re.Match[str], token: str) -> str:
    line = source.count("\n", 0, match.start()) + 1
    return f"{os.path.relpath(path, IOS_ROOT)}:{line}: {token}"


class DesignSystemRegressionTests(unittest.TestCase):
    def test_empty_states_use_content_state(self):
        pattern = re.compile(r"\bContentUnavailableView\b")
        failures = []
        for path in hosts():
            source = source_code(path)
            failures.extend(
                location(path, source, match, match.group())
                for match in pattern.finditer(source)
            )
        self.assertEqual(failures, [], "\n".join(failures))

    def test_retired_helpers_stay_deleted(self):
        failures = []
        patterns = (
            re.compile(r"\bBriefCapsuleProgressStyle\b"),
            re.compile(r"\bnoticeRow\s*\("),
        )
        for path in hosts() + swift_files(UI_DIR):
            source = source_code(path)
            for pattern in patterns:
                failures.extend(
                    location(path, source, match, match.group())
                    for match in pattern.finditer(source)
                )
        barcode = os.path.join(IOS_ROOT, "Component", "BarcodeScan.swift")
        if os.path.exists(barcode):
            source = source_code(barcode)
            for match in re.finditer(r"\bstruct\s+Content\b", source):
                failures.append(location(barcode, source, match, "struct Content"))
        self.assertEqual(failures, [], "\n".join(failures))

    def test_status_colours_come_from_notice(self):
        pattern = re.compile(
            r"\.foreground(?:Style|Color)\(\s*(?:Color)?\."
            r"(?:red|green|orange)\s*\)"
        )
        failures = []
        for path in hosts():
            relpath = os.path.relpath(path, IOS_ROOT)
            source = source_code(path)
            matches = list(pattern.finditer(source))
            allowed = STATUS_COLOUR_ALLOWLIST.get(relpath, 0)
            for match in matches[allowed:]:
                failures.append(location(path, source, match, match.group()))
            if len(matches) != allowed and allowed:
                failures.append(
                    f"{relpath}:1: expected {allowed} status-colour match(es), "
                    f"found {len(matches)}"
                )
        self.assertEqual(failures, [], "\n".join(failures))

    def test_ui_primitives_are_reused(self):
        failures = []
        ui_paths = swift_files(UI_DIR)
        actual_stems = {os.path.splitext(os.path.basename(path))[0] for path in ui_paths}
        for stem in sorted(actual_stems - UI_TYPES_BY_FILE.keys()):
            path = os.path.join(UI_DIR, stem + ".swift")
            failures.append(f"{os.path.relpath(path, IOS_ROOT)}:1: unmapped Ui file")

        host_sources = [(path, source_code(path)) for path in hosts()]
        for stem, type_names in UI_TYPES_BY_FILE.items():
            for name in type_names:
                suffix = r"\s*(?:\(|\{)" if name == "PinnedActionBar" else r"\s*\("
                pattern = re.compile(rf"\b{re.escape(name)}{suffix}")
                host_files: set[str] = set()
                call_sites = 0
                for path, source in host_sources:
                    declaration = re.compile(
                        rf"\b(?:struct|enum|class|extension|func)\s+{re.escape(name)}\b"
                    )
                    for match in pattern.finditer(source):
                        line_start = source.rfind("\n", 0, match.start()) + 1
                        line_end = source.find("\n", match.start())
                        if line_end < 0:
                            line_end = len(source)
                        if declaration.search(source[line_start:line_end]):
                            continue
                        host_files.add(path)
                        call_sites += 1
                if name in SINGLE_HOST_EXCEPTIONS:
                    continue
                required = 2
                actual = call_sites if name == "MacroBarStyle" else len(host_files)
                if actual < required:
                    failures.append(
                        f"Ui/{stem}.swift:1: {name}() used {actual} time(s); "
                        f"requires {required}"
                    )
        self.assertEqual(failures, [], "\n".join(failures))

    def test_toast_has_documented_window_root_single_host(self):
        self.assertEqual(set(SINGLE_HOST_EXCEPTIONS), {"Toast"})
        allowed_host, reason = SINGLE_HOST_EXCEPTIONS["Toast"]
        self.assertEqual(allowed_host, "App/WindowRoot.swift")
        self.assertTrue(reason.strip(), "Toast's single-host exception needs a reason")

        pattern = re.compile(r"\bToast\s*\(")
        actual_hosts = {
            os.path.relpath(path, IOS_ROOT)
            for path, source in ((path, source_code(path)) for path in hosts())
            if pattern.search(source)
        }
        self.assertEqual(actual_hosts, {allowed_host})

    def test_ui_is_generic(self):
        patterns = (
            re.compile(r"\bString\s*\(\s*localized\s*:"),
            re.compile(r"\bimport\s+ComposableArchitecture\b"),
            re.compile(r"\bStoreOf\b"),
            re.compile(r"\bDiaryMacroKind\b"),
        )
        failures = []
        for path in swift_files(UI_DIR):
            source = source_code(path)
            for pattern in patterns:
                failures.extend(
                    location(path, source, match, match.group())
                    for match in pattern.finditer(source)
                )
        self.assertEqual(failures, [], "\n".join(failures))

    def test_ui_group_is_app_only(self):
        project = os.path.join(IOS_ROOT, "CalCo.xcodeproj", "project.pbxproj")
        with open(project, encoding="utf-8") as handle:
            text = handle.read()
        objects = list(OBJECT_RE.finditer(text))
        ui_groups = [
            match
            for match in objects
            if "isa = PBXFileSystemSynchronizedRootGroup;" in match.group(2)
            and re.search(r"(?m)^\s*path = Ui;\s*$", match.group(2))
        ]
        self.assertEqual(len(ui_groups), 1, "expected exactly one Ui synchronized group")
        ui_id = ui_groups[0].group(1)

        main_match = re.search(r"\bmainGroup\s*=\s*([0-9A-F]{24})\s*;", text)
        self.assertIsNotNone(main_match, "mainGroup reference not found")
        main_id = main_match.group(1)
        main_objects = [match for match in objects if match.group(1) == main_id]
        self.assertEqual(len(main_objects), 1, "main PBXGroup object not found")
        main_body = main_objects[0].group(2)
        children = re.search(r"\bchildren\s*=\s*\((.*?)\);", main_body, re.DOTALL)
        self.assertIsNotNone(children, "main PBXGroup children list not found")
        self.assertIn(ui_id, children.group(1), f"{ui_id}: absent from main group children")

        found_targets: dict[str, str] = {}
        for match in objects:
            body = match.group(2)
            if "isa = PBXNativeTarget;" not in body:
                continue
            name_match = re.search(r"(?m)^\s*name = ([^;]+);", body)
            if name_match:
                found_targets[name_match.group(1).strip('"')] = body
        for target_name in ("CalCo", "CalCoTests", "CalCoUITests"):
            self.assertIn(target_name, found_targets, f"target {target_name} not found")
        app_groups = re.search(
            r"\bfileSystemSynchronizedGroups\s*=\s*\((.*?)\);",
            found_targets["CalCo"],
            re.DOTALL,
        )
        self.assertIsNotNone(app_groups, "CalCo synchronized groups list not found")
        self.assertIn(ui_id, app_groups.group(1), f"{ui_id}: absent from CalCo target")
        for target_name in ("CalCoTests", "CalCoUITests"):
            groups = re.search(
                r"\bfileSystemSynchronizedGroups\s*=\s*\((.*?)\);",
                found_targets[target_name],
                re.DOTALL,
            )
            self.assertIsNotNone(
                groups, f"{target_name} synchronized groups list not found"
            )
            self.assertNotIn(
                ui_id, groups.group(1), f"{ui_id}: present in {target_name}"
            )


if __name__ == "__main__":
    unittest.main()
