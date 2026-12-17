"""Tests for Step 10: generate_food_match_review."""

from __future__ import annotations

import csv
import hashlib
import json
import os
import re
import sqlite3
import tempfile
import unittest
from contextlib import contextmanager
from datetime import UTC, datetime
from decimal import Decimal
from pathlib import Path
from typing import TYPE_CHECKING, cast

if TYPE_CHECKING:
    from collections.abc import Iterator

from calco_db import pg_float8_text, to_db_id, to_db_ts
from mfp_nutrients import REQUIRED_REVIEW_REFERENCE_COLUMNS
from steps.generate_food_match_review import (
    CatalogRepository,
    ProductCandidate,
    ProductServing,
    SqliteCatalogRepository,
    _normalize_description,
    _search_terms,
    _to_decimal,
    run,
    sqlite_database_name,
    sqlite_path_from_url,
)

BASE_FIELDS = [
    "description",
    "row_count",
    "serving_mode",
    "reference_basis",
    *REQUIRED_REVIEW_REFERENCE_COLUMNS,
    "example_value",
    "example_unit",
    "example_serving",
    "current_serving_grams",
    "corrected_serving_grams",
    "confidence",
    "notes",
]


def _write_csv(rows: list[dict[str, str]], fieldnames: list[str] | None = None) -> str:
    fieldnames = fieldnames or list(rows[0].keys())
    with tempfile.NamedTemporaryFile(
        "w",
        newline="",
        delete=False,
        suffix=".csv",
    ) as handle:
        writer = csv.DictWriter(handle, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(rows)
        return handle.name


def _temp_path(suffix: str) -> str:
    fd, path = tempfile.mkstemp(suffix=suffix)
    os.close(fd)
    return path


def _base_row(**overrides: str) -> dict[str, str]:
    row = dict.fromkeys(BASE_FIELDS, "")
    row.update(
        {
            "description": "Rice",
            "row_count": "3",
            "serving_mode": "mass",
            "reference_basis": "per_100g",
            "reference_calories": "130",
            "reference_protein_g": "2.4",
            "reference_carbs_g": "28.7",
            "reference_fat_g": "0.3",
            "example_value": "100",
            "example_unit": "g",
            "example_serving": "100.0 g",
            "current_serving_grams": "100",
        }
    )
    row.update(overrides)
    return row


class FakeRepo(CatalogRepository):
    def __init__(self, mapping: dict[str, list[ProductCandidate]]) -> None:
        self.mapping = mapping

    def search_global_products(self, search_terms: list[str]) -> list[ProductCandidate]:
        candidates: list[ProductCandidate] = []
        seen_ids: set[str] = set()
        for term in search_terms:
            for candidate in self.mapping.get(term, []):
                if candidate.id in seen_ids:
                    continue
                seen_ids.add(candidate.id)
                candidates.append(candidate)
        return candidates

    def find_global_product_by_barcode(self, barcode: str) -> ProductCandidate | None:
        for candidates in self.mapping.values():
            for candidate in candidates:
                if candidate.id == barcode:
                    return candidate
        return None


def _candidate(
    *,
    product_id: str,
    name: str,
    energy: str,
    protein: str,
    carbs: str,
    fat: str,
    servings: list[ProductServing] | None = None,
    default_quantity: Decimal | None = None,
    default_unit: str | None = None,
) -> ProductCandidate:
    return ProductCandidate(
        id=product_id,
        name=name,
        brand=None,
        default_quantity=default_quantity,
        default_unit=default_unit,
        nutrients_per_100g={
            "ENERGY_KCAL": Decimal(energy),
            "PROTEIN_G": Decimal(protein),
            "CARBS_G": Decimal(carbs),
            "FAT_G": Decimal(fat),
        },
        servings=servings or [],
    )


class GenerateFoodMatchReviewTests(unittest.TestCase):
    def setUp(self) -> None:
        self.input_path: str = ""
        self.output_path: str = ""
        self.existing_path: str = ""
        self.jsonl_path: str = ""

    def tearDown(self) -> None:
        for path in [
            self.input_path,
            self.output_path,
            self.existing_path,
            self.jsonl_path,
        ]:
            if path and os.path.exists(path):
                os.unlink(path)

    def _run(
        self,
        rows: list[dict[str, str]],
        repo: FakeRepo,
        *,
        existing_rows: list[dict[str, str]] | None = None,
        barcode_hints: dict[str, str] | None = None,
    ) -> dict[str, str | int]:
        self.input_path = _write_csv(rows)
        self.output_path = _temp_path(".csv")
        self.jsonl_path = _temp_path(".jsonl")
        if existing_rows is not None:
            self.existing_path = _write_csv(
                existing_rows,
                list(existing_rows[0].keys()),
            )
        return run(
            self.input_path,
            self.output_path,
            existing_review_path=self.existing_path,
            matches_jsonl_path=self.jsonl_path,
            repo=repo,
            barcode_hints=barcode_hints,
        )

    def _read_csv(self) -> list[dict[str, str]]:
        with open(self.output_path, newline="", encoding="utf-8") as handle:
            return list(csv.DictReader(handle))

    def _read_jsonl(self) -> list[dict[str, str]]:
        with open(self.jsonl_path, encoding="utf-8") as handle:
            return [json.loads(line) for line in handle if line.strip()]

    def test_auto_matches_exact_name_and_macros(self) -> None:
        repo = FakeRepo(
            {
                "Rice": [
                    _candidate(
                        product_id="food-1",
                        name="Rice",
                        energy="130",
                        protein="2.4",
                        carbs="28.7",
                        fat="0.3",
                    ),
                ],
            },
        )
        result = self._run([_base_row()], repo)
        rows = self._read_csv()
        assert result["auto_matched"] == 1
        assert rows[0]["matched_food_id"] == "food-1"
        assert rows[0]["matched_food_name"] == "Rice"
        assert rows[0]["match_confidence"] == "high"
        assert "macro agreement" in rows[0]["match_basis"]
        jsonl = self._read_jsonl()
        assert jsonl[0]["matched_food_id"] == "food-1"

    def test_rejects_name_match_when_macros_drift(self) -> None:
        repo = FakeRepo(
            {
                "Rice": [
                    _candidate(
                        product_id="food-1",
                        name="Rice",
                        energy="190",
                        protein="2.4",
                        carbs="40",
                        fat="3",
                    ),
                ],
            },
        )
        result = self._run([_base_row()], repo)
        rows = self._read_csv()
        assert result["auto_matched"] == 0
        assert rows[0]["matched_food_id"] == ""
        assert self._read_jsonl() == []

    def test_rejects_weak_name_even_if_macros_match(self) -> None:
        repo = FakeRepo(
            {
                "Rice": [
                    _candidate(
                        product_id="food-1",
                        name="Quinoa Bowl",
                        energy="130",
                        protein="2.4",
                        carbs="28.7",
                        fat="0.3",
                    ),
                ],
            },
        )
        self._run([_base_row()], repo)
        rows = self._read_csv()
        assert rows[0]["matched_food_id"] == ""

    def test_matches_per_serving_when_serving_grams_align(self) -> None:
        repo = FakeRepo(
            {
                "Boiled Egg": [
                    _candidate(
                        product_id="egg-1",
                        name="Boiled Egg",
                        energy="143",
                        protein="12.6",
                        carbs="0.7",
                        fat="9.5",
                        servings=[
                            ProductServing(
                                unit="serving",
                                grams_per_unit=Decimal(50),
                            ),
                        ],
                    ),
                ],
            },
        )
        row = _base_row(
            description="Boiled Egg",
            serving_mode="serving_unit",
            reference_basis="per_serving",
            reference_calories="71.5",
            reference_protein_g="6.3",
            reference_carbs_g="0.4",
            reference_fat_g="4.8",
            current_serving_grams="50",
            example_unit="serving",
            example_serving="1.0 egg",
        )
        result = self._run([row], repo)
        rows = self._read_csv()
        assert result["auto_matched"] == 1
        assert rows[0]["matched_food_id"] == "egg-1"
        assert "derived from serving grams 50g" in rows[0]["match_notes"]

    def test_match_notes_use_candidate_default_portion_weight(self) -> None:
        repo = FakeRepo(
            {
                "Snack": [
                    _candidate(
                        product_id="snack-1",
                        name="Snack",
                        energy="300",
                        protein="10",
                        carbs="40",
                        fat="10",
                        default_quantity=Decimal(3),
                        default_unit="piece",
                        servings=[
                            ProductServing(
                                unit="piece",
                                grams_per_unit=Decimal(14),
                            ),
                        ],
                    ),
                ],
            },
        )
        row = _base_row(
            description="Snack",
            reference_basis="per_serving",
            reference_calories="126",
            reference_protein_g="4.2",
            reference_carbs_g="16.8",
            reference_fat_g="4.2",
            current_serving_grams="42",
        )

        result = self._run([row], repo)
        rows = self._read_csv()

        assert result["auto_matched"] == 1
        assert "candidate default portion '3 piece' 42g" in rows[0]["match_notes"]

    def test_volume_basis_matches_exact_liquid_name(self) -> None:
        repo = FakeRepo(
            {
                "Milk": [
                    _candidate(
                        product_id="milk-1",
                        name="Milk",
                        energy="42",
                        protein="3.4",
                        carbs="5",
                        fat="1",
                    ),
                ],
            },
        )
        row = _base_row(
            description="Milk",
            serving_mode="volume",
            reference_basis="per_100ml",
            reference_calories="42",
            reference_protein_g="3.4",
            reference_carbs_g="5",
            reference_fat_g="1",
            current_serving_grams="",
            example_unit="ml",
        )
        result = self._run([row], repo)
        rows = self._read_csv()
        assert result["auto_matched"] == 1
        assert rows[0]["matched_food_id"] == "milk-1"
        assert rows[0]["match_basis"] == "exact/strong liquid name + macro agreement"

    def test_per_serving_matches_by_derived_per_100g_without_candidate_serving(
        self,
    ) -> None:
        repo = FakeRepo(
            {
                "Banana": [
                    _candidate(
                        product_id="banana-1",
                        name="Banana",
                        energy="97",
                        protein="0.8",
                        carbs="22.7",
                        fat="0.25",
                    ),
                ],
            },
        )
        row = _base_row(
            description="Banana",
            serving_mode="serving_unit",
            reference_basis="per_serving",
            reference_calories="114.5",
            reference_protein_g="0.9",
            reference_carbs_g="26.8",
            reference_fat_g="0.3",
            corrected_serving_grams="118",
            example_unit="serving",
            example_serving='1.0 medium (7" to 7-7/8" long)',
        )
        result = self._run([row], repo)
        rows = self._read_csv()
        assert result["auto_matched"] == 1
        assert rows[0]["matched_food_id"] == "banana-1"

    def test_unmatched_rows_record_top_candidates(self) -> None:
        repo = FakeRepo(
            {
                "Rice": [
                    _candidate(
                        product_id="food-1",
                        name="Rice",
                        energy="190",
                        protein="2.4",
                        carbs="40",
                        fat="3",
                    ),
                ],
            },
        )
        self._run([_base_row()], repo)
        rows = self._read_csv()
        assert rows[0]["matched_food_id"] == ""
        assert rows[0]["match_notes"].startswith("top candidates: Rice")

    def test_matches_from_barcode_hint(self) -> None:
        ferrero = _candidate(
            product_id="8000500126936",
            name="Ferrero Rocher",
            energy="584",
            protein="8",
            carbs="48",
            fat="40",
        )
        repo = FakeRepo(
            {
                "Ferrero Rocher": [ferrero],
            },
        )
        result = self._run(
            [
                _base_row(
                    description="Ferrero Rocher",
                    reference_basis="per_serving",
                    reference_calories="75.6",
                    reference_protein_g="1",
                    reference_carbs_g="5.9",
                    reference_fat_g="5.3",
                    example_serving="2.0 pieces",
                    current_serving_grams="",
                ),
            ],
            repo,
            barcode_hints={"Ferrero Rocher": "8000500126936"},
        )
        rows = self._read_csv()
        assert result["auto_matched"] == 1
        assert rows[0]["matched_food_id"] == "8000500126936"
        assert rows[0]["matched_food_name"] == "Ferrero Rocher"
        assert rows[0]["match_basis"] == "barcode lookup"
        assert "8000500126936" in rows[0]["match_notes"]

    def test_search_terms_include_aliases(self) -> None:
        terms = _search_terms("Bhindi (Okra)")
        assert "okra" in terms
        assert any("okra" in term for term in terms)

    def test_search_terms_include_step_10_aliases(self) -> None:
        assert "whey protein" in _search_terms("Whey")
        roti_terms = _search_terms("Roti")
        assert "chapati" in roti_terms
        assert "phulka" in roti_terms
        assert "flatbread" in roti_terms
        brest_terms = _search_terms("Brest")
        assert "chicken breast" in brest_terms

    def test_preserves_existing_manual_match(self) -> None:
        repo = FakeRepo({})
        existing_rows = [
            {
                **_base_row(),
                "matched_food_id": "food-9",
                "matched_food_name": "Rice, cooked",
                "match_confidence": "high",
                "match_basis": "manual",
                "match_notes": "preserved",
            },
        ]
        result = self._run([_base_row()], repo, existing_rows=existing_rows)
        rows = self._read_csv()
        assert result["preserved_existing_matches"] == 1
        assert rows[0]["matched_food_id"] == "food-9"
        assert self._read_jsonl()[0]["matched_food_id"] == "food-9"

    def test_preserves_existing_manual_match_from_legacy_review_columns(self) -> None:
        repo = FakeRepo({})
        existing_rows = [
            {
                "description": "Rice",
                "matched_food_id": "food-9",
                "matched_food_name": "Rice, cooked",
                "match_confidence": "high",
                "match_basis": "manual",
                "match_notes": "preserved",
            },
        ]

        result = self._run([_base_row()], repo, existing_rows=existing_rows)
        rows = self._read_csv()

        assert result["preserved_existing_matches"] == 1
        assert rows[0]["matched_food_id"] == "food-9"
        assert rows[0]["matched_food_name"] == "Rice, cooked"

    def test_rejects_legacy_review_csv_without_full_nutrient_columns(self) -> None:
        legacy_fields = [field for field in BASE_FIELDS if field != "reference_fiber_g"]
        legacy_row = {
            field: value
            for field, value in _base_row().items()
            if field in legacy_fields
        }
        self.input_path = _write_csv([legacy_row], legacy_fields)
        self.output_path = _temp_path(".csv")
        self.jsonl_path = _temp_path(".jsonl")

        caught: ValueError | None = None
        try:
            run(
                self.input_path,
                self.output_path,
                matches_jsonl_path=self.jsonl_path,
                repo=FakeRepo({}),
                barcode_hints={},
            )
        except ValueError as exc:
            caught = exc
        assert caught is not None
        assert "missing required full-nutrient columns" in str(caught)

    def test_normalize_description_is_stable(self) -> None:
        assert _normalize_description("AS Protein Bread (48 gms)") == "as protein bread"

    def test_matches_egg_white_with_tiny_zeroish_macro_drift(self) -> None:
        repo = FakeRepo(
            {
                "Egg White": [
                    _candidate(
                        product_id="egg-white-1",
                        name="Egg, white, raw, fresh",
                        energy="52",
                        protein="10.9",
                        carbs="0.7",
                        fat="0.2",
                    ),
                ],
            },
        )
        row = _base_row(
            description="Egg White",
            serving_mode="serving_unit",
            reference_basis="per_serving",
            reference_calories="17",
            reference_protein_g="3.6",
            reference_carbs_g="0.2",
            reference_fat_g="0.1",
            corrected_serving_grams="33",
            example_unit="serving",
            example_serving="1.0 egg white",
        )
        result = self._run([row], repo)
        rows = self._read_csv()
        assert result["auto_matched"] == 1
        assert rows[0]["matched_food_id"] == "egg-white-1"

    def test_matches_banana_with_wider_protein_tolerance(self) -> None:
        repo = FakeRepo(
            {
                "Banana": [
                    _candidate(
                        product_id="banana-1",
                        name="Bananas, raw",
                        energy="89",
                        protein="1.1",
                        carbs="22.8",
                        fat="0.3",
                    ),
                ],
            },
        )
        row = _base_row(
            description="Banana",
            serving_mode="serving_unit",
            reference_basis="per_serving",
            reference_calories="114.5",
            reference_protein_g="0.9",
            reference_carbs_g="26.8",
            reference_fat_g="0.3",
            corrected_serving_grams="118",
            example_unit="serving",
            example_serving='1.0 medium (7" to 7-7/8" long)',
        )
        result = self._run([row], repo)
        rows = self._read_csv()
        assert result["auto_matched"] == 1
        assert rows[0]["matched_food_id"] == "banana-1"

    def test_matches_apple_by_name_token_when_macros_are_close(self) -> None:
        repo = FakeRepo(
            {
                "Apple": [
                    _candidate(
                        product_id="apple-1",
                        name="Apple, raw, with skin",
                        energy="52",
                        protein="0.3",
                        carbs="13.8",
                        fat="0.2",
                    ),
                ],
            },
        )
        row = _base_row(
            description="Apple",
            serving_mode="serving_unit",
            reference_basis="per_serving",
            reference_calories="95",
            reference_protein_g="0.5",
            reference_carbs_g="25.1",
            reference_fat_g="0.3",
            corrected_serving_grams="182",
            example_unit="serving",
            example_serving="1.0 medium",
        )
        result = self._run([row], repo)
        rows = self._read_csv()
        assert result["auto_matched"] == 1
        assert rows[0]["matched_food_id"] == "apple-1"
        assert rows[0]["match_basis"] == "apple name token + macro agreement"

    def test_does_not_match_apple_when_macros_are_not_close(self) -> None:
        repo = FakeRepo(
            {
                "Apple": [
                    _candidate(
                        product_id="apple-1",
                        name="Apple Pie Filling",
                        energy="120",
                        protein="0.5",
                        carbs="30",
                        fat="2",
                    ),
                ],
            },
        )
        row = _base_row(
            description="Apple",
            serving_mode="serving_unit",
            reference_basis="per_serving",
            reference_calories="95",
            reference_protein_g="0.5",
            reference_carbs_g="25.1",
            reference_fat_g="0.3",
            corrected_serving_grams="182",
            example_unit="serving",
            example_serving="1.0 medium",
        )
        result = self._run([row], repo)
        rows = self._read_csv()
        assert result["auto_matched"] == 0
        assert rows[0]["matched_food_id"] == ""

    def test_matches_greek_yogurt_natural_with_dairy_tolerance(self) -> None:
        repo = FakeRepo(
            {
                "Greek Yogurt, Natural": [
                    _candidate(
                        product_id="greek-1",
                        name="Greek Yogurt Natural",
                        energy="76",
                        protein="9.3",
                        carbs="5.2",
                        fat="2",
                    ),
                ],
            },
        )
        row = _base_row(
            description="Greek Yogurt, Natural",
            reference_basis="per_100g",
            reference_calories="71.4",
            reference_protein_g="8.2",
            reference_carbs_g="3.9",
            reference_fat_g="2.6",
        )
        result = self._run([row], repo)
        rows = self._read_csv()
        assert result["auto_matched"] == 1
        assert rows[0]["matched_food_id"] == "greek-1"

    def test_matches_exact_liquid_name_with_wider_almond_milk_tolerance(self) -> None:
        repo = FakeRepo(
            {
                "Almond Milk, Plain": [
                    _candidate(
                        product_id="almond-milk-1",
                        name="Almond Milk",
                        energy="33",
                        protein="1.3",
                        carbs="0.7",
                        fat="2.8",
                    ),
                ],
            },
        )
        row = _base_row(
            description="Almond Milk, Plain",
            serving_mode="volume",
            reference_basis="per_100ml",
            reference_calories="47.2",
            reference_protein_g="2",
            reference_carbs_g="1.1",
            reference_fat_g="3.9",
            corrected_serving_grams="250",
            example_unit="ml",
            example_serving="250.0 ml",
        )
        result = self._run([row], repo)
        rows = self._read_csv()
        assert result["auto_matched"] == 1
        assert rows[0]["matched_food_id"] == "almond-milk-1"

    def test_matches_whey_protein_with_alias_and_supplement_tolerance(self) -> None:
        repo = FakeRepo(
            {
                "whey protein": [
                    _candidate(
                        product_id="whey-1",
                        name="Whey Protein",
                        energy="394.3",
                        protein="80",
                        carbs="8.3",
                        fat="4.9",
                    ),
                ],
            },
        )
        row = _base_row(
            description="Whey",
            serving_mode="serving_unit",
            reference_basis="per_serving",
            reference_calories="120",
            reference_protein_g="24",
            reference_carbs_g="3",
            reference_fat_g="1",
            corrected_serving_grams="30",
            example_unit="serving",
            example_serving="1.0 scoop",
        )
        result = self._run([row], repo)
        rows = self._read_csv()
        assert result["auto_matched"] == 1
        assert rows[0]["matched_food_id"] == "whey-1"

    def test_matches_brest_via_breast_alias(self) -> None:
        repo = FakeRepo(
            {
                "chicken breast": [
                    _candidate(
                        product_id="breast-1",
                        name="Chicken breast, cooked",
                        energy="195",
                        protein="29.5",
                        carbs="0",
                        fat="7.7",
                    ),
                ],
            },
        )
        row = _base_row(
            description="Brest",
            reference_basis="per_100g",
            reference_calories="195",
            reference_protein_g="29.5",
            reference_carbs_g="0",
            reference_fat_g="7.7",
        )
        result = self._run([row], repo)
        rows = self._read_csv()
        assert result["auto_matched"] == 1
        assert rows[0]["matched_food_id"] == "breast-1"


@contextmanager
def _raises(
    exception_type: type[BaseException],
    match: str | None = None,
) -> Iterator[None]:
    try:
        yield
    except exception_type as exc:
        if match is not None and re.search(match, str(exc)) is None:
            message = (
                f"expected {exception_type.__name__} matching {match!r}, "
                f"got {exc!r}"
            )
            raise AssertionError(message) from exc
        return
    message = f"expected {exception_type.__name__} to be raised"
    raise AssertionError(message)


BASELINE_SQL = (
    Path(__file__).resolve().parents[4]
    / "backend"
    / "migrations"
    / "sqlite"
    / "0001_baseline.sql"
)
FIXED_TS = to_db_ts(datetime(2026, 1, 1, tzinfo=UTC))
PRODUCT_IDS = [
    "11111111-1111-4111-8111-111111111111",
    "22222222-2222-4222-8222-222222222222",
    "33333333-3333-4333-8333-333333333333",
]


def _seed_sqlite_catalog(
    path: Path,
    products: list[dict[str, object]],
) -> None:
    connection = sqlite3.connect(path)
    try:
        connection.executescript(BASELINE_SQL.read_text(encoding="utf-8"))
        nutrient_ids = {
            code: row[0]
            for code, row in (
                (
                    code,
                    connection.execute(
                        "SELECT id FROM nutrients WHERE code = ?",
                        (code,),
                    ).fetchone(),
                )
                for code in (
                    "ENERGY_KCAL",
                    "PROTEIN_G",
                    "CARBS_G",
                    "FAT_G",
                    "VITAMIN_C_MG",
                )
            )
        }
        serving_index = 0
        for index, product in enumerate(products):
            source_id = f"fixture-{index}"
            connection.execute(
                "INSERT INTO products (id, source, source_id, user_id, visibility, "
                "barcode, name, brand, default_quantity, default_unit, deleted_at, "
                "created_at, updated_at) VALUES (?, 'OFF', ?, NULL, 'global', ?, ?, ?, "
                "?, ?, NULL, ?, ?)",
                (
                    to_db_id(str(product["id"])),
                    source_id,
                    product.get("barcode"),
                    product["name"],
                    product.get("brand"),
                    product.get("default_quantity"),
                    product.get("default_unit"),
                    FIXED_TS,
                    FIXED_TS,
                ),
            )
            nutrients = cast("dict[str, float]", product.get("nutrients", {}))
            for code, amount in nutrients.items():
                connection.execute(
                    "INSERT INTO product_nutrients (product_id, nutrient_id, "
                    "amount_per_100g, source, confidence, created_at, updated_at) "
                    "VALUES (?, ?, ?, NULL, NULL, ?, ?)",
                    (
                        to_db_id(str(product["id"])),
                        nutrient_ids[code],
                        amount,
                        FIXED_TS,
                        FIXED_TS,
                    ),
                )
            servings = cast(
                "list[tuple[str, float]]",
                product.get("servings", []),
            )
            for position, (unit, grams) in enumerate(servings):
                connection.execute(
                    "INSERT INTO product_servings (id, product_id, unit, "
                    "grams_per_unit, created_at, position) VALUES (?, ?, ?, ?, ?, ?)",
                    (
                        to_db_id(
                            hashlib.sha256(
                                f"serving-{serving_index}".encode(),
                            ).hexdigest()[:32],
                        ),
                        to_db_id(str(product["id"])),
                        unit,
                        grams,
                        FIXED_TS,
                        position,
                    ),
                )
                serving_index += 1
        connection.commit()
    finally:
        connection.close()


def _macro_nutrients(
    energy: float,
    protein: float,
    carbs: float,
    fat: float,
) -> dict[str, float]:
    return {
        "ENERGY_KCAL": energy,
        "PROTEIN_G": protein,
        "CARBS_G": carbs,
        "FAT_G": fat,
    }


class Float8TextAndShippedAmountTests(unittest.TestCase):
    """float8 text and SQLite REAL conversions match PostgreSQL."""

    def test_to_decimal_accepts_exponent_and_plain_forms(self) -> None:
        assert _to_decimal("1e-06") == Decimal("0.000001")
        assert _to_decimal("1e+20") == Decimal("1E+20")
        assert _to_decimal("1E-3") == Decimal("0.001")
        assert _to_decimal("2.5") == Decimal("2.5")
        assert _to_decimal(" 52.345 ") == Decimal("52.345")

    def test_to_decimal_rejects_non_finite_spellings(self) -> None:
        assert _to_decimal("Infinity") is None
        assert _to_decimal("-Infinity") is None
        assert _to_decimal("NaN") is None
        assert _to_decimal("") is None
        assert _to_decimal(None) is None

    def test_pg_float8_text_matches_postgres_vectors(self) -> None:
        assert pg_float8_text(150.0) == "150"
        assert pg_float8_text(130.0) == "130"
        assert pg_float8_text(0.0) == "0"
        assert pg_float8_text(-0.0) == "-0"
        assert pg_float8_text(1e15) == "1e+15"
        assert pg_float8_text(1e-06) == "1e-06"
        assert pg_float8_text(1e20) == "1e+20"
        assert pg_float8_text(6.703525801968763e14) == "670352580196876.2"
        for bad in (True, False, float("nan"), float("inf"), float("-inf")):
            with _raises(ValueError):
                pg_float8_text(bad)

    def test_sqlite_repository_converts_real_amounts_like_postgres(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            db_path = Path(tmp) / "catalog.db"
            _seed_sqlite_catalog(
                db_path,
                [
                    {
                        "id": PRODUCT_IDS[0],
                        "name": "Exponent Food",
                        "brand": "Brand",
                        "default_quantity": 3.0,
                        "default_unit": "piece",
                        "barcode": "123456",
                        "nutrients": _macro_nutrients(1e-06, 2.5, 1e20, 130.0),
                        "servings": [("piece", 50.0), ("cup", 150.0)],
                    },
                ],
            )
            repo = SqliteCatalogRepository(f"sqlite://{db_path}")
            candidates = repo.search_global_products(["Exponent Food"])
            assert len(candidates) == 1
            candidate = candidates[0]
            assert candidate.id == PRODUCT_IDS[0]
            assert candidate.brand == "Brand"
            assert candidate.default_quantity == Decimal(3)
            assert candidate.default_unit == "piece"
            assert candidate.nutrients_per_100g == {
                "ENERGY_KCAL": Decimal("0.000001"),
                "PROTEIN_G": Decimal("2.5"),
                "CARBS_G": Decimal("1E+20"),
                "FAT_G": Decimal(130),
            }
            assert str(candidate.nutrients_per_100g["FAT_G"]) == "130"
            assert [(s.unit, s.grams_per_unit) for s in candidate.servings] == [
                ("cup", Decimal(150)),
                ("piece", Decimal(50)),
            ]
            assert [str(s.grams_per_unit) for s in candidate.servings] == [
                "150",
                "50",
            ]
            by_barcode = repo.find_global_product_by_barcode("123456")
            assert by_barcode == candidate
            assert repo.find_global_product_by_barcode("missing") is None


class SqliteCatalogRepositoryFixtureTests(unittest.TestCase):
    def _repo(
        self,
        tmp: str,
        products: list[dict[str, object]],
    ) -> SqliteCatalogRepository:
        db_path = Path(tmp) / "catalog.db"
        _seed_sqlite_catalog(db_path, products)
        return SqliteCatalogRepository(str(db_path))

    def test_search_filters_macros_orders_ties_and_unicode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = self._repo(
                tmp,
                [
                    {
                        "id": PRODUCT_IDS[1],
                        "name": "Café Bowl",
                        "brand": "Crème Co",
                        "nutrients": {
                            **_macro_nutrients(120.0, 4.0, 20.0, 3.0),
                            "VITAMIN_C_MG": 50.0,
                        },
                        "servings": [("serving", 100.0), ("bowl", 200.0)],
                    },
                    {
                        "id": PRODUCT_IDS[0],
                        "name": "Café Bowl",
                        "brand": "Crème Co",
                        "nutrients": _macro_nutrients(120.0, 4.0, 20.0, 3.0),
                        "servings": [("serving", 100.0)],
                    },
                    {
                        "id": PRODUCT_IDS[2],
                        "name": "2% Milk",
                        "brand": None,
                        "barcode": "duplicate-barcode",
                        "nutrients": _macro_nutrients(50.0, 3.0, 5.0, 2.0),
                        "servings": [("ml", 240.0)],
                    },
                ],
            )
            candidates = repo.search_global_products(["Café Bowl"])
            assert [candidate.id for candidate in candidates] == [
                PRODUCT_IDS[0],
                PRODUCT_IDS[1],
            ]
            assert set(candidates[1].nutrients_per_100g) == {
                "ENERGY_KCAL",
                "PROTEIN_G",
                "CARBS_G",
                "FAT_G",
            }
            assert [s.unit for s in candidates[1].servings] == ["bowl", "serving"]
            milk_candidates = repo.search_global_products(["2% Milk"])
            assert [candidate.id for candidate in milk_candidates] == [PRODUCT_IDS[2]]
            assert repo.search_global_products(["Café Bowl"]) == candidates

    def test_run_writes_review_csv_and_jsonl_with_exact_notes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = self._repo(
                tmp,
                [
                    {
                        "id": PRODUCT_IDS[0],
                        "name": "Test Yogurt",
                        "brand": "OffBrand",
                        "nutrients": _macro_nutrients(80.0, 4.0, 9.0, 3.0),
                        "servings": [("serving", 100.0)],
                    },
                ],
            )
            row = _base_row(
                description="Test Yogurt",
                reference_basis="per_100g",
                reference_calories="80",
                reference_protein_g="4",
                reference_carbs_g="9",
                reference_fat_g="3",
            )
            input_path = _write_csv([row])
            output_path = Path(tmp) / "out.csv"
            jsonl_path = Path(tmp) / "matches.jsonl"
            try:
                result = run(
                    input_path,
                    output_path,
                    existing_review_path=Path(tmp) / "existing.csv",
                    matches_jsonl_path=jsonl_path,
                    repo=repo,
                    barcode_hints={},
                )
                with output_path.open(newline="", encoding="utf-8") as handle:
                    rows = list(csv.DictReader(handle))
                assert result["auto_matched"] == 1
                assert rows[0]["matched_food_id"] == PRODUCT_IDS[0]
                assert rows[0]["matched_food_name"] == "Test Yogurt"
                assert rows[0]["match_confidence"] == "high"
                assert rows[0]["match_basis"] == (
                    "exact normalized name + macro agreement"
                )
                assert rows[0]["match_notes"] == (
                    "exact normalized name; per_100g; "
                    "ENERGY_KCAL 80 vs 80 (0%); PROTEIN_G 4 vs 4 (0%); "
                    "CARBS_G 9 vs 9 (0%); FAT_G 3 vs 3 (0%)"
                )
                jsonl_rows = [
                    json.loads(line)
                    for line in jsonl_path.read_text(encoding="utf-8").splitlines()
                    if line
                ]
                assert jsonl_rows == [
                    {
                        "description": "Test Yogurt",
                        "matched_food_id": PRODUCT_IDS[0],
                        "matched_food_name": "Test Yogurt",
                        "reference_basis": "per_100g",
                        "match_confidence": "high",
                        "match_basis": "exact normalized name + macro agreement",
                        "match_notes": rows[0]["match_notes"],
                    },
                ]
            finally:
                for path in (input_path, output_path, jsonl_path):
                    if os.path.exists(path):
                        os.unlink(path)

    def test_default_quantity_three_formats_without_decimal_point(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = self._repo(
                tmp,
                [
                    {
                        "id": PRODUCT_IDS[0],
                        "name": "Stuffed Paratha",
                        "brand": None,
                        "default_quantity": 3.0,
                        "default_unit": "piece",
                        "nutrients": _macro_nutrients(200.0, 4.0, 26.0, 8.0),
                        "servings": [("piece", 50.0)],
                    },
                ],
            )
            row = _base_row(
                description="Stuffed Paratha",
                serving_mode="serving_unit",
                reference_basis="per_serving",
                reference_calories="300",
                reference_protein_g="6",
                reference_carbs_g="39",
                reference_fat_g="12",
                example_value="3",
                example_unit="piece",
                example_serving="3.0 piece",
                current_serving_grams="150",
            )
            candidates = repo.search_global_products(_search_terms("Stuffed Paratha"))
            assert candidates[0].default_quantity == Decimal(3)
            assert str(candidates[0].default_quantity) == "3"
            input_path = _write_csv([row])
            output_path = Path(tmp) / "out.csv"
            jsonl_path = Path(tmp) / "matches.jsonl"
            try:
                result = run(
                    input_path,
                    output_path,
                    existing_review_path=Path(tmp) / "existing.csv",
                    matches_jsonl_path=jsonl_path,
                    repo=repo,
                    barcode_hints={},
                )
                with output_path.open(newline="", encoding="utf-8") as handle:
                    output_row = next(iter(csv.DictReader(handle)))
                assert result["auto_matched"] == 1
                assert output_row["match_notes"].startswith(
                    "exact normalized name; per_100g via derived from serving "
                    "grams 150g; candidate default portion '3 piece' 150g; ",
                )
            finally:
                for path in (input_path, output_path, jsonl_path):
                    if os.path.exists(path):
                        os.unlink(path)

    def test_barcode_duplicate_tie_breaks_by_id(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = self._repo(
                tmp,
                [
                    {
                        "id": PRODUCT_IDS[1],
                        "name": "Dup Barcode B",
                        "barcode": "shared",
                        "nutrients": _macro_nutrients(10.0, 1.0, 1.0, 1.0),
                        "servings": [("g", 1.0)],
                    },
                    {
                        "id": PRODUCT_IDS[0],
                        "name": "Dup Barcode A",
                        "barcode": "shared",
                        "nutrients": _macro_nutrients(10.0, 1.0, 1.0, 1.0),
                        "servings": [("g", 1.0)],
                    },
                ],
            )
            candidate = repo.find_global_product_by_barcode("shared")
            assert candidate is not None
            assert candidate.id == PRODUCT_IDS[0]

    def test_missing_file_invalid_url_and_missing_schema_errors(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            missing = Path(tmp) / "missing.db"
            with _raises(FileNotFoundError):
                SqliteCatalogRepository(f"sqlite://{missing}")
            assert not missing.exists()
            postgres_url = "postgres" + "://calco:calco@localhost:5432/calco"
            postgresql_url = "postgresql" + "://calco:calco@localhost:5432/calco"
            for bad_url in (postgres_url, postgresql_url, "mysql://localhost/db"):
                with _raises(ValueError):
                    sqlite_path_from_url(bad_url)
            with _raises(ValueError):
                sqlite_path_from_url("sqlite://")
            db_path = Path(tmp) / "empty.db"
            db_path.touch()
            assert sqlite_path_from_url(str(db_path)) == db_path
            assert sqlite_database_name(str(db_path)) == "empty.db"
            repo = SqliteCatalogRepository(f"sqlite://{db_path}")
            with _raises(
                RuntimeError,
                r"sqlite query failed.*no such table: products",
            ):
                repo.search_global_products(["apple"])
            with _raises(
                RuntimeError,
                r"sqlite barcode lookup failed.*no such table: products",
            ):
                repo.find_global_product_by_barcode("123")


if __name__ == "__main__":
    unittest.main()
