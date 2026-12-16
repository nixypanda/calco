"""Integration, determinism, performance, and mutation tests for migrate.py."""

from __future__ import annotations

import hashlib
import json
import math
import os
import shutil
import sqlite3
import struct
import subprocess
import time
from pathlib import Path
from typing import Any, Callable

import pytest

import canonical
import freeze
import migrate
from canonical import table_checksum
from db_guard import require_validation_target
from pgtools import (
    APP_TABLES,
    PgToolsError,
    query_json_rows,
    query_scalar,
)

REPO_ROOT = Path(__file__).resolve().parents[3]
PG_URL = os.environ.get(
    "CALCO_VALIDATION_DB_URL", migrate.DEFAULT_VALIDATION_DB_URL
)
MANIFEST_PATH = REPO_ROOT / "data" / "validation" / "manifest.json"


def _require_pg_available() -> None:
    require_validation_target(PG_URL)
    if os.environ.get("CALCO_SKIP_PG_PARITY") == "1":
        pytest.skip("CALCO_SKIP_PG_PARITY=1")
    if not MANIFEST_PATH.is_file():
        pytest.skip(f"validation manifest not present: {MANIFEST_PATH}")
    try:
        query_scalar(PG_URL, "SELECT 1", readonly=True)
    except (PgToolsError, OSError) as exc:
        pytest.skip(f"calco_validation unreachable: {exc}")


def _read_source_manifest() -> dict[str, dict[str, Any]]:
    """Read-only manifest checksums of calco_validation via freeze.py."""
    return {
        table: freeze.table_manifest(PG_URL, table, readonly=True)
        for table in APP_TABLES
    }


@pytest.fixture(scope="module")
def pg_ready() -> bool:
    _require_pg_available()
    return True


@pytest.fixture(scope="module")
def migration_run(tmp_path_factory: pytest.TempPathFactory):
    _require_pg_available()
    manifest = migrate.load_expected_from_manifest(MANIFEST_PATH)
    pre_manifest = _read_source_manifest()
    target = tmp_path_factory.mktemp("migration") / "migrated.db"
    assert not target.exists()
    report = migrate.migrate_database(PG_URL, target)
    yield {
        "target": target,
        "report": report,
        "manifest": manifest,
        "pre_manifest": pre_manifest,
    }
    # The migrator must only read the source: pre/post checksums are identical.
    post_manifest = _read_source_manifest()
    assert post_manifest == pre_manifest, "calco_validation changed during migration"


def test_source_matches_golden_manifest(migration_run: dict[str, Any]) -> None:
    manifest = migration_run["manifest"]
    pre_manifest = migration_run["pre_manifest"]
    assert set(pre_manifest) == set(APP_TABLES)
    for table in APP_TABLES:
        assert pre_manifest[table]["row_count"] == manifest[table]["row_count"]
        assert pre_manifest[table]["checksum"] == manifest[table]["checksum"]
        assert pre_manifest[table]["column_types"] == manifest[table]["column_types"]


