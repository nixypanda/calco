from __future__ import annotations

import json
import math
import random
import re
import uuid
from datetime import date, datetime, timedelta, timezone
from decimal import Decimal

import pytest

from canonical import (
    MAX_ABS,
    canonical_amount,
    canonical_row,
    canonical_row_typed,
    canonical_timestamp,
    canonical_uuid,
    canonical_value,
    table_checksum,
)


def test_canonical_amount_edges() -> None:
    cases: list[tuple[float | int | Decimal, str]] = [
        (-0.0, "0"),
        (0.0, "0"),
        (1e-6, "0.000001"),
        (1e-7, "0"),
        (0.0000003, "0"),
        (1.5e-6, "0.000002"),
        (1.2345625, "1.234562"),
        (99999.123456, "99999.123456"),
        (0.1 + 0.2, "0.3"),
        (100.0, "100"),
        (1e20, "100000000000000000000"),
        (-2.5, "-2.5"),
        (7.50, "7.5"),
        (0.0000005, "0"),
        (0.0000015, "0.000002"),
        (-1.2345625, "-1.234562"),
        (MAX_ABS, "79228162514264340000000000000"),
        # int and Decimal route through f64 exactly like the Rust Amount code.
        (2**53 + 1, "9007199254740992"),
        (10**20, "100000000000000000000"),
        (79228162514264337593543950335, "79228162514264340000000000000"),
        (Decimal("1.2345625"), "1.234562"),
        (Decimal("-0.0"), "0"),
        (Decimal("1e-7"), "0"),
        (Decimal("1e20"), "100000000000000000000"),
        (Decimal("100.0"), "100"),
        (Decimal("1.2300"), "1.23"),
        (Decimal("79228162514264337593543950335"), "79228162514264340000000000000"),
        # Rust shortest-decimal exact-midpoint tie chooses away from zero;
        # Python repr alone would emit ...876.2 -> ...876.2, but Rust
        # Amount::to_canonical_string emits ...876.3 for this f64.
        (float.fromhex("0x1.30d74fb55d062p+49"), "670352580196876.3"),
        (-float.fromhex("0x1.30d74fb55d062p+49"), "-670352580196876.3"),
        (0, "0"),
    ]
    for value, expected in cases:
        actual = canonical_amount(value)
        assert actual == expected, f"{value!r} -> {actual!r}, expected {expected!r}"
        assert "e" not in actual.lower()
        if "." in actual:
            assert len(actual.split(".", 1)[1]) <= 6
            assert not actual.endswith("0")

    for bad in (
        math.nan,
        math.inf,
        -math.inf,
        math.nextafter(MAX_ABS, math.inf),
        8e28,
        1e29,
        1e100,
        10**30,
        Decimal("NaN"),
        Decimal("Infinity"),
        Decimal("-Infinity"),
        Decimal("1e29"),
    ):
        with pytest.raises(ValueError):
            canonical_amount(bad)
    with pytest.raises(TypeError):
        canonical_amount(True)  # type: ignore[arg-type]


def test_canonical_timestamp_is_utc_rfc3339() -> None:
    ist = timezone(timedelta(hours=5, minutes=30))
    assert (
        canonical_timestamp(datetime(2026, 3, 8, 9, 30, 5, 123456, tzinfo=ist))
        == "2026-03-08T04:00:05.123456Z"
    )
    assert (
        canonical_timestamp(datetime(2026, 3, 8, 4, 0, 5, tzinfo=timezone.utc))
        == "2026-03-08T04:00:05.000000Z"
    )

    # LA DST fold: the same local wall time with the two real offsets is two
    # distinct instants and must render as such.
    local_fold_wall = (2026, 11, 1, 1, 30, 0, 0)
    pdt = timezone(timedelta(hours=-7))
    pst = timezone(timedelta(hours=-8))
    earlier = canonical_timestamp(datetime(*local_fold_wall, tzinfo=pdt))
    later = canonical_timestamp(datetime(*local_fold_wall, tzinfo=pst))
    assert earlier == "2026-11-01T08:30:00.000000Z"
    assert later == "2026-11-01T09:30:00.000000Z"
    assert earlier != later

    with pytest.raises(ValueError):
        canonical_timestamp(datetime(2026, 3, 8, 4, 0, 5))
    with pytest.raises(TypeError):
        canonical_timestamp("2026-03-08T04:00:05Z")  # type: ignore[arg-type]


