"""Automated tests for tools/verify_array_backfill.py.

Drives the script's own scratch-DB selftest (seed legacy arrays ->
apply Migration 1 -> verify zero symmetric diff) and two negative
controls: verify against an un-migrated DB (no child tables) must
fail, and preflight against legacy data with an unknown diary meal
slot must hard-fail.

Run inside the dev environment (psql on PATH, Postgres reachable):
CALCO_TEST_PG_URL overrides the maintenance URL, mirroring the
importer harness convention. No production data is touched.
"""

from __future__ import annotations

import os
import subprocess
import sys
import unittest
import uuid
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / "tools" / "verify_array_backfill.py"
MIGRATION = (
    REPO_ROOT
    / "backend"
    / "migrations"
    / "20261216000000_array_child_tables.sql"
)
MAINTENANCE_URL = os.environ.get(
    "CALCO_TEST_PG_URL", "postgres://calco:calco@localhost:5432/postgres"
)

LEGACY_SCHEMA_SQL = """
CREATE TABLE products (
    id uuid PRIMARY KEY,
    categories text[] NOT NULL DEFAULT '{}'
);
CREATE TABLE staging_products (
    import_id uuid NOT NULL,
    source text NOT NULL,
    source_id text NOT NULL,
    categories text[] NOT NULL DEFAULT '{}',
    PRIMARY KEY (import_id, source, source_id)
);
CREATE TABLE diary_preferences (
    user_id uuid PRIMARY KEY,
    enabled_meal_slots text[] NOT NULL
);
"""


def _psql(url: str, sql: str) -> None:
    result = subprocess.run(
        ["psql", url, "-v", "ON_ERROR_STOP=1", "-c", sql],
        text=True,
        capture_output=True,
        check=False,
    )
    if result.returncode != 0:
        raise AssertionError(f"psql failed: {sql}\n{result.stdout}\n{result.stderr}")


def _psql_file(url: str, path: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["psql", url, "-v", "ON_ERROR_STOP=1", "-f", str(path)],
        text=True,
        capture_output=True,
        check=False,
    )


def _run_script(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPT), *args],
        text=True,
        capture_output=True,
        check=False,
    )


class VerifyArrayBackfillTests(unittest.TestCase):
    def _scratch_db(self) -> tuple[str, str]:
        name = f"verify_array_pytest_{uuid.uuid4().hex[:12]}"
        prefix = MAINTENANCE_URL.rsplit("/", 1)[0]
        url = f"{prefix}/{name}"
        _psql(MAINTENANCE_URL, f'CREATE DATABASE "{name}"')
        self.addCleanup(
            lambda: _psql(
                MAINTENANCE_URL, f'DROP DATABASE IF EXISTS "{name}" WITH (FORCE)'
            )
        )
        return name, url

    def test_selftest_passes(self) -> None:
        result = _run_script("selftest")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PASS: selftest complete", result.stdout)
        self.assertIn("zero symmetric difference", result.stdout)

    def test_verify_fails_without_child_tables(self) -> None:
        _name, url = self._scratch_db()
        _psql(url, LEGACY_SCHEMA_SQL)
        result = _run_script("--database-url", url, "verify")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("FAIL", result.stdout)

    def test_preflight_hard_fails_on_empty_diary_array(self) -> None:
        _name, url = self._scratch_db()
        _psql(url, LEGACY_SCHEMA_SQL)
        _psql(
            url,
            "INSERT INTO diary_preferences VALUES "
            "('77777777-7777-7777-7777-777777777777', ARRAY[]::text[]);",
        )
        result = _run_script("--database-url", url, "preflight")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("empty slot arrays", result.stdout)

    def test_migration_fails_fast_on_unknown_meal_slot(self) -> None:
        _name, url = self._scratch_db()
        _psql(url, LEGACY_SCHEMA_SQL)
        _psql(
            url,
            "INSERT INTO diary_preferences VALUES "
            "('77777777-7777-7777-7777-777777777777', ARRAY['brunch']);",
        )
        result = _psql_file(url, MIGRATION)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown meal slots", result.stderr)

    def test_verify_fails_when_diary_parent_has_no_slots(self) -> None:
        _name, url = self._scratch_db()
        _psql(url, LEGACY_SCHEMA_SQL)
        _psql(
            url,
            "INSERT INTO diary_preferences VALUES "
            "('77777777-7777-7777-7777-777777777777', ARRAY['lunch']);",
        )
        self.assertEqual(_psql_file(url, MIGRATION).returncode, 0)
        _psql(
            url,
            "DELETE FROM diary_preference_meal_slots "
            "WHERE user_id = '77777777-7777-7777-7777-777777777777';",
        )
        result = _run_script("--database-url", url, "verify")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("every parent has at least one child slot", result.stdout)

    def test_reconcile_resyncs_child_tables_from_legacy(self) -> None:
        _name, url = self._scratch_db()
        _psql(url, LEGACY_SCHEMA_SQL)
        _psql(
            url,
            "INSERT INTO products VALUES "
            "('11111111-1111-1111-1111-111111111111', ARRAY['before']);",
        )
        self.assertEqual(_psql_file(url, MIGRATION).returncode, 0)

        # Simulate old-binary writes during a rollback window: only
        # the legacy array changes; the child table is now stale.
        _psql(
            url,
            "UPDATE products SET categories = ARRAY['after-rollback'] "
            "WHERE id = '11111111-1111-1111-1111-111111111111';",
        )
        diverged = _run_script("--database-url", url, "verify")
        self.assertNotEqual(diverged.returncode, 0)

        reconciled = _run_script("--database-url", url, "reconcile")
        self.assertEqual(reconciled.returncode, 0, reconciled.stdout + reconciled.stderr)
        self.assertIn("reconcile: child tables resynced", reconciled.stdout)

        rows = subprocess.run(
            [
                "psql",
                url,
                "-A",
                "-t",
                "-c",
                "SELECT category FROM product_categories ORDER BY category",
            ],
            text=True,
            capture_output=True,
            check=True,
        ).stdout.splitlines()
        self.assertEqual(rows, ["after-rollback"])

    def test_preflight_hard_fails_on_unknown_meal_slot(self) -> None:
        _name, url = self._scratch_db()
        _psql(url, LEGACY_SCHEMA_SQL)
        _psql(
            url,
            "INSERT INTO diary_preferences VALUES "
            "('77777777-7777-7777-7777-777777777777', ARRAY['brunch']);",
        )
        result = _run_script("--database-url", url, "preflight")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown meal slots", result.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
