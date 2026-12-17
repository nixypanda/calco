#!/usr/bin/env python3
"""Read-only API parity capture for the Phase 9 cutover.

The parity step builds disposable copies of the restored production database
(with deterministic scratch auth fixtures), derives a deterministic read-only
request list from the restored data, captures normalized API responses on the
Postgres and SQLite backends, and requires empty diffs plus byte-identical
SQLite recaptures. It never touches production ``calco``.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from collections import Counter
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence
from zoneinfo import ZoneInfo

TOOL_DIR = Path(__file__).resolve().parent
if str(TOOL_DIR) not in sys.path:
    sys.path.insert(0, str(TOOL_DIR))

import api_snapshot as snapshot  # noqa: E402
from parity_requests import (  # noqa: E402
    ParityRequestError,
    SEED as PARITY_REQUEST_SEED,
    build_request_list,
)
from db_guard import (  # noqa: E402
    CUTOVER_PARITY_DATABASES,
    CUTOVER_RESTORE_DATABASE,
    DbGuardError,
    require_cutover_target_url,
    require_migration_source,
    url_with_database,
)

PARITY_PG_DATABASE = CUTOVER_PARITY_DATABASES[0]
PARITY_PG_URL_DEFAULT_ERROR = "calco_parity_pg"
PG_BASE_URL = "http://127.0.0.1:3101"
SQLITE_BASE_URL = "http://127.0.0.1:3102"
PG_PORT = 3101
SQLITE_PORT = 3102

API_KEY_TOKEN = "calco_pat_CUTOVER_PARITY_READ_KEY_00000001"
USER_SESSION_TOKEN = "cutover-parity-user-session-token-00000001"
ADMIN_SESSION_TOKEN = "cutover-parity-admin-session-token-00000001"
API_KEY_ID = str(uuid.uuid5(uuid.NAMESPACE_URL, "calco-cutover-parity-api-key"))
USER_SESSION_ID = str(uuid.uuid5(uuid.NAMESPACE_URL, "calco-cutover-parity-user-session"))
ADMIN_SESSION_ID = str(uuid.uuid5(uuid.NAMESPACE_URL, "calco-cutover-parity-admin-session"))
SCRATCH_TIMESTAMP = "2026-12-17T09:00:00.000000Z"
FUTURE_LAST_USED = "2030-01-01T00:00:00.000000Z"
FUTURE_EXPIRES = "2036-01-01T00:00:00.000000Z"
UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")


class ParityError(RuntimeError):
    """Fail-closed parity gate error."""


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _sha256_token(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def _port_open(host: str, port: int) -> bool:
    # Connect catches a live listener; the SO_REUSEADDR bind fallback catches a
    # listener whose accept backlog is full while allowing TIME_WAIT sockets.
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.settimeout(0.3)
        if sock.connect_ex((host, port)) == 0:
            return True
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind((host, port))
        except OSError:
            return True
        return False


def require_port_free(port: int) -> None:
    if port == 3001:
        raise ParityError("refusing port 3001")
    if _port_open("127.0.0.1", port):
        raise ParityError(f"port {port} is already in use; refusing to start backend")


def wait_port_closed(port: int, timeout: float = 10.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if not _port_open("127.0.0.1", port):
            return
        time.sleep(0.05)
    raise ParityError(f"port {port} is still open after backend stop")


def psql_json(runner: Any, url: str, sql: str, *, readonly: bool = True) -> list[dict[str, Any]]:
    wrapped = (
        "SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)::text "
        f"FROM ({sql.strip().rstrip(';')}) AS t"
    )
    env = {"PGCLIENTENCODING": "UTF8"}
    if readonly:
        env["PGOPTIONS"] = "-c default_transaction_read_only=on"
    result = runner.run(
        [
            "psql",
            url,
            "-X",
            "-q",
            "-A",
            "-t",
            "-v",
            "ON_ERROR_STOP=1",
            "-c",
            wrapped,
        ],
        capture=True,
        env_extra=env,
    )
    output = result.stdout.strip()
    if not output:
        return []
    try:
        rows = json.loads(output)
    except json.JSONDecodeError as exc:
        raise ParityError(f"psql returned invalid JSON: {exc}") from exc
    if not isinstance(rows, list):
        raise ParityError("psql JSON query did not return a list")
    return rows


def psql_scalar(runner: Any, url: str, sql: str, *, readonly: bool = True) -> str:
    env = {"PGCLIENTENCODING": "UTF8"}
    if readonly:
        env["PGOPTIONS"] = "-c default_transaction_read_only=on"
    result = runner.run(
        [
            "psql",
            url,
            "-X",
            "-q",
            "-A",
            "-t",
            "-v",
            "ON_ERROR_STOP=1",
            "-c",
            sql,
        ],
        capture=True,
        env_extra=env,
    )
    return result.stdout.strip()


def _validate_uuid(value: str, context: str) -> str:
    normalized = value.lower()
    if not UUID_RE.fullmatch(normalized):
        raise ParityError(f"invalid UUID in {context}: {value!r}")
    return normalized


def _sql_quote(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def load_seed_identities(runner: Any, restore_url: str) -> dict[str, Any]:
    users = psql_json(
        runner,
        restore_url,
        "SELECT i.id::text AS identity_id, i.username, i.role, i.status, "
        "i.session_security_stamp::text AS session_security_stamp, "
        "p.id::text AS profile_id, p.display_name "
        "FROM identities i JOIN user_profiles p ON p.identity_id = i.id "
        "WHERE i.status = 'active' AND i.role = 'user' "
        "ORDER BY i.username, i.id",
    )
    admins = psql_json(
        runner,
        restore_url,
        "SELECT id::text AS identity_id, username, role, status, "
        "session_security_stamp::text AS session_security_stamp "
        "FROM identities WHERE status = 'active' AND role = 'admin' "
        "ORDER BY username, id",
    )
    if not users:
        raise ParityError("restored database has no active profiled user for API parity")
    if not admins:
        raise ParityError("restored database has no active admin for API parity")
    user = users[0]
    admin = admins[0]
    for entry, label in ((user, "user"), (admin, "admin")):
        entry["identity_id"] = _validate_uuid(entry["identity_id"], f"{label} identity")
        entry["session_security_stamp"] = _validate_uuid(
            entry["session_security_stamp"], f"{label} security stamp"
        )
    user["profile_id"] = _validate_uuid(user["profile_id"], "user profile")
    return {"user": user, "admin": admin}


def build_fixtures(seed: Mapping[str, Any]) -> dict[str, Any]:
    user = dict(seed["user"])
    admin = dict(seed["admin"])
    return {
        "user": user,
        "admin": admin,
        "api_key": {
            "id": API_KEY_ID,
            "identity_id": user["identity_id"],
            "identity_security_stamp": user["session_security_stamp"],
            "name": "cutover-parity-read",
            "token": API_KEY_TOKEN,
            "token_hash": _sha256_token(API_KEY_TOKEN),
            "token_hint": API_KEY_TOKEN[:18],
            "scope": "read",
            "created_at": SCRATCH_TIMESTAMP,
            "last_used_at": FUTURE_LAST_USED,
            "expires_at": None,
            "revoked_at": None,
        },
        "user_session": {
            "id": USER_SESSION_ID,
            "identity_id": user["identity_id"],
            "identity_security_stamp": user["session_security_stamp"],
            "token": USER_SESSION_TOKEN,
            "token_hash": _sha256_token(USER_SESSION_TOKEN),
            "created_at": SCRATCH_TIMESTAMP,
            "last_seen_at": FUTURE_LAST_USED,
            "expires_at": FUTURE_EXPIRES,
            "revoked_at": None,
        },
        "admin_session": {
            "id": ADMIN_SESSION_ID,
            "identity_id": admin["identity_id"],
            "identity_security_stamp": admin["session_security_stamp"],
            "token": ADMIN_SESSION_TOKEN,
            "token_hash": _sha256_token(ADMIN_SESSION_TOKEN),
            "created_at": SCRATCH_TIMESTAMP,
            "last_seen_at": FUTURE_LAST_USED,
            "expires_at": FUTURE_EXPIRES,
            "revoked_at": None,
        },
    }


def inject_fixtures(runner: Any, parity_url: str, fixtures: Mapping[str, Any]) -> None:
    require_cutover_target_url(
        parity_url, allowed=(PARITY_PG_DATABASE,), role="parity scratch"
    )
    key = fixtures["api_key"]
    sql = (
        "INSERT INTO api_keys (id, identity_id, identity_security_stamp, name, "
        "token_hash, token_hint, scope, created_at, last_used_at, expires_at, revoked_at) "
        f"VALUES ({_sql_quote(key['id'])}::uuid, {_sql_quote(key['identity_id'])}::uuid, "
        f"{_sql_quote(key['identity_security_stamp'])}::uuid, {_sql_quote(key['name'])}, "
        f"{_sql_quote(key['token_hash'])}, {_sql_quote(key['token_hint'])}, "
        f"{_sql_quote(key['scope'])}, {_sql_quote(key['created_at'])}::timestamptz, "
        f"{_sql_quote(key['last_used_at'])}::timestamptz, NULL, NULL)"
    )
    psql_scalar(runner, parity_url, sql, readonly=False)
    for sess in (fixtures["user_session"], fixtures["admin_session"]):
        session_sql = (
            "INSERT INTO sessions (id, identity_id, session_token_hash, created_at, "
            "last_seen_at, expires_at, revoked_at, identity_security_stamp) "
            f"VALUES ({_sql_quote(sess['id'])}::uuid, {_sql_quote(sess['identity_id'])}::uuid, "
            f"{_sql_quote(sess['token_hash'])}, {_sql_quote(sess['created_at'])}::timestamptz, "
            f"{_sql_quote(sess['last_seen_at'])}::timestamptz, "
            f"{_sql_quote(sess['expires_at'])}::timestamptz, NULL, "
            f"{_sql_quote(sess['identity_security_stamp'])}::uuid)"
        )
        psql_scalar(runner, parity_url, session_sql, readonly=False)
    # Verify both fixture rows read back from the disposable copy.
    count = psql_scalar(
        runner,
        parity_url,
        "SELECT count(*) FROM api_keys WHERE id = "
        f"{_sql_quote(key['id'])}::uuid AND token_hash = {_sql_quote(key['token_hash'])}",
    )
    if count != "1":
        raise ParityError("scratch API key fixture verification failed")
    sess_count = psql_scalar(
        runner,
        parity_url,
        "SELECT count(*) FROM sessions WHERE id IN ("
        f"{_sql_quote(fixtures['user_session']['id'])}::uuid, "
        f"{_sql_quote(fixtures['admin_session']['id'])}::uuid)",
    )
    if sess_count != "2":
        raise ParityError("scratch session fixtures verification failed")


def _http_request(
    url: str, method: str, headers: Mapping[str, str], body: Any
) -> tuple[int, Any, bytes]:
    request_headers = dict(headers)
    data = None
    if body is not None:
        data = json.dumps(body, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        request_headers.setdefault("Content-Type", "application/json")
    request = urllib.request.Request(url, data=data, headers=request_headers, method=method)
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.status, response.headers, response.read()
    except urllib.error.HTTPError as error:
        try:
            raw = error.read()
        except Exception:
            raw = b""
        return error.code, error.headers, raw


def _validate_mcp(entry: Mapping[str, Any], body: Any) -> None:
    kind = entry.get("mcp_kind")
    if kind is None:
        return
    if not isinstance(body, dict) or body.get("jsonrpc") != "2.0":
        raise ParityError(f"{entry['id']}: malformed MCP JSON-RPC response")
    if "error" in body:
        raise ParityError(f"{entry['id']}: MCP JSON-RPC error")
    result = body.get("result")
    if kind == "tools/list":
        if not isinstance(result, dict) or not isinstance(result.get("tools"), list) or not result["tools"]:
            raise ParityError(f"{entry['id']}: MCP tools/list missing tools")
    elif result is None or (isinstance(result, dict) and result.get("isError") is True):
        raise ParityError(f"{entry['id']}: MCP tools/call failed")


def capture_snapshot(
    base_url: str,
    requests: Sequence[Mapping[str, Any]],
    fixtures: Mapping[str, Any],
    out_dir: Path,
) -> dict[str, Any]:
    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True, mode=0o700)
    status_counts: dict[str, int] = {}
    output_files: dict[str, str] = {}
    index_requests: list[dict[str, Any]] = []
    for entry in requests:
        req_id = entry["id"]
        auth = entry["auth"]
        headers = {"Accept": "application/json"}
        if auth == "api_key":
            headers["Authorization"] = f"Bearer {fixtures['api_key']['token']}"
        elif auth == "user_session":
            headers["Cookie"] = f"calco_session={fixtures['user_session']['token']}"
        elif auth == "admin_session":
            headers["Cookie"] = f"calco_session={fixtures['admin_session']['token']}"
        elif auth != "anonymous":
            raise ParityError(f"unknown parity auth mode: {auth!r}")
        if entry.get("mcp_kind") is not None:
            headers["Accept"] = "application/json, text/event-stream"
        status, _response_headers, raw = _http_request(
            base_url + entry["path"], entry["method"], headers, entry.get("body")
        )
        status_counts[str(status)] = status_counts.get(str(status), 0) + 1
        if status >= 500:
            raise ParityError(f"{req_id}: server error status {status}")
        if status != entry["expected_status"]:
            raise ParityError(
                f"{req_id}: expected status {entry['expected_status']}, got {status}"
            )
        parsed: Any = None
        if raw and raw.strip():
            try:
                parsed = json.loads(raw.decode("utf-8"))
            except Exception as exc:
                raise ParityError(f"{req_id}: response is not JSON: {exc}") from exc
        if entry.get("mcp_kind") is not None:
            parsed = snapshot.parse_mcp_content_text(parsed)
            _validate_mcp(entry, parsed)
        try:
            normalized = snapshot.normalize_body(parsed, entry.get("masks", ()))
        except snapshot.NormalizationError as exc:
            raise ParityError(f"{req_id}: normalization failed: {exc}") from exc
        output_files[f"{req_id}.json"] = snapshot.serialize_pretty(
            {"body": normalized, "status": status}
        )
        index_requests.append(
            {
                "id": req_id,
                "category": entry.get("category", "uncategorized"),
                "description": entry.get("description", req_id),
                "user": entry.get("user"),
                "method": entry["method"],
                "path": entry["path"],
                "auth": auth,
                "body": entry.get("body"),
                "masks": list(entry.get("masks", ())),
                "expected_status": entry["expected_status"],
                "file": f"{req_id}.json",
                "status": status,
                "mcp_kind": entry.get("mcp_kind"),
            }
        )
    index = {
        "format_version": 1,
        "mask_allowlist": {
            entry["id"]: list(entry.get("masks", ()))
            for entry in requests
            if entry.get("masks")
        },
        "requests": index_requests,
    }
    for filename, text in output_files.items():
        path = out_dir / filename
        path.write_text(text, encoding="utf-8")
        os.chmod(path, 0o600)
    index_path = out_dir / "index.json"
    index_path.write_text(snapshot.serialize_pretty(index), encoding="utf-8")
    os.chmod(index_path, 0o600)
    return {"status_counts": status_counts, "request_count": len(requests)}


class _Backend:
    def __init__(self, binary: Path, port: int, database_url: str, log_path: Path):
        self.binary = binary
        self.port = port
        self.database_url = database_url
        self.log_path = log_path
        self.proc: subprocess.Popen[bytes] | None = None
        self.log_handle = None

    @property
    def base_url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def _healthy(self) -> bool:
        try:
            with urllib.request.urlopen(f"{self.base_url}/api/health", timeout=1.0) as resp:
                return resp.status == 200 and resp.read().strip() == b"ok"
        except Exception:
            return False

    def start(self, timeout: float = 60.0) -> None:
        if self.proc is not None and self.proc.poll() is None:
            return
        if not self.binary.is_file():
            raise ParityError(f"backend binary missing: {self.binary}")
        require_port_free(self.port)
        env = os.environ.copy()
        env.pop("CALCO_CONFIG_FILE", None)
        env.pop("DATABASE_URL", None)
        env.update(
            {
                "DATABASE_URL": self.database_url,
                "APP_HOST": "127.0.0.1",
                "APP_PORT": str(self.port),
                "SESSION_COOKIE_NAME": "calco_session",
                "SESSION_COOKIE_SECURE": "false",
                "SESSION_TTL_SECONDS": "604800",
                "MCP_ALLOWED_HOSTS": (
                    "127.0.0.1:3101,localhost:3101,127.0.0.1:3102,localhost:3102"
                ),
                "RUST_LOG": os.environ.get("RUST_LOG", "warn"),
            }
        )
        self.log_path.parent.mkdir(parents=True, exist_ok=True)
        self.log_handle = open(self.log_path, "ab")
        os.chmod(self.log_path, 0o600)
        self.proc = subprocess.Popen(
            [str(self.binary)],
            env=env,
            stdout=self.log_handle,
            stderr=subprocess.STDOUT,
        )
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                raise ParityError(
                    f"backend on port {self.port} exited early with status {self.proc.returncode}"
                )
            if self._healthy():
                return
            time.sleep(0.1)
        self.stop()
        raise ParityError(f"backend on port {self.port} did not become healthy")

    def stop(self) -> None:
        try:
            if self.proc is not None:
                if self.proc.poll() is None:
                    self.proc.terminate()
                    try:
                        self.proc.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        self.proc.kill()
                        self.proc.wait(timeout=10)
                self.proc = None
            if self.log_handle is not None:
                self.log_handle.close()
                self.log_handle = None
        finally:
            wait_port_closed(self.port)


def enforce_parity_gates(
    pg_snapshot: Path,
    sqlite_snapshot1: Path,
    sqlite_snapshot2: Path,
    diff_path: Path,
) -> None:
    """Fail closed on any PG/SQLite diff or non-deterministic SQLite recapture."""
    diff_lines = snapshot.diff_directories(pg_snapshot, sqlite_snapshot1)
    diff_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    diff_path.write_text("".join(line + "\n" for line in diff_lines), encoding="utf-8")
    os.chmod(diff_path, 0o600)
    if diff_lines:
        raise ParityError(
            f"parity API diff is not empty ({len(diff_lines)} line(s)); see {diff_path}"
        )
    determinism_lines = snapshot.diff_directories(sqlite_snapshot1, sqlite_snapshot2)
    if determinism_lines:
        raise ParityError(
            f"SQLite parity recapture is not deterministic ({len(determinism_lines)} line(s))"
        )
    files1 = sorted(p.name for p in sqlite_snapshot1.iterdir() if p.is_file())
    files2 = sorted(p.name for p in sqlite_snapshot2.iterdir() if p.is_file())
    if files1 != files2:
        raise ParityError("SQLite parity recapture file lists differ")
    for name in files1:
        if (sqlite_snapshot1 / name).read_bytes() != (sqlite_snapshot2 / name).read_bytes():
            raise ParityError(f"SQLite parity recapture is not byte-identical: {name}")


def run_parity(
    *,
    runner: Any,
    pg_maintenance_url: str,
    restore_db: str,
    pg_url: str,
    work_dir: Path,
    pg_backend: Path,
    sqlite_backend: Path,
    sqlite_migrations_dir: Path,
    python: str,
    migrate_script: Path,
) -> dict[str, Any]:
    """Run the fail-closed parity gates and return a sanitized report."""
    require_cutover_target_url(
        pg_url, allowed=(CUTOVER_RESTORE_DATABASE,), role="restore source"
    )
    require_cutover_target_url(
        pg_maintenance_url, allowed=("postgres",), role="maintenance"
    )
    if restore_db != CUTOVER_RESTORE_DATABASE:
        raise ParityError(f"unexpected restore database: {restore_db!r}")
    pg_maintenance_url = str(pg_maintenance_url)
    parity_url = url_with_database(pg_maintenance_url, PARITY_PG_DATABASE)
    require_cutover_target_url(
        parity_url, allowed=(PARITY_PG_DATABASE,), role="parity scratch"
    )
    parity_dir = work_dir / "parity"
    parity_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
    os.chmod(parity_dir, 0o700)
    logs_dir = parity_dir / "logs"
    logs_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
    sqlite_base = parity_dir / "sqlite-base.db"
    sqlite_run1 = parity_dir / "sqlite-run1.db"
    sqlite_run2 = parity_dir / "sqlite-run2.db"
    snapshots_dir = parity_dir / "snapshots"
    snapshots_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
    os.chmod(snapshots_dir, 0o700)

    def run_psql_write(url: str, sql: str) -> str:
        return psql_scalar(runner, url, sql, readonly=False)

    def run_psql_read(url: str, sql: str) -> str:
        return psql_scalar(runner, url, sql, readonly=True)

    def psql_children() -> str:
        return run_psql_read(
            pg_maintenance_url,
            f"SELECT count(*) FROM pg_stat_activity WHERE datname = {_sql_quote(PARITY_PG_DATABASE)} "
            "AND pid <> pg_backend_pid()",
        )

    backends: list[_Backend] = []
    cleanup_errors: list[str] = []
    try:
        # Drop/recreate only the disposable parity PG database from the
        # pristine restored copy. calco_prod_restore is never modified.
        exists = run_psql_read(
            pg_maintenance_url,
            f"SELECT 1 FROM pg_database WHERE datname = {_sql_quote(PARITY_PG_DATABASE)}",
        )
        if exists:
            run_psql_write(
                pg_maintenance_url,
                "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
                f"WHERE datname = {_sql_quote(PARITY_PG_DATABASE)} AND pid <> pg_backend_pid()",
            )
            run_psql_write(pg_maintenance_url, f'DROP DATABASE IF EXISTS "{PARITY_PG_DATABASE}"')
        run_psql_write(
            pg_maintenance_url,
            f'CREATE DATABASE "{PARITY_PG_DATABASE}" TEMPLATE "{CUTOVER_RESTORE_DATABASE}"',
        )
        if psql_children() != "0":
            raise ParityError("parity scratch database has unexpected active connections")

        seed = load_seed_identities(runner, parity_url)
        fixtures = build_fixtures(seed)
        inject_fixtures(runner, parity_url, fixtures)

        # Build the deterministic data-derived request list and record it in
        # the work dir. This is the production gate builder (ported from the
        # prod rehearsal: deterministic seed, data-derived requests).
        derivation_path = parity_dir / "request-derivation.json"
        try:
            requests = build_request_list(
                runner, parity_url, fixtures, derivation_path=derivation_path
            )
        except ParityRequestError as exc:
            raise ParityError(f"parity request derivation failed: {exc}") from exc
        if not requests:
            raise ParityError("parity request list is empty")
        category_counts = dict(
            sorted(Counter(entry.get("category", "uncategorized") for entry in requests).items())
        )
        requests_path = parity_dir / "requests.json"
        requests_path.write_text(
            json.dumps(
                {
                    "format_version": 1,
                    "seed": PARITY_REQUEST_SEED,
                    "source_database": CUTOVER_RESTORE_DATABASE,
                    "request_count": len(requests),
                    "category_counts": category_counts,
                    "requests": requests,
                },
                indent=2,
                sort_keys=True,
            )
            + "\n",
            encoding="utf-8",
        )
        os.chmod(requests_path, 0o600)

        # Migrate the fixture-bearing disposable PG copy into SQLite.
        if sqlite_base.exists():
            sqlite_base.unlink()
        report_path = parity_dir / "sqlite-migrate-report.json"
        if report_path.exists():
            report_path.unlink()
        result = runner.run(
            [
                python,
                str(migrate_script),
                "migrate",
                "--allow-source-database",
                PARITY_PG_DATABASE,
                "--source-url",
                parity_url,
                "--target",
                str(sqlite_base),
                "--report",
                str(report_path),
            ],
            capture=True,
        )
        _ = result
        if not sqlite_base.is_file() or not report_path.is_file():
            raise ParityError("parity scratch migration did not produce target/report")
        try:
            report = json.loads(report_path.read_text(encoding="utf-8"))
        except Exception as exc:
            raise ParityError(f"parity scratch migration report unreadable: {exc}") from exc
        if report.get("clean") is not True or report.get("failures") != []:
            raise ParityError("parity scratch migration report is not clean")
        os.chmod(report_path, 0o600)
        for copy_path in (sqlite_run1, sqlite_run2):
            if copy_path.exists():
                copy_path.unlink()
            shutil.copyfile(sqlite_base, copy_path)
            os.chmod(copy_path, 0o600)

        # PG backend on the disposable PG scratch DB (port 3101).
        pg_backend_obj = _Backend(
            pg_backend,
            PG_PORT,
            parity_url,
            logs_dir / "pg-backend.log",
        )
        backends.append(pg_backend_obj)
        pg_backend_obj.start()
        pg_snapshot = snapshots_dir / "api-pg"
        pg_summary = capture_snapshot(pg_backend_obj.base_url, requests, fixtures, pg_snapshot)
        pg_backend_obj.stop()
        backends.remove(pg_backend_obj)

        # SQLite backend on a fresh disposable copy (port 3102).
        sqlite_backend_obj = _Backend(
            sqlite_backend,
            SQLITE_PORT,
            f"sqlite://{sqlite_run1.resolve()}",
            logs_dir / "sqlite-backend.log",
        )
        backends.append(sqlite_backend_obj)
        sqlite_backend_obj.start()
        sqlite_snapshot1 = snapshots_dir / "api-sqlite-1"
        sqlite_summary1 = capture_snapshot(
            sqlite_backend_obj.base_url, requests, fixtures, sqlite_snapshot1
        )
        sqlite_backend_obj.stop()
        backends.remove(sqlite_backend_obj)

        # Determinism: recapture SQLite on another fresh copy.
        sqlite_backend_obj2 = _Backend(
            sqlite_backend,
            SQLITE_PORT,
            f"sqlite://{sqlite_run2.resolve()}",
            logs_dir / "sqlite-backend-run2.log",
        )
        backends.append(sqlite_backend_obj2)
        sqlite_backend_obj2.start()
        sqlite_snapshot2 = snapshots_dir / "api-sqlite-2"
        sqlite_summary2 = capture_snapshot(
            sqlite_backend_obj2.base_url, requests, fixtures, sqlite_snapshot2
        )
        sqlite_backend_obj2.stop()
        backends.remove(sqlite_backend_obj2)

        # Fail closed on any diff or non-deterministic recapture.
        diff_path = parity_dir / "api-diff.txt"
        enforce_parity_gates(pg_snapshot, sqlite_snapshot1, sqlite_snapshot2, diff_path)

        scratch_hashes = [
            fixtures["api_key"]["token_hash"],
            fixtures["user_session"]["token_hash"],
            fixtures["admin_session"]["token_hash"],
        ]
        report = {
            "ok": True,
            "request_count": len(requests),
            "request_seed": PARITY_REQUEST_SEED,
            "category_counts": category_counts,
            "pg_status_counts": pg_summary["status_counts"],
            "sqlite_status_counts": sqlite_summary1["status_counts"],
            "sqlite_recapture_status_counts": sqlite_summary2["status_counts"],
            "diff_count": 0,
            "deterministic": True,
            "requests_file": str(requests_path),
            "snapshots": {
                "pg": str(pg_snapshot),
                "sqlite_run1": str(sqlite_snapshot1),
                "sqlite_run2": str(sqlite_snapshot2),
            },
            "scratch_token_hashes": scratch_hashes,
        }
        report_path_out = parity_dir / "parity-report.json"
        report_path_out.write_text(
            json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8"
        )
        os.chmod(report_path_out, 0o600)
        return report
    finally:
        for backend in list(backends):
            try:
                backend.stop()
            except Exception as exc:  # noqa: BLE001
                cleanup_errors.append(str(exc))
            if backend in backends:
                backends.remove(backend)
        # Remove disposable SQLite copies and the disposable parity PG DB.
        for path in (sqlite_run1, sqlite_run2, sqlite_base):
            for suffix in ("", "-wal", "-shm", "-journal"):
                candidate = Path(str(path) + suffix)
                try:
                    candidate.unlink()
                except FileNotFoundError:
                    pass
        try:
            exists = psql_scalar(
                runner,
                pg_maintenance_url,
                f"SELECT 1 FROM pg_database WHERE datname = {_sql_quote(PARITY_PG_DATABASE)}",
                readonly=True,
            )
            if exists:
                psql_scalar(
                    runner,
                    pg_maintenance_url,
                    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
                    f"WHERE datname = {_sql_quote(PARITY_PG_DATABASE)} AND pid <> pg_backend_pid()",
                    readonly=False,
                )
                psql_scalar(
                    runner,
                    pg_maintenance_url,
                    f'DROP DATABASE IF EXISTS "{PARITY_PG_DATABASE}"',
                    readonly=False,
                )
        except Exception as exc:  # noqa: BLE001
            cleanup_errors.append(f"parity scratch DB cleanup failed: {exc}")
        if cleanup_errors:
            raise ParityError(
                "parity cleanup failed: " + "; ".join(cleanup_errors)
            )