def test_canonical_uuid() -> None:
    lower = "8d8a4f7e-3f7a-4d8e-9f0a-123456789abc"
    upper = lower.upper()
    raw_hex = lower.replace("-", "")
    raw_bytes = uuid.UUID(lower).bytes

    assert canonical_uuid(lower) == lower
    assert canonical_uuid(upper) == lower
    assert canonical_uuid(raw_hex) == lower
    assert canonical_uuid(raw_hex.upper()) == lower
    assert canonical_uuid(uuid.UUID(upper)) == lower
    assert canonical_uuid(raw_bytes) == lower
    assert re.fullmatch(
        r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}",
        canonical_uuid(upper),
    )

    for malformed in (
        "",
        "not-a-uuid",
        raw_hex[:-1],
        raw_hex + "0",
        lower.replace("-", "g"),
        f"{lower[:-1]}z",
        "8d8a4f7e3f7a4d8e9f0a123456789abc0",
        "8d8a4f7e-3f7a-4d8e-9f0a-123456789ab-",
    ):
        with pytest.raises(ValueError):
            canonical_uuid(malformed)
    for bad_bytes in (b"", b"\x00" * 15, b"\x00" * 17):
        with pytest.raises(ValueError):
            canonical_uuid(bad_bytes)
    with pytest.raises(TypeError):
        canonical_uuid(None)  # type: ignore[arg-type]

    # NULL, empty string, bytes and UUID strings are distinct tagged values.
    assert canonical_value(None) != canonical_value("")
    assert canonical_row({"id": None}) != canonical_row({"id": ""})
    assert canonical_value(raw_bytes) != canonical_value(uuid.UUID(lower))


def test_checksum_is_row_order_independent_and_content_sensitive() -> None:
    rows = [
        {"user_id": "u1", "seq": 2, "payload": {"b": 2, "a": 1}, "tags": ["x", "y"]},
        {"user_id": "u1", "seq": 1, "payload": {"a": 1, "b": 2}, "tags": ["y", "x"]},
        {"user_id": "u2", "seq": 1, "payload": None, "tags": []},
    ]
    baseline = table_checksum(rows)
    assert re.fullmatch(r"[0-9a-f]{64}", baseline)

    shuffled = list(rows)
    random.Random(7).shuffle(shuffled)
    assert table_checksum(shuffled) == baseline
    assert table_checksum(reversed(rows)) == baseline

    changed_value = [dict(row, seq=row["seq"] + 10) for row in rows]
    assert table_checksum(changed_value) != baseline

    null_to_empty = [dict(row) for row in rows]
    null_to_empty[2]["payload"] = ""
    assert table_checksum(null_to_empty) != baseline

    with_duplicate = [*rows, dict(rows[0])]
    assert table_checksum(with_duplicate) != baseline

    changed_array = [dict(row) for row in rows]
    changed_array[0]["tags"] = ["x", "z"]
    assert table_checksum(changed_array) != baseline

    # JSON object key order is normalized, array order is preserved.
    assert table_checksum(
        [{"payload": {"b": 2, "a": 1}}]
    ) == table_checksum([{"payload": {"a": 1, "b": 2}}])
    assert table_checksum([{"tags": ["x", "y"]}]) != table_checksum(
        [{"tags": ["y", "x"]}]
    )

    # Composite primary keys: all key columns participate, and row ordering
    # remains a total order even with shared key prefixes.
    composite_a = [
        {"user_id": "u1", "log_date": "2026-01-01", "id": "id-2"},
        {"user_id": "u1", "log_date": "2026-01-01", "id": "id-1"},
    ]
    composite_b = [
        {"user_id": "u1", "log_date": "2026-01-01", "id": "id-1"},
        {"user_id": "u1", "log_date": "2026-01-02", "id": "id-2"},
    ]
    assert table_checksum(composite_a) == table_checksum(reversed(composite_a))
    assert table_checksum(composite_a) != table_checksum(composite_b)

    # Types are tagged: 1.0 != "1" != 1 != true; nested JSON keeps type and
    # full precision with no 6-dp wire rounding anywhere in checksums.
    assert table_checksum([{"v": 1.0}]) != table_checksum([{"v": "1"}])
    assert table_checksum([{"v": 1.0}]) != table_checksum([{"v": 1}])
    assert table_checksum([{"v": 1}]) != table_checksum([{"v": "1"}])
    assert table_checksum([{"v": 1.0}]) != table_checksum([{"v": True}])
    assert canonical_value(1.2345625) != canonical_value(1.234562)
    assert table_checksum([{"payload": {"v": 1.2345625}}]) != table_checksum(
        [{"payload": {"v": 1.234562}}]
    )
    assert table_checksum([{"payload": {"v": 1.0}}]) != table_checksum(
        [{"payload": {"v": 1}}]
    )
    ulp_value = 1.2345625
    assert table_checksum([{"payload": {"v": ulp_value}}]) != table_checksum(
        [{"payload": {"v": math.nextafter(ulp_value, math.inf)}}]
    )

    # Negative zero and positive zero are the same numeric value; normalize.
    assert canonical_value(-0.0) == canonical_value(0.0)
    assert table_checksum([{"v": -0.0}]) == table_checksum([{"v": 0.0}])
    assert table_checksum([{"p": {"v": -0.0}}]) == table_checksum(
        [{"p": {"v": 0.0}}]
    )

    for bad in (math.nan, math.inf, -math.inf):
        with pytest.raises(ValueError):
            canonical_value(bad)
        with pytest.raises(ValueError):
            canonical_row({"v": bad})

    # Every scalar/container type gets a distinct tagged encoding.
    sample_values = [
        None,
        True,
        False,
        1,
        1.0,
        "1",
        b"1",
        uuid.UUID("8d8a4f7e-3f7a-4d8e-9f0a-123456789abc"),
        date(2026, 3, 8),
        datetime(2026, 3, 8, 4, 0, 5, tzinfo=timezone.utc),
        {"a": 1},
        [1],
    ]
    encoded_samples = [
        json.dumps(canonical_value(value), sort_keys=True)
        for value in sample_values
    ]
    assert len(set(encoded_samples)) == len(sample_values)


