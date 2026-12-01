"""Build-setting guard for the Test-only E2E cookie seeder."""

from __future__ import annotations

import re
import unittest
from pathlib import Path


PROJECT = (
    Path(__file__).resolve().parents[1]
    / "CalCo.xcodeproj"
    / "project.pbxproj"
)


def target_conditions(project: str, target_name: str) -> dict[str, set[str]]:
    targets = project.split("/* Begin PBXNativeTarget section */", 1)[1].split(
        "/* End PBXNativeTarget section */", 1
    )[0]
    target = re.search(
        rf'^\s*([A-F0-9]+) /\* {re.escape(target_name)} \*/ = \{{\s*'
        rf"isa = PBXNativeTarget;(?P<body>.*?)^\s*\}};",
        targets,
        re.MULTILINE | re.DOTALL,
    )
    if target is None:
        raise AssertionError(f"Target {target_name!r} is missing.")
    list_match = re.search(
        r"buildConfigurationList = ([A-F0-9]+) /\* Build configuration list",
        target.group("body"),
    )
    if list_match is None:
        raise AssertionError(f"Target {target_name!r} has no configuration list.")

    configuration_lists = project.split(
        "/* Begin XCConfigurationList section */", 1
    )[1].split("/* End XCConfigurationList section */", 1)[0]
    config_list = re.search(
        rf'^\s*{list_match.group(1)} /\*.*?= \{{(?P<body>.*?)^\s*\}};',
        configuration_lists,
        re.MULTILINE | re.DOTALL,
    )
    if config_list is None:
        raise AssertionError(f"Configuration list for {target_name!r} is missing.")

    configuration_ids = re.findall(
        r"([A-F0-9]+) /\* (Debug|Test|Release) \*/",
        config_list.group("body"),
    )
    result: dict[str, set[str]] = {}
    for configuration_id, name in configuration_ids:
        config = re.search(
            rf"^\s*{configuration_id} /\* {name} \*/ = \{{\s*"
            rf"isa = XCBuildConfiguration;\s*"
            rf"buildSettings = \{{(?P<settings>.*?)^\s*\}};\s*"
            rf"name = {name};",
            project,
            re.MULTILINE | re.DOTALL,
        )
        if config is None:
            raise AssertionError(f"{target_name} {name} settings are missing.")
        setting = re.search(
            r"^\s*SWIFT_ACTIVE_COMPILATION_CONDITIONS = ([^;]+);",
            config.group("settings"),
            re.MULTILINE,
        )
        value = setting.group(1).strip().strip('"') if setting else ""
        result[name] = set(value.split())
    return result


class E2EConfigurationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.project = PROJECT.read_text(encoding="utf-8")

    def test_cookie_seeder_condition_exists_only_in_app_test_configuration(self):
        conditions = target_conditions(self.project, "CalCo")
        self.assertIn("CALCO_E2E", conditions["Test"])
        self.assertNotIn("CALCO_E2E", conditions["Debug"])
        self.assertNotIn("CALCO_E2E", conditions["Release"])
        self.assertEqual(
            [name for name, values in conditions.items() if "CALCO_E2E" in values],
            ["Test"],
        )
        self.assertIn("CALCO_TEST", conditions["Test"])

    def test_unit_test_e2e_seeder_tests_are_test_configuration_only(self):
        conditions = target_conditions(self.project, "CalCoTests")
        self.assertIn("CALCO_TEST", conditions["Test"])
        self.assertNotIn("CALCO_TEST", conditions["Debug"])
        self.assertTrue(
            all("CALCO_E2E" not in values for values in conditions.values())
        )


if __name__ == "__main__":
    unittest.main()
