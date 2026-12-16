#!/usr/bin/env python3
"""One-off PostgreSQL -> SQLite migrator for the CalCo SQLite switch.

The source is read through read-only psql sessions using lossless COPY
projections (UUID bytes, exact integer microseconds, binary64 bits, dates as
YYYY-MM-DD, JSON text for canonicalisation). The target is always a fresh
SQLite file created from ``backend/migrations/sqlite`` through ``sqlx migrate
run`` so its ``_sqlx_migrations`` row/checksum matches the baseline bytes.

Usage (from tools/sqlite_switch):

    uv run python migrate.py migrate --source-url <postgres-url> --target <new.db>
    uv run python migrate.py verify --sqlite <db> --manifest manifest.json
    uv run python migrate.py verify --sqlite <db> --source-url <postgres-url>

Only ``calco_validation`` is accepted as a source by default. A production
cutover source needs an explicit ``--allow-source-database=<name>``; the dev
database ``calco`` is never accepted.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import re
import select
import shutil
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from datetime import date, datetime, timezone
from pathlib import Path
from typing import Any, Iterable, Iterator, Mapping, Sequence

import freeze
from canonical import (
    canonical_amount,
    canonical_row_typed,
    canonical_uuid,
    table_checksum,
)
from db_guard import DbGuardError, require_migration_source
from pgtools import (
    APP_TABLES,
    PgToolsError,
    psql_binary,
    psql_env,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
SQLITE_MIGRATIONS_DIR = REPO_ROOT / "backend" / "migrations" / "sqlite"
BASELINE_PATH = SQLITE_MIGRATIONS_DIR / "0001_baseline.sql"
DEFAULT_VALIDATION_DB_URL = "postgres://calco:calco@localhost:5432/calco_validation"

REPORT_FORMAT_VERSION = 1
BATCH_SIZE = 1000

# FK-safe topological order. Kept explicit rather than derived so a schema
# change must be reviewed here, and tested against the real FK graph.
MIGRATION_TABLE_ORDER: tuple[str, ...] = (
    "identities",
    "nutrients",
    "units",
    "user_profiles",
    "sessions",
    "auth_audit_events",
    "api_keys",
    "products",
    "product_categories",
    "product_servings",
    "product_nutrients",
    "meals",
    "meal_components",
    "food_logs",
    "food_log_nutrients",
    "goal_target_versions",
    "diary_preferences",
    "diary_preference_meal_slots",
    "imports",
    "import_errors",
    "staging_products",
    "staging_product_nutrients",
    "staging_product_servings",
    "staging_product_categories",
)

# The baseline seeds these two tables. Their rows are cleared and replaced with
# the source rows so source UUIDs/timestamps survive (no deterministic UUIDv5
# nutrient ids remain in the migrated file).
SEED_TABLES: tuple[str, ...] = ("nutrients", "units")

# PostgreSQL information_schema data_type -> canonical logical kind.
TYPE_TO_KIND: dict[str, str] = {
    "uuid": "uuid",
    "timestamp with time zone": "timestamp",
    "date": "date",
    "double precision": "float",
    "integer": "int",
    "bigint": "int",
    "smallint": "int",
    "text": "text",
    "character varying": "text",
    "jsonb": "json",
    "json": "json",
}

SQLITE_TYPE_FOR_KIND: dict[str, str] = {
    "uuid": "BLOB",
    "timestamp": "INTEGER",
    "date": "TEXT",
    "float": "REAL",
    "int": "INTEGER",
    "text": "TEXT",
    "json": "TEXT",
}

READONLY_COPY_PREAMBLE = "SET default_transaction_read_only=on;\n"

_DATE_STRICT = re.compile(r"^\d{4}-\d{2}-\d{2}$")
_HEX16 = re.compile(r"^[0-9a-fA-F]{16}$")
_DECIMAL_INT = re.compile(r"^-?[0-9]+$")
_EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)


class MigrateError(RuntimeError):
    """Migration/verification error (not a guard refusal)."""


class MigrationVerificationError(MigrateError):
    """Post-copy verification failed; carries the structured report."""

    def __init__(self, report: dict[str, Any]):
        self.report = report
        failures = report.get("failures", [])
        super().__init__(
            f"migration verification failed with {len(failures)} failure(s)"
        )


# ─── Pure converters ────────────────────────────────────────────────────────


def _datetime_to_us(value: datetime) -> int:
    if not isinstance(value, datetime):
        raise TypeError(f"timestamp must be datetime, got {type(value).__name__}")
    if value.tzinfo is None or value.utcoffset() is None:
        raise ValueError("timestamp must be timezone-aware; refusing local time")
    utc = value.astimezone(timezone.utc)
    delta = utc - _EPOCH
    return (delta.days * 86400 + delta.seconds) * 1_000_000 + delta.microseconds


_TS_MIN_US = _datetime_to_us(datetime.min.replace(tzinfo=timezone.utc))
_TS_MAX_US = _datetime_to_us(datetime.max.replace(tzinfo=timezone.utc))


def convert_uuid(value: str | bytes | Any) -> bytes | None:
    """Convert a PostgreSQL UUID representation to 16 raw bytes; NULL stays NULL."""
    if value is None:
        return None
    if isinstance(value, bytes):
        if len(value) != 16:
            raise ValueError(f"UUID bytes must be exactly 16 bytes, got {len(value)}")
        return value
    if isinstance(value, (bytearray, memoryview)):
        raise TypeError(f"UUID must be str or 16-byte bytes, got {type(value).__name__}")
    if isinstance(value, str):
        canonical = canonical_uuid(value)
        return bytes.fromhex(canonical.replace("-", ""))
    raise TypeError(f"UUID must be str or 16-byte bytes, got {type(value).__name__}")


def convert_timestamp(value: int | datetime | None) -> int | None:
    """Convert an aware datetime or integer microseconds to signed epoch µs."""
    if value is None:
        return None
    if isinstance(value, bool):
        raise TypeError("timestamp must not be bool")
    if isinstance(value, datetime):
        if value.tzinfo is None or value.utcoffset() is None:
            raise ValueError("timestamp must be timezone-aware; refusing local time")
        return _datetime_to_us(value)
    if isinstance(value, int):
        if value < _TS_MIN_US or value > _TS_MAX_US:
            raise ValueError(
                f"timestamp microseconds out of Python datetime range: {value!r}"
            )
        return value
    raise TypeError(
        f"timestamp must be int microseconds or aware datetime, got "
        f"{type(value).__name__}"
    )


def convert_float(value: str | float | int | None) -> float | None:
    """Decode a ``float8send`` hex string (or number) into an exact binary64."""
    if value is None:
        return None
    if isinstance(value, bool):
        raise TypeError("float must not be bool")
    if isinstance(value, str):
        if not _HEX16.fullmatch(value):
            raise ValueError(
                f"float8 hex must be exactly 16 hexadecimal characters, got {value!r}"
            )
        number = struct.unpack(">d", bytes.fromhex(value))[0]
    elif isinstance(value, (int, float)):
        try:
            number = float(value)
        except OverflowError as exc:
            raise ValueError(f"float out of range: {value!r}") from exc
    else:
        raise TypeError(
            f"float must be 16-char hex string or number, got {type(value).__name__}"
        )
    if not math.isfinite(number):
        raise ValueError(f"non-finite float is not supported: {number!r}")
    return number


def _reject_json_constant(token: str) -> Any:
    raise ValueError(f"invalid JSON constant {token!r}")


def _parse_json_float(token: str) -> float:
    number = float(token)
    if not math.isfinite(number):
        raise ValueError(f"JSON number is not finite: {token!r}")
    return number


def convert_json(value: str | Mapping[str, Any] | list[Any] | None) -> str | None:
    """Parse JSON text/value and re-serialise as compact sorted-key canonical text."""
    if value is None:
        return None
    if isinstance(value, str):
        try:
            parsed: Any = json.loads(
                value,
                parse_constant=_reject_json_constant,
                parse_float=_parse_json_float,
            )
        except json.JSONDecodeError as exc:
            raise ValueError(f"invalid JSON text: {exc}") from exc
    elif isinstance(value, (dict, list)):
        parsed = value
    else:
        raise TypeError(
            f"json value must be text, dict, or list, got {type(value).__name__}"
        )
    try:
        return json.dumps(
            parsed,
            sort_keys=True,
            separators=(",", ":"),
            ensure_ascii=False,
            allow_nan=False,
        )
    except (TypeError, ValueError) as exc:
        raise ValueError(f"cannot canonicalise JSON value: {exc}") from exc


def convert_date(value: str | date | None) -> str | None:
    """Validate/normalise a date to fixed ``YYYY-MM-DD`` text."""
    if value is None:
        return None
    if isinstance(value, datetime):
        raise TypeError("date column requires date or YYYY-MM-DD string, got datetime")
    if isinstance(value, date):
        return value.isoformat()
    if isinstance(value, str):
        if not _DATE_STRICT.fullmatch(value):
            raise ValueError(f"date must be YYYY-MM-DD, got {value!r}")
        try:
            date.fromisoformat(value)
        except ValueError as exc:
            raise ValueError(f"invalid calendar date: {value!r}") from exc
        return value
    raise TypeError(
        f"date must be date or YYYY-MM-DD string, got {type(value).__name__}"
    )


def convert_text(value: str | None) -> str | None:
    """Validate PostgreSQL text: reject NUL instead of truncating; keep empty."""
    if value is None:
        return None
    if not isinstance(value, str):
        raise TypeError(f"text value must be str, got {type(value).__name__}")
    if "\x00" in value:
        raise ValueError("text value contains NUL byte")
    return value


def convert_int(value: str | int | None) -> int | None:
    """Parse/validate a signed 64-bit integer."""
    if value is None:
        return None
    if isinstance(value, bool):
        raise TypeError("int value must not be bool")
    if isinstance(value, int):
        number = value
    elif isinstance(value, str):
        if not _DECIMAL_INT.fullmatch(value):
            raise ValueError(f"invalid integer text: {value!r}")
        number = int(value, 10)
    else:
        raise TypeError(f"int value must be str or int, got {type(value).__name__}")
    if number < -(2**63) or number > 2**63 - 1:
        raise ValueError(f"integer out of signed 64-bit range: {number!r}")
    return number


def convert_field(kind: str, raw: str | None) -> Any:
    """Convert one parsed COPY text field according to its logical column kind."""
    if raw is None:
        return None
    if kind == "uuid":
        return convert_uuid(raw)
    if kind == "timestamp":
        return convert_timestamp(convert_int(raw))
    if kind == "float":
        return convert_float(raw)
    if kind == "json":
        return convert_json(raw)
    if kind == "date":
        return convert_date(raw)
    if kind == "text":
        return convert_text(raw)
    if kind == "int":
        return convert_int(raw)
    raise MigrateError(f"unknown logical column kind: {kind!r}")


# ─── COPY text parsing ──────────────────────────────────────────────────────


def parse_copy_field(raw: str) -> str | None:
    """Decode one PostgreSQL COPY text field; ``\\N`` is SQL NULL."""
    if raw == r"\N":
        return None
    out: list[str] = []
    i = 0
    length = len(raw)
    simple = {
        "b": "\b",
        "f": "\f",
        "n": "\n",
        "r": "\r",
        "t": "\t",
        "v": "\v",
        "\\": "\\",
    }
    while i < length:
        ch = raw[i]
        if ch != "\\":
            out.append(ch)
            i += 1
            continue
        if i + 1 >= length:
            raise MigrateError("dangling backslash in COPY field")
        nxt = raw[i + 1]
        if nxt in simple:
            out.append(simple[nxt])
            i += 2
            continue
        if nxt in "01234567":
            j = i + 1
            digits = ""
            while j < length and len(digits) < 3 and raw[j] in "01234567":
                digits += raw[j]
                j += 1
            out.append(chr(int(digits, 8)))
            i = j
            continue
        if nxt == "x":
            j = i + 2
            digits = ""
            while (
                j < length
                and len(digits) < 2
                and raw[j] in "0123456789abcdefABCDEF"
            ):
                digits += raw[j]
                j += 1
            if not digits:
                raise MigrateError("invalid hex escape in COPY field")
            out.append(chr(int(digits, 16)))
            i = j
            continue
        raise MigrateError(f"invalid COPY escape \\{nxt}")
    return "".join(out)


def _parse_copy_line(
    line: str, columns: Sequence[str], line_no: int = 1
) -> dict[str, str | None]:
    column_list = list(columns)
    parts = line.split("\t")
    if len(parts) != len(column_list):
        raise MigrateError(
            f"COPY row {line_no}: expected {len(column_list)} fields, "
            f"got {len(parts)}"
        )
    return {
        column: parse_copy_field(part)
        for column, part in zip(column_list, parts)
    }


def parse_copy_text(
    data: bytes, columns: Sequence[str]
) -> list[dict[str, str | None]]:
    """Parse PostgreSQL COPY (text format) output into raw field dicts."""
    if not isinstance(data, (bytes, bytearray)):
        raise TypeError("COPY data must be bytes")
    try:
        text = bytes(data).decode("utf-8")
    except UnicodeDecodeError as exc:
        raise MigrateError(f"COPY output is not valid UTF-8: {exc}") from exc
    if text == "":
        return []
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    return [
        _parse_copy_line(line, columns, line_no)
        for line_no, line in enumerate(lines, start=1)
    ]


# ─── Source projection / read-only COPY ─────────────────────────────────────


def quote_ident(name: str) -> str:
    return '"' + name.replace('"', '""') + '"'


def projection_expression(column: str, kind: str) -> str:
    quoted = quote_ident(column)
    if kind == "uuid":
        return f"encode(uuid_send({quoted}), 'hex')"
    if kind == "timestamp":
        return f"(extract(epoch FROM {quoted}) * 1000000)::bigint"
    if kind == "float":
        return f"encode(float8send({quoted}), 'hex')"
    if kind == "date":
        return f"to_char({quoted}, 'YYYY-MM-DD')"
    if kind == "json":
        return f"({quoted})::text"
    if kind in ("int", "text"):
        return quoted
    raise MigrateError(f"unknown logical column kind: {kind!r}")


def build_copy_select(
    table: str, column_specs: Sequence[tuple[str, str]]
) -> str:
    if table not in MIGRATION_TABLE_ORDER:
        raise MigrateError(f"refusing unknown migration table: {table!r}")
    if not column_specs:
        raise MigrateError(f"table {table!r} has no columns to copy")
    projections = [
        f"{projection_expression(column, kind)} AS {quote_ident(column)}"
        for column, kind in column_specs
    ]
    return f"SELECT {', '.join(projections)} FROM {quote_ident(table)}"


_SNAPSHOT_ID_RE = re.compile(r"^[0-9A-Fa-f-]+$")
_SNAPSHOT_SENTINEL = "CALCO_PHASE5_SNAPSHOT_READY"
SNAPSHOT_ISOLATION = "REPEATABLE READ READ ONLY"
SNAPSHOT_MODE = "pg_export_snapshot"


def _validate_snapshot_id(snapshot_id: str) -> str:
    if not isinstance(snapshot_id, str) or not _SNAPSHOT_ID_RE.fullmatch(snapshot_id):
        raise MigrateError(f"invalid PostgreSQL snapshot id: {snapshot_id!r}")
    return snapshot_id


def build_snapshot_script(snapshot_id: str, body: str) -> str:
    """Wrap one read-only query/COPY body in an exported snapshot transaction."""
    snapshot = _validate_snapshot_id(snapshot_id)
    cleaned = body.strip()
    if not cleaned:
        raise MigrateError("snapshot script body must not be empty")
    if not cleaned.endswith(";"):
        cleaned += ";"
    return (
        READONLY_COPY_PREAMBLE
        + "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\n"
        + f"SET TRANSACTION SNAPSHOT '{snapshot}';\n"
        + cleaned
        + "\nCOMMIT;\n"
    )


DEFAULT_SNAPSHOT_STARTUP_TIMEOUT = 15.0
_SNAPSHOT_READ_CHUNK_SIZE = 65536


class SourceSnapshot:
    """Keep one exported repeatable-read, read-only Postgres snapshot open.

    The psql process uses binary unbuffered pipes and this class owns the byte
    buffer, so multiple lines arriving in one read (snapshot id + sentinel)
    are never stranded in a higher-level text buffer while select() waits.
    """

    def __init__(
        self,
        source_url: str,
        *,
        startup_timeout: float = DEFAULT_SNAPSHOT_STARTUP_TIMEOUT,
    ):
        if (
            isinstance(startup_timeout, bool)
            or not isinstance(startup_timeout, (int, float))
            or not math.isfinite(float(startup_timeout))
            or float(startup_timeout) <= 0
        ):
            raise ValueError("snapshot startup_timeout must be positive and finite")
        self.source_url = source_url
        self.startup_timeout = float(startup_timeout)
        self.snapshot_id: str | None = None
        self._proc: subprocess.Popen[bytes] | None = None
        self._buffer = bytearray()

    def __enter__(self) -> "SourceSnapshot":
        self._proc = subprocess.Popen(
            [
                psql_binary(),
                self.source_url,
                "-X",
                "-q",
                "-A",
                "-t",
                "-v",
                "ON_ERROR_STOP=1",
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
            env=psql_env(readonly=True),
        )
        self._buffer = bytearray()
        try:
            self._send("SET default_transaction_read_only=on;")
            self._send("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;")
            self._send("SELECT pg_export_snapshot();")
            self._send(f"SELECT '{_SNAPSHOT_SENTINEL}';")
            lines = self._read_until_sentinel(self.startup_timeout)
            nonempty = [line for line in lines if line != ""]
            if len(nonempty) != 1:
                raise MigrateError(
                    f"unexpected pg_export_snapshot output: {lines!r}"
                )
            self.snapshot_id = _validate_snapshot_id(nonempty[0])
            return self
        except BaseException:
            self._abort()
            raise

    def _send(self, sql: str) -> None:
        assert self._proc is not None and self._proc.stdin is not None
        try:
            self._proc.stdin.write((sql + "\n").encode("utf-8"))
            self._proc.stdin.flush()
        except (BrokenPipeError, OSError) as exc:
            raise MigrateError(
                "PostgreSQL snapshot session closed unexpectedly"
            ) from exc

    def _stderr_text(self) -> str:
        proc = self._proc
        if proc is None or proc.stderr is None:
            return ""
        try:
            data = proc.stderr.read()
        except OSError:
            return ""
        if isinstance(data, bytes):
            return data.decode("utf-8", "replace").strip()
        return str(data).strip()

    def _read_until_sentinel(self, timeout: float) -> list[str]:
        proc = self._proc
        if proc is None or proc.stdout is None:
            raise MigrateError("snapshot process is not running")
        fd = proc.stdout.fileno()
        lines: list[str] = []
        deadline = time.monotonic() + timeout
        while True:
            newline_index = self._buffer.find(b"\n")
            if newline_index != -1:
                raw_line = bytes(self._buffer[:newline_index])
                del self._buffer[: newline_index + 1]
                if raw_line.endswith(b"\r"):
                    raw_line = raw_line[:-1]
                try:
                    line = raw_line.decode("utf-8")
                except UnicodeDecodeError as exc:
                    raise MigrateError(
                        f"snapshot output is not valid UTF-8: {exc}"
                    ) from exc
                if line == _SNAPSHOT_SENTINEL:
                    return lines
                lines.append(line)
                continue
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise MigrateError(
                    f"timed out exporting PostgreSQL snapshot after "
                    f"{timeout:g}s"
                )
            ready, _, _ = select.select(
                [fd], [], [], min(remaining, 0.25)
            )
            if not ready:
                if proc.poll() is not None:
                    rc = proc.wait()
                    err = self._stderr_text()
                    raise MigrateError(
                        f"PostgreSQL snapshot session exited ({rc}): {err}"
                    )
                continue
            chunk = os.read(fd, _SNAPSHOT_READ_CHUNK_SIZE)
            if not chunk:
                rc = proc.wait()
                err = self._stderr_text()
                raise MigrateError(
                    f"PostgreSQL snapshot session ended early ({rc}): {err}"
                )
            self._buffer.extend(chunk)

    def _abort(self) -> None:
        proc = self._proc
        if proc is None:
            return
        try:
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.close()
        except OSError:
            pass
        try:
            proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        if proc.stdout:
            proc.stdout.close()
        if proc.stderr:
            proc.stderr.close()
        self._proc = None

    def close(self) -> None:
        proc = self._proc
        if proc is None:
            return
        try:
            if proc.stdin and not proc.stdin.closed:
                try:
                    self._send("ROLLBACK;")
                except MigrateError:
                    pass
                proc.stdin.close()
        except OSError:
            pass
        try:
            rc = proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            rc = proc.wait()
        stderr = self._stderr_text()
        if proc.stderr:
            proc.stderr.close()
        if proc.stdout:
            proc.stdout.close()
        self._proc = None
        if rc != 0:
            raise MigrateError(
                f"PostgreSQL snapshot session failed ({rc}): {stderr}"
            )

    def __exit__(self, exc_type, exc, tb) -> None:
        try:
            self.close()
        except MigrateError:
            if exc_type is None:
                raise


def open_source_snapshot(
    source_url: str,
    *,
    startup_timeout: float = DEFAULT_SNAPSHOT_STARTUP_TIMEOUT,
) -> SourceSnapshot:
    return SourceSnapshot(source_url, startup_timeout=startup_timeout)


def _run_snapshot_body(
    source_url: str, snapshot_id: str, body: str
) -> bytes:
    script = build_snapshot_script(snapshot_id, body)
    proc = subprocess.run(
        [
            psql_binary(),
            source_url,
            "-X",
            "-q",
            "-A",
            "-t",
            "-v",
            "ON_ERROR_STOP=1",
            "-f",
            "-",
        ],
        input=script.encode("utf-8"),
        capture_output=True,
        env=psql_env(readonly=True),
    )
    if proc.returncode != 0:
        stderr = (proc.stderr or b"").decode("utf-8", "replace").strip()
        raise MigrateError(
            f"read-only snapshot query failed ({proc.returncode}): {stderr}"
        )
    return proc.stdout


def run_snapshot_query_text(
    source_url: str, snapshot_id: str, sql: str
) -> str:
    body = sql.strip()
    if not body.endswith(";"):
        body += ";"
    data = _run_snapshot_body(source_url, snapshot_id, body)
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise MigrateError(f"snapshot query output is not valid UTF-8: {exc}") from exc


@contextmanager
def stream_snapshot_lines(
    source_url: str, snapshot_id: str, body: str
) -> Iterator[Iterator[str]]:
    """Stream psql stdout lines from a snapshot-pinned read-only query/COPY."""
    script = build_snapshot_script(snapshot_id, body)
    stderr_file = tempfile.TemporaryFile()
    proc = subprocess.Popen(
        [
            psql_binary(),
            source_url,
            "-X",
            "-q",
            "-A",
            "-t",
            "-v",
            "ON_ERROR_STOP=1",
            "-f",
            "-",
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=stderr_file,
        env=psql_env(readonly=True),
    )

    def _lines() -> Iterator[str]:
        try:
            assert proc.stdin is not None and proc.stdout is not None
            try:
                proc.stdin.write(script.encode("utf-8"))
                proc.stdin.flush()
            except (BrokenPipeError, OSError) as exc:
                raise MigrateError(
                    "read-only snapshot stream closed while sending query"
                ) from exc
            try:
                proc.stdin.close()
            except OSError:
                pass
            for raw_line in proc.stdout:
                if raw_line.endswith(b"\n"):
                    raw_line = raw_line[:-1]
                if raw_line.endswith(b"\r"):
                    raw_line = raw_line[:-1]
                try:
                    yield raw_line.decode("utf-8")
                except UnicodeDecodeError as exc:
                    raise MigrateError(
                        f"snapshot stream output is not valid UTF-8: {exc}"
                    ) from exc
            rc = proc.wait()
            if rc != 0:
                stderr_file.seek(0)
                stderr = stderr_file.read().decode(
                    "utf-8", "replace"
                ).strip()
                raise MigrateError(
                    f"read-only snapshot stream failed ({rc}): {stderr}"
                )
        finally:
            if proc.poll() is None:
                try:
                    proc.kill()
                except OSError:
                    pass
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    pass
            if proc.stdin and not proc.stdin.closed:
                try:
                    proc.stdin.close()
                except OSError:
                    pass
            if proc.stdout:
                try:
                    proc.stdout.close()
                except OSError:
                    pass

    generator = _lines()
    try:
        yield generator
    finally:
        generator.close()
        stderr_file.close()


def build_copy_script(select_sql: str, snapshot_id: str) -> str:
    if not select_sql.lstrip().upper().startswith("SELECT "):
        raise MigrateError("COPY helper only accepts a SELECT projection")
    return build_snapshot_script(snapshot_id, f"COPY ({select_sql}) TO STDOUT;")


def run_copy_query(
    source_url: str, select_sql: str, snapshot_id: str
) -> bytes:
    """Run a snapshot-pinned read-only ``COPY (SELECT ...) TO STDOUT``."""
    script = build_copy_script(select_sql, snapshot_id)
    proc = subprocess.run(
        [
            psql_binary(),
            source_url,
            "-X",
            "-q",
            "-A",
            "-t",
            "-v",
            "ON_ERROR_STOP=1",
            "-f",
            "-",
        ],
        input=script.encode("utf-8"),
        capture_output=True,
        env=psql_env(readonly=True),
    )
    if proc.returncode != 0:
        stderr = (proc.stderr or b"").decode("utf-8", "replace").strip()
        raise MigrateError(
            f"read-only COPY query failed ({proc.returncode}): {stderr}"
        )
    return proc.stdout


def fetch_source_schema(
    source_url: str, snapshot_id: str
) -> dict[str, list[tuple[str, str]]]:
    """Read the 24 app tables' column order/types from Postgres (read-only)."""
    table_list = ", ".join("'" + table + "'" for table in APP_TABLES)
    sql = (
        "SELECT table_name || '|' || column_name || '|' || data_type "
        "FROM information_schema.columns "
        "WHERE table_schema = 'public' "
        f"AND table_name IN ({table_list}) "
        "ORDER BY table_name, ordinal_position"
    )
    output = run_snapshot_query_text(source_url, snapshot_id, sql)
    schema: dict[str, list[tuple[str, str]]] = {}
    for line in output.splitlines():
        if line == "":
            continue
        parts = line.split("|")
        if len(parts) != 3:
            raise MigrateError(f"malformed source column row: {line!r}")
        table, column, data_type = parts
        kind = TYPE_TO_KIND.get(data_type)
        if kind is None:
            raise MigrateError(
                f"unsupported source column type for {table}.{column}: {data_type!r}"
            )
        schema.setdefault(table, []).append((column, kind))
    missing = [table for table in APP_TABLES if table not in schema]
    if missing:
        raise MigrateError(f"source is missing app tables: {', '.join(missing)}")
    extra = sorted(set(schema) - set(APP_TABLES))
    if extra:
        raise MigrateError(f"unexpected source tables: {', '.join(extra)}")
    return {table: schema[table] for table in MIGRATION_TABLE_ORDER}


