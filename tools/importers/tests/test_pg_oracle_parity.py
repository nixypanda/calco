"""Read-only PostgreSQL validation oracle parity tests.

The live half of this suite connects only to the read-only validation database
``calco_validation`` with ``default_transaction_read_only=on`` set on every
session. It never connects to ``calco``. The frozen oracle fixture was
captured from PostgreSQL 16.15 with pg_trgm 1.6.

Calibration target: the local docker postgres:16-alpine (musl) PostgreSQL
16.15 with ``extra_float_digits=1`` that the importer previously ran against.
Production glibc PostgreSQL builds (e.g. rivendell, glibc 2.44) may report
different Unicode word/lowercase mappings for version-skewed code points.
"""

from __future__ import annotations

import base64
import csv
import hashlib
import io
import json
import math
import os
import re
import sqlite3
import struct
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from decimal import Decimal
from pathlib import Path
from urllib.parse import urlparse

ROOT = Path(__file__).resolve().parents[3]
PERSONAL_SRC = ROOT / "tools" / "importers" / "personal-data" / "src"
if str(PERSONAL_SRC) not in sys.path:
    sys.path.insert(0, str(PERSONAL_SRC))

from calco_db import (  # noqa: E402
    from_db_id,
    pg_float8_text,
    pg_ilike,
    pg_isalnum,
    pg_lower,
    pg_similarity,
    pg_trigrams,
    to_db_id,
    to_db_ts,
)
from mfp_nutrients import REQUIRED_REVIEW_REFERENCE_COLUMNS  # noqa: E402
from steps.generate_food_match_review import (  # noqa: E402
    CatalogRepository,
    MAX_CANDIDATES,
    ProductCandidate,
    ProductServing,
    SEARCH_LIMIT,
    SqliteCatalogRepository,
    _normalize_description,
    _search_terms,
    _to_decimal,
    run,
)

TESTS_DIR = Path(__file__).resolve().parent
FIXTURES_DIR = TESTS_DIR / "fixtures"
GOLDEN_ORACLE = TESTS_DIR / "golden" / "pg_trgm_oracle.json"
PG_ORACLE_TABLES = PERSONAL_SRC / "pg_oracle_tables.json"
BASELINE_SQL = ROOT / "backend" / "migrations" / "sqlite" / "0001_baseline.sql"
FLOAT8_LIVE_SAMPLE_MIN = 100_000
DEFAULT_ORACLE_URL = "postgres://calco:calco@localhost:5432/calco_validation"
SKIP_LIVE_ORACLE = os.environ.get("CALCO_SKIP_VALIDATION_ORACLE") == "1"

MACRO_CODES = ("ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G")
FIXED_TS = to_db_ts(datetime(2026, 1, 1, tzinfo=timezone.utc))


def _b64(text: str) -> str:
    return base64.b64encode(text.encode("utf-8")).decode("ascii")


def _hex_to_bytes(text: str) -> bytes:
    return bytes(int(text[index : index + 2], 16) for index in range(0, len(text), 2))


def _bytes_to_hex(data: bytes) -> str:
    return "".join(f"{byte:02x}" for byte in data)


def _hex_to_text(text: str) -> str:
    return _hex_to_bytes(text).decode("utf-8")


def _normalize_show_trgm_entry(entry: str) -> bytes:
    if len(entry) == 8 and entry.startswith("0x"):
        return int(entry, 16).to_bytes(3, "big")
    assert len(entry) == 3, repr(entry)
    return entry.encode("utf-8")


def _lit(text: str) -> str:
    return f"convert_from(decode('{_b64(text)}','base64'),'UTF8') COLLATE \"default\""


def _canonical_id(value: str) -> str:
    return from_db_id(to_db_id(value))


def validate_oracle_url(url: str) -> str:
    parsed = urlparse(url)
    if parsed.scheme not in {"postgres", "postgresql"}:
        raise RuntimeError(f"Oracle URL must be PostgreSQL, got scheme {parsed.scheme!r}")
    database_name = parsed.path.lstrip("/")
    if database_name != "calco_validation":
        raise RuntimeError(
            f"Refusing oracle access to database {database_name!r}; "
            "only calco_validation is allowed",
        )
    return url


def oracle_url() -> str:
    return validate_oracle_url(
        os.environ.get("CALCO_VALIDATION_DB_URL", DEFAULT_ORACLE_URL),
    )


def _psql(
    sql: str,
    *,
    output_args: tuple[str, ...] = ("-A", "-t"),
    variables: dict[str, str] | None = None,
    check: bool = True,
) -> subprocess.CompletedProcess[str]:
    url = oracle_url()
    env = dict(os.environ)
    env["PGOPTIONS"] = "-c default_transaction_read_only=on"
    command = [
        "psql",
        url,
        "-q",
        "-X",
        "-v",
        "ON_ERROR_STOP=1",
        *output_args,
    ]
    for name, value in (variables or {}).items():
        command.extend(["-v", f"{name}={value}"])
    command.extend(["-f", "-"])
    script = "SET default_transaction_read_only = on;\n" + sql
    result = subprocess.run(
        command,
        input=script,
        text=True,
        capture_output=True,
        env=env,
        timeout=180,
    )
    if check and result.returncode != 0:
        raise AssertionError(
            f"read-only oracle query failed:\n{result.stderr}\n{result.stdout[-2000:]}",
        )
    return result


def _psql_lines(sql: str) -> list[str]:
    result = _psql(sql)
    return [line for line in result.stdout.splitlines() if line and line != "SET"]


def oracle_metadata() -> tuple[str, str, str, str, str]:
    metadata = _psql_lines(
        "SELECT current_database() || '|' || current_setting('server_version') "
        "|| '|' || (SELECT extversion FROM pg_extension WHERE extname = 'pg_trgm') "
        "|| '|' || d.datcollate || '|' || d.datctype "
        "FROM pg_database d WHERE d.datname = current_database();",
    )
    assert len(metadata) == 1, metadata
    database, version, trgm_version, collate, ctype = metadata[0].split("|")
    return database, version, trgm_version, collate, ctype


def oracle_word_codepoints() -> list[int]:
    return [
        int(line)
        for line in _psql_lines(
            """
SELECT cp FROM generate_series(1, 1114111) cp
WHERE cp NOT BETWEEN 55296 AND 57343
  AND cardinality(show_trgm(chr(cp))) = 2
ORDER BY cp;
""",
        )
        if line
    ]


def oracle_lower_map() -> dict[int, str]:
    result: dict[int, str] = {}
    for line in _psql_lines(
        """
SELECT cp, encode(convert_to(lower(chr(cp) COLLATE "default"),'UTF8'),'hex')
FROM generate_series(1, 1114111) cp
WHERE cp NOT BETWEEN 55296 AND 57343
  AND lower(chr(cp) COLLATE "default") <> chr(cp) COLLATE "default"
ORDER BY cp;
""",
    ):
        cp_text, value_hex = line.split("|")
        result[int(cp_text)] = _hex_to_text(value_hex)
    return result


def _load_oracle() -> dict[str, object]:
    return json.loads(GOLDEN_ORACLE.read_text(encoding="utf-8"))


ORACLE = _load_oracle()


_MASK64 = (1 << 64) - 1


def _splitmix64_next(state: int) -> tuple[int, int]:
    state = (state + 0x9E3779B97F4A7C15) & _MASK64
    value = state
    value = ((value ^ (value >> 30)) * 0xBF58476D1CE4E5B9) & _MASK64
    value = ((value ^ (value >> 27)) * 0x94D049BB133111EB) & _MASK64
    return state, (value ^ (value >> 31)) & _MASK64


