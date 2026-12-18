# ruff: noqa: RUF001  (deliberately ambiguous Unicode test vectors)
"""Frozen-oracle tests for the calco_db text/float compatibility helpers.

The food-match review ranks catalog candidates with stdlib reimplementations
of PostgreSQL pg_trgm similarity, per-character lower(), ILIKE and float8out.
These semantics are kept deliberately so review output stays identical to the
committed golden baselines. The vectors in
``tools/importers/tests/golden/pg_trgm_oracle.json`` and the exhaustive tables
in ``pg_oracle_tables.json`` were captured once from PostgreSQL 16.15 with
pg_trgm 1.6 and are now frozen; they define the expected behavior.
"""

from __future__ import annotations

import hashlib
import json
import math
import struct
import unittest
from pathlib import Path
from typing import Any

from calco_db import (
    pg_float8_text,
    pg_ilike,
    pg_isalnum,
    pg_lower,
    pg_similarity,
    pg_trigrams,
)

SRC_DIR = Path(__file__).resolve().parent
REPO_ROOT = SRC_DIR.parents[3]
GOLDEN_ORACLE = (
    REPO_ROOT / "tools" / "importers" / "tests" / "golden" / "pg_trgm_oracle.json"
)
ORACLE_TABLES = SRC_DIR / "pg_oracle_tables.json"

CANDIDATE_THRESHOLD = 0.18
PERCENT_THRESHOLD = 0.3
MIN_STRINGS = 100
MIN_PAIRS = 1500
MIN_FLOAT8_ENTRIES = 500
FLOAT8_SAMPLE_MIN = 100_000
WORD_CODEPOINT_COUNT = 132559
MAX_CODEPOINT = 0x10FFFF
SURROGATE_FIRST = 0xD800
SURROGATE_LAST = 0xDFFF
COMBINING_ACUTE = 0x0301
_MASK64 = (1 << 64) - 1

REQUIRED_STRINGS = (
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
    "é",
    "é",
    "ＡＢＣ",
    "Ⓐ",
    "ⓐ",
    "²",
    "½",
    "K",
    "Test Apple ",
    "Mystery Custom Food",
    "Test Yogurt",
    "Crème brûlée 🍮 日本語",
    "हिन्दी",
    "हिंदी",
    "שָׁלוֹם",
)


def _load_json(path: Path) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


ORACLE = _load_json(GOLDEN_ORACLE)


def _hex_to_bytes(text: str) -> bytes:
    return bytes(int(text[index : index + 2], 16) for index in range(0, len(text), 2))


def _bytes_to_hex(data: bytes) -> str:
    return "".join(f"{byte:02x}" for byte in data)


def _f32(bits: str) -> float:
    return struct.unpack(">f", _hex_to_bytes(bits))[0]


def _splitmix64_next(state: int) -> tuple[int, int]:
    state = (state + 0x9E3779B97F4A7C15) & _MASK64
    value = state
    value = ((value ^ (value >> 30)) * 0xBF58476D1CE4E5B9) & _MASK64
    value = ((value ^ (value >> 27)) * 0x94D049BB133111EB) & _MASK64
    return state, (value ^ (value >> 31)) & _MASK64


def _f64(bits: int) -> float:
    return struct.unpack(">d", bits.to_bytes(8, "big"))[0]


def generate_float8_sample() -> list[float]:
    """Deterministic >=100k float8 corpus matching the frozen digest."""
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
    raw_subnormals = (
        0x0000000000000001,
        0x0000000000000002,
        0x0000000000000003,
        0x0007FFFFFFFFFFFF,
        0x000FFFFFFFFFFFFF,
        0x0008000000000000,
    )
    for mantissa in raw_subnormals:
        add(_f64(mantissa))
        add(-_f64(mantissa))
    state = 0x123456789ABCDEF0
    for _ in range(500):
        state, bits = _splitmix64_next(state)
        subnormal_bits = (bits & 0x000FFFFFFFFFFFFF) or 1
        add(_f64(subnormal_bits))
        add(-_f64(subnormal_bits))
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
    while len(values) < FLOAT8_SAMPLE_MIN + 500:
        state, bits = _splitmix64_next(state)
        add(_f64(bits))
    return values


def _float8_sample_digest(values: list[float]) -> str:
    digest = hashlib.sha256()
    for index, value in enumerate(values):
        bits = _bytes_to_hex(struct.pack(">d", value))
        digest.update(f"{index}|{bits}|{pg_float8_text(value)}\n".encode())
    return digest.hexdigest()


