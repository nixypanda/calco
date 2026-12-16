"""Pure converter, guard, and safety tests for the Phase 5 migrator."""

from __future__ import annotations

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
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from types import SimpleNamespace

import pytest

import migrate
from canonical import canonical_row_typed, table_checksum
from checks import schema_parity as sp
from db_guard import DbGuardError, require_migration_source
from pgtools import APP_TABLES

VALIDATION_URL = "postgres://calco:calco@localhost:5432/calco_validation"
PROD_URL = "postgres://calco:calco@localhost:5432/calco_production"
DEV_URL = "postgres://calco:calco@localhost:5432/calco"


# ─── UUID ──────────────────────────────────────────────────────────────────


def test_uuid_converter_accepts_all_source_forms_and_preserves_null() -> None:
    hyphenated = "0198c2e4-7a1b-7c3d-9e2f-112233445566"
    raw = bytes.fromhex(hyphenated.replace("-", ""))
    assert migrate.convert_uuid(hyphenated) == raw
    assert migrate.convert_uuid(hyphenated.upper()) == raw
    assert migrate.convert_uuid(hyphenated.replace("-", "")) == raw
    assert migrate.convert_uuid(hyphenated.replace("-", "").upper()) == raw
    assert migrate.convert_uuid(raw) == raw
    assert migrate.convert_uuid(None) is None


@pytest.mark.parametrize(
    "value",
    [
        "",
        "0198c2e4-7a1b-7c3d-9e2f-11223344556",
        "0198c2e4-7a1b-7c3d-9e2f-1122334455660",
        "0198c2e4-7a1b-7c3d-9e2f-11223344556g",
        "0198c2e4_7a1b_7c3d_9e2f_112233445566",
        "{0198c2e4-7a1b-7c3d-9e2f-112233445566}",
        "0" * 31,
        "0" * 33,
        b"",
        b"\x00" * 15,
        b"\x00" * 17,
    ],
)
def test_uuid_converter_rejects_invalid_lengths_and_characters(value: object) -> None:
    with pytest.raises((ValueError, TypeError)):
        migrate.convert_uuid(value)


@pytest.mark.parametrize("value", [123, 1.5, bytearray(b"\x00" * 16), ["x"]])
def test_uuid_converter_rejects_wrong_types(value: object) -> None:
    with pytest.raises(TypeError):
        migrate.convert_uuid(value)


# ─── Timestamps ────────────────────────────────────────────────────────────


def test_timestamp_integer_microseconds_and_aware_datetimes_agree() -> None:
    utc_value = datetime(2026, 12, 15, 9, 30, 5, 123456, tzinfo=timezone.utc)
    expected = 1797327005123456
    assert migrate.convert_timestamp(utc_value) == expected
    assert migrate.convert_timestamp(expected) == expected
    plus_offset = utc_value.astimezone(
        timezone(timedelta(hours=5, minutes=30))
    )
    minus_offset = utc_value.astimezone(timezone(timedelta(hours=-8)))
    assert migrate.convert_timestamp(plus_offset) == expected
    assert migrate.convert_timestamp(minus_offset) == expected
    assert migrate.convert_timestamp(None) is None


def test_timestamp_preserves_microseconds_pre_1970_and_2036() -> None:
    assert migrate.convert_timestamp(-1) == -1
    assert (
        migrate.convert_timestamp(
            datetime(1969, 12, 31, 23, 59, 59, 999999, tzinfo=timezone.utc)
        )
        == -1
    )
    assert (
        migrate.convert_timestamp(datetime(1960, 1, 1, tzinfo=timezone.utc))
        == -315_619_200_000_000
    )
    assert (
        migrate.convert_timestamp(datetime(2036, 1, 1, tzinfo=timezone.utc))
        == 2_082_758_400_000_000
    )
    # Exact microsecond precision (no float/truncation rounding).
    assert (
        migrate.convert_timestamp(
            datetime(2026, 1, 2, 3, 4, 5, 6, tzinfo=timezone.utc)
        )
        % 1_000_000
        == 6
    )
    # Negative values render as pre-1970 UTC timestamps canonically.
    encoded = canonical_row_typed({"ts": -1}, {"ts": "timestamp"})
    assert b"1969-12-31T23:59:59.999999Z" in encoded


def test_timestamp_rejects_naive_datetime() -> None:
    with pytest.raises(ValueError):
        migrate.convert_timestamp(datetime(2026, 1, 1, 12, 0, 0))
    with pytest.raises(ValueError):
        canonical_row_typed(
            {"ts": datetime(2026, 1, 1, 12, 0, 0)}, {"ts": "timestamp"}
        )


@pytest.mark.parametrize(
    "value",
    [
        2**63 - 1,
        -(2**63),
        10**30,
        migrate._TS_MAX_US + 1,
        migrate._TS_MIN_US - 1,
    ],
)
def test_timestamp_far_out_of_range_raises_not_wraps(value: int) -> None:
    with pytest.raises(ValueError):
        migrate.convert_timestamp(value)
    with pytest.raises(ValueError):
        canonical_row_typed({"ts": value}, {"ts": "timestamp"})


