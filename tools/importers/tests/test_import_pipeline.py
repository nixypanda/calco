#!/usr/bin/env python3
"""End-to-end importer pipeline test.

Creates fresh throwaway SQLite databases, boots the backend against them,
drives the real catalog and MyFitnessPal importer CLIs, and asserts:

* the import is idempotent — rerunning leaves the logical snapshot unchanged,
* two independent fresh databases produce identical logical state and
  canonical review decisions,
* snapshots and canonical review decisions match the committed golden
  baseline byte-for-byte (captured before the SQLite port; see
  golden/provenance.json),
* the specific importer regressions this suite guards against stay fixed.

Review non-idempotence is intentional pre-existing behaviour
(verified on 02db7cb0): the first run creates private USER foods with
visibility='global', and a rerun's step-10 search matches those created foods,
so created_new review rows become matched_existing while the DB snapshot stays
identical. These tests assert both the first-run golden and that documented
second-run transformation instead of masking it.

This is the single large test for the importers. It uses temporary SQLite
files, the Rust toolchain, and the project dev shell (`just test-importers-e2e`).
"""

from __future__ import annotations

import csv
import hashlib
import json
import sqlite3
import tempfile
import unittest
import unittest.mock
from datetime import datetime, timezone
from decimal import ROUND_HALF_UP, Decimal
from pathlib import Path

import harness as harness_module
from harness import (
    GOLDEN_DIR,
    Backend,
    FreshSQLiteDatabase,
    canonical_product_reference,
    fetch_rows,
    product_reference_map,
    run_catalog_import,
    run_personal_import,
    seeded_nutrient_diagnostics,
    snapshot,
)

from calco_db import to_db_id, to_db_ts

GOLDEN_SNAPSHOT = GOLDEN_DIR / "pipeline_snapshot.txt"
GOLDEN_REVIEW = GOLDEN_DIR / "food_match_review.jsonl"
GOLDEN_EXISTING_MATCHES = GOLDEN_DIR / "existing_food_matches.jsonl"


def _round_int_text(value: object) -> str:
    return str(int(Decimal(str(value)).quantize(Decimal("1"), rounding=ROUND_HALF_UP)))


def _canonical_review_text(work_dir: Path, references: dict[str, str]) -> str:
    review_path = work_dir / "step-10-out-food-match-review.csv"
    with review_path.open(newline="", encoding="utf-8") as handle:
        rows = list(csv.DictReader(handle))
    lines: list[str] = []
    for row in rows:
        canonical = dict(row)
        for column in ("matched_food_id", "created_food_id", "final_food_id"):
            value = canonical.get(column, "")
            if value:
                canonical[column] = canonical_product_reference(value, references)
        lines.append(json.dumps(canonical, ensure_ascii=True) + "\n")
    return "".join(lines)


def _canonical_existing_matches_text(
    work_dir: Path,
    references: dict[str, str],
) -> str:
    path = work_dir / "existing_food_matches.jsonl"
    lines: list[str] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        row = json.loads(line)
        if row.get("matched_food_id"):
            row["matched_food_id"] = canonical_product_reference(
                row["matched_food_id"],
                references,
            )
        lines.append(json.dumps(row, ensure_ascii=True) + "\n")
    return "".join(lines)


