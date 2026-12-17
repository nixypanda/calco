"""Tests for tools/sqlite/shell-init.sql and `just db-shell`."""

from __future__ import annotations

import re
import sqlite3
import tempfile
import unittest
from pathlib import Path

import support


MARKERS: dict[str, str] = {
    "identities": "username = 'probe_identity'",
    "user_profiles": "display_name = 'Probe Profile'",
    "sessions": "session_token_hash = 'probe-session'",
    "auth_audit_events": "event_type = 'probe_event'",
    "nutrients": "code = 'PROBE_NUTRIENT'",
    "units": "code = 'g'",
    "products": "source = 'USDA' AND source_id = 'probe-1'",
    "product_nutrients": "amount_per_100g = 1.0",
    "product_servings": "unit = 'serving'",
    "product_categories": "category = 'probe'",
    "food_logs": "item_name = 'Probe Log'",
    "food_log_nutrients": "amount = 1.0",
    "meals": "name = 'Probe Meal'",
    "meal_components": (
        "id = X'0198C2E47A1B7C3D9E2F112233445566'",
        "id = '0198c2e4-7a1b-7c3d-9e2f-112233445566'",
    ),
    "imports": "source = 'probe'",
    "staging_products": "source = 'probe' AND source_id = 'probe-1'",
    "staging_product_nutrients": "nutrient_code = 'ENERGY_KCAL'",
    "staging_product_servings": "unit = 'serving'",
    "staging_product_categories": "category = 'probe'",
    "import_errors": "error = 'probe error'",
    "goal_target_versions": "effective_from = '2026-12-15'",
    "diary_preferences": (
        "user_id = X'0198C2E47A1B7C3D9E2F112233445566'",
        "user_id = '0198c2e4-7a1b-7c3d-9e2f-112233445566'",
    ),
    "diary_preference_meal_slots": "meal_slot = 'breakfast'",
    "api_keys": "token_hash = 'probe-hash'",
}