def generate_float8_live_sample() -> list[float]:
    """Deterministic >=100k float8 corpus for live PG parity checks."""
    values: list[float] = []
    seen: set[bytes] = set()

    def add(value: float) -> None:
        if not math.isfinite(value):
            return
        bits = struct.pack(">d", value)
        if bits in seen:
            return
        seen.add(bits)
        values.append(value)

    for exponent in range(-323, 309):
        value = float(f"1e{exponent}")
        add(value)
        add(-value)
    for exponent in range(-1074, 1024):
        value = math.ldexp(1.0, exponent)
        add(value)
        add(-value)
        add(math.nextafter(value, math.inf))
        add(math.nextafter(value, -math.inf))
    raw_subnormals = [
        0x0000000000000001,
        0x0000000000000002,
        0x0000000000000003,
        0x0007FFFFFFFFFFFF,
        0x000FFFFFFFFFFFFF,
        0x0008000000000000,
    ]
    for mantissa in raw_subnormals:
        value = struct.unpack(
            ">d",
            mantissa.to_bytes(8, "big"),
        )[0]
        add(value)
        add(-value)
    state = 0x123456789ABCDEF0
    for _ in range(500):
        state, bits = _splitmix64_next(state)
        subnormal_bits = bits & 0x000FFFFFFFFFFFFF
        if subnormal_bits == 0:
            subnormal_bits = 1
        value = struct.unpack(
            ">d",
            subnormal_bits.to_bytes(8, "big"),
        )[0]
        add(value)
        add(-value)
    near_integers: list[float] = []
    for exponent in range(-52, 54):
        base = math.ldexp(1.0, exponent)
        near_integers.extend(
            [
                base,
                math.nextafter(base, math.inf),
                math.nextafter(base, -math.inf),
                -base,
                -math.nextafter(base, math.inf),
            ],
        )
    for offset in range(-64, 65):
        near_integers.append(float((1 << 53) + offset))
        near_integers.append(float((1 << 53) - offset))
    for base_value in (
        0.0,
        1.0,
        2.0,
        3.0,
        10.0,
        100.0,
        1000.0,
        1e6,
        2.0**32,
        2.0**52,
        1e15,
        1e16,
    ):
        near_integers.extend(
            [
                base_value + 0.9999999999999999,
                base_value + 1e-15,
                math.nextafter(base_value, math.inf),
                math.nextafter(base_value, -math.inf),
            ],
        )
    for value in near_integers:
        add(value)
    while len(values) < FLOAT8_LIVE_SAMPLE_MIN + 500:
        state, bits = _splitmix64_next(state)
        value = struct.unpack(">d", bits.to_bytes(8, "big"))[0]
        add(value)
    return values


def _float8_expected_line(index: int, value: float) -> str:
    bits = _bytes_to_hex(struct.pack(">d", value))
    return f"{index}|{bits}|{pg_float8_text(value)}"


def _float8_sample_digest(values: list[float]) -> str:
    digest = hashlib.sha256()
    for index, value in enumerate(values):
        digest.update((_float8_expected_line(index, value) + "\n").encode())
    return digest.hexdigest()


class FrozenOracleTests(unittest.TestCase):
    """Hermetic checks of the helper against the committed PG oracle vectors."""

    def test_corpus_shape_and_boundary_coverage(self) -> None:
        strings = ORACLE["strings"]
        pairs = ORACLE["pairs"]
        results = ORACLE["pair_results"]
        assert len(strings) >= 100
        assert len(pairs) >= 1500
        assert len(pairs) == len(results)
        assert ORACLE["thresholds"] == {"candidate": 0.18, "percent_operator": 0.3}
        required_strings = [
            "",
            "a",
            "ab",
            "abc",
            "aa",
            "aaa",
            "2% milk",
            "2 milk",
            "a_b",
            "a-b",
            "foo/bar",
            "(raw)",
            "C++",
            "100% juice",
            "Apple",
            "apple",
            "APPLE",
            "café",
            "cafe",
            "CAFÉ",
            "naïve",
            "résumé",
            "ångström",
            "Ångström",
            "straße",
            "STRASSE",
            "ẞ",
            "ß",
            "İstanbul",
            "istanbul",
            "ı",
            "Σ",
            "σ",
            "ς",
            "ΑΣ",
            "ας",
            "ασ",
            "Привет",
            "привет",
            "東京",
            "日本語",
            "नमस्ते",
            "தமிழ்",
            "ಕನ್ನಡ",
            "مرحبا",
            "שלום",
            "😀",
            "𝐀",
            "e\u0301",
            "é",
            "ＡＢＣ",
            "Ⓐ",
            "ⓐ",
            "²",
            "½",
            "K",
            "Test Apple ",
            "Mystery Custom Food",
            "Test Yogurt",
            "Crème brûlée 🍮 日本語",
            "हिन्दी",
            "हिंदी",
            "שָׁלוֹם",
            "שלום",
        ]
        for value in required_strings:
            assert value in strings, value
        pair_set = {frozenset(pair) for pair in pairs}
        for left, right in (("हिन्दी", "हिंदी"), ("שָׁלוֹם", "שלום")):
            assert frozenset((left, right)) in pair_set, (left, right)
        bits_018 = _bytes_to_hex(struct.pack(">f", 0.18))
        bits_03 = _bytes_to_hex(struct.pack(">f", 0.3))
        assert any(
            row[0] == bits_018 and row[1] and not row[2] and not row[3]
            for row in results
        )
        assert any(
            row[0] == bits_03 and row[1] and row[2] and row[3] for row in results
        )
        assert any(0.17 < struct.unpack(">f", _hex_to_bytes(row[0]))[0] < 0.18 for row in results)
        assert any(0.18 < struct.unpack(">f", _hex_to_bytes(row[0]))[0] < 0.19 for row in results)
        assert any(0.29 < struct.unpack(">f", _hex_to_bytes(row[0]))[0] < 0.3 for row in results)
        assert any(0.3 < struct.unpack(">f", _hex_to_bytes(row[0]))[0] < 0.31 for row in results)

    def test_show_trgm_entry_parser_distinguishes_hex_from_literal_0x(self) -> None:
        assert _normalize_show_trgm_entry("0xv") == b"0xv"
        assert _normalize_show_trgm_entry("0xef5960") == b"\xef\x59\x60"
        assert _normalize_show_trgm_entry("  c") == b"  c"

    def test_pairs_and_trigrams_match_frozen_oracle(self) -> None:
        strings = ORACLE["strings"]
        pairs = ORACLE["pairs"]
        results = ORACLE["pair_results"]
        for (a, b), (bits, ge18, ge03, percent) in zip(pairs, results, strict=True):
            similarity = pg_similarity(a, b)
            assert struct.pack(">f", similarity) == _hex_to_bytes(bits), (a, b, bits)
            assert similarity == struct.unpack(">f", _hex_to_bytes(bits))[0]
            assert (similarity >= 0.18) == ge18, (a, b)
            assert (similarity >= 0.3) == ge03, (a, b)
            assert (similarity >= 0.3) == percent, (a, b)
        for text, expected_hex in zip(strings, ORACLE["trigrams"], strict=True):
            expected = frozenset(_hex_to_bytes(item) for item in expected_hex)
            assert pg_trigrams(text) == expected, text

    def test_lower_and_word_chars_match_frozen_oracle(self) -> None:
        strings = ORACLE["strings"]
        for text, expected in zip(strings, ORACLE["lower_strings"], strict=True):
            assert pg_lower(text) == expected, text
        for codepoint, expected in ORACLE["lower_cases"]:
            assert pg_lower(chr(codepoint)) == expected, hex(codepoint)
        for codepoint, expected in ORACLE["word_test_cases"]:
            assert pg_isalnum(chr(codepoint)) == expected, hex(codepoint)
        for codepoint, expected in ORACLE["corpus_char_words"]:
            assert pg_isalnum(chr(codepoint)) == expected, hex(codepoint)

    def test_ilike_matches_frozen_oracle_and_raw_pattern_examples(self) -> None:
        for text, pattern, expected in ORACLE["ilike_cases"]:
            assert pg_ilike(text, pattern) == expected, (text, pattern)
        for text, pattern in ORACLE["ilike_errors"]:
            with self.assertRaises(ValueError):
                pg_ilike(text, pattern)
        assert pg_ilike("2% milk", "%2% milk%") is True
        assert pg_ilike("2% milk", "%2 milk%") is False
        assert pg_ilike("2 milk", "%2%milk%") is True
        assert pg_ilike("a_b", "%a_b%") is True
        assert pg_ilike("axb", "%a_b%") is True
        assert pg_ilike("abc%", "%abc\\%") is True
        assert pg_ilike("abc", "%abc\\%") is False
        assert pg_ilike("Ä", "%ä%") is True
        assert pg_ilike("İ", "%i%") is True
        assert pg_ilike("Σ", "%σ%") is True
        assert pg_ilike("ẞ", "%ß%") is True
        assert pg_ilike("K", "%k%") is True
        assert pg_ilike("é", "%e%") is False
        assert pg_ilike("a\nb", "%a_b%") is True

    def test_float8_text_matches_frozen_oracle(self) -> None:
        entries = ORACLE["float8"]
        assert len(entries) >= 500
        for entry in entries:
            value = entry["value"]
            assert isinstance(value, float)
            assert _bytes_to_hex(struct.pack(">d", value)) == entry["bits"]
            assert pg_float8_text(value) == entry["text"], (value, entry["text"])

    def test_generated_word_lower_tables_are_exhaustive_and_documented(self) -> None:
        tables = json.loads(PG_ORACLE_TABLES.read_text(encoding="utf-8"))
        provenance = tables["provenance"]
        assert provenance["oracle_database"] == "calco_validation"
        assert provenance["postgres_server_version"] == "16.15"
        assert provenance["pg_trgm_version"] == "1.6"
        assert provenance["extra_float_digits"] == "1"
        assert "postgres:16-alpine" in provenance["calibration_target"]
        assert "musl" in provenance["calibration_target"]
        assert "glibc" in provenance["glibc_note"]
        assert "rivendell" in provenance["glibc_note"]
        ranges = tables["word_ranges"]
        assert len(ranges) == provenance["word_range_count"]
        previous_end = 0
        total = 0
        for start, end in ranges:
            assert 1 <= start <= end <= 0x10FFFF
            assert start > previous_end
            assert end < 0xD800 or start > 0xDFFF
            previous_end = end
            total += end - start + 1
        assert total == provenance["word_codepoint_count"] == 132559
        overrides = tables["lower_overrides"]
        assert len(overrides) == provenance["lower_override_count"]
        override_map = {int(cp): value for cp, value in overrides}
        for codepoint, value in override_map.items():
            assert 1 <= codepoint <= 0x10FFFF
            assert not 0xD800 <= codepoint <= 0xDFFF
            assert isinstance(value, str)
        assert pg_lower(chr(0x0130)) == override_map[0x0130] == "i"
        word_test_cases = json.loads(
            (TESTS_DIR / "golden" / "pg_trgm_oracle.json").read_text(
                encoding="utf-8",
            ),
        )["word_test_cases"]
        for codepoint, expected in word_test_cases:
            assert pg_isalnum(chr(codepoint)) == expected, hex(codepoint)
        assert pg_isalnum(chr(0x05B8)) is True
        assert pg_isalnum(chr(0x093F)) is True
        assert pg_isalnum(chr(0x094D)) is False
        assert pg_isalnum(chr(0x0301)) == any(
            start <= 0x0301 <= end for start, end in ranges
        )

    def test_float8_large_sample_matches_frozen_digest(self) -> None:
        sample = ORACLE["float8_live_sample"]
        assert sample["count"] >= FLOAT8_LIVE_SAMPLE_MIN
        values = generate_float8_live_sample()
        assert len(values) == sample["count"]
        assert _float8_sample_digest(values) == sample["sha256"]

    def test_oracle_guard_rejects_other_databases(self) -> None:
        assert validate_oracle_url(DEFAULT_ORACLE_URL) == DEFAULT_ORACLE_URL
        for database in ("calco", "calco_e2e_test", "postgres"):
            url = f"postgres://calco:calco@localhost:5432/{database}"
            with self.assertRaises(RuntimeError):
                validate_oracle_url(url)
        with self.assertRaises(RuntimeError):
            validate_oracle_url("postgresql://calco:calco@localhost:5432/calco")


