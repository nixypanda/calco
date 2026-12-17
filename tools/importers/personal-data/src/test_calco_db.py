"""Unit tests for the shared calco_db codec and PostgreSQL compatibility helpers."""

from __future__ import annotations

import json
import sqlite3
import tempfile
import unittest
from contextlib import contextmanager
from datetime import UTC, datetime, timedelta, timezone
from decimal import Decimal
from pathlib import Path
from typing import TYPE_CHECKING, Any
from zoneinfo import ZoneInfo

if TYPE_CHECKING:
    from collections.abc import Iterator

from calco_db import (
    from_db_id,
    from_db_ts,
    pg_float8_text,
    pg_isalnum,
    pg_lower,
    pg_similarity,
    pg_trigrams,
    to_db_id,
    to_db_ts,
)

REPO_ROOT = Path(__file__).resolve().parents[4]
BASELINE_SQL = REPO_ROOT / "backend" / "migrations" / "sqlite" / "0001_baseline.sql"
GOLDEN_ORACLE = (
    REPO_ROOT / "tools" / "importers" / "tests" / "golden" / "pg_trgm_oracle.json"
)

UUID_V4 = "550e8400-e29b-41d4-a716-446655440000"
UUID_V7 = "018f6b1e-7a2b-7c3d-8e9f-0123456789ab"
NIL_UUID = "00000000-0000-0000-0000-000000000000"
MAX_UUID = "ffffffff-ffff-ffff-ffff-ffffffffffff"
SEEDED_ENERGY_ID = "a0495ff1-13dc-5f34-bf05-f542e23dd568"
UUID_BYTES_LEN = 16
UUID_TEXT_LEN = 36
UUID_HYPHEN_COUNT = 4
TRGM_BYTES_LEN = 3
VECTOR_TS_US = 1767225600000000
MIN_FLOAT_ORACLE_ENTRIES = 500
CAFE_TRIGRAM_COUNT = 5
TRIGRAM_SAMPLE_LIMIT = 1


@contextmanager
def _raises(
    exception_type: type[BaseException],
    match: str | None = None,
) -> Iterator[None]:
    try:
        yield
    except exception_type as exc:
        if match is not None and match not in str(exc):
            message = (
                f"expected {exception_type.__name__} containing {match!r}, "
                f"got {exc!r}"
            )
            raise AssertionError(message) from exc
        return
    message = f"expected {exception_type.__name__} to be raised"
    raise AssertionError(message)


class UuidCodecTests(unittest.TestCase):
    def test_round_trip_canonical_upper_hyphenless_and_edge_ids(self) -> None:
        for value in (UUID_V4, UUID_V7, NIL_UUID, MAX_UUID):
            blob = to_db_id(value)
            assert isinstance(blob, bytes)
            assert len(blob) == UUID_BYTES_LEN
            assert from_db_id(blob) == value
            assert from_db_id(to_db_id(value.upper())) == value
            assert from_db_id(to_db_id(value.replace("-", ""))) == value
            assert from_db_id(to_db_id(value.replace("-", "").upper())) == value

    def test_round_trip_arbitrary_16_byte_values(self) -> None:
        samples = [
            bytes(range(UUID_BYTES_LEN)),
            bytes([0]) * UUID_BYTES_LEN,
            bytes([255]) * UUID_BYTES_LEN,
            bytes((index * 37 + 11) % 256 for index in range(UUID_BYTES_LEN)),
            b"\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f",
        ]
        for raw in samples:
            text = from_db_id(raw)
            assert len(text) == UUID_TEXT_LEN
            assert text == text.lower()
            assert text.count("-") == UUID_HYPHEN_COUNT
            assert to_db_id(text) == raw

    def test_rejects_invalid_id_inputs(self) -> None:
        for bad in (
            None,
            b"0123456789abcdef",
            1,
            1.5,
            True,
            object(),
            bytearray(UUID_BYTES_LEN),
        ):
            bad_value: Any = bad
            with _raises(TypeError):
                to_db_id(bad_value)
        for bad in (
            None,
            UUID_V4,
            bytearray(UUID_BYTES_LEN),
            memoryview(bytes(UUID_BYTES_LEN)),
        ):
            bad_blob: Any = bad
            with _raises(TypeError):
                from_db_id(bad_blob)
        for length in (0, 15, 17, 32):
            with _raises(ValueError):
                from_db_id(bytes(length))
        malformed = [
            "not-a-uuid",
            "{" + UUID_V4 + "}",
            "urn:uuid:" + UUID_V4,
            " " + UUID_V4,
            UUID_V4 + " ",
            UUID_V4.replace("-", "") + "0",
            "550e8400e29b41d4a7164466554400000",
            "550e8400-e29b-41d4-a716-44665544000g",
            "550e8400-e29b-41d4-a716446655440000",
            "550e8400e29b-41d4-a716-446655440000",
            "",
        ]
        for value in malformed:
            with _raises(ValueError):
                to_db_id(value)

    def test_sqlite_strict_blob_and_text_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "ids.db"
            connection = sqlite3.connect(path)
            try:
                connection.executescript(BASELINE_SQL.read_text(encoding="utf-8"))
                timestamp = to_db_ts(datetime(2026, 1, 1, tzinfo=UTC))
                connection.execute(
                    "INSERT INTO products (id, source, source_id, user_id, "
                    "visibility, barcode, name, brand, default_quantity, "
                    "default_unit, deleted_at, created_at, updated_at) "
                    "VALUES (?, 'OFF', 'id-test', NULL, 'global', NULL, "
                    "'ID Test', NULL, NULL, NULL, NULL, ?, ?)",
                    (to_db_id(UUID_V4), timestamp, timestamp),
                )
                row = connection.execute(
                    "SELECT id FROM products WHERE name = 'ID Test'",
                ).fetchone()
                assert row is not None
                assert from_db_id(row[0]) == UUID_V4
                with _raises(sqlite3.Error):
                    connection.execute(
                        "INSERT INTO products (id, source, source_id, user_id, "
                        "visibility, barcode, name, brand, default_quantity, "
                        "default_unit, deleted_at, created_at, updated_at) "
                        "VALUES (?, 'OFF', 'id-test-2', NULL, 'global', NULL, "
                        "'Text ID', NULL, NULL, NULL, NULL, ?, ?)",
                        (UUID_V4, timestamp, timestamp),
                    )
                connection.rollback()
            finally:
                connection.close()

    def test_baseline_seeded_nutrient_round_trip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "seed.db"
            connection = sqlite3.connect(path)
            try:
                connection.executescript(BASELINE_SQL.read_text(encoding="utf-8"))
                row = connection.execute(
                    "SELECT id, created_at FROM nutrients "
                    "WHERE code = 'ENERGY_KCAL'",
                ).fetchone()
                assert row is not None
                decoded_id = from_db_id(row[0])
                assert decoded_id == SEEDED_ENERGY_ID
                decoded_ts = from_db_ts(row[1])
                assert decoded_ts.isoformat(timespec="microseconds") == (
                    "2026-01-01T00:00:00.000000+00:00"
                )
                assert (
                    decoded_ts.strftime("%Y-%m-%dT%H:%M:%S.%fZ")
                    == "2026-01-01T00:00:00.000000Z"
                )
            finally:
                connection.close()