def iter_copy_rows(
    source_url: str,
    table: str,
    column_specs: Sequence[tuple[str, str]],
    snapshot_id: str,
) -> Iterator[dict[str, Any]]:
    select_sql = build_copy_select(table, column_specs)
    columns = [column for column, _kind in column_specs]
    body = f"COPY ({select_sql}) TO STDOUT;"
    with stream_snapshot_lines(source_url, snapshot_id, body) as lines:
        for line_no, line in enumerate(lines, start=1):
            raw_row = _parse_copy_line(line, columns, line_no)
            row: dict[str, Any] = {}
            for column, kind in column_specs:
                row[column] = convert_field(kind, raw_row[column])
            yield row


def copy_table_rows(
    source_url: str,
    table: str,
    column_specs: Sequence[tuple[str, str]],
    snapshot_id: str,
) -> list[dict[str, Any]]:
    select_sql = build_copy_select(table, column_specs)
    data = run_copy_query(source_url, select_sql, snapshot_id)
    raw_rows = parse_copy_text(data, [column for column, _kind in column_specs])
    converted: list[dict[str, Any]] = []
    for raw_row in raw_rows:
        row: dict[str, Any] = {}
        for column, kind in column_specs:
            row[column] = convert_field(kind, raw_row[column])
        converted.append(row)
    return converted