def test_engine_adapters_canonicalize_equivalent_rows() -> None:
    column_types = {
        "id": "uuid",
        "created_at": "timestamp",
        "day": "date",
        "amount": "float",
        "count": "int",
        "name": "text",
        "payload": "json",
    }
    ist = timezone(timedelta(hours=5, minutes=30))
    created = datetime(2026, 3, 8, 9, 30, 5, 123456, tzinfo=ist)
    epoch = datetime(1970, 1, 1, tzinfo=timezone.utc)
    delta = created.astimezone(timezone.utc) - epoch
    micros = delta.days * 86_400 * 1_000_000 + delta.seconds * 1_000_000 + delta.microseconds
    uuid_text = "8d8a4f7e-3f7a-4d8e-9f0a-123456789abc"
    uuid_bytes = uuid.UUID(uuid_text).bytes
    amount = 12.3456789012345

    pg_row = {
        "id": uuid_text.upper(),
        "created_at": created,
        "day": date(2026, 3, 8),
        "amount": amount,
        "count": 5,
        "name": "Crème brûlée 🍮",
        "payload": {"b": 2, "a": [1, 2.5], "n": 0.1 + 0.2},
    }
    sqlite_row = {
        "id": uuid_bytes,
        "created_at": micros,
        "day": "2026-03-08",
        "amount": amount,
        "count": 5,
        "name": "Crème brûlée 🍮",
        "payload": '{"b": 2, "a": [1, 2.5], "n": 0.30000000000000004}',
    }
    assert canonical_row_typed(pg_row, column_types) == canonical_row_typed(
        sqlite_row, column_types
    )
    baseline = table_checksum([pg_row], column_types)
    assert table_checksum([sqlite_row], column_types) == baseline
    assert re.fullmatch(r"[0-9a-f]{64}", baseline)

    # 1-µs timestamp difference changes the checksum.
    one_us_later = dict(sqlite_row, created_at=micros + 1)
    assert table_checksum([one_us_later], column_types) != baseline

    # JSON key order is normalized; a JSON key or value change differs.
    json_reordered = dict(sqlite_row, payload='{"n":0.30000000000000004,"a":[1,2.5],"b":2}')
    assert table_checksum([json_reordered], column_types) == baseline
    json_key_changed = dict(sqlite_row, payload='{"b":2,"a":[1,2.5],"z":0.30000000000000004}')
    assert table_checksum([json_key_changed], column_types) != baseline
    json_value_changed = dict(sqlite_row, payload='{"b":2,"a":[1,2.5],"n":0.4}')
    assert table_checksum([json_value_changed], column_types) != baseline

    # Float differing in the last binary64 ulp changes the checksum.
    one_ulp_later = dict(sqlite_row, amount=math.nextafter(amount, math.inf))
    assert table_checksum([one_ulp_later], column_types) != baseline

    # Float columns accept int (converted to float); int columns reject float.
    float_int_row = dict(sqlite_row, amount=2)
    float_two_row = dict(sqlite_row, amount=2.0)
    assert canonical_row_typed(float_int_row, column_types) == canonical_row_typed(
        float_two_row, column_types
    )
    with pytest.raises(TypeError):
        canonical_row_typed(dict(sqlite_row, count=5.0), column_types)

    # -0.0 == 0.0 for float columns too.
    assert canonical_row_typed(
        dict(sqlite_row, amount=-0.0), column_types
    ) == canonical_row_typed(dict(sqlite_row, amount=0.0), column_types)

    # Other native shape spellings canonicalize identically.
    assert canonical_row_typed(
        dict(pg_row, id=uuid.UUID(uuid_text)), column_types
    ) == canonical_row_typed(dict(pg_row, id=uuid_text.replace("-", "")), column_types)
    assert canonical_row_typed(
        dict(pg_row, created_at=created.astimezone(timezone.utc)), column_types
    ) == canonical_row_typed(dict(pg_row, created_at=created), column_types)
    assert canonical_row_typed(
        dict(pg_row, payload=pg_row["payload"]), column_types
    ) == canonical_row_typed(
        dict(pg_row, payload=json.dumps(pg_row["payload"])), column_types
    )

    # Invalid inputs fail loudly.
    with pytest.raises(ValueError):
        canonical_row_typed(dict(pg_row, id="not-a-uuid"), column_types)
    with pytest.raises(ValueError):
        canonical_row_typed(
            dict(pg_row, created_at=datetime(2026, 3, 8, 4, 0, 5)), column_types
        )
    with pytest.raises(ValueError):
        canonical_row_typed(dict(pg_row, day="2026-3-8"), column_types)
    with pytest.raises(ValueError):
        canonical_row_typed(dict(pg_row, day="2026-02-30"), column_types)
    with pytest.raises(ValueError):
        canonical_row_typed(dict(pg_row, payload="{not json"), column_types)
    with pytest.raises(ValueError):
        canonical_row_typed(dict(pg_row, amount=math.nan), column_types)
    with pytest.raises(ValueError):
        canonical_row_typed(dict(pg_row, amount=math.inf), column_types)
    with pytest.raises(ValueError):
        canonical_row_typed(
            {"id": "x"}, {"id": "unknown_type"}
        )


