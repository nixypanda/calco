#!/usr/bin/env python3
"""Regenerate the exhaustive PostgreSQL word-character/lowercase tables.

Queries only the read-only ``calco_validation`` oracle using the guarded
helpers from ``test_pg_oracle_parity.py``. The calibration target is the local
PostgreSQL 16.15 instance the importer previously ran against (docker
postgres:16-alpine, musl). Production glibc builds may report different
Unicode tables for version-skewed code points.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

from test_pg_oracle_parity import (  # noqa: E402
    oracle_lower_map,
    oracle_metadata,
    oracle_word_codepoints,
)

TABLES_PATH = (
    TESTS_DIR.parent / "personal-data" / "src" / "pg_oracle_tables.json"
)


def _compress_ranges(codepoints: list[int]) -> list[list[int]]:
    if not codepoints:
        return []
    ranges: list[list[int]] = []
    start = codepoints[0]
    previous = codepoints[0]
    for codepoint in codepoints[1:]:
        if codepoint == previous + 1:
            previous = codepoint
            continue
        ranges.append([start, previous])
        start = codepoint
        previous = codepoint
    ranges.append([start, previous])
    return ranges


def regenerate() -> dict[str, object]:
    database, version, trgm_version, collate, ctype = oracle_metadata()
    assert database == "calco_validation", database

    word_codepoints = oracle_word_codepoints()
    word_ranges = _compress_ranges(word_codepoints)
    pg_lower_map = oracle_lower_map()

    lower_overrides: list[list[object]] = []
    override_map: dict[int, str] = {}
    for codepoint in range(1, 0x110000):
        if 0xD800 <= codepoint <= 0xDFFF:
            continue
        char = chr(codepoint)
        expected = pg_lower_map.get(codepoint, char)
        if char.lower() != expected:
            lower_overrides.append([codepoint, expected])
            override_map[codepoint] = expected
        assert override_map.get(codepoint, char.lower()) == expected, hex(codepoint)

    return {
        "provenance": {
            "description": (
                "Exhaustive PostgreSQL oracle tables generated from the local "
                "read-only validation database."
            ),
            "generated_by": "tools/importers/tests/regenerate_pg_oracle_tables.py",
            "oracle_database": database,
            "postgres_server_version": version,
            "pg_trgm_version": trgm_version,
            "database_collate": collate,
            "database_ctype": ctype,
            "extra_float_digits": "1",
            "calibration_target": (
                "local docker postgres:16-alpine (musl) PostgreSQL 16.15, "
                "extra_float_digits=1; this is the local PostgreSQL the "
                "importer previously ran against"
            ),
            "glibc_note": (
                "Production glibc PostgreSQL builds (e.g. rivendell, glibc 2.44) "
                "may report different Unicode word/lowercase mappings for "
                "version-skewed code points; importer parity targets the local "
                "validation PostgreSQL."
            ),
            "word_codepoint_range": "1..0x10FFFF excluding surrogates U+D800..U+DFFF",
            "word_codepoint_count": len(word_codepoints),
            "word_range_count": len(word_ranges),
            "lower_override_count": len(lower_overrides),
        },
        "word_ranges": word_ranges,
        "lower_overrides": lower_overrides,
    }


def main() -> None:
    tables = regenerate()
    TABLES_PATH.write_text(
        json.dumps(tables, ensure_ascii=True, separators=(",", ":")) + "\n",
        encoding="utf-8",
    )
    provenance = tables["provenance"]
    assert isinstance(provenance, dict)
    print(
        "wrote",
        TABLES_PATH,
        f"word_ranges={provenance['word_range_count']}",
        f"word_codepoints={provenance['word_codepoint_count']}",
        f"lower_overrides={provenance['lower_override_count']}",
    )


if __name__ == "__main__":
    main()