@unittest.skipIf(
    SKIP_LIVE_ORACLE,
    "CALCO_SKIP_VALIDATION_ORACLE=1 explicitly set",
)
class LiveOracleParityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.oracle = _load_oracle()

    def test_guard_readonly_settings_threshold_and_collation_trap(self) -> None:
        rows = _psql_lines(
            "SELECT current_database() || '|' || current_setting('default_transaction_read_only');",
        )
        assert rows == ["calco_validation|on"], rows
        threshold = _psql_lines(
            "SELECT similarity('abc','abd')::text || '|' || "
            "current_setting('pg_trgm.similarity_threshold');",
        )
        assert threshold == ["0.33333334|0.3"], threshold
        assert _psql_lines("SHOW extra_float_digits;") == ["1"]
        trap = _psql_lines(
            "SELECT CASE WHEN convert_from(decode('w4Q=','base64'),'UTF8') "
            "ILIKE '%ä%' THEN 't' ELSE 'f' END || '|' || "
            "CASE WHEN convert_from(decode('w4Q=','base64'),'UTF8') COLLATE \"default\" "
            "ILIKE '%ä%' THEN 't' ELSE 'f' END;",
        )
        assert trap == ["f|t"], trap
        assert self.oracle["provenance"]["ilike_collation_trap"] == {
            "without_collate": False,
            "with_default_collate": True,
        }

    def test_live_pairs_and_trigrams_match_frozen_and_helper(self) -> None:
        strings = self.oracle["strings"]
        pairs = self.oracle["pairs"]
        frozen_results = self.oracle["pair_results"]
        live_results: list[list[object]] = []
        batch_size = 1000
        for start in range(0, len(pairs), batch_size):
            chunk = pairs[start : start + batch_size]
            values = ",\n".join(
                f"({start + index}, {_lit(a)}, {_lit(b)})"
                for index, (a, b) in enumerate(chunk)
            )
            sql = f"""
WITH pairs(idx,a,b) AS (VALUES
{values}
)
SELECT idx, encode(float4send(sim),'hex'),
       CASE WHEN sim >= 0.18 THEN 't' ELSE 'f' END,
       CASE WHEN sim >= 0.3 THEN 't' ELSE 'f' END,
       CASE WHEN a % b THEN 't' ELSE 'f' END
FROM (SELECT idx, a, b, similarity(a,b) AS sim FROM pairs) s
ORDER BY idx;
"""
            for line in _psql_lines(sql):
                idx_text, bits, ge18, ge03, percent = line.split("|")
                assert int(idx_text) == len(live_results)
                live_results.append(
                    [bits, ge18 == "t", ge03 == "t", percent == "t"],
                )
        assert live_results == frozen_results
        for (a, b), result in zip(pairs, live_results, strict=True):
            bits, ge18, ge03, percent = result
            similarity = pg_similarity(a, b)
            assert struct.pack(">f", similarity) == _hex_to_bytes(bits)
            assert (similarity >= 0.18) == ge18
            assert (similarity >= 0.3) == ge03
            assert (similarity >= 0.3) == percent
        live_trigrams: list[list[str]] = [[] for _ in strings]
        for start in range(0, len(strings), 400):
            chunk = strings[start : start + 400]
            values = ",\n".join(
                f"({start + index}, {_lit(text)})"
                for index, text in enumerate(chunk)
            )
            sql = f"""
WITH strs(idx,txt) AS (VALUES
{values}
)
SELECT idx, encode(convert_to(t,'UTF8'),'hex')
FROM strs CROSS JOIN LATERAL unnest(show_trgm(txt)) t
ORDER BY idx, t;
"""
            for line in _psql_lines(sql):
                idx_text, entry_hex = line.split("|")
                entry = _hex_to_text(entry_hex)
                stored = _normalize_show_trgm_entry(entry)
                live_trigrams[int(idx_text)].append(_bytes_to_hex(stored))
        for index, text in enumerate(strings):
            assert sorted(live_trigrams[index]) == self.oracle["trigrams"][index]
            assert pg_trigrams(text) == frozenset(
                _hex_to_bytes(item) for item in live_trigrams[index]
            )

    def test_live_lower_word_ilike_float8_match_frozen_and_helper(self) -> None:
        strings = self.oracle["strings"]
        live_lower: list[str] = [""] * len(strings)
        for start in range(0, len(strings), 400):
            chunk = strings[start : start + 400]
            values = ",\n".join(
                f"({start + index}, {_lit(text)})"
                for index, text in enumerate(chunk)
            )
            sql = f"""
WITH strs(idx,txt) AS (VALUES
{values}
)
SELECT idx, encode(convert_to(lower(txt),'UTF8'),'hex') FROM strs ORDER BY idx;
"""
            for line in _psql_lines(sql):
                idx_text, value_hex = line.split("|")
                live_lower[int(idx_text)] = _hex_to_text(value_hex)
        assert live_lower == self.oracle["lower_strings"]
        for text, expected in zip(strings, live_lower, strict=True):
            assert pg_lower(text) == expected, text

        frozen_lower_map = {
            codepoint: value for codepoint, value in self.oracle["lower_cases"]
        }
        live_lower_map: dict[int, str] = {}
        lower_lines = _psql_lines(
            """
SELECT cp, encode(convert_to(lower(chr(cp) COLLATE "default"),'UTF8'),'hex')
FROM generate_series(1, 1114111) cp
WHERE cp NOT BETWEEN 55296 AND 57343
  AND lower(chr(cp) COLLATE "default") <> chr(cp) COLLATE "default";
""",
        )
        for line in lower_lines:
            cp_text, value_hex = line.split("|")
            live_lower_map[int(cp_text)] = _hex_to_text(value_hex)
        for codepoint, value in live_lower_map.items():
            assert frozen_lower_map.get(codepoint) == value, hex(codepoint)
        for codepoint, value in frozen_lower_map.items():
            if value != chr(codepoint):
                assert live_lower_map.get(codepoint) == value, hex(codepoint)
            assert pg_lower(chr(codepoint)) == value, hex(codepoint)
        for codepoint in range(1, 0x110000):
            if 0xD800 <= codepoint <= 0xDFFF:
                continue
            expected_lower = live_lower_map.get(codepoint, chr(codepoint))
            if pg_lower(chr(codepoint)) != expected_lower:
                message = f"pg_lower mismatch at U+{codepoint:04X}"
                raise AssertionError(message)

        word_cases = self.oracle["word_test_cases"]
        word_cps = sorted(
            {codepoint for codepoint, _expected in word_cases}
            | {codepoint for codepoint, _expected in self.oracle["corpus_char_words"]},
        )
        values = ",\n".join(f"({codepoint})" for codepoint in word_cps)
        live_words = {
            int(line)
            for line in _psql_lines(
                f"""
WITH cps(cp) AS (VALUES
{values}
)
SELECT cp FROM cps
WHERE cp NOT BETWEEN 55296 AND 57343
  AND cardinality(show_trgm(chr(cp))) = 2;
""",
            )
        }
        for codepoint, expected in word_cases:
            assert (codepoint in live_words) == expected, hex(codepoint)
            assert pg_isalnum(chr(codepoint)) == expected, hex(codepoint)
        for codepoint, expected in self.oracle["corpus_char_words"]:
            assert (codepoint in live_words) == expected, hex(codepoint)
        tables = json.loads(PG_ORACLE_TABLES.read_text(encoding="utf-8"))
        expected_words = {
            codepoint
            for start, end in tables["word_ranges"]
            for codepoint in range(int(start), int(end) + 1)
        }
        live_all_words = {
            int(line)
            for line in _psql_lines(
                """
SELECT cp FROM generate_series(1, 1114111) cp
WHERE cp NOT BETWEEN 55296 AND 57343
  AND cardinality(show_trgm(chr(cp))) = 2;
""",
            )
        }
        assert live_all_words == expected_words
        for codepoint in range(1, 0x110000):
            if 0xD800 <= codepoint <= 0xDFFF:
                continue
            if pg_isalnum(chr(codepoint)) != (codepoint in live_all_words):
                message = f"pg_isalnum mismatch at U+{codepoint:04X}"
                raise AssertionError(message)

        ilike_cases = self.oracle["ilike_cases"]
        live_ilike: list[list[object]] = []
        for start in range(0, len(ilike_cases), 400):
            chunk = ilike_cases[start : start + 400]
            values = ",\n".join(
                f"({start + index}, {_lit(text)}, {_lit(pattern)})"
                for index, (text, pattern, _expected) in enumerate(chunk)
            )
            sql = f"""
WITH cases(idx,txt,pat) AS (VALUES
{values}
)
SELECT idx, CASE WHEN txt ILIKE pat THEN 't' ELSE 'f' END FROM cases ORDER BY idx;
"""
            for line in _psql_lines(sql):
                idx_text, value = line.split("|")
                text, pattern, _expected = ilike_cases[int(idx_text)]
                assert int(idx_text) == len(live_ilike)
                live_ilike.append([text, pattern, value == "t"])
        assert live_ilike == ilike_cases
        for text, pattern, expected in ilike_cases:
            assert pg_ilike(text, pattern) == expected, (text, pattern)
        for text, pattern in (("abc", "a\\"), ("abc\\", "abc\\")):
            result = _psql(
                f"SELECT {_lit(text)} ILIKE {_lit(pattern)};",
                check=False,
            )
            assert result.returncode != 0
            assert "escape" in result.stderr.lower(), result.stderr

        float_entries = self.oracle["float8"]
        values = ",\n".join(
            f"({index}, {float(entry['value'])!r}::float8)"
            for index, entry in enumerate(float_entries)
        )
        sql = f"""
WITH vals(idx,v) AS (VALUES
{values}
)
SELECT idx, encode(float8send(v),'hex'), v::text FROM vals ORDER BY idx;
"""
        lines = _psql_lines(sql)
        assert len(lines) == len(float_entries)
        for line in lines:
            idx_text, bits, text = line.split("|", 2)
            entry = float_entries[int(idx_text)]
            assert bits == entry["bits"]
            assert text == entry["text"]
            assert pg_float8_text(entry["value"]) == text

        sample_values = generate_float8_live_sample()
        assert len(sample_values) >= FLOAT8_LIVE_SAMPLE_MIN
        statements: list[str] = []
        for start in range(0, len(sample_values), 4000):
            chunk = sample_values[start : start + 4000]
            chunk_values = ",\n".join(
                f"({start + index}, {value!r}::float8)"
                for index, value in enumerate(chunk)
            )
            statements.append(
                f"""
WITH vals(idx,v) AS (VALUES
{chunk_values}
)
SELECT idx, encode(float8send(v),'hex'), v::text FROM vals ORDER BY idx;
""",
            )
        live_sample_lines = _psql_lines("\n".join(statements))
        assert len(live_sample_lines) == len(sample_values)
        mismatches = 0
        for index, (line, value) in enumerate(
            zip(live_sample_lines, sample_values, strict=True),
        ):
            if line != _float8_expected_line(index, value):
                mismatches += 1
                if mismatches <= 5:
                    print(
                        "float8 mismatch",
                        index,
                        repr(value),
                        line,
                        _float8_expected_line(index, value),
                    )
        assert mismatches == 0
        live_digest = hashlib.sha256(
            ("\n".join(live_sample_lines) + "\n").encode(),
        ).hexdigest()
        frozen_sample = self.oracle["float8_live_sample"]
        assert len(sample_values) == frozen_sample["count"]
        assert live_digest == frozen_sample["sha256"]
        assert _float8_sample_digest(sample_values) == live_digest

    def test_live_per_serving_review_notes_match_old_postgres_parsing(self) -> None:
        with tempfile.TemporaryDirectory(prefix="calco-oracle-serving-") as tmp:
            directory = Path(tmp)
            db_path = _build_validation_sqlite(directory)
            sqlite_repo = SqliteCatalogRepository(f"sqlite://{db_path}")
            oracle_repo = _PsqlOracleCatalogRepository()
            rows = _synthetic_per_serving_review_rows(3)
            assert rows
            input_path = directory / "step-9-per-serving.csv"
            fieldnames = list(rows[0].keys())
            with input_path.open("w", newline="", encoding="utf-8") as handle:
                writer = csv.DictWriter(handle, fieldnames=fieldnames)
                writer.writeheader()
                writer.writerows(rows)
            outputs: dict[str, list[dict[str, str]]] = {}
            for label, repo in (("sqlite", sqlite_repo), ("oracle", oracle_repo)):
                output_path = directory / f"{label}-review.csv"
                jsonl_path = directory / f"{label}-matches.jsonl"
                run(
                    input_path,
                    output_path,
                    existing_review_path=directory / "missing-existing.csv",
                    matches_jsonl_path=jsonl_path,
                    repo=repo,
                    barcode_hints={},
                )
                with output_path.open(newline="", encoding="utf-8") as handle:
                    outputs[label] = list(csv.DictReader(handle))
            assert len(outputs["sqlite"]) == len(outputs["oracle"]) == len(rows)
            for oracle_row, sqlite_row in zip(
                outputs["oracle"],
                outputs["sqlite"],
                strict=True,
            ):
                assert sqlite_row == oracle_row, sqlite_row["description"]
                assert oracle_row["matched_food_id"]
                assert oracle_row["match_basis"] == (
                    "exact normalized name + macro agreement"
                )
                notes = oracle_row["match_notes"]
                assert "candidate default portion" in notes, notes
                assert ".0g" not in notes, notes
                assert re.search(r"'\d+\s+[^']+' \d+g", notes), notes

    def test_live_repository_search_barcode_and_review_parity(self) -> None:
        with tempfile.TemporaryDirectory(prefix="calco-oracle-repo-") as tmp:
            directory = Path(tmp)
            db_path = _build_validation_sqlite(directory)
            sqlite_repo = SqliteCatalogRepository(f"sqlite://{db_path}")
            oracle_repo = _PsqlOracleCatalogRepository()

            self._assert_barcode_parity(sqlite_repo, oracle_repo)
            self._assert_search_parity(sqlite_repo)
            self._assert_review_parity(directory, sqlite_repo, oracle_repo)

    def _assert_barcode_parity(
        self,
        sqlite_repo: SqliteCatalogRepository,
        oracle_repo: "_PsqlOracleCatalogRepository",
    ) -> None:
        barcode_lines = _psql_lines(
            "SELECT barcode FROM products "
            "WHERE deleted_at IS NULL AND visibility = 'global' "
            "AND barcode IS NOT NULL AND barcode <> '' "
            "ORDER BY id LIMIT 5;",
        )
        barcodes = [line.strip() for line in barcode_lines if line.strip()]
        assert barcodes
        for barcode in [*barcodes, "0000000000000"]:
            sqlite_candidate = sqlite_repo.find_global_product_by_barcode(barcode)
            oracle_candidate = oracle_repo.find_global_product_by_barcode(barcode)
            assert sqlite_candidate == oracle_candidate, barcode

    def _assert_search_parity(self, sqlite_repo: SqliteCatalogRepository) -> None:
        fixture_descriptions = _fixture_descriptions()
        common_terms = [
            "apple",
            "milk",
            "yogurt",
            "dal",
            "roti",
            "paneer",
            "biryani",
            "curd",
            "almond",
            "greek yogurt natural",
            "rice",
            "bread",
        ]
        raw_terms = [
            "2% milk",
            "2 milk",
            "a_b",
            "a\\b",
            "café",
            "İstanbul",
            "東京",
            "😀",
            "%",
            "_",
            "\\",
            "  spaced  ",
        ]
        oracle_cache: dict[tuple[str, str], list[dict[str, str]]] = {}

        def oracle_once(query: str, normalized: str) -> list[dict[str, str]]:
            key = (query, normalized)
            if key not in oracle_cache:
                oracle_cache[key] = _pg_oracle_search_once(query, normalized)
            return oracle_cache[key]

        for description in [*fixture_descriptions, *common_terms]:
            search_terms = _search_terms(description)
            first = self._assert_search_terms(
                sqlite_repo,
                description,
                search_terms,
                oracle_once,
            )
            repeated = sqlite_repo.search_global_products(search_terms)
            assert [candidate.id for candidate in first] == [
                candidate.id for candidate in repeated
            ], description

        for raw in raw_terms:
            query = raw.strip()
            if not query:
                continue
            normalized = _normalize_description(query) or query.lower()
            first_term = self._assert_term_once(
                sqlite_repo,
                query,
                normalized,
                oracle_once,
            )
            first = sqlite_repo.search_global_products([raw])
            repeated = sqlite_repo.search_global_products([raw])
            assert [candidate.id for candidate in first_term] == [
                candidate.id for candidate in first
            ], raw
            assert [candidate.id for candidate in first] == [
                candidate.id for candidate in repeated
            ], raw

        boundary_tie_terms = (
            "Peanut spread, reduced sugar",
            "Ragi Chips Chatpata Crunch",
        )
        for description in boundary_tie_terms:
            search_terms = _search_terms(description)
            for raw in search_terms:
                query = raw.strip()
                if not query:
                    continue
                normalized = _normalize_description(query) or query.lower()
                self._assert_term_once(
                    sqlite_repo,
                    query,
                    normalized,
                    oracle_once,
                )
            first_full = sqlite_repo.search_global_products(search_terms)
            repeated_full = sqlite_repo.search_global_products(search_terms)
            assert [candidate.id for candidate in first_full] == [
                candidate.id for candidate in repeated_full
            ], description
            # Documented LIMIT-boundary expectation: PG picks an arbitrary
            # subset/order among rows tied on (rank, sim, lower(name)) at the
            # inner LIMIT 25 edge; SQLite deterministically takes the lowest
            # ascending 16-byte ids. Verify the boundary group and that the
            # SQLite selection is the sorted lowest-id prefix of all tied rows.
            query = search_terms[0].strip()
            normalized = _normalize_description(query) or query.lower()
            pg_rows = oracle_once(query, normalized)
            assert len(pg_rows) == SEARCH_LIMIT
            boundary_key = (pg_rows[-1]["sim_bits"], pg_rows[-1]["lower_name"])
            all_rows = _pg_oracle_search_once(query, normalized, limit=None)
            all_tied_ids = sorted(
                {
                    row["id"]
                    for row in all_rows
                    if (row["sim_bits"], row["lower_name"]) == boundary_key
                },
            )
            sqlite_rows = sqlite_repo._search_once(query, normalized)
            sqlite_boundary_ids = []
            for candidate in sqlite_rows:
                similarity = max(
                    pg_similarity(candidate.name, normalized),
                    pg_similarity(candidate.brand or "", query),
                )
                key = (
                    _bytes_to_hex(struct.pack(">f", similarity)),
                    pg_lower(candidate.name),
                )
                if key == boundary_key:
                    sqlite_boundary_ids.append(candidate.id)
            pg_boundary_ids = [
                row["id"]
                for row in pg_rows
                if (row["sim_bits"], row["lower_name"]) == boundary_key
            ]
            assert len(pg_boundary_ids) > 1, description
            assert sqlite_boundary_ids == sorted(sqlite_boundary_ids), description
            assert sqlite_boundary_ids == all_tied_ids[: len(sqlite_boundary_ids)], (
                description,
                "SQLite LIMIT-boundary tie must take the lowest ids",
            )
            assert set(pg_boundary_ids) <= set(all_tied_ids), description

    def _assert_search_terms(
        self,
        sqlite_repo: SqliteCatalogRepository,
        description: str,
        search_terms: list[str],
        oracle_once,
    ) -> list[ProductCandidate]:
        candidates_by_id: dict[str, dict[str, str]] = {}
        expected_groups: list[tuple[tuple[str, str], list[dict[str, str]]]] = []
        seen_ids: set[str] = set()
        for raw in search_terms:
            query = raw.strip()
            if not query:
                continue
            normalized = _normalize_description(query) or query.lower()
            rows = oracle_once(query, normalized)
            self._assert_term_once(
                sqlite_repo,
                query,
                normalized,
                oracle_once,
            )
            new_rows = [row for row in rows if row["id"] not in seen_ids]
            for row in new_rows:
                seen_ids.add(row["id"])
                key = (row["sim_bits"], row["lower_name"])
                if expected_groups and expected_groups[-1][0] == key:
                    expected_groups[-1][1].append(row)
                else:
                    expected_groups.append((key, [row]))
            for row in rows:
                candidates_by_id.setdefault(row["id"], row)
            if len(candidates_by_id) >= MAX_CANDIDATES:
                break
        sqlite_full = sqlite_repo.search_global_products(search_terms)
        assert len(sqlite_full) == len(candidates_by_id), description
        index = 0
        for _key, rows in expected_groups:
            segment = sqlite_full[index : index + len(rows)]
            index += len(rows)
            segment_ids = [candidate.id for candidate in segment]
            expected_ids = [row["id"] for row in rows]
            assert set(segment_ids) == set(expected_ids), description
            assert sorted(segment_ids) == sorted(expected_ids), description
            assert segment_ids == sorted(segment_ids), (
                description,
                "SQLite tie-break is not ascending id",
            )
        return sqlite_full

    def _assert_term_once(
        self,
        sqlite_repo: SqliteCatalogRepository,
        query: str,
        normalized: str,
        oracle_once,
    ) -> list[ProductCandidate]:
        pg_rows = oracle_once(query, normalized)
        sqlite_candidates = sqlite_repo._search_once(query, normalized)
        sqlite_keys: list[tuple[str, str]] = []
        sqlite_ids: list[str] = []
        name_by_id: dict[str, str] = {}
        for candidate in sqlite_candidates:
            similarity = max(
                pg_similarity(candidate.name, normalized),
                pg_similarity(candidate.brand or "", query),
            )
            bits = _bytes_to_hex(struct.pack(">f", similarity))
            sqlite_keys.append((bits, pg_lower(candidate.name)))
            sqlite_ids.append(candidate.id)
            name_by_id[candidate.id] = candidate.name
        pg_keys = [(row["sim_bits"], row["lower_name"]) for row in pg_rows]
        assert sqlite_keys == pg_keys, (query, normalized)
        pg_ids = [row["id"] for row in pg_rows]
        for row in pg_rows:
            if row["id"] in name_by_id:
                assert name_by_id[row["id"]] == row["name"], (query, normalized)
        index = 0
        has_tie_group = False
        limit_boundary = len(pg_keys) == SEARCH_LIMIT
        while index < len(pg_keys):
            end = index + 1
            while end < len(pg_keys) and pg_keys[end] == pg_keys[index]:
                end += 1
            group_ids = sqlite_ids[index:end]
            assert group_ids == sorted(group_ids), (
                query,
                normalized,
                "SQLite tie-break is not ascending id",
            )
            if end == len(pg_keys) and limit_boundary:
                # PostgreSQL's inner LIMIT 25 has no deterministic tie-break:
                # rows tied on (rank, sim, lower(name)) can be selected or
                # ordered arbitrarily. SQLite appends ascending 16-byte id,
                # so at the LIMIT boundary the tied subset/order can differ
                # while the ordered group keys remain identical.
                pass
            else:
                assert sorted(group_ids) == sorted(pg_ids[index:end]), (
                    query,
                    normalized,
                )
            has_tie_group = has_tie_group or (end - index) > 1
            index = end
        if not has_tie_group and not limit_boundary:
            assert sqlite_ids == pg_ids, (query, normalized)
        return sqlite_candidates

    def _assert_review_parity(
        self,
        directory: Path,
        sqlite_repo: SqliteCatalogRepository,
        oracle_repo: "_PsqlOracleCatalogRepository",
    ) -> None:
        rows = _synthetic_review_rows(3)
        assert rows
        input_path = directory / "step-9-synthetic.csv"
        fieldnames = list(rows[0].keys())
        with input_path.open("w", newline="", encoding="utf-8") as handle:
            writer = csv.DictWriter(handle, fieldnames=fieldnames)
            writer.writeheader()
            writer.writerows(rows)
        sqlite_output = directory / "sqlite-review.csv"
        sqlite_jsonl = directory / "sqlite-matches.jsonl"
        oracle_output = directory / "oracle-review.csv"
        oracle_jsonl = directory / "oracle-matches.jsonl"
        for repo, output, jsonl in (
            (sqlite_repo, sqlite_output, sqlite_jsonl),
            (oracle_repo, oracle_output, oracle_jsonl),
        ):
            run(
                input_path,
                output,
                existing_review_path=directory / "nonexistent-existing.csv",
                matches_jsonl_path=jsonl,
                repo=repo,
                barcode_hints={},
            )
        with sqlite_output.open(newline="", encoding="utf-8") as handle:
            sqlite_rows = list(csv.DictReader(handle))
        with oracle_output.open(newline="", encoding="utf-8") as handle:
            oracle_rows = list(csv.DictReader(handle))
        assert len(sqlite_rows) == len(oracle_rows) == len(rows)
        for oracle_row, sqlite_row in zip(oracle_rows, sqlite_rows, strict=True):
            assert sqlite_row["description"] == oracle_row["description"]
            if oracle_row["matched_food_id"] == sqlite_row["matched_food_id"]:
                assert sqlite_row == oracle_row
                continue
            assert oracle_row["matched_food_id"] and sqlite_row["matched_food_id"]
            for column in (
                "matched_food_name",
                "match_confidence",
                "match_basis",
                "match_notes",
                "reference_basis",
            ):
                assert sqlite_row[column] == oracle_row[column], (
                    sqlite_row["description"],
                    column,
                )
            assert oracle_row["matched_food_name"].lower() == (
                sqlite_row["matched_food_name"].lower()
            )
            uniqueness = _psql_lines(
                "SELECT count(*) FROM products "
                "WHERE deleted_at IS NULL AND visibility = 'global' AND "
                f"lower(name) = {_lit(oracle_row['matched_food_name'].lower())};",
            )
            assert int(uniqueness[0]) > 1, (
                "unique-name review row must match the same product id",
                sqlite_row["description"],
            )