class ImportPipelineE2E(unittest.TestCase):
    def test_import_is_idempotent_and_deterministic(self) -> None:
        snapshots: dict[str, str] = {}
        reviews: dict[str, str] = {}
        rerun_reviews: dict[str, str] = {}
        existing_matches: dict[str, str] = {}
        golden_snapshot = GOLDEN_SNAPSHOT.read_text(encoding="utf-8")
        golden_review = GOLDEN_REVIEW.read_text(encoding="utf-8")
        golden_existing = GOLDEN_EXISTING_MATCHES.read_text(encoding="utf-8")

        for label in ("a", "b"):
            with (
                FreshSQLiteDatabase(label) as database,
                Backend(database.url) as backend,
                tempfile.TemporaryDirectory(prefix=f"calco-e2e-{label}-") as tmp,
            ):
                work_dir = Path(tmp)
                run_catalog_import(backend, work_dir)
                run_personal_import(backend, work_dir)
                self._assert_regressions(database.url, work_dir)
                self._assert_diagnostics(database.url)
                snapshots[label] = snapshot(database.url)
                references = product_reference_map(database.url)
                reviews[label] = _canonical_review_text(work_dir, references)
                existing_matches[label] = _canonical_existing_matches_text(
                    work_dir,
                    references,
                )

                if label == "a":
                    # Rerun the whole pipeline on the same database.
                    run_catalog_import(backend, work_dir)
                    run_personal_import(backend, work_dir)
                    self._assert_regressions(database.url, work_dir)
                    self._assert_diagnostics(database.url)
                    assert snapshots[label] == snapshot(database.url), (
                        "import pipeline is not idempotent"
                    )
                    rerun_references = product_reference_map(database.url)
                    rerun_reviews[label] = _canonical_review_text(
                        work_dir,
                        rerun_references,
                    )

        assert snapshots["a"] == snapshots["b"], (
            "two fresh databases produced different import results"
        )
        assert reviews["a"] == reviews["b"], (
            "two fresh databases produced different canonical review decisions"
        )
        assert existing_matches["a"] == existing_matches["b"], (
            "two fresh databases produced different existing-food matches"
        )
        assert snapshots["a"] == golden_snapshot, (
            "live SQLite snapshot differs from the committed golden baseline"
        )
        assert reviews["a"] == golden_review, (
            "live canonical review differs from the committed golden baseline"
        )
        assert existing_matches["a"] == golden_existing, (
            "live existing-food matches differ from the committed golden baseline"
        )
        self._assert_documented_rerun_review(golden_review, rerun_reviews["a"])
        # The golden snapshot text is byte-identical including its digest and
        # five original header comment lines.
        digest, _, joined = snapshots["a"].partition("\n")
        assert len(digest) == 64
        assert digest == hashlib.sha256(joined.encode()).hexdigest()
        header_lines = [line for line in joined.splitlines() if line.startswith("-- SELECT")]
        assert len(header_lines) == 5

    def _assert_documented_rerun_review(
        self,
        first_review: str,
        rerun_review: str,
    ) -> None:
        first_rows = {
            row["description"]: row
            for row in (
                json.loads(line)
                for line in first_review.splitlines()
                if line.strip()
            )
        }
        rerun_rows = {
            row["description"]: row
            for row in (
                json.loads(line)
                for line in rerun_review.splitlines()
                if line.strip()
            )
        }
        assert first_rows.keys() == rerun_rows.keys()
        transformed = 0
        for description, first_row in first_rows.items():
            rerun_row = rerun_rows[description]
            if first_row["final_action"] == "created_new":
                transformed += 1
                assert rerun_row["final_action"] == "matched_existing"
                assert rerun_row["matched_food_id"] == first_row["final_food_id"]
                assert rerun_row["matched_food_id"] == rerun_row["final_food_id"]
                assert rerun_row["matched_food_name"] == first_row["final_food_name"]
                assert rerun_row["match_confidence"] == "high"
                assert rerun_row["match_basis"] == (
                    "exact normalized name + macro agreement"
                )
                assert rerun_row["match_notes"].startswith("exact normalized name;")
                assert rerun_row["created_food_id"] == ""
                assert rerun_row["created_food_name"] == ""
                assert rerun_row["final_food_id"] == first_row["final_food_id"]
                assert rerun_row["final_food_name"] == first_row["final_food_name"]
                for column in ("description", "reference_basis", "ready_for_log_import"):
                    assert rerun_row[column] == first_row[column]
            else:
                assert rerun_row == first_row
        assert transformed >= 2
        assert rerun_review != first_review

    def _assert_diagnostics(self, database_url: str) -> None:
        nutrient_id, created_at = seeded_nutrient_diagnostics(database_url)
        assert nutrient_id == "a0495ff1-13dc-5f34-bf05-f542e23dd568"
        assert created_at == "2026-01-01T00:00:00.000000Z"
        snap = snapshot(database_url)
        assert "b'" not in snap and "\\x" not in snap
        assert "1767225600000000" not in snap

    def _assert_regressions(self, database_url: str, work_dir: Path) -> None:
        # Total catalog + private products: 5 merged catalog foods plus the two
        # private foods created from the unmatched MFP rows.
        rows = fetch_rows(
            database_url,
            "SELECT count(*) FROM products WHERE deleted_at IS NULL",
        )
        assert [str(int(rows[0][0]))] == ["7"]

        # Merge deduplicates same-unit servings, keeping the first conversion.
        serving_rows = fetch_rows(
            database_url,
            "SELECT ps.unit, ps.grams_per_unit "
            "FROM product_servings ps JOIN products p ON p.id = ps.product_id "
            "WHERE p.source = 'USDA' AND p.source_id = '1001' ORDER BY ps.unit",
        )
        assert [
            f"{unit}|{_round_int_text(grams)}" for unit, grams in serving_rows
        ] == ["cup|150", "serving|100"]

        # Categories live only in the child table (Step B Migration 2):
        # the OFF yogurt's child rows match its fixture category.
        category_rows = fetch_rows(
            database_url,
            "SELECT pc.category FROM product_categories pc "
            "JOIN products p ON p.id = pc.product_id "
            "WHERE p.source = 'OFF' AND p.source_id = '8900002'",
        )
        assert [",".join(sorted(str(row[0]) for row in category_rows))] == ["dairy"]

        # Merge groups cross-source barcodes onto the canonical source.
        barcode_rows = fetch_rows(
            database_url,
            "SELECT barcode FROM products "
            "WHERE source = 'USDA' AND source_id = '1002'",
        )
        assert [row[0] for row in barcode_rows] == ["11111111"]
        missing_off_rows = fetch_rows(
            database_url,
            "SELECT count(*) FROM products "
            "WHERE source = 'OFF' AND source_id = '8900001'",
        )
        assert [str(int(missing_off_rows[0][0]))] == ["0"]

        # create_foods normalizes the legacy serving shape from the fixture.
        created_serving_rows = fetch_rows(
            database_url,
            "SELECT ps.unit, ps.grams_per_unit "
            "FROM product_servings ps JOIN products p ON p.id = ps.product_id "
            "WHERE p.source = 'USER' AND p.name = 'Mystery Custom Food'",
        )
        assert [
            f"{unit}|{_round_int_text(grams)}"
            for unit, grams in created_serving_rows
        ] == ["serving|200"]

        # History import skips the value <= 0 row and uses the preserved serving
        # correction (120 g) for the remaining Test Apple row.
        log_rows = fetch_rows(
            database_url,
            "SELECT count(*), coalesce(sum(quantity), 0) FROM food_logs "
            "WHERE item_name = 'Test Apple'",
        )
        assert [
            f"{int(log_rows[0][0])}|{_round_int_text(log_rows[0][1])}"
        ] == ["1|120"]

        # The trailing-space description was matched to the existing serving
        # review entry, so the manual correction survives step 9 regeneration.
        step9 = work_dir / "step-9-out-serving-review.csv"
        with step9.open(newline="", encoding="utf-8") as handle:
            review = {row["description"].strip(): row for row in csv.DictReader(handle)}
        assert review["Test Apple"]["corrected_serving_grams"] == "120"