def test_migration_report_and_sqlite_rows_match_source_and_manifest(
    migration_run: dict[str, Any],
) -> None:
    report = migration_run["report"]
    manifest = migration_run["manifest"]
    pre_manifest = migration_run["pre_manifest"]
    target: Path = migration_run["target"]
    assert target.is_file()
    assert report["clean"] is True
    assert report["failures"] == []
    assert report["source_database"] == "calco_validation"
    assert report["seed_rows_cleared"] == {"nutrients": 26, "units": 12}
    assert isinstance(report["elapsed_seconds"], (int, float))
    assert report["elapsed_seconds"] >= 0
    assert report["checks"]["foreign_key_check"] == {"ok": True, "violations": []}
    assert report["checks"]["integrity_check"] == {"ok": True, "result": "ok"}
    assert report["checks"]["sqlx_migrations"]["valid"] is True
    assert report["checks"]["sqlx_migrations"]["version"] == 1
    assert report["checks"]["sqlx_migrations"]["description"] == "baseline"
    assert report["checks"]["sqlx_migrations"]["success"] == 1
    assert report["checks"]["sqlx_migrations"]["checksum_length"] == 48
    assert report["checks"]["schema"]["ok"] is True
    assert report["checks"]["schema"]["mismatches"] == []
    assert report["checks"]["raw_encoding"]["checked"] is True
    assert report["checks"]["raw_encoding"]["ok"] is True
    assert report["checks"]["raw_encoding"]["columns_checked"] > 0
    assert report["checks"]["source_snapshot"] == {
        "mode": "pg_export_snapshot",
        "isolation": "REPEATABLE READ READ ONLY",
        "exported": True,
        "used_for_schema": True,
        "used_for_copy": True,
        "used_for_oracle": True,
        "used_for_raw_digests": True,
        "used_for_seed_codes": True,
    }
    assert report["checks"]["seed_validation"]["ok"] is True
    assert report["checks"]["seed_validation"]["missing_baseline_units"] == []
    assert report["checks"]["seed_validation"]["missing_baseline_nutrients"] == []
    assert report["checks"]["seed_validation"]["extra_source_units"] == []
    assert report["checks"]["seed_validation"]["extra_source_nutrients"] == []
    assert report["checks"]["manifest"] == {"checked": False, "valid": True}
    assert (
        report["tables"]["products"]["raw_encoding"]["checked"] is True
    )
    assert all(
        entry["match"]
        for kind in ("uuid", "timestamp")
        for entry in report["tables"]["products"]["raw_encoding"][kind].values()
    )

    conn = sqlite3.connect(str(target))
    conn.row_factory = sqlite3.Row
    try:
        for table in APP_TABLES:
            expected = manifest[table]
            source_expected = pre_manifest[table]
            entry = report["tables"][table]
            assert entry["row_count"] == expected["row_count"]
            assert entry["row_count"] == source_expected["row_count"]
            assert entry["expected_row_count"] == expected["row_count"]
            assert entry["checksum"] == expected["checksum"]
            assert entry["checksum"] == source_expected["checksum"]
            assert entry["expected_checksum"] == expected["checksum"]
            assert entry["column_types"] == expected["column_types"]
            assert entry["json_canonical"] is True

            columns = [
                row["name"]
                for row in conn.execute(
                    f"PRAGMA table_info({migrate.quote_ident(table)})"
                ).fetchall()
            ]
            raw_rows = conn.execute(
                f"SELECT * FROM {migrate.quote_ident(table)}"
            ).fetchall()
            rows = [
                {column: row[column] for column in columns} for row in raw_rows
            ]
            assert len(rows) == expected["row_count"]
            # Independent canonical checksum over the SQLite file itself.
            assert table_checksum(rows, expected["column_types"]) == expected["checksum"]

        # No serial/sequence/identity columns exist in the schema (Postgres
        # source and SQLite baseline both); there is nothing to migrate/remap.
        sequence_columns = query_json_rows(
            PG_URL,
            "SELECT table_name, column_name FROM information_schema.columns "
            "WHERE table_schema = 'public' AND table_name <> '_sqlx_migrations' "
            "AND (column_default LIKE 'nextval%' OR is_identity = 'YES')",
            readonly=True,
        )
        assert sequence_columns == []
        baseline_text = migrate.BASELINE_PATH.read_text(encoding="utf-8")
        assert "AUTOINCREMENT" not in baseline_text.upper()

        # PRAGMAs directly on the migrated file.
        assert conn.execute("PRAGMA foreign_key_check").fetchall() == []
        integrity_rows = conn.execute("PRAGMA integrity_check").fetchall()
        assert [tuple(row) for row in integrity_rows] == [("ok",)]

        # nutrients/units source ids and values replace the baseline seed rows.
        source_nutrients = query_json_rows(
            PG_URL,
            "SELECT code, encode(uuid_send(id), 'hex') AS id_hex "
            "FROM nutrients ORDER BY code",
            readonly=True,
        )
        sqlite_nutrients = {
            row["code"]: bytes(row["id"]).hex()
            for row in conn.execute("SELECT code, id FROM nutrients")
        }
        assert sqlite_nutrients == {
            row["code"]: row["id_hex"].lower() for row in source_nutrients
        }
        assert len(sqlite_nutrients) == 26
        assert (
            sqlite_nutrients["ENERGY_KCAL"]
            != "a0495ff113dc5f34bf05f542e23dd568"
        ), "baseline deterministic nutrient UUIDv5 remained after migration"

        source_units = query_json_rows(
            PG_URL,
            "SELECT code, name, kind, "
            "encode(float8send(canonical_grams), 'hex') AS grams_hex "
            "FROM units ORDER BY code",
            readonly=True,
        )
        sqlite_units = {}
        for row in conn.execute(
            "SELECT code, name, kind, canonical_grams FROM units ORDER BY code"
        ):
            grams = row["canonical_grams"]
            sqlite_units[row["code"]] = (
                row["name"],
                row["kind"],
                None if grams is None else struct.pack(">d", float(grams)).hex(),
            )
        assert sqlite_units == {
            row["code"]: (
                row["name"],
                row["kind"],
                None if row["grams_hex"] is None else row["grams_hex"].lower(),
            )
            for row in source_units
        }
        assert len(sqlite_units) == 12

        # Every JSON column, including raw_payload, stores canonical compact
        # sorted-key text (and there is real payload text to check).
        json_values_checked = 0
        for table in APP_TABLES:
            column_types = manifest[table]["column_types"]
            for column, kind in column_types.items():
                if kind != "json":
                    continue
                values = conn.execute(
                    f"SELECT {migrate.quote_ident(column)} "
                    f"FROM {migrate.quote_ident(table)} "
                    f"WHERE {migrate.quote_ident(column)} IS NOT NULL"
                ).fetchall()
                for (value,) in values:
                    json_values_checked += 1
                    assert isinstance(value, str)
                    assert migrate.convert_json(value) == value
        assert json_values_checked >= 7

        # _sqlx_migrations bookkeeping row and exact baseline SHA-384 bytes.
        migrations = conn.execute(
            "SELECT version, description, success, checksum FROM _sqlx_migrations"
        ).fetchall()
        assert len(migrations) == 1
        row = migrations[0]
        expected_sha = hashlib.sha384(
            migrate.BASELINE_PATH.read_bytes()
        ).digest()
        assert row["version"] == 1
        assert row["description"] == "baseline"
        assert row["success"] == 1
        assert isinstance(row["checksum"], bytes)
        assert len(row["checksum"]) == 48
        assert row["checksum"] == expected_sha
    finally:
        conn.close()

    # sqlx CLI accepts the migrated file: 1 installed, 0 pending.
    sqlx = shutil.which("sqlx")
    assert sqlx is not None, "sqlx CLI not found in PATH"
    proc = subprocess.run(
        [
            sqlx,
            "migrate",
            "info",
            "--source",
            str(migrate.SQLITE_MIGRATIONS_DIR),
            "--database-url",
            f"sqlite://{target.resolve()}",
        ],
        capture_output=True,
        text=True,
    )
    assert proc.returncode == 0, proc.stderr or proc.stdout
    info_output = proc.stdout + proc.stderr
    assert "installed" in info_output.lower()
    assert "baseline" in info_output
    assert "pending" not in info_output.lower()