def _fixture_descriptions() -> list[str]:
    descriptions: set[str] = set()
    for path in sorted((FIXTURES_DIR / "personal").glob("*.csv")):
        lines = path.read_text(encoding="utf-8-sig").splitlines()
        header_index = None
        for index, line in enumerate(lines):
            if "description" in line.split(","):
                header_index = index
                break
        if header_index is None:
            continue
        reader = csv.DictReader(io.StringIO("\n".join(lines[header_index:])))
        for row in reader:
            description = row.get("description")
            if description:
                descriptions.add(description)
    return sorted(descriptions)


def _hex_field(value: str) -> str:
    return value


def _build_validation_sqlite(directory: Path) -> Path:
    path = directory / "validation.db"
    connection = sqlite3.connect(path)
    try:
        connection.executescript(BASELINE_SQL.read_text(encoding="utf-8"))
        nutrient_ids = {
            str(code): nutrient_id
            for code, nutrient_id in connection.execute(
                "SELECT code, id FROM nutrients",
            ).fetchall()
        }
        product_rows = _psql_lines(
            """
SELECT encode(convert_to(p.id::text,'UTF8'),'hex') || '|' ||
       encode(convert_to(p.source,'UTF8'),'hex') || '|' ||
       CASE WHEN p.source_id IS NULL THEN 'N'
            ELSE 'V' || encode(convert_to(p.source_id,'UTF8'),'hex') END || '|' ||
       CASE WHEN p.user_id IS NULL THEN 'N'
            ELSE 'V' || encode(convert_to(p.user_id::text,'UTF8'),'hex') END || '|' ||
       CASE WHEN p.barcode IS NULL THEN 'N'
            ELSE 'V' || encode(convert_to(p.barcode,'UTF8'),'hex') END || '|' ||
       encode(convert_to(p.name,'UTF8'),'hex') || '|' ||
       CASE WHEN p.brand IS NULL THEN 'N'
            ELSE 'V' || encode(convert_to(p.brand,'UTF8'),'hex') END || '|' ||
       CASE WHEN p.default_quantity IS NULL THEN 'N'
            ELSE 'V' || p.default_quantity::text END || '|' ||
       CASE WHEN p.default_unit IS NULL THEN 'N'
            ELSE 'V' || encode(convert_to(p.default_unit,'UTF8'),'hex') END
FROM products p
WHERE p.deleted_at IS NULL AND p.visibility = 'global'
ORDER BY p.id;
""",
        )
        product_inserts = []
        references: list[str] = []
        for line in product_rows:
            (
                id_hex,
                source_hex,
                source_id_field,
                user_id_field,
                barcode_field,
                name_hex,
                brand_field,
                quantity_field,
                unit_field,
            ) = line.split("|")
            id_text = _hex_to_text(id_hex)
            references.append(id_text)
            user_id_text = (
                None if user_id_field == "N" else _hex_to_text(user_id_field[1:])
            )
            product_inserts.append(
                (
                    to_db_id(id_text),
                    _hex_to_text(source_hex),
                    None
                    if source_id_field == "N"
                    else _hex_to_text(source_id_field[1:]),
                    None if user_id_text is None else to_db_id(user_id_text),
                    None
                    if barcode_field == "N"
                    else _hex_to_text(barcode_field[1:]),
                    _hex_to_text(name_hex),
                    None if brand_field == "N" else _hex_to_text(brand_field[1:]),
                    None
                    if quantity_field == "N"
                    else float(quantity_field[1:]),
                    None if unit_field == "N" else _hex_to_text(unit_field[1:]),
                    FIXED_TS,
                    FIXED_TS,
                )
            )
        connection.executemany(
            "INSERT INTO products (id, source, source_id, user_id, visibility, "
            "barcode, name, brand, default_quantity, default_unit, deleted_at, "
            "created_at, updated_at) VALUES (?, ?, ?, ?, 'global', ?, ?, ?, ?, ?, "
            "NULL, ?, ?)",
            product_inserts,
        )
        nutrient_rows = _psql_lines(
            """
SELECT encode(convert_to(p.id::text,'UTF8'),'hex') || '|' ||
       encode(convert_to(n.code,'UTF8'),'hex') || '|' ||
       pn.amount_per_100g::text
FROM product_nutrients pn
JOIN products p ON p.id = pn.product_id
JOIN nutrients n ON n.id = pn.nutrient_id
WHERE p.deleted_at IS NULL AND p.visibility = 'global'
  AND n.code IN ('ENERGY_KCAL','PROTEIN_G','CARBS_G','FAT_G')
ORDER BY p.id, n.code;
""",
        )
        nutrient_inserts = []
        for line in nutrient_rows:
            id_hex, code_hex, amount_text = line.split("|")
            product_id = to_db_id(_hex_to_text(id_hex))
            nutrient_id = nutrient_ids[_hex_to_text(code_hex)]
            nutrient_inserts.append(
                (product_id, nutrient_id, float(amount_text), FIXED_TS, FIXED_TS),
            )
        connection.executemany(
            "INSERT INTO product_nutrients (product_id, nutrient_id, "
            "amount_per_100g, source, confidence, created_at, updated_at) "
            "VALUES (?, ?, ?, NULL, NULL, ?, ?)",
            nutrient_inserts,
        )
        serving_rows = _psql_lines(
            """
SELECT encode(convert_to(p.id::text,'UTF8'),'hex') || '|' ||
       encode(convert_to(ps.unit,'UTF8'),'hex') || '|' ||
       ps.grams_per_unit::text
FROM product_servings ps
JOIN products p ON p.id = ps.product_id
WHERE p.deleted_at IS NULL AND p.visibility = 'global'
ORDER BY p.id, ps.position;
""",
        )
        serving_inserts = []
        positions: dict[str, int] = {}
        for index, line in enumerate(serving_rows):
            id_hex, unit_hex, grams_text = line.split("|")
            product_id_text = _hex_to_text(id_hex)
            position = positions.get(product_id_text, 0)
            positions[product_id_text] = position + 1
            serving_id = hashlib.sha256(
                f"validation-serving-{index}".encode(),
            ).hexdigest()[:32]
            serving_inserts.append(
                (
                    to_db_id(serving_id),
                    to_db_id(product_id_text),
                    _hex_to_text(unit_hex),
                    float(grams_text),
                    FIXED_TS,
                    position,
                ),
            )
        connection.executemany(
            "INSERT INTO product_servings (id, product_id, unit, grams_per_unit, "
            "created_at, position) VALUES (?, ?, ?, ?, ?, ?)",
            serving_inserts,
        )
        connection.commit()
    finally:
        connection.close()
    return path