class FreshSQLiteDatabaseTests(unittest.TestCase):
    def test_temp_database_lifecycle_url_and_baseline(self) -> None:
        with FreshSQLiteDatabase("lifecycle") as database:
            assert database.url.startswith("sqlite:///")
            assert "?" not in database.url
            assert database.path is not None
            assert database.path.is_file()
            assert database.path.parent.name.startswith("calco-e2e-lifecycle-")
            rows = fetch_rows(
                database.url,
                "SELECT count(*) FROM nutrients",
            )
            assert int(rows[0][0]) == 26
            path = database.path
        assert not path.exists()
        assert not path.parent.exists()


class BackendLifecycleTests(unittest.TestCase):
    def test_startup_failure_cleans_up_process_and_log(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "fail-backend.sh"
            script.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
            script.chmod(0o755)
            log_pattern = "calco-e2e-backend-*"
            before = set(Path(tempfile.gettempdir()).glob(log_pattern))
            backend = harness_module.Backend("sqlite:///unused.db")
            with (
                unittest.mock.patch.object(
                    harness_module,
                    "run",
                    return_value=None,
                ),
                unittest.mock.patch.object(
                    harness_module,
                    "BACKEND_BINARY",
                    script,
                ),
            ):
                with self.assertRaises(harness_module.HarnessError):
                    backend.__enter__()
            assert backend.process is None
            assert backend._log is None
            assert backend._log_path is None
            after = set(Path(tempfile.gettempdir()).glob(log_pattern))
            assert after == before


class SnapshotFormattingTests(unittest.TestCase):
    def test_nulls_last_and_float_formatting(self) -> None:
        with FreshSQLiteDatabase("snapshot-format") as database:
            assert database.path is not None
            connection = sqlite3.connect(database.path)
            try:
                timestamp = to_db_ts(datetime(2026, 1, 1, tzinfo=timezone.utc))
                product_id = to_db_id("12345678-1234-4234-8234-123456789abc")
                user_id = to_db_id("aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
                connection.execute(
                    "INSERT INTO products (id, source, source_id, user_id, visibility, "
                    "barcode, name, brand, default_quantity, default_unit, deleted_at, "
                    "created_at, updated_at) VALUES (?, 'OFF', 'snap-1', NULL, 'global', "
                    "NULL, 'Alpha', NULL, ?, 'g', NULL, ?, ?)",
                    (product_id, 150.0, timestamp, timestamp),
                )
                for category in ("z", "a"):
                    connection.execute(
                        "INSERT INTO product_categories (product_id, category) "
                        "VALUES (?, ?)",
                        (product_id, category),
                    )
                energy_id = connection.execute(
                    "SELECT id FROM nutrients WHERE code = 'ENERGY_KCAL'",
                ).fetchone()[0]
                protein_id = connection.execute(
                    "SELECT id FROM nutrients WHERE code = 'PROTEIN_G'",
                ).fetchone()[0]
                connection.execute(
                    "INSERT INTO product_nutrients (product_id, nutrient_id, "
                    "amount_per_100g, source, confidence, created_at, updated_at) "
                    "VALUES (?, ?, 130.0, NULL, NULL, ?, ?)",
                    (product_id, energy_id, timestamp, timestamp),
                )
                connection.execute(
                    "INSERT INTO product_nutrients (product_id, nutrient_id, "
                    "amount_per_100g, source, confidence, created_at, updated_at) "
                    "VALUES (?, ?, 1e-06, NULL, NULL, ?, ?)",
                    (product_id, protein_id, timestamp, timestamp),
                )
                logs = [
                    ("log-1", "2024-01-02", "lunch", "Beta", "", 150.0, "g", ""),
                    ("log-2", "2024-01-02", None, "Alpha", None, 150.0, "g", None),
                    ("log-3", "2024-01-01", "breakfast", "Gamma", "", 2.5, "g", "z"),
                    ("log-4", "2024-01-01", "breakfast", "Gamma", "", 2.5, "g", None),
                ]
                for index, (
                    label,
                    log_date,
                    meal_slot,
                    item_name,
                    item_brand,
                    quantity,
                    unit,
                    notes,
                ) in enumerate(logs):
                    log_id = to_db_id(f"bbbbbbbb-bbbb-4bbb-8bbb-{index:012d}")
                    connection.execute(
                        "INSERT INTO food_logs (id, user_id, meal_slot, "
                        "item_product_id, item_meal_id, quantity, unit, notes, "
                        "created_at, updated_at, item_name, item_brand, log_date) "
                        "VALUES (?, ?, ?, NULL, NULL, ?, ?, ?, ?, ?, ?, ?, ?)",
                        (
                            log_id,
                            user_id,
                            meal_slot,
                            quantity,
                            unit,
                            notes,
                            timestamp,
                            timestamp,
                            item_name,
                            item_brand,
                            log_date,
                        ),
                    )
                    connection.execute(
                        "INSERT INTO food_log_nutrients (food_log_id, nutrient_id, "
                        "amount, unit) VALUES (?, ?, ?, ?)",
                        (
                            log_id,
                            energy_id,
                            1e-06 if index == 2 else 130.0,
                            "kcal",
                        ),
                    )
                connection.commit()
            finally:
                connection.close()
            snap = snapshot(database.url)
            assert "b'" not in snap and "\\x" not in snap
            assert "1767225600000000" not in snap
            assert "OFF|snap-1|Alpha|||a,z|150|g" in snap
            assert "OFF|snap-1|ENERGY_KCAL|130" in snap
            assert "OFF|snap-1|PROTEIN_G|1e-06" in snap
            assert "130.0" not in snap
            assert "1.0e-06" not in snap
            sections = snap.split("\n-- SELECT ")
            food_logs_lines = [
                line
                for line in sections[4].splitlines()[1:]
                if line
            ]
            assert food_logs_lines == [
                "2024-01-01|breakfast|Gamma||2.5|g|z",
                "2024-01-01|breakfast|Gamma||2.5|g|",
                "2024-01-02|lunch|Beta||150|g|",
                "2024-01-02||Alpha||150|g|",
            ]
            log_nutrients_lines = [
                line
                for line in sections[5].splitlines()[1:]
                if line
            ]
            assert log_nutrients_lines == [
                "2024-01-01|Gamma|z|ENERGY_KCAL|1e-06|kcal",
                "2024-01-01|Gamma||ENERGY_KCAL|130|kcal",
                "2024-01-02|Alpha||ENERGY_KCAL|130|kcal",
                "2024-01-02|Beta||ENERGY_KCAL|130|kcal",
            ]


if __name__ == "__main__":
    unittest.main(verbosity=2)