def test_determinism_two_runs_produce_identical_reports(
    migration_run: dict[str, Any], tmp_path: Path
) -> None:
    target2 = tmp_path / "second.db"
    assert not target2.exists()
    report2 = migrate.migrate_database(PG_URL, target2)
    assert report2["clean"] is True
    assert target2.is_file()
    first = migration_run["report"]
    volatile = {"migrated_at", "elapsed_seconds"}
    stripped_first = {k: v for k, v in first.items() if k not in volatile}
    stripped_second = {k: v for k, v in report2.items() if k not in volatile}
    assert stripped_first == stripped_second
    first_counts = {
        table: (entry["row_count"], entry["checksum"])
        for table, entry in first["tables"].items()
    }
    second_counts = {
        table: (entry["row_count"], entry["checksum"])
        for table, entry in report2["tables"].items()
    }
    assert first_counts == second_counts


# ─── Synthetic performance ─────────────────────────────────────────────────


class _CountingConnection:
    def __init__(self, conn: sqlite3.Connection):
        self._conn = conn
        self.executemany_calls = 0
        self.execute_calls = 0
        self.transaction_states: set[bool] = set()

    def executemany(self, sql: str, parameters: list[tuple[object, ...]]):
        self.executemany_calls += 1
        self.transaction_states.add(self._conn.in_transaction)
        return self._conn.executemany(sql, parameters)

    def execute(self, sql: str, *args, **kwargs):
        self.execute_calls += 1
        return self._conn.execute(sql, *args, **kwargs)


