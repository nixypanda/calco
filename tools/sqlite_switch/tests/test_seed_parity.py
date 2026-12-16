from __future__ import annotations

import os
import sqlite3
import struct

import pytest

from checks import schema_parity as sp
from db_guard import require_validation_target
from pgtools import PgToolsError, query_json_rows

PG_URL = os.environ.get("CALCO_VALIDATION_DB_URL", sp.DEFAULT_VALIDATION_DB_URL)


def _float_bits(value: object) -> bytes | None:
    if value is None:
        return None
    return struct.pack(">d", float(value))


def _load_pg_seed() -> tuple[list[dict[str, object]], list[dict[str, object]]]:
    require_validation_target(PG_URL)
    try:
        units = query_json_rows(
            PG_URL,
            "SELECT code, name, kind, canonical_grams FROM units ORDER BY code",
            readonly=True,
        )
        nutrients = query_json_rows(
            PG_URL,
            "SELECT code, name, unit, category FROM nutrients ORDER BY code",
            readonly=True,
        )
    except (PgToolsError, OSError) as exc:
        if os.environ.get("CALCO_SKIP_PG_PARITY") == "1":
            pytest.skip(
                "calco_validation unreachable and CALCO_SKIP_PG_PARITY=1: "
                f"{exc}"
            )
        raise
    return units, nutrients


def test_sqlite_seed_matches_pg_by_code(tmp_path):
    pg_units, pg_nutrients = _load_pg_seed()

    db_path = tmp_path / "seed.db"
    sp.apply_baseline(db_path)
    conn = sqlite3.connect(db_path)
    try:
        sqlite_units = {
            row[0]: (row[1], row[2], row[3])
            for row in conn.execute(
                "SELECT code, name, kind, canonical_grams FROM units"
            )
        }
        sqlite_nutrients = {
            row[0]: (row[1], row[2], row[3])
            for row in conn.execute("SELECT code, name, unit, category FROM nutrients")
        }
    finally:
        conn.close()

    pg_unit_map = {
        row["code"]: (
            row["name"],
            row["kind"],
            _float_bits(row["canonical_grams"]),
        )
        for row in pg_units
    }
    sqlite_unit_map = {
        code: (name, kind, _float_bits(canonical_grams))
        for code, (name, kind, canonical_grams) in sqlite_units.items()
    }
    assert set(sqlite_unit_map) == set(pg_unit_map)
    assert sqlite_unit_map == pg_unit_map

    pg_nutrient_map = {
        row["code"]: (row["name"], row["unit"], row["category"])
        for row in pg_nutrients
    }
    assert set(sqlite_nutrients) == set(pg_nutrient_map)
    assert sqlite_nutrients == pg_nutrient_map


def test_sqlite_nutrient_ids_are_fixed_and_16_bytes(tmp_path):
    ids_by_db: list[dict[str, bytes]] = []
    for name in ("one.db", "two.db"):
        db_path = tmp_path / name
        sp.apply_baseline(db_path)
        conn = sqlite3.connect(db_path)
        try:
            rows = conn.execute("SELECT code, id FROM nutrients").fetchall()
        finally:
            conn.close()
        mapping = {code: row_id for code, row_id in rows}
        assert len(mapping) == 26
        assert all(
            isinstance(row_id, bytes) and len(row_id) == 16
            for row_id in mapping.values()
        )
        assert len(set(mapping.values())) == 26
        ids_by_db.append(mapping)
    assert ids_by_db[0] == ids_by_db[1]
