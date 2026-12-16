"""Automated tests for tools/verify_float8_migration.py.

Creates a throwaway Postgres database with the script's expected tables,
seeds amount rows covering NULLs, zero, 12dp legacies, tiny values and a
large value, then drives the script's snapshot -> migrate -> compare
phases. A tampered (6dp-truncated) value must fail the compare gate.
Also tests the api-diff helper against two stub HTTP servers.

Run inside the dev environment (psql on PATH, Postgres reachable):
CALCO_TEST_PG_URL overrides the maintenance URL, mirroring the importer
harness convention. No production data is touched.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import threading
import unittest
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / "tools" / "verify_float8_migration.py"
MIGRATION = (
    REPO_ROOT
    / "backend"
    / "migrations"
    / "postgres"
    / "20261215000000_numeric_to_double_precision.sql"
)
MAINTENANCE_URL = os.environ.get(
    "CALCO_TEST_PG_URL", "postgres://calco:calco@localhost:5432/postgres"
)

SCHEMA_SQL = """
CREATE TABLE units (code text PRIMARY KEY, canonical_grams numeric);
CREATE TABLE products (id uuid PRIMARY KEY, default_quantity numeric);
CREATE TABLE product_nutrients (
    product_id uuid NOT NULL, nutrient_id uuid NOT NULL,
    amount_per_100g numeric NOT NULL,
    PRIMARY KEY (product_id, nutrient_id));
CREATE TABLE product_servings (id uuid PRIMARY KEY, grams_per_unit numeric NOT NULL);
CREATE TABLE food_logs (id uuid PRIMARY KEY, quantity numeric NOT NULL);
CREATE TABLE food_log_nutrients (
    food_log_id uuid NOT NULL, nutrient_id uuid NOT NULL,
    amount numeric NOT NULL,
    PRIMARY KEY (food_log_id, nutrient_id));
CREATE TABLE meals (id uuid PRIMARY KEY, total_quantity_amount numeric);
CREATE TABLE meal_components (id uuid PRIMARY KEY, quantity numeric NOT NULL);
CREATE TABLE staging_product_nutrients (
    import_id uuid NOT NULL, source text NOT NULL, source_id text NOT NULL,
    nutrient_code text NOT NULL, amount_per_100g numeric NOT NULL,
    PRIMARY KEY (import_id, source, source_id, nutrient_code));
CREATE TABLE staging_product_servings (
    import_id uuid NOT NULL, source text NOT NULL, source_id text NOT NULL,
    unit text NOT NULL, grams_per_unit numeric NOT NULL,
    PRIMARY KEY (import_id, source, source_id, unit));
CREATE TABLE goal_target_versions (
    id uuid PRIMARY KEY, calorie_target numeric NOT NULL,
    protein_target_g numeric NOT NULL, carbs_target_g numeric NOT NULL,
    fat_target_g numeric NOT NULL);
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


def _run_script(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPT), *args],
        text=True,
        capture_output=True,
        check=False,
    )