def test_synthetic_250k_insert_is_batched_in_one_transaction(
    tmp_path: Path,
) -> None:
    db_path = tmp_path / "perf.db"
    conn = sqlite3.connect(str(db_path), isolation_level=None)
    try:
        conn.execute(
            "CREATE TABLE perf_rows ("
            "id INTEGER PRIMARY KEY, amount REAL, label TEXT) STRICT"
        )
        conn.execute("PRAGMA foreign_keys = OFF")
        conn.execute("BEGIN")
        spy = _CountingConnection(conn)
        row_count = 250_000
        rows = (
            {"id": index, "amount": (index % 1000) / 7.0, "label": f"row-{index}"}
            for index in range(row_count)
        )
        started = time.perf_counter()
        inserted = migrate.insert_rows(
            spy,
            "perf_rows",
            ["id", "amount", "label"],
            rows,
            batch_size=migrate.BATCH_SIZE,
        )
        elapsed = time.perf_counter() - started
        assert spy.transaction_states == {True}
        assert conn.in_transaction is True
        conn.execute("COMMIT")
        assert inserted == row_count
        expected_calls = math.ceil(row_count / migrate.BATCH_SIZE)
        assert spy.executemany_calls == expected_calls
        assert spy.executemany_calls <= 250
        assert spy.execute_calls == 0
        assert elapsed < 20.0, f"batched 250k insert took {elapsed:.2f}s"
        assert conn.execute("SELECT COUNT(*) FROM perf_rows").fetchone()[0] == row_count
    finally:
        conn.close()


# ─── Verifier mutation tests ───────────────────────────────────────────────


def _copy_pristine(source: Path, destination: Path) -> Path:
    shutil.copy2(source, destination)
    return destination


def _mutate_and_verify(
    migration_run: dict[str, Any],
    tmp_path: Path,
    mutate: Callable[[sqlite3.Connection], None],
) -> dict[str, Any]:
    mutated = _copy_pristine(migration_run["target"], tmp_path / "mutated.db")
    conn = sqlite3.connect(mutated)
    try:
        mutate(conn)
        conn.commit()
    finally:
        conn.close()
    return migrate.verify_migrated_database(mutated, migration_run["manifest"])


def _assert_failure(report: dict[str, Any], table: str, check: str) -> None:
    assert report["clean"] is False
    assert any(
        failure["table"] == table and failure["check"] == check
        for failure in report["failures"]
    ), f"expected {table}/{check} in {report['failures']!r}"


def test_verifier_accepts_pristine_copy_and_reports_manifest_check(
    migration_run: dict[str, Any], tmp_path: Path
) -> None:
    pristine = _copy_pristine(migration_run["target"], tmp_path / "pristine.db")
    report = migrate.verify_database(
        pristine, manifest_path=MANIFEST_PATH
    )
    assert report["clean"] is True
    assert report["failures"] == []
    assert report["checks"]["manifest"] == {"checked": True, "valid": True}
    assert report["checks"]["schema"]["ok"] is True
    assert report["checks"]["raw_encoding"]["checked"] is False
    assert report["checks"]["seed_validation"] == {"checked": False}


def test_mutation_delete_one_row(
    migration_run: dict[str, Any], tmp_path: Path
) -> None:
    def mutate(conn: sqlite3.Connection) -> None:
        cursor = conn.execute(
            "DELETE FROM api_keys WHERE id = (SELECT id FROM api_keys LIMIT 1)"
        )
        assert cursor.rowcount == 1

    report = _mutate_and_verify(migration_run, tmp_path, mutate)
    _assert_failure(report, "api_keys", "row_count")
    _assert_failure(report, "api_keys", "checksum")