class FrozenOracleTests(unittest.TestCase):
    def test_corpus_shape_and_boundary_coverage(self) -> None:
        strings = ORACLE["strings"]
        pairs = ORACLE["pairs"]
        results = ORACLE["pair_results"]
        assert len(strings) >= MIN_STRINGS
        assert len(pairs) >= MIN_PAIRS
        assert len(pairs) == len(results)
        assert ORACLE["thresholds"] == {
            "candidate": CANDIDATE_THRESHOLD,
            "percent_operator": PERCENT_THRESHOLD,
        }
        for value in REQUIRED_STRINGS:
            assert value in strings, value
        pair_set = {frozenset(pair) for pair in pairs}
        for left, right in (("हिन्दी", "हिंदी"), ("שָׁלוֹם", "שלום")):
            assert frozenset((left, right)) in pair_set, (left, right)
        bits_candidate = _bytes_to_hex(struct.pack(">f", CANDIDATE_THRESHOLD))
        bits_percent = _bytes_to_hex(struct.pack(">f", PERCENT_THRESHOLD))
        assert any(
            row[0] == bits_candidate and row[1] and not row[2] and not row[3]
            for row in results
        )
        assert any(
            row[0] == bits_percent and row[1] and row[2] and row[3] for row in results
        )
        similarities = [_f32(row[0]) for row in results]
        for low, high in ((0.17, 0.18), (0.18, 0.19), (0.29, 0.3), (0.3, 0.31)):
            assert any(low < value < high for value in similarities), (low, high)

    def test_pairs_and_trigrams_match_frozen_oracle(self) -> None:
        pairs = ORACLE["pairs"]
        results = ORACLE["pair_results"]
        for (a, b), (bits, ge_candidate, ge_percent, percent) in zip(
            pairs,
            results,
            strict=True,
        ):
            similarity = pg_similarity(a, b)
            assert struct.pack(">f", similarity) == _hex_to_bytes(bits), (a, b, bits)
            assert similarity == _f32(bits)
            assert (similarity >= CANDIDATE_THRESHOLD) == ge_candidate, (a, b)
            assert (similarity >= PERCENT_THRESHOLD) == ge_percent, (a, b)
            assert (similarity >= PERCENT_THRESHOLD) == percent, (a, b)
        for text, expected_hex in zip(
            ORACLE["strings"],
            ORACLE["trigrams"],
            strict=True,
        ):
            expected = frozenset(_hex_to_bytes(item) for item in expected_hex)
            assert pg_trigrams(text) == expected, text

    def test_lower_and_word_chars_match_frozen_oracle(self) -> None:
        for text, expected in zip(
            ORACLE["strings"],
            ORACLE["lower_strings"],
            strict=True,
        ):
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
            try:
                pg_ilike(text, pattern)
            except ValueError:
                continue
            message = f"expected ValueError for {(text, pattern)!r}"
            raise AssertionError(message)
        examples = (
            ("2% milk", "%2% milk%", True),
            ("2% milk", "%2 milk%", False),
            ("2 milk", "%2%milk%", True),
            ("a_b", "%a_b%", True),
            ("axb", "%a_b%", True),
            ("abc%", "%abc\\%", True),
            ("abc", "%abc\\%", False),
            ("Ä", "%ä%", True),
            ("İ", "%i%", True),
            ("Σ", "%σ%", True),
            ("ẞ", "%ß%", True),
            ("K", "%k%", True),
            ("é", "%e%", False),
            ("a\nb", "%a_b%", True),
        )
        for text, pattern, expected in examples:
            assert pg_ilike(text, pattern) is expected, (text, pattern)

    def test_float8_text_matches_frozen_oracle(self) -> None:
        entries = ORACLE["float8"]
        assert len(entries) >= MIN_FLOAT8_ENTRIES
        for entry in entries:
            value = entry["value"]
            assert isinstance(value, float)
            assert _bytes_to_hex(struct.pack(">d", value)) == entry["bits"]
            assert pg_float8_text(value) == entry["text"], (value, entry["text"])

    def test_float8_large_sample_matches_frozen_digest(self) -> None:
        sample = ORACLE["float8_live_sample"]
        assert sample["count"] >= FLOAT8_SAMPLE_MIN
        values = generate_float8_sample()
        assert len(values) == sample["count"]
        assert _float8_sample_digest(values) == sample["sha256"]

    def test_word_and_lower_tables_are_exhaustive(self) -> None:
        tables = _load_json(ORACLE_TABLES)
        provenance = tables["provenance"]
        ranges = tables["word_ranges"]
        assert len(ranges) == provenance["word_range_count"]
        previous_end = 0
        total = 0
        for start, end in ranges:
            assert 1 <= start <= end <= MAX_CODEPOINT
            assert start > previous_end
            assert end < SURROGATE_FIRST or start > SURROGATE_LAST
            previous_end = end
            total += end - start + 1
        assert total == provenance["word_codepoint_count"] == WORD_CODEPOINT_COUNT
        overrides = tables["lower_overrides"]
        assert len(overrides) == provenance["lower_override_count"]
        override_map = {int(cp): value for cp, value in overrides}
        for codepoint, value in override_map.items():
            assert 1 <= codepoint <= MAX_CODEPOINT
            assert not SURROGATE_FIRST <= codepoint <= SURROGATE_LAST
            assert isinstance(value, str)
        assert pg_lower(chr(0x0130)) == override_map[0x0130] == "i"
        assert pg_isalnum(chr(0x05B8)) is True
        assert pg_isalnum(chr(0x093F)) is True
        assert pg_isalnum(chr(0x094D)) is False
        assert pg_isalnum(chr(COMBINING_ACUTE)) == any(
            start <= COMBINING_ACUTE <= end for start, end in ranges
        )


if __name__ == "__main__":
    unittest.main()