def test_timestamp_zero_or_negative_rejected_by_sqlite_check(tmp_path: Path) -> None:
    db_path = tmp_path / "check.db"
    sp.apply_baseline(db_path)
    conn = sqlite3.connect(db_path)
    try:
        assert migrate.convert_timestamp(0) == 0
        assert migrate.convert_timestamp(-5) == -5
        for bad in (0, -1):
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    "INSERT INTO identities ("
                    "id, username, password_hash, role, status, created_at, "
                    "updated_at, session_security_stamp"
                    ") VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                    (
                        bytes(16),
                        f"bad-{bad}",
                        "hash",
                        "user",
                        "active",
                        bad,
                        1_700_000_000_000_000,
                        bytes(16),
                    ),
                )
            conn.rollback()
    finally:
        conn.close()


# ─── Floats ────────────────────────────────────────────────────────────────


@pytest.mark.parametrize(
    "value",
    [
        -0.0,
        5e-324,
        sys.float_info.min,
        sys.float_info.max,
        1e-6,
        99999.123456,
    ],
)
def test_float_exact_bit_round_trip_from_float8send_hex(value: float) -> None:
    hex_bits = struct.pack(">d", value).hex()
    converted = migrate.convert_float(hex_bits)
    assert converted is not None
    assert struct.pack(">d", converted) == struct.pack(">d", value)
    if value == 0.0 and math.copysign(1.0, value) < 0:
        assert math.copysign(1.0, converted) < 0
    assert migrate.convert_float(None) is None


def test_negative_zero_is_normalised_by_canonical_checksum() -> None:
    negative = table_checksum([{"x": -0.0}], {"x": "float"})
    positive = table_checksum([{"x": 0.0}], {"x": "float"})
    assert negative == positive
    assert migrate.convert_float("8000000000000000") == -0.0


@pytest.mark.parametrize("value", [1.0, 99999.123456, -3.5])
def test_one_ulp_float_change_is_detectable(value: float) -> None:
    original = migrate.convert_float(struct.pack(">d", value).hex())
    changed = math.nextafter(value, math.inf)
    assert original is not None
    assert struct.pack(">d", original) != struct.pack(">d", changed)
    assert table_checksum([{"x": original}], {"x": "float"}) != table_checksum(
        [{"x": changed}], {"x": "float"}
    )


@pytest.mark.parametrize(
    "bits",
    [
        struct.pack(">d", float("nan")).hex(),
        struct.pack(">d", float("inf")).hex(),
        struct.pack(">d", float("-inf")).hex(),
    ],
)
def test_float_converter_rejects_non_finite_bits(bits: str) -> None:
    with pytest.raises(ValueError):
        migrate.convert_float(bits)


@pytest.mark.parametrize("bad", ["", "0" * 15, "0" * 17, "zz" * 8, "0x1234"])
def test_float_converter_rejects_bad_hex(bad: str) -> None:
    with pytest.raises(ValueError):
        migrate.convert_float(bad)


@pytest.mark.parametrize(
    "token",
    [
        '{"x": NaN}',
        '{"x": Infinity}',
        '{"x": -Infinity}',
        '{"x": 1e400}',
        '{"x": -1e400}',
        "NaN",
    ],
)
def test_nonfinite_json_tokens_rejected(token: str) -> None:
    with pytest.raises(ValueError):
        migrate.convert_json(token)
    with pytest.raises(ValueError):
        canonical_row_typed({"x": token}, {"x": "json"})


# ─── JSON ──────────────────────────────────────────────────────────────────


def test_json_canonicalises_key_order_and_whitespace_literal() -> None:
    source = ' {\n "b" : 2, "a" : [1, {"d" : true, "c" : null}], "z": [3,1,2] } '
    result = migrate.convert_json(source)
    assert result == '{"a":[1,{"c":null,"d":true}],"b":2,"z":[3,1,2]}'
    assert json.loads(result) == json.loads(source)


def test_json_preserves_unicode_arrays_large_ints_and_float_precision() -> None:
    source = (
        '{"name":"caf\\u00e9","emoji":"\\ud83d\\ude00",'
        '"nested":[{"b":2,"a":1},3,1,2],'
        '"big":184467440737095516160000000000,'
        '"flt":1.2345678901234567,"tiny":5e-324,"negzero":-0.0,'
        '"empty_obj":{},"empty_arr":[]}'
    )
    result = migrate.convert_json(source)
    assert result == (
        '{"big":184467440737095516160000000000,"emoji":"😀",'
        '"empty_arr":[],"empty_obj":{},"flt":1.2345678901234567,'
        '"name":"café","negzero":-0.0,'
        '"nested":[{"a":1,"b":2},3,1,2],"tiny":5e-324}'
    )
    parsed = json.loads(result)
    assert parsed["big"] == 184467440737095516160000000000
    assert parsed["nested"] == [{"a": 1, "b": 2}, 3, 1, 2]
    assert parsed["name"] == "café"
    assert parsed["emoji"] == "😀"
    assert struct.pack(">d", parsed["flt"]) == struct.pack(
        ">d", 1.2345678901234567
    )
    assert struct.pack(">d", parsed["tiny"]) == struct.pack(">d", 5e-324)