class OrderIndependentDigest:
    """Streaming order-independent multiset digest (count + sum of token hashes)."""

    _MODULUS = 1 << 256

    def __init__(self) -> None:
        self._count = 0
        self._sum = 0

    def add(self, token: str) -> None:
        self._count += 1
        token_hash = int.from_bytes(
            hashlib.sha256(token.encode("utf-8")).digest(), "big"
        )
        self._sum = (self._sum + token_hash) % self._MODULUS

    def hexdigest(self) -> str:
        digest = hashlib.sha256()
        digest.update(b"calco-order-independent-v1\n")
        digest.update(self._count.to_bytes(8, "big"))
        digest.update(self._sum.to_bytes(32, "big"))
        return digest.hexdigest()


def _digest_tokens(tokens: Iterable[str]) -> str:
    accumulator = OrderIndependentDigest()
    for token in tokens:
        accumulator.add(token)
    return accumulator.hexdigest()


def _checksum_encoded_rows(encoded_rows: list[bytes]) -> str:
    encoded_rows.sort()
    digest = hashlib.sha256()
    for index, encoded in enumerate(encoded_rows):
        if index:
            digest.update(b"\n")
        digest.update(encoded)
    return digest.hexdigest()


def oracle_table_manifest(
    source_url: str,
    table: str,
    column_types: Mapping[str, str],
    snapshot_id: str,
) -> dict[str, Any]:
    """Independent source oracle via streamed PostgreSQL row_to_json + freeze.

    This deliberately does not share the COPY projections/converters so a
    migration-path encoding bug cannot make the expected checksum agree with
    the broken target. Output is streamed line-by-line and only encoded row
    bytes are retained for the sorted checksum.
    """
    if table not in MIGRATION_TABLE_ORDER:
        raise MigrateError(f"refusing unknown oracle table: {table!r}")
    select_sql = (
        f"SELECT row_to_json(t)::text FROM "
        f"(SELECT * FROM {quote_ident(table)}) t"
    )
    types = dict(column_types)
    float_columns, spot_state = _init_float_spot_state(types)
    encoded_rows: list[bytes] = []
    row_count = 0
    with stream_snapshot_lines(source_url, snapshot_id, select_sql) as lines:
        for line in lines:
            if not line.strip():
                continue
            parsed_rows = freeze._parse_rows_for_checksum(line + "\n", types)
            for row in parsed_rows:
                row_count += 1
                encoded_rows.append(canonical_row_typed(row, types))
                _update_float_spot_state(spot_state, row, float_columns)
    return {
        "row_count": row_count,
        "column_types": types,
        "checksum": _checksum_encoded_rows(encoded_rows),
        "spot_checks": _finalize_float_spot_checks(spot_state),
    }


def fetch_source_raw_digests(
    source_url: str,
    table: str,
    column_specs: Sequence[tuple[str, str]],
    snapshot_id: str,
) -> dict[str, dict[str, str]]:
    """Order-independent raw UUID/timestamp digests via an independent query."""
    raw_specs = [
        (column, kind)
        for column, kind in column_specs
        if kind in ("uuid", "timestamp")
    ]
    result: dict[str, dict[str, str]] = {"uuid": {}, "timestamp": {}}
    if not raw_specs:
        return result
    expressions: list[str] = []
    for column, kind in raw_specs:
        quoted = quote_ident(column)
        if kind == "uuid":
            expressions.append(
                f"CASE WHEN {quoted} IS NULL THEN 'null' ELSE "
                f"'blob:' || lower(encode(uuid_send({quoted}), 'hex')) END"
            )
        else:
            expressions.append(
                f"CASE WHEN {quoted} IS NULL THEN 'null' ELSE "
                f"'integer:' || "
                f"((extract(epoch FROM {quoted}) * 1000000)::bigint)::text END"
            )
    sql = f"SELECT {', '.join(expressions)} FROM {quote_ident(table)}"
    accumulators: dict[str, OrderIndependentDigest] = {
        column: OrderIndependentDigest() for column, _kind in raw_specs
    }
    with stream_snapshot_lines(source_url, snapshot_id, sql) as lines:
        for line in lines:
            if line == "":
                continue
            fields = line.split("|")
            if len(fields) != len(raw_specs):
                raise MigrateError(
                    f"malformed raw-encoding row for {table}: expected "
                    f"{len(raw_specs)} fields, got {len(fields)}"
                )
            for (column, _kind), field in zip(raw_specs, fields):
                accumulators[column].add(field)
    for column, kind in raw_specs:
        result[kind][column] = accumulators[column].hexdigest()
    return result