def test_mutation_timestamp_shift_one_microsecond(
    migration_run: dict[str, Any], tmp_path: Path
) -> None:
    def mutate(conn: sqlite3.Connection) -> None:
        cursor = conn.execute(
            "UPDATE identities SET updated_at = updated_at + 1 "
            "WHERE id = (SELECT id FROM identities LIMIT 1)"
        )
        assert cursor.rowcount == 1

    report = _mutate_and_verify(migration_run, tmp_path, mutate)
    _assert_failure(report, "identities", "checksum")
    assert not any(
        failure["table"] == "identities" and failure["check"] == "row_count"
        for failure in report["failures"]
    )


@pytest.mark.parametrize("direction", [math.inf, -math.inf], ids=["plus", "minus"])
def test_mutation_float_one_ulp(
    migration_run: dict[str, Any], tmp_path: Path, direction: float
) -> None:
    def mutate(conn: sqlite3.Connection) -> None:
        row = conn.execute(
            "SELECT rowid, amount FROM food_log_nutrients "
            "WHERE amount IS NOT NULL ORDER BY rowid LIMIT 1"
        ).fetchone()
        assert row is not None
        rowid, amount = row
        changed = math.nextafter(float(amount), direction)
        assert changed != amount
        cursor = conn.execute(
            "UPDATE food_log_nutrients SET amount = ? WHERE rowid = ?",
            (changed, rowid),
        )
        assert cursor.rowcount == 1

    report = _mutate_and_verify(migration_run, tmp_path, mutate)
    _assert_failure(report, "food_log_nutrients", "checksum")


def test_mutation_json_value_change(
    migration_run: dict[str, Any], tmp_path: Path
) -> None:
    def mutate(conn: sqlite3.Connection) -> None:
        row = conn.execute(
            "SELECT rowid, raw_payload FROM import_errors "
            "WHERE raw_payload IS NOT NULL ORDER BY rowid LIMIT 1"
        ).fetchone()
        assert row is not None
        rowid, raw_payload = row
        parsed = json.loads(raw_payload)
        if isinstance(parsed, dict):
            parsed["mutated"] = True
        else:
            parsed = [parsed, "mutated"]
        changed = migrate.convert_json(parsed)
        assert changed is not None and changed != raw_payload
        cursor = conn.execute(
            "UPDATE import_errors SET raw_payload = ? WHERE rowid = ?",
            (changed, rowid),
        )
        assert cursor.rowcount == 1

    report = _mutate_and_verify(migration_run, tmp_path, mutate)
    _assert_failure(report, "import_errors", "checksum")
    assert not any(
        failure["table"] == "import_errors"
        and failure["check"] == "json_canonical_text"
        for failure in report["failures"]
    )


def test_mutation_break_canonical_json_text(
    migration_run: dict[str, Any], tmp_path: Path
) -> None:
    def mutate(conn: sqlite3.Connection) -> None:
        row = conn.execute(
            "SELECT rowid, raw_payload FROM import_errors "
            "WHERE raw_payload IS NOT NULL ORDER BY rowid LIMIT 1"
        ).fetchone()
        assert row is not None
        rowid, raw_payload = row
        parsed = json.loads(raw_payload)
        broken = json.dumps(parsed, sort_keys=False, indent=1)
        assert broken != raw_payload
        cursor = conn.execute(
            "UPDATE import_errors SET raw_payload = ? WHERE rowid = ?",
            (broken, rowid),
        )
        assert cursor.rowcount == 1

    report = _mutate_and_verify(migration_run, tmp_path, mutate)
    _assert_failure(report, "import_errors", "json_canonical_text")
    # The JSON value is semantically unchanged, so the canonical checksum still
    # matches; the canonical-text check itself must catch this mutation.
    assert not any(
        failure["table"] == "import_errors" and failure["check"] == "checksum"
        for failure in report["failures"]
    )


def test_mutation_drop_table(
    migration_run: dict[str, Any], tmp_path: Path
) -> None:
    def mutate(conn: sqlite3.Connection) -> None:
        conn.execute("DROP TABLE staging_product_categories")

    report = _mutate_and_verify(migration_run, tmp_path, mutate)
    _assert_failure(report, "staging_product_categories", "missing_table")
    _assert_failure(report, "staging_product_categories", "schema_table")