class VerifyFloat8MigrationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.db_name = f"verify_float8_test_{uuid.uuid4().hex[:12]}"
        prefix = MAINTENANCE_URL.rsplit("/", 1)[0]
        self.url = f"{prefix}/{self.db_name}"
        _psql(MAINTENANCE_URL, f'CREATE DATABASE "{self.db_name}"')
        _psql(self.url, SCHEMA_SQL)
        self._seed()

    def tearDown(self) -> None:
        _psql(
            MAINTENANCE_URL,
            f'DROP DATABASE IF EXISTS "{self.db_name}" WITH (FORCE)',
        )

    def _seed(self) -> None:
        product = "11111111-1111-1111-1111-111111111111"
        nutrient = "22222222-2222-2222-2222-222222222222"
        log = "33333333-3333-3333-3333-333333333333"
        imp = "44444444-4444-4444-4444-444444444444"
        _psql(
            self.url,
            f"""
            INSERT INTO units VALUES ('g', 1), ('ug', 0.000001), ('ml', NULL);
            INSERT INTO products VALUES
                ('{product}', 840000000.1234567),
                ('55555555-5555-5555-5555-555555555555', 33.333333333333),
                ('66666666-6666-6666-6666-666666666666', 0),
                ('77777777-7777-7777-7777-777777777777', NULL),
                ('88888888-8888-8888-8888-888888888888', 0.0000003);
            INSERT INTO product_nutrients VALUES ('{product}', '{nutrient}', 52.345678901234);
            INSERT INTO product_servings VALUES
                ('99999999-9999-9999-9999-999999999999', 2.5);
            INSERT INTO food_logs VALUES ('{log}', 250);
            INSERT INTO food_log_nutrients VALUES ('{log}', '{nutrient}', 0.0000003);
            INSERT INTO meals VALUES
                ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 300),
                ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', NULL);
            INSERT INTO meal_components VALUES
                ('cccccccc-cccc-cccc-cccc-cccccccccccc', 37.5);
            INSERT INTO staging_product_nutrients VALUES
                ('{imp}', 'OFF', 's1', 'ENERGY_KCAL', 1e-06);
            INSERT INTO staging_product_servings VALUES
                ('{imp}', 'OFF', 's1', 'g', 100.00);
            INSERT INTO goal_target_versions VALUES
                ('dddddddd-dddd-dddd-dddd-dddddddddddd', 2100, 150, 240, 60);
            """,
        )

    def _snapshot_and_migrate(self) -> None:
        result = _run_script("--database-url", self.url, "snapshot")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        apply = subprocess.run(
            ["psql", self.url, "-v", "ON_ERROR_STOP=1", "-f", str(MIGRATION)],
            text=True,
            capture_output=True,
            check=False,
        )
        self.assertEqual(apply.returncode, 0, apply.stdout + apply.stderr)

    def test_honest_conversion_passes_oracle(self) -> None:
        self._snapshot_and_migrate()
        result = _run_script("--database-url", self.url, "compare")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("goal_target_versions.calorie_target", result.stdout)
        self.assertIn("max_ulp_frac", result.stdout)

    def test_tampered_truncation_fails_oracle(self) -> None:
        self._snapshot_and_migrate()
        # Truncating a 12dp legacy value to 6dp after migration must fail
        # the nearest-f64 oracle (error >> 0.5 ulp).
        _psql(
            self.url,
            "UPDATE products SET default_quantity = 33.333333 "
            "WHERE default_quantity > 33.333333 AND default_quantity < 33.333334",
        )
        result = _run_script("--database-url", self.url, "compare")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("products.default_quantity", result.stdout)
        self.assertIn("FAIL", result.stdout)

    def test_missing_row_fails_count_gate(self) -> None:
        self._snapshot_and_migrate()
        _psql(self.url, "DELETE FROM units WHERE code = 'ug'")
        result = _run_script("--database-url", self.url, "compare")
        self.assertNotEqual(result.returncode, 0, result.stdout)


class _StubHandler(BaseHTTPRequestHandler):
    payloads: dict[str, object] = {}

    def do_GET(self) -> None:  # noqa: N802 - http.server API
        body = json.dumps(self.payloads.get(self.path, {})).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: object) -> None:
        pass


class ApiDiffTests(unittest.TestCase):
    def _serve(self, payloads: dict[str, object]) -> tuple[ThreadingHTTPServer, str]:
        handler = type(
            "Handler", (_StubHandler,), {"payloads": payloads}
        )
        server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        host, port = server.server_address[:2]
        return server, f"http://127.0.0.1:{port}"

    def test_api_diff_identical_then_different(self) -> None:
        payload = {"/amounts": {"items": [{"amount": "0.000001", "qty": "250"}]}}
        _, old_base = self._serve(payload)
        _, new_base = self._serve(payload)
        result = _run_script(
            "api-diff",
            "--old-base-url", old_base,
            "--new-base-url", new_base,
            "--path", "/amounts",
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        changed = {"/amounts": {"items": [{"amount": "0.000002", "qty": "250"}]}}
        _, new_base = self._serve(changed)
        result = _run_script(
            "api-diff",
            "--old-base-url", old_base,
            "--new-base-url", new_base,
            "--path", "/amounts",
        )
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("/amounts.items[0].amount", result.stdout)


if __name__ == "__main__":
    unittest.main()