def test_json_empty_null_and_invalid() -> None:
    assert migrate.convert_json(None) is None
    assert migrate.convert_json("{}") == "{}"
    assert migrate.convert_json("[]") == "[]"
    assert migrate.convert_json("null") == "null"
    assert migrate.convert_json({"b": 2, "a": 1}) == '{"a":1,"b":2}'
    for bad in (
        '{"a":',
        '{"a":1,}',
        "[1,]",
        "not json",
        '{"a": NaN}',
        '{"a": Infinity}',
        '{"a": 1e999}',
    ):
        with pytest.raises(ValueError):
            migrate.convert_json(bad)
    with pytest.raises(TypeError):
        migrate.convert_json(42)  # type: ignore[arg-type]


def test_json_canonicalisation_is_idempotent_and_matches_canonical_checksum() -> None:
    source = '{"b": [1.5, 2, "é"], "a": {"y": false, "x": null}}'
    canonical = migrate.convert_json(source)
    assert canonical is not None
    assert migrate.convert_json(canonical) == canonical
    assert table_checksum([{"j": source}], {"j": "json"}) == table_checksum(
        [{"j": canonical}], {"j": "json"}
    )


# ─── Date / text / int / COPY escaping ─────────────────────────────────────


def test_date_converter_fixed_format_and_pre_1970() -> None:
    assert migrate.convert_date("1969-12-31") == "1969-12-31"
    assert migrate.convert_date(date(1969, 12, 31)) == "1969-12-31"
    assert migrate.convert_date(date(2026, 1, 2)) == "2026-01-02"
    assert migrate.convert_date(None) is None
    for bad in ("2026-1-02", "2026-01-2", "20260102", "2026/01/02", "2026-02-30", "0000-01-01"):
        with pytest.raises(ValueError):
            migrate.convert_date(bad)
    with pytest.raises(TypeError):
        migrate.convert_date(datetime(2026, 1, 2, 3, 4, 5))


def test_text_distinguishes_empty_and_null_unicode_and_rejects_nul() -> None:
    assert migrate.convert_text("") == ""
    assert migrate.convert_text(None) is None
    assert migrate.convert_text("café 😀") == "café 😀"
    assert migrate.convert_field("text", None) is None
    assert migrate.convert_field("text", "") == ""
    with pytest.raises(ValueError):
        migrate.convert_text("a\x00b")
    with pytest.raises(ValueError):
        migrate.convert_field("text", "a\x00b")


def test_copy_parser_handles_escapes_empty_null_quotes_unicode() -> None:
    data = (
        "a\\nb\\tc\\\\d\t\t\\N\t\"quoted\"\tback\\\\slash\t"
        "café 😀\t\\101\\x42\n"
    ).encode("utf-8")
    rows = migrate.parse_copy_text(
        data,
        ["escaped", "empty", "null", "quote", "backslash", "unicode", "octal"],
    )
    assert rows == [
        {
            "escaped": "a\nb\tc\\d",
            "empty": "",
            "null": None,
            "quote": '"quoted"',
            "backslash": "back\\slash",
            "unicode": "café 😀",
            "octal": "AB",
        }
    ]
    assert migrate.parse_copy_field(r"\N") is None
    assert migrate.parse_copy_field(r"\\N") == r"\N"
    assert migrate.parse_copy_field(r"\b\f\v") == "\b\f\v"
    assert migrate.parse_copy_text(b"\n", ["empty"]) == [{"empty": ""}]
    assert migrate.parse_copy_text(b"", ["x"]) == []
    # NUL decoded from COPY is rejected by the text conversion, not truncated.
    nul_row = migrate.parse_copy_text(b"a\\000b\n", ["x"])[0]
    assert nul_row["x"] == "a\x00b"
    with pytest.raises(ValueError):
        migrate.convert_field("text", nul_row["x"])


def test_copy_parser_rejects_malformed_rows_and_escapes() -> None:
    with pytest.raises(migrate.MigrateError):
        migrate.parse_copy_text(b"a\tb\n", ["only_one"])
    with pytest.raises(migrate.MigrateError):
        migrate.parse_copy_field("dangling\\")
    with pytest.raises(migrate.MigrateError):
        migrate.parse_copy_field("\\q")


def test_int_converter_bounds_and_null() -> None:
    assert migrate.convert_int(None) is None
    assert migrate.convert_int("0") == 0
    assert migrate.convert_int("-42") == -42
    assert migrate.convert_int(str(2**63 - 1)) == 2**63 - 1
    assert migrate.convert_int(-2**63) == -2**63
    for bad in ("", "1.0", "1e3", " 1", "+1", "abc", str(2**63), str(-(2**63) - 1)):
        with pytest.raises(ValueError):
            migrate.convert_int(bad)
    with pytest.raises(TypeError):
        migrate.convert_int(True)


# ─── Table order / seed replacement ────────────────────────────────────────


def test_migration_table_order_covers_every_app_table_exactly_once() -> None:
    order = migrate.MIGRATION_TABLE_ORDER
    assert len(order) == len(set(order))
    assert set(order) == set(APP_TABLES)
    assert len(order) == len(APP_TABLES)


def test_migration_table_order_is_fk_topological(tmp_path: Path) -> None:
    db_path = tmp_path / "fk_order.db"
    sp.apply_baseline(db_path)
    conn = sqlite3.connect(db_path)
    try:
        positions = {
            table: index
            for index, table in enumerate(migrate.MIGRATION_TABLE_ORDER)
        }
        for table in migrate.MIGRATION_TABLE_ORDER:
            fk_rows = conn.execute(
                f"PRAGMA foreign_key_list({migrate.quote_ident(table)})"
            ).fetchall()
            for row in fk_rows:
                ref_table = row[2]
                if ref_table == table:
                    continue
                assert ref_table in positions, (table, ref_table)
                assert positions[ref_table] < positions[table], (
                    f"{table} must come after referenced table {ref_table}"
                )
    finally:
        conn.close()