def _sqlite_raw_token(kind: str, value: Any) -> str:
    if value is None:
        return "null"
    if kind == "uuid":
        if isinstance(value, bytes):
            return "blob:" + value.hex()
        return f"{type(value).__name__}:{value!r}"
    if isinstance(value, bool):
        return f"bool:{value}"
    if isinstance(value, int):
        return f"integer:{value}"
    return f"{type(value).__name__}:{value!r}"


def sqlite_raw_tokens(
    rows: Iterable[Mapping[str, Any]], column_types: Mapping[str, str]
) -> dict[str, dict[str, str]]:
    result: dict[str, dict[str, str]] = {"uuid": {}, "timestamp": {}}
    columns = [
        (column, kind)
        for column, kind in sorted(column_types.items())
        if kind in ("uuid", "timestamp")
    ]
    if not columns:
        return result
    accumulators = {
        column: OrderIndependentDigest() for column, _kind in columns
    }
    for row in rows:
        for column, kind in columns:
            accumulators[column].add(_sqlite_raw_token(kind, row[column]))
    for column, kind in columns:
        result[kind][column] = accumulators[column].hexdigest()
    return result


def fetch_source_seed_codes(
    source_url: str, snapshot_id: str
) -> dict[str, list[str]]:
    sql = (
        "SELECT 'unit|' || code FROM units "
        "UNION ALL "
        "SELECT 'nutrient|' || code FROM nutrients "
        "ORDER BY 1"
    )
    output = run_snapshot_query_text(source_url, snapshot_id, sql)
    units: list[str] = []
    nutrients: list[str] = []
    for line in output.splitlines():
        if line == "":
            continue
        prefix, sep, code = line.partition("|")
        if not sep:
            raise MigrateError(f"malformed seed code row: {line!r}")
        if prefix == "unit":
            units.append(code)
        elif prefix == "nutrient":
            nutrients.append(code)
        else:
            raise MigrateError(f"unexpected seed code prefix: {line!r}")
    return {"units": sorted(units), "nutrients": sorted(nutrients)}


def validate_seed_codes(
    source_codes: Mapping[str, Sequence[str]],
    baseline_codes: Mapping[str, Sequence[str]],
) -> dict[str, Any]:
    required_units = sorted(set(baseline_codes.get("units", ())))
    required_nutrients = sorted(set(baseline_codes.get("nutrients", ())))
    source_units = set(source_codes.get("units", ()))
    source_nutrients = set(source_codes.get("nutrients", ()))
    missing_units = sorted(set(required_units) - source_units)
    missing_nutrients = sorted(set(required_nutrients) - source_nutrients)
    extra_units = sorted(source_units - set(required_units))
    extra_nutrients = sorted(source_nutrients - set(required_nutrients))
    ok = not missing_units and not missing_nutrients
    return {
        "ok": ok,
        "required_units": required_units,
        "required_nutrients": required_nutrients,
        "missing_baseline_units": missing_units,
        "missing_baseline_nutrients": missing_nutrients,
        "extra_source_units": extra_units,
        "extra_source_nutrients": extra_nutrients,
        "source_units_count": len(source_units),
        "source_nutrients_count": len(source_nutrients),
    }


def seed_validation_failures(validation: Mapping[str, Any]) -> list[dict[str, Any]]:
    failures: list[dict[str, Any]] = []
    for code in validation.get("missing_baseline_units", []):
        failures.append(
            _failure(
                "units",
                "seed_missing_code",
                f"source is missing baseline unit code {code!r}",
            )
        )
    for code in validation.get("missing_baseline_nutrients", []):
        failures.append(
            _failure(
                "nutrients",
                "seed_missing_code",
                f"source is missing baseline nutrient code {code!r}",
            )
        )
    return failures


def baseline_seed_codes(
    baseline_path: Path = BASELINE_PATH,
) -> dict[str, list[str]]:
    script = Path(baseline_path).read_text(encoding="utf-8")
    conn = sqlite3.connect(":memory:")
    try:
        conn.executescript(script)
        units = [row[0] for row in conn.execute(
            "SELECT code FROM units ORDER BY code"
        )]
        nutrients = [row[0] for row in conn.execute(
            "SELECT code FROM nutrients ORDER BY code"
        )]
    finally:
        conn.close()
    return {"units": units, "nutrients": nutrients}


def validate_source_seeds(
    source_url: str,
    snapshot_id: str,
    baseline_path: Path = BASELINE_PATH,
) -> dict[str, Any]:
    source_codes = fetch_source_seed_codes(source_url, snapshot_id)
    return validate_seed_codes(source_codes, baseline_seed_codes(baseline_path))


# ─── SQLite target helpers ──────────────────────────────────────────────────


def ensure_fresh_target(target_path: str | os.PathLike[str]) -> Path:
    target = Path(target_path)
    if os.path.lexists(target):
        raise MigrateError(f"refusing to overwrite existing target path: {target}")
    parent = target.parent if str(target.parent) else Path(".")
    if not parent.exists() or not parent.is_dir():
        raise MigrateError(f"target parent directory does not exist: {parent}")
    if not str(target.name):
        raise MigrateError(f"invalid target path: {target}")
    return target