def _pg_oracle_search_once(
    query: str,
    normalized: str,
    *,
    limit: int | None = SEARCH_LIMIT,
) -> list[dict[str, str]]:
    limit_clause = "" if limit is None else f"    LIMIT {limit}\n"
    sql = f"""
WITH params AS (
    SELECT {_lit(query)} AS q, {_lit(normalized)} AS nq
), candidates AS (
    SELECT
        p.id::text AS id,
        encode(convert_to(p.name,'UTF8'),'hex') AS name_hex,
        encode(convert_to(coalesce(p.brand,''),'UTF8'),'hex') AS brand_hex,
        GREATEST(
            similarity(lower(p.name), lower(params.nq)),
            similarity(lower(coalesce(p.brand,'')), lower(params.q))
        ) AS sim,
        lower(p.name) AS lower_name
    FROM products p, params
    WHERE p.deleted_at IS NULL
      AND p.visibility = 'global'
      AND (
            lower(p.name) % lower(params.nq)
         OR p.name ILIKE '%' || params.q || '%'
         OR p.name ILIKE '%' || params.nq || '%'
         OR similarity(lower(p.name), lower(params.nq)) >= 0.18
      )
    ORDER BY
        CASE
            WHEN lower(p.name) = lower(params.q) THEN 0
            WHEN lower(p.name) = lower(params.nq) THEN 1
            WHEN p.name ILIKE params.q || '%' THEN 2
            WHEN p.name ILIKE '%' || params.q || '%' THEN 3
            ELSE 4
        END,
        sim DESC,
        lower(p.name)
{limit_clause})
SELECT c.id, c.name_hex, c.brand_hex,
       encode(float4send(c.sim),'hex'),
       encode(convert_to(c.lower_name,'UTF8'),'hex')
FROM candidates c
ORDER BY c.sim DESC, c.lower_name;
"""
    rows = []
    for line in _psql_lines(sql):
        id_text, name_hex, brand_hex, bits, lower_hex = line.split("|")
        rows.append(
            {
                "id": _canonical_id(id_text),
                "name": _hex_to_text(name_hex),
                "brand": _hex_to_text(brand_hex),
                "sim_bits": bits,
                "lower_name": _hex_to_text(lower_hex),
            },
        )
    return rows