def test_seed_clear_and_replace_preserves_source_ids_and_timestamps(
    tmp_path: Path,
) -> None:
    db_path = tmp_path / "seed.db"
    sp.apply_baseline(db_path)
    conn = sqlite3.connect(db_path, isolation_level=None)
    try:
        conn.execute("PRAGMA foreign_keys = OFF")
        baseline_nutrient_id = conn.execute(
            "SELECT id FROM nutrients WHERE code = 'ENERGY_KCAL'"
        ).fetchone()[0]
        source_nutrient_id = bytes.fromhex("0198c2e47a1b7c3d9e2f112233445566")
        assert source_nutrient_id != baseline_nutrient_id
        source_created_at = 1_700_000_000_123_456
        conn.execute("BEGIN")
        cleared = migrate.clear_seed_tables(conn)
        assert cleared == {"nutrients": 26, "units": 12}
        assert conn.execute("SELECT COUNT(*) FROM nutrients").fetchone()[0] == 0
        assert conn.execute("SELECT COUNT(*) FROM units").fetchone()[0] == 0
        inserted = migrate.insert_rows(
            conn,
            "nutrients",
            ["id", "code", "name", "unit", "category", "created_at"],
            [
                {
                    "id": source_nutrient_id,
                    "code": "ENERGY_KCAL",
                    "name": "Energy",
                    "unit": "kcal",
                    "category": "macro",
                    "created_at": source_created_at,
                }
            ],
        )
        assert inserted == 1
        migrate.insert_rows(
            conn,
            "units",
            ["code", "name", "kind", "canonical_grams"],
            [{"code": "g", "name": "Source Gram", "kind": "mass", "canonical_grams": 1.0}],
        )
        conn.execute("COMMIT")
        nutrient = conn.execute(
            "SELECT id, created_at FROM nutrients WHERE code = 'ENERGY_KCAL'"
        ).fetchone()
        assert nutrient == (source_nutrient_id, source_created_at)
        assert (
            conn.execute("SELECT id FROM nutrients WHERE id = ?", (baseline_nutrient_id,)).fetchone()
            is None
        )
        assert (
            conn.execute("SELECT name FROM units WHERE code = 'g'").fetchone()[0]
            == "Source Gram"
        )
    finally:
        conn.close()


# ─── db_guard strict migration source guard ────────────────────────────────


def test_migration_source_guard_accepts_validation_and_explicit_prod_only() -> None:
    assert require_migration_source(VALIDATION_URL) == "calco_validation"
    assert (
        require_migration_source(
            "postgresql://calco:calco@127.0.0.1:5432/calco_validation",
            allow_source_database="calco_validation",
        )
        == "calco_validation"
    )
    assert require_migration_source(PROD_URL, allow_source_database="calco_production") == "calco_production"
    with pytest.raises(DbGuardError):
        require_migration_source(PROD_URL)
    with pytest.raises(DbGuardError):
        require_migration_source(PROD_URL, allow_source_database="other_db")
    with pytest.raises(DbGuardError):
        require_migration_source(
            "postgres://calco:calco@localhost:5432/other_db",
            allow_source_database="calco_production",
        )


@pytest.mark.parametrize("allow", [None, "calco"])
def test_migration_source_guard_never_accepts_dev_calco(allow: str | None) -> None:
    with pytest.raises(DbGuardError):
        require_migration_source(DEV_URL, allow_source_database=allow)


@pytest.mark.parametrize(
    "url",
    [
        "postgres://calco:calco@localhost:5432/calco_validation?dbname=calco",
        "postgres://calco:calco@localhost:5432/calco_validation?x=y",
        "postgres://calco:calco@localhost:5432/calco_validation#frag",
        "postgres://calco:calco@localhost:5432/calco_validation?",
        "postgres://calco:calco@localhost:5432/calco_validation#",
        "postgres://calco:calco@localhost:5432/CALCO_VALIDATION",
        "postgres://calco:calco@localhost:5432/calco_validation/",
        "postgres://calco:calco@localhost:5432/cal%63o_validation",
        "postgres://calco:calco@localhost:5432/calco_validation/extra",
        "postgres://calco:calco@localhost:5432/unknown_db",
        "dbname=calco_validation host=localhost port=5432",
        "sqlite:///calco_validation",
        "postgres://",
        "postgres://calco:calco@localhost:5432/calco_validation\n",
        "postgres://[::1/calco_validation",
        "",
    ],
)
def test_migration_source_guard_rejects_bypass_and_malformed_urls(url: str) -> None:
    with pytest.raises(DbGuardError):
        require_migration_source(url)


@pytest.mark.parametrize("bad_allow", ["", "Calco_Prod", "prod-db", "prod db", "prod.db"])
def test_migration_source_guard_rejects_invalid_allowlist_flag(bad_allow: str) -> None:
    with pytest.raises(DbGuardError):
        require_migration_source(VALIDATION_URL, allow_source_database=bad_allow)