def apply_sqlite_migrations(db_path: Path) -> None:
    """Apply backend/migrations/sqlite through sqlx to a fresh SQLite file."""
    sqlx = shutil.which("sqlx")
    if not sqlx:
        raise MigrateError("sqlx CLI not found in PATH")
    database_url = f"sqlite://{Path(db_path).resolve()}"
    proc = subprocess.run(
        [
            sqlx,
            "migrate",
            "run",
            "--source",
            str(SQLITE_MIGRATIONS_DIR),
            "--database-url",
            database_url,
        ],
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        raise MigrateError(
            f"sqlx migrate run failed ({proc.returncode}): "
            f"{proc.stderr.strip() or proc.stdout.strip()}"
        )


def sqlite_table_info(
    conn: sqlite3.Connection, table: str
) -> list[tuple[str, str]]:
    rows = conn.execute(f"PRAGMA table_info({quote_ident(table)})").fetchall()
    return [
        (str(row[1]), str(row[2] or "").strip().upper())
        for row in rows
    ]


def verify_sqlite_schema(
    conn: sqlite3.Connection, source_schema: Mapping[str, Sequence[tuple[str, str]]]
) -> None:
    for table in MIGRATION_TABLE_ORDER:
        expected = list(source_schema[table])
        actual = sqlite_table_info(conn, table)
        expected_columns = [column for column, _kind in expected]
        actual_columns = [column for column, _type in actual]
        if actual_columns != expected_columns:
            raise MigrateError(
                f"SQLite schema column mismatch for {table}: "
                f"expected {expected_columns}, got {actual_columns}"
            )
        for (column, kind), (_actual_column, actual_type) in zip(expected, actual):
            expected_type = SQLITE_TYPE_FOR_KIND[kind]
            if actual_type != expected_type:
                raise MigrateError(
                    f"SQLite schema type mismatch for {table}.{column}: "
                    f"expected {expected_type}, got {actual_type!r}"
                )


def clear_seed_tables(conn: sqlite3.Connection) -> dict[str, int]:
    cleared: dict[str, int] = {}
    for table in SEED_TABLES:
        cursor = conn.execute(f"DELETE FROM {quote_ident(table)}")
        cleared[table] = max(cursor.rowcount, 0)
    return cleared


def insert_rows(
    conn: sqlite3.Connection,
    table: str,
    columns: Sequence[str],
    rows: Iterable[Mapping[str, Any]],
    *,
    batch_size: int = BATCH_SIZE,
) -> int:
    if batch_size <= 0:
        raise ValueError("batch_size must be positive")
    quoted_columns = ", ".join(quote_ident(column) for column in columns)
    placeholders = ", ".join("?" for _ in columns)
    sql = (
        f"INSERT INTO {quote_ident(table)} ({quoted_columns}) "
        f"VALUES ({placeholders})"
    )
    total = 0
    batch: list[tuple[Any, ...]] = []
    column_list = list(columns)
    for row in rows:
        batch.append(tuple(row[column] for column in column_list))
        if len(batch) >= batch_size:
            try:
                conn.executemany(sql, batch)
            except sqlite3.Error as exc:
                raise MigrateError(
                    f"inserting rows into {table} failed: {exc}"
                ) from exc
            total += len(batch)
            batch.clear()
    if batch:
        try:
            conn.executemany(sql, batch)
        except sqlite3.Error as exc:
            raise MigrateError(f"inserting rows into {table} failed: {exc}") from exc
        total += len(batch)
    return total


def _float_hex(value: float) -> str:
    if value == 0.0:
        value = 0.0
    return float.hex(value)


def _safe_canonical_amount(value: float) -> str | None:
    try:
        return canonical_amount(value)
    except (TypeError, ValueError):
        return None


def _init_float_spot_state(
    column_types: Mapping[str, str],
) -> tuple[list[str], dict[str, dict[str, Any]]]:
    float_columns = sorted(
        column for column, kind in column_types.items() if kind == "float"
    )
    state: dict[str, dict[str, Any]] = {
        column: {
            "count": 0,
            "min": None,
            "max": None,
            "min_abs": None,
            "max_abs": None,
        }
        for column in float_columns
    }
    return float_columns, state


def _update_float_spot_state(
    state: Mapping[str, dict[str, Any]],
    row: Mapping[str, Any],
    float_columns: Sequence[str],
) -> None:
    for column in float_columns:
        value = row[column]
        if value is None:
            continue
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise ValueError(
                f"float column {column!r} contains {type(value).__name__}"
            )
        number = float(value)
        if not math.isfinite(number):
            raise ValueError(f"float column {column!r} contains non-finite")
        entry = state[column]
        entry["count"] += 1
        if entry["min"] is None or number < entry["min"]:
            entry["min"] = number
        if entry["max"] is None or number > entry["max"]:
            entry["max"] = number
        magnitude = abs(number)
        if entry["min_abs"] is None or magnitude < entry["min_abs"]:
            entry["min_abs"] = magnitude
        if entry["max_abs"] is None or magnitude > entry["max_abs"]:
            entry["max_abs"] = magnitude


def _finalize_float_spot_checks(
    state: Mapping[str, Mapping[str, Any]],
) -> dict[str, dict[str, Any]]:
    result: dict[str, dict[str, Any]] = {}
    for column in sorted(state):
        entry = state[column]
        if entry["count"] == 0:
            result[column] = {
                "count": 0,
                "min": None,
                "max": None,
                "min_abs": None,
                "max_abs": None,
                "min_amount": None,
                "max_amount": None,
            }
            continue
        result[column] = {
            "count": entry["count"],
            "min": _float_hex(entry["min"]),
            "max": _float_hex(entry["max"]),
            "min_abs": _float_hex(entry["min_abs"]),
            "max_abs": _float_hex(entry["max_abs"]),
            "min_amount": _safe_canonical_amount(entry["min"]),
            "max_amount": _safe_canonical_amount(entry["max"]),
        }
    return result


def compute_float_spot_checks(
    rows: Iterable[Mapping[str, Any]],
    column_types: Mapping[str, str],
) -> dict[str, dict[str, Any]]:
    float_columns, state = _init_float_spot_state(column_types)
    for row in rows:
        _update_float_spot_state(state, row, float_columns)
    return _finalize_float_spot_checks(state)


def _connect_sqlite_readonly(path: Path) -> sqlite3.Connection:
    uri = Path(path).resolve().as_uri() + "?mode=ro"
    return sqlite3.connect(uri, uri=True)


def _failure(table: str | None, check: str, message: str) -> dict[str, Any]:
    return {"table": table, "check": check, "message": message}


def _setup_failure_report(
    message: str,
    *,
    manifest_checked: bool = False,
    manifest_valid: bool = False,
) -> dict[str, Any]:
    return {
        "format_version": REPORT_FORMAT_VERSION,
        "tables": {},
        "checks": {
            "verification_setup": {"ok": False, "error": message},
            "manifest": {
                "checked": manifest_checked,
                "valid": manifest_valid if manifest_checked else True,
            },
        },
        "failures": [_failure(None, "verification_setup", message)],
        "clean": False,
    }


def _normalize_sql_text(sql: str | None) -> str | None:
    if sql is None:
        return None
    parts = re.split(r"('(?:''|[^'])*'|\"(?:\"\"|[^\"])*\")", sql.strip())
    for index in range(0, len(parts), 2):
        parts[index] = re.sub(r"\s+", " ", parts[index])
    normalized = "".join(parts).strip()
    if normalized.endswith(";"):
        normalized = normalized[:-1].rstrip()
    return normalized


def _sqlite_strict_flag(conn: sqlite3.Connection, table: str) -> bool:
    for row in conn.execute("PRAGMA table_list").fetchall():
        values = tuple(row)
        if values[0] == "main" and values[1] == table:
            return bool(values[5])
    return False


def _sqlite_foreign_keys(
    conn: sqlite3.Connection, table: str
) -> list[tuple[Any, ...]]:
    rows = conn.execute(
        f"PRAGMA foreign_key_list({quote_ident(table)})"
    ).fetchall()
    groups: dict[int, list[tuple[Any, ...]]] = {}
    for row in rows:
        values = tuple(row)
        fk_id, seq, ref_table, from_col, to_col, on_update, on_delete, match = values
        groups.setdefault(int(fk_id), []).append(
            (
                int(seq),
                str(ref_table),
                str(from_col),
                str(to_col),
                str(on_update),
                str(on_delete),
                str(match),
            )
        )
    result: list[tuple[Any, ...]] = []
    for ordered in groups.values():
        ordered.sort()
        first = ordered[0]
        result.append(
            (
                first[1],
                tuple(entry[2] for entry in ordered),
                tuple(entry[3] for entry in ordered),
                first[4],
                first[5],
                first[6],
            )
        )
    return sorted(result)


def _build_baseline_reference(baseline_path: Path) -> dict[str, Any]:
    script = Path(baseline_path).read_text(encoding="utf-8")
    conn = sqlite3.connect(":memory:")
    try:
        conn.executescript(script)
        objects: dict[tuple[str, str], dict[str, Any]] = {}
        for row in conn.execute(
            "SELECT type, name, sql, tbl_name FROM sqlite_master "
            "WHERE type IN ('table', 'index') "
            "AND name NOT LIKE 'sqlite_%' ORDER BY type, name"
        ).fetchall():
            typ, name, sql, tbl_name = tuple(row)
            if name == "_sqlx_migrations":
                continue
            objects[(str(typ), str(name))] = {
                "sql": _normalize_sql_text(sql),
                "tbl_name": str(tbl_name),
            }
        tables: dict[str, dict[str, Any]] = {}
        for table in MIGRATION_TABLE_ORDER:
            if ("table", table) not in objects:
                raise MigrateError(
                    f"baseline reference is missing table {table!r}"
                )
            tables[table] = {
                "columns": sqlite_table_info(conn, table),
                "strict": _sqlite_strict_flag(conn, table),
                "foreign_keys": _sqlite_foreign_keys(conn, table),
            }
        seed_codes = {
            "units": [
                str(row[0])
                for row in conn.execute(
                    "SELECT code FROM units ORDER BY code"
                ).fetchall()
            ],
            "nutrients": [
                str(row[0])
                for row in conn.execute(
                    "SELECT code FROM nutrients ORDER BY code"
                ).fetchall()
            ],
        }
        return {
            "objects": objects,
            "tables": tables,
            "seed_codes": seed_codes,
        }
    finally:
        conn.close()


def _check_schema_against_baseline(
    conn: sqlite3.Connection,
    baseline_reference: Mapping[str, Any],
    failures: list[dict[str, Any]],
) -> dict[str, Any]:
    expected_objects = baseline_reference["objects"]
    actual_objects: dict[tuple[str, str], dict[str, Any]] = {}
    for row in conn.execute(
        "SELECT type, name, sql, tbl_name FROM sqlite_master "
        "WHERE type IN ('table', 'index') "
        "AND name NOT LIKE 'sqlite_%' ORDER BY type, name"
    ).fetchall():
        typ, name, sql, tbl_name = tuple(row)
        if name == "_sqlx_migrations":
            continue
        actual_objects[(str(typ), str(name))] = {
            "sql": _normalize_sql_text(sql),
            "tbl_name": str(tbl_name),
        }
    mismatches: list[str] = []
    for key in sorted(set(expected_objects) - set(actual_objects)):
        typ, name = key
        table_name = name if typ == "table" else expected_objects[key]["tbl_name"]
        check = "schema_table" if typ == "table" else "schema_index"
        message = f"baseline {typ} {name!r} is missing from SQLite schema"
        failures.append(_failure(table_name, check, message))
        mismatches.append(f"missing {typ} {name}")
    for key in sorted(set(actual_objects) - set(expected_objects)):
        typ, name = key
        table_name = name if typ == "table" else actual_objects[key]["tbl_name"]
        check = "schema_extra_table" if typ == "table" else "schema_extra_index"
        message = f"unexpected {typ} {name!r} is not in baseline schema"
        failures.append(_failure(table_name, check, message))
        mismatches.append(f"extra {typ} {name}")
    for key in sorted(set(expected_objects) & set(actual_objects)):
        if expected_objects[key]["sql"] != actual_objects[key]["sql"]:
            typ, name = key
            table_name = (
                name if typ == "table" else actual_objects[key]["tbl_name"]
            )
            failures.append(
                _failure(
                    table_name,
                    "schema_sql",
                    f"{typ} {name!r} SQL text differs from baseline",
                )
            )
            mismatches.append(f"sql mismatch {typ} {name}")
    actual_tables = {
        name for typ, name in actual_objects if typ == "table"
    }
    for table in MIGRATION_TABLE_ORDER:
        baseline_table = baseline_reference["tables"][table]
        if table not in actual_tables:
            continue
        actual_columns = sqlite_table_info(conn, table)
        if actual_columns != baseline_table["columns"]:
            failures.append(
                _failure(
                    table,
                    "column_order",
                    f"columns/order differ from baseline: expected "
                    f"{baseline_table['columns']}, got {actual_columns}",
                )
            )
            mismatches.append(f"column order/types mismatch {table}")
        actual_strict = _sqlite_strict_flag(conn, table)
        if actual_strict != baseline_table["strict"]:
            failures.append(
                _failure(
                    table,
                    "strict",
                    f"STRICT flag differs from baseline: expected "
                    f"{baseline_table['strict']}, got {actual_strict}",
                )
            )
            mismatches.append(f"strict mismatch {table}")
        actual_fks = _sqlite_foreign_keys(conn, table)
        if actual_fks != baseline_table["foreign_keys"]:
            failures.append(
                _failure(
                    table,
                    "schema_foreign_keys",
                    "foreign_key_list differs from baseline",
                )
            )
            mismatches.append(f"foreign keys mismatch {table}")
    return {
        "ok": not mismatches,
        "baseline_objects": len(expected_objects),
        "mismatches": mismatches,
    }


def _check_sqlx_bookkeeping(
    conn: sqlite3.Connection, baseline_path: Path, failures: list[dict[str, Any]]
) -> dict[str, Any]:
    try:
        baseline_digest = hashlib.sha384(
            Path(baseline_path).read_bytes()
        ).digest()
    except OSError as exc:
        failures.append(
            _failure(
                "_sqlx_migrations",
                "sqlx_migrations",
                f"cannot read baseline file: {exc}",
            )
        )
        return {
            "version": None,
            "description": None,
            "success": None,
            "checksum_length": None,
            "checksum_sha384": None,
            "expected_checksum_sha384": None,
            "valid": False,
        }
    info: dict[str, Any] = {
        "version": None,
        "description": None,
        "success": None,
        "checksum_length": None,
        "checksum_sha384": None,
        "expected_checksum_sha384": baseline_digest.hex(),
        "valid": False,
    }
    try:
        rows = conn.execute(
            "SELECT version, description, success, checksum "
            "FROM _sqlx_migrations ORDER BY version"
        ).fetchall()
    except sqlite3.Error as exc:
        failures.append(
            _failure("_sqlx_migrations", "sqlx_migrations", f"unreadable: {exc}")
        )
        return info
    reasons: list[str] = []
    if len(rows) != 1:
        reasons.append(f"expected exactly 1 migration row, got {len(rows)}")
    if rows:
        row = rows[0]
        version = row["version"]
        description = row["description"]
        success = row["success"]
        checksum = row["checksum"]
        info["version"] = version
        info["description"] = description
        info["success"] = int(success) if isinstance(success, (bool, int)) else success
        if isinstance(checksum, (bytes, bytearray)):
            info["checksum_length"] = len(checksum)
            info["checksum_sha384"] = bytes(checksum).hex()
        if version != 1:
            reasons.append(f"version is {version!r}, expected 1")
        if description != "baseline":
            reasons.append(f"description is {description!r}, expected 'baseline'")
        if success not in (1, True) or success is False:
            reasons.append(f"success is {success!r}, expected 1")
        if not isinstance(checksum, (bytes, bytearray)):
            reasons.append("checksum is not a BLOB")
        elif len(checksum) != 48:
            reasons.append(f"checksum length is {len(checksum)}, expected 48")
        elif bytes(checksum) != baseline_digest:
            reasons.append("checksum does not match baseline file SHA-384")
    if reasons:
        failures.append(
            _failure("_sqlx_migrations", "sqlx_migrations", "; ".join(reasons))
        )
    else:
        info["valid"] = True
    return info


def verify_migrated_database(
    sqlite_path: str | os.PathLike[str],
    expected: Mapping[str, Mapping[str, Any]],
    *,
    baseline_path: Path = BASELINE_PATH,
) -> dict[str, Any]:
    """Verify a migrated SQLite file against expected counts/checksums/types."""
    if not isinstance(expected, Mapping):
        return _setup_failure_report("expected tables must be a mapping")
    if set(expected) != set(MIGRATION_TABLE_ORDER):
        missing = sorted(set(MIGRATION_TABLE_ORDER) - set(expected))
        extra = sorted(set(expected) - set(MIGRATION_TABLE_ORDER))
        return _setup_failure_report(
            f"expected tables mismatch: missing {missing}, extra {extra}"
        )
    for table in MIGRATION_TABLE_ORDER:
        entry = expected[table]
        if not isinstance(entry, Mapping):
            return _setup_failure_report(
                f"expected entry for {table!r} is not a mapping"
            )
        if not isinstance(entry.get("column_types"), Mapping):
            return _setup_failure_report(
                f"expected column_types for {table!r} is not a mapping"
            )
        try:
            int(entry["row_count"])
            str(entry["checksum"])
        except (KeyError, TypeError, ValueError) as exc:
            return _setup_failure_report(
                f"malformed expected entry for {table!r}: {exc}"
            )
    path = Path(sqlite_path)
    try:
        conn = _connect_sqlite_readonly(path)
        conn.row_factory = sqlite3.Row
    except (sqlite3.Error, OSError, ValueError) as exc:
        return _setup_failure_report(
            f"cannot open SQLite database {path}: {exc}"
        )
    failures: list[dict[str, Any]] = []
    tables_report: dict[str, dict[str, Any]] = {}
    checks: dict[str, Any] = {}
    raw_checked_columns = 0
    try:
        checks["sqlx_migrations"] = _check_sqlx_bookkeeping(
            conn, Path(baseline_path), failures
        )
        baseline_reference: dict[str, Any] | None
        try:
            baseline_reference = _build_baseline_reference(Path(baseline_path))
        except (OSError, sqlite3.Error, ValueError, TypeError, MigrateError) as exc:
            baseline_reference = None
            failures.append(
                _failure(
                    None,
                    "verification_setup",
                    f"baseline schema reference failed: {exc}",
                )
            )
            checks["schema"] = {
                "ok": False,
                "baseline_objects": 0,
                "mismatches": [f"baseline error: {exc}"],
            }

        try:
            table_rows = conn.execute(
                "SELECT name FROM sqlite_master "
                "WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
            ).fetchall()
            actual_tables = {row["name"] for row in table_rows}
        except sqlite3.Error as exc:
            actual_tables = set()
            failures.append(
                _failure(None, "sqlite_master", f"cannot read schema: {exc}")
            )

        expected_table_set = set(MIGRATION_TABLE_ORDER)
        allowed_extra = {"_sqlx_migrations"}
        for extra_table in sorted(actual_tables - expected_table_set - allowed_extra):
            failures.append(
                _failure(
                    extra_table,
                    "unexpected_table",
                    f"unexpected table {extra_table!r} in SQLite database",
                )
            )
        if baseline_reference is not None:
            checks["schema"] = _check_schema_against_baseline(
                conn, baseline_reference, failures
            )

        try:
            fk_rows = conn.execute("PRAGMA foreign_key_check").fetchall()
            fk_violations = [
                {
                    "table": row[0],
                    "rowid": row[1],
                    "parent": row[2],
                    "fkid": row[3],
                }
                for row in fk_rows
            ]
            checks["foreign_key_check"] = {
                "ok": not fk_violations,
                "violations": fk_violations,
            }
            for violation in fk_violations:
                failures.append(
                    _failure(
                        str(violation["table"]),
                        "foreign_key_check",
                        f"foreign key violation rowid={violation['rowid']} "
                        f"parent={violation['parent']} fkid={violation['fkid']}",
                    )
                )
        except sqlite3.Error as exc:
            checks["foreign_key_check"] = {"ok": False, "violations": []}
            failures.append(
                _failure(None, "foreign_key_check", f"PRAGMA failed: {exc}")
            )

        try:
            integrity_rows = conn.execute("PRAGMA integrity_check").fetchall()
            integrity_values = [str(row[0]) for row in integrity_rows]
            integrity_ok = integrity_values == ["ok"]
            checks["integrity_check"] = {
                "ok": integrity_ok,
                "result": "ok" if integrity_ok else "; ".join(integrity_values),
            }
            if not integrity_ok:
                failures.append(
                    _failure(
                        None,
                        "integrity_check",
                        f"integrity_check returned {integrity_values!r}",
                    )
                )
        except sqlite3.Error as exc:
            checks["integrity_check"] = {"ok": False, "result": str(exc)}
            failures.append(
                _failure(None, "integrity_check", f"PRAGMA failed: {exc}")
            )

        for table in MIGRATION_TABLE_ORDER:
            entry = expected[table]
            column_types = dict(entry["column_types"])
            expected_count = int(entry["row_count"])
            expected_checksum = str(entry["checksum"])
            table_entry: dict[str, Any] = {
                "row_count": None,
                "expected_row_count": expected_count,
                "checksum": None,
                "expected_checksum": expected_checksum,
                "column_types": column_types,
                "json_canonical": None,
                "spot_checks": {},
                "raw_encoding": {
                    "checked": False,
                    "uuid": {},
                    "timestamp": {},
                },
            }
            if table not in actual_tables:
                failures.append(
                    _failure(
                        table,
                        "missing_table",
                        f"table {table!r} is missing from SQLite database",
                    )
                )
                tables_report[table] = table_entry
                continue
            info = sqlite_table_info(conn, table)
            actual_columns = [column for column, _type in info]
            if set(actual_columns) != set(column_types):
                failures.append(
                    _failure(
                        table,
                        "columns",
                        f"columns mismatch: expected {sorted(column_types)}, "
                        f"got {sorted(actual_columns)}",
                    )
                )
                tables_report[table] = table_entry
                continue
            for column, actual_type in info:
                kind = column_types[column]
                expected_type = SQLITE_TYPE_FOR_KIND.get(kind)
                if expected_type is None:
                    failures.append(
                        _failure(
                            table,
                            "column_type",
                            f"unknown expected kind {kind!r} for {column!r}",
                        )
                    )
                elif actual_type != expected_type:
                    failures.append(
                        _failure(
                            table,
                            "column_type",
                            f"column {column!r}: expected {expected_type}, "
                            f"got {actual_type!r}",
                        )
                    )
            float_columns, spot_state = _init_float_spot_state(column_types)
            json_columns = [
                column
                for column in sorted(column_types)
                if column_types[column] == "json"
            ]
            expected_raw = entry.get("raw_digests")
            raw_expected_map = (
                expected_raw if isinstance(expected_raw, Mapping) else None
            )
            raw_columns = [
                (column, kind)
                for column, kind in sorted(column_types.items())
                if kind in ("uuid", "timestamp")
            ]
            raw_accumulators: dict[str, OrderIndependentDigest] = {}
            if raw_expected_map is not None:
                raw_accumulators = {
                    column: OrderIndependentDigest()
                    for column, _kind in raw_columns
                }
            encoded_rows: list[bytes] = []
            row_count = 0
            checksum_error: Exception | None = None
            spot_error: Exception | None = None
            json_ok = True
            json_failed_columns: set[str] = set()
            try:
                cursor = conn.execute(
                    f"SELECT * FROM {quote_ident(table)}"
                )
                for row_index, raw_row in enumerate(cursor):
                    row = {
                        column: raw_row[column]
                        for column in actual_columns
                    }
                    row_count += 1
                    if checksum_error is None:
                        try:
                            encoded_rows.append(
                                canonical_row_typed(row, column_types)
                            )
                        except (TypeError, ValueError) as exc:
                            checksum_error = exc
                    if spot_error is None:
                        try:
                            _update_float_spot_state(
                                spot_state, row, float_columns
                            )
                        except (TypeError, ValueError) as exc:
                            spot_error = exc
                    if raw_expected_map is not None:
                        for column, kind in raw_columns:
                            raw_accumulators[column].add(
                                _sqlite_raw_token(kind, row[column])
                            )
                    for column in json_columns:
                        if column in json_failed_columns:
                            continue
                        value = row[column]
                        if value is None:
                            continue
                        if not isinstance(value, str):
                            json_ok = False
                            json_failed_columns.add(column)
                            failures.append(
                                _failure(
                                    table,
                                    "json_canonical_text",
                                    f"column {column!r} row {row_index}: JSON "
                                    f"value is {type(value).__name__}, not text",
                                )
                            )
                            continue
                        try:
                            canonical = convert_json(value)
                        except (TypeError, ValueError) as exc:
                            json_ok = False
                            json_failed_columns.add(column)
                            failures.append(
                                _failure(
                                    table,
                                    "json_canonical_text",
                                    f"column {column!r} row {row_index}: "
                                    f"invalid JSON: {exc}",
                                )
                            )
                            continue
                        if canonical != value:
                            json_ok = False
                            json_failed_columns.add(column)
                            failures.append(
                                _failure(
                                    table,
                                    "json_canonical_text",
                                    f"column {column!r} row {row_index}: stored "
                                    "JSON text is not canonical compact "
                                    "sorted-key text",
                                )
                            )
            except sqlite3.Error as exc:
                failures.append(
                    _failure(table, "read_rows", f"cannot read rows: {exc}")
                )
                tables_report[table] = table_entry
                continue
            table_entry["row_count"] = row_count
            if row_count != expected_count:
                failures.append(
                    _failure(
                        table,
                        "row_count",
                        f"expected {expected_count} rows, got {row_count}",
                    )
                )
            if checksum_error is not None:
                failures.append(
                    _failure(
                        table,
                        "checksum",
                        f"canonical checksum failed: {checksum_error}",
                    )
                )
            else:
                checksum = _checksum_encoded_rows(encoded_rows)
                table_entry["checksum"] = checksum
                if checksum != expected_checksum:
                    failures.append(
                        _failure(
                            table,
                            "checksum",
                            f"expected {expected_checksum}, got {checksum}",
                        )
                    )
            table_entry["json_canonical"] = json_ok
            if spot_error is not None:
                failures.append(
                    _failure(
                        table, "spot_check", f"spot check failed: {spot_error}"
                    )
                )
            else:
                spot_checks = _finalize_float_spot_checks(spot_state)
                table_entry["spot_checks"] = spot_checks
                if "spot_checks" in entry and entry["spot_checks"] != spot_checks:
                    failures.append(
                        _failure(
                            table,
                            "spot_check",
                            "float min/max spot checks differ from source",
                        )
                    )
            if raw_expected_map is not None:
                sqlite_raw: dict[str, dict[str, str]] = {
                    "uuid": {},
                    "timestamp": {},
                }
                for column, kind in raw_columns:
                    sqlite_raw[kind][column] = raw_accumulators[
                        column
                    ].hexdigest()
                raw_entry: dict[str, Any] = {
                    "checked": True,
                    "uuid": {},
                    "timestamp": {},
                }
                for kind, check_name in (
                    ("uuid", "raw_uuid_digest"),
                    ("timestamp", "raw_timestamp_digest"),
                ):
                    expected_columns = dict(
                        raw_expected_map.get(kind, {}) or {}
                    )
                    sqlite_columns = dict(sqlite_raw.get(kind, {}) or {})
                    for column in sorted(
                        set(expected_columns) | set(sqlite_columns)
                    ):
                        source_digest = expected_columns.get(column)
                        sqlite_digest = sqlite_columns.get(column)
                        match = (
                            source_digest is not None
                            and sqlite_digest is not None
                            and source_digest == sqlite_digest
                        )
                        raw_entry[kind][column] = {
                            "match": match,
                            "source_digest": source_digest,
                            "sqlite_digest": sqlite_digest,
                        }
                        raw_checked_columns += 1
                        if not match:
                            failures.append(
                                _failure(
                                    table,
                                    check_name,
                                    f"column {column!r}: raw encoding digest "
                                    f"differs from Postgres (source "
                                    f"{source_digest}, SQLite {sqlite_digest})",
                                )
                            )
                table_entry["raw_encoding"] = raw_entry
            tables_report[table] = table_entry
    except (ValueError, TypeError, sqlite3.Error) as exc:
        failures.append(
            _failure(
                None,
                "verification_setup",
                f"verification setup error: {exc}",
            )
        )
    finally:
        conn.close()

    checks["raw_encoding"] = {
        "checked": raw_checked_columns > 0,
        "columns_checked": raw_checked_columns,
        "ok": not any(
            str(item["check"]).startswith("raw_") for item in failures
        ),
    }
    failures.sort(
        key=lambda item: (
            "" if item["table"] is None else str(item["table"]),
            str(item["check"]),
            str(item["message"]),
        )
    )
    return {
        "format_version": REPORT_FORMAT_VERSION,
        "tables": tables_report,
        "checks": checks,
        "failures": failures,
        "clean": not failures,
    }


# ─── Expected data / manifest helpers ──────────────────────────────────────


def load_expected_from_manifest(manifest_path: str | os.PathLike[str]) -> dict[str, dict[str, Any]]:
    path = Path(manifest_path)
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except OSError as exc:
        raise MigrateError(f"cannot read manifest {path}: {exc}") from exc
    except json.JSONDecodeError as exc:
        raise MigrateError(f"invalid manifest JSON {path}: {exc}") from exc
    tables = data.get("tables") if isinstance(data, dict) else None
    if not isinstance(tables, dict):
        raise MigrateError(f"manifest {path} has no tables mapping")
    if set(tables) != set(MIGRATION_TABLE_ORDER):
        missing = sorted(set(MIGRATION_TABLE_ORDER) - set(tables))
        extra = sorted(set(tables) - set(MIGRATION_TABLE_ORDER))
        raise MigrateError(
            f"manifest {path} tables mismatch: missing {missing}, extra {extra}"
        )
    expected: dict[str, dict[str, Any]] = {}
    for table in MIGRATION_TABLE_ORDER:
        entry = tables[table]
        if not isinstance(entry, dict):
            raise MigrateError(f"manifest entry for {table} is not an object")
        try:
            row_count = int(entry["row_count"])
            column_types = dict(entry["column_types"])
            checksum = str(entry["checksum"])
        except (KeyError, TypeError, ValueError) as exc:
            raise MigrateError(f"malformed manifest entry for {table}: {exc}") from exc
        expected[table] = {
            "row_count": row_count,
            "column_types": column_types,
            "checksum": checksum,
        }
    return expected


def collect_source_expected(
    source_url: str,
    snapshot_id: str,
    source_schema: Mapping[str, Sequence[tuple[str, str]]],
) -> dict[str, dict[str, Any]]:
    """Build independent per-table expectations (oracle + raw digests)."""
    expected: dict[str, dict[str, Any]] = {}
    for table in MIGRATION_TABLE_ORDER:
        specs = list(source_schema[table])
        column_types = {column: kind for column, kind in specs}
        entry = oracle_table_manifest(
            source_url, table, column_types, snapshot_id
        )
        entry["raw_digests"] = fetch_source_raw_digests(
            source_url, table, specs, snapshot_id
        )
        expected[table] = entry
    return expected


def build_expected_from_source(source_url: str) -> dict[str, dict[str, Any]]:
    with open_source_snapshot(source_url) as snapshot:
        assert snapshot.snapshot_id is not None
        schema = fetch_source_schema(source_url, snapshot.snapshot_id)
        return collect_source_expected(
            source_url, snapshot.snapshot_id, schema
        )


def _compare_manifest(
    report: Mapping[str, Any],
    manifest_expected: Mapping[str, Mapping[str, Any]],
) -> list[dict[str, Any]]:
    failures: list[dict[str, Any]] = []
    report_tables = report.get("tables", {})
    for table in MIGRATION_TABLE_ORDER:
        expected = manifest_expected[table]
        actual = report_tables.get(table, {})
        if actual.get("row_count") != expected["row_count"]:
            failures.append(
                _failure(
                    table,
                    "manifest_row_count",
                    f"manifest expects {expected['row_count']} rows, "
                    f"migrated table has {actual.get('row_count')}",
                )
            )
        if actual.get("checksum") != expected["checksum"]:
            failures.append(
                _failure(
                    table,
                    "manifest_checksum",
                    f"manifest checksum {expected['checksum']} != migrated "
                    f"{actual.get('checksum')}",
                )
            )
        if actual.get("column_types") != expected["column_types"]:
            failures.append(
                _failure(
                    table,
                    "manifest_column_types",
                    "manifest column_types differ from migrated column_types",
                )
            )
    return failures


# ─── Migration driver ───────────────────────────────────────────────────────


def _utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _remove_sqlite_files(path: Path) -> None:
    for suffix in ("", "-wal", "-shm", "-journal"):
        candidate = Path(str(path) + suffix)
        try:
            candidate.unlink()
        except FileNotFoundError:
            pass


def _write_report(path: Path, report: Mapping[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(
        json.dumps(report, indent=2, sort_keys=True, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    os.replace(tmp, path)


def _sort_failures(
    failures: Iterable[Mapping[str, Any]],
) -> list[dict[str, Any]]:
    return sorted(
        (dict(item) for item in failures),
        key=lambda item: (
            "" if item.get("table") is None else str(item["table"]),
            str(item.get("check", "")),
            str(item.get("message", "")),
        ),
    )


def _place_without_clobber(temp_path: Path, target: Path) -> None:
    try:
        os.link(temp_path, target)
    except FileExistsError as exc:
        raise MigrateError(
            f"refusing to overwrite existing target path: {target}"
        ) from exc
    except OSError as exc:
        raise MigrateError(f"could not place target {target}: {exc}") from exc


def _migration_setup_failure_report(
    source_database: str,
    started: float,
    message: str,
    *,
    manifest_checked: bool,
    seed_rows_cleared: Mapping[str, int] | None = None,
) -> dict[str, Any]:
    return {
        "format_version": REPORT_FORMAT_VERSION,
        "migrated_at": _utc_now(),
        "elapsed_seconds": round(time.perf_counter() - started, 6),
        "source_database": source_database,
        "seed_rows_cleared": dict(seed_rows_cleared or {}),
        "tables": {},
        "checks": {
            "migration_setup": {"ok": False, "error": message},
            "manifest": {
                "checked": manifest_checked,
                "valid": False if manifest_checked else True,
            },
        },
        "failures": [_failure(None, "migration_setup", message)],
        "clean": False,
    }


def migrate_database(
    source_url: str,
    target_path: str | os.PathLike[str],
    *,
    allow_source_database: str | None = None,
    manifest_path: str | os.PathLike[str] | None = None,
    report_path: str | os.PathLike[str] | None = None,
    batch_size: int = BATCH_SIZE,
    baseline_path: Path = BASELINE_PATH,
    snapshot_timeout: float = DEFAULT_SNAPSHOT_STARTUP_TIMEOUT,
) -> dict[str, Any]:
    """Copy all app tables from read-only Postgres into a fresh SQLite file."""
    source_database = require_migration_source(
        source_url, allow_source_database=allow_source_database
    )
    target = ensure_fresh_target(target_path)
    if batch_size <= 0:
        raise MigrateError("batch_size must be positive")
    manifest_expected = (
        load_expected_from_manifest(manifest_path)
        if manifest_path is not None
        else None
    )
    if report_path is not None:
        report_target = Path(report_path)
        if os.path.abspath(str(report_target)) == os.path.abspath(str(target)):
            raise MigrateError("report path must differ from target path")
    started = time.perf_counter()
    temp_path: Path | None = None
    seed_rows_cleared: dict[str, int] = {}
    manifest_checked = manifest_expected is not None
    try:
        try:
            with open_source_snapshot(
                source_url, startup_timeout=snapshot_timeout
            ) as snapshot:
                assert snapshot.snapshot_id is not None
                snapshot_id = snapshot.snapshot_id
                source_schema = fetch_source_schema(source_url, snapshot_id)
                seed_validation = validate_source_seeds(
                    source_url, snapshot_id, baseline_path
                )
                fd, temp_name = tempfile.mkstemp(
                    prefix=f".{target.name}.",
                    suffix=".db",
                    dir=str(target.parent),
                )
                os.close(fd)
                temp_path = Path(temp_name)
                apply_sqlite_migrations(temp_path)
                source_expected: dict[str, dict[str, Any]] = {}
                conn = sqlite3.connect(str(temp_path), isolation_level=None)
                try:
                    conn.execute("PRAGMA foreign_keys = OFF")
                    if conn.execute("PRAGMA foreign_keys").fetchone()[0] != 0:
                        raise MigrateError(
                            "could not disable SQLite foreign_keys before BEGIN"
                        )
                    verify_sqlite_schema(conn, source_schema)
                    conn.execute("BEGIN")
                    try:
                        seed_rows_cleared = clear_seed_tables(conn)
                        for table in MIGRATION_TABLE_ORDER:
                            specs = source_schema[table]
                            insert_rows(
                                conn,
                                table,
                                [column for column, _kind in specs],
                                iter_copy_rows(
                                    source_url, table, specs, snapshot_id
                                ),
                                batch_size=batch_size,
                            )
                            # Independent oracle reads the same exported
                            # snapshot through row_to_json/freeze typed
                            # adapter, never the COPY projection output above.
                            column_types = {
                                column: kind for column, kind in specs
                            }
                            entry = oracle_table_manifest(
                                source_url, table, column_types, snapshot_id
                            )
                            entry["raw_digests"] = fetch_source_raw_digests(
                                source_url, table, specs, snapshot_id
                            )
                            source_expected[table] = entry
                        conn.execute("COMMIT")
                    except BaseException:
                        if conn.in_transaction:
                            conn.execute("ROLLBACK")
                        raise
                finally:
                    conn.close()

            verification = verify_migrated_database(
                temp_path, source_expected, baseline_path=baseline_path
            )
        except (
            MigrateError,
            PgToolsError,
            freeze.FreezeError,
            ValueError,
            TypeError,
            OSError,
            sqlite3.Error,
            EOFError,
        ) as exc:
            message = f"{type(exc).__name__}: {exc}"
            report = _migration_setup_failure_report(
                source_database,
                started,
                message,
                manifest_checked=manifest_checked,
                seed_rows_cleared=seed_rows_cleared,
            )
            if report_path is not None:
                _write_report(Path(report_path), report)
            raise MigrationVerificationError(report) from exc
        extra_failures: list[dict[str, Any]] = []
        seed_failures = seed_validation_failures(seed_validation)
        if manifest_expected is not None:
            extra_failures.extend(
                _compare_manifest(verification, manifest_expected)
            )
        checks = dict(verification["checks"])
        checks["manifest"] = {
            "checked": manifest_checked,
            "valid": not any(
                str(failure["check"]).startswith("manifest_")
                for failure in extra_failures
            ),
        }
        checks["source_snapshot"] = {
            "mode": SNAPSHOT_MODE,
            "isolation": SNAPSHOT_ISOLATION,
            "exported": True,
            "used_for_schema": True,
            "used_for_copy": True,
            "used_for_oracle": True,
            "used_for_raw_digests": True,
            "used_for_seed_codes": True,
        }
        checks["seed_validation"] = seed_validation
        failures = _sort_failures(
            list(verification["failures"])
            + extra_failures
            + seed_failures
        )
        report: dict[str, Any] = {
            "format_version": REPORT_FORMAT_VERSION,
            "migrated_at": _utc_now(),
            "elapsed_seconds": round(time.perf_counter() - started, 6),
            "source_database": source_database,
            "seed_rows_cleared": seed_rows_cleared,
            "tables": verification["tables"],
            "checks": checks,
            "failures": failures,
            "clean": not failures,
        }
        if failures:
            if report_path is not None:
                _write_report(Path(report_path), report)
            raise MigrationVerificationError(report)
        # No-clobber placement; success report only after placement.
        _place_without_clobber(temp_path, target)
        if report_path is not None:
            try:
                _write_report(Path(report_path), report)
            except BaseException:
                try:
                    target.unlink()
                except FileNotFoundError:
                    pass
                raise
        try:
            temp_path.unlink()
        except FileNotFoundError:
            pass
        temp_path = None
        return report
    finally:
        if temp_path is not None:
            _remove_sqlite_files(temp_path)


def verify_database(
    sqlite_path: str | os.PathLike[str],
    *,
    source_url: str | None = None,
    allow_source_database: str | None = None,
    manifest_path: str | os.PathLike[str] | None = None,
    baseline_path: Path = BASELINE_PATH,
    snapshot_timeout: float = DEFAULT_SNAPSHOT_STARTUP_TIMEOUT,
) -> dict[str, Any]:
    if source_url is None and manifest_path is None:
        raise MigrateError("verify requires --source-url or --manifest")
    path = Path(sqlite_path)
    if not path.is_file():
        raise MigrateError(f"SQLite database not found: {path}")
    source_database: str | None = None
    if source_url is not None:
        source_database = require_migration_source(
            source_url, allow_source_database=allow_source_database
        )
    manifest_checked = manifest_path is not None
    manifest_expected: dict[str, dict[str, Any]] | None = None
    if manifest_path is not None:
        try:
            manifest_expected = load_expected_from_manifest(manifest_path)
        except (MigrateError, ValueError, TypeError, OSError) as exc:
            report = _setup_failure_report(
                f"manifest setup failed: {exc}",
                manifest_checked=True,
                manifest_valid=False,
            )
            if source_database is not None:
                report["source_database"] = source_database
            return report
    expected: dict[str, dict[str, Any]]
    seed_validation: dict[str, Any] | None = None
    snapshot_used = False
    if source_url is not None:
        try:
            with open_source_snapshot(
                source_url, startup_timeout=snapshot_timeout
            ) as snapshot:
                assert snapshot.snapshot_id is not None
                snapshot_id = snapshot.snapshot_id
                source_schema = fetch_source_schema(source_url, snapshot_id)
                seed_validation = validate_source_seeds(
                    source_url, snapshot_id, baseline_path
                )
                expected = collect_source_expected(
                    source_url, snapshot_id, source_schema
                )
            snapshot_used = True
        except (
            MigrateError,
            freeze.FreezeError,
            ValueError,
            TypeError,
            OSError,
            sqlite3.Error,
        ) as exc:
            report = _setup_failure_report(
                f"source oracle setup failed: {exc}",
                manifest_checked=manifest_checked,
                manifest_valid=False if manifest_checked else True,
            )
            if source_database is not None:
                report["source_database"] = source_database
            return report
    else:
        assert manifest_expected is not None
        expected = manifest_expected
    try:
        report = verify_migrated_database(
            path, expected, baseline_path=baseline_path
        )
    except (ValueError, TypeError, OSError, sqlite3.Error) as exc:
        report = _setup_failure_report(
            f"verification setup failed: {exc}",
            manifest_checked=manifest_checked,
            manifest_valid=False if manifest_checked else True,
        )
        if source_database is not None:
            report["source_database"] = source_database
        return report
    checks = dict(report.get("checks", {}))
    failures = list(report.get("failures", []))
    if source_database is not None and manifest_expected is not None:
        failures.extend(_compare_manifest(report, manifest_expected))
    if source_database is not None:
        report["source_database"] = source_database
        checks["source_snapshot"] = {
            "mode": SNAPSHOT_MODE,
            "isolation": SNAPSHOT_ISOLATION,
            "exported": snapshot_used,
            "used_for_schema": snapshot_used,
            "used_for_copy": False,
            "used_for_oracle": snapshot_used,
            "used_for_raw_digests": snapshot_used,
            "used_for_seed_codes": snapshot_used,
        }
    if seed_validation is not None:
        checks["seed_validation"] = seed_validation
        failures.extend(seed_validation_failures(seed_validation))
    else:
        checks["seed_validation"] = {"checked": False}
    if manifest_expected is not None:
        if source_url is not None:
            manifest_valid = not any(
                str(failure["check"]).startswith("manifest_")
                for failure in failures
            )
        else:
            manifest_valid = not failures
        checks["manifest"] = {
            "checked": True,
            "valid": manifest_valid,
        }
    else:
        checks["manifest"] = {"checked": False, "valid": True}
    report["checks"] = checks
    report["failures"] = _sort_failures(failures)
    report["clean"] = not report["failures"]
    return report


# ─── CLI ────────────────────────────────────────────────────────────────────


def _positive_timeout(value: str) -> float:
    try:
        parsed = float(value)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(
            f"invalid snapshot timeout: {value!r}"
        ) from exc
    if not math.isfinite(parsed) or parsed <= 0:
        raise argparse.ArgumentTypeError(
            "snapshot timeout must be positive and finite"
        )
    return parsed


def _default_snapshot_timeout() -> float:
    raw = os.environ.get("CALCO_SNAPSHOT_TIMEOUT")
    if raw is None:
        return DEFAULT_SNAPSHOT_STARTUP_TIMEOUT
    try:
        return _positive_timeout(raw)
    except argparse.ArgumentTypeError:
        return DEFAULT_SNAPSHOT_STARTUP_TIMEOUT


def _build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="One-off PostgreSQL -> SQLite migrator and verifier for CalCo."
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    migrate = subparsers.add_parser(
        "migrate", help="copy all app tables into a fresh SQLite file"
    )
    migrate.add_argument(
        "--source-url",
        default=os.environ.get("CALCO_VALIDATION_DB_URL", DEFAULT_VALIDATION_DB_URL),
    )
    migrate.add_argument("--target", required=True)
    migrate.add_argument("--allow-source-database", default=None)
    migrate.add_argument("--manifest", default=None)
    migrate.add_argument("--report", default=None)
    migrate.add_argument(
        "--snapshot-timeout",
        type=_positive_timeout,
        default=_default_snapshot_timeout(),
        help="seconds to wait for pg_export_snapshot startup",
    )

    verify = subparsers.add_parser(
        "verify", help="verify an existing migrated SQLite file"
    )
    verify.add_argument("--sqlite", required=True)
    verify.add_argument("--source-url", default=None)
    verify.add_argument("--allow-source-database", default=None)
    verify.add_argument("--manifest", default=None)
    verify.add_argument("--report", default=None)
    verify.add_argument(
        "--snapshot-timeout",
        type=_positive_timeout,
        default=_default_snapshot_timeout(),
        help="seconds to wait for pg_export_snapshot startup",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    raw_args = list(sys.argv[1:] if argv is None else argv)
    if raw_args and raw_args[0] not in {"migrate", "verify", "-h", "--help"}:
        raw_args = ["migrate", *raw_args]
    parser = _build_arg_parser()
    args = parser.parse_args(raw_args)
    try:
        if args.command == "migrate":
            report = migrate_database(
                args.source_url,
                args.target,
                allow_source_database=args.allow_source_database,
                manifest_path=args.manifest,
                report_path=args.report,
                snapshot_timeout=args.snapshot_timeout,
            )
            print(json.dumps(report, indent=2, sort_keys=True, ensure_ascii=False))
            return 0
        report = verify_database(
            args.sqlite,
            source_url=args.source_url,
            allow_source_database=args.allow_source_database,
            manifest_path=args.manifest,
            snapshot_timeout=args.snapshot_timeout,
        )
        if args.report is not None:
            _write_report(Path(args.report), report)
        print(json.dumps(report, indent=2, sort_keys=True, ensure_ascii=False))
        return 0 if report.get("clean") else 1
    except MigrationVerificationError as exc:
        if args.report is not None and args.command == "migrate":
            try:
                _write_report(Path(args.report), exc.report)
            except OSError:
                pass
        print(json.dumps(exc.report, indent=2, sort_keys=True, ensure_ascii=False))
        print(
            f"error: verification failed with {len(exc.report.get('failures', []))} "
            "failure(s)",
            file=sys.stderr,
        )
        return 1
    except DbGuardError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except (MigrateError, PgToolsError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