def test_mutation_swap_uuid_blob_bytes(
    migration_run: dict[str, Any], tmp_path: Path
) -> None:
    def mutate(conn: sqlite3.Connection) -> None:
        row = conn.execute("SELECT id FROM api_keys ORDER BY id LIMIT 1").fetchone()
        assert row is not None
        original = bytes(row[0])
        assert len(original) == 16
        swapped = bytes([original[1], original[0]]) + original[2:]
        assert swapped != original
        cursor = conn.execute(
            "UPDATE api_keys SET id = ? WHERE id = ?", (swapped, original)
        )
        assert cursor.rowcount == 1

    report = _mutate_and_verify(migration_run, tmp_path, mutate)
    _assert_failure(report, "api_keys", "checksum")
    assert not any(
        failure["table"] == "api_keys" and failure["check"] == "row_count"
        for failure in report["failures"]
    )


# ─── Independent oracle / raw encoding / manifest / seed checks ────────────


def test_verify_source_url_uses_independent_oracle_and_raw_checks(
    migration_run: dict[str, Any],
) -> None:
    report = migrate.verify_database(
        migration_run["target"], source_url=PG_URL
    )
    assert report["clean"] is True
    assert report["failures"] == []
    assert report["source_database"] == "calco_validation"
    assert report["checks"]["source_snapshot"]["mode"] == "pg_export_snapshot"
    assert report["checks"]["source_snapshot"]["used_for_oracle"] is True
    assert report["checks"]["source_snapshot"]["used_for_raw_digests"] is True
    assert report["checks"]["source_snapshot"]["used_for_copy"] is False
    assert report["checks"]["raw_encoding"]["checked"] is True
    assert report["checks"]["raw_encoding"]["ok"] is True
    assert report["checks"]["seed_validation"]["ok"] is True
    assert report["checks"]["manifest"] == {"checked": False, "valid": True}