class _PsqlOracleCatalogRepository(CatalogRepository):
    """Test-only read-only copy of the pre-port PG catalog query semantics."""

    def _run(self, sql: str, variables: dict[str, str] | None = None) -> str:
        result = _psql(
            sql,
            output_args=("--csv", "--no-psqlrc"),
            variables=variables,
        )
        return result.stdout

    def search_global_products(self, search_terms: list[str]) -> list[ProductCandidate]:
        candidates_by_id: dict[str, ProductCandidate] = {}
        for raw_query in search_terms:
            query = raw_query.strip()
            if not query:
                continue
            normalized = _normalize_description(query) or query.lower()
            for candidate in self._search_once(query, normalized):
                candidates_by_id.setdefault(candidate.id, candidate)
            if len(candidates_by_id) >= MAX_CANDIDATES:
                break
        return list(candidates_by_id.values())

    def find_global_product_by_barcode(self, barcode: str) -> ProductCandidate | None:
        sql = f"""
        SELECT
            p.id::text AS id,
            p.name,
            p.brand,
            p.default_quantity,
            p.default_unit,
            COALESCE((
                SELECT json_agg(
                    json_build_object(
                        'code', n.code,
                        'amount_per_100g', pn.amount_per_100g
                    )
                    ORDER BY n.code
                )
                FROM product_nutrients pn
                JOIN nutrients n ON n.id = pn.nutrient_id
                WHERE pn.product_id = p.id
                  AND n.code = ANY(ARRAY['ENERGY_KCAL', 'PROTEIN_G', 'CARBS_G', 'FAT_G'])
            ), '[]'::json) AS nutrients_json,
            COALESCE((
                SELECT json_agg(
                    json_build_object(
                        'unit', ps.unit,
                        'grams_per_unit', ps.grams_per_unit
                    )
                    ORDER BY ps.unit
                )
                FROM product_servings ps
                WHERE ps.product_id = p.id
            ), '[]'::json) AS servings_json
        FROM products p
        WHERE p.deleted_at IS NULL
          AND p.visibility = 'global'
          AND p.barcode = :'barcode'
        LIMIT 1
        """
        output = self._run(sql, {"barcode": barcode})
        candidates = _parse_oracle_candidates(output)
        return candidates[0] if candidates else None

    def _search_once(self, query: str, normalized: str) -> list[ProductCandidate]:
        sql = f"""
        WITH candidates AS (
            SELECT
                p.id,
                p.name,
                p.brand,
                p.default_quantity,
                p.default_unit,
                GREATEST(
                    similarity(lower(p.name), lower(:'normalized_query')),
                    similarity(lower(COALESCE(p.brand, '')), lower(:'query'))
                ) AS sim
            FROM products p
            WHERE p.deleted_at IS NULL
              AND p.visibility = 'global'
              AND (
                    lower(p.name) % lower(:'normalized_query')
                 OR p.name ILIKE '%' || :'query' || '%'
                 OR p.name ILIKE '%' || :'normalized_query' || '%'
                 OR similarity(lower(p.name), lower(:'normalized_query')) >= 0.18
              )
            ORDER BY
                CASE
                    WHEN lower(p.name) = lower(:'query') THEN 0
                    WHEN lower(p.name) = lower(:'normalized_query') THEN 1
                    WHEN p.name ILIKE :'query' || '%' THEN 2
                    WHEN p.name ILIKE '%' || :'query' || '%' THEN 3
                    ELSE 4
                END,
                sim DESC,
                lower(p.name)
            LIMIT 25
        )
        SELECT
            c.id::text AS id,
            c.name,
            c.brand,
            c.default_quantity,
            c.default_unit,
            COALESCE((
                SELECT json_agg(
                    json_build_object(
                        'code', n.code,
                        'amount_per_100g', pn.amount_per_100g
                    )
                    ORDER BY n.code
                )
                FROM product_nutrients pn
                JOIN nutrients n ON n.id = pn.nutrient_id
                WHERE pn.product_id = c.id
                  AND n.code = ANY(ARRAY['ENERGY_KCAL', 'PROTEIN_G', 'CARBS_G', 'FAT_G'])
            ), '[]'::json) AS nutrients_json,
            COALESCE((
                SELECT json_agg(
                    json_build_object(
                        'unit', ps.unit,
                        'grams_per_unit', ps.grams_per_unit
                    )
                    ORDER BY ps.unit
                )
                FROM product_servings ps
                WHERE ps.product_id = c.id
            ), '[]'::json) AS servings_json
        FROM candidates c
        ORDER BY c.sim DESC, lower(c.name)
        """
        output = self._run(sql, {"query": query, "normalized_query": normalized})
        return _parse_oracle_candidates(output)


