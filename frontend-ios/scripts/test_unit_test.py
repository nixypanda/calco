"""Tests for the native unit-test runner (no Xcode or simulator)."""

import argparse
import os
import sys
import unittest

import dev_simulator as native
import unit_test as runner


class UnitTestRunnerTests(unittest.TestCase):
    def test_defaults_to_whole_unit_target(self):
        command = runner.test_command("UDID", [], False)
        self.assertIn("-only-testing:CalCoTests", command)
        self.assertNotIn(native.MACRO_SKIP_FLAG, command)

    def test_macro_bypass_travels_with_locked_resolution(self):
        command = runner.test_command("UDID", [], True)
        self.assertIn(native.MACRO_SKIP_FLAG, command)
        self.assertIn(native.LOCKFILE_FLAG, command)

    def test_selectors_stay_inside_the_unit_target(self):
        self.assertEqual(runner.selector("MealsTests"), "CalCoTests/MealsTests")
        self.assertEqual(
            runner.selector("CalCoTests/MealsTests"), "CalCoTests/MealsTests"
        )
        with self.assertRaises(argparse.ArgumentTypeError):
            runner.selector("CalCoUITests/CalCoSmokeUITests")

    def test_unknown_suites_are_rejected(self):
        suite = sorted(runner.known_suites())[0]
        runner.require_known_suites([])
        runner.require_known_suites(["CalCoTests", f"CalCoTests/{suite}/test()"])
        with self.assertRaises(native.UsageError):
            runner.require_known_suites([f"CalCoTests/{suite}", "CalCoTests/NoSuchTests"])

    def test_formatter_does_not_hide_a_failed_build(self):
        failing = [sys.executable, "-c", "raise SystemExit(65)"]
        self.assertEqual(runner.run_tests(failing, dict(os.environ), "/bin/cat"), 65)

    def test_formatter_failure_is_reported(self):
        passing = [sys.executable, "-c", ""]
        self.assertEqual(
            runner.run_tests(passing, dict(os.environ), "/usr/bin/false"), 1
        )


if __name__ == "__main__":
    unittest.main()