def test_m2_millisecond_timestamp_projection_fails_without_manifest(
    tmp_path: Path,
    pg_ready: bool,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    original_projection = migrate.projection_expression

    def milliseconds_projection(column: str, kind: str) -> str:
        if kind == "timestamp":
            quoted = migrate.quote_ident(column)
            return f"(extract(epoch FROM {quoted}) * 1000)::bigint"
        return original_projection(column, kind)

    monkeypatch.setattr(
        migrate, "projection_expression", milliseconds_projection
    )
    target = tmp_path / "m2-ms.db"
    report_path = tmp_path / "m2-ms-report.json"
    with pytest.raises(migrate.MigrationVerificationError) as exc:
        migrate.migrate_database(
            PG_URL, target, report_path=report_path
        )
    report = exc.value.report
    assert not target.exists()
    assert report_path.is_file()
    assert report["clean"] is False
    assert report["checks"]["manifest"]["checked"] is False
    failures = report["failures"]
    assert any(
        failure["table"] == "identities"
        and failure["check"] == "checksum"
        for failure in failures
    )
    assert any(
        failure["table"] == "identities"
        and failure["check"] == "raw_timestamp_digest"
        for failure in failures
    )


def test_m4_dropped_column_projection_fails_without_manifest(
    tmp_path: Path,
    pg_ready: bool,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    original_build = migrate.build_copy_select

    def dropped_column_build(
        table: str, column_specs: list[tuple[str, str]]
    ) -> str:
        if table != "products":
            return original_build(table, column_specs)
        projections = []
        for column, kind in column_specs:
            expression = (
                "NULL::text"
                if column == "brand"
                else migrate.projection_expression(column, kind)
            )
            projections.append(
                f"{expression} AS {migrate.quote_ident(column)}"
            )
        return (
            f"SELECT {', '.join(projections)} "
            f"FROM {migrate.quote_ident(table)}"
        )

    monkeypatch.setattr(migrate, "build_copy_select", dropped_column_build)
    target = tmp_path / "m4-null.db"
    with pytest.raises(migrate.MigrationVerificationError) as exc:
        migrate.migrate_database(PG_URL, target)
    report = exc.value.report
    assert not target.exists()
    assert report["clean"] is False
    assert report["checks"]["manifest"]["checked"] is False
    assert any(
        failure["table"] == "products"
        and failure["check"] == "checksum"
        for failure in report["failures"]
    )


def test_symmetric_uuid_byte_reversal_fails_raw_encoding_check(
    tmp_path: Path,
    pg_ready: bool,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    original_convert_uuid = migrate.convert_uuid

    def reversed_writer(value: object) -> bytes | None:
        converted = original_convert_uuid(value)
        return None if converted is None else converted[::-1]

    original_canonical_uuid = canonical.canonical_uuid

    def reversed_reader(value: object) -> str:
        if isinstance(value, bytes) and len(value) == 16:
            return original_canonical_uuid(value[::-1])
        return original_canonical_uuid(value)  # type: ignore[arg-type]

    monkeypatch.setattr(migrate, "convert_uuid", reversed_writer)
    monkeypatch.setattr(canonical, "canonical_uuid", reversed_reader)
    target = tmp_path / "reversed-uuid.db"
    with pytest.raises(migrate.MigrationVerificationError) as exc:
        migrate.migrate_database(PG_URL, target)
    report = exc.value.report
    assert not target.exists()
    assert report["clean"] is False
    # The symmetric canonical reader hides the UUID corruption from the
    # typed-checksum path; the raw BLOB-vs-Postgres digest must catch it.
    assert not any(
        failure["table"] == "identities"
        and failure["check"] == "checksum"
        for failure in report["failures"]
    )
    assert any(
        failure["table"] == "identities"
        and failure["check"] == "raw_uuid_digest"
        for failure in report["failures"]
    )


def _write_tampered_manifest(tmp_path: Path) -> Path:
    data = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    data["tables"]["food_logs"]["checksum"] = "0" * 64
    path = tmp_path / "tampered-manifest.json"
    path.write_text(json.dumps(data), encoding="utf-8")
    return path


def _assert_tampered_manifest_report(
    report: dict[str, Any], target: Path, report_path: Path
) -> None:
    assert not target.exists()
    assert report_path.is_file()
    written = json.loads(report_path.read_text(encoding="utf-8"))
    assert written["clean"] is False
    assert written["checks"]["manifest"] == {
        "checked": True,
        "valid": False,
    }
    assert any(
        failure["table"] == "food_logs"
        and failure["check"] == "manifest_checksum"
        for failure in written["failures"]
    )
    assert report["clean"] is False


def test_tampered_manifest_direct_fails_without_target_and_writes_report(
    tmp_path: Path, pg_ready: bool
) -> None:
    tampered = _write_tampered_manifest(tmp_path)
    target = tmp_path / "tampered-direct.db"
    report_path = tmp_path / "tampered-direct-report.json"
    with pytest.raises(migrate.MigrationVerificationError) as exc:
        migrate.migrate_database(
            PG_URL,
            target,
            manifest_path=tampered,
            report_path=report_path,
        )
    _assert_tampered_manifest_report(exc.value.report, target, report_path)


def test_tampered_manifest_cli_fails_without_target_and_writes_report(
    tmp_path: Path,
    pg_ready: bool,
    capsys: pytest.CaptureFixture[str],
) -> None:
    tampered = _write_tampered_manifest(tmp_path)
    target = tmp_path / "tampered-cli.db"
    report_path = tmp_path / "tampered-cli-report.json"
    rc = migrate.main(
        [
            "migrate",
            "--source-url",
            PG_URL,
            "--target",
            str(target),
            "--manifest",
            str(tampered),
            "--report",
            str(report_path),
        ]
    )
    assert rc == 1
    _assert_tampered_manifest_report(
        json.loads(capsys.readouterr().out),
        target,
        report_path,
    )


def test_missing_baseline_seed_code_fails_structured(
    tmp_path: Path,
    pg_ready: bool,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    original_fetch = migrate.fetch_source_seed_codes

    def missing_added_sugar(
        source_url: str, snapshot_id: str
    ) -> dict[str, list[str]]:
        codes = original_fetch(source_url, snapshot_id)
        return {
            "units": list(codes["units"]),
            "nutrients": [
                code
                for code in codes["nutrients"]
                if code != "ADDED_SUGAR_G"
            ],
        }

    monkeypatch.setattr(
        migrate, "fetch_source_seed_codes", missing_added_sugar
    )
    target = tmp_path / "missing-seed.db"
    report_path = tmp_path / "missing-seed-report.json"
    with pytest.raises(migrate.MigrationVerificationError) as exc:
        migrate.migrate_database(
            PG_URL, target, report_path=report_path
        )
    report = exc.value.report
    assert not target.exists()
    assert report_path.is_file()
    assert report["clean"] is False
    assert report["checks"]["seed_validation"]["ok"] is False
    assert report["checks"]["seed_validation"][
        "missing_baseline_nutrients"
    ] == ["ADDED_SUGAR_G"]
    assert report["checks"]["seed_validation"]["extra_source_units"] == []
    assert report["checks"]["seed_validation"][
        "extra_source_nutrients"
    ] == []
    assert any(
        failure["table"] == "nutrients"
        and failure["check"] == "seed_missing_code"
        and "ADDED_SUGAR_G" in failure["message"]
        for failure in report["failures"]
    )


def test_migration_conversion_valueerror_becomes_structured_failure(
    tmp_path: Path,
    pg_ready: bool,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    def bad_timestamp(_value: object) -> int:
        raise ValueError("infinity timestamp")

    monkeypatch.setattr(migrate, "convert_timestamp", bad_timestamp)
    target = tmp_path / "setup-valueerror.db"
    report_path = tmp_path / "setup-valueerror-report.json"
    rc = migrate.main(
        [
            "migrate",
            "--source-url",
            PG_URL,
            "--target",
            str(target),
            "--report",
            str(report_path),
        ]
    )
    assert rc == 1
    assert not target.exists()
    assert report_path.is_file()
    written = json.loads(report_path.read_text(encoding="utf-8"))
    assert written["clean"] is False
    assert written["checks"]["migration_setup"]["ok"] is False
    assert written["checks"]["manifest"] == {
        "checked": False,
        "valid": True,
    }
    assert any(
        failure["check"] == "migration_setup"
        and "ValueError: infinity timestamp" in failure["message"]
        for failure in written["failures"]
    )
    stdout_report = json.loads(capsys.readouterr().out)
    assert stdout_report["clean"] is False


def test_migration_file_not_found_and_typeerror_become_structured_failures(
    tmp_path: Path,
    pg_ready: bool,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    target = tmp_path / "setup-fnf.db"
    report_path = tmp_path / "setup-fnf-report.json"
    with pytest.raises(migrate.MigrationVerificationError) as exc:
        migrate.migrate_database(
            PG_URL,
            target,
            baseline_path=tmp_path / "missing-baseline.sql",
            report_path=report_path,
        )
    report = exc.value.report
    assert not target.exists()
    assert report_path.is_file()
    written = json.loads(report_path.read_text(encoding="utf-8"))
    assert written["clean"] is False
    assert any(
        failure["check"] == "migration_setup"
        and "FileNotFoundError" in failure["message"]
        for failure in written["failures"]
    )

    monkeypatch.setattr(
        migrate,
        "validate_source_seeds",
        lambda *_args, **_kwargs: (_ for _ in ()).throw(
            TypeError("bad seed setup type")
        ),
    )
    target2 = tmp_path / "setup-typeerror.db"
    report_path2 = tmp_path / "setup-typeerror-report.json"
    with pytest.raises(migrate.MigrationVerificationError) as exc2:
        migrate.migrate_database(
            PG_URL, target2, report_path=report_path2
        )
    report2 = exc2.value.report
    assert not target2.exists()
    assert report_path2.is_file()
    written2 = json.loads(report_path2.read_text(encoding="utf-8"))
    assert written2["clean"] is False
    assert any(
        failure["check"] == "migration_setup"
        and "TypeError: bad seed setup type" in failure["message"]
        for failure in written2["failures"]
    )
