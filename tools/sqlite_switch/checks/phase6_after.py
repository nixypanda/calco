#!/usr/bin/env python3
"""Phase 6 after-checks: end-to-end Postgres/SQLite parity proofs.

Run from tools/sqlite_switch with uv:
    uv run python checks/phase6_after.py [--only <check-name>]

Checks:
  sqlite_golden_snapshot_parity    (a) SQLite backend on migrated golden == golden snapshot
  sqlite_golden_snapshot_determinism (a) two fresh captures are byte-identical
  write_round_api_diff             (b) scripted write round on both engines + API diff
  write_round_db_parity            (b) post-write SQLite DBs logically equal + golden manifest
  empty_generator_parity           (c) HTTP-only seed plan from empty on both engines

Hard safety rules enforced here:
- Only ``calco_validation`` is written on Postgres; the dev ``calco`` database is
  snapshotted read-only before/after every run.
- Backends bind only 127.0.0.1:3101 (Postgres) and 127.0.0.1:3102 (SQLite); ports
  must be free before launch and are verified closed after stop.
- SQLite files live only under /tmp (or data/validation via the guarded helper);
  copies come only from stopped/checkpointed files.
- The frozen ``data/validation/golden/`` directory is never written.
- ``calco_validation`` is restored with ``just validation-load`` and the manifest
  verified in a finally block even when a check fails. SIGINT/SIGTERM handlers
  stop active backends and trigger the same restore; if the restore itself
  fails, the error prints ``just validation-load`` as the manual recovery step.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import math
import os
import re
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import defaultdict
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence

TOOL_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = TOOL_DIR.parents[1]
if str(TOOL_DIR) not in sys.path:
    sys.path.insert(0, str(TOOL_DIR))

import api_snapshot as snapshot  # noqa: E402
import canonical  # noqa: E402
import freeze  # noqa: E402
import migrate  # noqa: E402
import seed_fake_year as seed  # noqa: E402
from db_guard import (  # noqa: E402
    require_dev_source,
    require_validation_backend,
    require_validation_target,
)
from pgtools import APP_TABLES, PgToolsError, query_json_rows, run_psql  # noqa: E402

VALIDATION_DIR = REPO_ROOT / "data" / "validation"
DEFAULT_GOLDEN_DIR = VALIDATION_DIR / "golden"
DEFAULT_MANIFEST = VALIDATION_DIR / "manifest.json"
DEFAULT_DUMP = VALIDATION_DIR / "golden.dump"
DEFAULT_SEED_REFS = VALIDATION_DIR / "seed_refs.json"

DEFAULT_VALIDATION_DB_URL = "postgres://calco:calco@localhost:5432/calco_validation"
DEFAULT_DEV_DB_URL = "postgres://calco:calco@localhost:5432/calco"
PG_BACKEND_URL = "http://127.0.0.1:3101"
SQLITE_BACKEND_URL = "http://127.0.0.1:3102"

WRITE_LOG_DATE = "2026-12-16"
WRITE_IMPORT_SOURCE_IDS = ("phase6-write-001", "phase6-write-002")
WRITE_DIARY_PREFS_ALEX = ("breakfast", "dinner", "snack")
WRITE_SCRATCH_USERNAME = "phase6_scratch"
WRITE_SCRATCH_DISPLAY = "Phase 6 Scratch User"
WRITE_SCRATCH_PASSWORD = "Calco-Phase6-Scratch-2026!"
WRITE_REJECT_IMPORT_SOURCE_IDS = ("phase6-reject-001", "phase6-reject-002")

# Backend defaults read from production code:
# - backend/src/config/source/env.rs:20 DEFAULT_SESSION_TTL_SECONDS = 604800
# - backend/src/auth/app/api_key.rs:54-57: omitted expires_in_days => no expiry.
SESSION_TTL_SECONDS = 604800
SESSION_TTL_US = SESSION_TTL_SECONDS * 1_000_000
DAY_US = 86_400 * 1_000_000
EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)

# JSON keys whose values are timestamps produced by the backend clock.
TIMESTAMP_FIELDS = frozenset(
    {
        "created_at",
        "updated_at",
        "deleted_at",
        "committed_at",
        "failed_at",
        "expires_at",
        "revoked_at",
        "last_used_at",
        "last_seen_at",
    }
)

MINTED_TIMESTAMP_COLUMNS = frozenset(
    {
        "created_at",
        "updated_at",
        "deleted_at",
        "committed_at",
        "failed_at",
        "expires_at",
        "revoked_at",
        "last_used_at",
        "last_seen_at",
    }
)

# Columns on rows created in the round that hold engine-minted secrets/ids
# which cannot be remapped via the response ledger or natural keys.
MINTED_SECRET_COLUMNS: dict[str, tuple[str, ...]] = {
    "sessions": ("id", "session_token_hash"),
    "api_keys": ("token_hash",),
    # Added by the expanded write round's scratch admin-created user:
    # random argon2 salt hash and random session security stamp UUID.
    "identities": ("password_hash", "session_security_stamp"),
}

CHECK_NAMES: tuple[str, ...] = (
    "sqlite_golden_snapshot_parity",
    "sqlite_golden_snapshot_determinism",
    "write_round_api_diff",
    "write_round_db_parity",
    "empty_generator_parity",
)


class CheckFailure(AssertionError):
    pass


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise CheckFailure(message)


def _utc_now() -> datetime:
    return datetime.now(timezone.utc)


def _utc_today() -> str:
    return datetime.now(timezone.utc).date().isoformat()


def _parse_rfc3339(text: str) -> datetime:
    if not isinstance(text, str):
        raise CheckFailure(f"expected timestamp string, got {text!r}")
    normalized = text[:-1] + "+00:00" if text.endswith("Z") else text
    try:
        parsed = datetime.fromisoformat(normalized)
    except ValueError as exc:
        raise CheckFailure(f"invalid RFC3339 timestamp {text!r}") from exc
    if parsed.tzinfo is None or parsed.utcoffset() is None:
        raise CheckFailure(f"naive timestamp {text!r}")
    return parsed.astimezone(timezone.utc)


_RFC3339_UTC_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d+))?(Z|\+00:00)$"
)


def _dt_to_us(value: datetime) -> int:
    if value.tzinfo is None:
        raise CheckFailure(f"naive datetime {value!r}")
    return (value.astimezone(timezone.utc) - EPOCH) // timedelta(microseconds=1)


def validate_api_timestamp_string(value: Any, context: str) -> datetime:
    """Validate exact RFC3339 UTC chrono AutoSi format/precision.

    Backend serializers use chrono's serde `AutoSi` formatter: no fraction, or
    exactly 3/6/9 fractional digits matching the value's precision, with a
    zero UTC offset (`Z` for serde, `+00:00` for chrono `to_rfc3339`).
    """
    if not isinstance(value, str):
        raise CheckFailure(f"{context}: timestamp is not a string: {value!r}")
    match = _RFC3339_UTC_RE.match(value)
    if not match:
        raise CheckFailure(f"{context}: timestamp is not RFC3339 UTC: {value!r}")
    base, fraction, offset = match.groups()
    if offset not in ("Z", "+00:00"):
        raise CheckFailure(f"{context}: timestamp has non-UTC offset: {value!r}")
    if fraction is not None and len(fraction) not in (3, 6, 9):
        raise CheckFailure(
            f"{context}: timestamp fraction must have 3, 6, or 9 digits: {value!r}"
        )
    nanos = int((fraction or "").ljust(9, "0")) if fraction else 0
    if nanos == 0:
        canonical_len = 0
    elif nanos % 1_000_000 == 0:
        canonical_len = 3
    elif nanos % 1_000 == 0:
        canonical_len = 6
    else:
        canonical_len = 9
    actual_len = len(fraction) if fraction else 0
    if actual_len != canonical_len:
        raise CheckFailure(
            f"{context}: timestamp precision {value!r} is not canonical chrono "
            f"AutoSi (expected {canonical_len} fractional digits)"
        )
    micros = nanos // 1_000
    text = base
    if micros:
        text += f".{micros:06d}"
    text += "+00:00"
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError as exc:
        raise CheckFailure(f"{context}: invalid RFC3339 timestamp {value!r}") from exc
    if parsed.tzinfo is None or parsed.utcoffset() != timedelta(0):
        raise CheckFailure(f"{context}: timestamp is not UTC: {value!r}")
    return parsed.astimezone(timezone.utc)


def _timestamp_format_signature(value: Any, context: str) -> str:
    """Serialization signature: UTC offset style + seconds/fractional precision.

    Exact fractional digit count in chrono AutoSi is value-dependent (e.g.
    `.500Z` vs `.406035Z`), so `validate_api_timestamp_string` pins each value
    to its canonical AutoSi width; the cross-engine signature pins the
    serializer's offset style (`Z` vs `+00:00`) and whether fractional seconds
    are emitted at all (seconds vs fractional). Both are compared even when
    the value itself is masked.
    """
    validate_api_timestamp_string(value, context)
    match = _RFC3339_UTC_RE.match(value)
    if not match:
        raise CheckFailure(f"{context}: timestamp is not RFC3339 UTC: {value!r}")
    fraction = match.group(2) or ""
    precision_class = "fractional" if fraction else "seconds"
    return f"{match.group(3)}:{precision_class}"


def _apply_pointer_preserve_null(
    node: Any,
    tokens: Sequence[Any],
    path: tuple[str | int, ...],
    masked_paths: set[tuple[str | int, ...]],
) -> tuple[Any, int]:
    """Apply a snapshot pointer mask but preserve JSON null as null."""
    if not tokens:
        masked_paths.add(path)
        return (snapshot.MASKED_VALUE if node is not None else None), 1
    token = tokens[0]
    rest = tokens[1:]
    if token.kind == "key":
        key = str(token.value)
        if isinstance(node, dict) and key in node:
            new_child, count = _apply_pointer_preserve_null(
                node[key], rest, path + (key,), masked_paths
            )
            if count:
                updated = dict(node)
                updated[key] = new_child
                return updated, count
        elif isinstance(node, list) and key.isdigit():
            index = int(key)
            if 0 <= index < len(node):
                new_child, count = _apply_pointer_preserve_null(
                    node[index], rest, path + (index,), masked_paths
                )
                if count:
                    updated = list(node)
                    updated[index] = new_child
                    return updated, count
        return node, 0
    if token.kind == "index":
        index = int(token.value)
        if isinstance(node, list) and 0 <= index < len(node):
            new_child, count = _apply_pointer_preserve_null(
                node[index], rest, path + (index,), masked_paths
            )
            if count:
                updated = list(node)
                updated[index] = new_child
                return updated, count
        return node, 0
    if isinstance(node, list):
        total = 0
        updated = list(node)
        for index, item in enumerate(node):
            new_item, count = _apply_pointer_preserve_null(
                item, rest, path + (index,), masked_paths
            )
            if count:
                updated[index] = new_item
                total += count
        return (updated, total) if total else (node, 0)
    if isinstance(node, dict):
        total = 0
        updated = dict(node)
        for key in node:
            new_item, count = _apply_pointer_preserve_null(
                node[key], rest, path + (key,), masked_paths
            )
            if count:
                updated[key] = new_item
                total += count
        return (updated, total) if total else (node, 0)
    return node, 0


def _normalize_body_preserve_null(body: Any, masks: Sequence[str]) -> Any:
    """Apply masks preserving null, reject unlisted volatile keys, sort keys."""
    node = copy.deepcopy(body)
    masked_paths: set[tuple[str | int, ...]] = set()
    for pointer in masks:
        tokens = snapshot.parse_pointer(pointer)
        node, matched = _apply_pointer_preserve_null(node, tokens, (), masked_paths)
        if matched == 0:
            raise snapshot.NormalizationError(
                f"stale mask pointer {pointer!r}: matched no field"
            )

    def check_volatile(current: Any, path: tuple[str | int, ...]) -> None:
        if isinstance(current, dict):
            for key, value in current.items():
                child_path = path + (key,)
                if (
                    snapshot.is_volatile_key(key)
                    and child_path not in masked_paths
                    and not (key in TIMESTAMP_FIELDS and value is None)
                ):
                    raise snapshot.NormalizationError(
                        "unexpected volatile-looking field at "
                        f"{snapshot.format_json_path(child_path)} (key {key!r}); "
                        "add an explicit mask pointer"
                    )
                check_volatile(value, child_path)
        elif isinstance(current, list):
            for index, value in enumerate(current):
                check_volatile(value, path + (index,))

    check_volatile(node, ())
    return snapshot._sort_json_keys(node)


def _step_interval_us(interval: tuple[datetime, datetime]) -> tuple[int, int]:
    start, end = interval
    return _dt_to_us(start), _dt_to_us(end)


def _require_within_step(
    result: "WriteRoundResult",
    step_name: str,
    value_us: int,
    context: str,
) -> None:
    if step_name not in result.step_intervals:
        raise CheckFailure(f"{context}: unknown write-round step interval {step_name!r}")
    start_us, end_us = _step_interval_us(result.step_intervals[step_name])
    if not (start_us <= value_us <= end_us):
        start, end = result.step_intervals[step_name]
        raise CheckFailure(
            f"{context}: timestamp {_us_to_datetime(value_us).isoformat()} "
            f"outside step {step_name!r} interval [{start.isoformat()}, {end.isoformat()}]"
        )


def _field_action(field: str) -> str:
    return {
        "created_at": "created",
        "updated_at": "updated",
        "deleted_at": "deleted",
        "committed_at": "committed",
        "failed_at": "failed",
        "revoked_at": "revoked",
        "last_used_at": "last_used",
        "last_seen_at": "last_seen",
    }[field]


def _json_pointer_escape(key: str) -> str:
    return key.replace("~", "~0").replace("/", "~1")


def _pointer_for_path(path: tuple[str | int, ...]) -> str:
    if not path:
        return ""
    parts: list[str] = []
    for part in path:
        if isinstance(part, int):
            parts.append(str(part))
        else:
            parts.append(_json_pointer_escape(part))
    return "/" + "/".join(parts)


def _env_with_uv() -> dict[str, str]:
    env = os.environ.copy()
    if shutil.which("uv", path=env.get("PATH")) is not None:
        return env
    for candidate in sorted(Path("/nix/store").glob("*-uv-*/bin/uv"), reverse=True):
        if candidate.is_file() and os.access(candidate, os.X_OK):
            env["PATH"] = str(candidate.parent) + os.pathsep + env.get("PATH", "")
            return env
    return env


def _canonical_uuid(value: str | bytes) -> str:
    return canonical.canonical_uuid(value)


def _is_uuid_text(value: str) -> bool:
    try:
        canonical.canonical_uuid(value)
    except (TypeError, ValueError):
        return False
    return True


# ─── SQLite helpers and guards ───────────────────────────────────────────────


def validate_sqlite_path(path: str | os.PathLike[str], *, must_exist: bool = True) -> Path:
    """Guarded absolute SQLite path (delegates to api_snapshot's strict guard)."""
    try:
        return snapshot.validate_sqlite_db_path(path)
    except snapshot.SnapshotError as exc:
        raise CheckFailure(str(exc)) from exc


def sqlite_url(path: Path) -> str:
    resolved = validate_sqlite_path(path)
    url = f"sqlite://{resolved}"
    if "?" in url or "#" in url:
        raise CheckFailure(f"plain SQLite URL must not contain query/fragment: {url}")
    return url


def open_sqlite_readonly(path: Path) -> sqlite3.Connection:
    resolved = validate_sqlite_path(path)
    quoted = urllib.parse.quote(str(resolved), safe="/")
    conn = sqlite3.connect(f"file:{quoted}?mode=ro", uri=True)
    conn.row_factory = sqlite3.Row
    try:
        conn.execute("PRAGMA query_only = ON")
    except sqlite3.Error:
        conn.close()
        raise
    return conn


def checkpoint_and_copy_sqlite(source: Path, destination: Path) -> Path:
    """Checkpoint a stopped SQLite file (WAL folded in) and copy it safely."""
    resolved_source = validate_sqlite_path(source)
    resolved_dest = Path(os.path.realpath(destination))
    if resolved_dest == Path(os.path.realpath(DEFAULT_GOLDEN_DIR)):
        raise CheckFailure("refusing to write inside data/validation/golden/")
    if resolved_dest.exists():
        raise CheckFailure(f"refusing to overwrite existing copy: {destination}")
    resolved_dest.parent.mkdir(parents=True, exist_ok=True)
    # Checkpoint requires a writable handle even though no rows change.
    conn = sqlite3.connect(str(resolved_source), timeout=5, isolation_level=None)
    try:
        row = conn.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()
        if row is None or int(row[0]) != 0:
            raise CheckFailure(f"SQLite WAL checkpoint busy for {resolved_source}: {row!r}")
        integrity = [tuple(r) for r in conn.execute("PRAGMA integrity_check").fetchall()]
        _require(integrity == [("ok",)], f"SQLite integrity_check failed for {resolved_source}: {integrity}")
    finally:
        conn.close()
    wal = resolved_source.with_name(resolved_source.name + "-wal")
    if wal.exists() and wal.stat().st_size > 0:
        raise CheckFailure(f"SQLite WAL file still non-empty after checkpoint: {wal}")
    shutil.copy2(resolved_source, resolved_dest)
    return resolved_dest


def copy_pristine_sqlite(source: Path, destination: Path) -> Path:
    resolved_source = validate_sqlite_path(source)
    if destination.exists():
        raise CheckFailure(f"refusing to overwrite existing SQLite copy: {destination}")
    destination.parent.mkdir(parents=True, exist_ok=True)
    resolved_dest_path = Path(os.path.realpath(destination.parent)) / destination.name
    if resolved_dest_path == Path(os.path.realpath(DEFAULT_GOLDEN_DIR)) or (
        Path(os.path.realpath(DEFAULT_GOLDEN_DIR)) in resolved_dest_path.parents
    ):
        raise CheckFailure("refusing to write inside data/validation/golden/")
    shutil.copy2(resolved_source, destination)
    validate_sqlite_path(destination)
    return destination


def validate_fresh_sqlite_path(path: Path) -> Path:
    """Guard a not-yet-created SQLite path under /tmp or data/validation."""
    raw = str(path)
    if not raw or "\x00" in raw or raw.strip() != raw:
        raise CheckFailure(f"invalid SQLite path: {raw!r}")
    if raw == ":memory:" or raw.startswith("file:") or "?" in raw or "#" in raw:
        raise CheckFailure(f"SQLite path must be a plain absolute path: {raw!r}")
    candidate = Path(raw)
    if not candidate.is_absolute():
        raise CheckFailure(f"SQLite path must be absolute: {raw!r}")
    resolved = Path(os.path.realpath(candidate))
    golden = Path(os.path.realpath(DEFAULT_GOLDEN_DIR))
    validation_dir = Path(os.path.realpath(VALIDATION_DIR))
    if resolved == golden or golden in resolved.parents:
        raise CheckFailure(f"SQLite path must not target golden tree: {raw!r}")
    roots = [Path("/tmp"), Path("/private/tmp"), validation_dir]
    if not any(resolved == root or root in resolved.parents for root in roots):
        raise CheckFailure(f"SQLite path must live under /tmp or data/validation/: {raw!r}")
    if resolved.exists():
        raise CheckFailure(f"fresh SQLite path already exists: {raw}")
    return Path(candidate.parent.resolve()) / candidate.name


def sqlite_apply_migrations(db_path: Path) -> None:
    """Create a fresh SQLite file via ``sqlx migrate run`` (baseline only)."""
    if db_path.exists():
        raise CheckFailure(f"fresh SQLite path already exists: {db_path}")
    db_path.parent.mkdir(parents=True, exist_ok=True)
    validate_fresh_sqlite_path(db_path)
    # sqlx sqlite migrate run does not create a missing database file by
    # itself; create the empty file first, then let sqlx apply the baseline.
    db_path.touch()
    sqlx = shutil.which("sqlx")
    if not sqlx:
        raise CheckFailure("sqlx CLI not found in PATH")
    database_url = f"sqlite://{Path(os.path.realpath(db_path))}"
    proc = subprocess.run(
        [
            sqlx,
            "migrate",
            "run",
            "--source",
            str(REPO_ROOT / "backend" / "migrations" / "sqlite"),
            "--database-url",
            database_url,
        ],
        capture_output=True,
        text=True,
        timeout=120,
    )
    if proc.returncode != 0:
        raise CheckFailure(
            f"sqlx migrate run (sqlite) failed ({proc.returncode}): "
            f"{proc.stderr.strip() or proc.stdout.strip()}"
        )
    validate_sqlite_path(db_path)
    conn = open_sqlite_readonly(db_path)
    try:
        versions = [
            (int(row[0]), int(row[1]))
            for row in conn.execute(
                "SELECT version, success FROM _sqlx_migrations ORDER BY version"
            ).fetchall()
        ]
    finally:
        conn.close()
    _require(versions == [(1, 1)], f"fresh SQLite migrations expected v1, got {versions!r}")
    _verify_sqlx_sqlite_info(db_path)


def _verify_sqlx_sqlite_info(db_path: Path) -> None:
    sqlx = shutil.which("sqlx")
    if not sqlx:
        raise CheckFailure("sqlx CLI not found in PATH")
    proc = subprocess.run(
        [
            sqlx,
            "migrate",
            "info",
            "--source",
            str(REPO_ROOT / "backend" / "migrations" / "sqlite"),
            "--database-url",
            sqlite_url(db_path),
        ],
        capture_output=True,
        text=True,
        timeout=60,
    )
    if proc.returncode != 0:
        raise CheckFailure(f"sqlx migrate info failed: {proc.stderr or proc.stdout}")
    output = (proc.stdout + "\n" + proc.stderr).lower()
    _require("installed" in output and "baseline" in output, f"sqlx migrate info unexpected: {output!r}")
    _require("pending" not in output, f"sqlx migrate info reports pending migrations: {output!r}")


# ─── Process / port helpers ──────────────────────────────────────────────────


def _host_port(base_url: str) -> tuple[str, int]:
    parsed = urllib.parse.urlparse(base_url)
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port
    if port is None:
        raise CheckFailure(f"backend URL missing port: {base_url!r}")
    return host, port


def port_is_open(host: str, port: int) -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.settimeout(0.3)
        return sock.connect_ex((host, port)) == 0


def require_port_free(base_url: str) -> None:
    host, port = _host_port(base_url)
    if port_is_open(host, port):
        raise CheckFailure(
            f"port {port} is already in use; refusing to start (never kill unknown processes)"
        )


def require_port_closed(base_url: str) -> None:
    host, port = _host_port(base_url)
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        if not port_is_open(host, port):
            return
        time.sleep(0.05)
    raise CheckFailure(f"port {port} is still open after stopping backend")


_ACTIVE_BACKENDS: list["Phase6Backend"] = []


def stop_backends(*backends: "Phase6Backend") -> list[Exception]:
    """Stop every backend even if one stop raises; return all stop errors."""
    errors: list[Exception] = []
    for backend in backends:
        try:
            backend.stop()
        except Exception as exc:  # noqa: BLE001 - callers decide how to surface
            errors.append(exc)
    return errors


def _stop_active_backends() -> list[Exception]:
    return stop_backends(*list(_ACTIVE_BACKENDS))


class Phase6Backend:
    """Run a specific engine binary on the fixed validation port."""

    def __init__(
        self,
        binary: Path,
        database_url: str,
        base_url: str,
        *,
        log_path: Path | None = None,
    ) -> None:
        self.binary = binary
        self.database_url = database_url
        self.base_url = require_validation_backend(base_url)
        self.log_path = log_path
        self._proc: subprocess.Popen[bytes] | None = None
        self._log_file = None
        self._engine = self._validate_database_target()

    def _validate_database_target(self) -> str:
        if self.database_url.startswith("sqlite://"):
            raw_path = self.database_url[len("sqlite://") :]
            if raw_path.startswith("/"):
                path = validate_sqlite_path(raw_path)
            else:
                raise CheckFailure(
                    f"SQLite URL must be plain sqlite:///abs/path, got {self.database_url!r}"
                )
            if "?" in self.database_url or "#" in self.database_url:
                raise CheckFailure("SQLite backend URL must not have query/fragment")
            self.database_url = sqlite_url(path)
            return "sqlite"
        require_validation_target(self.database_url)
        return "postgres"

    @property
    def health_url(self) -> str:
        return f"{self.base_url}/api/health"

    def _health_ok(self) -> bool:
        try:
            with urllib.request.urlopen(self.health_url, timeout=1.0) as response:
                return response.status == 200 and response.read().strip() == b"ok"
        except Exception:
            return False

    def start(self, *, timeout: float = 40.0) -> None:
        if self._proc is not None and self._proc.poll() is None:
            return
        if not self.binary.is_file():
            raise CheckFailure(f"backend binary missing: {self.binary}")
        require_port_free(self.base_url)
        host, port = _host_port(self.base_url)
        env = os.environ.copy()
        env.update(
            {
                "DATABASE_URL": self.database_url,
                "APP_HOST": host,
                "APP_PORT": str(port),
                "SESSION_COOKIE_SECURE": "false",
                "SESSION_TTL_SECONDS": str(SESSION_TTL_SECONDS),
                "MCP_ALLOWED_HOSTS": (
                    f"127.0.0.1:{port},localhost:{port}"
                ),
                "RUST_LOG": env.get("RUST_LOG", "warn"),
            }
        )
        env.pop("CALCO_CONFIG_FILE", None)
        if self.log_path is not None:
            self.log_path.parent.mkdir(parents=True, exist_ok=True)
            self._log_file = open(self.log_path, "ab")
            stdout: Any = self._log_file
        else:
            stdout = subprocess.DEVNULL
        self._proc = subprocess.Popen(
            [str(self.binary)],
            cwd=REPO_ROOT,
            env=env,
            stdout=stdout,
            stderr=subprocess.STDOUT,
        )
        _ACTIVE_BACKENDS.append(self)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self._proc.poll() is not None:
                tail = ""
                if self.log_path and self.log_path.is_file():
                    tail = self.log_path.read_text(errors="replace")[-1500:]
                raise CheckFailure(
                    f"backend exited early with status {self._proc.returncode}: {tail}"
                )
            if self._health_ok():
                return
            time.sleep(0.1)
        self.stop()
        raise CheckFailure(f"backend did not become healthy at {self.health_url}")

    def stop(self) -> None:
        try:
            if self._proc is not None:
                if self._proc.poll() is None:
                    self._proc.terminate()
                    try:
                        self._proc.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        self._proc.kill()
                        self._proc.wait(timeout=10)
                self._proc = None
            if self._log_file is not None:
                self._log_file.close()
                self._log_file = None
        finally:
            if self in _ACTIVE_BACKENDS:
                _ACTIVE_BACKENDS.remove(self)
        require_port_closed(self.base_url)

    def __enter__(self) -> "Phase6Backend":
        self.start()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.stop()


@dataclass
class Phase6Context:
    validation_url: str
    dev_url: str
    pg_backend_url: str
    sqlite_backend_url: str
    golden_dir: Path
    manifest_path: Path
    dump_path: Path
    seed_refs_path: Path
    temp_root: Path
    dev_before_snapshot: dict[str, Any] | None = None
    pg_binary: Path | None = None
    sqlite_binary: Path | None = None
    cache: dict[str, Any] = field(default_factory=dict)


def build_backend_binaries(ctx: Phase6Context) -> tuple[Path, Path]:
    """Build PG and SQLite backends into separate target dirs under temp_root."""
    if ctx.pg_binary is not None and ctx.sqlite_binary is not None:
        return ctx.pg_binary, ctx.sqlite_binary
    cargo = shutil.which("cargo")
    if not cargo:
        raise CheckFailure("cargo not found in PATH")
    manifest_path = str(REPO_ROOT / "backend" / "Cargo.toml")
    pg_target = ctx.temp_root / "target-pg"
    sqlite_target = ctx.temp_root / "target-sqlite"
    pg_cmd = [
        cargo,
        "build",
        "--locked",
        "--manifest-path",
        manifest_path,
        "--target-dir",
        str(pg_target),
    ]
    sqlite_cmd = [
        cargo,
        "build",
        "--locked",
        "--manifest-path",
        manifest_path,
        "--no-default-features",
        "--features",
        "engine-sqlite",
        "--target-dir",
        str(sqlite_target),
    ]
    log_dir = ctx.temp_root / "build-logs"
    log_dir.mkdir(parents=True, exist_ok=True)
    procs = []
    for name, command in (("pg", pg_cmd), ("sqlite", sqlite_cmd)):
        out_path = log_dir / f"cargo-{name}.log"
        out_file = open(out_path, "wb")
        proc = subprocess.Popen(
            command,
            cwd=REPO_ROOT,
            stdout=out_file,
            stderr=subprocess.STDOUT,
        )
        procs.append((name, proc, out_file, out_path))
    failures = []
    for name, proc, out_file, out_path in procs:
        rc = proc.wait()
        out_file.close()
        if rc != 0:
            tail = out_path.read_text(errors="replace")[-3000:]
            failures.append(f"{name} cargo build failed ({rc}):\n{tail}")
    if failures:
        raise CheckFailure("\n".join(failures))
    pg_binary = pg_target / "debug" / "calco-backend"
    sqlite_binary = sqlite_target / "debug" / "calco-backend"
    _require(pg_binary.is_file(), f"PG backend binary missing: {pg_binary}")
    _require(sqlite_binary.is_file(), f"SQLite backend binary missing: {sqlite_binary}")
    ctx.pg_binary = pg_binary
    ctx.sqlite_binary = sqlite_binary
    return pg_binary, sqlite_binary


# ─── Golden DB restore, migration, dev guard ─────────────────────────────────


def dev_content_snapshot(dev_url: str) -> dict[str, Any]:
    """Read-only per-table checksums of the dev database (never writes)."""
    require_dev_source(dev_url)
    from checks.phase0_acceptance import dev_content_snapshot as _phase0_snapshot

    return _phase0_snapshot(dev_url)


def restore_golden_and_verify(ctx: Phase6Context) -> None:
    """Run ``just validation-load`` and require the manifest to match exactly."""
    just_binary = shutil.which("just")
    env = _env_with_uv()
    env["CALCO_VALIDATION_DB_URL"] = ctx.validation_url
    env["CALCO_VALIDATION_DUMP"] = str(ctx.dump_path)
    env["CALCO_VALIDATION_MANIFEST"] = str(ctx.manifest_path)
    env["CALCO_VALIDATION_GOLDEN_DIR"] = str(ctx.golden_dir)
    env["CALCO_VALIDATION_REFS"] = str(ctx.seed_refs_path)
    if just_binary:
        proc = subprocess.run(
            [just_binary, "validation-load"],
            cwd=REPO_ROOT,
            env=env,
            capture_output=True,
            text=True,
            timeout=180,
        )
        if proc.returncode != 0:
            raise CheckFailure(
                f"just validation-load failed ({proc.returncode}): "
                f"{proc.stderr.strip() or proc.stdout.strip()}"
            )
    else:
        proc = subprocess.run(
            [
                sys.executable,
                str(TOOL_DIR / "load.py"),
                "--database-url",
                ctx.validation_url,
                "--dump",
                str(ctx.dump_path),
            ],
            cwd=TOOL_DIR,
            env=env,
            capture_output=True,
            text=True,
            timeout=180,
        )
        if proc.returncode != 0:
            raise CheckFailure(
                f"load.py failed: {proc.stderr.strip() or proc.stdout.strip()}"
            )
    verify_validation_manifest(ctx)


def verify_validation_manifest(ctx: Phase6Context) -> None:
    expected = json.loads(ctx.manifest_path.read_text(encoding="utf-8"))
    actual = freeze.compute_manifest(ctx.validation_url)
    _require(
        actual.get("format_version") == expected.get("format_version"),
        "validation manifest format mismatch",
    )
    mismatched = [
        table
        for table in sorted(set(expected["tables"]) | set(actual["tables"]))
        if expected["tables"].get(table) != actual["tables"].get(table)
    ]
    _require(
        not mismatched,
        f"calco_validation manifest mismatch after restore for tables: {mismatched}",
    )


def migrate_validation_to(
    ctx: Phase6Context,
    target: Path,
    *,
    with_manifest: bool,
    expect_clean: bool = True,
) -> dict[str, Any]:
    """Run the Phase 5 migrator from read-only calco_validation into target."""
    if target.exists():
        raise CheckFailure(f"migration target already exists: {target}")
    report_path = target.with_name(target.name + ".report.json")
    if report_path.exists():
        report_path.unlink()
    args = [
        sys.executable,
        str(TOOL_DIR / "migrate.py"),
        "migrate",
        "--source-url",
        ctx.validation_url,
        "--target",
        str(target),
        "--report",
        str(report_path),
    ]
    if with_manifest:
        args.extend(["--manifest", str(ctx.manifest_path)])
    proc = subprocess.run(
        args,
        cwd=TOOL_DIR,
        env=_env_with_uv(),
        capture_output=True,
        text=True,
        timeout=300,
    )
    report: dict[str, Any] | None = None
    if report_path.is_file():
        report = json.loads(report_path.read_text(encoding="utf-8"))
    if proc.returncode != 0:
        failures = report.get("failures") if isinstance(report, dict) else None
        raise CheckFailure(
            f"migrator failed ({proc.returncode}) for {target}: "
            f"{proc.stderr.strip() or proc.stdout.strip()[-1500:]} failures={failures!r}"
        )
    _require(report is not None, "migrator did not write a report")
    if expect_clean:
        _require(report.get("clean") is True, f"migration report not clean: {report.get('failures')!r}")
        _require(report.get("failures") == [], f"migration report has failures: {report.get('failures')!r}")
        _require(
            report.get("checks", {}).get("sqlx_migrations", {}).get("valid") is True,
            "migration report sqlx_migrations bookkeeping not valid",
        )
        if with_manifest:
            _require(
                report.get("checks", {}).get("manifest") == {"checked": True, "valid": True},
                f"migration manifest check not clean: {report.get('checks', {}).get('manifest')!r}",
            )
    return report


def prepare_golden_base_db(
    ctx: Phase6Context, *, name: str = "base.db"
) -> tuple[Path, dict[str, Any]]:
    """Restore golden, verify manifest, migrate a fresh base DB with clean report."""
    restore_golden_and_verify(ctx)
    target = ctx.temp_root / name
    report = migrate_validation_to(ctx, target, with_manifest=True)
    _require(
        report["source_database"] == "calco_validation",
        f"migration source database unexpected: {report['source_database']!r}",
    )
    return target, report


# ─── (a) SQLite golden snapshot parity/determinism ───────────────────────────


def _assert_snapshot_expected(index: Mapping[str, Any], files: Mapping[str, Any] | None = None) -> None:
    requests = index.get("requests")
    _require(isinstance(requests, list), "snapshot index missing requests list")
    ids = [entry.get("id") for entry in requests]
    spec_ids = [spec.id for spec in snapshot.build_request_specs(snapshot.SeedRefs.from_file(DEFAULT_SEED_REFS))]
    _require(ids == spec_ids, "capture request list differs from fixed snapshot request list")
    for entry in requests:
        status = int(entry["status"])
        expected = int(entry["expected_status"])
        _require(status == expected, f"{entry['id']}: recorded status {status} != expected {expected}")
        _require(status < 500, f"{entry['id']}: recorded 5xx status {status}")
        _require(int(entry["status"]) < 500, f"{entry['id']}: 5xx status")


def capture_sqlite_snapshot(
    ctx: Phase6Context,
    sqlite_copy: Path,
    out_dir: Path,
) -> dict[str, Any]:
    """Start SQLite backend on a fresh copy and capture the fixed snapshot."""
    validate_sqlite_path(sqlite_copy)
    _require(ctx.sqlite_binary is not None, "SQLite binary not built")
    _require(
        Path(os.path.realpath(out_dir)) != Path(os.path.realpath(ctx.golden_dir))
        and Path(os.path.realpath(ctx.golden_dir))
        not in Path(os.path.realpath(out_dir)).parents,
        "refusing to write snapshot output into data/validation/golden/",
    )
    log_path = ctx.temp_root / "logs" / f"{out_dir.name}-sqlite.log"
    backend = Phase6Backend(
        ctx.sqlite_binary,
        sqlite_url(sqlite_copy),
        ctx.sqlite_backend_url,
        log_path=log_path,
    )
    try:
        backend.start()
        snapshot.capture_from_files(
            ctx.sqlite_backend_url,
            ctx.seed_refs_path,
            out_dir,
            sqlite_db=sqlite_copy,
        )
    finally:
        backend.stop()
    require_port_closed(ctx.sqlite_backend_url)
    index = json.loads((out_dir / "index.json").read_text(encoding="utf-8"))
    _assert_snapshot_expected(index)
    _require(
        index.get("mask_allowlist")
        == {
            "alex-auth-api-keys": ["items[*].last_used_at"],
            "sam-auth-api-keys": ["items[*].last_used_at"],
        },
        "capture mask allowlist differs from documented fixed masks",
    )
    expected_files = {f"{entry['id']}.json" for entry in index["requests"]} | {"index.json"}
    actual_files = {p.name for p in out_dir.iterdir() if p.is_file()}
    _require(actual_files == expected_files, f"capture file set mismatch: {sorted(actual_files ^ expected_files)}")
    return index


def run_sqlite_golden_captures(ctx: Phase6Context) -> dict[str, Any]:
    """Prepare base.db, capture two pristine copies, return shared results."""
    if "golden_captures" in ctx.cache:
        return ctx.cache["golden_captures"]
    build_backend_binaries(ctx)
    base_db, migrate_report = prepare_golden_base_db(ctx)
    copy_a = copy_pristine_sqlite(base_db, ctx.temp_root / "golden-copy-a.db")
    copy_b = copy_pristine_sqlite(base_db, ctx.temp_root / "golden-copy-b.db")
    dir_a = ctx.temp_root / "capture-a"
    dir_b = ctx.temp_root / "capture-b"
    index_a = capture_sqlite_snapshot(ctx, copy_a, dir_a)
    index_b = capture_sqlite_snapshot(ctx, copy_b, dir_b)
    result = {
        "base_db": base_db,
        "migrate_report": migrate_report,
        "copy_a": copy_a,
        "copy_b": copy_b,
        "dir_a": dir_a,
        "dir_b": dir_b,
        "index_a": index_a,
        "index_b": index_b,
    }
    ctx.cache["golden_captures"] = result
    return result


def check_sqlite_golden_snapshot_parity(ctx: Phase6Context) -> str:
    result = run_sqlite_golden_captures(ctx)
    diffs_a = snapshot.diff_directories(ctx.golden_dir, result["dir_a"])
    diffs_b = snapshot.diff_directories(ctx.golden_dir, result["dir_b"])
    _require(not diffs_a, "SQLite capture A differs from golden: " + "\n".join(diffs_a[:20]))
    _require(not diffs_b, "SQLite capture B differs from golden: " + "\n".join(diffs_b[:20]))
    report = result["migrate_report"]
    _require(report["clean"] is True and report["failures"] == [], "migrate report not clean before capture")
    return (
        f"migrate report clean; captures A/B diff golden empty "
        f"({len(result['index_a']['requests'])} requests, 0 diffs, no 5xx)"
    )


def check_sqlite_golden_snapshot_determinism(ctx: Phase6Context) -> str:
    result = run_sqlite_golden_captures(ctx)
    dir_a: Path = result["dir_a"]
    dir_b: Path = result["dir_b"]
    names_a = sorted(p.name for p in dir_a.iterdir() if p.is_file())
    names_b = sorted(p.name for p in dir_b.iterdir() if p.is_file())
    _require(names_a == names_b, f"capture file lists differ: {names_a} vs {names_b}")
    different = [
        name
        for name in names_a
        if (dir_a / name).read_bytes() != (dir_b / name).read_bytes()
    ]
    _require(not different, f"two SQLite captures are not byte-identical: {different}")
    _require("index.json" in names_a, "index.json missing from capture")
    return (
        f"two fresh captures byte-identical including index.json "
        f"({len(names_a)} files, {len(names_a) - 1} requests)"
    )


# ─── (b) Deterministic write round ───────────────────────────────────────────


def _replace_strings(value: Any, replacements: Mapping[str, str]) -> Any:
    """Replace exact substrings in every string value recursively."""
    if not replacements:
        return copy.deepcopy(value)
    ordered = sorted(replacements.items(), key=lambda item: len(item[0]), reverse=True)

    def walk(node: Any) -> Any:
        if isinstance(node, str):
            text = node
            for old, new in ordered:
                if old and old in text:
                    text = text.replace(old, new)
            return text
        if isinstance(node, dict):
            return {key: walk(child) for key, child in node.items()}
        if isinstance(node, list):
            return [walk(child) for child in node]
        return node

    return walk(value)


def _response_ids_with_paths(value: Any, path: str = "$") -> list[tuple[str, str]]:
    found: list[tuple[str, str]] = []
    if isinstance(value, dict):
        for key, child in value.items():
            child_path = f"{path}.{key}"
            if key == "id" and isinstance(child, str) and child:
                found.append((child_path, child))
            else:
                found.extend(_response_ids_with_paths(child, child_path))
    elif isinstance(value, list):
        for index, child in enumerate(value):
            found.extend(_response_ids_with_paths(child, f"{path}[{index}]"))
    return found


def canonical_uuid_tokens(
    ledger: Mapping[str, str],
    *,
    golden_uuids: frozenset[str] | set[str] | None = None,
) -> tuple[dict[str, str], dict[str, str]]:
    """Return (uuid -> <logical>, <logical> -> uuid) canonical maps.

    Refuses to tokenize any golden-row UUID: the write-round ledger may contain
    only ids minted in the round.
    """
    golden = {canonical.canonical_uuid(value) for value in (golden_uuids or ())}
    by_uuid: dict[str, list[str]] = defaultdict(list)
    for name, raw in ledger.items():
        if not isinstance(raw, str) or not _is_uuid_text(raw):
            raise CheckFailure(f"ledger value for {name!r} is not a UUID: {raw!r}")
        normalized = canonical.canonical_uuid(raw)
        if normalized in golden:
            raise CheckFailure(
                f"ledger entry {name!r} maps golden-row UUID {normalized}; "
                "refusing to tokenize golden ids"
            )
        by_uuid[normalized].append(name)
    token_by_uuid: dict[str, str] = {}
    uuid_by_token: dict[str, str] = {}
    for uuid_text, names in by_uuid.items():
        explicit = sorted(name for name in names if "#" not in name)
        chosen = explicit[0] if explicit else sorted(names)[0]
        token = f"<{chosen}>"
        if token in uuid_by_token and uuid_by_token[token] != uuid_text:
            raise CheckFailure(f"ledger logical token collision: {token}")
        token_by_uuid[uuid_text] = token
        uuid_by_token[token] = uuid_text
    return token_by_uuid, uuid_by_token


@dataclass
class WriteRoundResult:
    engine: str
    ledger: dict[str, str]
    steps: list[dict[str, Any]]
    side_effects: dict[str, Any]
    secret_replacements: dict[str, str]
    started_at: datetime
    finished_at: datetime
    golden_uuids: frozenset[str] = field(default_factory=frozenset)
    step_intervals: dict[str, tuple[datetime, datetime]] = field(default_factory=dict)
    uuid_actions: dict[str, dict[str, list[str]]] = field(default_factory=dict)
    natural_actions: dict[str, dict[str, list[str]]] = field(default_factory=dict)
    identity_login_steps: dict[str, list[str]] = field(default_factory=dict)
    api_key_expiry_days: dict[str, int | None] = field(default_factory=dict)
    row_step_hints: dict[tuple[str, str], str] = field(default_factory=dict)
    session_revoked_steps: list[str] = field(default_factory=list)
    step_creation_order: dict[str, list[str]] = field(default_factory=dict)
    import_error_order: dict[tuple[str, str], list[int | None]] = field(
        default_factory=dict
    )
    token_by_uuid: dict[str, str] = field(init=False)
    uuid_by_token: dict[str, str] = field(init=False)

    def __post_init__(self) -> None:
        self.golden_uuids = frozenset(
            canonical.canonical_uuid(value) for value in self.golden_uuids
        )
        self.token_by_uuid, self.uuid_by_token = canonical_uuid_tokens(
            self.ledger, golden_uuids=self.golden_uuids
        )

    def ledger_uuid_set(self) -> set[str]:
        return set(self.token_by_uuid)

    def actions_for_token(self, token: str) -> dict[str, list[str]]:
        raw = self.uuid_by_token.get(token)
        if raw is None:
            return {}
        return self.uuid_actions.get(raw, {})

    def explicit_uuid(self, logical_name: str) -> str:
        if logical_name not in self.ledger:
            raise CheckFailure(f"missing write-round ledger entry {logical_name!r}")
        return canonical.canonical_uuid(self.ledger[logical_name])

    def logical_token(self, logical_name: str) -> str:
        uuid_text = self.explicit_uuid(logical_name)
        return self.token_by_uuid[uuid_text]

    def uuid_for_ledger(self, logical_name: str) -> str:
        return self.explicit_uuid(logical_name)


def _http_request_raw(
    url: str,
    method: str,
    headers: Mapping[str, str],
    raw_body: bytes,
) -> tuple[int, Any, bytes]:
    request = urllib.request.Request(
        url, data=raw_body, headers=dict(headers), method=method
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.status, response.headers, response.read()
    except urllib.error.HTTPError as error:
        try:
            raw = error.read()
        except Exception:  # pragma: no cover - defensive around rare read errors
            raw = b""
        return error.code, error.headers, raw


class WriteRoundClient:
    def __init__(
        self,
        base_url: str,
        refs: snapshot.SeedRefs,
        *,
        engine: str,
        golden_uuids: frozenset[str] | set[str] = frozenset(),
    ) -> None:
        self.base_url = require_validation_backend(base_url)
        self.refs = refs
        self.engine = engine
        self.golden_uuids: set[str] = {
            canonical.canonical_uuid(value) for value in golden_uuids
        }
        self.ledger: dict[str, str] = {}
        self.steps: list[dict[str, Any]] = []
        self.sessions: dict[str, str] = {}
        self.started_at = _utc_now()
        self.finished_at = self.started_at
        self._last_step: str | None = None
        self._step_intervals: dict[str, tuple[datetime, datetime]] = {}
        self._known_uuids: set[str] = set()
        self._actions: dict[str, dict[str, list[str]]] = defaultdict(
            lambda: defaultdict(list)
        )
        self._natural_actions: dict[str, dict[str, list[str]]] = defaultdict(
            lambda: defaultdict(list)
        )
        self._identity_login_steps: dict[str, list[str]] = defaultdict(list)
        self._api_key_expiry_days: dict[str, int | None] = {}
        self._issued_tokens: dict[str, str] = {}
        self._row_step_hints: dict[tuple[str, str], str] = {}
        self._session_revoked_steps: list[str] = []
        self._step_creation_order: dict[str, list[str]] = defaultdict(list)
        self._import_error_order: dict[tuple[str, str], list[int | None]] = {}
        self._key_last_refresh_interval: dict[str, tuple[datetime, datetime]] = {}
        self._key_allowed_steps: dict[str, list[str]] = {}
        self._seed_key_steps: list[str] = []
        self._seed_key_uuid: str | None = None

    def assign_logical(
        self,
        name: str,
        uuid_value: Any,
        *,
        created_step: str | None = None,
    ) -> str:
        if not isinstance(uuid_value, str) or not _is_uuid_text(uuid_value):
            raise CheckFailure(f"step {name!r}: expected UUID id, got {uuid_value!r}")
        normalized = canonical.canonical_uuid(uuid_value)
        if normalized in self.golden_uuids:
            raise CheckFailure(
                f"logical ledger name {name!r} refers to golden-row UUID {normalized}; "
                "refusing to tokenize golden ids"
            )
        existing = self.ledger.get(name)
        if existing is not None and existing != normalized:
            raise CheckFailure(
                f"logical ledger name {name!r} changed from {existing} to {normalized}"
            )
        self.ledger[name] = normalized
        self._known_uuids.add(normalized)
        step = created_step or self._last_step
        if step is None:
            raise CheckFailure(f"assign_logical({name!r}) outside a recorded step")
        self._actions[normalized]["created"] = [step]
        return normalized

    def _record_action(self, uuid_value: str, action: str, step_name: str) -> None:
        normalized = canonical.canonical_uuid(uuid_value)
        steps = self._actions[normalized][action]
        if step_name not in steps:
            steps.append(step_name)

    def mark_action(self, name_or_uuid: str, action: str, step_name: str) -> None:
        if name_or_uuid in self.ledger:
            raw = self.ledger[name_or_uuid]
        else:
            if not _is_uuid_text(name_or_uuid):
                raise CheckFailure(
                    f"cannot mark {action!r} on non-UUID {name_or_uuid!r}"
                )
            raw = canonical.canonical_uuid(name_or_uuid)
        if step_name not in self._step_intervals:
            raise CheckFailure(
                f"mark_action {name_or_uuid!r} references unknown step {step_name!r}"
            )
        self._record_action(raw, action, step_name)

    def record_natural_action(self, kind: str, action: str, step_name: str) -> None:
        steps = self._natural_actions[kind][action]
        if step_name not in steps:
            steps.append(step_name)

    def record_api_key_ttl(self, logical_name: str, days: int | None) -> None:
        if logical_name not in self.ledger:
            raise CheckFailure(f"record_api_key_ttl: missing ledger entry {logical_name!r}")
        self._api_key_expiry_days[logical_name] = days

    def record_api_key_secret(self, logical_name: str, token: str) -> None:
        if logical_name not in self.ledger:
            raise CheckFailure(f"record_api_key_secret: missing ledger entry {logical_name!r}")
        self._issued_tokens[logical_name] = token

    def record_row_step_hint(self, table: str, key: str, step_name: str) -> None:
        self._row_step_hints[(table, key)] = step_name

    def record_import_error_order(
        self,
        import_uuid: str,
        step_name: str,
        ordered_row_numbers: Sequence[int | None],
    ) -> None:
        key = (canonical.canonical_uuid(import_uuid), step_name)
        self._import_error_order[key] = list(ordered_row_numbers)

    def record_session_revoked_step(self, step_name: str) -> None:
        if step_name not in self._session_revoked_steps:
            self._session_revoked_steps.append(step_name)

    def set_seed_key_uuid(self, uuid_value: str) -> None:
        normalized = canonical.canonical_uuid(uuid_value)
        self._seed_key_uuid = normalized
        if self._seed_key_steps:
            self._actions[normalized]["last_used"] = list(self._seed_key_steps)

    def _note_key_use(
        self,
        key_label: str,
        step_name: str,
        step_start: datetime,
        step_end: datetime,
    ) -> None:
        """Record allowed last_used_at refresh steps (60s heartbeat threshold).

        The authentication heartbeat only refreshes last_used_at when it was
        unset or at least 60 seconds old. Track eligible refresh candidate steps
        so validation requires the latest eligible step, not any historical use.
        When a step interval straddles the 60s boundary, accept either the
        previous eligible step or the current step.
        """
        previous = self._key_last_refresh_interval.get(key_label)
        threshold = timedelta(seconds=60)
        if previous is None:
            allowed = [step_name]
        else:
            prev_start, prev_end = previous
            min_gap = step_start - prev_end
            max_gap = step_end - prev_start
            if max_gap < threshold:
                return
            if min_gap >= threshold:
                allowed = [step_name]
            else:
                existing = list(self._key_allowed_steps.get(key_label, []))
                allowed = existing + (
                    [step_name] if step_name not in existing else []
                )
        self._key_last_refresh_interval[key_label] = (step_start, step_end)
        self._key_allowed_steps[key_label] = allowed
        if key_label == "__seed__":
            self._seed_key_steps = list(allowed)
            if self._seed_key_uuid is not None:
                self._actions[self._seed_key_uuid]["last_used"] = list(allowed)
            return
        if key_label not in self.ledger:
            raise CheckFailure(
                f"key-use provenance for unknown issued API key {key_label!r}"
            )
        self._actions[self.ledger[key_label]]["last_used"] = list(allowed)

    def _record_ids(self, step_name: str, parsed: Any) -> None:
        """Record only ids minted in the round (never golden ids)."""
        if parsed is None:
            return
        for json_path, raw_id in _response_ids_with_paths(parsed):
            if not _is_uuid_text(raw_id):
                raise CheckFailure(
                    f"step {step_name!r}: response id at {json_path} is not a UUID: {raw_id!r}"
                )
            normalized = canonical.canonical_uuid(raw_id)
            if normalized in self.golden_uuids:
                # Golden identities/products/keys/meals appear in read and
                # login responses; they stay raw and are never tokenized.
                continue
            if normalized in self._known_uuids:
                continue
            key = f"{step_name}#{json_path}"
            if key in self.ledger:
                raise CheckFailure(f"duplicate response ledger key {key!r}")
            self.ledger[key] = normalized
            self._known_uuids.add(normalized)
            self._record_action(normalized, "created", step_name)
            self._step_creation_order[step_name].append(normalized)

    def _resolve_auth(
        self, step_name: str, auth: str | None
    ) -> tuple[dict[str, str], str | None]:
        headers: dict[str, str] = {"Accept": "application/json"}
        key_label: str | None = None
        if not auth:
            return headers, key_label
        if auth.startswith("session:"):
            label = auth.split(":", 1)[1]
            if label not in self.sessions:
                raise CheckFailure(f"step {step_name!r}: missing session {label!r}")
            headers["Cookie"] = self.sessions[label]
            return headers, key_label
        if auth.startswith("bearer:"):
            label = auth.split(":", 1)[1]
            token = self.refs.api_key(label)
            headers["Authorization"] = f"Bearer {token}"
            return headers, "__seed__"
        if auth.startswith("api_key:"):
            label = auth.split(":", 1)[1]
            if label in ("alex", "alex_seed"):
                headers["Authorization"] = f"Bearer {self.refs.api_key('alex')}"
                return headers, "__seed__"
            logical = f"api_key:{label}"
            if logical in self._issued_tokens:
                headers["Authorization"] = f"Bearer {self._issued_tokens[logical]}"
                return headers, logical
            raise CheckFailure(f"step {step_name!r}: unknown issued API key {label!r}")
        if auth.startswith("mcp:"):
            label = auth.split(":", 1)[1]
            if label in ("alex", "alex_seed"):
                token = self.refs.api_key("alex")
                headers["Authorization"] = f"Bearer {token}"
                headers["Accept"] = "application/json, text/event-stream"
                return headers, "__seed__"
            logical = f"api_key:{label}"
            if logical in self._issued_tokens:
                headers["Authorization"] = f"Bearer {self._issued_tokens[logical]}"
                headers["Accept"] = "application/json, text/event-stream"
                return headers, logical
            raise CheckFailure(f"step {step_name!r}: unknown issued MCP key {label!r}")
        raise CheckFailure(f"step {step_name!r}: unknown auth {auth!r}")

    def _decode_body(
        self, step_name: str, status: int, raw: bytes
    ) -> Any:
        if not raw or not raw.strip():
            return None
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise CheckFailure(
                f"step {step_name!r}: response body is not UTF-8 (status {status})"
            ) from exc
        try:
            return json.loads(text)
        except json.JSONDecodeError:
            if status >= 400:
                return {"non_json_text": text}
            raise CheckFailure(
                f"step {step_name!r}: response body is not JSON (status {status}): "
                f"body prefix: {text[:200]!r}"
            )

    def _http(
        self,
        step_name: str,
        method: str,
        path: str,
        *,
        auth: str | None,
        body: Any,
        expected_status: int,
        extra_headers: Mapping[str, str] | None = None,
        record_body: Any = ...,
        raw_body: bytes | None = None,
    ) -> tuple[Any, Any]:
        headers, key_label = self._resolve_auth(step_name, auth)
        if extra_headers:
            headers.update(extra_headers)
        if step_name in self._step_intervals:
            raise CheckFailure(f"duplicate write-round step name {step_name!r}")
        step_start = _utc_now()
        if raw_body is not None:
            headers.setdefault("Content-Type", "application/json")
            status, response_headers, raw = _http_request_raw(
                f"{self.base_url}{path}", method, headers, raw_body
            )
        else:
            status, response_headers, raw = snapshot._http_request(
                f"{self.base_url}{path}", method, headers, body
            )
        step_end = _utc_now()
        self._step_intervals[step_name] = (step_start, step_end)
        self._last_step = step_name
        if status >= 500:
            raise CheckFailure(
                f"step {step_name!r} server error {status}: {raw[:400]!r}"
            )
        if status != expected_status:
            raise CheckFailure(
                f"step {step_name!r} expected status {expected_status}, got {status}: "
                f"{raw[:400]!r}"
            )
        if key_label is not None and status != 401:
            self._note_key_use(key_label, step_name, step_start, step_end)
        parsed = self._decode_body(step_name, status, raw)
        recorded = parsed if record_body is ... else record_body
        if recorded is not None:
            self._record_ids(step_name, recorded)
        self.steps.append(
            {
                "name": step_name,
                "method": method,
                "path": path,
                "status": status,
                "expected_status": expected_status,
                "body": recorded,
                "started_at": step_start,
                "finished_at": step_end,
            }
        )
        return parsed, response_headers

    def request(
        self,
        step_name: str,
        method: str,
        path: str,
        *,
        auth: str | None = None,
        body: Any = None,
        expected_status: int = 200,
        extra_headers: Mapping[str, str] | None = None,
        raw_body: bytes | None = None,
    ) -> Any:
        parsed, _headers = self._http(
            step_name,
            method,
            path,
            auth=auth,
            body=body,
            expected_status=expected_status,
            extra_headers=extra_headers,
            raw_body=raw_body,
        )
        return parsed

    def login(
        self, step_name: str, user: str, *, store_as: str | None = None
    ) -> dict[str, Any]:
        entry = self.refs.require_user(user)
        parsed, headers = self._http(
            step_name,
            "POST",
            "/api/auth/login",
            auth=None,
            body={"username": entry["username"], "password": entry["password"]},
            expected_status=200,
        )
        set_cookies = list(headers.get_all("Set-Cookie") or []) if hasattr(headers, "get_all") else []
        cookie_pair = None
        for header_value in set_cookies:
            pair = header_value.split(";", 1)[0].strip()
            if pair.startswith("calco_session="):
                cookie_pair = pair
                break
        if not cookie_pair:
            raise CheckFailure(f"login for {user!r} did not set a session cookie")
        self.sessions[store_as or user] = cookie_pair
        if isinstance(parsed, dict):
            identity = parsed.get("identity")
            if isinstance(identity, dict):
                identity_id = identity.get("id")
                if isinstance(identity_id, str) and _is_uuid_text(identity_id):
                    raw = canonical.canonical_uuid(identity_id)
                    self._identity_login_steps[raw].append(step_name)
        return parsed

    def _append_mcp_record(
        self, step_name: str, recorded: Any, timing: dict[str, Any]
    ) -> None:
        self.steps.append(
            {
                "name": step_name,
                "method": "POST",
                "path": "/api/mcp",
                "status": 200,
                "expected_status": 200,
                "body": recorded,
                "started_at": timing["started_at"],
                "finished_at": timing["finished_at"],
            }
        )

    def mcp_tool_call(
        self,
        step_name: str,
        rpc_id: int,
        tool: str,
        arguments: Mapping[str, Any],
        *,
        auth: str = "mcp:alex_seed",
    ) -> dict[str, Any]:
        body = {
            "jsonrpc": "2.0",
            "id": rpc_id,
            "method": "tools/call",
            "params": {"name": tool, "arguments": dict(arguments)},
        }
        parsed, _headers = self._http(
            step_name,
            "POST",
            "/api/mcp",
            auth=auth,
            body=body,
            expected_status=200,
            record_body=None,
        )
        timing = self.steps[-1]
        if not isinstance(parsed, dict) or parsed.get("jsonrpc") != "2.0":
            raise CheckFailure(f"step {step_name!r}: malformed MCP response {parsed!r}")
        if "error" in parsed:
            raise CheckFailure(f"step {step_name!r}: MCP JSON-RPC error {parsed['error']!r}")
        parsed_for_record = snapshot.parse_mcp_content_text(parsed)
        result = parsed_for_record.get("result") if isinstance(parsed_for_record, dict) else None
        if not isinstance(result, dict) or result.get("isError") is True:
            raise CheckFailure(f"step {step_name!r}: MCP tool error {parsed!r}")
        recorded = parsed_for_record
        self._record_ids(step_name, recorded)
        self._append_mcp_record(step_name, recorded, timing)
        content = result.get("content")
        if not isinstance(content, list) or not content:
            raise CheckFailure(f"step {step_name!r}: MCP result missing content")
        text = content[0].get("text") if isinstance(content[0], dict) else None
        if not isinstance(text, dict):
            raise CheckFailure(f"step {step_name!r}: MCP content text is not parsed JSON: {text!r}")
        return text

    def mcp_tool_call_expect_error(
        self,
        step_name: str,
        rpc_id: int,
        tool: str,
        arguments: Mapping[str, Any],
        *,
        auth: str = "mcp:alex_seed",
        expect_text: str | None = None,
    ) -> Any:
        body = {
            "jsonrpc": "2.0",
            "id": rpc_id,
            "method": "tools/call",
            "params": {"name": tool, "arguments": dict(arguments)},
        }
        parsed, _headers = self._http(
            step_name,
            "POST",
            "/api/mcp",
            auth=auth,
            body=body,
            expected_status=200,
            record_body=None,
        )
        timing = self.steps[-1]
        if not isinstance(parsed, dict) or parsed.get("jsonrpc") != "2.0":
            raise CheckFailure(f"step {step_name!r}: malformed MCP response {parsed!r}")
        parsed_for_record = snapshot.parse_mcp_content_text(parsed)
        if "error" in parsed:
            recorded = parsed
            error_text = json.dumps(parsed["error"], sort_keys=True)
        else:
            result = parsed_for_record.get("result") if isinstance(parsed_for_record, dict) else None
            if not isinstance(result, dict) or result.get("isError") is not True:
                raise CheckFailure(
                    f"step {step_name!r}: expected MCP tool error, got {parsed!r}"
                )
            recorded = parsed_for_record
            content = result.get("content")
            if not isinstance(content, list) or not content:
                raise CheckFailure(f"step {step_name!r}: MCP error result missing content")
            text = content[0].get("text") if isinstance(content[0], dict) else None
            error_text = text if isinstance(text, str) else json.dumps(text, sort_keys=True)
        if "error" not in parsed:
            self._record_ids(step_name, recorded)
        self._append_mcp_record(step_name, recorded, timing)
        if expect_text is not None:
            _require(
                error_text == expect_text,
                f"step {step_name!r}: MCP error text {error_text!r} != expected {expect_text!r}",
            )
        return recorded

    def finish(self) -> WriteRoundResult:
        self.finished_at = _utc_now()
        # Remove the placeholder MCP step appended by _http (body None) when a
        # parsed body was appended right after; keep exactly one per call.
        deduped: list[dict[str, Any]] = []
        for step in self.steps:
            if (
                deduped
                and step["name"] == deduped[-1]["name"]
                and step["method"] == deduped[-1]["method"]
                and step["path"] == deduped[-1]["path"]
                and deduped[-1]["body"] is None
                and step["body"] is not None
            ):
                deduped[-1] = step
            else:
                deduped.append(step)
        self.steps = deduped
        token_by_uuid, _ = canonical_uuid_tokens(
            self.ledger, golden_uuids=self.golden_uuids
        )
        expiry_by_token: dict[str, int | None] = {}
        for name, days in self._api_key_expiry_days.items():
            raw = self.ledger.get(name)
            if raw is None:
                raise CheckFailure(
                    f"API key TTL recorded for non-ledger name {name!r}"
                )
            expiry_by_token[token_by_uuid[canonical.canonical_uuid(raw)]] = days
        actions = {
            uuid_text: {
                action: list(steps) for action, steps in per_action.items()
            }
            for uuid_text, per_action in self._actions.items()
        }
        natural_actions = {
            kind: {action: list(steps) for action, steps in per_action.items()}
            for kind, per_action in self._natural_actions.items()
        }
        return WriteRoundResult(
            engine=self.engine,
            ledger=dict(self.ledger),
            steps=list(self.steps),
            side_effects={},
            secret_replacements={},
            started_at=self.started_at,
            finished_at=self.finished_at,
            golden_uuids=frozenset(self.golden_uuids),
            step_intervals=dict(self._step_intervals),
            uuid_actions=actions,
            natural_actions=natural_actions,
            identity_login_steps={
                key: list(value) for key, value in self._identity_login_steps.items()
            },
            api_key_expiry_days=expiry_by_token,
            row_step_hints=dict(self._row_step_hints),
            session_revoked_steps=list(self._session_revoked_steps),
            step_creation_order={
                step: list(order)
                for step, order in self._step_creation_order.items()
            },
            import_error_order={
                key: list(value) for key, value in self._import_error_order.items()
            },
        )


def load_sqlite_uuid_set(
    db_path: Path, column_types: Mapping[str, Mapping[str, str]]
) -> frozenset[str]:
    """Collect every UUID stored in the base golden SQLite database."""
    conn = open_sqlite_readonly(db_path)
    uuids: set[str] = set()
    try:
        for table in APP_TABLES:
            uuid_cols = [
                col for col, kind in column_types[table].items() if kind == "uuid"
            ]
            if not uuid_cols:
                continue
            for col in uuid_cols:
                rows = conn.execute(
                    f"SELECT DISTINCT {migrate.quote_ident(col)} FROM {migrate.quote_ident(table)} "
                    f"WHERE {migrate.quote_ident(col)} IS NOT NULL"
                ).fetchall()
                for row in rows:
                    uuids.add(canonical.canonical_uuid(row[0]))
    finally:
        conn.close()
    return frozenset(uuids)


def load_sqlite_timestamp_map(
    db_path: Path, column_types: Mapping[str, Mapping[str, str]]
) -> dict[str, dict[str, int | None]]:
    """Map row UUID -> timestamp column values (µs) for DB-vs-API checks."""
    conn = open_sqlite_readonly(db_path)
    out: dict[str, dict[str, int | None]] = {}
    try:
        for table in APP_TABLES:
            types = column_types[table]
            if types.get("id") != "uuid":
                continue
            ts_cols = [col for col, kind in types.items() if kind == "timestamp"]
            if not ts_cols:
                continue
            select_cols = ", ".join(
                migrate.quote_ident(col) for col in ["id", *ts_cols]
            )
            rows = conn.execute(
                f"SELECT {select_cols} FROM {migrate.quote_ident(table)}"
            ).fetchall()
            for row in rows:
                raw = canonical.canonical_uuid(row[0])
                entry = out.setdefault(raw, {})
                for index, col in enumerate(ts_cols, start=1):
                    value = row[index]
                    entry[col] = None if value is None else int(value)
    finally:
        conn.close()
    return out


def run_write_round(
    ctx: Phase6Context,
    base_url: str,
    refs: snapshot.SeedRefs,
    *,
    engine: str,
    today_utc: str,
    golden_uuids: frozenset[str] | set[str] = frozenset(),
) -> WriteRoundResult:
    """Run the deterministic write round against one engine.

    Coverage intentionally excludes /api/ai/* (food-assistant status/custom-food
    draft): those routes depend on external LLM provider configuration/network
    state and are not deterministic offline parity fixtures.
    """
    _require(
        _utc_today() == today_utc,
        f"UTC date rolled over before {engine} write round (expected {today_utc}, "
        f"now {_utc_today()}); refusing to retry silently",
    )
    client = WriteRoundClient(
        base_url, refs, engine=engine, golden_uuids=golden_uuids
    )
    seed_products = {
        key: canonical.canonical_uuid(refs.refs[key])
        for key in ("product:custom-07", "product:custom-08", "product:custom-09", "product:custom-10")
    }

    # 1. Logins -------------------------------------------------------------
    login_count = 0
    for user in ("alex", "sam", "admin"):
        client.login(f"login-{user}", user)
        login_count += 1

    # 2. Idempotent create + replay + conflict + edit -----------------------
    main_body = {
        "log_date": WRITE_LOG_DATE,
        "meal_slot": "lunch",
        "device_timezone": "Asia/Kolkata",
        "item": {"type": "product", "id": seed_products["product:custom-07"]},
        "quantity": {"amount": "135", "unit": "g"},
        "notes": "phase 6 idempotent create",
        "idempotency_key": "phase6-write-idem-main",
    }
    created = client.request(
        "log-create-main", "POST", "/api/logs", auth="session:alex", body=main_body, expected_status=201
    )
    main_id = client.assign_logical("log:write-main", created["id"])
    _require(created["log_date"] == WRITE_LOG_DATE, "main log date mismatch")
    _require(created["meal_slot"] == "lunch", "main log slot mismatch")
    _require(created["item"]["id"] == seed_products["product:custom-07"], "main log item mismatch")
    _require(created["quantity"] == {"amount": "135", "unit": "g"}, f"main log quantity: {created['quantity']!r}")
    _require(created["notes"] == "phase 6 idempotent create", "main log notes mismatch")

    replayed = client.request(
        "log-replay-main", "POST", "/api/logs", auth="session:alex", body=main_body, expected_status=200
    )
    _require(replayed["id"] == main_id, "idempotent replay returned a different id")
    _require(replayed["quantity"] == created["quantity"], "idempotent replay changed quantity")

    conflict_body = dict(main_body)
    conflict_body["quantity"] = {"amount": "136", "unit": "g"}
    conflict = client.request(
        "log-conflict-main", "POST", "/api/logs", auth="session:alex", body=conflict_body, expected_status=409
    )
    _require(conflict.get("error", {}).get("code") == "conflict", f"conflict code mismatch: {conflict!r}")

    edited = client.request(
        "log-edit-main",
        "PUT",
        f"/api/logs/{main_id}",
        auth="session:alex",
        body={"quantity": {"amount": "150", "unit": "g"}, "notes": "phase 6 edited log"},
        expected_status=200,
    )
    client.mark_action("log:write-main", "updated", "log-edit-main")
    _require(edited["id"] == main_id, "edited log id changed")
    _require(edited["quantity"] == {"amount": "150", "unit": "g"}, "edited log quantity mismatch")
    _require(edited["notes"] == "phase 6 edited log", "edited log notes mismatch")

    # 3. Create + delete second log ----------------------------------------
    deleted_log = client.request(
        "log-create-deleted",
        "POST",
        "/api/logs",
        auth="session:alex",
        body={
            "log_date": WRITE_LOG_DATE,
            "meal_slot": "dinner",
            "device_timezone": "Asia/Kolkata",
            "item": {"type": "product", "id": seed_products["product:custom-08"]},
            "quantity": {"amount": "80", "unit": "g"},
            "notes": "phase 6 deleted log",
        },
        expected_status=201,
    )
    deleted_log_id = client.assign_logical("log:write-deleted", deleted_log["id"])
    client.request(
        "log-delete-deleted",
        "DELETE",
        f"/api/logs/{deleted_log_id}",
        auth="session:alex",
        expected_status=204,
    )
    client.mark_action("log:write-deleted", "deleted", "log-delete-deleted")
    missing_log = client.request(
        "log-get-deleted",
        "GET",
        f"/api/logs/{deleted_log_id}",
        auth="session:alex",
        expected_status=404,
    )
    _require(missing_log.get("error", {}).get("code") == "not_found", "deleted log 404 code mismatch")

    # 4. Ad-hoc log ---------------------------------------------------------
    adhoc = client.request(
        "log-create-adhoc",
        "POST",
        "/api/logs/ad-hoc",
        auth="session:alex",
        body={
            "log_date": WRITE_LOG_DATE,
            "meal_slot": "snack",
            "device_timezone": "Asia/Kolkata",
            "name": "Phase 6 Ad Hoc Bowl 🍜",
            "brand": "Phase 6 Kitchen",
            "quantity": {"amount": "1", "unit": "serving"},
            "nutrients": [
                {"code": "ENERGY_KCAL", "amount": "480", "unit": "kcal"},
                {"code": "PROTEIN_G", "amount": "22", "unit": "g"},
                {"code": "CARBS_G", "amount": "55", "unit": "g"},
                {"code": "FAT_G", "amount": "18", "unit": "g"},
                {"code": "FIBER_G", "amount": "7", "unit": "g"},
            ],
            "notes": "phase 6 ad hoc log",
        },
        expected_status=201,
    )
    adhoc_id = client.assign_logical("log:write-adhoc", adhoc["id"])
    _require(adhoc["item"].get("type") == "ad_hoc", "ad-hoc response item type mismatch")
    _require(adhoc["item"].get("name") == "Phase 6 Ad Hoc Bowl 🍜", "ad-hoc name mismatch")
    _require(adhoc["item"].get("brand") == "Phase 6 Kitchen", "ad-hoc brand mismatch")
    _require(adhoc["log_date"] == WRITE_LOG_DATE, "ad-hoc date mismatch")

    # 5. Custom product create -> update -> use -> soft delete --------------
    custom_product_create = {
        "name": "Phase 6 Write Custom Food",
        "brand": "Phase 6 Brand",
        "categories": ["phase6", "validation"],
        "default_quantity": "1.5",
        "default_unit": "serving",
        "nutrients": [
            {"code": "ENERGY_KCAL", "amount_per_100g": "123.45", "source": "phase6", "confidence": "approved"},
            {"code": "PROTEIN_G", "amount_per_100g": "10.25", "source": "phase6", "confidence": None},
            {"code": "CARBS_G", "amount_per_100g": "20.5", "source": "phase6", "confidence": "derived"},
            {"code": "FAT_G", "amount_per_100g": "4.75", "source": "phase6", "confidence": None},
            {"code": "FIBER_G", "amount_per_100g": "3.125", "source": "phase6", "confidence": None},
        ],
        "servings": [
            {"unit": "serving", "grams_per_unit": "75"},
            {"unit": "slice", "grams_per_unit": "22.5"},
        ],
    }
    created_product = client.request(
        "product-create-custom",
        "POST",
        "/api/foods/custom",
        auth="session:alex",
        body=custom_product_create,
        expected_status=201,
    )
    custom_product_id = client.assign_logical("product:write-custom", created_product["id"])
    custom_product_update = {
        "name": "Phase 6 Write Custom Food Updated",
        "brand": None,
        "categories": ["phase6", "updated"],
        "default_quantity": "2",
        "default_unit": "serving",
        "nutrients": [
            {"code": "ENERGY_KCAL", "amount_per_100g": "130.5", "source": "phase6", "confidence": "derived"},
            {"code": "PROTEIN_G", "amount_per_100g": "11.125", "source": "phase6", "confidence": None},
            {"code": "CARBS_G", "amount_per_100g": "21", "source": "phase6", "confidence": "approved"},
            {"code": "FAT_G", "amount_per_100g": "5.0625", "source": "phase6", "confidence": None},
        ],
        "servings": [
            {"unit": "serving", "grams_per_unit": "80"},
            {"unit": "slice", "grams_per_unit": "25"},
        ],
    }
    updated_product = client.request(
        "product-update-custom",
        "PUT",
        f"/api/foods/custom/{custom_product_id}",
        auth="session:alex",
        body=custom_product_update,
        expected_status=200,
    )
    client.mark_action("product:write-custom", "updated", "product-update-custom")
    _require(updated_product["id"] == custom_product_id, "updated product id changed")
    product_detail = client.request(
        "product-detail-custom",
        "GET",
        f"/api/foods/{custom_product_id}",
        auth="session:alex",
        expected_status=200,
    )
    _require(product_detail["name"] == "Phase 6 Write Custom Food Updated", "updated product name mismatch")
    _require(product_detail["brand"] is None, "updated product brand mismatch")
    _require(product_detail["categories"] == ["phase6", "updated"], "updated product categories mismatch")
    _require(product_detail["default_quantity"] == "2", "updated product default quantity mismatch")
    _require(product_detail["default_unit"] == "serving", "updated product default unit mismatch")

    product_log = client.request(
        "log-create-product-use",
        "POST",
        "/api/logs",
        auth="session:alex",
        body={
            "log_date": WRITE_LOG_DATE,
            "meal_slot": "lunch",
            "device_timezone": "Asia/Kolkata",
            "item": {"type": "product", "id": custom_product_id},
            "quantity": {"amount": "150", "unit": "g"},
            "notes": "phase 6 custom product log",
        },
        expected_status=201,
    )
    client.assign_logical("log:write-product-use", product_log["id"])
    _require(product_log["item"]["name"] == "Phase 6 Write Custom Food Updated", "product log snapshot name mismatch")

    custom_meal = client.request(
        "meal-create-custom-product",
        "POST",
        "/api/meals",
        auth="session:alex",
        body={
            "name": "Phase 6 Custom Product Meal",
            "notes": "phase 6 uses custom product",
            "total_quantity": {"amount": "200", "unit": "g"},
            "components": [
                {
                    "item": {"type": "product", "id": custom_product_id},
                    "quantity": {"amount": "100", "unit": "g"},
                },
                {
                    "item": {"type": "product", "id": seed_products["product:custom-07"]},
                    "quantity": {"amount": "100", "unit": "g"},
                },
            ],
        },
        expected_status=201,
    )
    client.assign_logical("meal:write-custom-product", custom_meal["id"])
    _require(custom_meal["name"] == "Phase 6 Custom Product Meal", "custom meal name mismatch")
    _require(len(custom_meal["components"]) == 2, "custom meal component count mismatch")

    client.request(
        "product-delete-custom",
        "DELETE",
        f"/api/foods/custom/{custom_product_id}",
        auth="session:alex",
        expected_status=204,
    )
    client.mark_action("product:write-custom", "deleted", "product-delete-custom")
    deleted_product = client.request(
        "product-get-deleted",
        "GET",
        f"/api/foods/{custom_product_id}",
        auth="session:alex",
        expected_status=404,
    )
    _require(deleted_product.get("error", {}).get("code") == "not_found", "soft-deleted product 404 code mismatch")

    # 6. Meals: create+update keep, create+delete, log using kept meal ------
    kept_meal = client.request(
        "meal-create-keep",
        "POST",
        "/api/meals",
        auth="session:alex",
        body={
            "name": "Phase 6 Keep Meal",
            "notes": "phase 6 kept meal",
            "total_quantity": {"amount": "300", "unit": "g"},
            "components": [
                {
                    "item": {"type": "product", "id": seed_products["product:custom-07"]},
                    "quantity": {"amount": "120", "unit": "g"},
                },
                {
                    "item": {"type": "product", "id": seed_products["product:custom-08"]},
                    "quantity": {"amount": "80", "unit": "g"},
                },
            ],
        },
        expected_status=201,
    )
    kept_meal_id = client.assign_logical("meal:write-kept", kept_meal["id"])
    updated_meal = client.request(
        "meal-update-keep",
        "PUT",
        f"/api/meals/{kept_meal_id}",
        auth="session:alex",
        body={
            "name": "Phase 6 Keep Meal Updated",
            "notes": "phase 6 kept meal updated",
            "total_quantity": {"amount": "320", "unit": "g"},
            "components": [
                {
                    "item": {"type": "product", "id": seed_products["product:custom-07"]},
                    "quantity": {"amount": "110", "unit": "g"},
                },
                {
                    "item": {"type": "product", "id": seed_products["product:custom-08"]},
                    "quantity": {"amount": "90", "unit": "g"},
                },
                {
                    "item": {"type": "product", "id": seed_products["product:custom-09"]},
                    "quantity": {"amount": "120", "unit": "g"},
                },
            ],
        },
        expected_status=200,
    )
    client.mark_action("meal:write-kept", "updated", "meal-update-keep")
    _require(updated_meal["id"] == kept_meal_id, "updated meal id changed")
    _require(updated_meal["name"] == "Phase 6 Keep Meal Updated", "updated meal name mismatch")
    _require(updated_meal["total_quantity"] == {"amount": "320", "unit": "g"}, "updated meal total quantity mismatch")
    _require(len(updated_meal["components"]) == 3, "updated meal component count mismatch")

    deleted_meal = client.request(
        "meal-create-deleted",
        "POST",
        "/api/meals",
        auth="session:alex",
        body={
            "name": "Phase 6 Deleted Meal",
            "notes": "phase 6 deleted meal",
            "total_quantity": None,
            "components": [
                {
                    "item": {"type": "product", "id": seed_products["product:custom-10"]},
                    "quantity": {"amount": "100", "unit": "g"},
                }
            ],
        },
        expected_status=201,
    )
    deleted_meal_id = client.assign_logical("meal:write-deleted", deleted_meal["id"])
    client.request(
        "meal-delete-deleted",
        "DELETE",
        f"/api/meals/{deleted_meal_id}",
        auth="session:alex",
        expected_status=204,
    )
    client.mark_action("meal:write-deleted", "deleted", "meal-delete-deleted")
    missing_meal = client.request(
        "meal-get-deleted",
        "GET",
        f"/api/meals/{deleted_meal_id}",
        auth="session:alex",
        expected_status=404,
    )
    _require(missing_meal.get("error", {}).get("code") == "not_found", "deleted meal 404 code mismatch")

    meal_log = client.request(
        "log-create-meal-use",
        "POST",
        "/api/logs",
        auth="session:alex",
        body={
            "log_date": WRITE_LOG_DATE,
            "meal_slot": "dinner",
            "device_timezone": "Asia/Kolkata",
            "item": {"type": "meal", "id": kept_meal_id},
            "quantity": {"amount": "250", "unit": "g"},
            "notes": "phase 6 meal log",
        },
        expected_status=201,
    )
    client.assign_logical("log:write-meal-use", meal_log["id"])
    _require(meal_log["item"]["type"] == "meal", "meal log item type mismatch")
    _require(meal_log["item"]["name"] == "Phase 6 Keep Meal Updated", "meal log snapshot name mismatch")

    # 7. Diary preferences change -------------------------------------------
    prefs = client.request(
        "diary-prefs-update-alex",
        "PUT",
        "/api/diary-preferences",
        auth="session:alex",
        body={"enabled_meal_slots": ["breakfast", "snack", "dinner"]},
        expected_status=200,
    )
    _require(
        prefs["enabled_meal_slots"] == list(WRITE_DIARY_PREFS_ALEX),
        f"diary prefs canonical order mismatch: {prefs!r}",
    )
    prefs_get = client.request(
        "diary-prefs-get-alex",
        "GET",
        "/api/diary-preferences",
        auth="session:alex",
        expected_status=200,
    )
    _require(prefs_get == prefs, "diary prefs GET does not match PUT")

    # 8. Goal save for today_utc (computed once; no silent retry) -----------
    goal_response = client.request(
        "goal-put-today",
        "PUT",
        "/api/goal",
        auth="session:alex",
        body={
            "local_date": today_utc,
            "device_timezone": "UTC",
            "calorie_target": "2020",
            "protein_target_g": "150",
            "carbs_target_g": "220",
            "fat_target_g": "60",
        },
        expected_status=200,
    )
    client.record_natural_action("goal", "created", "goal-put-today")
    client.record_natural_action("goal", "updated", "goal-put-today")
    _require(goal_response["source"] == "saved", f"goal source mismatch: {goal_response!r}")
    _require(goal_response["effective_from"] == today_utc, "goal effective_from mismatch")
    _require(goal_response["requested_date"] == today_utc, "goal requested_date mismatch")
    goal_get = client.request(
        "goal-get-today",
        "GET",
        f"/api/goal?date={today_utc}",
        auth="session:alex",
        expected_status=200,
    )
    _require(goal_get == goal_response, "goal GET on today does not match PUT response")

    # 9. Import create + stage + commit -------------------------------------
    import_created = client.request(
        "import-create",
        "POST",
        "/api/imports",
        auth="session:admin",
        body={"source": "OFF"},
        expected_status=201,
    )
    import_id = client.assign_logical("import:write", import_created["id"])
    _require(import_created["source"] == "OFF", "import source mismatch")
    _require(import_created["status"] == "pending", "import initial status mismatch")

    stage_foods = client.request(
        "import-stage-foods",
        "POST",
        f"/api/imports/{import_id}/foods",
        auth="session:admin",
        body={
            "rows": [
                {
                    "row_number": 1,
                    "source": "OFF",
                    "source_id": WRITE_IMPORT_SOURCE_IDS[0],
                    "barcode": None,
                    "name": "Phase 6 Imported Oat",
                    "brand": "Phase 6",
                    "categories": ["phase6", "breakfast"],
                },
                {
                    "row_number": 2,
                    "source": "OFF",
                    "source_id": WRITE_IMPORT_SOURCE_IDS[1],
                    "barcode": None,
                    "name": "Phase 6 Imported Bar",
                    "brand": None,
                    "categories": ["phase6", "snack"],
                },
            ]
        },
        expected_status=200,
    )
    _require(stage_foods == {"accepted": 2, "rejected": 0}, f"stage foods mismatch: {stage_foods!r}")

    stage_nutrients = client.request(
        "import-stage-nutrients",
        "POST",
        f"/api/imports/{import_id}/nutrients",
        auth="session:admin",
        body={
            "rows": [
                {"row_number": 10, "source": "OFF", "source_id": WRITE_IMPORT_SOURCE_IDS[0], "nutrient_code": "ENERGY_KCAL", "amount_per_100g": "410"},
                {"row_number": 11, "source": "OFF", "source_id": WRITE_IMPORT_SOURCE_IDS[0], "nutrient_code": "PROTEIN_G", "amount_per_100g": "9"},
                {"row_number": 12, "source": "OFF", "source_id": WRITE_IMPORT_SOURCE_IDS[0], "nutrient_code": "CARBS_G", "amount_per_100g": "62"},
                {"row_number": 13, "source": "OFF", "source_id": WRITE_IMPORT_SOURCE_IDS[0], "nutrient_code": "FAT_G", "amount_per_100g": "14"},
                {"row_number": 14, "source": "OFF", "source_id": WRITE_IMPORT_SOURCE_IDS[1], "nutrient_code": "ENERGY_KCAL", "amount_per_100g": "480"},
                {"row_number": 15, "source": "OFF", "source_id": WRITE_IMPORT_SOURCE_IDS[1], "nutrient_code": "PROTEIN_G", "amount_per_100g": "14"},
                {"row_number": 16, "source": "OFF", "source_id": WRITE_IMPORT_SOURCE_IDS[1], "nutrient_code": "CARBS_G", "amount_per_100g": "45"},
                {"row_number": 17, "source": "OFF", "source_id": WRITE_IMPORT_SOURCE_IDS[1], "nutrient_code": "FAT_G", "amount_per_100g": "26"},
                {"row_number": 101, "source": "OFF", "source_id": WRITE_IMPORT_SOURCE_IDS[0], "nutrient_code": "PHASE6_UNKNOWN_A", "amount_per_100g": "1"},
                {"row_number": 102, "source": "OFF", "source_id": WRITE_IMPORT_SOURCE_IDS[1], "nutrient_code": "PHASE6_UNKNOWN_B", "amount_per_100g": "2"},
            ]
        },
        expected_status=200,
    )
    _require(stage_nutrients == {"accepted": 10, "rejected": 0}, f"stage nutrients mismatch: {stage_nutrients!r}")

    stage_servings = client.request(
        "import-stage-servings",
        "POST",
        f"/api/imports/{import_id}/servings",
        auth="session:admin",
        body={
            "rows": [
                {"row_number": 30, "source": "OFF", "source_id": WRITE_IMPORT_SOURCE_IDS[0], "unit": "serving", "grams_per_unit": "55"},
                {"row_number": 31, "source": "OFF", "source_id": WRITE_IMPORT_SOURCE_IDS[1], "unit": "serving", "grams_per_unit": "35"},
            ]
        },
        expected_status=200,
    )
    _require(stage_servings == {"accepted": 2, "rejected": 0}, f"stage servings mismatch: {stage_servings!r}")

    commit = client.request(
        "import-commit",
        "POST",
        f"/api/imports/{import_id}/commit",
        auth="session:admin",
        expected_status=200,
    )
    client.mark_action("import:write", "committed", "import-commit")
    # Backend commit error insertion order: products byte-sorted by
    # (source, source_id), then staged nutrients by (row_number, nutrient_code).
    client.record_import_error_order(
        import_id,
        "import-commit",
        [10, 11, 12, 13, 101, 14, 15, 16, 17, 102],
    )
    _require(commit["status"] == "committed", f"import commit status mismatch: {commit!r}")
    _require(
        commit["products_created"] == 2
        and commit["products_updated"] == 0
        and commit["nutrients_written"] == 8
        and commit["servings_written"] == 2
        and commit["errors_logged"] == 2,
        f"import commit counters mismatch: {commit!r}",
    )
    import_detail = client.request(
        "import-detail",
        "GET",
        f"/api/imports/{import_id}",
        auth="session:admin",
        expected_status=200,
    )
    _require(import_detail["status"] == "committed", "import detail status mismatch")
    _require(import_detail["committed_at"] is not None and import_detail["failed_at"] is None, "import detail timestamps mismatch")
    import_errors = client.request(
        "import-errors",
        "GET",
        f"/api/imports/{import_id}/errors",
        auth="session:admin",
        expected_status=200,
    )
    _require(len(import_errors["items"]) == 2, f"import errors count mismatch: {import_errors!r}")
    _require(
        {item["row_number"] for item in import_errors["items"]} == {101, 102},
        f"import error row numbers mismatch: {import_errors!r}",
    )
    import_search = client.request(
        "import-search-products",
        "GET",
        "/api/foods/search?" + urllib.parse.urlencode({"q": "Phase 6 Imported"}),
        auth="session:alex",
        expected_status=200,
    )
    matched_import_ids = []
    for item in import_search.get("items", []):
        if item.get("source") == "OFF" and item.get("source_id") in WRITE_IMPORT_SOURCE_IDS:
            index = WRITE_IMPORT_SOURCE_IDS.index(item["source_id"]) + 1
            client.assign_logical(
                f"product:write-import-{index:03d}",
                item["id"],
                created_step="import-commit",
            )
            matched_import_ids.append(item["source_id"])
    _require(
        sorted(matched_import_ids) == sorted(WRITE_IMPORT_SOURCE_IDS),
        f"import product search did not resolve both committed products: {matched_import_ids!r}",
    )

    # 10. API keys create active + create/revoke second ---------------------
    token_hints: dict[str, str] = {}
    token_secrets: dict[str, str] = {}
    active_key = client.request(
        "api-key-create-active",
        "POST",
        "/api/auth/api-keys",
        auth="session:alex",
        body={"name": "Phase 6 Active Key", "scope": "read_write", "expires_in_days": 30},
        expected_status=201,
    )
    active_key_id = client.assign_logical("api_key:write-active", active_key["id"])
    client.record_api_key_ttl("api_key:write-active", 30)
    client.record_api_key_secret("api_key:write-active", active_key["token"])
    token_hints["api_key:write-active"] = active_key["token_hint"]
    token_secrets["api_key:write-active"] = active_key["token"]
    _require(active_key["scope"] == "read_write", "active API key scope mismatch")
    _require(active_key["last_used_at"] is None, "fresh active API key unexpectedly used")
    _require(active_key["expires_at"] is not None, "active API key expiry missing")
    _require(active_key["token"].startswith("calco_pat_"), "active API key token shape mismatch")
    _require(active_key["token_hint"] == active_key["token"][:18], "active API key token_hint mismatch")

    revoked_key = client.request(
        "api-key-create-revoked",
        "POST",
        "/api/auth/api-keys",
        auth="session:alex",
        body={"name": "Phase 6 Revoked Key", "scope": "read"},
        expected_status=201,
    )
    revoked_key_id = client.assign_logical("api_key:write-revoked", revoked_key["id"])
    client.record_api_key_ttl("api_key:write-revoked", None)
    client.record_api_key_secret("api_key:write-revoked", revoked_key["token"])
    token_hints["api_key:write-revoked"] = revoked_key["token_hint"]
    token_secrets["api_key:write-revoked"] = revoked_key["token"]
    _require(revoked_key["scope"] == "read", "revoked API key scope mismatch")
    _require(revoked_key["last_used_at"] is None, "fresh revoked API key unexpectedly used")
    _require(revoked_key["expires_at"] is None, "default-TTL revoked API key unexpectedly expires")
    client.request(
        "api-key-revoke",
        "DELETE",
        f"/api/auth/api-keys/{revoked_key_id}",
        auth="session:alex",
        expected_status=204,
    )
    client.mark_action("api_key:write-revoked", "revoked", "api-key-revoke")

    # Active read-scope key used for insufficient_scope and REST/MCP auth.
    read_active_key = client.request(
        "api-key-create-read-active",
        "POST",
        "/api/auth/api-keys",
        auth="session:alex",
        body={"name": "Phase 6 Read Active Key", "scope": "read"},
        expected_status=201,
    )
    read_active_key_id = client.assign_logical(
        "api_key:write-read-active", read_active_key["id"]
    )
    client.record_api_key_ttl("api_key:write-read-active", None)
    client.record_api_key_secret("api_key:write-read-active", read_active_key["token"])
    token_hints["api_key:write-read-active"] = read_active_key["token_hint"]
    token_secrets["api_key:write-read-active"] = read_active_key["token"]
    _require(read_active_key["scope"] == "read", "read active API key scope mismatch")
    _require(read_active_key["last_used_at"] is None, "fresh read active API key used")
    _require(read_active_key["expires_at"] is None, "default-TTL read key unexpectedly expires")

    # Fill active-key capacity (backend MAX_ACTIVE_API_KEYS = 10) and fail the next create.
    limit_key_ids: list[str] = []
    for limit_index in range(1, 8):
        limit_key = client.request(
            f"api-key-create-limit-{limit_index:02d}",
            "POST",
            "/api/auth/api-keys",
            auth="session:alex",
            body={"name": f"Phase 6 Limit {limit_index:02d}", "scope": "read"},
            expected_status=201,
        )
        logical_name = f"api_key:write-limit-{limit_index:02d}"
        limit_key_ids.append(
            client.assign_logical(logical_name, limit_key["id"])
        )
        client.record_api_key_ttl(logical_name, None)
        client.record_api_key_secret(logical_name, limit_key["token"])
        token_hints[logical_name] = limit_key["token_hint"]
        token_secrets[logical_name] = limit_key["token"]
        _require(
            limit_key["expires_at"] is None,
            f"default-TTL limit key {limit_index} unexpectedly expires",
        )
    limit_error = client.request(
        "api-key-create-limit-exceeded",
        "POST",
        "/api/auth/api-keys",
        auth="session:alex",
        body={"name": "Phase 6 Over Limit", "scope": "read"},
        expected_status=409,
    )
    _require(
        limit_error.get("error", {}).get("code") == "api_key_limit_reached",
        f"api key limit error mismatch: {limit_error!r}",
    )

    def find_seed_key(listing: dict[str, Any]) -> dict[str, Any]:
        seed_hint = refs.api_key("alex")[:18]
        matches = [item for item in listing["items"] if item.get("token_hint") == seed_hint]
        if len(matches) != 1:
            raise CheckFailure(f"expected one seed alex API key with hint {seed_hint!r}, got {matches!r}")
        return matches[0]

    keys_before = client.request(
        "api-keys-list-before-mcp",
        "GET",
        "/api/auth/api-keys",
        auth="session:alex",
        expected_status=200,
    )
    seed_key_before = find_seed_key(keys_before)
    client.set_seed_key_uuid(seed_key_before["id"])
    _require(
        any(item["id"] == active_key_id for item in keys_before["items"]),
        "active key missing from API key list",
    )
    _require(
        any(item["id"] == read_active_key_id for item in keys_before["items"]),
        "read active key missing from API key list",
    )
    _require(
        not any(item["id"] == revoked_key_id for item in keys_before["items"]),
        "revoked key still present in API key list",
    )

    # 11. MCP create_log + update_log using alex's read_write seed key ------
    mcp_created = client.mcp_tool_call(
        "mcp-create-log",
        21,
        "create_log",
        {
            "log_date": WRITE_LOG_DATE,
            "meal_slot": "breakfast",
            "device_timezone": "Asia/Kolkata",
            "item": {"type": "product", "id": seed_products["product:custom-07"]},
            "quantity": {"amount": "90", "unit": "g"},
            "notes": "phase 6 mcp create log",
            "idempotency_key": "phase6-write-mcp-idem-main",
        },
    )
    mcp_log_id = client.assign_logical("log:write-mcp-created", mcp_created["id"])
    _require(mcp_created["quantity"] == {"amount": "90", "unit": "g"}, "MCP created quantity mismatch")
    _require(mcp_created["notes"] == "phase 6 mcp create log", "MCP created notes mismatch")
    mcp_updated = client.mcp_tool_call(
        "mcp-update-log",
        22,
        "update_log",
        {
            "log_id": mcp_log_id,
            "quantity": {"amount": "105", "unit": "g"},
            "notes": "phase 6 mcp updated log",
        },
    )
    client.mark_action("log:write-mcp-created", "updated", "mcp-update-log")
    _require(mcp_updated["id"] == mcp_log_id, "MCP updated log id changed")
    _require(mcp_updated["quantity"] == {"amount": "105", "unit": "g"}, "MCP updated quantity mismatch")
    _require(mcp_updated["notes"] == "phase 6 mcp updated log", "MCP updated notes mismatch")

    # 12. Expanded coverage: MCP write tools, admin users, auth, error paths.
    mcp_deleted_create = client.mcp_tool_call(
        "mcp-create-log-for-delete",
        23,
        "create_log",
        {
            "log_date": WRITE_LOG_DATE,
            "meal_slot": "snack",
            "device_timezone": "Asia/Kolkata",
            "item": {"type": "product", "id": seed_products["product:custom-08"]},
            "quantity": {"amount": "45", "unit": "g"},
            "notes": "phase 6 mcp log to delete",
        },
    )
    mcp_deleted_log_id = client.assign_logical(
        "log:write-mcp-deleted", mcp_deleted_create["id"]
    )
    mcp_delete_result = client.mcp_tool_call(
        "mcp-delete-log", 24, "delete_log", {"log_id": mcp_deleted_log_id}
    )
    client.mark_action("log:write-mcp-deleted", "deleted", "mcp-delete-log")
    _require(mcp_delete_result == {"deleted": True}, f"MCP delete_log result: {mcp_delete_result!r}")

    mcp_adhoc = client.mcp_tool_call(
        "mcp-create-ad-hoc-log",
        25,
        "create_ad_hoc_log",
        {
            "log_date": WRITE_LOG_DATE,
            "meal_slot": "lunch",
            "device_timezone": "Asia/Kolkata",
            "name": "Phase 6 MCP Ad Hoc 🥣",
            "brand": "Phase 6 MCP",
            "quantity": {"amount": "1", "unit": "serving"},
            "nutrients": [
                {"code": "ENERGY_KCAL", "amount": "310", "unit": "kcal"},
                {"code": "PROTEIN_G", "amount": "11", "unit": "g"},
                {"code": "CARBS_G", "amount": "42", "unit": "g"},
                {"code": "FAT_G", "amount": "9", "unit": "g"},
                {"code": "FIBER_G", "amount": "5", "unit": "g"},
            ],
            "notes": "phase 6 mcp ad hoc log",
        },
    )
    client.assign_logical("log:write-mcp-adhoc", mcp_adhoc["id"])
    _require(mcp_adhoc["item"]["type"] == "ad_hoc", "MCP ad-hoc item type mismatch")
    _require(mcp_adhoc["item"]["name"] == "Phase 6 MCP Ad Hoc 🥣", "MCP ad-hoc name mismatch")

    mcp_batch = client.mcp_tool_call(
        "mcp-create-logs-batch",
        26,
        "create_logs_batch",
        {
            "items": [
                {
                    "log_date": WRITE_LOG_DATE,
                    "meal_slot": "breakfast",
                    "device_timezone": "Asia/Kolkata",
                    "item": {"type": "product", "id": seed_products["product:custom-07"]},
                    "quantity": {"amount": "60", "unit": "g"},
                    "notes": "phase 6 mcp batch one",
                },
                {
                    "log_date": WRITE_LOG_DATE,
                    "meal_slot": "dinner",
                    "device_timezone": "Asia/Kolkata",
                    "item": {"type": "product", "id": seed_products["product:custom-08"]},
                    "quantity": {"amount": "70", "unit": "g"},
                    "notes": "phase 6 mcp batch two",
                },
            ]
        },
    )
    _require(len(mcp_batch.get("items", [])) == 2, f"MCP batch items mismatch: {mcp_batch!r}")
    for batch_index, batch_log in enumerate(mcp_batch["items"], start=1):
        client.assign_logical(f"log:write-mcp-batch-{batch_index}", batch_log["id"])

    mcp_custom_body = {
        "name": "Phase 6 MCP Custom Food",
        "brand": "Phase 6 MCP Brand",
        "categories": ["phase6", "mcp"],
        "default_quantity": "1",
        "default_unit": "serving",
        "nutrients": [
            {"code": "ENERGY_KCAL", "amount_per_100g": "155.5", "source": "phase6", "confidence": "approved"},
            {"code": "PROTEIN_G", "amount_per_100g": "12.25", "source": "phase6", "confidence": None},
            {"code": "CARBS_G", "amount_per_100g": "18.75", "source": "phase6", "confidence": "derived"},
            {"code": "FAT_G", "amount_per_100g": "4.125", "source": "phase6", "confidence": None},
        ],
        "servings": [
            {"unit": "serving", "grams_per_unit": "50"},
            {"unit": "slice", "grams_per_unit": "25"},
        ],
    }
    mcp_product = client.mcp_tool_call(
        "mcp-create-custom-food", 27, "create_custom_food", mcp_custom_body
    )
    mcp_product_id = client.assign_logical("product:write-mcp-custom", mcp_product["id"])
    _require(mcp_product["name"] == "Phase 6 MCP Custom Food", "MCP created food name mismatch")
    mcp_product_update_body = dict(mcp_custom_body)
    mcp_product_update_body["name"] = "Phase 6 MCP Custom Food Updated"
    mcp_product_update_body["brand"] = None
    mcp_product_update_body["categories"] = ["phase6", "mcp", "updated"]
    mcp_product_updated = client.mcp_tool_call(
        "mcp-update-custom-food",
        28,
        "update_custom_food",
        {"food_id": mcp_product_id, **mcp_product_update_body},
    )
    client.mark_action("product:write-mcp-custom", "updated", "mcp-update-custom-food")
    _require(
        mcp_product_updated["id"] == mcp_product_id,
        "MCP updated food id mismatch",
    )
    _require(
        mcp_product_updated["name"] == "Phase 6 MCP Custom Food Updated",
        "MCP updated food name mismatch",
    )
    mcp_product_deleted = client.mcp_tool_call(
        "mcp-delete-custom-food",
        29,
        "delete_custom_food",
        {"food_id": mcp_product_id},
    )
    client.mark_action("product:write-mcp-custom", "deleted", "mcp-delete-custom-food")
    _require(
        mcp_product_deleted == {"deleted": True},
        f"MCP delete_custom_food result: {mcp_product_deleted!r}",
    )

    # MCP tool error responses.
    client.mcp_tool_call_expect_error(
        "mcp-error-create-log-bad-date",
        30,
        "create_log",
        {
            "log_date": "2026-02-30",
            "item": {"type": "product", "id": seed_products["product:custom-07"]},
            "quantity": {"amount": "10", "unit": "g"},
        },
        expect_text="log_date must be a YYYY-MM-DD date",
    )
    client.mcp_tool_call_expect_error(
        "mcp-error-get-log-unknown",
        31,
        "get_log",
        {"log_id": "00000000-0000-4000-8000-000000000000"},
        expect_text="resource not found",
    )
    client.mcp_tool_call_expect_error(
        "mcp-error-create-batch-empty",
        32,
        "create_logs_batch",
        {"items": []},
        expect_text="batch must contain at least one log",
    )
    client.mcp_tool_call_expect_error(
        "mcp-error-delete-log-unknown",
        33,
        "delete_log",
        {"log_id": "00000000-0000-4000-8000-000000000000"},
        expect_text="resource not found",
    )

    # Admin scratch user create -> disable -> enable -> GETs.
    admin_users = client.request(
        "admin-users-list",
        "GET",
        "/api/admin/users",
        auth="session:admin",
        expected_status=200,
    )
    dora_matches = [user for user in admin_users["users"] if user["username"] == "dora"]
    _require(len(dora_matches) == 1, f"expected one dora admin user: {admin_users!r}")
    dora_profile_id = dora_matches[0]["id"]

    scratch_created = client.request(
        "admin-create-scratch-user",
        "POST",
        "/api/admin/users",
        auth="session:admin",
        body={
            "username": WRITE_SCRATCH_USERNAME,
            "display_name": WRITE_SCRATCH_DISPLAY,
            "initial_password": WRITE_SCRATCH_PASSWORD,
        },
        expected_status=201,
    )
    scratch_identity_id = client.assign_logical(
        "identity:write-scratch", scratch_created["identity"]["id"]
    )
    scratch_profile_id = client.assign_logical(
        "profile:write-scratch", scratch_created["profile"]["id"]
    )
    _require(
        scratch_created["identity"]["username"] == WRITE_SCRATCH_USERNAME,
        "scratch user username mismatch",
    )
    client.request(
        "admin-disable-scratch-user",
        "POST",
        f"/api/admin/users/{scratch_profile_id}/disable",
        auth="session:admin",
        expected_status=200,
    )
    client.mark_action("identity:write-scratch", "updated", "admin-disable-scratch-user")
    disabled_user = client.request(
        "admin-get-scratch-user-disabled",
        "GET",
        f"/api/admin/users/{scratch_profile_id}",
        auth="session:admin",
        expected_status=200,
    )
    _require(disabled_user["status"] == "disabled", "scratch user not disabled")
    client.request(
        "admin-enable-scratch-user",
        "POST",
        f"/api/admin/users/{scratch_profile_id}/enable",
        auth="session:admin",
        expected_status=200,
    )
    client.mark_action("identity:write-scratch", "updated", "admin-enable-scratch-user")
    enabled_user = client.request(
        "admin-get-scratch-user-enabled",
        "GET",
        f"/api/admin/users/{scratch_profile_id}",
        auth="session:admin",
        expected_status=200,
    )
    _require(enabled_user["status"] == "active", "scratch user not enabled")
    client.request(
        "admin-get-dora-user",
        "GET",
        f"/api/admin/users/{dora_profile_id}",
        auth="session:admin",
        expected_status=200,
    )

    # Required GET endpoints.
    session_alex = client.request(
        "auth-session-alex",
        "GET",
        "/api/auth/session",
        auth="session:alex",
        expected_status=200,
    )
    _require(
        session_alex["identity"]["username"] == "alex",
        "auth session identity mismatch",
    )
    bootstrap_status = client.request(
        "auth-bootstrap-status",
        "GET",
        "/api/auth/bootstrap/status",
        auth=None,
        expected_status=200,
    )
    _require(bootstrap_status == {"admin_exists": True}, f"bootstrap status mismatch: {bootstrap_status!r}")
    nutrient = client.request(
        "nutrients-get-known",
        "GET",
        "/api/nutrients/ENERGY_KCAL",
        auth="session:alex",
        expected_status=200,
    )
    _require(nutrient["code"] == "ENERGY_KCAL", "nutrient get mismatch")

    # Logout session: login, logout, then old cookie must be rejected.
    client.login("login-alex-logout", "alex", store_as="alex-logout")
    login_count += 1
    client.request(
        "logout-alex-logout",
        "POST",
        "/api/auth/logout",
        auth="session:alex-logout",
        expected_status=200,
    )
    client.record_session_revoked_step("logout-alex-logout")
    logged_out = client.request(
        "auth-session-after-logout",
        "GET",
        "/api/auth/session",
        auth="session:alex-logout",
        expected_status=401,
    )
    _require(
        logged_out.get("error", {}).get("code") in ("session_revoked", "session_not_found"),
        f"logged-out session error: {logged_out!r}",
    )

    # API key authentication coverage.
    client.request(
        "api-key-auth-active-read",
        "GET",
        "/api/foods/search?" + urllib.parse.urlencode({"q": "Phase 6 MCP"}),
        auth="api_key:write-active",
        expected_status=200,
    )
    mcp_active_read = client.mcp_tool_call(
        "mcp-active-key-read-logs",
        40,
        "list_logs",
        {"log_date": WRITE_LOG_DATE},
        auth="mcp:write-active",
    )
    _require("items" in mcp_active_read, "MCP active-key list_logs response missing items")

    revoked_auth = client.request(
        "api-key-auth-revoked-unauthorized",
        "GET",
        "/api/foods/search?" + urllib.parse.urlencode({"q": "apple"}),
        auth="api_key:write-revoked",
        expected_status=401,
    )
    _require(
        revoked_auth.get("error", {}).get("code") == "invalid_api_key",
        f"revoked key error: {revoked_auth!r}",
    )
    revoked_mcp = client.request(
        "mcp-auth-revoked-unauthorized",
        "POST",
        "/api/mcp",
        auth="mcp:write-revoked",
        body={"jsonrpc": "2.0", "id": 42, "method": "tools/list", "params": {}},
        expected_status=401,
    )
    _require(
        revoked_mcp.get("error", {}).get("code") == "invalid_api_key",
        f"revoked MCP key error: {revoked_mcp!r}",
    )
    insufficient_rest = client.request(
        "api-key-read-scope-write-forbidden",
        "POST",
        "/api/logs",
        auth="api_key:write-read-active",
        body={
            "log_date": WRITE_LOG_DATE,
            "item": {"type": "product", "id": seed_products["product:custom-07"]},
            "quantity": {"amount": "10", "unit": "g"},
        },
        expected_status=403,
    )
    _require(
        insufficient_rest.get("error", {}).get("code") == "insufficient_scope",
        f"insufficient scope REST error: {insufficient_rest!r}",
    )
    client.mcp_tool_call_expect_error(
        "mcp-read-scope-write-insufficient",
        41,
        "create_log",
        {
            "log_date": WRITE_LOG_DATE,
            "item": {"type": "product", "id": seed_products["product:custom-07"]},
            "quantity": {"amount": "10", "unit": "g"},
        },
        auth="mcp:write-read-active",
        expect_text="read_write API key scope required",
    )

    # REST validation and error paths.
    client.request(
        "error-log-bad-date",
        "POST",
        "/api/logs",
        auth="session:alex",
        body={
            "log_date": "2026-13-40",
            "item": {"type": "product", "id": seed_products["product:custom-07"]},
            "quantity": {"amount": "10", "unit": "g"},
        },
        expected_status=400,
    )
    negative_quantity = client.request(
        "error-log-negative-quantity",
        "POST",
        "/api/logs",
        auth="session:alex",
        body={
            "log_date": WRITE_LOG_DATE,
            "item": {"type": "product", "id": seed_products["product:custom-07"]},
            "quantity": {"amount": "-5", "unit": "g"},
        },
        expected_status=400,
    )
    _require(
        negative_quantity.get("error", {}).get("code") == "validation",
        f"negative quantity error: {negative_quantity!r}",
    )
    client.request(
        "error-log-unknown-unit",
        "POST",
        "/api/logs",
        auth="session:alex",
        body={
            "log_date": WRITE_LOG_DATE,
            "item": {"type": "product", "id": seed_products["product:custom-07"]},
            "quantity": {"amount": "10", "unit": "not_a_unit"},
        },
        expected_status=400,
    )
    client.request(
        "error-log-missing-field",
        "POST",
        "/api/logs",
        auth="session:alex",
        body={
            "log_date": WRITE_LOG_DATE,
            "item": {"type": "product", "id": seed_products["product:custom-07"]},
        },
        expected_status=422,
    )
    client.request(
        "error-log-invalid-uuid-path",
        "GET",
        "/api/logs/not-a-uuid",
        auth="session:alex",
        expected_status=400,
    )
    client.request(
        "error-log-malformed-json",
        "POST",
        "/api/logs",
        auth="session:alex",
        body=None,
        raw_body=b'{"log_date":',
        expected_status=400,
    )
    username_taken = client.request(
        "error-admin-username-taken",
        "POST",
        "/api/admin/users",
        auth="session:admin",
        body={
            "username": "alex",
            "display_name": "Duplicate Alex",
            "initial_password": WRITE_SCRATCH_PASSWORD,
        },
        expected_status=409,
    )
    _require(
        username_taken.get("error", {}).get("code") == "username_taken",
        f"username_taken error: {username_taken!r}",
    )
    admin_exists = client.request(
        "error-bootstrap-admin-already-exists",
        "POST",
        "/api/auth/bootstrap/admin",
        auth=None,
        body={"username": "phase6_other_admin", "password": WRITE_SCRATCH_PASSWORD},
        expected_status=409,
    )
    _require(
        admin_exists.get("error", {}).get("code") == "admin_already_exists",
        f"admin_already_exists error: {admin_exists!r}",
    )
    api_key_not_found = client.request(
        "error-api-key-not-found",
        "DELETE",
        "/api/auth/api-keys/00000000-0000-4000-8000-000000000000",
        auth="session:alex",
        expected_status=404,
    )
    _require(
        api_key_not_found.get("error", {}).get("code") == "api_key_not_found",
        f"api_key_not_found error: {api_key_not_found!r}",
    )
    unknown_nutrient = client.request(
        "error-nutrient-not-found",
        "GET",
        "/api/nutrients/PHASE6_UNKNOWN",
        auth="session:alex",
        expected_status=404,
    )
    _require(
        unknown_nutrient.get("error", {}).get("code") == "not_found",
        f"unknown nutrient error: {unknown_nutrient!r}",
    )
    wrong_password = client.request(
        "error-login-wrong-password",
        "POST",
        "/api/auth/login",
        auth=None,
        body={"username": "alex", "password": "definitely-wrong-password"},
        expected_status=401,
    )
    _require(
        wrong_password.get("error", {}).get("code") == "invalid_credentials",
        f"wrong password error: {wrong_password!r}",
    )

    # Import staging validation rejections on a separate pending import.
    reject_import = client.request(
        "import-reject-create",
        "POST",
        "/api/imports",
        auth="session:admin",
        body={"source": "OFF"},
        expected_status=201,
    )
    reject_import_id = client.assign_logical("import:write-reject", reject_import["id"])
    reject_foods = client.request(
        "import-reject-stage-foods",
        "POST",
        f"/api/imports/{reject_import_id}/foods",
        auth="session:admin",
        body={
            "rows": [
                {
                    "row_number": 50,
                    "source": "OFF",
                    "source_id": WRITE_REJECT_IMPORT_SOURCE_IDS[0],
                    "barcode": None,
                    "name": "   ",
                    "brand": None,
                    "categories": [],
                },
                {
                    "row_number": 51,
                    "source": "OFF",
                    "source_id": "   ",
                    "barcode": None,
                    "name": "Bad Source Id",
                    "brand": None,
                    "categories": [],
                },
            ]
        },
        expected_status=200,
    )
    _require(
        reject_foods == {"accepted": 0, "rejected": 2},
        f"reject foods mismatch: {reject_foods!r}",
    )
    client.record_row_step_hint(
        "import_errors", f"{reject_import_id}:50", "import-reject-stage-foods"
    )
    client.record_row_step_hint(
        "import_errors", f"{reject_import_id}:51", "import-reject-stage-foods"
    )
    # Staging error insertion order follows request row input order.
    client.record_import_error_order(
        reject_import_id,
        "import-reject-stage-foods",
        [50, 51],
    )
    reject_servings = client.request(
        "import-reject-stage-servings",
        "POST",
        f"/api/imports/{reject_import_id}/servings",
        auth="session:admin",
        body={
            "rows": [
                {
                    "row_number": 60,
                    "source": "OFF",
                    "source_id": WRITE_REJECT_IMPORT_SOURCE_IDS[0],
                    "unit": "serving",
                    "grams_per_unit": "0",
                }
            ]
        },
        expected_status=200,
    )
    _require(
        reject_servings == {"accepted": 0, "rejected": 1},
        f"reject servings mismatch: {reject_servings!r}",
    )
    client.record_row_step_hint(
        "import_errors", f"{reject_import_id}:60", "import-reject-stage-servings"
    )
    client.record_import_error_order(
        reject_import_id,
        "import-reject-stage-servings",
        [60],
    )
    reject_errors = client.request(
        "import-reject-errors",
        "GET",
        f"/api/imports/{reject_import_id}/errors",
        auth="session:admin",
        expected_status=200,
    )
    _require(
        {item["row_number"] for item in reject_errors["items"]} == {50, 51, 60},
        f"reject errors rows mismatch: {reject_errors!r}",
    )
    client.request(
        "import-reject-detail",
        "GET",
        f"/api/imports/{reject_import_id}",
        auth="session:admin",
        expected_status=200,
    )

    keys_after = client.request(
        "api-keys-list-after-mcp",
        "GET",
        "/api/auth/api-keys",
        auth="session:alex",
        expected_status=200,
    )
    seed_key_after = find_seed_key(keys_after)
    before_used = seed_key_before["last_used_at"]
    after_used = seed_key_after["last_used_at"]
    _require(before_used is not None and after_used is not None, "seed key last_used_at missing")
    _require(
        _parse_rfc3339(after_used) > _parse_rfc3339(before_used),
        f"MCP did not bump seed key last_used_at: {before_used!r} -> {after_used!r}",
    )
    _require(
        keys_before["items"][0]["created_at"] == keys_after["items"][0]["created_at"],
        "API key list order/creation time changed unexpectedly",
    )

    result = client.finish()
    result.side_effects = {
        "login_count": login_count,
        "mcp_last_used_bumped": True,
        "soft_deleted_product": result.logical_token("product:write-custom"),
        "soft_deleted_product_token": result.logical_token("product:write-custom"),
        "diary_prefs_alex_slots": list(WRITE_DIARY_PREFS_ALEX),
        "import_source_ids": list(WRITE_IMPORT_SOURCE_IDS),
        "import_source": "OFF",
        "api_key_token_hints": token_hints,
        "api_key_tokens": token_secrets,
        "api_key_expiry_days": dict(result.api_key_expiry_days),
        "deleted_log_token": result.logical_token("log:write-deleted"),
        "deleted_meal_token": result.logical_token("meal:write-deleted"),
        "created_log_main_token": result.logical_token("log:write-main"),
        "mcp_log_token": result.logical_token("log:write-mcp-created"),
        "mcp_log_id": mcp_log_id,
        "active_api_key_token": result.logical_token("api_key:write-active"),
        "revoked_api_key_token": result.logical_token("api_key:write-revoked"),
        "read_active_api_key_token": result.logical_token(
            "api_key:write-read-active"
        ),
        "mcp_custom_product_token": result.logical_token(
            "product:write-mcp-custom"
        ),
        "scratch_identity_token": result.logical_token("identity:write-scratch"),
        "scratch_profile_token": result.logical_token("profile:write-scratch"),
        "reject_import_token": result.logical_token("import:write-reject"),
        "dora_profile_uuid": dora_profile_id,
        "goal_date": today_utc,
    }
    result.secret_replacements = {}
    for logical, token in token_secrets.items():
        result.secret_replacements[token] = f"<{logical}.token>"
    for logical, hint in token_hints.items():
        result.secret_replacements[hint] = f"<{logical}.token_hint>"
    _require(
        _utc_today() == today_utc,
        f"UTC date rolled over during {engine} write round; no silent retry",
    )
    return result


# ─── Ledger-backed write-round snapshot normalizer ───────────────────────────

# Documented capture-side-effect masks carried over from the golden snapshot
# request list. Capture itself logs sessions in and MCP bumps api_keys.last_used_at;
# these two masks hide only that best-effort heartbeat on API-key list responses.
CAPTURE_SIDE_EFFECT_MASKS: dict[str, tuple[str, ...]] = {
    "alex-auth-api-keys": ("items[*].last_used_at",),
    "sam-auth-api-keys": ("items[*].last_used_at",),
}


def _pointer_target_paths(body: Any, pointer: str) -> set[tuple[str | int, ...]]:
    tokens = snapshot.parse_pointer(pointer)
    matched: set[tuple[str | int, ...]] = set()
    snapshot._apply_pointer(copy.deepcopy(body), tokens, (), matched)
    return matched


def _natural_key_timestamp_object(request_id: str, node: Any) -> str | None:
    if not isinstance(node, dict):
        return None
    if (
        request_id == "write-goal-today"
        and "requested_date" in node
        and "effective_from" in node
        and "source" in node
    ):
        return "goal"
    return None


def _norm_api_timestamp(value: Any, context: str) -> datetime:
    try:
        return validate_api_timestamp_string(value, context)
    except CheckFailure as exc:
        raise snapshot.NormalizationError(str(exc)) from exc


def _validate_api_db_timestamp(
    raw_id: str,
    field: str,
    value: Any,
    parsed: datetime | None,
    stored_row: Mapping[str, Any] | None,
    actions: Mapping[str, Sequence[str]],
    result: Any | None,
    response_step: str | None,
    context: str,
) -> None:
    """Require a masked minted API timestamp to equal the stored DB µs value.

    Uses the engine's own DB snapshot (for captures/final states) or the stored
    final value when the response step is the latest action for that field;
    create responses of later-updated rows compare updated_at to stored
    created_at (updated_at == created_at at creation time).
    """
    if stored_row is None or field not in stored_row:
        return
    stored = stored_row[field]
    if result is not None and response_step is not None:
        if field == "updated_at":
            updates = list(actions.get("updated", []))
            if updates and response_step != updates[-1]:
                created = list(actions.get("created", []))
                if created and response_step == created[-1] and "created_at" in stored_row:
                    stored = stored_row["created_at"]
                else:
                    return
        elif field not in ("created_at", "expires_at"):
            action_steps = list(actions.get(_field_action(field), []))
            if field == "last_seen_at" and not action_steps:
                action_steps = list(actions.get("created", []))
            if action_steps:
                order = _result_step_order(result)
                latest = sorted(
                    action_steps, key=lambda step: order.get(step, 10**9)
                )[-1]
                if response_step != latest:
                    return
    if value is None:
        if stored is not None:
            raise snapshot.NormalizationError(
                f"{context}: API {field} is null but stored DB value is {stored}"
            )
        return
    if stored is None:
        raise snapshot.NormalizationError(
            f"{context}: API {field} is {value!r} but stored DB value is null"
        )
    if parsed is None:
        raise snapshot.NormalizationError(
            f"{context}: cannot compare unparsed API timestamp {value!r}"
        )
    api_us = _dt_to_us(parsed)
    if int(stored) != api_us:
        raise snapshot.NormalizationError(
            f"{context}: API {field} {value!r} ({api_us}us) != stored DB value "
            f"{int(stored)}us (possible precision truncation)"
        )


def _result_step_order(result: Any) -> dict[str, int]:
    if hasattr(result, "steps"):
        order = {
            step["name"]: idx
            for idx, step in enumerate(result.steps)
            if isinstance(step, dict) and "name" in step
        }
        if order:
            return order
    if hasattr(result, "executed_steps"):
        return {name: idx for idx, name in enumerate(result.executed_steps)}
    return {}


def _eligible_steps_for_response(
    result: Any | None,
    steps: Sequence[str],
    response_step: str | None,
) -> list[str]:
    if result is None or response_step is None:
        return list(steps)
    order = _result_step_order(result)
    if response_step not in order:
        raise snapshot.NormalizationError(f"unknown response step {response_step!r}")
    limit = order[response_step]
    eligible = [step for step in steps if order.get(step, 10**9) <= limit]
    eligible.sort(key=lambda step: order.get(step, 10**9))
    return eligible


def _action_timestamp_steps(
    actions: Mapping[str, Sequence[str]],
    field: str,
    context: str,
    *,
    result: "WriteRoundResult | None" = None,
    response_step: str | None = None,
) -> list[str]:
    action = _field_action(field)
    if field == "updated_at":
        steps = list(actions.get("created", [])) + list(actions.get("updated", []))
        if not steps:
            raise snapshot.NormalizationError(
                f"{context}: no provenance step for updated_at (actions={dict(actions)!r})"
            )
    else:
        steps = list(actions.get(action, []))
        if field == "last_seen_at" and not steps:
            steps = list(actions.get("created", []))
        if not steps:
            raise snapshot.NormalizationError(
                f"{context}: no provenance step for {field} (actions={dict(actions)!r})"
            )
    if result is not None and response_step is not None:
        order = _result_step_order(result)
        if response_step not in order:
            raise snapshot.NormalizationError(
                f"{context}: unknown response step {response_step!r}"
            )
        eligible = _eligible_steps_for_response(result, steps, response_step)
        if not eligible:
            raise snapshot.NormalizationError(
                f"{context}: {field} value set before any provenance action up to "
                f"step {response_step!r}"
            )
        eligible.sort(key=lambda step: order.get(step, 10**9))
        if field == "last_used_at":
            # Latest eligible refresh candidates; straddling intervals record
            # both the previous eligible step and the current one.
            return eligible
        return [eligible[-1]]
    if result is not None:
        order = _result_step_order(result)
        steps_sorted = sorted(steps, key=lambda step: order.get(step, 10**9))
        if field == "last_used_at":
            return steps_sorted
        return [steps_sorted[-1]]
    return [steps[-1]]


def _validate_ts_in_result_step(
    result: "WriteRoundResult",
    steps: Sequence[str],
    parsed: datetime,
    context: str,
) -> None:
    value_us = _dt_to_us(parsed)
    failures: list[str] = []
    for step in steps:
        try:
            _require_within_step(result, step, value_us, context)
            return
        except CheckFailure as exc:
            failures.append(str(exc))
    raise snapshot.NormalizationError(
        f"{context}: timestamp {parsed.isoformat()} outside provenance step interval: "
        + " | ".join(failures)
    )


def normalize_write_response_body(
    request_id: str,
    body: Any,
    uuid_tokens: Mapping[str, str],
    *,
    value_replacements: Mapping[str, str] | None = None,
    extra_masks: Sequence[str] = (),
    result: "WriteRoundResult | None" = None,
    golden_uuids: frozenset[str] | set[str] | None = None,
    response_step: str | None = None,
    db_timestamp_values: Mapping[str, Mapping[str, Any]] | None = None,
) -> tuple[Any, list[str], dict[str, Any]]:
    """Ledger-replace minted ids/secrets, validate + mask minted timestamps.

    Provenance is strict: ledger entries may not contain golden UUIDs. A
    timestamp field is masked only when its pre-replacement object ``id`` maps
    to a round-minted ledger entry (or is the natural-key goal object). Before
    masking, each timestamp string is validated for exact RFC3339 UTC chrono
    AutoSi format/precision and (when ``result`` is supplied) must lie inside
    the creating/updating/deleting step interval; API key expiry deltas are
    checked against the requested ``expires_in_days``. Golden-row ids and
    timestamps stay raw. Any extra/stale/unmatched/golden/unlisted timestamp
    fails loudly.
    """
    golden_set = {canonical.canonical_uuid(value) for value in (golden_uuids or ())}
    if result is not None:
        golden_set |= set(result.golden_uuids)
    ledger_uuid_set = {
        canonical.canonical_uuid(raw) for raw in uuid_tokens
    }
    ledger_uuid_set |= {canonical.canonical_uuid(raw) for raw in uuid_tokens.values() if _is_uuid_text(raw)}
    # uuid_tokens is expected uuid -> token; also accept token -> uuid keys if
    # callers invert, but ledger provenance must never include golden ids.
    overlap = sorted(ledger_uuid_set & golden_set)
    if overlap:
        raise snapshot.NormalizationError(
            f"{request_id}: ledger contains golden-row UUID(s) {overlap[:3]!r}; "
            "refusing to tokenize golden ids"
        )
    replacements = dict(uuid_tokens)
    if value_replacements:
        replacements.update(value_replacements)

    ledger_masks: set[str] = set()
    natural_masks: set[str] = set()
    secret_masks: set[str] = set()
    ledger_sources: dict[str, str] = {}
    validated_paths: set[str] = set()
    format_signatures: dict[str, str] = {}
    ttl_checks = 0
    observed_volatile_paths: list[tuple[tuple[str | int, ...], str, Any]] = []

    def null_provenance_steps(
        actions: Mapping[str, Sequence[str]], field: str
    ) -> list[str]:
        if field == "updated_at":
            steps = list(actions.get("created", [])) + list(actions.get("updated", []))
        else:
            steps = list(actions.get(_field_action(field), []))
            if field == "last_seen_at" and not steps:
                steps = list(actions.get("created", []))
        if result is None:
            return steps
        return _eligible_steps_for_response(result, steps, response_step)

    def walk(node: Any, path: tuple[str | int, ...]) -> None:
        nonlocal ttl_checks
        if isinstance(node, dict):
            obj_id = node.get("id")
            raw_obj_id = (
                canonical.canonical_uuid(obj_id)
                if isinstance(obj_id, str) and _is_uuid_text(obj_id)
                else None
            )
            is_golden_object = raw_obj_id is not None and raw_obj_id in golden_set
            is_ledger_object = (
                raw_obj_id is not None
                and raw_obj_id in ledger_uuid_set
                and not is_golden_object
            )
            natural_kind = None if (is_golden_object or is_ledger_object) else _natural_key_timestamp_object(request_id, node)
            for key, value in node.items():
                if (
                    is_ledger_object
                    and key == "token"
                    and isinstance(value, str)
                    and value
                ):
                    secret_masks.add(_pointer_for_path(path + (key,)))
                    continue
                if key not in TIMESTAMP_FIELDS:
                    continue
                pointer = _pointer_for_path(path + (key,))
                if value is None:
                    if is_ledger_object or natural_kind is not None:
                        if key in ("created_at", "updated_at"):
                            raise snapshot.NormalizationError(
                                f"{request_id}{pointer}: required {key} is null on a "
                                "minted object"
                            )
                        if key != "expires_at":
                            if is_ledger_object:
                                assert raw_obj_id is not None
                                actions = result.uuid_actions.get(raw_obj_id, {}) if result is not None else {}
                            else:
                                actions = result.natural_actions.get(natural_kind, {}) if result is not None else {}
                            occurred = null_provenance_steps(actions, key)
                            if result is not None and occurred:
                                raise snapshot.NormalizationError(
                                    f"{request_id}{pointer}: {key} is null but provenance "
                                    f"action occurred in steps {occurred!r}"
                                )
                        # Never mask null; keep it as a distinct null value.
                        format_signatures[pointer] = "null"
                        validated_paths.add(pointer)
                        if is_ledger_object and db_timestamp_values is not None:
                            assert raw_obj_id is not None
                            actions = (
                                result.uuid_actions.get(raw_obj_id, {})
                                if result is not None
                                else {}
                            )
                            _validate_api_db_timestamp(
                                raw_obj_id,
                                key,
                                None,
                                None,
                                db_timestamp_values.get(raw_obj_id),
                                actions,
                                result,
                                response_step,
                                f"{request_id}{pointer}",
                            )
                    elif is_golden_object:
                        pass
                    continue
                if isinstance(value, (dict, list)):
                    # JSON-schema/tool-schema property named created_at, not a value.
                    continue
                if not isinstance(value, str) or not value:
                    if is_ledger_object or natural_kind is not None:
                        raise snapshot.NormalizationError(
                            f"{request_id}{pointer}: minted timestamp is not a string: {value!r}"
                        )
                    if not is_golden_object:
                        observed_volatile_paths.append((path + (key,), key, value))
                    continue
                context = f"{request_id}{pointer}"
                if is_ledger_object:
                    assert raw_obj_id is not None
                    parsed = _norm_api_timestamp(value, context)
                    if key != "expires_at" and result is not None:
                        actions = result.uuid_actions.get(raw_obj_id, {})
                        steps = _action_timestamp_steps(
                            actions,
                            key,
                            context,
                            result=result,
                            response_step=response_step,
                        )
                        _validate_ts_in_result_step(result, steps, parsed, context)
                    ledger_masks.add(pointer)
                    ledger_sources[pointer] = raw_obj_id
                    validated_paths.add(pointer)
                    format_signatures[pointer] = _timestamp_format_signature(value, context)
                    if db_timestamp_values is not None:
                        actions = (
                            result.uuid_actions.get(raw_obj_id, {})
                            if result is not None
                            else {}
                        )
                        _validate_api_db_timestamp(
                            raw_obj_id,
                            key,
                            value,
                            parsed,
                            db_timestamp_values.get(raw_obj_id),
                            actions,
                            result,
                            response_step,
                            f"{request_id}{pointer}",
                        )
                elif natural_kind is not None:
                    parsed = _norm_api_timestamp(value, context)
                    if result is not None:
                        actions = result.natural_actions.get(natural_kind, {})
                        steps = _action_timestamp_steps(
                            actions,
                            key,
                            context,
                            result=result,
                            response_step=response_step,
                        )
                        _validate_ts_in_result_step(result, steps, parsed, context)
                    natural_masks.add(pointer)
                    validated_paths.add(pointer)
                    format_signatures[pointer] = _timestamp_format_signature(value, context)
                elif is_golden_object:
                    # Golden ids/timestamps stay raw and are compared verbatim.
                    pass
                else:
                    observed_volatile_paths.append((path + (key,), key, value))
            if is_ledger_object and result is not None:
                assert raw_obj_id is not None
                token = replacements.get(raw_obj_id, raw_obj_id)
                if isinstance(token, str) and token in result.api_key_expiry_days:
                    days = result.api_key_expiry_days[token]
                    expires_value = node.get("expires_at")
                    if days is None:
                        if expires_value is not None:
                            raise snapshot.NormalizationError(
                                f"{request_id}{_pointer_for_path(path)}: default-TTL key "
                                f"{token} has expires_at {expires_value!r}"
                            )
                    else:
                        _require_norm_local(
                            isinstance(expires_value, str),
                            f"{request_id}{_pointer_for_path(path)}: API key {token} "
                            f"missing expires_at (expected {days} days)",
                        )
                        created_value = node.get("created_at")
                        _require_norm_local(
                            isinstance(created_value, str),
                            f"{request_id}{_pointer_for_path(path)}: API key {token} "
                            "expires_at without created_at",
                        )
                        created_dt = _norm_api_timestamp(
                            created_value, f"{request_id}/created_at"
                        )
                        expires_dt = _norm_api_timestamp(
                            expires_value, f"{request_id}/expires_at"
                        )
                        delta_us = _dt_to_us(expires_dt) - _dt_to_us(created_dt)
                        if delta_us != days * DAY_US:
                            raise snapshot.NormalizationError(
                                f"{request_id}{_pointer_for_path(path)}: API key {token} "
                                f"TTL {delta_us}us != requested {days} days "
                                f"({days * DAY_US}us)"
                            )
                    ttl_checks += 1
            # Check updated_at >= created_at when both are minted strings.
            if (is_ledger_object or natural_kind is not None):
                created_value = node.get("created_at")
                updated_value = node.get("updated_at")
                if isinstance(created_value, str) and isinstance(updated_value, str):
                    created_dt = _norm_api_timestamp(created_value, f"{request_id}/created_at")
                    updated_dt = _norm_api_timestamp(updated_value, f"{request_id}/updated_at")
                    if updated_dt < created_dt:
                        raise snapshot.NormalizationError(
                            f"{request_id}{_pointer_for_path(path)}: updated_at "
                            f"{updated_value!r} < created_at {created_value!r}"
                        )
                expires_value = node.get("expires_at")
                if (
                    is_ledger_object
                    and isinstance(created_value, str)
                    and isinstance(expires_value, str)
                ):
                    created_dt = _norm_api_timestamp(created_value, f"{request_id}/created_at")
                    expires_dt = _norm_api_timestamp(expires_value, f"{request_id}/expires_at")
                    if expires_dt <= created_dt:
                        raise snapshot.NormalizationError(
                            f"{request_id}{_pointer_for_path(path)}: expires_at <= created_at"
                        )
            for key, child in node.items():
                walk(child, path + (key,))
        elif isinstance(node, list):
            for index, child in enumerate(node):
                walk(child, path + (index,))

    def _require_norm_local(condition: bool, message: str) -> None:
        if not condition:
            raise snapshot.NormalizationError(message)

    walk(body, ())

    side_effect_masks = list(CAPTURE_SIDE_EFFECT_MASKS.get(request_id, ()))
    expected = sorted(
        ledger_masks | natural_masks | secret_masks | set(side_effect_masks)
    )
    extra = list(extra_masks)
    masks_used = sorted(set(expected) | set(extra))
    audit: dict[str, Any] = {
        "ledger_masks": sorted(ledger_masks),
        "natural_key_masks": sorted(natural_masks),
        "secret_masks": sorted(secret_masks),
        "side_effect_masks": side_effect_masks,
        "masks": masks_used,
        "ledger_backed": sorted(ledger_masks),
        "natural_key_backed": sorted(natural_masks),
        "side_effect": [],
        "ledger_mask_sources": ledger_sources,
        "validated_timestamps": sorted(validated_paths),
        "timestamp_formats": {},
        "ttl_checks": ttl_checks,
    }
    side_effect_used: set[str] = set()
    for mask in masks_used:
        matched_paths = _pointer_target_paths(body, mask)
        if not matched_paths:
            raise snapshot.NormalizationError(
                f"{request_id}: stale mask pointer {mask!r}: matched no field"
            )
        if mask not in expected:
            raise snapshot.NormalizationError(
                f"{request_id}: mask {mask!r} is not in the minimal ledger-backed allowlist"
            )
        for path in sorted(matched_paths, key=str):
            field = path[-1]
            parent: Any = body
            for part in path[:-1]:
                parent = parent[part]
            if mask in secret_masks:
                if field != "token" or not isinstance(parent, dict):
                    raise snapshot.NormalizationError(
                        f"{request_id}: secret mask {mask!r} does not target token field"
                    )
                obj_id = parent.get("id")
                normalized_id = (
                    canonical.canonical_uuid(obj_id)
                    if isinstance(obj_id, str) and _is_uuid_text(obj_id)
                    else None
                )
                if normalized_id is None or normalized_id not in ledger_uuid_set or normalized_id in golden_set:
                    raise snapshot.NormalizationError(
                        f"{request_id}: secret mask {mask!r} on non-minted object"
                    )
                continue
            if not isinstance(field, str) or field not in TIMESTAMP_FIELDS:
                raise snapshot.NormalizationError(
                    f"{request_id}: mask {mask!r} targets non-timestamp field at "
                    f"{snapshot.format_json_path(path)}"
                )
            pointer = _pointer_for_path(path)
            value = parent.get(field) if isinstance(parent, dict) else None
            if mask in ledger_masks:
                obj_id = parent.get("id") if isinstance(parent, dict) else None
                normalized_id = (
                    canonical.canonical_uuid(obj_id)
                    if isinstance(obj_id, str) and _is_uuid_text(obj_id)
                    else None
                )
                if normalized_id is None or normalized_id not in ledger_uuid_set or normalized_id in golden_set:
                    raise snapshot.NormalizationError(
                        f"{request_id}: ledger mask {mask!r} matched non-minted object at "
                        f"{snapshot.format_json_path(path)} (id={obj_id!r})"
                    )
                if pointer not in ledger_sources:
                    raise snapshot.NormalizationError(
                        f"{request_id}: ledger mask {mask!r} lacks pre-replacement id source"
                    )
            elif mask in natural_masks:
                if _natural_key_timestamp_object(request_id, parent) is None:
                    raise snapshot.NormalizationError(
                        f"{request_id}: natural-key mask {mask!r} matched non-natural object"
                    )
            else:
                if request_id not in CAPTURE_SIDE_EFFECT_MASKS or mask not in CAPTURE_SIDE_EFFECT_MASKS[request_id]:
                    raise snapshot.NormalizationError(
                        f"{request_id}: undocumented side-effect mask {mask!r}"
                    )
                if isinstance(value, str) and value:
                    parsed_side = _norm_api_timestamp(
                        value, f"{request_id}{pointer} (capture side-effect)"
                    )
                    if pointer not in format_signatures:
                        format_signatures[pointer] = _timestamp_format_signature(
                            value, f"{request_id}{pointer} (capture side-effect)"
                        )
                    if result is not None and isinstance(parent, dict):
                        raw_parent_id = parent.get("id")
                        if isinstance(raw_parent_id, str) and _is_uuid_text(raw_parent_id):
                            normalized_parent = canonical.canonical_uuid(raw_parent_id)
                            if normalized_parent in golden_set:
                                # Golden heartbeat values created during this
                                # round must lie inside the latest key-use step;
                                # unchanged pre-round golden values stay outside
                                # the window.
                                window_start = result.started_at - timedelta(seconds=10)
                                window_end = result.finished_at + timedelta(seconds=10)
                                if window_start <= parsed_side <= window_end:
                                    steps = result.uuid_actions.get(
                                        normalized_parent, {}
                                    ).get("last_used", [])
                                    if not steps:
                                        raise snapshot.NormalizationError(
                                            f"{request_id}{pointer}: golden side-effect "
                                            "timestamp changed in round without key-use provenance"
                                        )
                                    _validate_ts_in_result_step(
                                        result,
                                        steps,
                                        parsed_side,
                                        f"{request_id}{pointer} (capture side-effect)",
                                    )
                elif value is None and pointer not in format_signatures:
                    format_signatures[pointer] = "null"
                side_effect_used.add(mask)
    if observed_volatile_paths:
        path, key, value = observed_volatile_paths[0]
        raise snapshot.NormalizationError(
            f"{request_id}: unlisted volatile timestamp key {snapshot.format_json_path(path)}"
            f" ({key}={value!r}) on a non-golden, non-minted object"
        )
    audit["side_effect"] = sorted(side_effect_used)
    audit["timestamp_formats"] = dict(sorted(format_signatures.items()))
    replaced = _replace_strings(body, replacements)
    try:
        normalized = _normalize_body_preserve_null(replaced, masks_used)
    except snapshot.NormalizationError as exc:
        raise snapshot.NormalizationError(f"{request_id}: {exc}") from exc
    return normalized, masks_used, audit


def build_write_round_extra_specs(
    result: WriteRoundResult,
    *,
    today_utc: str,
) -> list[snapshot.RequestSpec]:
    q = snapshot._query
    main_id = result.explicit_uuid("log:write-main")
    deleted_log_id = result.explicit_uuid("log:write-deleted")
    adhoc_id = result.explicit_uuid("log:write-adhoc")
    product_log_id = result.explicit_uuid("log:write-product-use")
    meal_log_id = result.explicit_uuid("log:write-meal-use")
    mcp_log_id = result.explicit_uuid("log:write-mcp-created")
    custom_product_id = result.explicit_uuid("product:write-custom")
    kept_meal_id = result.explicit_uuid("meal:write-kept")
    deleted_meal_id = result.explicit_uuid("meal:write-deleted")
    custom_meal_id = result.explicit_uuid("meal:write-custom-product")
    import_id = result.explicit_uuid("import:write")
    mcp_deleted_log_id = result.explicit_uuid("log:write-mcp-deleted")
    mcp_product_id = result.explicit_uuid("product:write-mcp-custom")
    scratch_profile_id = result.explicit_uuid("profile:write-scratch")
    reject_import_id = result.explicit_uuid("import:write-reject")
    dora_profile_id = result.side_effects.get("dora_profile_uuid")
    return [
        snapshot.RequestSpec(
            "write-logs-new-date",
            "write round: logs on new write date",
            "GET",
            f"/api/logs{q([('log_date', WRITE_LOG_DATE)])}",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-logs-summary-new-date",
            "write round: summary for new write date",
            "GET",
            f"/api/logs/summary{q([('from_date', WRITE_LOG_DATE), ('to_date', WRITE_LOG_DATE)])}",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-logs-recent-items-new-date",
            "write round: recent items for new write date",
            "GET",
            f"/api/logs/recent-items{q([('from_date', WRITE_LOG_DATE), ('to_date', WRITE_LOG_DATE)])}",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-goal-today",
            "write round: goal saved for today_utc",
            "GET",
            f"/api/goal{q([('date', today_utc)])}",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-meals-list",
            "write round: meals list",
            "GET",
            "/api/meals",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-foods-custom-list",
            "write round: custom foods list (soft-deleted absent)",
            "GET",
            "/api/foods/custom",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-foods-search-phase6",
            "write round: custom food search after soft delete",
            "GET",
            f"/api/foods/search{q([('q', 'Phase 6')])}",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-foods-detail-custom-deleted",
            "write round: soft-deleted custom product detail (404)",
            "GET",
            f"/api/foods/{custom_product_id}",
            auth="session:alex",
            user="alex",
            expected_status=404,
        ),
        snapshot.RequestSpec(
            "write-import-detail",
            "write round: committed import detail",
            "GET",
            f"/api/imports/{import_id}",
            auth="session:admin",
            user="admin",
        ),
        snapshot.RequestSpec(
            "write-import-errors",
            "write round: committed import errors",
            "GET",
            f"/api/imports/{import_id}/errors",
            auth="session:admin",
            user="admin",
        ),
        snapshot.RequestSpec(
            "write-log-detail-main",
            "write round: edited created log detail",
            "GET",
            f"/api/logs/{main_id}",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-log-detail-deleted",
            "write round: deleted log detail (404)",
            "GET",
            f"/api/logs/{deleted_log_id}",
            auth="session:alex",
            user="alex",
            expected_status=404,
        ),
        snapshot.RequestSpec(
            "write-log-detail-adhoc",
            "write round: ad-hoc log detail",
            "GET",
            f"/api/logs/{adhoc_id}",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-log-detail-product-use",
            "write round: custom product log detail",
            "GET",
            f"/api/logs/{product_log_id}",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-log-detail-meal-use",
            "write round: meal log detail",
            "GET",
            f"/api/logs/{meal_log_id}",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-log-detail-mcp",
            "write round: MCP created/updated log detail",
            "GET",
            f"/api/logs/{mcp_log_id}",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-meal-detail-kept",
            "write round: kept updated meal detail",
            "GET",
            f"/api/meals/{kept_meal_id}",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-meal-detail-deleted",
            "write round: deleted meal detail (404)",
            "GET",
            f"/api/meals/{deleted_meal_id}",
            auth="session:alex",
            user="alex",
            expected_status=404,
        ),
        snapshot.RequestSpec(
            "write-meal-detail-custom-product",
            "write round: meal using soft-deleted product detail (404)",
            "GET",
            f"/api/meals/{custom_meal_id}",
            auth="session:alex",
            user="alex",
            expected_status=404,
        ),
        snapshot.RequestSpec(
            "write-auth-session-alex",
            "write round: auth session (required GET)",
            "GET",
            "/api/auth/session",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-bootstrap-status",
            "write round: bootstrap status (required GET)",
            "GET",
            "/api/auth/bootstrap/status",
            auth="anonymous",
        ),
        snapshot.RequestSpec(
            "write-admin-user-scratch",
            "write round: admin get scratch user (required GET)",
            "GET",
            f"/api/admin/users/{scratch_profile_id}",
            auth="session:admin",
            user="admin",
        ),
        *(
            [
                snapshot.RequestSpec(
                    "write-admin-user-dora",
                    "write round: admin get dora user (required GET)",
                    "GET",
                    f"/api/admin/users/{dora_profile_id}",
                    auth="session:admin",
                    user="admin",
                )
            ]
            if isinstance(dora_profile_id, str)
            else []
        ),
        snapshot.RequestSpec(
            "write-nutrient-energy",
            "write round: known nutrient lookup (required GET)",
            "GET",
            "/api/nutrients/ENERGY_KCAL",
            auth="session:alex",
            user="alex",
        ),
        snapshot.RequestSpec(
            "write-nutrient-unknown",
            "write round: unknown nutrient lookup (404)",
            "GET",
            "/api/nutrients/PHASE6_UNKNOWN",
            auth="session:alex",
            user="alex",
            expected_status=404,
        ),
        snapshot.RequestSpec(
            "write-log-detail-mcp-deleted",
            "write round: MCP deleted log detail (404)",
            "GET",
            f"/api/logs/{mcp_deleted_log_id}",
            auth="session:alex",
            user="alex",
            expected_status=404,
        ),
        snapshot.RequestSpec(
            "write-mcp-product-deleted",
            "write round: MCP soft-deleted custom food detail (404)",
            "GET",
            f"/api/foods/{mcp_product_id}",
            auth="session:alex",
            user="alex",
            expected_status=404,
        ),
        snapshot.RequestSpec(
            "write-import-reject-detail",
            "write round: pending import with staging rejections",
            "GET",
            f"/api/imports/{reject_import_id}",
            auth="session:admin",
            user="admin",
        ),
        snapshot.RequestSpec(
            "write-import-reject-errors",
            "write round: staging rejection errors",
            "GET",
            f"/api/imports/{reject_import_id}/errors",
            auth="session:admin",
            user="admin",
        ),
    ]


def build_write_round_specs(
    refs: snapshot.SeedRefs,
    result: WriteRoundResult,
    *,
    today_utc: str,
) -> list[snapshot.RequestSpec]:
    specs = list(snapshot.build_request_specs(refs))
    specs.extend(build_write_round_extra_specs(result, today_utc=today_utc))
    ids = [spec.id for spec in specs]
    if len(ids) != len(set(ids)):
        duplicates = sorted({i for i in ids if ids.count(i) > 1})
        raise CheckFailure(f"duplicate write-round request ids: {duplicates}")
    return specs


def capture_write_round_snapshot(
    ctx: Phase6Context,
    base_url: str,
    refs: snapshot.SeedRefs,
    result: WriteRoundResult,
    *,
    today_utc: str,
    out_dir: Path,
    sqlite_db: Path | None,
    db_url: str | None,
    db_timestamp_values: Mapping[str, Mapping[str, Any]] | None = None,
) -> dict[str, Any]:
    if (sqlite_db is None) == (db_url is None):
        raise CheckFailure("write capture requires exactly one of sqlite_db or db_url")
    if db_timestamp_values is None and sqlite_db is not None:
        manifest = json.loads(ctx.manifest_path.read_text(encoding="utf-8"))
        column_types = {
            table: manifest["tables"][table]["column_types"] for table in APP_TABLES
        }
        db_timestamp_values = load_sqlite_timestamp_map(sqlite_db, column_types)
    if sqlite_db is not None:
        snapshot.preflight_barcode_local_sqlite(sqlite_db, refs.known_barcode())
    if db_url is not None:
        snapshot.preflight_barcode_local(db_url, refs.known_barcode())
    base = require_validation_backend(base_url)
    fixed_specs = snapshot.build_request_specs(refs)
    fixed_mask_map = {
        spec.id: list(spec.masks) for spec in fixed_specs if spec.masks
    }
    expected_side_effect_map = {
        request_id: list(masks)
        for request_id, masks in CAPTURE_SIDE_EFFECT_MASKS.items()
    }
    _require(
        fixed_mask_map == expected_side_effect_map,
        "fixed snapshot request mask_allowlist differs from CAPTURE_SIDE_EFFECT_MASKS: "
        f"{fixed_mask_map!r} != {expected_side_effect_map!r}",
    )
    specs = build_write_round_specs(refs, result, today_utc=today_utc)
    uuid_tokens = result.token_by_uuid
    value_replacements = result.secret_replacements
    context = snapshot.CaptureContext(refs=refs)
    cookies: dict[str, str] = {}
    output_files: dict[str, str] = {}
    index_requests: list[dict[str, Any]] = []
    audit_records: list[dict[str, Any]] = []

    def auth_headers(auth: str) -> dict[str, str]:
        if auth == "anonymous":
            return {}
        if auth.startswith("session:"):
            user = auth.split(":", 1)[1]
            if user not in cookies:
                cookies[user] = snapshot._login_cookie(base, refs, user)
            return {"Cookie": cookies[user]}
        if auth.startswith("api_key:"):
            user = auth.split(":", 1)[1]
            return {"Authorization": f"Bearer {refs.api_key(user)}"}
        if auth.startswith("mcp:"):
            user = auth.split(":", 1)[1]
            return {"Authorization": f"Bearer {refs.api_key(user)}"}
        raise CheckFailure(f"unknown auth mode: {auth!r}")

    for spec in specs:
        path = spec.path(context) if callable(spec.path) else spec.path
        body = spec.body(context) if callable(spec.body) else spec.body
        headers: dict[str, str] = {"Accept": "application/json"}
        headers.update(dict(spec.extra_headers))
        headers.update(auth_headers(spec.auth))
        if spec.auth.startswith("mcp:"):
            headers["Accept"] = "application/json, text/event-stream"
        status, _response_headers, raw = snapshot._http_request(
            f"{base}{path}", spec.method, headers, body
        )
        if status >= 500:
            raise CheckFailure(f"{spec.id}: server error {status}: {raw[:400]!r}")
        if status != spec.expected_status:
            raise CheckFailure(
                f"{spec.id}: expected status {spec.expected_status}, got {status}: {raw[:400]!r}"
            )
        parsed_body = snapshot._decode_json_body(spec.id, status, raw)
        snapshot._validate_mcp_response(spec, parsed_body)
        if spec.mcp_kind is not None:
            parsed_body = snapshot.parse_mcp_content_text(parsed_body)
        if spec.expect_empty_items:
            items = parsed_body.get("items") if isinstance(parsed_body, dict) else None
            if not isinstance(items, list) or items:
                raise CheckFailure(f"{spec.id}: zero-log day response must have empty items")
        if spec.expect_nonempty_items and not snapshot._body_has_nonempty_items(parsed_body):
            raise CheckFailure(f"{spec.id}: search response must have non-empty items")
        context.responses[spec.id] = parsed_body
        try:
            normalized, masks_used, audit = normalize_write_response_body(
                spec.id,
                parsed_body,
                uuid_tokens,
                value_replacements=value_replacements,
                result=result,
                golden_uuids=result.golden_uuids,
                db_timestamp_values=db_timestamp_values,
            )
        except snapshot.NormalizationError as exc:
            raise CheckFailure(f"{spec.id}: {exc}") from exc
        audit_records.append({"request_id": spec.id, **audit})
        output_files[f"{spec.id}.json"] = snapshot.serialize_pretty(
            {"body": normalized, "status": status}
        )
        logical_path = _replace_strings(path, uuid_tokens)
        logical_body = _replace_strings(body, {**uuid_tokens, **value_replacements})
        entry: dict[str, Any] = {
            "auth": spec.auth,
            "body": logical_body,
            "description": spec.description,
            "expected_status": spec.expected_status,
            "file": f"{spec.id}.json",
            "id": spec.id,
            "masks": masks_used,
            "method": spec.method,
            "path": logical_path,
            "status": status,
            "timestamp_formats": audit["timestamp_formats"],
            "user": spec.user,
        }
        if spec.mcp_kind is not None:
            entry["mcp_kind"] = spec.mcp_kind
            if isinstance(body, dict):
                entry["mcp_method"] = body.get("method")
                params = body.get("params")
                if isinstance(params, dict):
                    entry["mcp_tool"] = params.get("name")
        index_requests.append(entry)

    index_document = {
        "format_version": snapshot.SNAPSHOT_FORMAT_VERSION,
        "mask_allowlist": {
            entry["id"]: entry["masks"] for entry in index_requests if entry["masks"]
        },
        "requests": index_requests,
    }
    snapshot._write_snapshot_atomically(out_dir, output_files, index_document)
    return {
        "dir": out_dir,
        "index": index_document,
        "audit": audit_records,
        "specs": specs,
    }


def build_write_transcript(
    result: WriteRoundResult,
    refs: snapshot.SeedRefs,
    db_timestamp_values: Mapping[str, Mapping[str, Any]] | None = None,
) -> list[dict[str, Any]]:
    uuid_tokens = result.token_by_uuid
    value_replacements = result.secret_replacements
    transcript: list[dict[str, Any]] = []
    for step in result.steps:
        path = _replace_strings(step["path"], uuid_tokens)
        body = step["body"]
        timestamp_formats: dict[str, str] = {}
        if body is not None:
            request_id = step["name"]
            if step["method"] == "GET" and step["path"] == "/api/auth/api-keys":
                # Reuse the documented capture-side-effect mask for the
                # last_used_at heartbeat only; golden created_at stays raw.
                request_id = "alex-auth-api-keys"
            try:
                normalized, _masks, audit = normalize_write_response_body(
                    request_id,
                    body,
                    uuid_tokens,
                    value_replacements=value_replacements,
                    result=result,
                    response_step=step["name"],
                    db_timestamp_values=db_timestamp_values,
                )
                timestamp_formats = audit["timestamp_formats"]
            except snapshot.NormalizationError as exc:
                raise CheckFailure(
                    f"write transcript normalization failed for {step['name']}: {exc}"
                ) from exc
        else:
            normalized = None
        transcript.append(
            {
                "name": step["name"],
                "method": step["method"],
                "path": path,
                "status": step["status"],
                "expected_status": step["expected_status"],
                "body": normalized,
                "timestamp_formats": timestamp_formats,
            }
        )
    return transcript


def _compare_write_results(
    pg_result: WriteRoundResult,
    sqlite_result: WriteRoundResult,
    refs: snapshot.SeedRefs,
    *,
    pg_db_timestamp_values: Mapping[str, Mapping[str, Any]] | None = None,
    sqlite_db_timestamp_values: Mapping[str, Mapping[str, Any]] | None = None,
) -> None:
    # Structural side effects must agree; random minted tokens/timestamps may differ.
    for key in (
        "login_count",
        "mcp_last_used_bumped",
        "soft_deleted_product_token",
        "diary_prefs_alex_slots",
        "import_source_ids",
        "import_source",
        "api_key_expiry_days",
        "deleted_log_token",
        "deleted_meal_token",
        "created_log_main_token",
        "mcp_log_token",
        "active_api_key_token",
        "revoked_api_key_token",
        "read_active_api_key_token",
        "mcp_custom_product_token",
        "scratch_identity_token",
        "scratch_profile_token",
        "reject_import_token",
        "dora_profile_uuid",
        "goal_date",
    ):
        a = pg_result.side_effects.get(key)
        b = sqlite_result.side_effects.get(key)
        if a != b:
            raise CheckFailure(f"write-round side effect {key!r} differs: {a!r} vs {b!r}")
    _require(
        pg_result.side_effects["login_count"] == 4,
        "expected 4 write-round logins (alex, sam, admin, logout test)",
    )
    _require(pg_result.side_effects["mcp_last_used_bumped"] is True, "PG MCP last_used not bumped")
    _require(sqlite_result.side_effects["mcp_last_used_bumped"] is True, "SQLite MCP last_used not bumped")
    _require(
        pg_result.side_effects["diary_prefs_alex_slots"] == list(WRITE_DIARY_PREFS_ALEX),
        "PG diary prefs side effect mismatch",
    )
    transcript_pg = build_write_transcript(
        pg_result, refs, db_timestamp_values=pg_db_timestamp_values
    )
    transcript_sqlite = build_write_transcript(
        sqlite_result, refs, db_timestamp_values=sqlite_db_timestamp_values
    )
    diffs = snapshot.diff_json(transcript_pg, transcript_sqlite)
    if diffs:
        rendered = "\n".join(entry.render() for entry in diffs[:20])
        raise CheckFailure(f"write-round scripted transcript differs:\n{rendered}")


# ─── (b) Post-write DB parity comparator ─────────────────────────────────────


def _us_to_datetime(micros: int) -> datetime:
    if not isinstance(micros, int) or isinstance(micros, bool):
        raise CheckFailure(f"expected integer microsecond timestamp, got {micros!r}")
    try:
        return datetime(1970, 1, 1, tzinfo=timezone.utc) + timedelta(microseconds=micros)
    except (OverflowError, ValueError) as exc:
        raise CheckFailure(f"timestamp microseconds out of range: {micros!r}") from exc


def _sqlite_primary_key_columns(conn: sqlite3.Connection, table: str) -> tuple[str, ...]:
    rows = conn.execute(f"PRAGMA table_info({migrate.quote_ident(table)})").fetchall()
    pk = sorted(
        ((int(row["pk"]), str(row["name"])) for row in rows if int(row["pk"]) > 0),
        key=lambda item: item[0],
    )
    return tuple(name for _idx, name in pk)


def _scalar_type_key(kind: str, value: Any) -> str:
    encoded = canonical._encode_typed_value(kind, value)
    return json.dumps(encoded, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def _raw_pk_tuple(row: Mapping[str, Any], pk_cols: Sequence[str], types: Mapping[str, str]) -> tuple[str, ...]:
    out = []
    for col in pk_cols:
        kind = types[col]
        value = row[col]
        if value is None:
            out.append("<null>")
        elif kind == "uuid":
            out.append(canonical.canonical_uuid(value))
        elif kind == "timestamp":
            out.append(str(int(value)))
        elif kind == "float":
            out.append(float.hex(float(value)) if float(value) != 0.0 else float.hex(0.0))
        else:
            out.append(str(value))
    return tuple(out)


@dataclass
class EngineDbView:
    engine: str
    result: WriteRoundResult
    rows: dict[str, list[dict[str, Any]]]
    token_by_uuid: dict[str, str]
    natural_uuid_map: dict[str, str]
    session_keys: dict[str, str]  # raw session uuid -> logical key for new rows
    logical_keys: dict[str, dict[tuple[str, ...], str]]
    allowlist: set[tuple[str, str, str]]
    golden_allowlist_changes: dict[tuple[str, str, str], tuple[Any, Any]]
    creation_ordinals: dict[tuple[str, str], int]
    token_hint_map: dict[str, str]
    uuid_resolved: dict[str, str]
    errors: list[str]


def _find_base_golden_ids(base_rows: Mapping[str, list[dict[str, Any]]], types: Mapping[str, Any]) -> tuple[str, str]:
    identities = base_rows["identities"]
    profiles = base_rows["user_profiles"]
    alex_identity_id = None
    for row in identities:
        if row["username"] == "alex":
            alex_identity_id = canonical.canonical_uuid(row["id"])
            break
    _require(alex_identity_id is not None, "base golden missing alex identity")
    alex_profile_id = None
    for row in profiles:
        if canonical.canonical_uuid(row["identity_id"]) == alex_identity_id:
            alex_profile_id = canonical.canonical_uuid(row["id"])
            break
    _require(alex_profile_id is not None, "base golden missing alex profile")
    seed_key_id = None
    for row in base_rows["api_keys"]:
        if (
            canonical.canonical_uuid(row["identity_id"]) == alex_identity_id
            and row["name"] == "MCP validation"
            and row["scope"] == "read_write"
        ):
            seed_key_id = canonical.canonical_uuid(row["id"])
            break
    _require(seed_key_id is not None, "base golden missing alex seed API key")
    return alex_profile_id, seed_key_id


def _build_engine_view(
    *,
    engine: str,
    result: WriteRoundResult,
    base_rows: dict[str, list[dict[str, Any]]],
    base_rows_by_key: dict[str, dict[tuple[str, ...], dict[str, Any]]],
    base_pk_cols: dict[str, tuple[str, ...]],
    base_uuid_set: set[str],
    post_rows: dict[str, list[dict[str, Any]]],
    column_types: dict[str, dict[str, str]],
    manifest_tables: Mapping[str, Any],
    alex_profile_id: str,
    seed_key_id: str,
    extra_allowlist: Sequence[tuple[str, str, str]] = (),
) -> EngineDbView:
    token_by_uuid = dict(result.token_by_uuid)
    natural_map: dict[str, str] = {}
    errors: list[str] = []
    side = result.side_effects
    token_hint_map = dict(side.get("api_key_token_hints", {}))
    window_start = result.started_at - timedelta(seconds=10)
    window_end = result.finished_at + timedelta(seconds=10)

    def uuid_of(value: Any) -> str:
        return canonical.canonical_uuid(value)

    def is_new(table: str, row: dict[str, Any]) -> bool:
        key = _raw_pk_tuple(row, base_pk_cols[table], column_types[table])
        return key not in base_rows_by_key[table]

    # Natural maps: imported products -> (source, source_id).
    for row in post_rows["products"]:
        if not is_new("products", row):
            continue
        raw_id = uuid_of(row["id"])
        if raw_id in token_by_uuid or raw_id in base_uuid_set:
            continue
        source = row["source"]
        source_id = row["source_id"]
        if source == "USER" or not source_id:
            continue
        if source != side["import_source"] or source_id not in side["import_source_ids"]:
            errors.append(f"products: unexpected new product ({source}, {source_id})")
            continue
        natural_map[raw_id] = f"<product:import:{source}:{source_id}>"

    def resolve_existing(raw_uuid: str) -> str | None:
        if raw_uuid in token_by_uuid:
            return token_by_uuid[raw_uuid]
        if raw_uuid in natural_map:
            return natural_map[raw_uuid]
        if raw_uuid in base_uuid_set:
            return raw_uuid
        return None

    # Goal target ids by natural key (user_id, effective_from).
    for row in post_rows["goal_target_versions"]:
        if not is_new("goal_target_versions", row):
            continue
        raw_id = uuid_of(row["id"])
        if raw_id in token_by_uuid:
            continue
        user_raw = uuid_of(row["user_id"])
        user_token = resolve_existing(user_raw) or user_raw
        natural_map[raw_id] = f"<goal:{user_token}:{row['effective_from']}>"

    # New product servings rows: natural key parent product token + unit.
    for row in post_rows["product_servings"]:
        if not is_new("product_servings", row):
            continue
        raw_id = uuid_of(row["id"])
        product_raw = uuid_of(row["product_id"])
        product_token = resolve_existing(product_raw)
        if product_token is None:
            errors.append(f"product_servings: unmapped product_id {product_raw}")
            continue
        if product_raw in base_uuid_set:
            # Golden product servings are not expected to change in the round.
            continue
        natural_map[raw_id] = f"<product_serving:{product_token}:{row['unit']}>"

    # New meal components: natural key parent meal token + content ordering.
    new_components = [
        row
        for row in post_rows["meal_components"]
        if is_new("meal_components", row)
    ]
    component_entries: list[tuple[str, tuple[Any, ...], str]] = []
    for row in new_components:
        meal_raw = uuid_of(row["meal_id"])
        meal_token = resolve_existing(meal_raw)
        if meal_token is None:
            errors.append(f"meal_components: unmapped meal_id {meal_raw}")
            continue
        product_raw = row["component_product_id"]
        if product_raw is not None:
            product_uuid = uuid_of(product_raw)
            product_token = resolve_existing(product_uuid)
            if product_token is None:
                errors.append(f"meal_components: unmapped component_product_id {product_uuid}")
                continue
        else:
            product_token = "<null>"
        component_meal = row["component_meal_id"]
        component_meal_token = "<null>"
        if component_meal is not None:
            cm_uuid = uuid_of(component_meal)
            component_meal_token = resolve_existing(cm_uuid) or cm_uuid
        content = (
            f"{product_token}|{component_meal_token}|"
            f"{float.hex(float(row['quantity'] if float(row['quantity']) != 0 else 0.0))}|{row['unit']}"
        )
        component_entries.append((meal_token, (content,), uuid_of(row["id"])))
    grouped: dict[str, list[tuple[str, str]]] = defaultdict(list)
    for meal_token, content_tuple, raw_id in component_entries:
        grouped[meal_token].append((content_tuple[0], raw_id))
    for meal_token in sorted(grouped):
        items = sorted(grouped[meal_token])
        for index, (_content, raw_id) in enumerate(items):
            token = f"<meal_component:{meal_token}:{index:02d}:{_content}>"
            natural_map[raw_id] = token

    # New import error ids: natural key parent import token + row_number/content.
    new_errors = [row for row in post_rows["import_errors"] if is_new("import_errors", row)]
    error_entries: list[tuple[str, int | None, str, str, str]] = []
    for row in new_errors:
        raw_id = uuid_of(row["id"])
        import_raw = uuid_of(row["import_id"])
        import_token = resolve_existing(import_raw)
        if import_token is None:
            errors.append(f"import_errors: unmapped import_id {import_raw}")
            continue
        payload = row["raw_payload"]
        if payload is not None and not isinstance(payload, str):
            payload = json.dumps(payload, sort_keys=True, separators=(",", ":"))
        error_entries.append(
            (import_token, row["row_number"], str(row["error"]), str(payload), raw_id)
        )
    error_entries.sort(key=lambda item: (item[0], -1 if item[1] is None else item[1], item[2], item[3]))
    counts_per: dict[tuple[Any, ...], int] = defaultdict(int)
    for import_token, row_number, error_text, payload, raw_id in error_entries:
        base_key = (import_token, row_number, error_text, payload)
        ordinal = counts_per[base_key]
        counts_per[base_key] += 1
        natural_map[raw_id] = (
            f"<import_error:{import_token}:{'none' if row_number is None else row_number}:{ordinal}>"
        )

    # New sessions: natural row identity by golden identity_id + created_at order.
    new_sessions = [row for row in post_rows["sessions"] if is_new("sessions", row)]
    session_entries: list[tuple[str, int, str]] = []
    for row in new_sessions:
        identity_token = uuid_of(row["identity_id"])
        if identity_token not in base_uuid_set and identity_token not in token_by_uuid:
            errors.append(f"sessions: unmapped identity_id {identity_token}")
            continue
        session_entries.append((identity_token, int(row["created_at"]), uuid_of(row["id"])))
    session_entries.sort(key=lambda item: (item[0], item[1]))
    session_keys: dict[str, str] = {}
    session_created_steps: dict[str, str] = {}
    per_identity: dict[str, int] = defaultdict(int)
    for identity_token, _created, raw_id in session_entries:
        ordinal = per_identity[identity_token]
        per_identity[identity_token] += 1
        session_keys[raw_id] = f"session:{identity_token}:{ordinal}"
        login_steps = result.identity_login_steps.get(identity_token)
        if login_steps is None:
            raise CheckFailure(
                f"{engine} sessions: no login step provenance for identity {identity_token}"
            )
        if ordinal >= len(login_steps):
            raise CheckFailure(
                f"{engine} sessions: new session ordinal {ordinal} exceeds login steps "
                f"{login_steps!r} for identity {identity_token}"
            )
        session_created_steps[raw_id] = login_steps[ordinal]
    for identity_token, login_steps in result.identity_login_steps.items():
        actual = per_identity.get(identity_token, 0)
        if actual != len(login_steps):
            raise CheckFailure(
                f"{engine} sessions: expected {len(login_steps)} new session rows for "
                f"login steps {login_steps!r}, saw {actual}"
            )
    revoked_new_sessions = sum(
        1 for row in new_sessions if row.get("revoked_at") is not None
    )
    _require(
        revoked_new_sessions == len(result.session_revoked_steps),
        f"{engine} sessions: {revoked_new_sessions} new rows have revoked_at but "
        f"logout provenance lists {len(result.session_revoked_steps)} steps",
    )

    # Allowlist entries and token resolution helpers.
    allowlist: set[tuple[str, str, str]] = set()
    golden_changes: dict[tuple[str, str, str], tuple[Any, Any]] = {}
    creation_records: list[dict[str, Any]] = []
    creation_ordinals: dict[tuple[str, str], int] = {}
    logical_keys: dict[str, dict[tuple[str, ...], str]] = {
        table: {} for table in APP_TABLES
    }

    def resolved_uuid(
        table: str,
        row: dict[str, Any],
        column: str,
        value: Any,
        new_row: bool,
    ) -> str:
        raw = uuid_of(value)
        if table == "sessions" and column == "id" and new_row:
            return "<minted:sessions.id>"
        token = resolve_existing(raw)
        if token is not None:
            return token
        raise CheckFailure(
            f"{engine} {table}.{column}: unmapped UUID {raw} (new_row={new_row})"
        )

    # Helper to derive logical row key for new rows / golden rows.
    def logical_row_key(table: str, row: dict[str, Any]) -> str:
        new_row = is_new(table, row)
        if not new_row:
            return "|".join(
                _raw_pk_tuple(row, base_pk_cols[table], column_types[table])
            )
        if table == "sessions":
            return session_keys[uuid_of(row["id"])]
        if table in (
            "product_servings",
            "meal_components",
            "import_errors",
            "goal_target_versions",
            "products",
        ):
            return resolve_existing(uuid_of(row["id"])) or uuid_of(row["id"])
        pk_cols = base_pk_cols[table]
        if len(pk_cols) == 1 and column_types[table][pk_cols[0]] == "uuid":
            raw = uuid_of(row[pk_cols[0]])
            token = resolve_existing(raw)
            if token is None:
                raise CheckFailure(
                    f"{engine} {table}.{pk_cols[0]}: unmapped UUID {raw} "
                    "(new row id missing from response ledger/natural keys)"
                )
            return token
        parts = []
        for col in base_pk_cols[table]:
            value = row[col]
            kind = column_types[table][col]
            if kind == "uuid":
                raw = uuid_of(value)
                token = resolve_existing(raw)
                parts.append(token if token is not None else raw)
            else:
                parts.append(_scalar_type_key(kind, value))
        return json.dumps(parts, sort_keys=True, separators=(",", ":"))

    def can_mask_timestamp_col(table: str, column: str) -> bool:
        return column in MINTED_TIMESTAMP_COLUMNS

    def validate_window_timestamp(table: str, row: dict[str, Any], column: str, value: Any) -> None:
        dt = _us_to_datetime(int(value))
        if dt < window_start or dt > window_end:
            raise CheckFailure(
                f"{engine} {table}.{column}: minted timestamp {dt.isoformat()} outside "
                f"write-round window [{window_start.isoformat()}, {window_end.isoformat()}]"
            )

    import_commit_steps = sorted(
        {
            step
            for actions in result.uuid_actions.values()
            for step in actions.get("committed", [])
        }
    )
    if not import_commit_steps and "import-commit" in result.step_intervals:
        import_commit_steps = ["import-commit"]

    def actions_for_new_row(
        table: str, row: dict[str, Any], key: str
    ) -> dict[str, list[str]]:
        if table == "sessions":
            raw_session = uuid_of(row["id"])
            step = session_created_steps.get(raw_session)
            if step is None:
                raise CheckFailure(f"{engine} sessions: missing created step mapping")
            return {
                "created": [step],
                "updated": [step],
                "last_seen": [step],
            }
        if table in ("identities", "user_profiles", "api_keys", "meals", "food_logs", "imports"):
            raw = uuid_of(row["id"])
            actions = result.uuid_actions.get(raw)
            if actions is None:
                raise CheckFailure(
                    f"{engine} {table}: new row {key} has no provenance actions for {raw}"
                )
            return actions
        if table == "goal_target_versions":
            natural = result.natural_actions.get("goal")
            if not natural or "created" not in natural:
                raise CheckFailure(
                    f"{engine} goal_target_versions: missing goal provenance actions"
                )
            return {
                "created": list(natural["created"]),
                "updated": list(natural.get("updated") or natural["created"]),
            }
        if table == "products":
            raw = uuid_of(row["id"])
            actions = result.uuid_actions.get(raw)
            if actions is not None:
                return actions
            if raw in natural_map:
                if len(import_commit_steps) != 1:
                    raise CheckFailure(
                        f"{engine} products: ambiguous import commit step {import_commit_steps!r}"
                    )
                return {
                    "created": list(import_commit_steps),
                    "updated": list(import_commit_steps),
                }
            raise CheckFailure(f"{engine} products: new row {key} lacks provenance")
        if table in ("product_nutrients", "product_servings"):
            raw_product = uuid_of(row["product_id"])
            actions = result.uuid_actions.get(raw_product)
            if actions is None and raw_product in natural_map:
                if len(import_commit_steps) != 1:
                    raise CheckFailure(
                        f"{engine} {table}: ambiguous import commit step {import_commit_steps!r}"
                    )
                touch = import_commit_steps[0]
            else:
                if actions is None:
                    raise CheckFailure(
                        f"{engine} {table}: new child for unmapped product {raw_product}"
                    )
                touch_steps = actions.get("updated") or actions.get("created")
                if not touch_steps:
                    raise CheckFailure(
                        f"{engine} {table}: parent product has no created/updated steps"
                    )
                touch = touch_steps[-1]
            return {"created": [touch], "updated": [touch]}
        if table == "meal_components":
            raw_meal = uuid_of(row["meal_id"])
            actions = result.uuid_actions.get(raw_meal)
            if actions is None:
                raise CheckFailure(
                    f"{engine} meal_components: unmapped parent meal {raw_meal}"
                )
            touch_steps = actions.get("updated") or actions.get("created")
            if not touch_steps:
                raise CheckFailure(f"{engine} meal_components: parent meal has no steps")
            touch = touch_steps[-1]
            return {"created": [touch], "updated": [touch]}
        if table == "import_errors":
            raw_import = uuid_of(row["import_id"])
            hint_key = f"{raw_import}:{row['row_number']}"
            hint = result.row_step_hints.get(("import_errors", hint_key))
            if hint is not None:
                return {"created": [hint], "updated": [hint]}
            parent = result.uuid_actions.get(raw_import, {})
            step = (
                parent.get("committed")
                or parent.get("updated")
                or parent.get("created")
                or []
            )
            if not step:
                raise CheckFailure(
                    f"{engine} import_errors: no provenance for import {raw_import}"
                )
            return {"created": [step[-1]], "updated": [step[-1]]}
        return {}

    def validate_row_timestamps(table: str, row: dict[str, Any], key: str) -> None:
        kinds = column_types[table]
        actions = actions_for_new_row(table, row, key)
        values: dict[str, datetime] = {}
        for col, kind in kinds.items():
            if kind != "timestamp":
                continue
            raw = row[col]
            if raw is None:
                if col in ("created_at", "updated_at"):
                    raise CheckFailure(
                        f"{engine} {table}.{col}: required timestamp is null for new row {key}"
                    )
                if table == "sessions" and col == "revoked_at":
                    continue
                if col == "expires_at":
                    if table == "sessions":
                        raise CheckFailure(
                            f"{engine} sessions.expires_at: required timestamp is null"
                        )
                    continue
                action = _field_action(col)
                if actions.get(action):
                    raise CheckFailure(
                        f"{engine} {table}.{col}: null but provenance action occurred "
                        f"in {actions[action]!r} for {key}"
                    )
                continue
            if not isinstance(raw, int) or isinstance(raw, bool) or raw <= 0:
                raise CheckFailure(
                    f"{engine} {table}.{col}: invalid microsecond timestamp {raw!r}"
                )
            if col != "expires_at":
                validate_window_timestamp(table, row, col, raw)
            values[col] = _us_to_datetime(int(raw))
        if not values:
            return
        if not actions:
            raise CheckFailure(
                f"{engine} {table}: no timestamp provenance for new row {key} "
                f"(columns {sorted(values)})"
            )
        if (
            table in ("product_nutrients", "product_servings")
            and "updated_at" in values
            and "created_at" in values
            and int(row["updated_at"]) != int(row["created_at"])
        ):
            raise CheckFailure(
                f"{engine} {table}.updated_at: must equal created_at for newly created "
                f"child rows (got {row['updated_at']} vs {row['created_at']})"
            )
        context = f"{engine} {table}.{key}"
        for col, dt in values.items():
            if col == "expires_at":
                continue
            value_us = int(row[col])
            if col == "updated_at":
                steps = actions.get("updated") or actions.get("created")
                if not steps:
                    raise CheckFailure(f"{context}: no step for {col}")
                _require_within_step(result, steps[-1], value_us, f"{context}.{col}")
            elif col == "last_seen_at":
                steps = actions.get("last_seen") or actions.get("created")
                if not steps:
                    raise CheckFailure(f"{context}: no step for {col}")
                _require_within_step(result, steps[-1], value_us, f"{context}.{col}")
            elif col == "last_used_at":
                steps = actions.get("last_used") or []
                if not steps:
                    raise CheckFailure(
                        f"{context}: last_used_at set without a recorded key-use step"
                    )
                failures: list[str] = []
                for step in steps:
                    try:
                        _require_within_step(result, step, value_us, f"{context}.{col}")
                        break
                    except CheckFailure as exc:
                        failures.append(str(exc))
                else:
                    raise CheckFailure(
                        f"{context}: last_used_at outside latest eligible key-use "
                        "step intervals: " + " | ".join(failures)
                    )
            elif table == "sessions" and col == "revoked_at":
                continue
            else:
                action = _field_action(col)
                steps = actions.get(action)
                if not steps and action == "created":
                    steps = actions.get("created")
                if not steps:
                    raise CheckFailure(
                        f"{context}: no provenance step for {col} (actions={actions!r})"
                    )
                _require_within_step(result, steps[-1], value_us, f"{context}.{col}")
        created = values.get("created_at")
        if created is not None:
            for col in (
                "updated_at",
                "deleted_at",
                "committed_at",
                "failed_at",
                "revoked_at",
                "last_used_at",
                "last_seen_at",
            ):
                if col in values and values[col] < created:
                    raise CheckFailure(
                        f"{engine} {table}: {col} < created_at ({values[col]} < {created})"
                    )
        if table == "sessions":
            if "expires_at" not in values or created is None:
                raise CheckFailure(f"{engine} sessions: missing created_at/expires_at")
            delta_us = int(row["expires_at"]) - int(row["created_at"])
            if delta_us != SESSION_TTL_US:
                raise CheckFailure(
                    f"{engine} sessions: expires_at - created_at == {delta_us}us, "
                    f"expected exact {SESSION_TTL_SECONDS}s ({SESSION_TTL_US}us) TTL"
                )
            if values["expires_at"] <= created:
                raise CheckFailure(f"{engine} sessions: expires_at <= created_at")
            revoked_raw = row.get("revoked_at")
            if revoked_raw is not None:
                if not result.session_revoked_steps:
                    raise CheckFailure(
                        f"{engine} sessions: revoked_at set without a logout step"
                    )
                failures = []
                for step in result.session_revoked_steps:
                    try:
                        _require_within_step(
                            result,
                            step,
                            int(revoked_raw),
                            f"{engine} sessions.revoked_at {key}",
                        )
                        break
                    except CheckFailure as exc:
                        failures.append(str(exc))
                else:
                    raise CheckFailure(
                        f"{engine} sessions.revoked_at outside logout steps: "
                        + " | ".join(failures)
                    )
        if "created_at" in values and actions.get("created"):
            creation_records.append(
                {
                    "table": table,
                    "key": key,
                    "raw": uuid_of(row["id"]) if "id" in row and row.get("id") is not None else None,
                    "row": row,
                    "step": actions["created"][-1],
                    "value": int(row["created_at"]),
                }
            )
        if table == "api_keys":
            if key not in result.api_key_expiry_days:
                raise CheckFailure(
                    f"{engine} api_keys: no requested TTL recorded for {key}"
                )
            days = result.api_key_expiry_days[key]
            expires_raw = row.get("expires_at")
            created_raw = row.get("created_at")
            if not isinstance(created_raw, int):
                raise CheckFailure(f"{engine} api_keys: missing created_at for {key}")
            if days is None:
                if expires_raw is not None:
                    raise CheckFailure(
                        f"{engine} api_keys: default-TTL key {key} has expires_at "
                        f"{expires_raw!r}"
                    )
            else:
                if not isinstance(expires_raw, int):
                    raise CheckFailure(
                        f"{engine} api_keys: key {key} missing expires_at "
                        f"(requested {days} days)"
                    )
                delta_us = expires_raw - created_raw
                if delta_us != days * DAY_US:
                    raise CheckFailure(
                        f"{engine} api_keys: {key} TTL {delta_us}us != requested "
                        f"{days} days ({days * DAY_US}us)"
                    )
            if "expires_at" in values and created is not None and values["expires_at"] <= created:
                raise CheckFailure(f"{engine} api_keys: expires_at <= created_at")
            name = key.strip("<>")
            raw_token = side.get("api_key_tokens", {}).get(name)
            if not isinstance(raw_token, str) or not raw_token:
                raise CheckFailure(
                    f"{engine} api_keys: missing issued token for {name}"
                )
            if row["token_hint"] != raw_token[:18]:
                raise CheckFailure(
                    f"{engine} api_keys.token_hint for {key} does not match created token prefix"
                )
            expected_hash = hashlib.sha256(raw_token.encode("utf-8")).hexdigest()
            if row["token_hash"] != expected_hash:
                raise CheckFailure(
                    f"{engine} api_keys.token_hash for {key} does not match sha256(token)"
                )

    # Build allowlist entries for new rows and verify golden changes.
    for table in APP_TABLES:
        types = column_types[table]
        for row in post_rows[table]:
            new_row = is_new(table, row)
            golden_raw_key = _raw_pk_tuple(row, base_pk_cols[table], types)
            if new_row:
                if table == "diary_preference_meal_slots":
                    # Handled as expected delta; no minted columns.
                    key = logical_row_key(table, row)
                    logical_keys[table][golden_raw_key] = key
                    continue
                key = logical_row_key(table, row)
                logical_keys[table][golden_raw_key] = key
                if table == "api_keys":
                    hint = row["token_hint"]
                    name = key.strip("<>")
                    expected_hint = token_hint_map.get(name)
                    if expected_hint is None or hint != expected_hint:
                        raise CheckFailure(
                            f"{engine} api_keys.token_hint for {key}: expected response hint "
                            f"{expected_hint!r}, got {hint!r}"
                        )
                if table == "identities":
                    password_hash = row.get("password_hash")
                    if not isinstance(password_hash, str) or not password_hash.startswith("$argon2"):
                        raise CheckFailure(
                            f"{engine} identities.password_hash for {key} is not argon2"
                        )
                for col, value in row.items():
                    if value is None:
                        continue
                    if can_mask_timestamp_col(table, col) and types[col] == "timestamp":
                        allowlist.add((table, key, col))
                    elif col in MINTED_SECRET_COLUMNS.get(table, ()):
                        allowlist.add((table, key, col))
                if any(types[col] == "timestamp" for col in types):
                    validate_row_timestamps(table, row, key)
            else:
                logical_keys[table][golden_raw_key] = logical_row_key(table, row)
                # Expected round-caused golden row changes.
                if table == "diary_preferences" and golden_raw_key == (alex_profile_id,):
                    base_row = base_rows_by_key[table][golden_raw_key]
                    if row["updated_at"] == base_row["updated_at"]:
                        raise CheckFailure(
                            f"{engine} diary_preferences: alex updated_at did not change "
                            "after diary-prefs update"
                        )
                    validate_window_timestamp(table, row, "updated_at", row["updated_at"])
                    _require_within_step(
                        result,
                        "diary-prefs-update-alex",
                        int(row["updated_at"]),
                        f"{engine} diary_preferences.updated_at",
                    )
                    if int(row["updated_at"]) < int(row["created_at"]):
                        raise CheckFailure(
                            f"{engine} diary_preferences: updated_at < created_at"
                        )
                    golden_changes[(table, alex_profile_id, "updated_at")] = (
                        base_row["updated_at"],
                        row["updated_at"],
                    )
                    allowlist.add((table, alex_profile_id, "updated_at"))
                if table == "api_keys" and golden_raw_key == (seed_key_id,):
                    base_row = base_rows_by_key[table][golden_raw_key]
                    if row["last_used_at"] == base_row["last_used_at"]:
                        raise CheckFailure(
                            f"{engine} api_keys: seed key last_used_at did not change"
                        )
                    validate_window_timestamp(table, row, "last_used_at", row["last_used_at"])
                    seed_actions = result.uuid_actions.get(seed_key_id, {})
                    used_steps = seed_actions.get("last_used", [])
                    if not used_steps:
                        raise CheckFailure(
                            f"{engine} api_keys: seed key has no MCP last_used provenance"
                        )
                    failures: list[str] = []
                    for step in used_steps:
                        try:
                            _require_within_step(
                                result,
                                step,
                                int(row["last_used_at"]),
                                f"{engine} api_keys.last_used_at",
                            )
                            break
                        except CheckFailure as exc:
                            failures.append(str(exc))
                    else:
                        raise CheckFailure(
                            f"{engine} api_keys.last_used_at outside latest eligible "
                            "seed key step intervals: " + " | ".join(failures)
                        )
                    if int(row["last_used_at"]) < int(row["created_at"]):
                        raise CheckFailure(
                            f"{engine} api_keys: last_used_at < created_at"
                        )
                    golden_changes[(table, seed_key_id, "last_used_at")] = (
                        base_row["last_used_at"],
                        row["last_used_at"],
                    )
                    allowlist.add((table, seed_key_id, "last_used_at"))

        # Diary preference slots expected delta verification.
        if table == "diary_preference_meal_slots":
            expected_slots = set(side["diary_prefs_alex_slots"])
            post_alex = {
                row["meal_slot"]
                for row in post_rows[table]
                if canonical.canonical_uuid(row["user_id"]) == alex_profile_id
            }
            if post_alex != expected_slots:
                raise CheckFailure(
                    f"{engine} diary_preference_meal_slots alex slots {sorted(post_alex)!r} "
                    f"!= expected {sorted(expected_slots)!r}"
                )
            base_non_alex = {
                (_raw_pk_tuple(row, base_pk_cols[table], types))
                for row in base_rows[table]
                if canonical.canonical_uuid(row["user_id"]) != alex_profile_id
            }
            post_non_alex = {
                (_raw_pk_tuple(row, base_pk_cols[table], types))
                for row in post_rows[table]
                if canonical.canonical_uuid(row["user_id"]) != alex_profile_id
            }
            if base_non_alex != post_non_alex:
                raise CheckFailure(f"{engine} diary_preference_meal_slots non-alex slots changed")

        # Golden rows must be present and unchanged except allowlisted changes.
        post_by_raw_key = {
            _raw_pk_tuple(row, base_pk_cols[table], types): row
            for row in post_rows[table]
        }
        if table != "diary_preference_meal_slots":
            for raw_key, base_row in base_rows_by_key[table].items():
                if raw_key not in post_by_raw_key:
                    raise CheckFailure(
                        f"{engine} {table}: golden row missing at key {raw_key!r}"
                    )
                post_row = post_by_raw_key[raw_key]
                golden_key = logical_row_key(table, post_row)
                for col, kind in types.items():
                    if (table, golden_key, col) in golden_changes:
                        continue
                    if _scalar_type_key(kind, post_row[col]) != _scalar_type_key(kind, base_row[col]):
                        raise CheckFailure(
                            f"{engine} {table}: golden column changed at row {raw_key!r} "
                            f"column {col}: {base_row[col]!r} -> {post_row[col]!r}"
                        )

        # Golden checksum with allowlist restored equals manifest.
        restored_rows: list[dict[str, Any]] = []
        if table == "diary_preference_meal_slots":
            restored_rows = [dict(row) for row in base_rows[table]]
        else:
            for raw_key, base_row in base_rows_by_key[table].items():
                post_row = post_by_raw_key[raw_key]
                restored = dict(post_row)
                post_logical_key = logical_row_key(table, post_row)
                for (tbl, row_key, col) in golden_changes:
                    if tbl != table:
                        continue
                    if row_key == post_logical_key:
                        restored[col] = base_row[col]
                restored_rows.append(restored)
        restored_checksum = canonical.table_checksum(restored_rows, types)
        if restored_checksum != manifest_tables[table]["checksum"]:
            raise CheckFailure(
                f"{engine} {table}: golden checksum with allowlist {restored_checksum} "
                f"!= manifest {manifest_tables[table]['checksum']}"
            )
        if len(restored_rows) != manifest_tables[table]["row_count"]:
            raise CheckFailure(
                f"{engine} {table}: golden row count {len(restored_rows)} != manifest "
                f"{manifest_tables[table]['row_count']}"
            )

    def validate_intra_step_creation_order() -> None:
        groups: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
        for record in creation_records:
            groups[(record["step"], record["table"])].append(record)
        products_by_raw = {
            uuid_of(row["id"]): row for row in post_rows["products"]
        }
        nutrient_code_by_raw = {
            uuid_of(row["id"]): row["code"] for row in post_rows["nutrients"]
        }

        def parent_sort_key(
            row: dict[str, Any], table_name: str
        ) -> tuple[bytes, bytes]:
            parent_raw = uuid_of(row["product_id"])
            parent = products_by_raw.get(parent_raw)
            if parent is None:
                raise CheckFailure(
                    f"{engine} {table_name}: missing parent product {parent_raw} for intra-step order"
                )
            if parent["source"] != "USER" and parent.get("source_id"):
                return (
                    str(parent["source"]).encode("utf-8"),
                    str(parent["source_id"]).encode("utf-8"),
                )
            token = resolve_existing(parent_raw) or parent_raw
            return (b"\xffUSER", token.encode("utf-8"))

        for (step, table), records in sorted(groups.items()):
            context = f"{engine} {table} step {step!r}"
            seq = result.step_creation_order.get(step, [])
            by_raw = {r["raw"]: r for r in records if r.get("raw") is not None}
            mode = "nondecreasing"
            if table == "food_logs":
                expected = [by_raw[raw] for raw in seq if raw in by_raw]
                if len(records) > 1 and len(expected) != len(records):
                    raise CheckFailure(
                        f"{context}: missing response-order provenance for "
                        f"{len(records) - len(expected)} of {len(records)} logs"
                    )
                if not expected:
                    expected = records
                # Per-row Utc::now() has no distinct-microsecond guarantee;
                # non-decreasing still catches swaps of distinct timestamps.
                mode = "nondecreasing"
            elif table == "products":
                external = [
                    r
                    for r in records
                    if r["row"].get("source") != "USER" and r["row"].get("source_id")
                ]
                if len(external) == len(records) and len(records) > 1:
                    expected = sorted(
                        records,
                        key=lambda r: (
                            str(r["row"]["source"]).encode("utf-8"),
                            str(r["row"]["source_id"]).encode("utf-8"),
                        ),
                    )
                    # Per-row Utc::now() has no distinct-microsecond guarantee;
                    # non-decreasing still catches swaps of distinct timestamps.
                    mode = "nondecreasing"
                else:
                    expected = [by_raw[raw] for raw in seq if raw in by_raw]
                    if len(expected) != len(records):
                        expected = sorted(records, key=lambda r: str(r["key"]))
                    mode = "nondecreasing"
            elif table == "meal_components":
                expected = [by_raw[raw] for raw in seq if raw in by_raw]
                if len(records) > 1 and len(expected) != len(records):
                    raise CheckFailure(
                        f"{context}: missing component response-order provenance"
                    )
                if not expected:
                    expected = sorted(records, key=lambda r: str(r["key"]))
                mode = "strict"
            elif table == "product_nutrients":
                expected = sorted(
                    records,
                    key=lambda r: (
                        parent_sort_key(r["row"], table),
                        str(
                            nutrient_code_by_raw[
                                uuid_of(r["row"]["nutrient_id"])
                            ]
                        ).encode("utf-8"),
                    ),
                )
                mode = "equal"
            elif table == "product_servings":
                expected = sorted(
                    records,
                    key=lambda r: (
                        parent_sort_key(r["row"], table),
                        str(r["row"]["unit"]).encode("utf-8"),
                        int(r["row"]["position"]),
                    ),
                )
                mode = "equal"
            elif table == "import_errors":
                by_import: dict[str, list[dict[str, Any]]] = defaultdict(list)
                for rec in records:
                    by_import[
                        canonical.canonical_uuid(rec["row"]["import_id"])
                    ].append(rec)
                expected = []
                for import_raw, import_records in sorted(by_import.items()):
                    order_list = result.import_error_order.get((import_raw, step))
                    if order_list is None:
                        raise CheckFailure(
                            f"{context}: missing input/commit insertion order "
                            f"provenance for import {import_raw}"
                        )
                    remaining = list(import_records)
                    for row_number in order_list:
                        for rec in list(remaining):
                            if rec["row"].get("row_number") == row_number:
                                expected.append(rec)
                                remaining.remove(rec)
                                break
                    if remaining:
                        raise CheckFailure(
                            f"{context}: import_error_order does not cover rows "
                            f"{[r['row'].get('row_number') for r in remaining]!r}"
                        )
                mode = "strict"
            else:
                expected = [by_raw[raw] for raw in seq if raw in by_raw]
                if len(expected) != len(records):
                    expected = sorted(records, key=lambda r: str(r["key"]))
                mode = "nondecreasing"
            values = [int(r["value"]) for r in expected]
            if mode == "strict":
                for idx in range(1, len(values)):
                    if values[idx] <= values[idx - 1]:
                        raise CheckFailure(
                            f"{context}: created_at must be strictly increasing in "
                            f"expected intra-step creation order (row {idx}: "
                            f"{values[idx - 1]} -> {values[idx]})"
                        )
            elif mode == "equal":
                if len(set(values)) != 1:
                    raise CheckFailure(
                        f"{context}: backend stamps one instant for these child rows; "
                        f"created_at values must be equal, got {sorted(set(values))!r}"
                    )
            else:
                for idx in range(1, len(values)):
                    if values[idx] < values[idx - 1]:
                        raise CheckFailure(
                            f"{context}: created_at must be nondecreasing in expected "
                            f"intra-step creation order (row {idx})"
                        )
            for ordinal, record in enumerate(expected):
                creation_ordinals[(table, record["key"])] = ordinal

    validate_intra_step_creation_order()

    # Explicitly supplied entries must be allowable minted columns and then go
    # through the same matched/minimal validation as entries built above.
    for entry in extra_allowlist:
        if not isinstance(entry, tuple) or len(entry) != 3:
            raise CheckFailure(f"{engine}: malformed extra allowlist entry {entry!r}")
        table, key, col = entry
        if table not in APP_TABLES or col not in column_types[table]:
            raise CheckFailure(
                f"{engine}: extra/unmatched allowlist entry {entry!r} names unknown table/column"
            )
        allowable = (
            col in MINTED_TIMESTAMP_COLUMNS and column_types[table][col] == "timestamp"
        ) or col in MINTED_SECRET_COLUMNS.get(table, ())
        if not allowable:
            raise CheckFailure(
                f"{engine}: extra/unmatched allowlist entry {entry!r} is not an "
                "allowlisted minted timestamp/secret column"
            )
        allowlist.add(entry)
    # Validate allowlist entries are matched/minimal (every entry corresponds
    # to a real new row/non-null minted column in this engine).
    for table, key, col in sorted(allowlist):
        if table in ("diary_preferences", "api_keys") and key in (alex_profile_id, seed_key_id):
            if (table, key, col) not in golden_changes:
                raise CheckFailure(
                    f"{engine}: unmatched/stale golden allowlist entry {(table, key, col)!r}"
                )
            continue
        matched = any(
            is_new(table, row)
            and logical_row_key(table, row) == key
            and row.get(col) is not None
            for row in post_rows[table]
        )
        if not matched:
            raise CheckFailure(
                f"{engine}: unmatched/stale allowlist entry {(table, key, col)!r}"
            )
    return EngineDbView(
        engine=engine,
        result=result,
        rows=post_rows,
        token_by_uuid=token_by_uuid,
        natural_uuid_map=natural_map,
        session_keys=session_keys,
        logical_keys=logical_keys,
        allowlist=allowlist,
        golden_allowlist_changes=golden_changes,
        creation_ordinals=creation_ordinals,
        token_hint_map=token_hint_map,
        uuid_resolved={**{u: t for u, t in token_by_uuid.items()}, **natural_map},
        errors=errors,
    )


def _canonical_postwrite_rows(
    view: EngineDbView,
    base_rows_by_key: dict[str, dict[tuple[str, ...], dict[str, Any]]],
    base_pk_cols: dict[str, tuple[str, ...]],
    column_types: dict[str, dict[str, str]],
    base_uuid_set: set[str],
    alex_profile_id: str,
    seed_key_id: str,
) -> tuple[dict[str, list[dict[str, Any]]], dict[str, list[str]]]:
    canonical_rows: dict[str, list[dict[str, Any]]] = {}
    unmapped_columns: dict[str, list[str]] = {}
    token_by_uuid = view.token_by_uuid
    natural_map = view.natural_uuid_map
    side_hints = view.token_hint_map

    def resolve_uuid_value(table: str, col: str, value: Any, new_row: bool) -> str:
        raw = canonical.canonical_uuid(value)
        if table == "sessions" and col == "id" and new_row:
            return "<minted:sessions.id>"
        if new_row and col in MINTED_SECRET_COLUMNS.get(table, ()):
            return f"<minted:{col}>"
        if raw in token_by_uuid:
            return token_by_uuid[raw]
        if raw in natural_map:
            return natural_map[raw]
        if raw in base_uuid_set:
            return raw
        raise CheckFailure(
            f"{view.engine} {table}.{col}: unmapped UUID {raw} (remove a ledger "
            "entry mutation or engine bug)"
        )

    for table in APP_TABLES:
        types = column_types[table]
        rows_out: list[dict[str, Any]] = []
        for row in view.rows[table]:
            raw_key = _raw_pk_tuple(row, base_pk_cols[table], types)
            new_row = raw_key not in base_rows_by_key[table]
            if table == "diary_preference_meal_slots" and new_row:
                # A new slot row for an existing golden user is still an
                # expected round-caused delta; no minted columns.
                pass
            logical_key = view.logical_keys[table].get(raw_key)
            if logical_key is None:
                logical_key = _raw_pk_tuple(row, base_pk_cols[table], types)
            doc: dict[str, Any] = {}
            for col, kind in types.items():
                value = row[col]
                if value is None:
                    doc[col] = None
                    continue
                if kind == "uuid":
                    doc[col] = resolve_uuid_value(table, col, value, new_row)
                elif kind == "timestamp":
                    if new_row and (table, logical_key, col) in view.allowlist:
                        doc[col] = f"<minted:{col}>"
                    elif (table, logical_key, col) in view.golden_allowlist_changes:
                        doc[col] = f"<golden-changed:{col}>"
                    else:
                        doc[col] = canonical.canonical_timestamp(_us_to_datetime(int(value)))
                elif kind == "text":
                    if table == "api_keys" and col == "token_hint" and new_row:
                        logical_name = logical_key.strip("<>")
                        doc[col] = f"<token_hint:{logical_name}>"
                    elif new_row and col in MINTED_SECRET_COLUMNS.get(table, ()):
                        doc[col] = f"<minted:{col}>"
                    else:
                        doc[col] = value
                elif kind == "json":
                    if isinstance(value, str):
                        try:
                            doc[col] = json.loads(value)
                        except json.JSONDecodeError as exc:
                            raise CheckFailure(f"{view.engine} {table}.{col}: bad JSON: {exc}") from exc
                    else:
                        doc[col] = value
                else:
                    doc[col] = value
            if new_row and table in ("food_logs", "products", "product_nutrients", "product_servings", "meal_components", "import_errors"):
                doc["__creation_ordinal"] = view.creation_ordinals.get(
                    (table, logical_key), 0
                )
            rows_out.append(doc)
        canonical_rows[table] = rows_out
    return canonical_rows, unmapped_columns


def compare_postwrite_databases(
    *,
    base_db: Path,
    pg_sqlite: Path,
    sqlite_sqlite: Path,
    pg_result: WriteRoundResult,
    sqlite_result: WriteRoundResult,
    manifest: Mapping[str, Any],
    extra_allowlist: Sequence[tuple[str, str, str]] = (),
) -> dict[str, Any]:
    """Compare post-write PG/SQLite logical documents with minimal allowlist."""
    manifest_tables = manifest["tables"]
    column_types: dict[str, dict[str, str]] = {
        table: manifest_tables[table]["column_types"] for table in APP_TABLES
    }
    base_conn = open_sqlite_readonly(base_db)
    pg_conn = open_sqlite_readonly(pg_sqlite)
    sqlite_conn = open_sqlite_readonly(sqlite_sqlite)
    try:
        base_rows: dict[str, list[dict[str, Any]]] = {}
        post_pg_rows: dict[str, list[dict[str, Any]]] = {}
        post_sqlite_rows: dict[str, list[dict[str, Any]]] = {}
        base_pk_cols: dict[str, tuple[str, ...]] = {}
        for table in APP_TABLES:
            base_pk_cols[table] = _sqlite_primary_key_columns(base_conn, table)
            base_rows[table] = [
                dict(row)
                for row in base_conn.execute(
                    f"SELECT * FROM {migrate.quote_ident(table)}"
                ).fetchall()
            ]
            post_pg_rows[table] = [
                dict(row)
                for row in pg_conn.execute(
                    f"SELECT * FROM {migrate.quote_ident(table)}"
                ).fetchall()
            ]
            post_sqlite_rows[table] = [
                dict(row)
                for row in sqlite_conn.execute(
                    f"SELECT * FROM {migrate.quote_ident(table)}"
                ).fetchall()
            ]
    finally:
        base_conn.close()
        pg_conn.close()
        sqlite_conn.close()

    base_rows_by_key: dict[str, dict[tuple[str, ...], dict[str, Any]]] = {}
    base_uuid_set: set[str] = set()
    for table in APP_TABLES:
        types = column_types[table]
        mapping: dict[tuple[str, ...], dict[str, Any]] = {}
        for row in base_rows[table]:
            key = _raw_pk_tuple(row, base_pk_cols[table], types)
            if key in mapping:
                raise CheckFailure(f"base golden duplicate row key {table} {key!r}")
            mapping[key] = row
            for col, kind in types.items():
                if kind == "uuid" and row[col] is not None:
                    base_uuid_set.add(canonical.canonical_uuid(row[col]))
        base_rows_by_key[table] = mapping
        base_checksum = canonical.table_checksum(base_rows[table], types)
        if base_checksum != manifest_tables[table]["checksum"]:
            raise CheckFailure(
                f"golden base {table} checksum {base_checksum} != manifest "
                f"{manifest_tables[table]['checksum']}"
            )
        if len(base_rows[table]) != manifest_tables[table]["row_count"]:
            raise CheckFailure(f"golden base {table} row count != manifest")

    alex_profile_id, seed_key_id = _find_base_golden_ids(base_rows, column_types)

    # Counts must match before deeper canonicalization (delete/add row fails).
    for table in APP_TABLES:
        pg_count = len(post_pg_rows[table])
        sqlite_count = len(post_sqlite_rows[table])
        if pg_count != sqlite_count:
            raise CheckFailure(
                f"{table}: row count mismatch postwrite PG={pg_count} SQLite={sqlite_count}"
            )

    pg_view = _build_engine_view(
        engine="pg",
        result=pg_result,
        base_rows=base_rows,
        base_rows_by_key=base_rows_by_key,
        base_pk_cols=base_pk_cols,
        base_uuid_set=base_uuid_set,
        post_rows=post_pg_rows,
        column_types=column_types,
        manifest_tables=manifest_tables,
        alex_profile_id=alex_profile_id,
        seed_key_id=seed_key_id,
        extra_allowlist=extra_allowlist,
    )
    sqlite_view = _build_engine_view(
        engine="sqlite",
        result=sqlite_result,
        base_rows=base_rows,
        base_rows_by_key=base_rows_by_key,
        base_pk_cols=base_pk_cols,
        base_uuid_set=base_uuid_set,
        post_rows=post_sqlite_rows,
        column_types=column_types,
        manifest_tables=manifest_tables,
        alex_profile_id=alex_profile_id,
        seed_key_id=seed_key_id,
        extra_allowlist=extra_allowlist,
    )
    if pg_view.errors:
        raise CheckFailure(f"PG write-round mapping errors: {pg_view.errors!r}")
    if sqlite_view.errors:
        raise CheckFailure(f"SQLite write-round mapping errors: {sqlite_view.errors!r}")
    if pg_view.allowlist != sqlite_view.allowlist:
        raise CheckFailure(
            "engine allowlists differ: "
            f"pg-only={sorted(pg_view.allowlist - sqlite_view.allowlist)!r} "
            f"sqlite-only={sorted(sqlite_view.allowlist - pg_view.allowlist)!r}"
        )
    if set(pg_view.golden_allowlist_changes) != set(sqlite_view.golden_allowlist_changes):
        raise CheckFailure(
            "golden allowlist change keys differ between engines: "
            f"pg={sorted(pg_view.golden_allowlist_changes)} "
            f"sqlite={sorted(sqlite_view.golden_allowlist_changes)}"
        )

    pg_canonical, _ = _canonical_postwrite_rows(
        pg_view,
        base_rows_by_key,
        base_pk_cols,
        column_types,
        base_uuid_set,
        alex_profile_id,
        seed_key_id,
    )
    sqlite_canonical, _ = _canonical_postwrite_rows(
        sqlite_view,
        base_rows_by_key,
        base_pk_cols,
        column_types,
        base_uuid_set,
        alex_profile_id,
        seed_key_id,
    )
    table_report: dict[str, Any] = {}
    for table in APP_TABLES:
        pg_rows = pg_canonical[table]
        sqlite_rows = sqlite_canonical[table]
        if len(pg_rows) != len(sqlite_rows):
            raise CheckFailure(
                f"{table}: canonical row count mismatch pg={len(pg_rows)} sqlite={len(sqlite_rows)}"
            )
        pg_checksum = canonical.table_checksum(pg_rows)
        sqlite_checksum = canonical.table_checksum(sqlite_rows)
        if pg_checksum != sqlite_checksum:
            pg_encoded = sorted(canonical.canonical_row(row) for row in pg_rows)
            sqlite_encoded = sorted(canonical.canonical_row(row) for row in sqlite_rows)
            differing = [
                i
                for i, (a, b) in enumerate(zip(pg_encoded, sqlite_encoded))
                if a != b
            ]
            detail = ""
            if differing:
                index = differing[0]
                pg_doc = json.loads(pg_encoded[index])
                sqlite_doc = json.loads(sqlite_encoded[index])
                fields_pg = {entry[0]: entry[1] for entry in pg_doc[1]}
                fields_sq = {entry[0]: entry[1] for entry in sqlite_doc[1]}
                changed = sorted(
                    key
                    for key in set(fields_pg) | set(fields_sq)
                    if fields_pg.get(key) != fields_sq.get(key)
                )
                detail = f" differing columns={changed}"
            raise CheckFailure(
                f"{table}: canonical typed checksum mismatch "
                f"pg={pg_checksum} sqlite={sqlite_checksum}{detail}"
            )
        table_report[table] = {
            "row_count": len(pg_rows),
            "pg_checksum": pg_checksum,
            "sqlite_checksum": sqlite_checksum,
            "manifest_golden_checksum": manifest_tables[table]["checksum"],
            "golden_checksum_with_allowlist_matches_manifest": True,
        }

    allowlist_report = [
        {"table": table, "row": key, "column": col, "reason": _allowlist_reason(table, key, col)}
        for table, key, col in sorted(pg_view.allowlist)
    ]
    return {
        "tables": table_report,
        "allowlist": allowlist_report,
        "allowlist_count": len(allowlist_report),
        "golden_changes": [
            {
                "table": table,
                "row": key,
                "column": col,
                "golden_value": old,
                "pg_postwrite_value": new,
                "sqlite_postwrite_value": sqlite_view.golden_allowlist_changes[(table, key, col)][1],
            }
            for (table, key, col), (old, new) in sorted(pg_view.golden_allowlist_changes.items())
        ],
        "all_counts_equal": True,
        "all_checksums_equal": True,
        "golden_manifest_verified": True,
    }


def _allowlist_reason(table: str, key: str, col: str) -> str:
    if (
        table == "diary_preferences"
        and col == "updated_at"
        and not key.startswith("<")
    ):
        return "round-caused golden-row change: alex diary preferences PUT"
    if (
        table == "api_keys"
        and col == "last_used_at"
        and not key.startswith("<")
    ):
        return "round-caused golden-row change: MCP bumps seed alex key last_used_at"
    if col in MINTED_TIMESTAMP_COLUMNS:
        return "engine-minted timestamp on a row created in the write round"
    if col in MINTED_SECRET_COLUMNS.get(table, ()):
        return "engine-minted secret/id on a row created in the write round"
    return "unexpected allowlist column"


# ─── (b) Write-round workflow and checks ─────────────────────────────────────


def prepare_write_round(ctx: Phase6Context) -> dict[str, Any]:
    if "write_workflow" in ctx.cache:
        return ctx.cache["write_workflow"]
    pg_binary, sqlite_binary = build_backend_binaries(ctx)
    base_db, base_report = prepare_golden_base_db(ctx, name="write-base.db")
    refs = snapshot.SeedRefs.from_file(ctx.seed_refs_path)
    manifest = json.loads(ctx.manifest_path.read_text(encoding="utf-8"))
    column_types = {
        table: manifest["tables"][table]["column_types"] for table in APP_TABLES
    }
    golden_uuids = load_sqlite_uuid_set(base_db, column_types)
    write_sqlite = copy_pristine_sqlite(base_db, ctx.temp_root / "write-sqlite.db")
    today_utc = _utc_today()
    _require(_utc_today() == today_utc, "UTC date rollover before write round")
    pg_log = ctx.temp_root / "logs" / "write-pg.log"
    sqlite_log = ctx.temp_root / "logs" / "write-sqlite.log"
    pg_backend = Phase6Backend(pg_binary, ctx.validation_url, ctx.pg_backend_url, log_path=pg_log)
    sqlite_backend = Phase6Backend(
        sqlite_binary, sqlite_url(write_sqlite), ctx.sqlite_backend_url, log_path=sqlite_log
    )
    primary_exc: BaseException | None = None
    try:
        pg_backend.start()
        sqlite_backend.start()
        pg_result = run_write_round(
            ctx,
            ctx.pg_backend_url,
            refs,
            engine="pg",
            today_utc=today_utc,
            golden_uuids=golden_uuids,
        )
        _require(
            _utc_today() == today_utc,
            "UTC date rolled over after PG write round; no silent retry",
        )
        sqlite_result = run_write_round(
            ctx,
            ctx.sqlite_backend_url,
            refs,
            engine="sqlite",
            today_utc=today_utc,
            golden_uuids=golden_uuids,
        )
        _require(
            _utc_today() == today_utc,
            "UTC date rolled over after SQLite write round; no silent retry",
        )
    except BaseException as exc:
        primary_exc = exc
        raise
    finally:
        stop_errors = stop_backends(pg_backend, sqlite_backend)
        if primary_exc is None and stop_errors:
            raise stop_errors[0]

    # Backends are stopped: checkpoint/copy SQLite, migrate PG read-only.
    postwrite_sqlite = checkpoint_and_copy_sqlite(
        write_sqlite, ctx.temp_root / "postwrite-sqlite.db"
    )
    postwrite_pg_sqlite = ctx.temp_root / "postwrite-pg.sqlite"
    postwrite_migrate_report = migrate_validation_to(
        ctx, postwrite_pg_sqlite, with_manifest=False
    )
    _require(
        postwrite_migrate_report["clean"] is True
        and postwrite_migrate_report["failures"] == [],
        "post-write PG->SQLite migration report not clean",
    )
    pg_db_timestamps = load_sqlite_timestamp_map(postwrite_pg_sqlite, column_types)
    sqlite_db_timestamps = load_sqlite_timestamp_map(postwrite_sqlite, column_types)
    _compare_write_results(
        pg_result,
        sqlite_result,
        refs,
        pg_db_timestamp_values=pg_db_timestamps,
        sqlite_db_timestamp_values=sqlite_db_timestamps,
    )
    db_parity = compare_postwrite_databases(
        base_db=base_db,
        pg_sqlite=postwrite_pg_sqlite,
        sqlite_sqlite=postwrite_sqlite,
        pg_result=pg_result,
        sqlite_result=sqlite_result,
        manifest=manifest,
    )

    # Restart both backends on the post-write DBs and capture snapshots with
    # the ledger-based normalizer.
    pg_capture_dir = ctx.temp_root / "write-capture-pg"
    sqlite_capture_dir = ctx.temp_root / "write-capture-sqlite"
    pg_backend2 = Phase6Backend(pg_binary, ctx.validation_url, ctx.pg_backend_url, log_path=pg_log)
    sqlite_backend2 = Phase6Backend(
        sqlite_binary, sqlite_url(write_sqlite), ctx.sqlite_backend_url, log_path=sqlite_log
    )
    primary_exc2: BaseException | None = None
    try:
        pg_backend2.start()
        sqlite_backend2.start()
        pg_capture = capture_write_round_snapshot(
            ctx,
            ctx.pg_backend_url,
            refs,
            pg_result,
            today_utc=today_utc,
            out_dir=pg_capture_dir,
            sqlite_db=None,
            db_url=ctx.validation_url,
            db_timestamp_values=pg_db_timestamps,
        )
        sqlite_capture = capture_write_round_snapshot(
            ctx,
            ctx.sqlite_backend_url,
            refs,
            sqlite_result,
            today_utc=today_utc,
            out_dir=sqlite_capture_dir,
            sqlite_db=write_sqlite,
            db_url=None,
            db_timestamp_values=sqlite_db_timestamps,
        )
    except BaseException as exc:
        primary_exc2 = exc
        raise
    finally:
        stop_errors2 = stop_backends(pg_backend2, sqlite_backend2)
        if primary_exc2 is None and stop_errors2:
            raise stop_errors2[0]

    workflow = {
        "base_db": base_db,
        "base_report": base_report,
        "write_sqlite": write_sqlite,
        "postwrite_sqlite": postwrite_sqlite,
        "postwrite_pg_sqlite": postwrite_pg_sqlite,
        "postwrite_migrate_report": postwrite_migrate_report,
        "refs": refs,
        "today_utc": today_utc,
        "pg_result": pg_result,
        "sqlite_result": sqlite_result,
        "db_parity": db_parity,
        "pg_capture": pg_capture,
        "sqlite_capture": sqlite_capture,
        "pg_capture_dir": pg_capture_dir,
        "sqlite_capture_dir": sqlite_capture_dir,
    }
    ctx.cache["write_workflow"] = workflow
    return workflow


def check_write_round_db_parity(ctx: Phase6Context) -> str:
    workflow = prepare_write_round(ctx)
    parity = workflow["db_parity"]
    counts = ", ".join(
        f"{table}={parity['tables'][table]['row_count']}"
        for table in APP_TABLES
    )
    return (
        f"24 tables equal after ledger/natural-key remap; golden manifest verified; "
        f"allowlist={parity['allowlist_count']} entries; counts: {counts}"
    )


def _audit_write_capture(
    capture: Mapping[str, Any],
    expected_specs: Sequence[snapshot.RequestSpec],
    result: WriteRoundResult,
) -> dict[str, Any]:
    index = capture["index"]
    requests = index["requests"]
    spec_ids = [spec.id for spec in expected_specs]
    _require(
        [entry["id"] for entry in requests] == spec_ids,
        "write capture request ids/order differ from expected fixed+write list",
    )
    entries = {entry["id"]: entry for entry in requests}
    mask_allowlist = index.get("mask_allowlist", {})
    for spec in expected_specs:
        entry = entries[spec.id]
        _require(entry["status"] == spec.expected_status, f"{spec.id}: status != expected")
        _require(entry["status"] < 500, f"{spec.id}: 5xx response")
    ledger_uuid_set = result.ledger_uuid_set()
    golden = set(result.golden_uuids)
    ledger_requests = 0
    side_effect_requests = 0
    side_effect_ids: set[str] = set()
    expected_mask_map: dict[str, list[str]] = {}
    for audit in capture["audit"]:
        request_id = audit["request_id"]
        masks = set(audit["masks"])
        ledger_masks = set(audit["ledger_masks"])
        natural_masks = set(audit["natural_key_masks"])
        secret_masks = set(audit.get("secret_masks", ()))
        side_effect_masks = set(audit["side_effect_masks"])
        _require(
            masks == ledger_masks | natural_masks | secret_masks | side_effect_masks,
            f"{request_id}: mask audit layers do not partition used masks: {audit!r}",
        )
        _require(
            set(audit["ledger_backed"]) == ledger_masks,
            f"{request_id}: ledger_backed != ledger_masks",
        )
        _require(
            set(audit["natural_key_backed"]) == natural_masks,
            f"{request_id}: natural_key_backed != natural_key_masks",
        )
        _require(
            set(audit["side_effect"]) == side_effect_masks,
            f"{request_id}: side_effect != side_effect_masks",
        )
        sources = audit.get("ledger_mask_sources", {})
        _require(
            set(sources) == ledger_masks,
            f"{request_id}: ledger mask sources do not match ledger masks",
        )
        for pointer, source_id in sources.items():
            normalized = canonical.canonical_uuid(source_id)
            _require(
                normalized not in golden,
                f"{request_id}{pointer}: ledger mask source is a golden UUID: {normalized}",
            )
            _require(
                normalized in ledger_uuid_set,
                f"{request_id}{pointer}: ledger mask source {normalized} is not ledger-minted",
            )
        validated = set(audit.get("validated_timestamps", []))
        _require(
            ledger_masks <= validated and natural_masks <= validated,
            f"{request_id}: timestamp masks missing pre-mask validation: "
            f"masks={sorted(masks)!r} validated={sorted(validated)!r}",
        )
        expected_side_effect = list(CAPTURE_SIDE_EFFECT_MASKS.get(request_id, ()))
        _require(
            list(audit["side_effect_masks"]) == expected_side_effect,
            f"{request_id}: side-effect mask list {audit['side_effect_masks']!r} "
            f"!= {expected_side_effect!r}",
        )
        if expected_side_effect:
            side_effect_ids.add(request_id)
            side_effect_requests += 1
            _require(
                set(audit["side_effect"]) == set(expected_side_effect),
                f"{request_id}: documented side-effect masks not all applied",
            )
        if ledger_masks:
            ledger_requests += 1
        if audit["masks"]:
            expected_mask_map[request_id] = list(audit["masks"])
    _require(
        side_effect_ids == set(CAPTURE_SIDE_EFFECT_MASKS),
        "capture side-effect mask request ids must equal CAPTURE_SIDE_EFFECT_MASKS: "
        f"{sorted(side_effect_ids)!r} != {sorted(CAPTURE_SIDE_EFFECT_MASKS)!r}",
    )
    _require(
        mask_allowlist == expected_mask_map,
        "index mask_allowlist differs from audited minimal mask map",
    )
    fixed_mask_map = {
        spec.id: list(spec.masks) for spec in expected_specs if spec.masks
    }
    # Extra write-round specs must never introduce new fixed masks; only the
    # documented fixed-request side-effect masks may be non-ledger masks.
    for spec in expected_specs:
        if spec.masks:
            _require(
                spec.id in CAPTURE_SIDE_EFFECT_MASKS
                and list(spec.masks) == list(CAPTURE_SIDE_EFFECT_MASKS[spec.id]),
                f"{spec.id}: unexpected fixed request masks {spec.masks!r}",
            )
    _require(
        fixed_mask_map == {
            key: list(value) for key, value in CAPTURE_SIDE_EFFECT_MASKS.items()
        },
        "expected request mask_allowlist differs from CAPTURE_SIDE_EFFECT_MASKS",
    )
    return {
        "request_count": len(requests),
        "masked_ledger_requests": ledger_requests,
        "side_effect_mask_requests": side_effect_requests,
        "mask_allowlist_entries": len(mask_allowlist),
    }


def check_write_round_api_diff(ctx: Phase6Context) -> str:
    workflow = prepare_write_round(ctx)
    pg_capture = workflow["pg_capture"]
    sqlite_capture = workflow["sqlite_capture"]
    refs = workflow["refs"]
    expected_specs = build_write_round_specs(
        refs, workflow["pg_result"], today_utc=workflow["today_utc"]
    )
    sqlite_specs = build_write_round_specs(
        refs, workflow["sqlite_result"], today_utc=workflow["today_utc"]
    )
    _require(
        [spec.id for spec in expected_specs] == [spec.id for spec in sqlite_specs],
        "PG/SQLite write capture request id lists differ",
    )
    pg_audit = _audit_write_capture(
        pg_capture, expected_specs, workflow["pg_result"]
    )
    sqlite_audit = _audit_write_capture(
        sqlite_capture, sqlite_specs, workflow["sqlite_result"]
    )
    pg_dir: Path = pg_capture["dir"]
    sqlite_dir: Path = sqlite_capture["dir"]
    diffs = snapshot.diff_directories(pg_dir, sqlite_dir)
    if diffs:
        raise CheckFailure(
            "write-round API diff not empty:\n" + "\n".join(diffs[:20])
        )
    pg_index = json.loads((pg_dir / "index.json").read_text(encoding="utf-8"))
    sqlite_index = json.loads((sqlite_dir / "index.json").read_text(encoding="utf-8"))
    pg_paths = [entry["path"] for entry in pg_index["requests"]]
    sqlite_paths = [entry["path"] for entry in sqlite_index["requests"]]
    if pg_paths != sqlite_paths:
        raise CheckFailure("write-round index logical paths differ between engines")
    _require(
        pg_index.get("mask_allowlist") == sqlite_index.get("mask_allowlist"),
        "write-round mask allowlist differs between engines",
    )
    return (
        f"scripted statuses/domain values equal; capture diff empty; "
        f"index logical paths equal ({len(pg_paths)} requests); "
        f"ledger-masked requests={pg_audit['masked_ledger_requests']}; "
        f"documented side-effect mask requests={pg_audit['side_effect_mask_requests']}; "
        "golden ids/timestamps raw; fixed mask allowlist == CAPTURE_SIDE_EFFECT_MASKS"
    )


# ─── (c) Empty generator parity ──────────────────────────────────────────────


def rewrite_empty_plan_globals(plan: Sequence[seed.Step]) -> list[seed.Step]:
    """Deep-copy a plan and rewrite only @product:global-sample-1..6 refs."""
    replacements = {
        f"@product:global-sample-{index}": f"@product:custom-{index:02d}"
        for index in range(1, 7)
    }
    rewritten: list[seed.Step] = []
    for step in plan:
        path = _replace_strings(step.path, replacements) if step.path is not None else None
        body = _replace_strings(step.body, replacements) if step.body is not None else None
        rewritten.append(
            seed.Step(
                name=step.name,
                method=step.method,
                path=path,
                body=body,
                auth=step.auth,
                captures=dict(step.captures),
                sql=tuple(step.sql),
                expect_status=step.expect_status,
            )
        )
    return rewritten


def _empty_shortest_float_string(value: float) -> str:
    if value == 0.0:
        return "0"
    negative, digits, point_pos = canonical._shortest_float_decimal(value)
    return canonical._expand_decimal(negative, digits, point_pos)


def _food_log_fingerprint(
    *,
    log_date: str,
    meal_slot: Any,
    device_timezone: Any,
    item_type: str,
    item_id: str,
    quantity: Any,
    unit: str,
    notes: Any,
) -> str:
    payload = {
        "log_date": log_date,
        "meal_slot": meal_slot,
        "device_timezone": device_timezone,
        "item_type": item_type,
        "item_id": item_id.lower(),
        "quantity_amount": _empty_shortest_float_string(float(quantity)),
        "quantity_unit": unit,
        "notes": notes,
    }
    encoded = json.dumps(
        payload, ensure_ascii=False, separators=(",", ":"), allow_nan=False
    ).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


@dataclass
class EmptyEngineView:
    engine: str
    result: seed.HttpExecutionResult
    rows: dict[str, list[dict[str, Any]]]
    token_by_uuid: dict[str, str]
    uuid_map: dict[str, str]
    nutrient_id_map: dict[str, str]
    session_rows: list[tuple[dict[str, Any], str, str]]
    session_created_steps: dict[str, str]
    stamp_map: dict[str, str]
    api_key_tokens: dict[str, tuple[str, str]]
    api_key_ttl_days: dict[str, int | None]
    meal_component_row_tokens: dict[int, str]
    import_commit_steps: list[str]
    db_timestamp_values: dict[str, dict[str, int | None]]
    errors: list[str]


def _empty_combined_ledger(result: seed.HttpExecutionResult) -> dict[str, str]:
    combined: dict[str, str] = {}
    for name, raw in result.ledger.items():
        if not isinstance(raw, str) or not _is_uuid_text(raw):
            raise CheckFailure(f"saved ledger {name!r} is not a UUID: {raw!r}")
        combined[name] = canonical.canonical_uuid(raw)
    for name, raw in result.refs.items():
        if isinstance(raw, str) and _is_uuid_text(raw):
            normalized = canonical.canonical_uuid(raw)
            if name in combined and combined[name] != normalized:
                raise CheckFailure(f"ledger/ref collision for {name!r}")
            combined[name] = normalized
    return combined


def _build_empty_view(
    engine: str,
    result: seed.HttpExecutionResult,
    rows: dict[str, list[dict[str, Any]]],
    column_types: dict[str, dict[str, str]],
) -> EmptyEngineView:
    combined = _empty_combined_ledger(result)
    token_by_uuid, _uuid_by_token = canonical_uuid_tokens(combined)
    uuid_map = dict(token_by_uuid)
    errors: list[str] = []

    def resolved(raw_value: Any, context: str) -> str:
        if raw_value is None:
            raise CheckFailure(f"{engine} {context}: missing UUID")
        raw = canonical.canonical_uuid(raw_value)
        token = uuid_map.get(raw)
        if token is None:
            raise CheckFailure(f"{engine} {context}: unmapped UUID {raw}")
        return token

    # Nutrient seed ids are engine-minted; map by code for all FK comparisons.
    nutrient_id_map: dict[str, str] = {}
    for row in rows["nutrients"]:
        raw = canonical.canonical_uuid(row["id"])
        token = f"<nutrient:{row['code']}>"
        nutrient_id_map[raw] = token
        uuid_map[raw] = token

    # Products: captured custom products map via ledger; imported products via
    # their natural key (source, source_id).
    for row in rows["products"]:
        raw = canonical.canonical_uuid(row["id"])
        if raw in uuid_map:
            continue
        source = row["source"]
        source_id = row["source_id"]
        if source == "USER" or not source_id:
            errors.append(f"products: unmapped product id {raw} (source={source!r})")
            continue
        token = f"<product:import:{source}:{source_id}>"
        uuid_map[raw] = token

    # Goals (none in HTTP-only plan, but keep the natural key rule explicit).
    if rows["goal_target_versions"]:
        errors.append("goal_target_versions unexpectedly non-empty in HTTP-only plan")

    # Meal components: natural key by parent meal token + content.
    components_by_meal: dict[str, list[tuple[str, int]]] = defaultdict(list)
    for index, row in enumerate(rows["meal_components"]):
        meal_token = resolved(row["meal_id"], "meal_components.meal_id")
        product_raw = row["component_product_id"]
        component_meal_raw = row["component_meal_id"]
        product_token = (
            resolved(product_raw, "meal_components.component_product_id")
            if product_raw is not None
            else "<null>"
        )
        component_meal_token = (
            resolved(component_meal_raw, "meal_components.component_meal_id")
            if component_meal_raw is not None
            else "<null>"
        )
        content = (
            f"{product_token}|{component_meal_token}|"
            f"{float.hex(float(row['quantity']) if float(row['quantity']) != 0 else 0.0)}|{row['unit']}"
        )
        components_by_meal[meal_token].append((content, index))
    meal_component_row_tokens: dict[int, str] = {}
    for meal_token in sorted(components_by_meal):
        ordered = sorted(components_by_meal[meal_token])
        for ordinal, (content, row_index) in enumerate(ordered):
            meal_component_row_tokens[row_index] = (
                f"<meal_component:{meal_token}:{ordinal:02d}:{content}>"
            )

    # Sessions: natural row identity by identity token + creation order.
    session_entries: list[tuple[str, int, int, str]] = []
    for index, row in enumerate(rows["sessions"]):
        identity_token = resolved(row["identity_id"], "sessions.identity_id")
        raw_identity = canonical.canonical_uuid(row["identity_id"])
        session_entries.append(
            (identity_token, int(row["created_at"]), index, raw_identity)
        )
    session_entries.sort(key=lambda item: (item[0], item[1]))
    session_rows: list[tuple[dict[str, Any], str, str]] = []
    session_created_steps: dict[str, str] = {}
    per_identity: dict[str, int] = defaultdict(int)
    per_identity_raw: dict[str, int] = defaultdict(int)
    for identity_token, _created, row_index, raw_identity in session_entries:
        ordinal = per_identity[identity_token]
        per_identity[identity_token] += 1
        raw_ordinal = per_identity_raw[raw_identity]
        per_identity_raw[raw_identity] += 1
        row_token = f"<session:{identity_token}:{ordinal}>"
        hash_token = f"<session_token_hash:{identity_token}:{ordinal}>"
        row = rows["sessions"][row_index]
        token_hash = row["session_token_hash"]
        if not isinstance(token_hash, str) or not re.fullmatch(r"[0-9a-f]{64}", token_hash):
            raise CheckFailure(f"{engine} sessions.session_token_hash not a sha256 hex: {token_hash!r}")
        login_steps = result.login_steps_by_identity.get(raw_identity)
        if login_steps is None or raw_ordinal >= len(login_steps):
            raise CheckFailure(
                f"{engine} sessions: missing login step provenance for identity {raw_identity}"
            )
        session_created_steps[canonical.canonical_uuid(row["id"])] = login_steps[raw_ordinal]
        session_rows.append((row, row_token, hash_token))
    for raw_identity, login_steps in result.login_steps_by_identity.items():
        actual = per_identity_raw.get(raw_identity, 0)
        if actual != len(login_steps):
            raise CheckFailure(
                f"{engine} sessions: expected {len(login_steps)} session rows for "
                f"logins {login_steps!r}, saw {actual}"
            )

    # Security stamps: current per identity + historical grouped by referencing rows.
    stamp_map: dict[str, str] = {}
    identity_row_tokens: dict[str, str] = {}
    for row in rows["identities"]:
        identity_token = resolved(row["id"], "identities.id")
        raw_stamp = canonical.canonical_uuid(row["session_security_stamp"])
        stamp_map[raw_stamp] = f"<security_stamp:{identity_token}:current>"
        identity_row_tokens[identity_token] = row["session_security_stamp"]

    historical: dict[str, list[str]] = defaultdict(list)
    for row, row_token, _hash_token in session_rows:
        raw_stamp = canonical.canonical_uuid(row["identity_security_stamp"])
        if raw_stamp not in stamp_map:
            historical[raw_stamp].append(row_token)
    api_key_tokens: dict[str, tuple[str, str]] = {}
    api_key_ttl_days: dict[str, int | None] = {}
    for row in rows["api_keys"]:
        raw_key_id = canonical.canonical_uuid(row["id"])
        key_token = resolved(row["id"], "api_keys.id")
        raw_stamp = canonical.canonical_uuid(row["identity_security_stamp"])
        if raw_stamp not in stamp_map:
            historical[raw_stamp].append(key_token)
        token_hash = row["token_hash"]
        token_hint = row["token_hint"]
        info = result.api_key_info.get(raw_key_id)
        if info is None:
            raise CheckFailure(
                f"{engine} api_keys: missing create response token info for {raw_key_id}"
            )
        issued_token = info["token"]
        if not isinstance(issued_token, str) or not issued_token.startswith("calco_pat_"):
            raise CheckFailure(f"{engine} api_keys: invalid issued token for {raw_key_id}")
        if token_hint != issued_token[:18]:
            raise CheckFailure(
                f"{engine} api_keys.token_hint {token_hint!r} does not match created token prefix "
                f"{issued_token[:18]!r} for {raw_key_id}"
            )
        expected_hash = hashlib.sha256(issued_token.encode("utf-8")).hexdigest()
        if not isinstance(token_hash, str) or token_hash != expected_hash:
            raise CheckFailure(
                f"{engine} api_keys.token_hash does not match sha256(created token) for {raw_key_id}"
            )
        api_key_tokens[raw_key_id] = (
            f"<token_hash:{key_token}>",
            f"<token_hint:{key_token}>",
        )
        api_key_ttl_days[raw_key_id] = info["ttl_days"]
    for raw_stamp in sorted(historical):
        refs_sorted = sorted(historical[raw_stamp])
        stamp_map[raw_stamp] = f"<security_stamp:historical:{refs_sorted[0]}>"

    import_commit_steps = sorted(
        {
            step
            for actions in result.uuid_actions.values()
            for step in actions.get("committed", [])
        }
    )
    revoked_session_rows = sum(
        1 for row in rows["sessions"] if row.get("revoked_at") is not None
    )
    _require(
        revoked_session_rows == len(result.session_revoked_steps),
        f"{engine} sessions: {revoked_session_rows} rows have revoked_at but logout "
        f"provenance lists {len(result.session_revoked_steps)} steps",
    )
    db_timestamp_values: dict[str, dict[str, int | None]] = {}
    for table in APP_TABLES:
        types = column_types[table]
        if types.get("id") != "uuid":
            continue
        ts_cols = [col for col, kind in types.items() if kind == "timestamp"]
        if not ts_cols:
            continue
        for row in rows[table]:
            raw = canonical.canonical_uuid(row["id"])
            entry = db_timestamp_values.setdefault(raw, {})
            for col in ts_cols:
                value = row[col]
                entry[col] = None if value is None else int(value)

    return EmptyEngineView(
        engine=engine,
        result=result,
        rows=rows,
        token_by_uuid=token_by_uuid,
        uuid_map=uuid_map,
        nutrient_id_map=nutrient_id_map,
        session_rows=session_rows,
        session_created_steps=session_created_steps,
        stamp_map=stamp_map,
        api_key_tokens=api_key_tokens,
        api_key_ttl_days=api_key_ttl_days,
        meal_component_row_tokens=meal_component_row_tokens,
        import_commit_steps=import_commit_steps,
        db_timestamp_values=db_timestamp_values,
        errors=errors,
    )


def _canonical_empty_tables(
    view: EmptyEngineView,
    column_types: dict[str, dict[str, str]],
    window: tuple[datetime, datetime],
) -> tuple[dict[str, list[dict[str, Any]]], dict[str, Any]]:
    token_by_uuid = view.token_by_uuid
    uuid_map = view.uuid_map
    nutrient_id_map = view.nutrient_id_map
    stamp_map = view.stamp_map
    window_start, window_end = window
    masked_timestamp_columns: set[tuple[str, str]] = set()

    def resolve_uuid(table: str, column: str, value: Any) -> str:
        raw = canonical.canonical_uuid(value)
        token = uuid_map.get(raw)
        if token is None:
            raise CheckFailure(
                f"{view.engine} {table}.{column}: unmapped UUID {raw}"
            )
        return token

    def timestamp_value(table: str, column: str, value: Any) -> str:
        if not isinstance(value, int) or isinstance(value, bool) or value <= 0:
            raise CheckFailure(f"{view.engine} {table}.{column}: invalid timestamp {value!r}")
        dt = _us_to_datetime(value)
        if column != "expires_at" and (dt < window_start or dt > window_end):
            raise CheckFailure(
                f"{view.engine} {table}.{column}: timestamp {dt.isoformat()} outside "
                f"run window [{window_start.isoformat()}, {window_end.isoformat()}]"
            )
        masked_timestamp_columns.add((table, column))
        return "<minted-timestamp>"

    def validate_row_time_order(table: str, doc: dict[str, Any]) -> None:
        created = doc.get("created_at")
        updated = doc.get("updated_at")
        if isinstance(created, int) and isinstance(updated, int) and updated < created:
            raise CheckFailure(f"{view.engine} {table}: updated_at < created_at")
        expires = doc.get("expires_at")
        if isinstance(created, int) and isinstance(expires, int) and expires <= created:
            raise CheckFailure(f"{view.engine} {table}: expires_at <= created_at")

    result = view.result
    step_index = {name: index for index, name in enumerate(result.executed_steps)}
    creation_records: list[dict[str, Any]] = []

    def import_commit_step(context: str) -> str:
        if len(view.import_commit_steps) != 1:
            raise CheckFailure(
                f"{view.engine} {context}: ambiguous import commit step "
                f"{view.import_commit_steps!r}"
            )
        return view.import_commit_steps[0]

    def empty_actions_for_row(table: str, row: dict[str, Any]) -> dict[str, list[str]]:
        if table == "sessions":
            raw_id = canonical.canonical_uuid(row["id"])
            step = view.session_created_steps.get(raw_id)
            if step is None:
                raise CheckFailure(
                    f"{view.engine} sessions: missing created step for {raw_id}"
                )
            return {
                "created": [step],
                "updated": [step],
                "last_seen": [step],
            }
        if table == "diary_preferences":
            raw_user = canonical.canonical_uuid(row["user_id"])
            natural = result.natural_actions.get(f"diary_preferences:{raw_user}")
            if natural and natural.get("created"):
                return {
                    "created": list(natural["created"]),
                    "updated": list(natural.get("updated") or natural["created"]),
                }
            raise CheckFailure(
                f"{view.engine} diary_preferences: missing provenance for user {raw_user}"
            )
        if table in (
            "identities",
            "user_profiles",
            "api_keys",
            "meals",
            "food_logs",
            "imports",
        ):
            raw_id = canonical.canonical_uuid(row["id"])
            actions = result.uuid_actions.get(raw_id)
            if actions is None:
                raise CheckFailure(
                    f"{view.engine} {table}: missing provenance actions for new row {raw_id}"
                )
            return actions
        if table == "products":
            raw_id = canonical.canonical_uuid(row["id"])
            actions = result.uuid_actions.get(raw_id)
            if actions is not None:
                return actions
            token = view.uuid_map.get(raw_id, "")
            if token.startswith("<product:import:"):
                step = import_commit_step("products")
                return {"created": [step], "updated": [step]}
            raise CheckFailure(
                f"{view.engine} products: missing provenance actions for {raw_id}"
            )
        if table in ("product_nutrients", "product_servings"):
            raw_product = canonical.canonical_uuid(row["product_id"])
            actions = result.uuid_actions.get(raw_product)
            if actions is None:
                token = view.uuid_map.get(raw_product, "")
                if token.startswith("<product:import:"):
                    step = import_commit_step(table)
                    return {"created": [step], "updated": [step]}
                raise CheckFailure(
                    f"{view.engine} {table}: missing parent product provenance {raw_product}"
                )
            touch_steps = (
                actions.get("updated")
                or actions.get("committed")
                or actions.get("created")
            )
            if not touch_steps:
                raise CheckFailure(f"{view.engine} {table}: parent has no observed steps")
            return {"created": [touch_steps[-1]], "updated": [touch_steps[-1]]}
        if table == "meal_components":
            raw_meal = canonical.canonical_uuid(row["meal_id"])
            actions = result.uuid_actions.get(raw_meal)
            if actions is None:
                raise CheckFailure(
                    f"{view.engine} meal_components: missing parent meal provenance {raw_meal}"
                )
            touch_steps = actions.get("updated") or actions.get("created")
            if not touch_steps:
                raise CheckFailure(f"{view.engine} meal_components: parent meal has no steps")
            return {"created": [touch_steps[-1]], "updated": [touch_steps[-1]]}
        if table == "import_errors":
            raw_import = canonical.canonical_uuid(row["import_id"])
            actions = result.uuid_actions.get(raw_import, {})
            steps = actions.get("committed") or actions.get("updated") or actions.get("created")
            if not steps:
                raise CheckFailure(
                    f"{view.engine} import_errors: missing parent import provenance {raw_import}"
                )
            return {"created": [steps[-1]], "updated": [steps[-1]]}
        return {}

    def validate_empty_row_timestamps(
        table: str, row: dict[str, Any], row_index: int
    ) -> None:
        types = column_types[table]
        actions = empty_actions_for_row(table, row)
        values: dict[str, datetime] = {}
        for col, kind in types.items():
            if kind != "timestamp":
                continue
            raw = row[col]
            if raw is None:
                if col in ("created_at", "updated_at"):
                    raise CheckFailure(
                        f"{view.engine} {table}.{col}: required timestamp is null "
                        f"at row index {row_index}"
                    )
                if table == "sessions" and col == "revoked_at":
                    continue
                if col == "expires_at":
                    if table == "sessions":
                        raise CheckFailure(
                            f"{view.engine} sessions.expires_at: required timestamp is null"
                        )
                    continue
                action = _field_action(col)
                if actions.get(action):
                    raise CheckFailure(
                        f"{view.engine} {table}.{col}: null but provenance action "
                        f"occurred in {actions[action]!r}"
                    )
                continue
            if not isinstance(raw, int) or isinstance(raw, bool) or raw <= 0:
                raise CheckFailure(
                    f"{view.engine} {table}.{col}: invalid microsecond timestamp {raw!r}"
                )
            dt = _us_to_datetime(int(raw))
            if col != "expires_at" and (dt < window_start or dt > window_end):
                raise CheckFailure(
                    f"{view.engine} {table}.{col}: timestamp {dt.isoformat()} outside "
                    f"run window [{window_start.isoformat()}, {window_end.isoformat()}]"
                )
            values[col] = dt
        if not values:
            return
        if not actions:
            raise CheckFailure(
                f"{view.engine} {table}: no timestamp provenance for row "
                f"(columns {sorted(values)})"
            )
        if (
            table in ("product_nutrients", "product_servings")
            and "updated_at" in values
            and "created_at" in values
            and int(row["updated_at"]) != int(row["created_at"])
        ):
            raise CheckFailure(
                f"{view.engine} {table}.updated_at: must equal created_at for newly "
                f"created child rows (got {row['updated_at']} vs {row['created_at']})"
            )
        row_key = canonical.canonical_uuid(row["id"]) if "id" in row and row["id"] is not None else table
        context = f"{view.engine} {table}.{row_key}"
        for col, dt in values.items():
            if col == "expires_at":
                continue
            value_us = int(row[col])
            if col == "updated_at":
                steps = actions.get("updated") or actions.get("created")
                if not steps:
                    raise CheckFailure(f"{context}: no provenance step for updated_at")
                _require_within_step(result, steps[-1], value_us, f"{context}.updated_at")
            elif col == "last_seen_at":
                steps = actions.get("last_seen") or actions.get("created")
                if not steps:
                    raise CheckFailure(f"{context}: no provenance step for last_seen_at")
                _require_within_step(result, steps[-1], value_us, f"{context}.last_seen_at")
            elif col == "last_used_at":
                steps = actions.get("last_used") or []
                if not steps:
                    raise CheckFailure(
                        f"{context}: last_used_at set without recorded key-use step"
                    )
                failures: list[str] = []
                for step in steps:
                    try:
                        _require_within_step(
                            result, step, value_us, f"{context}.last_used_at"
                        )
                        break
                    except CheckFailure as exc:
                        failures.append(str(exc))
                else:
                    raise CheckFailure(
                        f"{context}: last_used_at outside latest eligible key-use "
                        "step intervals: " + " | ".join(failures)
                    )
            elif table == "sessions" and col == "revoked_at":
                continue
            else:
                action = _field_action(col)
                steps = actions.get(action)
                if not steps and action == "created":
                    steps = actions.get("created")
                if not steps:
                    raise CheckFailure(
                        f"{context}: no provenance step for {col} (actions={actions!r})"
                    )
                _require_within_step(result, steps[-1], value_us, f"{context}.{col}")
        created = values.get("created_at")
        if created is not None:
            for col in (
                "updated_at",
                "deleted_at",
                "committed_at",
                "failed_at",
                "revoked_at",
                "last_used_at",
                "last_seen_at",
            ):
                if col in values and values[col] < created:
                    raise CheckFailure(
                        f"{view.engine} {table}: {col} < created_at "
                        f"({values[col]} < {created})"
                    )
        if table == "sessions":
            if "expires_at" not in values or created is None:
                raise CheckFailure(f"{view.engine} sessions: missing created_at/expires_at")
            delta_us = int(row["expires_at"]) - int(row["created_at"])
            if delta_us != SESSION_TTL_US:
                raise CheckFailure(
                    f"{view.engine} sessions: expires_at - created_at == {delta_us}us, "
                    f"expected exact {SESSION_TTL_SECONDS}s ({SESSION_TTL_US}us) TTL"
                )
            if values["expires_at"] <= created:
                raise CheckFailure(f"{view.engine} sessions: expires_at <= created_at")
            if row.get("revoked_at") is not None:
                if not result.session_revoked_steps:
                    raise CheckFailure(
                        f"{view.engine} sessions: revoked_at set without logout step"
                    )
                for step in result.session_revoked_steps:
                    try:
                        _require_within_step(
                            result,
                            step,
                            int(row["revoked_at"]),
                            f"{view.engine} sessions.revoked_at",
                        )
                        break
                    except CheckFailure:
                        continue
                else:
                    raise CheckFailure(
                        f"{view.engine} sessions.revoked_at outside logout steps"
                    )
        if table == "api_keys":
            raw_id = canonical.canonical_uuid(row["id"])
            if raw_id not in view.api_key_ttl_days:
                raise CheckFailure(
                    f"{view.engine} api_keys: no requested TTL for {raw_id}"
                )
            days = view.api_key_ttl_days[raw_id]
            expires_raw = row.get("expires_at")
            created_raw = row.get("created_at")
            if not isinstance(created_raw, int):
                raise CheckFailure(f"{view.engine} api_keys: missing created_at")
            if days is None:
                if expires_raw is not None:
                    raise CheckFailure(
                        f"{view.engine} api_keys: default-TTL key {raw_id} has expires_at"
                    )
            else:
                if not isinstance(expires_raw, int):
                    raise CheckFailure(
                        f"{view.engine} api_keys: key {raw_id} missing expires_at"
                    )
                delta_us = expires_raw - created_raw
                if delta_us != days * DAY_US:
                    raise CheckFailure(
                        f"{view.engine} api_keys: {raw_id} TTL {delta_us}us != requested "
                        f"{days} days ({days * DAY_US}us)"
                    )
            if "expires_at" in values and created is not None and values["expires_at"] <= created:
                raise CheckFailure(f"{view.engine} api_keys: expires_at <= created_at")
        if created is not None:
            created_steps = actions.get("created") or []
            if created_steps:
                step = created_steps[-1]
                if step not in step_index:
                    raise CheckFailure(
                        f"{view.engine} {table}: created step {step!r} not in executed steps"
                    )
                creation_records.append(
                    {
                        "table": table,
                        "index": row_index,
                        "row": row,
                        "raw": canonical.canonical_uuid(row["id"])
                        if "id" in row and row.get("id") is not None
                        else None,
                        "step": step,
                        "value": int(row["created_at"]),
                    }
                )

    ordinal_by_table_index: dict[tuple[str, int], int] = {}

    def validate_empty_intra_step_order() -> None:
        groups: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
        for record in creation_records:
            groups[(record["step"], record["table"])].append(record)
        products_by_raw = {
            canonical.canonical_uuid(row["id"]): row for row in view.rows["products"]
        }
        nutrient_code_by_raw = {
            canonical.canonical_uuid(row["id"]): row["code"]
            for row in view.rows["nutrients"]
        }

        def parent_key(row: dict[str, Any], table_name: str) -> tuple[bytes, bytes]:
            parent_raw = canonical.canonical_uuid(row["product_id"])
            parent = products_by_raw.get(parent_raw)
            if parent is None:
                raise CheckFailure(
                    f"{view.engine} {table_name}: missing parent product {parent_raw} "
                    "for intra-step order"
                )
            if parent["source"] != "USER" and parent.get("source_id"):
                return (
                    str(parent["source"]).encode("utf-8"),
                    str(parent["source_id"]).encode("utf-8"),
                )
            token = view.uuid_map.get(parent_raw) or parent_raw
            return (b"\xffUSER", token.encode("utf-8"))

        for (step, table), records in sorted(groups.items()):
            context = f"{view.engine} {table} step {step!r}"
            seq = result.step_creation_order.get(step, [])
            by_raw = {r["raw"]: r for r in records if r.get("raw") is not None}
            mode = "nondecreasing"
            if table == "food_logs":
                expected = [by_raw[raw] for raw in seq if raw in by_raw]
                if len(records) > 1 and len(expected) != len(records):
                    raise CheckFailure(
                        f"{context}: missing response-order provenance for "
                        f"{len(records) - len(expected)} of {len(records)} logs"
                    )
                if not expected:
                    expected = records
                # Per-row Utc::now() has no distinct-microsecond guarantee;
                # non-decreasing still catches swaps of distinct timestamps.
                mode = "nondecreasing"
            elif table == "products":
                external = [
                    r
                    for r in records
                    if r["row"].get("source") != "USER" and r["row"].get("source_id")
                ]
                if len(external) == len(records) and len(records) > 1:
                    expected = sorted(
                        records,
                        key=lambda r: (
                            str(r["row"]["source"]).encode("utf-8"),
                            str(r["row"]["source_id"]).encode("utf-8"),
                        ),
                    )
                    # Per-row Utc::now() has no distinct-microsecond guarantee;
                    # non-decreasing still catches swaps of distinct timestamps.
                    mode = "nondecreasing"
                else:
                    expected = [by_raw[raw] for raw in seq if raw in by_raw]
                    if len(expected) != len(records):
                        expected = sorted(
                            records, key=lambda r: repr(sorted(r["row"].items()))
                        )
                    mode = "nondecreasing"
            elif table == "meal_components":
                expected = [by_raw[raw] for raw in seq if raw in by_raw]
                if len(records) > 1 and len(expected) != len(records):
                    raise CheckFailure(
                        f"{context}: missing component response-order provenance"
                    )
                if not expected:
                    expected = sorted(
                        records, key=lambda r: repr(sorted(r["row"].items()))
                    )
                mode = "strict"
            elif table == "product_nutrients":
                expected = sorted(
                    records,
                    key=lambda r: (
                        parent_key(r["row"], table),
                        str(
                            nutrient_code_by_raw[
                                canonical.canonical_uuid(r["row"]["nutrient_id"])
                            ]
                        ).encode("utf-8"),
                    ),
                )
                mode = "equal"
            elif table == "product_servings":
                expected = sorted(
                    records,
                    key=lambda r: (
                        parent_key(r["row"], table),
                        str(r["row"]["unit"]).encode("utf-8"),
                        int(r["row"]["position"]),
                    ),
                )
                mode = "equal"
            elif table == "import_errors":
                by_import: dict[str, list[dict[str, Any]]] = defaultdict(list)
                for rec in records:
                    by_import[
                        canonical.canonical_uuid(rec["row"]["import_id"])
                    ].append(rec)
                expected = []
                for import_raw, import_records in sorted(by_import.items()):
                    order_list = result.import_error_order.get((import_raw, step))
                    if order_list is None:
                        raise CheckFailure(
                            f"{context}: missing input/commit insertion order "
                            f"provenance for import {import_raw}"
                        )
                    remaining = list(import_records)
                    for row_number in order_list:
                        for rec in list(remaining):
                            if rec["row"].get("row_number") == row_number:
                                expected.append(rec)
                                remaining.remove(rec)
                                break
                    if remaining:
                        raise CheckFailure(
                            f"{context}: import_error_order does not cover rows "
                            f"{[r['row'].get('row_number') for r in remaining]!r}"
                        )
                mode = "strict"
            else:
                expected = [by_raw[raw] for raw in seq if raw in by_raw]
                if len(expected) != len(records):
                    expected = sorted(
                        records, key=lambda r: repr(sorted(r["row"].items()))
                    )
                mode = "nondecreasing"
            values = [int(r["value"]) for r in expected]
            if mode == "strict":
                for idx in range(1, len(values)):
                    if values[idx] <= values[idx - 1]:
                        raise CheckFailure(
                            f"{context}: created_at must be strictly increasing in "
                            f"expected intra-step creation order (row {idx}: "
                            f"{values[idx - 1]} -> {values[idx]})"
                        )
            elif mode == "equal":
                if len(set(values)) != 1:
                    raise CheckFailure(
                        f"{context}: backend stamps one instant for these child rows; "
                        f"created_at values must be equal, got {sorted(set(values))!r}"
                    )
            else:
                for idx in range(1, len(values)):
                    if values[idx] < values[idx - 1]:
                        raise CheckFailure(
                            f"{context}: created_at must be nondecreasing in expected "
                            f"intra-step creation order (row {idx})"
                        )
            for ordinal, record in enumerate(expected):
                ordinal_by_table_index[(table, record["index"])] = ordinal

    for pre_table in APP_TABLES:
        if pre_table in ("nutrients", "units"):
            continue
        for pre_index, pre_row in enumerate(view.rows[pre_table]):
            validate_empty_row_timestamps(pre_table, pre_row, pre_index)
    validate_empty_intra_step_order()
    cross_step_entries = [
        (
            step_index[record["step"]],
            int(record["value"]),
            record["table"],
            str(record["index"]),
        )
        for record in creation_records
    ]
    cross_step_entries.sort(key=lambda entry: (entry[1], entry[0]))
    for previous, current in zip(cross_step_entries, cross_step_entries[1:]):
        if current[0] < previous[0]:
            raise CheckFailure(
                f"{view.engine}: created_at order does not match scripted step order: "
                f"{previous[2]}:{previous[3]} (step #{previous[0]}) vs "
                f"{current[2]}:{current[3]} (step #{current[0]})"
            )

    # Pre-resolve catalog tables for canonicalization helpers.
    for table in APP_TABLES:
        if table in ("food_logs", "products"):
            pass
    # Sessions canonical rows by natural identity/order.
    canonical_tables: dict[str, list[dict[str, Any]]] = {}
    # Rows may be mutated in tests; map sessions by row object identity.
    session_lookup: dict[int, tuple[str, str]] = {}
    for row, row_token, hash_token in view.session_rows:
        session_lookup[id(row)] = (row_token, hash_token)

    # Meal component natural tokens by row index in original list order.
    component_token_by_index = view.meal_component_row_tokens

    # Products imported tokens for lookup.
    for table in APP_TABLES:
        types = column_types[table]
        if table == "nutrients":
            # Compare seed rows keyed by code over domain columns only (ids and
            # created_at are engine-minted fixed seed values; all other columns
            # are compared exactly).
            domain_cols = [c for c in ("code", "name", "unit", "category")]
            rows_out = []
            for row in view.rows[table]:
                doc = {}
                for col in domain_cols:
                    doc[col] = row[col]
                doc["code"] = row["code"]
                rows_out.append(doc)
            rows_out.sort(key=lambda d: d["code"])
            canonical_tables[table] = rows_out
            continue
        if table == "units":
            rows_out = [dict(row) for row in view.rows[table]]
            rows_out.sort(key=lambda d: d["code"])
            canonical_tables[table] = rows_out
            continue
        rows_out = []
        if table == "meal_components":
            ordered_indices = sorted(
                range(len(view.rows[table])),
                key=lambda i: component_token_by_index.get(i, ""),
            )
        else:
            ordered_indices = list(range(len(view.rows[table])))
        for index in ordered_indices:
            row = view.rows[table][index]
            doc: dict[str, Any] = {}
            for col, kind in types.items():
                value = row[col]
                if value is None:
                    doc[col] = None
                    continue
                if table == "sessions":
                    row_token, hash_token = session_lookup[id(row)]
                    if col == "id":
                        doc[col] = row_token
                    elif col == "session_token_hash":
                        doc[col] = hash_token
                    elif col == "identity_security_stamp":
                        raw = canonical.canonical_uuid(value)
                        doc[col] = stamp_map.get(raw) or (_ for _ in ()).throw(
                            CheckFailure(f"{view.engine} sessions: unmapped security stamp {raw}")
                        )
                    elif kind == "uuid":
                        doc[col] = resolve_uuid(table, col, value)
                    elif kind == "timestamp":
                        doc[col] = timestamp_value(table, col, value)
                    else:
                        doc[col] = value
                    continue
                if table == "identities":
                    identity_token = resolve_uuid(table, "id", row["id"])
                    if col == "password_hash":
                        if not isinstance(value, str) or not value.startswith("$argon2"):
                            raise CheckFailure(f"{view.engine} identities.password_hash malformed")
                        doc[col] = f"<password_hash:{identity_token}>"
                    elif col == "session_security_stamp":
                        raw = canonical.canonical_uuid(value)
                        if raw not in stamp_map:
                            raise CheckFailure(f"{view.engine} identities: unmapped security stamp {raw}")
                        doc[col] = stamp_map[raw]
                    elif kind == "uuid":
                        doc[col] = resolve_uuid(table, col, value)
                    elif kind == "timestamp":
                        doc[col] = timestamp_value(table, col, value)
                    else:
                        doc[col] = value
                    continue
                if table == "api_keys":
                    key_id = canonical.canonical_uuid(row["id"])
                    token_hash, token_hint = view.api_key_tokens[key_id]
                    if col == "token_hash":
                        doc[col] = token_hash
                    elif col == "token_hint":
                        doc[col] = token_hint
                    elif col == "identity_security_stamp":
                        raw = canonical.canonical_uuid(value)
                        if raw not in stamp_map:
                            raise CheckFailure(f"{view.engine} api_keys: unmapped security stamp {raw}")
                        doc[col] = stamp_map[raw]
                    elif kind == "uuid":
                        doc[col] = resolve_uuid(table, col, value)
                    elif kind == "timestamp":
                        doc[col] = timestamp_value(table, col, value)
                    else:
                        doc[col] = value
                    continue
                if table == "products":
                    raw_id = canonical.canonical_uuid(row["id"])
                    if raw_id not in uuid_map:
                        raise CheckFailure(
                            f"{view.engine} products: unmapped product id {raw_id}"
                        )
                if table == "food_logs":
                    if col == "request_fingerprint":
                        # Verify stored fingerprint against raw engine id, then
                        # canonicalize to the logical-request fingerprint.
                        if row["idempotency_key"] is None:
                            raise CheckFailure(f"{view.engine} food_logs: fingerprint without key")
                        item_product_id = row["item_product_id"]
                        item_meal_id = row["item_meal_id"]
                        if item_product_id is not None:
                            item_type = "product"
                            raw_item_id = canonical.canonical_uuid(item_product_id)
                            logical_item_id = resolve_uuid("food_logs", "item_product_id", item_product_id)
                        elif item_meal_id is not None:
                            item_type = "meal"
                            raw_item_id = canonical.canonical_uuid(item_meal_id)
                            logical_item_id = resolve_uuid("food_logs", "item_meal_id", item_meal_id)
                        else:
                            raise CheckFailure(f"{view.engine} food_logs: ad-hoc fingerprint")
                        raw_fp = _food_log_fingerprint(
                            log_date=row["log_date"],
                            meal_slot=row["meal_slot"],
                            device_timezone=row["device_timezone"],
                            item_type=item_type,
                            item_id=raw_item_id,
                            quantity=row["quantity"],
                            unit=row["unit"],
                            notes=row["notes"],
                        )
                        if value != raw_fp:
                            raise CheckFailure(
                                f"{view.engine} food_logs.request_fingerprint mismatch for "
                                f"key {row['idempotency_key']!r}: stored={value} computed={raw_fp}"
                            )
                        logical_fp = _food_log_fingerprint(
                            log_date=row["log_date"],
                            meal_slot=row["meal_slot"],
                            device_timezone=row["device_timezone"],
                            item_type=item_type,
                            item_id=logical_item_id,
                            quantity=row["quantity"],
                            unit=row["unit"],
                            notes=row["notes"],
                        )
                        doc[col] = f"<logical_fingerprint:{logical_fp}>"
                        continue
                    if col == "id":
                        doc[col] = resolve_uuid(table, col, value)
                        continue
                    if kind == "uuid":
                        doc[col] = resolve_uuid(table, col, value)
                        continue
                    if kind == "timestamp":
                        doc[col] = timestamp_value(table, col, value)
                        continue
                    doc[col] = value
                    continue
                if table in ("meal_components",) and col == "id":
                    doc[col] = component_token_by_index[index]
                    continue
                if table == "product_servings" and col == "id":
                    product_token = resolve_uuid(table, "product_id", row["product_id"])
                    doc[col] = f"<product_serving:{product_token}:{row['unit']}>"
                    continue
                if table == "import_errors" and col == "id":
                    import_token = resolve_uuid(table, "import_id", row["import_id"])
                    payload = row["raw_payload"]
                    if payload is not None and not isinstance(payload, str):
                        payload = json.dumps(payload, sort_keys=True, separators=(",", ":"))
                    doc[col] = (
                        f"<import_error:{import_token}:{'none' if row['row_number'] is None else row['row_number']}:"
                        f"{row['error']}:{payload}>"
                    )
                    continue
                if table == "goal_target_versions" and col == "id":
                    user_token = resolve_uuid(table, "user_id", row["user_id"])
                    doc[col] = f"<goal:{user_token}:{row['effective_from']}>"
                    continue
                if kind == "uuid":
                    if table in ("product_nutrients", "food_log_nutrients") and col == "nutrient_id":
                        raw = canonical.canonical_uuid(value)
                        if raw not in nutrient_id_map:
                            raise CheckFailure(
                                f"{view.engine} {table}.nutrient_id: unmapped nutrient UUID {raw}"
                            )
                        doc[col] = nutrient_id_map[raw]
                    else:
                        doc[col] = resolve_uuid(table, col, value)
                elif kind == "timestamp":
                    doc[col] = timestamp_value(table, col, value)
                    validate_row_time_order(table, row)
                elif kind == "json":
                    if isinstance(value, str):
                        try:
                            doc[col] = json.loads(value)
                        except json.JSONDecodeError as exc:
                            raise CheckFailure(
                                f"{view.engine} {table}.{col}: invalid JSON: {exc}"
                            ) from exc
                    else:
                        doc[col] = value
                else:
                    doc[col] = value
            doc["__creation_ordinal"] = ordinal_by_table_index.get((table, index), 0)
            rows_out.append(doc)
        canonical_tables[table] = rows_out
    return canonical_tables, {"timestamp_columns_masked": sorted(masked_timestamp_columns)}


def _normalize_empty_response_body(
    view: EmptyEngineView, step_name: str, body: Any
) -> Any:
    """Normalize a create/update response body with the minimal ledger rules.

    Minted UUIDs map to the same logical tokens as DB comparisons; API key
    secrets are masked/replaced; timestamp strings are format/interval/TTL
    validated before masking; non-ledger timestamp fields fail loudly.
    """
    result = view.result
    replacements: dict[str, str] = dict(view.uuid_map)
    for raw_id, info in result.api_key_info.items():
        token = view.uuid_map.get(raw_id, raw_id)
        raw_token = info["token"]
        replacements[raw_token] = f"<api_key_token:{token}>"
        hint = raw_token[:18]
        replacements[hint] = f"<api_key_token_hint:{token}>"
    masks: set[str] = set()
    format_signatures: dict[str, str] = {}
    context_step = step_name

    def null_provenance_steps(
        actions: Mapping[str, Sequence[str]], field: str
    ) -> list[str]:
        if field == "updated_at":
            steps = list(actions.get("created", [])) + list(actions.get("updated", []))
        else:
            steps = list(actions.get(_field_action(field), []))
            if field == "last_seen_at" and not steps:
                steps = list(actions.get("created", []))
        return _eligible_steps_for_response(result, steps, response_step_for_null)

    response_step_for_null = step_name

    def check_interval(raw_id: str, field: str, parsed: datetime, context: str) -> None:
        actions = result.uuid_actions.get(raw_id, {})
        try:
            steps = _action_timestamp_steps(
                actions,
                field,
                context,
                result=result,
                response_step=context_step,
            )
        except snapshot.NormalizationError as exc:
            raise CheckFailure(str(exc)) from exc
        value_us = _dt_to_us(parsed)
        failures: list[str] = []
        for step in steps:
            try:
                _require_within_step(result, step, value_us, context)
                return
            except CheckFailure as exc:
                failures.append(str(exc))
        raise CheckFailure(
            f"{context}: timestamp {parsed.isoformat()} outside provenance step: "
            + " | ".join(failures)
        )

    def walk(node: Any, path: tuple[str | int, ...]) -> None:
        if isinstance(node, dict):
            obj_id = node.get("id")
            raw_id = (
                canonical.canonical_uuid(obj_id)
                if isinstance(obj_id, str) and _is_uuid_text(obj_id)
                else None
            )
            is_ledger = raw_id is not None and raw_id in view.uuid_map
            if is_ledger and raw_id in result.api_key_info:
                # One-time raw token field is volatile and must be masked.
                if isinstance(node.get("token"), str):
                    masks.add(_pointer_for_path(path + ("token",)))
            for key, value in node.items():
                if key not in TIMESTAMP_FIELDS:
                    continue
                pointer = _pointer_for_path(path + (key,))
                context = f"{step_name}{pointer}"
                if is_ledger:
                    assert raw_id is not None
                    if value is None:
                        if key in ("created_at", "updated_at"):
                            raise CheckFailure(
                                f"{context}: required {key} is null on a minted object"
                            )
                        if key != "expires_at":
                            actions = result.uuid_actions.get(raw_id, {})
                            occurred = null_provenance_steps(actions, key)
                            if occurred:
                                raise CheckFailure(
                                    f"{context}: {key} is null but provenance action "
                                    f"occurred in steps {occurred!r}"
                                )
                        format_signatures[pointer] = "null"
                        try:
                            _validate_api_db_timestamp(
                                raw_id,
                                key,
                                None,
                                None,
                                view.db_timestamp_values.get(raw_id),
                                result.uuid_actions.get(raw_id, {}),
                                result,
                                step_name,
                                context,
                            )
                        except snapshot.NormalizationError as exc:
                            raise CheckFailure(str(exc)) from exc
                    elif isinstance(value, str) and value:
                        parsed = validate_api_timestamp_string(value, context)
                        if key != "expires_at":
                            check_interval(raw_id, key, parsed, context)
                        masks.add(pointer)
                        format_signatures[pointer] = _timestamp_format_signature(
                            value, context
                        )
                        try:
                            _validate_api_db_timestamp(
                                raw_id,
                                key,
                                value,
                                parsed,
                                view.db_timestamp_values.get(raw_id),
                                result.uuid_actions.get(raw_id, {}),
                                result,
                                step_name,
                                context,
                            )
                        except snapshot.NormalizationError as exc:
                            raise CheckFailure(str(exc)) from exc
                    else:
                        raise CheckFailure(
                            f"{context}: minted timestamp is not a string: {value!r}"
                        )
                else:
                    if value is None:
                        continue
                    if isinstance(value, str) and value and raw_id not in (None,):
                        raise CheckFailure(
                            f"{context}: unlisted volatile timestamp on non-ledger object "
                            f"id={raw_id!r}"
                        )
                    if isinstance(value, str) and value and raw_id is None:
                        raise CheckFailure(
                            f"{context}: timestamp on object without ledger id"
                        )
            if is_ledger and raw_id in result.api_key_info:
                info = result.api_key_info[raw_id]
                days = info["ttl_days"]
                expires_value = node.get("expires_at")
                created_value = node.get("created_at")
                if days is None:
                    if expires_value is not None:
                        raise CheckFailure(
                            f"{step_name}: default-TTL API key has expires_at {expires_value!r}"
                        )
                else:
                    if not isinstance(expires_value, str) or not isinstance(created_value, str):
                        raise CheckFailure(
                            f"{step_name}: API key missing created_at/expires_at for TTL"
                        )
                    created_dt = validate_api_timestamp_string(
                        created_value, f"{step_name}/created_at"
                    )
                    expires_dt = validate_api_timestamp_string(
                        expires_value, f"{step_name}/expires_at"
                    )
                    delta_us = _dt_to_us(expires_dt) - _dt_to_us(created_dt)
                    if delta_us != days * DAY_US:
                        raise CheckFailure(
                            f"{step_name}: API key TTL {delta_us}us != requested "
                            f"{days} days ({days * DAY_US}us)"
                        )
            if is_ledger:
                created_value = node.get("created_at")
                updated_value = node.get("updated_at")
                if isinstance(created_value, str) and isinstance(updated_value, str):
                    created_dt = validate_api_timestamp_string(
                        created_value, f"{step_name}/created_at"
                    )
                    updated_dt = validate_api_timestamp_string(
                        updated_value, f"{step_name}/updated_at"
                    )
                    if updated_dt < created_dt:
                        raise CheckFailure(
                            f"{step_name}{_pointer_for_path(path)}: updated_at < created_at"
                        )
            for key, child in node.items():
                walk(child, path + (key,))
        elif isinstance(node, list):
            for index, child in enumerate(node):
                walk(child, path + (index,))

    walk(body, ())
    replaced = _replace_strings(body, replacements)
    try:
        normalized = _normalize_body_preserve_null(replaced, sorted(masks))
    except snapshot.NormalizationError as exc:
        raise CheckFailure(
            f"{step_name}: create response normalization failed: {exc}"
        ) from exc
    return normalized, dict(sorted(format_signatures.items()))


def compare_empty_databases(
    *,
    pg_sqlite: Path,
    sqlite_sqlite: Path,
    pg_result: seed.HttpExecutionResult,
    sqlite_result: seed.HttpExecutionResult,
    manifest: Mapping[str, Any],
    pg_window: tuple[datetime, datetime],
    sqlite_window: tuple[datetime, datetime],
    extra_allowlist: Sequence[str] = (),
) -> dict[str, Any]:
    column_types = {
        table: manifest["tables"][table]["column_types"] for table in APP_TABLES
    }
    pg_conn = open_sqlite_readonly(pg_sqlite)
    sqlite_conn = open_sqlite_readonly(sqlite_sqlite)
    try:
        pg_rows = {
            table: [
                dict(row)
                for row in pg_conn.execute(
                    f"SELECT * FROM {migrate.quote_ident(table)}"
                ).fetchall()
            ]
            for table in APP_TABLES
        }
        sqlite_rows = {
            table: [
                dict(row)
                for row in sqlite_conn.execute(
                    f"SELECT * FROM {migrate.quote_ident(table)}"
                ).fetchall()
            ]
            for table in APP_TABLES
        }
    finally:
        pg_conn.close()
        sqlite_conn.close()
    for table in APP_TABLES:
        if len(pg_rows[table]) != len(sqlite_rows[table]):
            raise CheckFailure(
                f"{table}: row count mismatch PG={len(pg_rows[table])} "
                f"SQLite={len(sqlite_rows[table])}"
            )
    if pg_result.executed_steps != sqlite_result.executed_steps:
        raise CheckFailure("empty-run executed HTTP step lists differ between engines")
    if set(pg_result.ledger) != set(sqlite_result.ledger):
        only_pg = sorted(set(pg_result.ledger) - set(sqlite_result.ledger))
        only_sqlite = sorted(set(sqlite_result.ledger) - set(pg_result.ledger))
        raise CheckFailure(
            f"empty-run response id ledger keys differ: pg-only={only_pg[:10]!r} "
            f"sqlite-only={only_sqlite[:10]!r}"
        )
    pg_view = _build_empty_view("pg", pg_result, pg_rows, column_types)
    sqlite_view = _build_empty_view("sqlite", sqlite_result, sqlite_rows, column_types)
    if pg_view.errors:
        raise CheckFailure(f"PG empty-run mapping errors: {pg_view.errors!r}")
    if sqlite_view.errors:
        raise CheckFailure(f"SQLite empty-run mapping errors: {sqlite_view.errors!r}")
    pg_canonical, pg_meta = _canonical_empty_tables(pg_view, column_types, pg_window)
    sqlite_canonical, sqlite_meta = _canonical_empty_tables(
        sqlite_view, column_types, sqlite_window
    )
    tables_report: dict[str, Any] = {}
    for table in APP_TABLES:
        pg_table_rows = pg_canonical[table]
        sqlite_table_rows = sqlite_canonical[table]
        if table in ("nutrients", "units"):
            pg_checksum = canonical.table_checksum(pg_table_rows)
            sqlite_checksum = canonical.table_checksum(sqlite_table_rows)
            if pg_table_rows != sqlite_table_rows:
                raise CheckFailure(
                    f"{table}: seed rows differ keyed by code over domain columns"
                )
        else:
            pg_checksum = canonical.table_checksum(pg_table_rows)
            sqlite_checksum = canonical.table_checksum(sqlite_table_rows)
        if pg_checksum != sqlite_checksum:
            pg_encoded = sorted(canonical.canonical_row(row) for row in pg_table_rows)
            sqlite_encoded = sorted(canonical.canonical_row(row) for row in sqlite_table_rows)
            changed: list[str] = []
            for a, b in zip(pg_encoded, sqlite_encoded):
                if a != b:
                    pg_doc = json.loads(a)
                    sq_doc = json.loads(b)
                    fp = {entry[0]: entry[1] for entry in pg_doc[1]}
                    fs = {entry[0]: entry[1] for entry in sq_doc[1]}
                    changed = sorted(
                        key for key in set(fp) | set(fs) if fp.get(key) != fs.get(key)
                    )
                    break
            raise CheckFailure(
                f"{table}: logical typed checksum mismatch pg={pg_checksum} "
                f"sqlite={sqlite_checksum} differing columns={changed}"
            )
        tables_report[table] = {
            "row_count": len(pg_table_rows),
            "pg_checksum": pg_checksum,
            "sqlite_checksum": sqlite_checksum,
        }
    # Create/update response bodies compared after the same minimal ledger
    # normalization (UUID token map, API-key secret masks, minted timestamps).
    pg_body_steps = set(pg_result.response_bodies)
    sqlite_body_steps = set(sqlite_result.response_bodies)
    if pg_body_steps != sqlite_body_steps:
        raise CheckFailure(
            "empty-run create response body step sets differ: "
            f"pg-only={sorted(pg_body_steps - sqlite_body_steps)[:10]!r} "
            f"sqlite-only={sorted(sqlite_body_steps - pg_body_steps)[:10]!r}"
        )
    response_bodies_compared = 0
    for step_name in pg_result.executed_steps:
        if step_name not in pg_result.response_bodies:
            continue
        pg_normalized, pg_formats = _normalize_empty_response_body(
            pg_view, step_name, pg_result.response_bodies[step_name]
        )
        sqlite_normalized, sqlite_formats = _normalize_empty_response_body(
            sqlite_view, step_name, sqlite_result.response_bodies[step_name]
        )
        if pg_normalized != sqlite_normalized:
            diffs = snapshot.diff_json(
                pg_normalized, sqlite_normalized, request_id=step_name
            )
            rendered = "\n".join(entry.render() for entry in diffs[:10])
            raise CheckFailure(
                f"create response body differs for step {step_name!r}:\n{rendered}"
            )
        if pg_formats != sqlite_formats:
            differing = sorted(
                key
                for key in set(pg_formats) | set(sqlite_formats)
                if pg_formats.get(key) != sqlite_formats.get(key)
            )
            raise CheckFailure(
                f"timestamp format signatures differ for step {step_name!r}: "
                f"pg={pg_formats.get(differing[0]) if differing else None!r} "
                f"sqlite={sqlite_formats.get(differing[0]) if differing else None!r} "
                f"paths={differing[:5]!r}"
            )
        response_bodies_compared += 1
    allowlist = [
        {
            "table": "identities",
            "column": "password_hash",
            "reason": "uniquely salted argon2 hash (random per-engine salt)",
        },
        {
            "table": "sessions",
            "column": "id",
            "reason": "engine-minted session UUID natural-keyed by identity + creation order",
        },
        {
            "table": "sessions",
            "column": "session_token_hash",
            "reason": "sha256 of random session token (natural-keyed by session row)",
        },
        {
            "table": "api_keys",
            "column": "token_hash",
            "reason": "sha256 of random API key token",
        },
        {
            "table": "api_keys",
            "column": "token_hint",
            "reason": "18-char prefix of random API key token",
        },
        {
            "table": "*",
            "column": "timestamps",
            "reason": "engine-minted timestamps masked on all non-seed rows (nutrients seed compared by code over domain columns)",
        },
    ]
    allowed_empty_allowlist = {
        f"{entry['table']}.{entry['column']}" for entry in allowlist
    }
    for extra_entry in extra_allowlist:
        if not isinstance(extra_entry, str) or extra_entry not in allowed_empty_allowlist:
            raise CheckFailure(
                f"extra/unmatched empty-run allowlist entries: {list(extra_allowlist)!r}"
            )
        raise CheckFailure(
            f"extra/unmatched empty-run allowlist entries: duplicate/unneeded "
            f"{extra_entry!r}"
        )
    return {
        "tables": tables_report,
        "allowlist": allowlist,
        "timestamp_columns_masked": pg_meta["timestamp_columns_masked"],
        "steps_executed": len(pg_result.executed_steps),
        "skipped_sql_steps": list(pg_result.skipped_sql_steps),
        "ledger_keys": len(pg_result.ledger),
        "response_bodies_compared": response_bodies_compared,
        "counts_equal": True,
        "checksums_equal": True,
    }


def prepare_empty_run(ctx: Phase6Context) -> dict[str, Any]:
    if "empty_run" in ctx.cache:
        return ctx.cache["empty_run"]
    pg_binary, sqlite_binary = build_backend_binaries(ctx)
    manifest = json.loads(ctx.manifest_path.read_text(encoding="utf-8"))
    seed_value = manifest.get("provenance", {}).get("seed")
    _require(isinstance(seed_value, str) and seed_value, "manifest missing seed")
    plan = rewrite_empty_plan_globals(copy.deepcopy(seed.build_plan(seed_value)))
    http_steps = [step for step in plan if not step.is_sql]
    for step in http_steps:
        _require(step.expect_status is not None, f"HTTP step {step.name!r} lacks expect_status")
    _require(http_steps, "empty plan has no HTTP steps")

    # Reset validation DB to an empty migrated Postgres database.
    seed.reset_validation_database(ctx.validation_url)
    seed.run_migrations(ctx.validation_url)
    pg_initial = {
        table: int(
            run_psql(
                ctx.validation_url,
                f"SELECT count(*) FROM {migrate.quote_ident(table)};",
                readonly=True,
            ).strip()
        )
        for table in APP_TABLES
    }
    _require(
        pg_initial["nutrients"] == 26 and pg_initial["units"] == 12,
        f"PG empty migrated seed rows unexpected: nutrients={pg_initial['nutrients']} units={pg_initial['units']}",
    )
    non_seed_nonempty = [
        table
        for table in APP_TABLES
        if table not in ("nutrients", "units") and pg_initial[table] != 0
    ]
    _require(not non_seed_nonempty, f"PG empty database not empty: {non_seed_nonempty}")

    empty_sqlite_raw = ctx.temp_root / "empty.db"
    sqlite_apply_migrations(empty_sqlite_raw)

    pg_log = ctx.temp_root / "logs" / "empty-pg.log"
    pg_backend = Phase6Backend(
        pg_binary, ctx.validation_url, ctx.pg_backend_url, log_path=pg_log
    )
    pg_started = _utc_now()
    pg_started_finished = pg_started
    primary_exc: BaseException | None = None
    try:
        pg_backend.start()
        pg_result = seed.execute_http_plan(
            plan, backend_url=ctx.pg_backend_url
        )
    except BaseException as exc:
        primary_exc = exc
        raise
    finally:
        pg_started_finished = _utc_now()
        stop_errors = stop_backends(pg_backend)
        if primary_exc is None and stop_errors:
            raise stop_errors[0]
    pg_result.executed_steps = list(pg_result.executed_steps)
    _require(
        pg_result.executed_steps == [step.name for step in http_steps],
        "PG empty run did not execute every HTTP plan step",
    )
    _require(
        pg_result.skipped_sql_steps == [step.name for step in plan if step.is_sql],
        "PG empty run skipped SQL steps do not match plan",
    )

    sqlite_log = ctx.temp_root / "logs" / "empty-sqlite.log"
    sqlite_backend = Phase6Backend(
        sqlite_binary,
        sqlite_url(empty_sqlite_raw),
        ctx.sqlite_backend_url,
        log_path=sqlite_log,
    )
    sqlite_started = _utc_now()
    sqlite_finished = sqlite_started
    primary_exc_sqlite: BaseException | None = None
    try:
        sqlite_backend.start()
        sqlite_result = seed.execute_http_plan(
            plan, backend_url=ctx.sqlite_backend_url
        )
    except BaseException as exc:
        primary_exc_sqlite = exc
        raise
    finally:
        sqlite_finished = _utc_now()
        stop_errors_sqlite = stop_backends(sqlite_backend)
        if primary_exc_sqlite is None and stop_errors_sqlite:
            raise stop_errors_sqlite[0]
    _require(
        sqlite_result.executed_steps == [step.name for step in http_steps],
        "SQLite empty run did not execute every HTTP plan step",
    )
    _require(
        sqlite_result.skipped_sql_steps == [step.name for step in plan if step.is_sql],
        "SQLite empty run skipped SQL steps do not match plan",
    )
    # The stopped WAL file may still hold the tail of the run; checkpoint and
    # copy so every reader (and mutation copies) sees one self-contained file.
    empty_sqlite = checkpoint_and_copy_sqlite(
        empty_sqlite_raw, ctx.temp_root / "empty-checkpointed.db"
    )
    empty_pg_sqlite = ctx.temp_root / "empty-pg.sqlite"
    migrate_report = migrate_validation_to(ctx, empty_pg_sqlite, with_manifest=False)
    comparison = compare_empty_databases(
        pg_sqlite=empty_pg_sqlite,
        sqlite_sqlite=empty_sqlite,
        pg_result=pg_result,
        sqlite_result=sqlite_result,
        manifest=manifest,
        pg_window=(pg_started - timedelta(seconds=10), pg_started_finished + timedelta(seconds=10)),
        sqlite_window=(sqlite_started - timedelta(seconds=10), sqlite_finished + timedelta(seconds=10)),
    )
    result = {
        "plan": plan,
        "pg_result": pg_result,
        "sqlite_result": sqlite_result,
        "empty_sqlite": empty_sqlite,
        "empty_pg_sqlite": empty_pg_sqlite,
        "migrate_report": migrate_report,
        "comparison": comparison,
        "pg_window": (pg_started, pg_started_finished),
        "sqlite_window": (sqlite_started, sqlite_finished),
    }
    ctx.cache["empty_run"] = result
    return result


def check_empty_generator_parity(ctx: Phase6Context) -> str:
    run = prepare_empty_run(ctx)
    comparison = run["comparison"]
    counts = ", ".join(
        f"{table}={comparison['tables'][table]['row_count']}"
        for table in APP_TABLES
    )
    return (
        f"{comparison['steps_executed']} HTTP steps; {comparison['ledger_keys']} response ids; "
        f"{comparison.get('response_bodies_compared', 0)} create response bodies equal; "
        f"24 tables equal; nutrients seed rows compared by code over domain columns; "
        f"counts: {counts}"
    )


# ─── CLI context and cleanup ─────────────────────────────────────────────────


def _build_context() -> Phase6Context:
    validation_url = os.environ.get("CALCO_VALIDATION_DB_URL", DEFAULT_VALIDATION_DB_URL)
    dev_url = os.environ.get("CALCO_DEV_DB_URL", DEFAULT_DEV_DB_URL)
    require_validation_target(validation_url)
    require_dev_source(dev_url)
    pg_backend = require_validation_backend(
        os.environ.get("CALCO_PHASE6_PG_BACKEND_URL", PG_BACKEND_URL)
    )
    sqlite_backend = require_validation_backend(
        os.environ.get("CALCO_PHASE6_SQLITE_BACKEND_URL", SQLITE_BACKEND_URL)
    )
    if sqlite_backend != SQLITE_BACKEND_URL:
        raise CheckFailure(
            f"SQLite backend URL must be {SQLITE_BACKEND_URL}, got {sqlite_backend}"
        )
    temp_root = Path(tempfile.mkdtemp(prefix="calco-phase6-", dir="/tmp"))
    return Phase6Context(
        validation_url=validation_url,
        dev_url=dev_url,
        pg_backend_url=pg_backend,
        sqlite_backend_url=sqlite_backend,
        golden_dir=Path(os.environ.get("CALCO_VALIDATION_GOLDEN_DIR", str(DEFAULT_GOLDEN_DIR))),
        manifest_path=Path(os.environ.get("CALCO_VALIDATION_MANIFEST", str(DEFAULT_MANIFEST))),
        dump_path=Path(os.environ.get("CALCO_VALIDATION_DUMP", str(DEFAULT_DUMP))),
        seed_refs_path=Path(os.environ.get("CALCO_VALIDATION_REFS", str(DEFAULT_SEED_REFS))),
        temp_root=temp_root,
    )


def _cleanup_temp_root(ctx: Phase6Context) -> None:
    """Verify both fixed ports are closed and remove temp root (fail loudly)."""
    require_port_closed(ctx.pg_backend_url)
    require_port_closed(ctx.sqlite_backend_url)
    if ctx.temp_root.exists():
        # No ignore_errors: a failed removal must surface as cleanup failure.
        shutil.rmtree(ctx.temp_root)


def _build_report(ctx: Phase6Context, names: Sequence[str], failures: Sequence[str]) -> dict[str, Any]:
    """Collect detailed results from the cached check artifacts for reporting."""
    report: dict[str, Any] = {
        "checks_run": list(names),
        "failures": list(failures),
        "temp_root": str(ctx.temp_root),
    }
    captures = ctx.cache.get("golden_captures")
    if captures is not None:
        dir_a: Path = captures["dir_a"]
        dir_b: Path = captures["dir_b"]
        request_files = sorted(p.name for p in dir_a.iterdir() if p.is_file())
        report["golden_snapshot"] = {
            "request_count": len(captures["index_a"]["requests"]),
            "files": len(request_files),
            "diffs_golden_vs_a": snapshot.diff_directories(ctx.golden_dir, dir_a),
            "diffs_golden_vs_b": snapshot.diff_directories(ctx.golden_dir, dir_b),
            "captures_byte_identical": all(
                (dir_a / name).read_bytes() == (dir_b / name).read_bytes()
                for name in request_files
            ),
            "migrate_report_clean": captures["migrate_report"].get("clean"),
            "migrate_failures": captures["migrate_report"].get("failures"),
            "migrate_counts": {
                table: captures["migrate_report"].get("tables", {}).get(table, {}).get("row_count")
                for table in APP_TABLES
            },
            "migrate_checksums": {
                table: captures["migrate_report"].get("tables", {}).get(table, {}).get("checksum")
                for table in APP_TABLES
            },
        }
    workflow = ctx.cache.get("write_workflow")
    if workflow is not None:
        pg_result: WriteRoundResult = workflow["pg_result"]
        sqlite_result: WriteRoundResult = workflow["sqlite_result"]
        audit_summary = {
            "pg": _audit_write_capture(
                workflow["pg_capture"],
                build_write_round_specs(
                    workflow["refs"], pg_result, today_utc=workflow["today_utc"]
                ),
                pg_result,
            ),
            "sqlite": _audit_write_capture(
                workflow["sqlite_capture"],
                build_write_round_specs(
                    workflow["refs"], sqlite_result, today_utc=workflow["today_utc"]
                ),
                sqlite_result,
            ),
        }
        safe_side_effects = {
            key: value
            for key, value in pg_result.side_effects.items()
            if key not in ("api_key_tokens", "api_key_token_hints")
        }
        report["write_round"] = {
            "today_utc": workflow["today_utc"],
            "pg_steps": len(pg_result.steps),
            "sqlite_steps": len(sqlite_result.steps),
            "pg_ledger_entries": len(pg_result.ledger),
            "sqlite_ledger_entries": len(sqlite_result.ledger),
            "side_effects": safe_side_effects,
            "capture_audit": audit_summary,
            "db_parity": workflow["db_parity"],
            "postwrite_migrate_clean": workflow["postwrite_migrate_report"].get("clean"),
            "postwrite_migrate_failures": workflow["postwrite_migrate_report"].get("failures"),
        }
    empty_run = ctx.cache.get("empty_run")
    if empty_run is not None:
        report["empty_run"] = {
            "comparison": empty_run["comparison"],
            "migrate_report_clean": empty_run["migrate_report"].get("clean"),
            "migrate_report_failures": empty_run["migrate_report"].get("failures"),
            "http_plan_steps": len([step for step in empty_run["plan"] if not step.is_sql]),
            "sql_plan_steps": len([step for step in empty_run["plan"] if step.is_sql]),
        }
    return report


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run Phase 6 SQLite-switch after-checks.")
    parser.add_argument("--only", choices=CHECK_NAMES, default=None)
    parser.add_argument(
        "--report-json",
        default=None,
        help="optional path to write detailed check results (checksums, allowlist, counts)",
    )
    args = parser.parse_args(argv)

    def _signal_handler(signum: int, _frame: Any) -> None:
        raise KeyboardInterrupt(
            f"received signal {signum}; stopping backends and restoring calco_validation "
            "(if restore fails, run `just validation-load`)"
        )

    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, _signal_handler)
    try:
        ctx = _build_context()
    except Exception as exc:
        print(f"FAIL context: {exc}", file=sys.stderr)
        return 2
    names = [args.only] if args.only else list(CHECK_NAMES)
    failures: list[str] = []
    try:
        ctx.dev_before_snapshot = dev_content_snapshot(ctx.dev_url)
    except Exception as exc:
        print(f"FAIL dev_db_snapshot_before: {exc}")
        shutil.rmtree(ctx.temp_root, ignore_errors=True)
        return 1
    try:
        try:
            for name in names:
                try:
                    detail = CHECK_FUNCTIONS[name](ctx)
                except Exception as exc:  # noqa: BLE001 - report every failure
                    failures.append(name)
                    print(f"FAIL {name}: {exc}")
                else:
                    print(f"PASS {name}: {detail}")
        except KeyboardInterrupt as exc:
            failures.append("interrupted")
            print(f"FAIL interrupted: {exc}")
        if args.report_json:
            try:
                report_path = Path(args.report_json)
                report_path.parent.mkdir(parents=True, exist_ok=True)
                report_path.write_text(
                    json.dumps(_build_report(ctx, names, failures), indent=2, sort_keys=True)
                    + "\n",
                    encoding="utf-8",
                )
                print(f"report written: {report_path}")
            except Exception as exc:  # noqa: BLE001 - report failure is a check failure
                failures.append("report_json")
                print(f"FAIL report_json: {exc}")
    finally:
        for stop_error in _stop_active_backends():
            failures.append("cleanup")
            print(f"FAIL cleanup: stopping active backend: {stop_error}")
        try:
            after_dev = dev_content_snapshot(ctx.dev_url)
            if after_dev != ctx.dev_before_snapshot:
                changed = [
                    table
                    for table in sorted(set(after_dev) | set(ctx.dev_before_snapshot))
                    if after_dev.get(table) != ctx.dev_before_snapshot.get(table)
                ]
                failures.append("dev_db_row_counts_unchanged")
                print(f"FAIL dev_db_row_counts_unchanged: dev database changed: {changed}")
            else:
                print(f"PASS dev_db_row_counts_unchanged: {len(after_dev)} tables unchanged")
        except Exception as exc:  # noqa: BLE001
            failures.append("dev_db_row_counts_unchanged")
            print(f"FAIL dev_db_row_counts_unchanged: {exc}")
        try:
            restore_golden_and_verify(ctx)
            print("PASS validation_restored: just validation-load + manifest match")
        except Exception as exc:  # noqa: BLE001
            failures.append("validation_restored")
            print(
                f"FAIL validation_restored: {exc}; recover manually with `just validation-load`"
            )
        try:
            _cleanup_temp_root(ctx)
            print("PASS cleanup: ports closed; temp dir deleted")
        except Exception as exc:  # noqa: BLE001
            failures.append("cleanup")
            print(f"FAIL cleanup: {exc}")
    if failures:
        print(f"\n{len(failures)} check(s) failed: {', '.join(failures)}")
        return 1
    print(f"\nAll {len(names)} check(s) passed.")
    return 0


CHECK_FUNCTIONS: dict[str, Callable[[Phase6Context], str]] = {
    "sqlite_golden_snapshot_parity": check_sqlite_golden_snapshot_parity,
    "sqlite_golden_snapshot_determinism": check_sqlite_golden_snapshot_determinism,
    "write_round_api_diff": check_write_round_api_diff,
    "write_round_db_parity": check_write_round_db_parity,
    "empty_generator_parity": check_empty_generator_parity,
}

if __name__ == "__main__":
    raise SystemExit(main())