def test_canonical_row_encoding_has_no_delimiter_collisions() -> None:
    distinct_rows = [
        {"a": "x|y", "b": "z"},
        {"a": "x", "b": "y|z"},
        {"a": "x\ny", "b": "z"},
        {"a": "x", "b": "y\nz"},
        {"a": 'x","b":"y', "b": "z"},
        {"a": "x", "b": '","b":"y'},
        {"a": "x,y", "b": "z"},
        {"a": "x", "b": "y,z"},
    ]
    encodings = [canonical_row(row) for row in distinct_rows]
    assert len(set(encodings)) == len(distinct_rows)
    for encoded in encodings:
        # Canonical encoding is single-line JSON; literal newlines are escaped.
        assert b"\n" not in encoded
        assert b"\r" not in encoded

    # Different row multisets differing only by value placement cannot collide.
    assert table_checksum([{"a": "x|y"}, {"b": "z"}]) != table_checksum(
        [{"a": "x"}, {"b": "y|z"}]
    )
    multiline = table_checksum(
        [{"a": "line1\nline2", "b": 'quote " and comma , and pipe |'}]
    )
    singleline = table_checksum(
        [{"a": "line1", "b": 'line2quote " and comma , and pipe |'}]
    )
    assert multiline != singleline

    # A user object that looks like a tag is still wrapped as a tagged object,
    # so it cannot be confused with a scalar tag.
    assert canonical_row({"a": {"type": "int", "value": "1"}}) != canonical_row(
        {"a": ["int", "1"]}
    )

    # Newline separator between canonical rows is safe because rows never
    # contain literal newlines.
    assert table_checksum([]) != table_checksum([{"a": "\n"}])