def _parse_oracle_candidates(output: str) -> list[ProductCandidate]:
    reader = csv.DictReader(io.StringIO(output))
    candidates: list[ProductCandidate] = []
    for row in reader:
        nutrients: dict[str, Decimal] = {}
        for item in json.loads(row["nutrients_json"] or "[]"):
            if not item.get("code"):
                continue
            amount = (
                _to_decimal(str(item["amount_per_100g"]))
                if item.get("amount_per_100g") is not None
                else None
            )
            if amount is not None:
                nutrients[item["code"]] = amount
        servings: list[ProductServing] = []
        for item in json.loads(row["servings_json"] or "[]"):
            if item.get("unit") is None:
                continue
            grams = (
                _to_decimal(str(item.get("grams_per_unit")))
                if item.get("grams_per_unit") is not None
                else None
            )
            if grams is None:
                continue
            servings.append(
                ProductServing(
                    unit=str(item.get("unit") or ""),
                    grams_per_unit=grams,
                ),
            )
        candidates.append(
            ProductCandidate(
                id=_canonical_id(row["id"]),
                name=row["name"],
                brand=row.get("brand") or None,
                default_quantity=_to_decimal(row.get("default_quantity")),
                default_unit=row.get("default_unit") or None,
                nutrients_per_100g=nutrients,
                servings=servings,
            ),
        )
    return candidates