# ─── Safety with mocked subprocess/sqlite ──────────────────────────────────


SNAPSHOT_ID = "00000019-00001C8E-1"
EMPTY_DIGEST = migrate._digest_tokens([])


class _FakeStdin:
    def __init__(self, proc: "_FakePopen", responder):
        self.proc = proc
        self.responder = responder
        self.data = bytearray()
        self.closed = False

    def write(self, data: bytes | str) -> int:
        if self.closed:
            raise BrokenPipeError()
        raw = data.encode("utf-8") if isinstance(data, str) else bytes(data)
        self.data.extend(raw)
        return len(raw)

    def flush(self) -> None:
        pass

    def close(self) -> None:
        if self.closed:
            return
        self.closed = True
        script = bytes(self.data).decode("utf-8")
        self.proc.stdout = io.BytesIO(self.responder(script))


class _FakePopen:
    def __init__(self, responder):
        self.stdin = _FakeStdin(self, responder)
        self.stdout = io.BytesIO(b"")
        self.stderr = io.BytesIO(b"")
        self.returncode = 0

    def poll(self) -> int:
        return self.returncode

    def wait(self, timeout: float | None = None) -> int:
        return self.returncode

    def kill(self) -> None:
        pass


@pytest.mark.parametrize("contents", [b"", b"not a sqlite file"])
def test_existing_target_rejected_before_sqlite_or_postgres(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, contents: bytes
) -> None:
    target = tmp_path / "existing.db"
    target.write_bytes(contents)
    before = {path.name for path in tmp_path.iterdir()}

    def forbidden(*_args, **_kwargs):
        raise AssertionError("must not open SQLite or connect to Postgres")

    monkeypatch.setattr(sqlite3, "connect", forbidden)
    monkeypatch.setattr(migrate.sqlite3, "connect", forbidden)
    monkeypatch.setattr(subprocess, "run", forbidden)
    monkeypatch.setattr(subprocess, "Popen", forbidden)
    with pytest.raises(migrate.MigrateError):
        migrate.migrate_database(VALIDATION_URL, target)
    assert target.read_bytes() == contents
    assert {path.name for path in tmp_path.iterdir()} == before
    assert not Path(str(target) + "-wal").exists()
    assert not Path(str(target) + "-shm").exists()


def test_snapshot_script_and_copy_script_are_read_only_and_snapshot_pinned() -> None:
    script = migrate.build_snapshot_script(
        SNAPSHOT_ID, "SELECT 1;"
    )
    assert script == (
        "SET default_transaction_read_only=on;\n"
        "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\n"
        f"SET TRANSACTION SNAPSHOT '{SNAPSHOT_ID}';\n"
        "SELECT 1;\n"
        "COMMIT;\n"
    )
    copy_script = migrate.build_copy_script("SELECT 1", SNAPSHOT_ID)
    assert copy_script.startswith("SET default_transaction_read_only=on;\n")
    assert (
        f"SET TRANSACTION SNAPSHOT '{SNAPSHOT_ID}';" in copy_script
    )
    assert "COPY (SELECT 1) TO STDOUT;" in copy_script
    assert copy_script.endswith("COMMIT;\n")
    for bad in ("", "abc;DROP TABLE x", "0000-1\nSET x", None):
        with pytest.raises(migrate.MigrateError):
            migrate.build_snapshot_script(bad, "SELECT 1;")  # type: ignore[arg-type]


