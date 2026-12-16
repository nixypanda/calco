"""Shared PostgreSQL client helpers for Phase 0 validation tooling.

Keeps psql invocation, read-only session handling, JSON row queries, and the
server-matched docker pg_dump/pg_restore probing in one place. Callers validate
URLs with ``db_guard`` before passing them here.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import urllib.parse
from typing import Any

# 24 application tables (plus _sqlx_migrations).
APP_TABLES: tuple[str, ...] = (
    "identities",
    "user_profiles",
    "sessions",
    "auth_audit_events",
    "nutrients",
    "units",
    "products",
    "product_nutrients",
    "product_servings",
    "food_logs",
    "food_log_nutrients",
    "meals",
    "meal_components",
    "imports",
    "staging_products",
    "staging_product_nutrients",
    "staging_product_servings",
    "import_errors",
    "goal_target_versions",
    "diary_preferences",
    "diary_preference_meal_slots",
    "api_keys",
    "product_categories",
    "staging_product_categories",
)


class PgToolsError(RuntimeError):
    """PostgreSQL client tool failure."""


def psql_binary() -> str:
    return shutil.which("psql") or "psql"


def pg_dump_binary() -> str:
    return shutil.which("pg_dump") or "pg_dump"


def pg_restore_binary() -> str:
    return shutil.which("pg_restore") or "pg_restore"


def psql_env(readonly: bool = False) -> dict[str, str]:
    env = os.environ.copy()
    env.setdefault("PGCLIENTENCODING", "UTF8")
    if readonly:
        options = env.get("PGOPTIONS", "").strip()
        env["PGOPTIONS"] = (options + " -c default_transaction_read_only=on").strip()
    return env


def run_psql(url: str, sql: str, *, readonly: bool = False) -> str:
    proc = subprocess.run(
        [
            psql_binary(),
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
        capture_output=True,
        text=True,
        env=psql_env(readonly),
    )
    if proc.returncode != 0:
        raise PgToolsError(
            f"psql failed ({proc.returncode}): "
            f"{proc.stderr.strip() or proc.stdout.strip()}"
        )
    return proc.stdout


def run_psql_bytes(url: str, sql: str, *, readonly: bool = False) -> str:
    proc = subprocess.run(
        [
            psql_binary(),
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
        capture_output=True,
        env=psql_env(readonly),
    )
    if proc.returncode != 0:
        raise PgToolsError(
            f"psql failed ({proc.returncode}): "
            f"{proc.stderr.decode('utf-8', 'replace').strip()}"
        )
    return proc.stdout.decode("utf-8")


def run_psql_script(url: str, script: str, *, readonly: bool = False) -> str:
    proc = subprocess.run(
        [
            psql_binary(),
            url,
            "-X",
            "-q",
            "-A",
            "-t",
            "-v",
            "ON_ERROR_STOP=1",
            "-f",
            "-",
        ],
        input=script,
        capture_output=True,
        text=True,
        env=psql_env(readonly),
    )
    if proc.returncode != 0:
        raise PgToolsError(
            f"psql script failed ({proc.returncode}): "
            f"{proc.stderr.strip() or proc.stdout.strip()}"
        )
    return proc.stdout


def query_scalar(url: str, sql: str, *, readonly: bool = False) -> str:
    return run_psql(url, sql, readonly=readonly).strip()


def query_json_rows(
    url: str, inner_sql: str, *, readonly: bool = False
) -> list[dict[str, Any]]:
    cleaned = inner_sql.strip().rstrip(";")
    wrapped = (
        "SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)::text "
        f"FROM ({cleaned}) AS t"
    )
    output = query_scalar(url, wrapped, readonly=readonly)
    if not output:
        return []
    return json.loads(output)


def _docker_exec_probe(container: str, tool: str, *args: str) -> bool:
    docker = shutil.which("docker")
    if not docker:
        return False
    try:
        proc = subprocess.run(
            [docker, "exec", container, tool, *args],
            capture_output=True,
            text=True,
            timeout=10,
        )
    except Exception:
        return False
    return proc.returncode == 0


def _docker_url_parts(url: str) -> tuple[str, str, str] | None:
    parsed = urllib.parse.urlparse(url)
    if parsed.hostname not in ("localhost", "127.0.0.1", "::1"):
        return None
    user = urllib.parse.unquote(parsed.username or "calco")
    password = urllib.parse.unquote(parsed.password or "")
    dbname = parsed.path[1:]
    return user, password, dbname


def docker_pg_dump_command(url: str) -> list[str] | None:
    """Use the server-matched pg_dump inside calco-db when available."""
    docker = shutil.which("docker")
    if not docker or not _docker_exec_probe("calco-db", "pg_dump", "--version"):
        return None
    parts = _docker_url_parts(url)
    if parts is None:
        return None
    user, password, dbname = parts
    command = [docker, "exec"]
    if password:
        command.extend(["-e", f"PGPASSWORD={password}"])
    command.extend(
        [
            "calco-db",
            "pg_dump",
            "-U",
            user,
            "-d",
            dbname,
            "--format=custom",
            "--no-owner",
            "--no-privileges",
        ]
    )
    return command


def docker_pg_restore_command(url: str) -> list[str] | None:
    """Use the server-matched pg_restore inside calco-db when available.

    A newer host pg_restore can send session settings (for example
    ``SET transaction_timeout``) that the PG16 server rejects.
    """
    docker = shutil.which("docker")
    if not docker or not _docker_exec_probe("calco-db", "pg_restore", "--version"):
        return None
    parts = _docker_url_parts(url)
    if parts is None:
        return None
    user, password, dbname = parts
    command = [docker, "exec", "-i"]
    if password:
        command.extend(["-e", f"PGPASSWORD={password}"])
    command.extend(
        [
            "calco-db",
            "pg_restore",
            "-U",
            user,
            "-d",
            dbname,
            "--no-owner",
            "--no-privileges",
            "--exit-on-error",
        ]
    )
    return command