def _insert_probes(db_path: Path) -> None:
    K = support.UUID_BLOB
    T = support.TIMESTAMP_US
    conn = sqlite3.connect(str(db_path))
    try:
        conn.execute(
            "INSERT INTO identities (id, username, password_hash, role, status, "
            "created_at, updated_at, session_security_stamp) VALUES (?,?,?,?,?,?,?,?)",
            (K, "probe_identity", "hash", "user", "active", T, T, K),
        )
        conn.execute(
            "INSERT INTO nutrients (id, code, name, unit, category, created_at) "
            "VALUES (?,?,?,?,?,?)",
            (K, "PROBE_NUTRIENT", "Probe Nutrient", "g", "macro", T),
        )
        conn.execute(
            "INSERT INTO user_profiles (id, identity_id, display_name, "
            "created_at, updated_at) VALUES (?,?,?,?,?)",
            (K, K, "Probe Profile", T, T),
        )
        conn.execute(
            "INSERT INTO sessions (id, identity_id, session_token_hash, "
            "created_at, last_seen_at, expires_at, revoked_at, "
            "identity_security_stamp) VALUES (?,?,?,?,?,?,?,?)",
            (K, K, "probe-session", T, T, T, None, K),
        )
        conn.execute(
            "INSERT INTO auth_audit_events (id, actor_identity_id, "
            "target_identity_id, event_type, metadata, created_at) "
            "VALUES (?,?,?,?,?,?)",
            (K, None, None, "probe_event", "{}", T),
        )
        conn.execute(
            "INSERT INTO products (id, source, source_id, user_id, visibility, "
            "barcode, name, brand, default_quantity, default_unit, deleted_at, "
            "created_at, updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (K, "USDA", "probe-1", None, "global", None, "Probe Food",
             None, None, None, None, T, T),
        )
        conn.execute(
            "INSERT INTO product_nutrients (product_id, nutrient_id, "
            "amount_per_100g, source, confidence, created_at, updated_at) "
            "VALUES (?,?,?,?,?,?,?)",
            (K, K, 1.0, None, None, T, T),
        )
        conn.execute(
            "INSERT INTO product_servings (id, product_id, unit, grams_per_unit, "
            "created_at, position) VALUES (?,?,?,?,?,?)",
            (K, K, "serving", 100.0, T, 0),
        )
        conn.execute(
            "INSERT INTO product_categories (product_id, category) VALUES (?,?)",
            (K, "probe"),
        )
        conn.execute(
            "INSERT INTO food_logs (id, user_id, meal_slot, item_product_id, "
            "item_meal_id, quantity, unit, notes, created_at, updated_at, "
            "item_name, item_brand, log_date, device_timezone, idempotency_key, "
            "request_fingerprint) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (K, K, None, None, None, 1.0, "g", None, T, T, "Probe Log",
             None, "2026-12-15", None, None, None),
        )
        conn.execute(
            "INSERT INTO food_log_nutrients (food_log_id, nutrient_id, amount, "
            "unit) VALUES (?,?,?,?)",
            (K, K, 1.0, "g"),
        )
        conn.execute(
            "INSERT INTO meals (id, user_id, name, notes, total_quantity_amount, "
            "total_quantity_unit, created_at, updated_at) VALUES (?,?,?,?,?,?,?,?)",
            (K, K, "Probe Meal", None, None, None, T, T),
        )
        conn.execute(
            "INSERT INTO meal_components (id, meal_id, component_product_id, "
            "component_meal_id, quantity, unit, created_at) VALUES (?,?,?,?,?,?,?)",
            (K, K, K, None, 1.0, "g", T),
        )
        conn.execute(
            "INSERT INTO imports (id, source, status, created_by, created_at, "
            "committed_at, failed_at, products_created, products_updated, "
            "nutrients_written, servings_written, errors_logged) "
            "VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
            (K, "probe", "pending", None, T, None, None, None, None, None,
             None, None),
        )
        conn.execute(
            "INSERT INTO staging_products (import_id, source, source_id, barcode, "
            "name, brand, raw_payload, row_number) VALUES (?,?,?,?,?,?,?,?)",
            (K, "probe", "probe-1", None, "Probe Staged", None, "{}", None),
        )
        conn.execute(
            "INSERT INTO staging_product_nutrients (import_id, source, source_id, "
            "nutrient_code, amount_per_100g, raw_payload, row_number) "
            "VALUES (?,?,?,?,?,?,?)",
            (K, "probe", "probe-1", "ENERGY_KCAL", 1.0, None, None),
        )
        conn.execute(
            "INSERT INTO staging_product_servings (import_id, source, source_id, "
            "unit, grams_per_unit, raw_payload, row_number) VALUES (?,?,?,?,?,?,?)",
            (K, "probe", "probe-1", "serving", 100.0, None, None),
        )
        conn.execute(
            "INSERT INTO staging_product_categories (import_id, source, "
            "source_id, category) VALUES (?,?,?,?)",
            (K, "probe", "probe-1", "probe"),
        )
        conn.execute(
            "INSERT INTO import_errors (id, import_id, row_number, error, "
            "raw_payload, created_at) VALUES (?,?,?,?,?,?)",
            (K, K, None, "probe error", None, T),
        )
        conn.execute(
            "INSERT INTO goal_target_versions (id, user_id, effective_from, "
            "calorie_target, protein_target_g, carbs_target_g, fat_target_g, "
            "created_at, updated_at) VALUES (?,?,?,?,?,?,?,?,?)",
            (K, K, "2026-12-15", 2000.0, 100.0, 200.0, 50.0, T, T),
        )
        conn.execute(
            "INSERT INTO diary_preferences (user_id, created_at, updated_at) "
            "VALUES (?,?,?)",
            (K, T, T),
        )
        conn.execute(
            "INSERT INTO diary_preference_meal_slots (user_id, meal_slot) "
            "VALUES (?,?)",
            (K, "breakfast"),
        )
        conn.execute(
            "INSERT INTO api_keys (id, identity_id, identity_security_stamp, "
            "name, token_hash, token_hint, scope, created_at, last_used_at, "
            "expires_at, revoked_at) VALUES (?,?,?,?,?,?,?,?,?,?,?)",
            (K, K, K, "Probe Key", "probe-hash", "calco_pat_probe", "read",
             T, None, None, None),
        )
        conn.commit()
    finally:
        conn.close()


class ShellInitTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._tmp = tempfile.TemporaryDirectory(prefix="calco-shell-init-")
        cls.db_path = Path(cls._tmp.name) / "probe.db"
        support.migrate_temp_db(cls.db_path)
        _insert_probes(cls.db_path)

    @classmethod
    def tearDownClass(cls) -> None:
        cls._tmp.cleanup()

    def test_all_views_transform_probe_rows(self) -> None:
        shell_sql = support.SHELL_INIT.read_text(encoding="utf-8")
        conn = sqlite3.connect(str(self.db_path))
        try:
            conn.executescript(support.strip_dot_lines(shell_sql))
            temp_views = conn.execute(
                "SELECT count(*) FROM sqlite_temp_master WHERE type='view'"
            ).fetchone()[0]
            self.assertEqual(temp_views, 24)
            for table in support.APP_TABLES:
                view = f"{table}_v"
                base_info = conn.execute(
                    f'PRAGMA table_info("{table}")'
                ).fetchall()
                base_columns = [row[1] for row in base_info]
                base_types = {row[1]: (row[2] or "").upper() for row in base_info}
                marker = MARKERS[table]
                base_marker, view_marker = (
                    marker if isinstance(marker, tuple) else (marker, marker)
                )
                base_rows = conn.execute(
                    f'SELECT * FROM main."{table}" WHERE {base_marker}'
                ).fetchall()
                self.assertEqual(len(base_rows), 1, table)
                base_row = base_rows[0]
                cursor = conn.execute(
                    f'SELECT * FROM "{view}" WHERE {view_marker}'
                )
                view_columns = [col[0] for col in cursor.description or []]
                self.assertEqual(view_columns, base_columns, view)
                view_rows = cursor.fetchall()
                self.assertEqual(len(view_rows), 1, view)
                view_row = dict(zip(view_columns, view_rows[0]))
                for column, base_value in zip(base_columns, base_row):
                    value = view_row[column]
                    if base_value is None:
                        self.assertIsNone(value, f"{view}.{column} NULL")
                    elif base_types[column] == "BLOB":
                        self.assertEqual(
                            value, support.UUID_TEXT, f"{view}.{column}"
                        )
                    elif column in support.TIMESTAMP_COLUMNS:
                        self.assertEqual(
                            value, support.TIMESTAMP_TEXT, f"{view}.{column}"
                        )
                    else:
                        self.assertEqual(
                            value, base_value, f"{view}.{column} passthrough"
                        )
            # Seeded rows keep their canonical converted values.
            energy = conn.execute(
                "SELECT id, created_at FROM nutrients_v WHERE code='ENERGY_KCAL'"
            ).fetchone()
            self.assertEqual(
                energy,
                (
                    support.SEED_ENERGY_UUID_TEXT,
                    "2026-01-01T00:00:00.000000Z",
                ),
            )
            unit = conn.execute(
                "SELECT code, name, kind, canonical_grams FROM units_v "
                "WHERE code='g'"
            ).fetchone()
            self.assertEqual(unit, ("g", "Gram", "mass", 1.0))
        finally:
            conn.close()

    def test_timestamp_edge_values(self) -> None:
        with tempfile.TemporaryDirectory(prefix="calco-shell-ts-") as tmp:
            db = Path(tmp) / "edge.db"
            support.migrate_temp_db(db)
            edges = {
                -1: "1969-12-31T23:59:59.999999Z",
                -500000: "1969-12-31T23:59:59.500000Z",
                0: "1970-01-01T00:00:00.000000Z",
                253402300799999999: "9999-12-31T23:59:59.999999Z",
                253402300800000000: "253402300800000000",
            }
            conn = sqlite3.connect(str(db))
            try:
                conn.execute("PRAGMA ignore_check_constraints = ON")
                for index, micros in enumerate(edges):
                    conn.execute(
                        "INSERT INTO nutrients (id, code, name, unit, category, "
                        "created_at) VALUES (?,?,?,?,?,?)",
                        (
                            index.to_bytes(16, "big"),
                            f"EDGE_{index}",
                            f"Edge {index}",
                            "g",
                            "macro",
                            micros,
                        ),
                    )
                conn.commit()
                conn.executescript(
                    support.strip_dot_lines(
                        support.SHELL_INIT.read_text(encoding="utf-8")
                    )
                )
                for index, (micros, expected) in enumerate(edges.items()):
                    actual = conn.execute(
                        "SELECT created_at FROM nutrients_v WHERE code=?",
                        (f"EDGE_{index}",),
                    ).fetchone()[0]
                    self.assertEqual(
                        actual, expected, f"timestamp {micros}"
                    )
                    self.assertEqual(actual is None, False)
            finally:
                conn.close()

    def test_views_are_temp_and_preserve_columns(self) -> None:
        def main_objects() -> list[tuple[object, ...]]:
            conn = sqlite3.connect(str(self.db_path))
            try:
                return conn.execute(
                    "SELECT type, name, tbl_name, sql FROM sqlite_master "
                    "ORDER BY type, name"
                ).fetchall()
            finally:
                conn.close()

        before = main_objects()
        schema = (
            ".mode list\n.separator |\n.headers off\n"
            "SELECT count(*) FROM sqlite_temp_master WHERE type='view';\n"
        )
        proc = support.run_sqlite_cli(self.db_path, schema)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        self.assertEqual(lines[0], "24")
        for table in support.APP_TABLES:
            base_proc = support.run_sqlite_cli(
                self.db_path,
                ".mode list\n.separator |\n.headers off\n"
                f"SELECT name FROM pragma_table_info('{table}');\n",
            )
            view_proc = support.run_sqlite_cli(
                self.db_path,
                ".mode list\n.separator |\n.headers off\n"
                f"SELECT name FROM pragma_table_info('{table}_v');\n",
            )
            self.assertEqual(base_proc.returncode, 0, base_proc.stderr)
            self.assertEqual(view_proc.returncode, 0, view_proc.stderr)
            self.assertEqual(
                base_proc.stdout.splitlines(),
                view_proc.stdout.splitlines(),
                table,
            )
        after = main_objects()
        self.assertEqual(before, after)
        conn = sqlite3.connect(str(self.db_path))
        try:
            count = conn.execute(
                "SELECT count(*) FROM main.sqlite_master "
                "WHERE type IN ('view','trigger')"
            ).fetchone()[0]
            self.assertEqual(count, 0)
        finally:
            conn.close()

    def test_shell_presentation_and_cli_queries(self) -> None:
        proc = support.run_sqlite_cli(
            self.db_path,
            ".show\n"
            "SELECT code FROM nutrients_v WHERE code='ENERGY_KCAL';\n",
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertRegex(proc.stdout, r"headers:\s*on")
        self.assertRegex(proc.stdout, r"mode:\s*box")
        self.assertIn("ENERGY_KCAL", proc.stdout)
        self.assertIn("\u2502", proc.stdout)
        self.assertIn("\u2500", proc.stdout)
        mode_proc = support.run_sqlite_cli(self.db_path, ".mode\n")
        self.assertEqual(mode_proc.returncode, 0, mode_proc.stderr)
        self.assertIn("box", mode_proc.stdout)

    def test_shell_uses_no_extension_and_all_views_query(self) -> None:
        text = support.SHELL_INIT.read_text(encoding="utf-8")
        for forbidden in (".load " + "uuid", "uuid_" + "str", "uuid_" + "blob"):
            self.assertNotIn(forbidden, text)
        script = (
            ".mode list\n.separator |\n.headers off\n"
            + "".join(
                f"SELECT count(*) FROM {table}_v;\n"
                for table in support.APP_TABLES
            )
            + "SELECT count(*) FROM sqlite_temp_master WHERE type='view';\n"
        )
        proc = support.run_sqlite_cli(self.db_path, script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        values = [line for line in proc.stdout.splitlines() if line != ""]
        self.assertEqual(values[-1], "24")
        self.assertEqual(len(values), 25)

    def _fresh_worktree_smoke_setup(self):
        wt_ctx = support.fresh_worktree()
        return wt_ctx

    def test_db_shell_recipe(self) -> None:
        with support.fresh_worktree() as wt:
            proc = support.run_just(
                "migrate-backend", cwd=wt, env=support.clean_env()
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            shell_proc = support.run(
                ["just", "db-shell"],
                cwd=wt,
                env=support.clean_env(),
                input_text=(
                    "SELECT code FROM nutrients_v WHERE "
                    "code='ENERGY_KCAL';\n"
                ),
            )
            self.assertEqual(
                shell_proc.returncode,
                0,
                shell_proc.stdout + shell_proc.stderr,
            )
            self.assertIn("ENERGY_KCAL", shell_proc.stdout)
            self.assertIn("\u2502", shell_proc.stdout)
            self.assertIn("\u2500", shell_proc.stdout)
            conn = sqlite3.connect(str(wt / "data" / "calco.db"))
            try:
                views = conn.execute(
                    "SELECT count(*) FROM main.sqlite_master "
                    "WHERE type IN ('view','trigger')"
                ).fetchone()[0]
                self.assertEqual(views, 0)
            finally:
                conn.close()


if __name__ == "__main__":
    unittest.main()