class TimestampCodecTests(unittest.TestCase):
    def test_known_vector_and_epoch_edges(self) -> None:
        vector = datetime(2026, 1, 1, tzinfo=UTC)
        assert to_db_ts(vector) == VECTOR_TS_US
        assert from_db_ts(VECTOR_TS_US) == vector
        epoch = datetime(1970, 1, 1, tzinfo=UTC)
        assert to_db_ts(epoch) == 0
        assert from_db_ts(0) == epoch
        cases = [
            epoch,
            datetime(1970, 1, 1, 0, 0, 0, 1, tzinfo=UTC),
            datetime(1969, 12, 31, 23, 59, 59, 999999, tzinfo=UTC),
            datetime(1970, 1, 1, 0, 0, 1, tzinfo=UTC),
            datetime(1969, 12, 31, 23, 59, 59, tzinfo=UTC),
            datetime(2024, 2, 29, 12, 34, 56, 789012, tzinfo=UTC),
            datetime(2000, 2, 29, 0, 0, 0, 1, tzinfo=UTC),
            datetime(2026, 1, 1, 0, 0, 0, 999999, tzinfo=UTC),
        ]
        for value in cases:
            encoded = to_db_ts(value)
            decoded = from_db_ts(encoded)
            assert decoded == value
            assert decoded.tzinfo is UTC
            assert decoded.utcoffset() == timedelta(0)
            assert decoded.microsecond == value.microsecond
        assert from_db_ts(to_db_ts(epoch) - 1) == datetime(
            1969,
            12,
            31,
            23,
            59,
            59,
            999999,
            tzinfo=UTC,
        )

    def test_year_min_max_and_out_of_range(self) -> None:
        minimum = datetime.min.replace(tzinfo=UTC)
        maximum = datetime.max.replace(tzinfo=UTC)
        min_us = to_db_ts(minimum)
        max_us = to_db_ts(maximum)
        assert min_us < 0 < max_us
        assert from_db_ts(min_us) == minimum
        assert from_db_ts(max_us) == maximum
        with _raises(ValueError):
            from_db_ts(min_us - 1)
        with _raises(ValueError):
            from_db_ts(max_us + 1)

    def test_offsets_and_dst_fold(self) -> None:
        kolkata = timezone(timedelta(hours=5, minutes=30))
        odd = timezone(timedelta(hours=5, minutes=30, seconds=45))
        utc_value = datetime(2026, 6, 15, 10, 0, 0, 123456, tzinfo=UTC)
        assert to_db_ts(utc_value.astimezone(kolkata)) == to_db_ts(utc_value)
        assert to_db_ts(utc_value.astimezone(odd)) == to_db_ts(utc_value)
        new_york = ZoneInfo("America/New_York")
        spring = datetime(2026, 3, 8, 3, 30, tzinfo=new_york)
        fall_fold0 = datetime(2026, 11, 1, 1, 30, tzinfo=new_york, fold=0)
        fall_fold1 = datetime(2026, 11, 1, 1, 30, tzinfo=new_york, fold=1)
        assert fall_fold0.utcoffset() != fall_fold1.utcoffset()
        assert to_db_ts(fall_fold0) != to_db_ts(fall_fold1)
        for value in (spring, fall_fold0, fall_fold1):
            utc_form = value.astimezone(UTC)
            assert to_db_ts(value) == to_db_ts(utc_form)
            assert from_db_ts(to_db_ts(value)) == utc_form

    def test_rejects_naive_bool_and_sub_microsecond_inputs(self) -> None:
        naive = datetime(2026, 1, 1)
        with _raises(ValueError):
            to_db_ts(naive)
        for bad in (
            None,
            0,
            1.5,
            0.0000001,
            Decimal("1.0"),
            Decimal("1.0000001"),
            "2026-01-01T00:00:00Z",
            True,
            object(),
        ):
            bad_ts: Any = bad
            with _raises(TypeError):
                to_db_ts(bad_ts)
        for bad in (
            True,
            False,
            1.0,
            1.0000001,
            Decimal(1),
            Decimal("1.0000001"),
            "0",
            None,
            object(),
        ):
            bad_int: Any = bad
            with _raises(TypeError):
                from_db_ts(bad_int)

    def test_sqlite_timestamp_check_rejects_non_positive(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "ts.db"
            connection = sqlite3.connect(path)
            try:
                connection.executescript(BASELINE_SQL.read_text(encoding="utf-8"))
                pre_epoch = to_db_ts(datetime(1969, 12, 31, tzinfo=UTC))
                for created_at in (0, -1, pre_epoch):
                    with _raises(sqlite3.Error):
                        connection.execute(
                            "INSERT INTO identities (id, username, password_hash, "
                            "role, status, created_at, updated_at, "
                            "session_security_stamp) VALUES (?, 'user', 'hash', "
                            "'user', 'active', ?, ?, ?)",
                            (
                                to_db_id(UUID_V4),
                                created_at,
                                created_at,
                                bytes(UUID_BYTES_LEN),
                            ),
                        )
                    connection.rollback()
            finally:
                connection.close()


class Float8AndTextHelperTests(unittest.TestCase):
    def test_float8_text_matches_frozen_postgres_oracle(self) -> None:
        oracle = json.loads(GOLDEN_ORACLE.read_text(encoding="utf-8"))
        entries = oracle["float8"]
        assert len(entries) >= MIN_FLOAT_ORACLE_ENTRIES
        for entry in entries:
            assert pg_float8_text(entry["value"]) == entry["text"], entry
        assert pg_float8_text(0.0) == "0"
        assert pg_float8_text(-0.0) == "-0"
        assert pg_float8_text(130.0) == "130"
        assert pg_float8_text(1e15) == "1e+15"
        assert pg_float8_text(1e-06) == "1e-06"
        assert pg_float8_text(1e20) == "1e+20"
        for bad in (True, False, float("nan"), float("inf"), float("-inf")):
            with _raises(ValueError):
                pg_float8_text(bad)

    def test_lower_and_word_char_smoke_examples(self) -> None:
        assert pg_lower("\u0130stanbul") == "istanbul"
        assert pg_lower("\u0391\u03a3") == "\u03b1\u03c3"
        assert pg_lower("\u1e9e") == "\u00df"
        assert pg_lower("\u212a") == "k"
        assert pg_lower("apple") == "apple"
        assert pg_isalnum("a")
        assert pg_isalnum("7")
        assert not pg_isalnum("_")
        assert not pg_isalnum("\u00b2")
        assert pg_isalnum("\u0345")
        assert not pg_isalnum("ab")
        assert not pg_isalnum("")
        bad_char: Any = None
        with _raises(TypeError):
            pg_isalnum(bad_char)

    def test_trigram_and_similarity_smoke(self) -> None:
        assert pg_similarity("", "apple") == 0.0
        assert pg_similarity("apple", "apple") == 1.0
        similarity = pg_similarity("apple", "apples")
        assert 0.0 < similarity < 1.0
        trigrams = pg_trigrams("Café")
        assert len(trigrams) == CAFE_TRIGRAM_COUNT
        assert all(len(item) == TRGM_BYTES_LEN for item in trigrams)
        assert b"caf" in trigrams
        assert b"\xef\x59\x60" in trigrams
        assert len(trigrams) > TRIGRAM_SAMPLE_LIMIT


if __name__ == "__main__":
    unittest.main()
