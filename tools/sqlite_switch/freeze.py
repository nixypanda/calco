#!/usr/bin/env python3
"""Freeze the validation database into golden.dump + canonical manifest.json.

The manifest records, per application table, the exact row count, the
column_type map (uuid|timestamp|date|float|int|text|json) and a SHA-256
checksum over exact type-aware canonical row encodings (all columns, rows from
``SELECT *``). It also records provenance (seed, git commits/dirty flags,
PostgreSQL server version, build timestamp, and dev-catalog source digests and
row counts) so the frozen dump is a documented oracle artifact rather than a
claim of byte-identical reproducibility.

Only the validation database is ever written; the dev catalog is read with a
read-only session, and every URL is checked by ``db_guard`` before connecting.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from canonical import table_checksum
from db_guard import (
    DbGuardError,
    require_dev_source,
    require_validation_target,
)
from pgtools import (
    APP_TABLES,
    PgToolsError,
    docker_pg_dump_command,
    pg_dump_binary,
    psql_env,
    run_psql,
)
from seed_fake_year import DEFAULT_SEED

REPO_ROOT = Path(__file__).resolve().parents[2]
VALIDATION_DIR = REPO_ROOT / "data" / "validation"
DEFAULT_VALIDATION_DB_URL = "postgres://calco:calco@localhost:5432/calco_validation"
DEFAULT_DEV_DB_URL = "postgres://calco:calco@localhost:5432/calco"
DEFAULT_DUMP = VALIDATION_DIR / "golden.dump"
DEFAULT_MANIFEST = VALIDATION_DIR / "manifest.json"
MANIFEST_FORMAT_VERSION = 1

# PostgreSQL information_schema data_type -> canonical column kind.
TYPE_TO_KIND: dict[str, str] = {
    "uuid": "uuid",
    "timestamp with time zone": "timestamp",
    "timestamp without time zone": "timestamp",
    "date": "date",
    "double precision": "float",
    "real": "float",
    "numeric": "float",
    "integer": "int",
    "bigint": "int",
    "smallint": "int",
    "text": "text",
    "character varying": "text",
    "jsonb": "json",
    "json": "json",
}


class FreezeError(RuntimeError):
    pass


def _table_columns(url: str, table: str, *, readonly: bool = False) -> list[tuple[str, str]]:
    output = run_psql(
        url,
        "SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)::text FROM ("
        "SELECT column_name, data_type FROM information_schema.columns "
        f"WHERE table_schema = 'public' AND table_name = '{table}' "
        "ORDER BY ordinal_position) t",
        readonly=readonly,
    ).strip()
    rows = json.loads(output) if output else []
    columns: list[tuple[str, str]] = []
    for row in rows:
        data_type = row["data_type"]
        kind = TYPE_TO_KIND.get(data_type)
        if kind is None:
            raise FreezeError(
                f"unsupported column type for {table}.{row['column_name']}: {data_type!r}"
            )
        columns.append((row["column_name"], kind))
    return columns


def _parse_rows_for_checksum(
    output: str, column_types: dict[str, str]
) -> list[dict[str, Any]]:
    timestamp_columns = [
        column for column, kind in column_types.items() if kind == "timestamp"
    ]
    rows: list[dict[str, Any]] = []
    for line in output.splitlines():
        if not line.strip():
            continue
        row = json.loads(line)
        if set(row) != set(column_types):
            raise FreezeError(
                f"row columns {sorted(row)} do not match column_types {sorted(column_types)}"
            )
        for column in timestamp_columns:
            value = row[column]
            if value is not None:
                parsed = datetime.fromisoformat(value.replace(" ", "T"))
                if parsed.tzinfo is None or parsed.utcoffset() is None:
                    raise FreezeError(f"naive timestamp in {column}: {value!r}")
                row[column] = parsed
        rows.append(row)
    return rows


def _manifest_for_query(
    url: str,
    inner_sql: str,
    column_types: dict[str, str],
    *,
    readonly: bool = False,
) -> dict[str, Any]:
    output = run_psql(
        url,
        f"SELECT row_to_json(t)::text FROM ({inner_sql}) t",
        readonly=readonly,
    )
    rows = _parse_rows_for_checksum(output, column_types)
    return {
        "row_count": len(rows),
        "checksum": table_checksum(rows, column_types),
    }


def table_manifest(
    url: str,
    table: str,
    *,
    readonly: bool = False,
) -> dict[str, Any]:
    columns = _table_columns(url, table, readonly=readonly)
    if not columns:
        raise FreezeError(f"table {table!r} not found in public schema")
    column_types = {column: kind for column, kind in columns}
    entry = _manifest_for_query(
        url,
        f'SELECT * FROM "{table}"',
        column_types,
        readonly=readonly,
    )
    return {
        "row_count": entry["row_count"],
        "column_types": column_types,
        "checksum": entry["checksum"],
    }


def compute_manifest(
    url: str,
    tables: tuple[str, ...] = APP_TABLES,
) -> dict[str, Any]:
    """Deterministic table counts/checksums part of the manifest."""
    require_validation_target(url)
    table_entries: dict[str, Any] = {}
    for table in sorted(tables):
        table_entries[table] = table_manifest(url, table)
    return {
        "format_version": MANIFEST_FORMAT_VERSION,
        "tables": table_entries,
    }


def _dev_catalog_digest(dev_url: str) -> dict[str, Any]:
    """Type-aware source digest of the dev rows copied into validation."""
    require_dev_source(dev_url)
    entries: dict[str, Any] = {}

    def table_columns_map(table: str) -> dict[str, str]:
        return {
            column: kind
            for column, kind in _table_columns(dev_url, table, readonly=True)
        }

    entries["products"] = _manifest_for_query(
        dev_url,
        "SELECT * FROM products WHERE user_id IS NULL",
        table_columns_map("products"),
        readonly=True,
    )
    entries["product_nutrients"] = _manifest_for_query(
        dev_url,
        "SELECT pn.product_id, n.code AS nutrient_code, pn.amount_per_100g, "
        "pn.source, pn.confidence, pn.created_at, pn.updated_at "
        "FROM product_nutrients pn "
        "JOIN nutrients n ON n.id = pn.nutrient_id "
        "JOIN products p ON p.id = pn.product_id "
        "WHERE p.user_id IS NULL",
        {
            "product_id": "uuid",
            "nutrient_code": "text",
            "amount_per_100g": "float",
            "source": "text",
            "confidence": "text",
            "created_at": "timestamp",
            "updated_at": "timestamp",
        },
        readonly=True,
    )
    entries["product_servings"] = _manifest_for_query(
        dev_url,
        "SELECT ps.* FROM product_servings ps "
        "JOIN products p ON p.id = ps.product_id WHERE p.user_id IS NULL",
        table_columns_map("product_servings"),
        readonly=True,
    )
    entries["product_categories"] = _manifest_for_query(
        dev_url,
        "SELECT pc.* FROM product_categories pc "
        "JOIN products p ON p.id = pc.product_id WHERE p.user_id IS NULL",
        table_columns_map("product_categories"),
        readonly=True,
    )
    entries["nutrients"] = _manifest_for_query(
        dev_url,
        "SELECT * FROM nutrients",
        table_columns_map("nutrients"),
        readonly=True,
    )
    entries["units"] = _manifest_for_query(
        dev_url,
        "SELECT * FROM units",
        table_columns_map("units"),
        readonly=True,
    )
    return entries


def _git_output(*args: str) -> str | None:
    git = shutil.which("git")
    if not git:
        return None
    proc = subprocess.run(
        [git, "-C", str(REPO_ROOT), *args],
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        return None
    return proc.stdout.strip()


def _collect_provenance(validation_url: str, dev_url: str, seed: str) -> dict[str, Any]:
    commit = _git_output("rev-parse", "HEAD")
    backend_status = _git_output("status", "--porcelain", "--", "backend")
    tool_status = _git_output("status", "--porcelain", "--", "tools/sqlite_switch")
    server_version = run_psql(validation_url, "SHOW server_version;").strip()
    dev_db_name = require_dev_source(dev_url)
    return {
        "seed": seed,
        "build_timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "postgres_server_version": server_version,
        "backend_git_commit": commit,
        "backend_git_dirty": bool(backend_status) if backend_status is not None else None,
        "tool_git_commit": commit,
        "tool_git_dirty": bool(tool_status) if tool_status is not None else None,
        "dev_catalog": {
            "source_database": dev_db_name,
            "tables": _dev_catalog_digest(dev_url),
        },
    }


def dump_database(url: str, dump_path: Path) -> None:
    require_validation_target(url)
    dump_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = dump_path.with_name(dump_path.name + ".tmp")
    if tmp_path.exists():
        tmp_path.unlink()
    docker_command = docker_pg_dump_command(url)
    if docker_command is not None:
        with open(tmp_path, "wb") as dump_file:
            proc = subprocess.run(
                docker_command,
                stdout=dump_file,
                stderr=subprocess.PIPE,
                env=psql_env(),
            )
        stderr = proc.stderr.decode("utf-8", "replace") if proc.stderr else ""
        if proc.returncode != 0:
            if tmp_path.exists():
                tmp_path.unlink()
            raise FreezeError(f"docker pg_dump failed ({proc.returncode}): {stderr.strip()}")
    else:
        proc = subprocess.run(
            [
                pg_dump_binary(),
                "--format=custom",
                "--no-owner",
                "--no-privileges",
                "--file",
                str(tmp_path),
                url,
            ],
            capture_output=True,
            text=True,
            env=psql_env(),
        )
        if proc.returncode != 0:
            if tmp_path.exists():
                tmp_path.unlink()
            raise FreezeError(
                f"pg_dump failed ({proc.returncode}): "
                f"{proc.stderr.strip() or proc.stdout.strip()}"
            )
    os.replace(tmp_path, dump_path)


def write_manifest(manifest: dict[str, Any], manifest_path: Path) -> None:
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = manifest_path.with_name(manifest_path.name + ".tmp")
    tmp_path.write_text(
        json.dumps(manifest, indent=2, sort_keys=True, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    os.replace(tmp_path, manifest_path)


def freeze(
    url: str,
    dump_path: Path = DEFAULT_DUMP,
    manifest_path: Path = DEFAULT_MANIFEST,
    *,
    dev_url: str = DEFAULT_DEV_DB_URL,
    seed: str = DEFAULT_SEED,
) -> dict[str, Any]:
    require_validation_target(url)
    require_dev_source(dev_url)
    manifest = compute_manifest(url)
    manifest["provenance"] = _collect_provenance(url, dev_url, seed)
    dump_database(url, dump_path)
    write_manifest(manifest, manifest_path)
    return manifest


def _build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Write the validation golden dump and canonical table manifest."
    )
    parser.add_argument(
        "--database-url",
        default=os.environ.get("CALCO_VALIDATION_DB_URL", DEFAULT_VALIDATION_DB_URL),
    )
    parser.add_argument(
        "--dev-db-url",
        default=os.environ.get("CALCO_DEV_DB_URL", DEFAULT_DEV_DB_URL),
    )
    parser.add_argument(
        "--seed",
        default=os.environ.get("CALCO_VALIDATION_SEED", DEFAULT_SEED),
    )
    parser.add_argument("--dump", default=str(DEFAULT_DUMP))
    parser.add_argument("--manifest", default=str(DEFAULT_MANIFEST))
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = _build_arg_parser()
    args = parser.parse_args(argv)
    try:
        require_validation_target(args.database_url)
        require_dev_source(args.dev_db_url)
        manifest = freeze(
            args.database_url,
            Path(args.dump),
            Path(args.manifest),
            dev_url=args.dev_db_url,
            seed=args.seed,
        )
    except DbGuardError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except (FreezeError, PgToolsError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    print(
        f"froze {len(manifest['tables'])} tables -> {args.dump}, {args.manifest}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
