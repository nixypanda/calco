#!/usr/bin/env python3
"""End-to-end importer pipeline test.

Creates fresh databases, boots the backend, drives the real catalog and
MyFitnessPal importer CLIs, and asserts:

* the import is idempotent — rerunning leaves the logical state unchanged, and
* two independent fresh databases produce identical logical state,
* the specific importer regressions this suite guards against stay fixed.

This is the single large test for the importers. It requires Postgres, the Rust
toolchain, and the project dev shell (``just test-importers-e2e``).
"""

from __future__ import annotations

import csv
import tempfile
import unittest
from pathlib import Path

from harness import (
    Backend,
    FreshDatabase,
    query,
    run_catalog_import,
    run_personal_import,
    snapshot,
)


class ImportPipelineE2E(unittest.TestCase):
    def test_import_is_idempotent_and_deterministic(self) -> None:
        snapshots: dict[str, str] = {}

        for label in ("a", "b"):
            with (
                FreshDatabase(label) as database,
                Backend(database.url) as backend,
                tempfile.TemporaryDirectory(prefix=f"calco-e2e-{label}-") as tmp,
            ):
                work_dir = Path(tmp)
                run_catalog_import(backend, work_dir)
                run_personal_import(backend, work_dir)
                self._assert_regressions(database.url, work_dir)
                snapshots[label] = snapshot(database.url)

                if label == "a":
                    # Rerun the whole pipeline on the same database.
                    run_catalog_import(backend, work_dir)
                    run_personal_import(backend, work_dir)
                    self._assert_regressions(database.url, work_dir)
                    assert snapshots[label] == snapshot(database.url), (
                        "import pipeline is not idempotent"
                    )

        assert snapshots["a"] == snapshots["b"], (
            "two fresh databases produced different import results"
        )

    def _assert_regressions(self, database_url: str, work_dir: Path) -> None:
        # Total catalog + private products: 5 merged catalog foods plus the two
        # private foods created from the unmatched MFP rows.
        assert query(
            database_url,
            "SELECT count(*)::text FROM products WHERE deleted_at IS NULL",
        ) == ["7"]

        # Merge deduplicates same-unit servings, keeping the first conversion.
        assert query(
            database_url,
            "SELECT ps.unit||'|'||round(ps.grams_per_unit)::int::text "
            "FROM product_servings ps JOIN products p ON p.id = ps.product_id "
            "WHERE p.source = 'USDA' AND p.source_id = '1001' ORDER BY ps.unit",
        ) == ["cup|150", "serving|100"]

        # Global dual-write guard (Step B): for every table, the legacy
        # arrays and the child tables must agree exactly (set equality
        # both ways). Diary rows are expected to be empty in this
        # pipeline, so that leg is vacuous today but stays guarded.
        def _symmetric_diff(legacy_sql: str, child_sql: str) -> str:
            return (
                "SELECT "
                f"(SELECT COUNT(*)::text FROM ({legacy_sql} EXCEPT {child_sql}) a) || '|' || "
                f"(SELECT COUNT(*)::text FROM ({child_sql} EXCEPT {legacy_sql}) b)"
            )

        assert query(
            database_url,
            _symmetric_diff(
                "SELECT DISTINCT p.id, c FROM products p, "
                "unnest(p.categories) AS c WHERE btrim(c) <> ''",
                "SELECT product_id, category FROM product_categories",
            ),
        ) == ["0|0"], "products legacy arrays diverged from product_categories"
        assert query(
            database_url,
            _symmetric_diff(
                "SELECT DISTINCT sp.import_id, sp.source, sp.source_id, c "
                "FROM staging_products sp, unnest(sp.categories) AS c "
                "WHERE btrim(c) <> ''",
                "SELECT import_id, source, source_id, category "
                "FROM staging_product_categories",
            ),
        ) == ["0|0"], "staging legacy arrays diverged from staging_product_categories"
        assert query(
            database_url,
            _symmetric_diff(
                "SELECT DISTINCT dp.user_id, slot FROM diary_preferences dp, "
                "unnest(dp.enabled_meal_slots) AS slot "
                "WHERE slot IN ('breakfast','lunch','dinner','snack','late_night_snack')",
                "SELECT user_id, meal_slot FROM diary_preference_meal_slots",
            ),
        ) == ["0|0"], "diary legacy arrays diverged from diary_preference_meal_slots"

        # Categories live in the child table (Step B): the OFF yogurt's
        # child rows match its fixture category, and the dual-written
        # legacy array agrees with them.
        assert query(
            database_url,
            "SELECT string_agg(pc.category, ',' ORDER BY pc.category) "
            "FROM product_categories pc JOIN products p ON p.id = pc.product_id "
            "WHERE p.source = 'OFF' AND p.source_id = '8900002'",
        ) == ["dairy"]
        assert query(
            database_url,
            "SELECT array_to_string(p.categories, ',') FROM products p "
            "WHERE p.source = 'OFF' AND p.source_id = '8900002'",
        ) == ["dairy"]

        # Merge groups cross-source barcodes onto the canonical source.
        assert query(
            database_url,
            "SELECT barcode FROM products "
            "WHERE source = 'USDA' AND source_id = '1002'",
        ) == ["11111111"]
        assert query(
            database_url,
            "SELECT count(*)::text FROM products "
            "WHERE source = 'OFF' AND source_id = '8900001'",
        ) == ["0"]

        # create_foods normalizes the legacy serving shape from the fixture.
        assert query(
            database_url,
            "SELECT ps.unit||'|'||round(ps.grams_per_unit)::int::text "
            "FROM product_servings ps JOIN products p ON p.id = ps.product_id "
            "WHERE p.source = 'USER' AND p.name = 'Mystery Custom Food'",
        ) == ["serving|200"]

        # History import skips the value <= 0 row and uses the preserved serving
        # correction (120 g) for the remaining Test Apple row.
        assert query(
            database_url,
            "SELECT count(*)::text||'|'||"
            "round(coalesce(sum(quantity), 0))::int::text "
            "FROM food_logs WHERE item_name = 'Test Apple'",
        ) == ["1|120"]

        # The trailing-space description was matched to the existing serving
        # review entry, so the manual correction survives step 9 regeneration.
        step9 = work_dir / "step-9-out-serving-review.csv"
        with step9.open(newline="", encoding="utf-8") as handle:
            review = {row["description"].strip(): row for row in csv.DictReader(handle)}
        assert review["Test Apple"]["corrected_serving_grams"] == "120"


if __name__ == "__main__":
    unittest.main(verbosity=2)