def _synthetic_per_serving_review_rows(count: int) -> list[dict[str, str]]:
    sql = f"""
WITH unique_names AS (
    SELECT lower(p.name) AS lname
    FROM products p
    WHERE p.deleted_at IS NULL AND p.visibility = 'global'
    GROUP BY lower(p.name)
    HAVING count(*) = 1
), candidates AS (
    SELECT DISTINCT ON (p.id)
        p.id, p.name, p.default_quantity, p.default_unit,
        ps.unit, ps.grams_per_unit
    FROM products p
    JOIN unique_names u ON lower(p.name) = u.lname
    JOIN product_servings ps ON ps.product_id = p.id
    WHERE p.deleted_at IS NULL AND p.visibility = 'global'
      AND p.default_quantity IS NOT NULL
      AND p.default_quantity = trunc(p.default_quantity)
      AND p.default_unit = ps.unit
      AND ps.grams_per_unit = trunc(ps.grams_per_unit)
      AND (
        SELECT count(*)
        FROM product_nutrients pn
        JOIN nutrients n ON n.id = pn.nutrient_id
        WHERE pn.product_id = p.id
          AND n.code IN ('ENERGY_KCAL','PROTEIN_G','CARBS_G','FAT_G')
      ) = 4
    ORDER BY p.id, ps.position
)
SELECT encode(convert_to(c.name,'UTF8'),'hex') || '|' ||
       c.default_quantity::text || '|' ||
       encode(convert_to(c.default_unit,'UTF8'),'hex') || '|' ||
       encode(convert_to(c.unit,'UTF8'),'hex') || '|' ||
       c.grams_per_unit::text || '|' ||
       (
         SELECT string_agg(
             n.code || '=' || pn.amount_per_100g::text,
             ';' ORDER BY n.code
         )
         FROM product_nutrients pn
         JOIN nutrients n ON n.id = pn.nutrient_id
         WHERE pn.product_id = c.id
           AND n.code IN ('ENERGY_KCAL','PROTEIN_G','CARBS_G','FAT_G')
       )
FROM candidates c
ORDER BY (c.grams_per_unit = 37) DESC, c.name, c.id
LIMIT {count};
"""
    mapping = {
        "ENERGY_KCAL": "reference_calories",
        "PROTEIN_G": "reference_protein_g",
        "CARBS_G": "reference_carbs_g",
        "FAT_G": "reference_fat_g",
    }
    fieldnames = [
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
    rows: list[dict[str, str]] = []
    for line in _psql_lines(sql):
        (
            name_hex,
            default_quantity,
            default_unit_hex,
            serving_unit_hex,
            grams_text,
            nutrients_text,
        ) = line.split("|")
        default_name = _hex_to_text(name_hex)
        default_unit = _hex_to_text(default_unit_hex)
        serving_unit = _hex_to_text(serving_unit_hex)
        target_grams = Decimal(default_quantity) * Decimal(grams_text)
        row = dict.fromkeys(fieldnames, "")
        row.update(
            {
                "description": default_name,
                "row_count": "1",
                "serving_mode": "serving_unit",
                "reference_basis": "per_serving",
                "example_value": default_quantity,
                "example_unit": serving_unit,
                "example_serving": f"{default_quantity} {serving_unit}",
                "current_serving_grams": str(target_grams),
                "notes": f"default_unit={default_unit}",
            },
        )
        for item in nutrients_text.split(";"):
            code, amount = item.split("=", 1)
            reference_amount = (
                Decimal(amount) * target_grams / Decimal(100)
            )
            row[mapping[code]] = str(reference_amount)
        rows.append(row)
    return rows


def _synthetic_review_rows(count: int) -> list[dict[str, str]]:
    sql = f"""
WITH unique_names AS (
    SELECT lower(p.name) AS lname
    FROM products p
    WHERE p.deleted_at IS NULL AND p.visibility = 'global'
    GROUP BY lower(p.name)
    HAVING count(*) = 1
), picks AS (
    SELECT p.id, p.name
    FROM products p
    JOIN unique_names u ON lower(p.name) = u.lname
    WHERE p.deleted_at IS NULL AND p.visibility = 'global'
      AND (
        SELECT count(*)
        FROM product_nutrients pn
        JOIN nutrients n ON n.id = pn.nutrient_id
        WHERE pn.product_id = p.id
          AND n.code IN ('ENERGY_KCAL','PROTEIN_G','CARBS_G','FAT_G')
      ) = 4
    ORDER BY p.name, p.id
    LIMIT {count}
)
SELECT encode(convert_to(p.name,'UTF8'),'hex') || '|' ||
       string_agg(n.code || '=' || pn.amount_per_100g::text, ';' ORDER BY n.code)
FROM picks p
JOIN product_nutrients pn ON pn.product_id = p.id
JOIN nutrients n ON n.id = pn.nutrient_id
WHERE n.code IN ('ENERGY_KCAL','PROTEIN_G','CARBS_G','FAT_G')
GROUP BY p.id, p.name
ORDER BY p.name;
"""
    mapping = {
        "ENERGY_KCAL": "reference_calories",
        "PROTEIN_G": "reference_protein_g",
        "CARBS_G": "reference_carbs_g",
        "FAT_G": "reference_fat_g",
    }
    fieldnames = [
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
    rows: list[dict[str, str]] = []
    for line in _psql_lines(sql):
        name_hex, nutrient_text = line.split("|")
        row = dict.fromkeys(fieldnames, "")
        row.update(
            {
                "description": _hex_to_text(name_hex),
                "row_count": "1",
                "serving_mode": "mass",
                "reference_basis": "per_100g",
                "example_value": "100",
                "example_unit": "g",
                "example_serving": "100.0 g",
                "current_serving_grams": "100",
            },
        )
        for item in nutrient_text.split(";"):
            code, amount = item.split("=", 1)
            row[mapping[code]] = amount
        rows.append(row)
    return rows


if __name__ == "__main__":
    unittest.main(verbosity=2)