def test_source_psql_calls_are_read_only_snapshot_pinned_and_no_writes(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    calls: list[tuple[list[str], dict[str, object]]] = []
    metadata_lines = "".join(
        f"{table}|id|uuid\n" for table in APP_TABLES
    )
    sample_hex = "0198c2e47a1b7c3d9e2f112233445566"
    copy_output = (
        f"{sample_hex}\ta\\nb\\tc\\\\d\t1700000000123456\n"
    ).encode("utf-8")
    seed_output = b"nutrient|PROTEIN_G\nunit|g\n"

    def fake_run(command, *args, **kwargs):
        calls.append((list(command), dict(kwargs)))
        script_input = kwargs.get("input")
        script = (
            script_input.decode("utf-8")
            if isinstance(script_input, bytes)
            else str(script_input)
        )
        if "information_schema.columns" in script:
            stdout = metadata_lines.encode("utf-8")
        elif "COPY (SELECT " in script:
            stdout = copy_output
        elif "row_to_json(t)" in script:
            stdout = b""
        elif "UNION ALL" in script:
            stdout = seed_output
        else:
            stdout = b""
        return SimpleNamespace(returncode=0, stdout=stdout, stderr=b"")

    monkeypatch.setattr(subprocess, "run", fake_run)
    popen_calls: list[tuple[list[str], dict[str, object]]] = []
    popen_scripts: list[str] = []

    def responder(script: str) -> bytes:
        popen_scripts.append(script)
        return b""

    def fake_popen(command, *args, **kwargs):
        popen_calls.append((list(command), dict(kwargs)))
        return _FakePopen(responder)

    monkeypatch.setattr(subprocess, "Popen", fake_popen)
    schema = migrate.fetch_source_schema(VALIDATION_URL, SNAPSHOT_ID)
    assert set(schema) == set(migrate.MIGRATION_TABLE_ORDER)

    specs = [("id", "uuid"), ("note", "text"), ("created_at", "timestamp")]
    rows = migrate.copy_table_rows(
        VALIDATION_URL, "nutrients", specs, SNAPSHOT_ID
    )
    assert rows == [
        {
            "id": bytes.fromhex(sample_hex),
            "note": "a\nb\tc\\d",
            "created_at": 1_700_000_000_123_456,
        }
    ]
    oracle = migrate.oracle_table_manifest(
        VALIDATION_URL, "nutrients", {"id": "uuid"}, SNAPSHOT_ID
    )
    assert oracle["row_count"] == 0
    assert oracle["checksum"] == migrate.table_checksum([], {"id": "uuid"})
    raw = migrate.fetch_source_raw_digests(
        VALIDATION_URL, "nutrients", specs, SNAPSHOT_ID
    )
    assert raw == {
        "uuid": {"id": EMPTY_DIGEST},
        "timestamp": {"created_at": EMPTY_DIGEST},
    }
    seeds = migrate.fetch_source_seed_codes(VALIDATION_URL, SNAPSHOT_ID)
    assert seeds == {"units": ["g"], "nutrients": ["PROTEIN_G"]}

    forbidden_statement = re.compile(
        r"\b(?:INSERT|UPDATE|DELETE|MERGE|TRUNCATE|CREATE|ALTER|DROP|"
        r"GRANT|REVOKE|VACUUM|ANALYZE)\b",
        re.IGNORECASE,
    )
    all_scripts: list[str] = []
    all_calls: list[tuple[list[str], dict[str, object]]] = []
    for command, kwargs in calls:
        assert Path(command[0]).name.startswith("psql")
        env = kwargs.get("env")
        assert isinstance(env, dict)
        assert "-c default_transaction_read_only=on" in env.get("PGOPTIONS", "")
        assert "-f" in command
        script_input = kwargs.get("input")
        script = (
            script_input.decode("utf-8")
            if isinstance(script_input, bytes)
            else str(script_input)
        )
        all_scripts.append(script)
        all_calls.append((command, kwargs))
    assert popen_calls
    for command, kwargs in popen_calls:
        assert Path(command[0]).name.startswith("psql")
        env = kwargs.get("env")
        assert isinstance(env, dict)
        assert "-c default_transaction_read_only=on" in env.get("PGOPTIONS", "")
        assert "-f" in command
        all_calls.append((command, kwargs))
    all_scripts.extend(popen_scripts)
    assert len(all_scripts) >= len(all_calls)
    for script in all_scripts:
        assert script.startswith("SET default_transaction_read_only=on;\n")
        assert (
            "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\n" in script
        )
        assert f"SET TRANSACTION SNAPSHOT '{SNAPSHOT_ID}';" in script
        assert script.endswith("COMMIT;\n")
        assert not forbidden_statement.search(script)

    # Every generated per-table projection is a read-only SELECT, never DML/DDL.
    for table in migrate.MIGRATION_TABLE_ORDER:
        select_sql = migrate.build_copy_select(table, schema[table])
        assert select_sql.startswith("SELECT ")
        assert not forbidden_statement.search(select_sql)
        script = migrate.build_copy_script(select_sql, SNAPSHOT_ID)
        lines = script.splitlines()
        assert lines[0] == "SET default_transaction_read_only=on;"
        assert lines[1] == "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;"
        assert lines[2] == f"SET TRANSACTION SNAPSHOT '{SNAPSHOT_ID}';"
        assert lines[3].startswith("COPY (SELECT ")
        assert lines[3].endswith(" TO STDOUT;")
        assert lines[4] == "COMMIT;"


def test_source_snapshot_handles_multiple_lines_in_one_pipe_read(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    read_fd, write_fd = os.pipe()
    os.write(
        write_fd,
        (
            "00000019-00001C8E-1\n"
            f"{migrate._SNAPSHOT_SENTINEL}\n"
        ).encode("utf-8"),
    )
    os.close(write_fd)
    stdout_file = os.fdopen(read_fd, "rb", buffering=0)

    class RecordingStdin(io.BytesIO):
        def __init__(self) -> None:
            super().__init__()
            self.recorded = b""

        def close(self) -> None:
            if not self.closed:
                self.recorded = self.getvalue()
            super().close()

    class FakeProc:
        def __init__(self) -> None:
            self.stdin = RecordingStdin()
            self.stdout = stdout_file
            self.stderr = io.BytesIO()
            self.returncode = 0

        def poll(self) -> int:
            return self.returncode

        def wait(self, timeout: float | None = None) -> int:
            return self.returncode

        def kill(self) -> None:
            pass

    proc = FakeProc()
    monkeypatch.setattr(subprocess, "Popen", lambda *a, **k: proc)
    snapshot = migrate.SourceSnapshot(VALIDATION_URL, startup_timeout=0.5)
    with snapshot as entered:
        assert entered.snapshot_id == "00000019-00001C8E-1"
    assert proc.stdout.closed
    assert b"SELECT pg_export_snapshot();" in proc.stdin.recorded


def test_source_snapshot_startup_timeout_is_configurable(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    read_fd, write_fd = os.pipe()
    stdout_file = os.fdopen(read_fd, "rb", buffering=0)
    try:
        class SlowProc:
            def __init__(self) -> None:
                self.stdin = io.BytesIO()
                self.stdout = stdout_file
                self.stderr = io.BytesIO()
                self.returncode = None

            def poll(self) -> None:
                return None

            def wait(self, timeout: float | None = None) -> int:
                return 0

            def kill(self) -> None:
                pass

        monkeypatch.setattr(subprocess, "Popen", lambda *a, **k: SlowProc())
        snapshot = migrate.SourceSnapshot(VALIDATION_URL, startup_timeout=0.05)
        with pytest.raises(migrate.MigrateError, match="0.05s"):
            with snapshot:
                pass
        with pytest.raises(ValueError):
            migrate.SourceSnapshot(VALIDATION_URL, startup_timeout=0)
    finally:
        os.close(write_fd)


def test_migration_never_creates_target_on_failure_and_cleans_temp(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    target = tmp_path / "out.db"
    schema = {
        table: [("id", "uuid")] for table in migrate.MIGRATION_TABLE_ORDER
    }
    from contextlib import contextmanager

    class FakeSnapshot:
        snapshot_id = SNAPSHOT_ID

    seen_snapshot_kwargs: dict[str, object] = {}

    @contextmanager
    def fake_open_snapshot(_url: str, **kwargs):
        seen_snapshot_kwargs.update(kwargs)
        yield FakeSnapshot()

    monkeypatch.setattr(migrate, "open_source_snapshot", fake_open_snapshot)
    monkeypatch.setattr(
        migrate, "fetch_source_schema", lambda _url, _sid: schema
    )
    seed_ok = migrate.validate_seed_codes(
        {"units": [], "nutrients": []}, {"units": [], "nutrients": []}
    )
    monkeypatch.setattr(
        migrate, "validate_source_seeds", lambda *_args, **_kwargs: seed_ok
    )

    def fake_apply(db_path: Path) -> None:
        conn = sqlite3.connect(db_path)
        conn.close()

    monkeypatch.setattr(migrate, "apply_sqlite_migrations", fake_apply)
    with pytest.raises(migrate.MigrateError):
        migrate.migrate_database(
            VALIDATION_URL, target, snapshot_timeout=0.25
        )
    assert seen_snapshot_kwargs.get("startup_timeout") == 0.25
    assert not target.exists()
    assert list(tmp_path.glob(".out.db.*")) == []


def test_cli_snapshot_timeout_option_is_configurable() -> None:
    parser = migrate._build_arg_parser()
    args = parser.parse_args(
        ["migrate", "--target", "/tmp/x.db", "--snapshot-timeout", "2.5"]
    )
    assert args.snapshot_timeout == 2.5
    args2 = parser.parse_args(
        ["verify", "--sqlite", "/tmp/x.db", "--snapshot-timeout", "3"]
    )
    assert args2.snapshot_timeout == 3.0
    with pytest.raises(SystemExit):
        parser.parse_args(
            ["migrate", "--target", "/tmp/x.db", "--snapshot-timeout", "0"]
        )
    with pytest.raises(ValueError):
        migrate.open_source_snapshot(VALIDATION_URL, startup_timeout=-1)


def test_seed_code_validation_structured_missing_and_extra() -> None:
    validation = migrate.validate_seed_codes(
        {"units": ["g", "extra_unit"], "nutrients": ["A", "extra_nutrient"]},
        {"units": ["g", "kg"], "nutrients": ["A", "B"]},
    )
    assert validation["ok"] is False
    assert validation["missing_baseline_units"] == ["kg"]
    assert validation["missing_baseline_nutrients"] == ["B"]
    assert validation["extra_source_units"] == ["extra_unit"]
    assert validation["extra_source_nutrients"] == ["extra_nutrient"]
    failures = migrate.seed_validation_failures(validation)
    assert {failure["check"] for failure in failures} == {"seed_missing_code"}
    assert {failure["table"] for failure in failures} == {"units", "nutrients"}
    ok = migrate.validate_seed_codes(
        {"units": ["g", "kg"], "nutrients": ["A", "B"]},
        {"units": ["g", "kg"], "nutrients": ["A", "B"]},
    )
    assert ok["ok"] is True
    assert ok["extra_source_units"] == []
    assert ok["extra_source_nutrients"] == []


def test_raw_token_digests_catch_uuid_and_timestamp_storage_changes() -> None:
    raw = bytes.fromhex("0198c2e47a1b7c3d9e2f112233445566")
    rows = [{"id": raw, "ts": 5}]
    types = {"id": "uuid", "ts": "timestamp"}
    tokens = migrate.sqlite_raw_tokens(rows, types)
    assert tokens == {
        "uuid": {"id": migrate._digest_tokens(["blob:" + raw.hex()])},
        "timestamp": {"ts": migrate._digest_tokens(["integer:5"])},
    }
    reversed_tokens = migrate.sqlite_raw_tokens(
        [{"id": raw[::-1], "ts": 5}], types
    )
    assert reversed_tokens["uuid"]["id"] != tokens["uuid"]["id"]
    milliseconds = migrate.sqlite_raw_tokens(
        [{"id": raw, "ts": 5000}], types
    )
    assert milliseconds["timestamp"]["ts"] != tokens["timestamp"]["ts"]
    text_id = migrate.sqlite_raw_tokens(
        [{"id": raw.hex(), "ts": 5}], types
    )
    assert text_id["uuid"]["id"] != tokens["uuid"]["id"]
    null_tokens = migrate.sqlite_raw_tokens(
        [{"id": None, "ts": None}], types
    )
    assert null_tokens["uuid"]["id"] == migrate._digest_tokens(["null"])
    assert null_tokens["timestamp"]["ts"] == migrate._digest_tokens(["null"])


def test_verifier_setup_errors_become_structured_failures(tmp_path: Path) -> None:
    report = migrate.verify_migrated_database(tmp_path / "missing.db", {})
    assert report["clean"] is False
    assert report["failures"][0]["check"] == "verification_setup"
    assert report["checks"]["verification_setup"]["ok"] is False
    malformed = {
        table: {"row_count": 0, "column_types": {"id": "uuid"}, "checksum": "x"}
        for table in migrate.MIGRATION_TABLE_ORDER
    }
    malformed["identities"] = {"row_count": "not-int", "column_types": {}, "checksum": "x"}
    report2 = migrate.verify_migrated_database(
        tmp_path / "missing.db", malformed
    )
    assert report2["clean"] is False
    assert report2["failures"][0]["check"] == "verification_setup"


def test_place_without_clobber_refuses_existing_target(tmp_path: Path) -> None:
    temp = tmp_path / "temp.db"
    target = tmp_path / "target.db"
    temp.write_bytes(b"new")
    target.write_bytes(b"existing")
    with pytest.raises(migrate.MigrateError):
        migrate._place_without_clobber(temp, target)
    assert target.read_bytes() == b"existing"
    assert temp.read_bytes() == b"new"
    fresh = tmp_path / "fresh.db"
    migrate._place_without_clobber(temp, fresh)
    assert fresh.read_bytes() == b"new"


def test_baseline_schema_reference_matches_baseline_and_detects_drift(
    tmp_path: Path,
) -> None:
    reference = migrate._build_baseline_reference(migrate.BASELINE_PATH)
    assert set(reference["tables"]) == set(migrate.MIGRATION_TABLE_ORDER)
    assert len(reference["seed_codes"]["units"]) == 12
    assert len(reference["seed_codes"]["nutrients"]) == 26
    db_path = tmp_path / "baseline.db"
    sp.apply_baseline(db_path)
    conn = sqlite3.connect(db_path)
    try:
        failures: list[dict[str, object]] = []
        result = migrate._check_schema_against_baseline(
            conn, reference, failures
        )
        assert result["ok"] is True
        assert failures == []
        conn.execute("ALTER TABLE units ADD COLUMN extra TEXT")
        conn.execute("DROP INDEX products_barcode_idx")
        failures2: list[dict[str, object]] = []
        result2 = migrate._check_schema_against_baseline(
            conn, reference, failures2
        )
        assert result2["ok"] is False
        checks = {failure["check"] for failure in failures2}
        assert "schema_sql" in checks
        assert "schema_index" in checks
        assert "column_order" in checks
    finally:
        conn.close()


def test_verify_manifest_setup_value_errors_are_structured(
    tmp_path: Path,
) -> None:
    db_path = tmp_path / "dummy.db"
    sp.apply_baseline(db_path)
    bad_manifest = tmp_path / "bad-manifest.json"
    bad_manifest.write_text('{"tables": "not-a-mapping"}', encoding="utf-8")
    report = migrate.verify_database(
        db_path, manifest_path=bad_manifest
    )
    assert report["clean"] is False
    assert report["failures"][0]["check"] == "verification_setup"
    assert report["checks"]["manifest"] == {
        "checked": True,
        "valid": False,
    }
    # A ValueError raised while building the source oracle also becomes a
    # structured report failure (and checks.manifest is still present).
    from contextlib import contextmanager

    class FakeSnapshot:
        snapshot_id = SNAPSHOT_ID

    @contextmanager
    def fake_open_snapshot(_url: str, **_kwargs):
        yield FakeSnapshot()

    monkeypatch = pytest.MonkeyPatch()
    try:
        monkeypatch.setattr(migrate, "open_source_snapshot", fake_open_snapshot)
        monkeypatch.setattr(
            migrate,
            "fetch_source_schema",
            lambda _url, _sid: (_ for _ in ()).throw(ValueError("bad schema")),
        )
        report2 = migrate.verify_database(db_path, source_url=VALIDATION_URL)
    finally:
        monkeypatch.undo()
    assert report2["clean"] is False
    assert report2["failures"][0]["check"] == "verification_setup"
    assert report2["checks"]["manifest"] == {
        "checked": False,
        "valid": True,
    }


def test_cli_rejects_guard_and_existing_target(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    def forbidden(*_args, **_kwargs):
        raise AssertionError("must not connect")

    monkeypatch.setattr(subprocess, "run", forbidden)
    monkeypatch.setattr(subprocess, "Popen", forbidden)
    monkeypatch.setattr(sqlite3, "connect", forbidden)
    fresh = tmp_path / "fresh.db"
    assert migrate.main(["migrate", "--source-url", DEV_URL, "--target", str(fresh)]) == 2
    assert not fresh.exists()
    existing = tmp_path / "existing.db"
    existing.write_bytes(b"")
    assert (
        migrate.main(
            ["migrate", "--source-url", VALIDATION_URL, "--target", str(existing)]
        )
        == 1
    )
    assert "refusing to overwrite existing target" in capsys.readouterr().err
