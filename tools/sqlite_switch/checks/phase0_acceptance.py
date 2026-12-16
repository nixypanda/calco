#!/usr/bin/env python3
"""Phase 0 integration acceptance checks for the SQLite switch validation set.

Run from tools/sqlite_switch with uv:
    uv run python checks/phase0_acceptance.py [--only <check-name>]

The script never writes to the developer database ``calco``. It snapshots
per-table content checksums (and row counts) for every public table in
``calco`` before and after every invocation and fails if anything changed. All
dev DB queries are read-only.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
from dataclasses import dataclass
from datetime import date, datetime, timezone
from pathlib import Path
from typing import Any, Callable

TOOL_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = TOOL_DIR.parents[1]
if str(TOOL_DIR) not in sys.path:
    sys.path.insert(0, str(TOOL_DIR))

import api_snapshot as snapshot  # noqa: E402
import canonical  # noqa: E402
import freeze  # noqa: E402
import seed_fake_year as seed  # noqa: E402
from db_guard import (  # noqa: E402
    DbGuardError,
    require_dev_source,
    require_validation_backend,
    require_validation_target,
)
from pgtools import APP_TABLES, PgToolsError, run_psql  # noqa: E402

VALIDATION_DIR = REPO_ROOT / "data" / "validation"
DEFAULT_GOLDEN_DIR = VALIDATION_DIR / "golden"
DEFAULT_MANIFEST = VALIDATION_DIR / "manifest.json"
DEFAULT_DUMP = VALIDATION_DIR / "golden.dump"
DEFAULT_SEED_REFS = VALIDATION_DIR / "seed_refs.json"

DEFAULT_VALIDATION_DB_URL = "postgres://calco:calco@localhost:5432/calco_validation"
DEFAULT_DEV_DB_URL = "postgres://calco:calco@localhost:5432/calco"
DEFAULT_BACKEND_URL = "http://127.0.0.1:3101"

WINDOW_START = date(2025, 12, 16)
WINDOW_END = date(2026, 12, 15)
DST_SPRING = date(2026, 3, 8)
DST_FALL = date(2026, 11, 1)

APP_TABLE_SET = set(APP_TABLES)

# Fixed clock for active/expired fixture classification; never use now() so the
# checks stay valid long after the validation year.
VALIDATION_NOW = "2026-12-16T00:00:00Z"
VALIDATION_NOW_SQL = f"TIMESTAMPTZ '{VALIDATION_NOW}'"

EXPECTED_CREATED_AT_TABLES = {
    "identities",
    "user_profiles",
    "sessions",
    "auth_audit_events",
    "nutrients",
    "products",
    "product_nutrients",
    "product_servings",
    "food_logs",
    "meals",
    "meal_components",
    "imports",
    "import_errors",
    "goal_target_versions",
    "diary_preferences",
    "api_keys",
}

EXPECTED_FK_SET: set[tuple[str, tuple[str, ...], str, tuple[str, ...]]] = {
    ("api_keys", ("identity_id",), "identities", ("id",)),
    ("auth_audit_events", ("actor_identity_id",), "identities", ("id",)),
    ("auth_audit_events", ("target_identity_id",), "identities", ("id",)),
    (
        "diary_preference_meal_slots",
        ("user_id",),
        "diary_preferences",
        ("user_id",),
    ),
    ("diary_preferences", ("user_id",), "user_profiles", ("id",)),
    ("food_log_nutrients", ("food_log_id",), "food_logs", ("id",)),
    ("food_log_nutrients", ("nutrient_id",), "nutrients", ("id",)),
    ("food_logs", ("item_product_id",), "products", ("id",)),
    ("food_logs", ("user_id",), "user_profiles", ("id",)),
    ("goal_target_versions", ("user_id",), "user_profiles", ("id",)),
    ("import_errors", ("import_id",), "imports", ("id",)),
    ("imports", ("created_by",), "user_profiles", ("id",)),
    ("meal_components", ("component_meal_id",), "meals", ("id",)),
    ("meal_components", ("component_product_id",), "products", ("id",)),
    ("meal_components", ("meal_id",), "meals", ("id",)),
    ("meals", ("user_id",), "user_profiles", ("id",)),
    ("product_categories", ("product_id",), "products", ("id",)),
    ("product_nutrients", ("nutrient_id",), "nutrients", ("id",)),
    ("product_nutrients", ("product_id",), "products", ("id",)),
    ("product_servings", ("product_id",), "products", ("id",)),
    ("products", ("user_id",), "user_profiles", ("id",)),
    ("sessions", ("identity_id",), "identities", ("id",)),
    (
        "staging_product_categories",
        ("import_id", "source", "source_id"),
        "staging_products",
        ("import_id", "source", "source_id"),
    ),
    ("staging_product_nutrients", ("import_id",), "imports", ("id",)),
    ("staging_product_servings", ("import_id",), "imports", ("id",)),
    ("staging_products", ("import_id",), "imports", ("id",)),
    ("user_profiles", ("identity_id",), "identities", ("id",)),
}

MIN_TIMESTAMP = datetime(2025, 12, 15, 0, 0, 0, tzinfo=timezone.utc)
# Window end + 1 day starts 2026-12-16T00:00:00Z. API-inserted now() rows on
# build day fall after this ceiling, so dropped backdating fails loudly.
MAX_NON_EXPIRY_TIMESTAMP = datetime(2026, 12, 16, 0, 0, 0, tzinfo=timezone.utc)
NEAR_START = datetime(2025, 12, 17, 23, 59, 59, tzinfo=timezone.utc)
NEAR_END = datetime(2026, 12, 14, 0, 0, 0, tzinfo=timezone.utc)

CHECK_NAMES: tuple[str, ...] = (
    "dev_db_write_guard",
    "dev_db_row_counts_unchanged",
    "schema_table_coverage",
    "seed_catalog_and_journal_coverage",
    "seed_auth_and_import_coverage",
    "alex_date_and_slot_coverage",
    "sam_gaps_and_dst_coverage",
    "log_timezone_coherence",
    "created_at_uniqueness_and_timestamps",
    "goal_versions_coherent",
    "session_and_api_key_security_stamps",
    "idempotency_fingerprints",
    "foreign_key_integrity",
    "snapshot_request_list_coverage",
    "restore_snapshot_idempotence",
)


class CheckFailure(AssertionError):
    pass


@dataclass
class Context:
    validation_url: str
    dev_url: str
    backend_url: str
    golden_dir: Path
    manifest_path: Path
    dump_path: Path
    seed_refs_path: Path
    dev_before_snapshot: dict[str, Any] | None = None


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise CheckFailure(message)


def _quote_ident(name: str) -> str:
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name):
        raise CheckFailure(f"unsafe SQL identifier: {name!r}")
    return f'"{name}"'


def query_scalar(url: str, sql: str, *, readonly: bool = False) -> str:
    return run_psql(url, sql, readonly=readonly).strip()


def query_int(url: str, sql: str, *, readonly: bool = False) -> int:
    value = query_scalar(url, sql, readonly=readonly)
    try:
        return int(float(value))
    except ValueError as exc:
        raise CheckFailure(f"expected integer from query, got {value!r}") from exc


def query_rows(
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


def parse_ts(value: str) -> datetime:
    parsed = datetime.fromisoformat(value.replace(" ", "T"))
    if parsed.tzinfo is None or parsed.utcoffset() is None:
        raise CheckFailure(f"naive timestamp parsed from DB: {value!r}")
    return parsed.astimezone(timezone.utc)


def dev_content_snapshot(dev_url: str) -> dict[str, Any]:
    """Per-table content checksum + row count over the dev DB, read-only."""
    require_dev_source(dev_url)
    tables = [
        row["tablename"]
        for row in query_rows(
            dev_url,
            "SELECT tablename FROM pg_tables WHERE schemaname = 'public' ORDER BY tablename",
            readonly=True,
        )
    ]
    if not tables:
        raise CheckFailure("could not list public tables in dev DB")
    snapshot: dict[str, Any] = {}
    for table in tables:
        if table in APP_TABLE_SET:
            manifest = freeze.table_manifest(dev_url, table, readonly=True)
            snapshot[table] = {
                "row_count": manifest["row_count"],
                "checksum": manifest["checksum"],
            }
        else:
            rows = query_rows(
                dev_url,
                f"SELECT * FROM {_quote_ident(table)}",
                readonly=True,
            )
            snapshot[table] = {
                "row_count": len(rows),
                "checksum": canonical.table_checksum(rows),
            }
    return snapshot


def _seed_from_manifest(ctx: Context) -> str:
    manifest = json.loads(ctx.manifest_path.read_text(encoding="utf-8"))
    provenance = manifest.get("provenance")
    _require(isinstance(provenance, dict), "manifest missing provenance block")
    seed_value = provenance.get("seed")
    _require(isinstance(seed_value, str) and seed_value, "manifest provenance missing seed")
    return seed_value


def _expected_edited_log_count(ctx: Context) -> int:
    plan = seed.build_plan(_seed_from_manifest(ctx))
    return sum(
        1
        for step in plan
        if not step.is_sql
        and step.method == "PUT"
        and step.path is not None
        and step.path.startswith("/api/logs/@log:edited-")
    )


def _user_profile_id(ctx: Context, username: str) -> str:
    rows = query_rows(
        ctx.validation_url,
        "SELECT p.id::text AS id FROM user_profiles p "
        "JOIN identities i ON i.id = p.identity_id "
        f"WHERE i.username = '{username}'",
    )
    _require(len(rows) == 1, f"expected one profile for {username!r}, got {rows!r}")
    return rows[0]["id"]


def _verify_seed_search_refs(ctx: Context) -> str:
    """Verify search/edge refs resolve to non-empty seeded SQL data."""
    document = json.loads(ctx.seed_refs_path.read_text(encoding="utf-8"))
    refs = document.get("refs", {})
    required = (
        "search:custom_term",
        "search:history_term",
        "search:category",
        "product:edge-zero",
        "product:edge-tiny",
        "product:edge-large",
    )
    for key in required:
        value = refs.get(key)
        _require(
            isinstance(value, str) and value.strip(),
            f"seed_refs missing non-empty ref {key}",
        )
    custom_term = refs["search:custom_term"].replace("'", "''")
    history_term = refs["search:history_term"].replace("'", "''")
    category = refs["search:category"].replace("'", "''")
    custom_matches = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM products WHERE source = 'USER' AND deleted_at IS NULL "
        f"AND lower(name) LIKE lower('%{custom_term}%')",
    )
    _require(custom_matches > 0, f"search:custom_term {refs['search:custom_term']!r} matches no custom products")
    for username in ("alex", "sam"):
        user_id = _user_profile_id(ctx, username)
        history_matches = query_int(
            ctx.validation_url,
            "SELECT count(*) FROM food_logs fl JOIN products p ON p.id = fl.item_product_id "
            f"WHERE fl.user_id = '{user_id}' AND p.deleted_at IS NULL "
            f"AND lower(p.name) LIKE lower('%{history_term}%')",
        )
        _require(
            history_matches > 0,
            f"search:history_term {refs['search:history_term']!r} matches no logged products for {username}",
        )
    category_matches = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM products p JOIN product_categories pc ON pc.product_id = p.id "
        f"WHERE p.deleted_at IS NULL AND pc.category = '{category}'",
    )
    _require(
        category_matches > 0,
        f"search:category {refs['search:category']!r} matches no products",
    )
    edge_expectations = {
        "product:edge-zero": "0::double precision",
        "product:edge-tiny": "0.000001::double precision",
        "product:edge-large": "99999.123456::double precision",
    }
    for key, amount_sql in edge_expectations.items():
        product_id = canonical.canonical_uuid(refs[key]).replace("'", "''")
        edge_count = query_int(
            ctx.validation_url,
            "SELECT count(*) FROM products p WHERE p.id = "
            f"'{product_id}' AND p.source = 'USER' AND p.deleted_at IS NULL "
            "AND EXISTS (SELECT 1 FROM product_nutrients pn "
            f"WHERE pn.product_id = p.id AND pn.amount_per_100g = {amount_sql})",
        )
        _require(
            edge_count == 1,
            f"{key} does not identify a seeded USER product with exact edge amount {amount_sql}",
        )
    return (
        f"custom={custom_matches}; category={category_matches}; "
        "history matches both users; edge refs exact"
    )


# ─── Individual checks ──────────────────────────────────────────────────────


def check_dev_db_write_guard(ctx: Context) -> str:
    # All bypass variants point at an unreachable port so any attempt to
    # connect fails differently from a pre-connect db_guard refusal.
    base = "postgres://calco:calco@127.0.0.1:1/calco_validation"
    bad_urls = [
        "postgres://calco:calco@127.0.0.1:1/calco",
        f"{base}?dbname=calco",
        f"{base}?x=y",
        f"{base}#frag",
        f"{base}?",
        "postgresql://",
        f"{base}/",
        "postgres://calco:calco@127.0.0.1:1/CALCO",
        "postgres://calco:calco@127.0.0.1:1/CAL%43O",
        "postgres://calco:calco@127.0.0.1:1/cal%63o",
        "dbname=calco host=127.0.0.1 port=1",
        "postgres://calco:calco@127.0.0.1:1/other_db",
    ]
    commands = [
        [sys.executable, str(TOOL_DIR / "seed_fake_year.py"), "build"],
        [sys.executable, str(TOOL_DIR / "seed_fake_year.py"), "seed"],
        [sys.executable, str(TOOL_DIR / "load.py")],
        [sys.executable, str(TOOL_DIR / "freeze.py")],
    ]
    connection_errors = (
        "could not connect",
        "connection refused",
        "password authentication",
        "no route to host",
        "timeout expired",
        "connection to server",
    )
    for bad_url in bad_urls:
        for command_prefix in commands:
            command = [*command_prefix, "--database-url", bad_url]
            proc = subprocess.run(
                command,
                cwd=TOOL_DIR,
                capture_output=True,
                text=True,
                timeout=30,
            )
            output = (proc.stdout + "\n" + proc.stderr).lower()
            _require(
                proc.returncode != 0,
                f"{command_prefix[1:]} unexpectedly accepted target {bad_url!r}",
            )
            _require(
                "db_guard" in output,
                f"{command_prefix[1:]} did not refuse via db_guard for {bad_url!r}: {output!r}",
            )
            for connection_error in connection_errors:
                _require(
                    connection_error not in output,
                    f"{command_prefix[1:]} attempted a connection for {bad_url!r}: {output!r}",
                )
    just_binary = shutil.which("just")
    if just_binary:
        env = _env_with_uv()
        env["CALCO_VALIDATION_DB_URL"] = f"{base}?dbname=calco"
        proc = subprocess.run(
            [just_binary, "validation-load"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )
        output = (proc.stdout + "\n" + proc.stderr).lower()
        _require(proc.returncode != 0, "just validation-load accepted calco query bypass")
        _require("db_guard" in output, f"just validation-load not refused by db_guard: {output!r}")
    before = ctx.dev_before_snapshot
    _require(before is not None, "dev DB before-snapshot not captured at startup")
    return (
        f"refused {len(bad_urls)} bypass/forbidden URL variants across "
        "build/seed/load/freeze; dev tables snapshot="
        f"{len(before)}"
    )


def check_dev_db_row_counts_unchanged(ctx: Context) -> str:
    before = ctx.dev_before_snapshot
    _require(
        isinstance(before, dict) and before,
        "dev DB content snapshot was not captured before checks started",
    )
    current = dev_content_snapshot(ctx.dev_url)
    _require(
        current == before,
        "dev DB content checksums/row counts changed since startup: "
        + str(
            [
                table
                for table in sorted(set(before) | set(current))
                if before.get(table) != current.get(table)
            ]
        ),
    )
    _require("_sqlx_migrations" in before, "dev DB _sqlx_migrations table missing")
    return (
        f"dev DB content checksums unchanged since startup across "
        f"{len(before)} tables"
    )


def check_schema_table_coverage(ctx: Context) -> str:
    rows = query_rows(
        ctx.validation_url,
        "SELECT tablename FROM pg_tables WHERE schemaname = 'public' ORDER BY tablename",
    )
    public_tables = {row["tablename"] for row in rows}
    _require("_sqlx_migrations" in public_tables, "missing _sqlx_migrations table")
    actual_app = public_tables - {"_sqlx_migrations"}
    _require(
        actual_app == APP_TABLE_SET,
        f"public table set mismatch: extra={sorted(actual_app - APP_TABLE_SET)} "
        f"missing={sorted(APP_TABLE_SET - actual_app)}",
    )

    counts: dict[str, int] = {}
    for table in APP_TABLES:
        counts[table] = query_int(
            ctx.validation_url, f"SELECT count(*) FROM {_quote_ident(table)}"
        )
        _require(counts[table] > 0, f"table {table} is empty")

    expected_versions = {
        int(path.name.split("_", 1)[0])
        for path in (REPO_ROOT / "backend" / "migrations" / "postgres").glob("*.sql")
    }
    migration_rows = query_rows(
        ctx.validation_url,
        "SELECT version, success FROM _sqlx_migrations ORDER BY version",
    )
    db_versions = {int(row["version"]) for row in migration_rows}
    _require(
        all(bool(row["success"]) for row in migration_rows),
        "a _sqlx_migrations row is marked failed",
    )
    _require(
        expected_versions <= db_versions,
        f"missing migrations: {sorted(expected_versions - db_versions)}",
    )

    global_products = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM products WHERE user_id IS NULL",
    )
    _require(global_products > 9000, f"global catalog too small: {global_products}")
    sources = {
        row["source"]
        for row in query_rows(
            ctx.validation_url,
            "SELECT DISTINCT source FROM products WHERE user_id IS NULL",
        )
    }
    _require(
        {"USDA", "OFF", "IFCT"} <= sources,
        f"global catalog missing source(s): { {'USDA', 'OFF', 'IFCT'} - sources }",
    )
    nutrients_count = query_int(ctx.validation_url, "SELECT count(*) FROM nutrients")
    units_count = query_int(ctx.validation_url, "SELECT count(*) FROM units")
    pn_count = query_int(ctx.validation_url, "SELECT count(*) FROM product_nutrients")
    ps_count = query_int(ctx.validation_url, "SELECT count(*) FROM product_servings")
    pc_count = query_int(ctx.validation_url, "SELECT count(*) FROM product_categories")
    _require(nutrients_count >= 26, f"nutrients count {nutrients_count} < 26")
    _require(units_count == 12, f"units count {units_count} != 12")
    _require(pn_count > 0 and ps_count > 0 and pc_count > 0, "catalog child table empty")

    manifest = json.loads(ctx.manifest_path.read_text(encoding="utf-8"))
    manifest_tables = manifest.get("tables", {})
    _require(
        set(manifest_tables) == APP_TABLE_SET,
        f"manifest table set mismatch: {sorted(set(manifest_tables) ^ APP_TABLE_SET)}",
    )
    for table in APP_TABLES:
        _require(
            manifest_tables[table]["row_count"] == counts[table],
            f"{table}: manifest count {manifest_tables[table]['row_count']} "
            f"!= live {counts[table]}",
        )
    provenance = manifest.get("provenance")
    _require(isinstance(provenance, dict), "manifest missing provenance block")
    for key in (
        "seed",
        "build_timestamp",
        "postgres_server_version",
        "backend_git_commit",
        "backend_git_dirty",
        "tool_git_commit",
        "tool_git_dirty",
        "dev_catalog",
    ):
        _require(key in provenance, f"manifest provenance missing {key}")
    _require(
        isinstance(provenance["seed"], str) and provenance["seed"],
        "manifest provenance seed empty",
    )
    _require(
        isinstance(provenance["postgres_server_version"], str)
        and provenance["postgres_server_version"],
        "manifest provenance server version missing",
    )
    _require(
        isinstance(provenance["build_timestamp"], str)
        and provenance["build_timestamp"],
        "manifest provenance build timestamp missing",
    )
    dev_catalog = provenance["dev_catalog"]
    _require(isinstance(dev_catalog, dict), "provenance dev_catalog malformed")
    dev_tables = dev_catalog.get("tables")
    _require(isinstance(dev_tables, dict), "provenance dev_catalog.tables missing")
    _require(
        {"products", "product_nutrients", "product_servings", "product_categories"}
        <= set(dev_tables),
        "provenance dev_catalog missing copied table digests",
    )
    for table_name, digest in dev_tables.items():
        _require(
            isinstance(digest, dict)
            and int(digest.get("row_count", 0)) > 0
            and isinstance(digest.get("checksum"), str)
            and len(digest["checksum"]) == 64,
            f"provenance dev_catalog digest malformed for {table_name}",
        )
    return (
        f"24 tables populated; global_products={global_products}; "
        f"nutrients={nutrients_count}; units={units_count}; "
        f"pn={pn_count}; ps={ps_count}; pc={pc_count}; migrations={len(db_versions)}; "
        f"provenance seed={provenance['seed']}"
    )


def check_seed_catalog_and_journal_coverage(ctx: Context) -> str:
    custom_count = query_int(
        ctx.validation_url, "SELECT count(*) FROM products WHERE source = 'USER'"
    )
    _require(55 <= custom_count <= 65, f"custom product count {custom_count} not in 55..65")

    edges = query_rows(
        ctx.validation_url,
        "SELECT "
        "count(*) FILTER (WHERE pn.amount_per_100g = 0::double precision) AS zero_count, "
        "count(*) FILTER (WHERE pn.amount_per_100g = 0.000001::double precision) AS micro_count, "
        "count(*) FILTER (WHERE pn.amount_per_100g = 99999.123456::double precision) AS max_count "
        "FROM product_nutrients pn JOIN products p ON p.id = pn.product_id "
        "WHERE p.source = 'USER'",
    )[0]
    _require(int(edges["zero_count"]) > 0, "no seeded USER product nutrient amount 0")
    _require(int(edges["micro_count"]) > 0, "no seeded USER product nutrient amount 1e-6")
    _require(
        int(edges["max_count"]) > 0,
        "no seeded USER product nutrient amount 99999.123456",
    )

    names = [
        row["name"]
        for row in query_rows(
            ctx.validation_url, "SELECT name FROM products WHERE source = 'USER'"
        )
    ]
    _require(
        any(not name.isascii() for name in names),
        "no seeded USER non-ASCII/unicode product name",
    )
    _require(
        any("🍮" in name or "🍣" in name or "🌶" in name for name in names),
        "no seeded USER emoji product name",
    )
    _require(
        query_int(
            ctx.validation_url,
            "SELECT count(*) FROM products WHERE source = 'USER' AND brand IS NULL",
        )
        > 0,
        "no seeded USER product with NULL brand",
    )
    missing_categories = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM products p WHERE p.source = 'USER' "
        "AND NOT EXISTS (SELECT 1 FROM product_categories pc WHERE pc.product_id = p.id)",
    )
    _require(
        missing_categories == 0,
        f"{missing_categories} seeded USER products have no categories",
    )
    user_category_count = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM product_categories pc JOIN products p ON p.id = pc.product_id "
        "WHERE p.source = 'USER'",
    )
    _require(user_category_count > 0, "no seeded USER product categories")
    _require(
        query_int(
            ctx.validation_url,
            "SELECT count(*) FROM products WHERE source = 'USER' AND deleted_at IS NOT NULL",
        )
        > 0,
        "no seeded USER soft-deleted product",
    )
    _require(
        query_int(
            ctx.validation_url,
            "SELECT count(*) FROM meal_components mc JOIN products p "
            "ON p.id = mc.component_product_id "
            "WHERE p.source = 'USER' AND p.deleted_at IS NOT NULL",
        )
        > 0,
        "no meal component referencing a seeded soft-deleted product",
    )
    meal_count = query_int(ctx.validation_url, "SELECT count(*) FROM meals")
    _require(12 <= meal_count <= 18, f"meals count {meal_count} not in 12..18")

    slots = {
        row["meal_slot"]
        for row in query_rows(
            ctx.validation_url, "SELECT DISTINCT meal_slot FROM food_logs"
        )
    }
    _require(
        slots == {"breakfast", "lunch", "dinner", "snack", "late_night_snack", None},
        f"food log slots mismatch: {slots!r}",
    )
    _require(
        query_int(
            ctx.validation_url,
            "SELECT count(*) FROM food_logs WHERE item_product_id IS NULL AND item_meal_id IS NULL",
        )
        > 0,
        "no ad-hoc food logs",
    )
    _require(
        query_int(
            ctx.validation_url, "SELECT count(*) FROM food_logs WHERE notes IS NOT NULL"
        )
        > 0,
        "no food logs with notes",
    )
    _require(
        query_int(
            ctx.validation_url,
            "SELECT count(*) FROM food_logs WHERE updated_at > created_at",
        )
        > 0,
        "no edited food logs (updated_at > created_at)",
    )
    _require(
        query_int(
            ctx.validation_url,
            "SELECT count(*) FROM food_logs WHERE idempotency_key IS NOT NULL",
        )
        > 0,
        "no idempotency-keyed food logs",
    )
    prefs = query_rows(
        ctx.validation_url,
        "SELECT dp.user_id::text AS user_id, count(s.meal_slot) AS slot_count "
        "FROM diary_preferences dp LEFT JOIN diary_preference_meal_slots s "
        "ON s.user_id = dp.user_id GROUP BY dp.user_id",
    )
    _require(prefs, "no diary_preferences rows")
    for row in prefs:
        _require(
            1 <= int(row["slot_count"]) <= 4,
            f"diary prefs not a non-empty proper subset: {row!r}",
        )
    _require(
        query_int(ctx.validation_url, "SELECT count(*) FROM diary_preference_meal_slots") > 0,
        "diary_preference_meal_slots empty",
    )
    goal_count = query_int(ctx.validation_url, "SELECT count(*) FROM goal_target_versions")
    _require(4 <= goal_count <= 5, f"goal version count {goal_count} not in 4..5")
    log_count = query_int(ctx.validation_url, "SELECT count(*) FROM food_logs")
    log_nutrient_count = query_int(
        ctx.validation_url, "SELECT count(*) FROM food_log_nutrients"
    )
    _require(log_count >= 4000, f"food_logs volume {log_count} < 4000")
    _require(
        log_nutrient_count >= 40000,
        f"food_log_nutrients volume {log_nutrient_count} < 40000",
    )
    search_refs_detail = _verify_seed_search_refs(ctx)
    return (
        f"custom={custom_count}; meals={meal_count}; goals={goal_count}; "
        f"logs={log_count}; log_nutrients={log_nutrient_count}; "
        f"diary_prefs={len(prefs)}; {search_refs_detail}"
    )


def check_seed_auth_and_import_coverage(ctx: Context) -> str:
    identities = query_rows(
        ctx.validation_url,
        "SELECT username, role, status FROM identities ORDER BY username",
    )
    by_name = {row["username"]: row for row in identities}
    _require(
        by_name.get("alex", {}).get("status") == "active"
        and by_name["alex"]["role"] == "user",
        f"alex identity wrong: {by_name.get('alex')!r}",
    )
    _require(
        by_name.get("sam", {}).get("status") == "active"
        and by_name["sam"]["role"] == "user",
        f"sam identity wrong: {by_name.get('sam')!r}",
    )
    _require(
        any(row["status"] == "disabled" for row in identities),
        "no disabled identity",
    )
    _require(
        by_name.get("admin", {}).get("role") == "admin"
        and by_name["admin"]["status"] == "active",
        f"admin identity wrong: {by_name.get('admin')!r}",
    )

    key_counts = query_rows(
        ctx.validation_url,
        "SELECT "
        f"count(*) FILTER (WHERE revoked_at IS NULL AND (expires_at IS NULL OR expires_at > {VALIDATION_NOW_SQL})) AS active, "
        "count(*) FILTER (WHERE revoked_at IS NOT NULL) AS revoked, "
        f"count(*) FILTER (WHERE revoked_at IS NULL AND expires_at IS NOT NULL AND expires_at <= {VALIDATION_NOW_SQL}) AS expired "
        "FROM api_keys",
    )[0]
    _require(int(key_counts["active"]) > 0, "no active API key")
    _require(int(key_counts["revoked"]) > 0, "no revoked API key")
    _require(int(key_counts["expired"]) > 0, "no expired API key")

    session_counts = query_rows(
        ctx.validation_url,
        "SELECT "
        f"count(*) FILTER (WHERE s.revoked_at IS NULL AND s.expires_at > {VALIDATION_NOW_SQL}) AS active, "
        "count(*) FILTER (WHERE s.revoked_at IS NOT NULL) AS revoked, "
        f"count(*) FILTER (WHERE s.revoked_at IS NULL AND s.expires_at <= {VALIDATION_NOW_SQL}) AS expired "
        "FROM sessions s",
    )[0]
    _require(int(session_counts["active"]) > 0, "no active session")
    _require(int(session_counts["revoked"]) > 0, "no revoked session")
    _require(int(session_counts["expired"]) > 0, "no expired session")

    _require(
        query_int(ctx.validation_url, "SELECT count(*) FROM auth_audit_events") > 0,
        "no auth_audit_events rows",
    )

    pending = query_rows(
        ctx.validation_url,
        "SELECT i.id::text AS id, i.committed_at IS NULL AS committed_null, "
        "(SELECT count(*) FROM staging_products sp WHERE sp.import_id = i.id) AS products, "
        "(SELECT count(*) FROM staging_product_nutrients sn WHERE sn.import_id = i.id) AS nutrients, "
        "(SELECT count(*) FROM staging_product_servings ss WHERE ss.import_id = i.id) AS servings, "
        "(SELECT count(*) FROM staging_product_categories sc WHERE sc.import_id = i.id) AS categories "
        "FROM imports i WHERE i.status = 'pending'",
    )
    _require(len(pending) == 1, f"expected exactly one pending import, got {len(pending)}")
    pending_row = pending[0]
    _require(pending_row["committed_null"], "pending import has committed_at set")
    _require(
        all(
            int(pending_row[field]) > 0
            for field in ("products", "nutrients", "servings", "categories")
        ),
        f"pending import staging tables empty: {pending_row!r}",
    )

    committed = query_rows(
        ctx.validation_url,
        "SELECT i.id::text AS id, i.committed_at IS NOT NULL AS has_committed_at, "
        "i.failed_at IS NULL AS failed_null, "
        "i.products_created, i.products_updated, i.nutrients_written, "
        "i.servings_written, i.errors_logged, "
        "(SELECT count(*) FROM import_errors e WHERE e.import_id = i.id) AS error_count "
        "FROM imports i WHERE i.status = 'committed'",
    )
    _require(len(committed) == 1, f"expected exactly one committed import, got {len(committed)}")
    committed_row = committed[0]
    _require(committed_row["has_committed_at"], "committed import has no committed_at")
    _require(committed_row["failed_null"], "committed import has failed_at set")
    for field in (
        "products_created",
        "products_updated",
        "nutrients_written",
        "servings_written",
        "errors_logged",
    ):
        _require(committed_row[field] is not None, f"committed import missing counter {field}")
    _require(
        int(committed_row["error_count"]) >= 2,
        f"committed import has {committed_row['error_count']} import_errors",
    )
    _require(
        int(committed_row["errors_logged"]) == int(committed_row["error_count"]),
        f"committed import errors_logged {committed_row['errors_logged']} "
        f"!= actual import_errors {committed_row['error_count']}",
    )
    committed_id = committed_row["id"]
    equal_payload_pairs = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM import_errors a JOIN import_errors b "
        f"ON a.import_id = b.import_id AND a.id < b.id AND a.import_id = '{committed_id}' "
        "AND a.raw_payload IS NOT NULL AND a.raw_payload = b.raw_payload",
    )
    _require(
        equal_payload_pairs > 0,
        "committed import has no two error rows with equal non-null raw_payload",
    )
    return (
        f"keys(active/revoked/expired)={key_counts['active']}/{key_counts['revoked']}/{key_counts['expired']}; "
        f"sessions={session_counts['active']}/{session_counts['revoked']}/{session_counts['expired']}; "
        f"pending_import={pending_row['id']}; committed_errors={committed_row['error_count']}"
    )


def check_alex_date_and_slot_coverage(ctx: Context) -> str:
    alex_id = _user_profile_id(ctx, "alex")
    rows = query_rows(
        ctx.validation_url,
        "SELECT log_date::text AS log_date, meal_slot, device_timezone "
        f"FROM food_logs WHERE user_id = '{alex_id}'",
    )
    _require(len(rows) >= 4000, f"alex log count {len(rows)} < 4000")
    by_date: dict[str, int] = {}
    slots: set[str | None] = set()
    timezones = set()
    for row in rows:
        day = date.fromisoformat(row["log_date"])
        _require(WINDOW_START <= day <= WINDOW_END, f"alex log outside window: {day}")
        by_date[row["log_date"]] = by_date.get(row["log_date"], 0) + 1
        slots.add(row["meal_slot"])
        timezones.add(row["device_timezone"])
    _require(len(by_date) >= 360, f"alex distinct log dates {len(by_date)} < 360")
    _require(
        slots == {"breakfast", "lunch", "dinner", "snack", "late_night_snack", None},
        f"alex meal slots incomplete: {slots!r}",
    )
    _require(timezones == {"Asia/Kolkata"}, f"alex timezone mismatch: {timezones!r}")
    max_per_day = max(by_date.values())
    _require(max_per_day <= 50, f"alex per-day max {max_per_day} suspiciously large")
    return (
        f"logs={len(rows)}; distinct_dates={len(by_date)}; "
        f"slots={len(slots)} (incl NULL); max_per_day={max_per_day}"
    )


def check_sam_gaps_and_dst_coverage(ctx: Context) -> str:
    sam_id = _user_profile_id(ctx, "sam")
    refs_dates = json.loads(ctx.seed_refs_path.read_text(encoding="utf-8"))["dates"]
    rows = query_rows(
        ctx.validation_url,
        "SELECT log_date::text AS log_date, device_timezone "
        f"FROM food_logs WHERE user_id = '{sam_id}'",
    )
    _require(rows, "sam has no logs")
    _require(len(rows) >= 25, f"sam log count {len(rows)} < 25")
    dates = sorted({date.fromisoformat(row["log_date"]) for row in rows})
    _require(len(dates) >= 10, f"sam distinct log dates {len(dates)} < 10")
    _require(
        all(WINDOW_START <= day <= WINDOW_END for day in dates),
        "sam has a log outside the validation window",
    )
    for key in ("dst_spring", "dst_fall", "sam_normal_day", "empty_day_sam"):
        _require(key in refs_dates, f"seed_refs dates missing {key}")
    dst_dates = [
        date.fromisoformat(refs_dates["dst_spring"]),
        date.fromisoformat(refs_dates["dst_fall"]),
    ]
    for dst_day in dst_dates:
        _require(dst_day in dates, f"sam missing DST log on {dst_day}")
    normal_day = date.fromisoformat(refs_dates["sam_normal_day"])
    _require(normal_day in dates, f"sam missing normal-day log on {normal_day}")
    _require(
        date.fromisoformat(refs_dates["empty_day_sam"]) not in dates,
        "sam has logs on empty_day_sam",
    )
    dst_days_covered = sum(1 for dst_day in dst_dates if dst_day in dates)
    _require(
        {row["device_timezone"] for row in rows} == {"America/Los_Angeles"},
        "sam timezone is not America/Los_Angeles",
    )
    _require(len(dates) <= 100, f"sam distinct log dates too dense: {len(dates)}")
    gaps = [(b - a).days for a, b in zip(dates, dates[1:])]
    _require(gaps and max(gaps) >= 14, f"sam has no >=14-day gap; max gap={max(gaps) if gaps else None}")
    return (
        f"logs={len(rows)}; distinct_dates={len(dates)}; max_gap={max(gaps)}; "
        f"dst_days_covered={dst_days_covered}; normal_day={refs_dates['sam_normal_day']}"
    )


def check_log_timezone_coherence(ctx: Context) -> str:
    row = query_rows(
        ctx.validation_url,
        "SELECT count(*) AS total, "
        "count(*) FILTER (WHERE local_date < log_date OR local_date > log_date + 2) AS violations, "
        "count(*) FILTER (WHERE local_date = log_date) AS same_day, "
        "count(*) FILTER (WHERE local_date = log_date + 1) AS next_day, "
        "count(*) FILTER (WHERE local_date = log_date + 2) AS day_after "
        "FROM (SELECT log_date, "
        "((created_at AT TIME ZONE COALESCE(device_timezone, 'UTC'))::date) AS local_date "
        "FROM food_logs) s",
    )[0]
    total = int(row["total"])
    violations = int(row["violations"])
    same_day = int(row["same_day"])
    next_day = int(row["next_day"])
    day_after = int(row["day_after"])
    _require(violations == 0, f"{violations} food logs violate local-date window [log_date, log_date+2]")
    expected = seed.expected_food_log_backdate_counts(_seed_from_manifest(ctx))
    observed = {
        "total": total,
        "same_day": same_day,
        "next_day": next_day,
        "day_after": day_after,
    }
    _require(
        observed == expected,
        f"food log backdate offset counts {observed} != deterministic plan {expected}",
    )
    return (
        f"total={total}; same_day={same_day} ({same_day / total:.3f}); "
        f"next_day={next_day}; +2={day_after}; violations=0; exact plan counts"
    )


def check_created_at_uniqueness_and_timestamps(ctx: Context) -> str:
    columns = query_rows(
        ctx.validation_url,
        "SELECT table_name, column_name, is_nullable FROM information_schema.columns "
        "WHERE table_schema = 'public' AND data_type IN "
        "('timestamp with time zone', 'timestamp without time zone') AND table_name IN ("
        + ", ".join(f"'{table}'" for table in APP_TABLES)
        + ") ORDER BY table_name, ordinal_position",
    )
    by_table: dict[str, list[str]] = {}
    for row in columns:
        by_table.setdefault(row["table_name"], []).append(row["column_name"])
    created_at_tables = {
        table for table, ts_cols in by_table.items() if "created_at" in ts_cols
    }
    _require(
        created_at_tables == EXPECTED_CREATED_AT_TABLES,
        "created_at table set mismatch: extra="
        f"{sorted(created_at_tables - EXPECTED_CREATED_AT_TABLES)} missing="
        f"{sorted(EXPECTED_CREATED_AT_TABLES - created_at_tables)}",
    )

    min_created: datetime | None = None
    max_created: datetime | None = None
    for table, ts_cols in by_table.items():
        if "created_at" in ts_cols:
            counts = query_rows(
                ctx.validation_url,
                f"SELECT count(*) AS total, count(DISTINCT created_at) AS distinct_count "
                f"FROM {_quote_ident(table)}",
            )[0]
            _require(
                int(counts["total"]) == int(counts["distinct_count"]),
                f"{table}: created_at not unique ({counts['total']} rows, "
                f"{counts['distinct_count']} distinct)",
            )
        if "created_at" in ts_cols and "updated_at" in ts_cols:
            if table == "food_logs":
                bad_lt = query_int(
                    ctx.validation_url,
                    "SELECT count(*) FROM food_logs WHERE updated_at < created_at",
                )
                _require(bad_lt == 0, f"food_logs: {bad_lt} rows have updated_at < created_at")
                edited_count = query_int(
                    ctx.validation_url,
                    "SELECT count(*) FROM food_logs WHERE updated_at > created_at",
                )
                expected_edited = _expected_edited_log_count(ctx)
                _require(
                    edited_count == expected_edited,
                    f"food_logs: edited count {edited_count} != expected plan {expected_edited}",
                )
            else:
                not_strict = query_int(
                    ctx.validation_url,
                    f"SELECT count(*) FROM {_quote_ident(table)} "
                    "WHERE updated_at <= created_at",
                )
                _require(
                    not_strict == 0,
                    f"{table}: {not_strict} rows have updated_at <= created_at",
                )
        for column in ts_cols:
            stats = query_rows(
                ctx.validation_url,
                f"SELECT count({_quote_ident(column)}) AS non_null, "
                f"min({_quote_ident(column)})::text AS min_ts, "
                f"max({_quote_ident(column)})::text AS max_ts "
                f"FROM {_quote_ident(table)}",
            )[0]
            non_null = int(stats["non_null"])
            if non_null == 0:
                continue
            if column == "created_at":
                total = query_int(
                    ctx.validation_url, f"SELECT count(*) FROM {_quote_ident(table)}"
                )
                _require(
                    non_null == total,
                    f"{table}.created_at has NULLs ({non_null}/{total})",
                )
            min_ts = parse_ts(stats["min_ts"])
            max_ts = parse_ts(stats["max_ts"])
            _require(
                math.isfinite(min_ts.timestamp()) and math.isfinite(max_ts.timestamp()),
                f"{table}.{column}: non-finite timestamp",
            )
            if column != "expires_at":
                _require(
                    MIN_TIMESTAMP <= min_ts <= MAX_NON_EXPIRY_TIMESTAMP
                    and MIN_TIMESTAMP <= max_ts <= MAX_NON_EXPIRY_TIMESTAMP,
                    f"{table}.{column}: non-expiry timestamp outside "
                    f"[{MIN_TIMESTAMP.isoformat()}, {MAX_NON_EXPIRY_TIMESTAMP.isoformat()}]: "
                    f"{min_ts.isoformat()} .. {max_ts.isoformat()}",
                )
            if column == "created_at":
                min_created = min_ts if min_created is None else min(min_created, min_ts)
                max_created = max_ts if max_created is None else max(max_created, max_ts)
    _require(min_created is not None and max_created is not None, "no created_at timestamps")
    _require(min_created <= NEAR_START, f"min created_at {min_created} not near start")
    _require(max_created >= NEAR_END, f"max created_at {max_created} not near end")

    session_bad = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM sessions WHERE expires_at <= created_at "
        "OR last_seen_at < created_at OR (revoked_at IS NOT NULL AND revoked_at < created_at)",
    )
    _require(session_bad == 0, f"{session_bad} sessions have incoherent timestamps")
    key_bad = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM api_keys WHERE "
        "(expires_at IS NOT NULL AND expires_at <= created_at) "
        "OR (revoked_at IS NOT NULL AND revoked_at < created_at) "
        "OR (last_used_at IS NOT NULL AND last_used_at < created_at)",
    )
    _require(key_bad == 0, f"{key_bad} API keys have incoherent timestamps")
    import_bad = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM imports WHERE "
        "(committed_at IS NOT NULL AND committed_at < created_at) "
        "OR (failed_at IS NOT NULL AND failed_at < created_at)",
    )
    _require(import_bad == 0, f"{import_bad} imports have incoherent timestamps")
    deleted_bad = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM products WHERE deleted_at IS NOT NULL AND deleted_at < created_at",
    )
    _require(deleted_bad == 0, f"{deleted_bad} products deleted before creation")
    return (
        f"timestamp columns={len(columns)}; unique created_at on "
        f"{sum(1 for cols in by_table.values() if 'created_at' in cols)} tables; "
        f"edited_logs={_expected_edited_log_count(ctx)}; "
        f"min_created={min_created.isoformat()}; max_created={max_created.isoformat()}"
    )


def check_goal_versions_coherent(ctx: Context) -> str:
    rows = query_rows(
        ctx.validation_url,
        "SELECT id::text AS id, user_id::text AS user_id, effective_from::text AS effective_from, "
        "calorie_target, protein_target_g, carbs_target_g, fat_target_g, "
        "created_at::text AS created_at, updated_at::text AS updated_at "
        "FROM goal_target_versions ORDER BY user_id, effective_from",
    )
    _require(4 <= len(rows) <= 5, f"goal row count {len(rows)} not in 4..5")
    pairs = {(row["user_id"], row["effective_from"]) for row in rows}
    _require(len(pairs) == len(rows), "duplicate (user_id, effective_from) goal rows")
    for row in rows:
        cal = float(row["calorie_target"])
        p = float(row["protein_target_g"])
        c = float(row["carbs_target_g"])
        f = float(row["fat_target_g"])
        expected = 4 * p + 4 * c + 9 * f
        _require(
            canonical.canonical_amount(cal) == canonical.canonical_amount(expected),
            f"goal row {row['id']} violates macro formula: {cal} != {expected}",
        )
        created = parse_ts(row["created_at"])
        updated = parse_ts(row["updated_at"])
        _require(updated >= created, f"goal row {row['id']} updated_at < created_at")

    by_user: dict[str, list[dict[str, Any]]] = {}
    for row in rows:
        by_user.setdefault(row["user_id"], []).append(row)
    for user_id, user_rows in by_user.items():
        by_effective = sorted(user_rows, key=lambda r: r["effective_from"])
        by_created = sorted(user_rows, key=lambda r: parse_ts(r["created_at"]))
        _require(
            [r["id"] for r in by_effective] == [r["id"] for r in by_created],
            f"user {user_id}: effective_from order differs from created_at order",
        )
        created_times = [parse_ts(r["created_at"]) for r in by_effective]
        _require(
            all(a < b for a, b in zip(created_times, created_times[1:])),
            f"user {user_id}: created_at not strictly increasing with effective_from",
        )
    refs_dates = json.loads(ctx.seed_refs_path.read_text(encoding="utf-8"))["dates"]
    goal_before = date.fromisoformat(refs_dates["goal_before"])
    goal_between = date.fromisoformat(refs_dates["goal_between"])
    goal_after = date.fromisoformat(refs_dates["goal_after"])
    alex_id = _user_profile_id(ctx, "alex")
    sam_id = _user_profile_id(ctx, "sam")
    _require(alex_id in by_user and by_user[alex_id], "alex has no goal versions")
    _require(sam_id in by_user and by_user[sam_id], "sam has no goal versions")
    for user_id, user_rows in by_user.items():
        effective_dates = [date.fromisoformat(r["effective_from"]) for r in user_rows]
        _require(
            min(effective_dates) > goal_before,
            f"user {user_id} earliest effective_from is not after goal_before",
        )
        _require(
            max(effective_dates) <= goal_after,
            f"user {user_id} has an effective_from after goal_after",
        )
    alex_rows = by_user[alex_id]
    _require(len(alex_rows) >= 2, "alex needs multiple goal versions")
    alex_effective = [date.fromisoformat(r["effective_from"]) for r in alex_rows]
    _require(
        any(d <= goal_between for d in alex_effective)
        and any(d > goal_between for d in alex_effective),
        "alex goal versions do not bracket goal_between",
    )
    return f"rows={len(rows)}; users={len(by_user)} (alex+sam); formula+ordering coherent"


def check_session_and_api_key_security_stamps(ctx: Context) -> str:
    identity_bad = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM identities WHERE session_security_stamp IS NULL "
        "OR session_security_stamp = '00000000-0000-0000-0000-000000000000'",
    )
    _require(identity_bad == 0, f"{identity_bad} identities have nil security stamp")
    session_placeholder = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM sessions WHERE identity_security_stamp IS NULL "
        "OR identity_security_stamp = 'ffffffff-ffff-ffff-ffff-ffffffffffff' "
        "OR identity_security_stamp = '00000000-0000-0000-0000-000000000000'",
    )
    _require(session_placeholder == 0, f"{session_placeholder} sessions have placeholder stamp")
    key_bad_stamp = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM api_keys WHERE identity_security_stamp IS NULL "
        "OR identity_security_stamp = 'ffffffff-ffff-ffff-ffff-ffffffffffff' "
        "OR identity_security_stamp = '00000000-0000-0000-0000-000000000000'",
    )
    _require(key_bad_stamp == 0, f"{key_bad_stamp} API keys have nil/placeholder stamp")

    active_session_mismatch = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM sessions s JOIN identities i ON i.id = s.identity_id "
        f"WHERE s.revoked_at IS NULL AND s.expires_at > {VALIDATION_NOW_SQL} AND i.status = 'active' "
        "AND s.identity_security_stamp <> i.session_security_stamp",
    )
    _require(
        active_session_mismatch == 0,
        f"{active_session_mismatch} usable active sessions have stale stamps",
    )
    active_session_valid = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM sessions s JOIN identities i ON i.id = s.identity_id "
        f"WHERE s.revoked_at IS NULL AND s.expires_at > {VALIDATION_NOW_SQL} AND i.status = 'active' "
        "AND s.identity_security_stamp = i.session_security_stamp",
    )
    _require(active_session_valid > 0, "no valid active session matching identity stamp")
    active_key_mismatch = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM api_keys k JOIN identities i ON i.id = k.identity_id "
        f"WHERE k.revoked_at IS NULL AND (k.expires_at IS NULL OR k.expires_at > {VALIDATION_NOW_SQL}) "
        "AND i.status = 'active' AND k.identity_security_stamp <> i.session_security_stamp",
    )
    _require(
        active_key_mismatch == 0,
        f"{active_key_mismatch} usable active API keys have stale stamps",
    )
    active_key_valid = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM api_keys k JOIN identities i ON i.id = k.identity_id "
        f"WHERE k.revoked_at IS NULL AND (k.expires_at IS NULL OR k.expires_at > {VALIDATION_NOW_SQL}) "
        "AND i.status = 'active' AND k.identity_security_stamp = i.session_security_stamp",
    )
    _require(active_key_valid > 0, "no valid active API key matching identity stamp")
    stale_sessions = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM sessions s JOIN identities i ON i.id = s.identity_id "
        "WHERE s.identity_security_stamp <> i.session_security_stamp",
    )
    _require(stale_sessions > 0, "no password-reset/disabled stale sessions")
    revoked_sessions = query_int(
        ctx.validation_url, "SELECT count(*) FROM sessions WHERE revoked_at IS NOT NULL"
    )
    expired_sessions = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM sessions WHERE revoked_at IS NULL "
        f"AND expires_at <= {VALIDATION_NOW_SQL}",
    )
    revoked_keys = query_int(
        ctx.validation_url, "SELECT count(*) FROM api_keys WHERE revoked_at IS NOT NULL"
    )
    expired_keys = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM api_keys WHERE revoked_at IS NULL "
        f"AND expires_at <= {VALIDATION_NOW_SQL}",
    )
    disabled = query_int(
        ctx.validation_url, "SELECT count(*) FROM identities WHERE status = 'disabled'"
    )
    _require(
        revoked_sessions > 0
        and expired_sessions > 0
        and revoked_keys > 0
        and expired_keys > 0
        and disabled > 0
        and stale_sessions > 0,
        "deliberately invalidated session/key/identity rows missing",
    )
    far_future_cutoff = "TIMESTAMPTZ '2030-01-01T00:00:00Z'"
    not_far_sessions = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM sessions s JOIN identities i ON i.id = s.identity_id "
        f"WHERE s.revoked_at IS NULL AND s.expires_at > {VALIDATION_NOW_SQL} "
        f"AND i.status = 'active' AND s.identity_security_stamp = i.session_security_stamp "
        f"AND (s.expires_at IS NULL OR s.expires_at < {far_future_cutoff})",
    )
    _require(
        not_far_sessions == 0,
        f"{not_far_sessions} active sessions expire before 2030",
    )
    not_far_keys = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM api_keys k JOIN identities i ON i.id = k.identity_id "
        f"WHERE k.revoked_at IS NULL AND (k.expires_at IS NULL OR k.expires_at > {VALIDATION_NOW_SQL}) "
        f"AND i.status = 'active' AND k.identity_security_stamp = i.session_security_stamp "
        f"AND (k.expires_at IS NULL OR k.expires_at < {far_future_cutoff})",
    )
    _require(not_far_keys == 0, f"{not_far_keys} active API keys expire before 2030")
    return (
        f"active_valid sessions={active_session_valid}, keys={active_key_valid}; "
        f"invalidated sessions(revoked/expired/stale)="
        f"{revoked_sessions}/{expired_sessions}/{stale_sessions}; "
        f"keys(revoked/expired)={revoked_keys}/{expired_keys}; disabled={disabled}"
    )


def _shortest_float_string(value: float) -> str:
    if value == 0.0:
        return "0"
    negative, digits, point_pos = canonical._shortest_float_decimal(value)
    return canonical._expand_decimal(negative, digits, point_pos)


def check_idempotency_fingerprints(ctx: Context) -> str:
    rows = query_rows(
        ctx.validation_url,
        "SELECT id::text AS id, user_id::text AS user_id, "
        "idempotency_key, request_fingerprint, log_date::text AS log_date, "
        "meal_slot, device_timezone, item_product_id::text AS item_product_id, "
        "item_meal_id::text AS item_meal_id, quantity, unit, notes "
        "FROM food_logs WHERE request_fingerprint IS NOT NULL",
    )
    _require(rows, "no idempotency-keyed food logs with fingerprint")
    seen_pairs: set[tuple[str, str]] = set()
    for row in rows:
        fingerprint = row["request_fingerprint"]
        _require(
            isinstance(fingerprint, str)
            and re.fullmatch(r"[0-9a-f]{64}", fingerprint) is not None,
            f"bad request_fingerprint format: {fingerprint!r}",
        )
        key = row["idempotency_key"]
        _require(key is not None, "request_fingerprint without idempotency_key")
        _require(
            isinstance(key, str) and 1 <= len(key) <= 128,
            f"bad idempotency_key length: {key!r}",
        )
        pair = (row["user_id"], key)
        _require(pair not in seen_pairs, f"duplicate idempotency key per user: {pair!r}")
        seen_pairs.add(pair)

    chosen = next(
        (row for row in rows if row["idempotency_key"] == "seed-idem-alex-001"),
        None,
    )
    _require(
        chosen is not None,
        "named seeded idempotency log 'seed-idem-alex-001' is missing",
    )
    if chosen["item_product_id"] is not None:
        item_type = "product"
        item_id = chosen["item_product_id"]
    else:
        item_type = "meal"
        item_id = chosen["item_meal_id"]
    payload = {
        "log_date": chosen["log_date"],
        "meal_slot": chosen["meal_slot"],
        "device_timezone": chosen["device_timezone"],
        "item_type": item_type,
        "item_id": item_id.lower(),
        "quantity_amount": _shortest_float_string(float(chosen["quantity"])),
        "quantity_unit": chosen["unit"],
        "notes": chosen["notes"],
    }
    encoded = json.dumps(
        payload, ensure_ascii=False, separators=(",", ":"), allow_nan=False
    ).encode("utf-8")
    computed = hashlib.sha256(encoded).hexdigest()
    _require(
        computed == chosen["request_fingerprint"],
        f"fingerprint mismatch for {chosen['idempotency_key']}: "
        f"computed={computed} stored={chosen['request_fingerprint']} payload={payload!r}",
    )
    return (
        f"keyed_logs={len(rows)}; verified_key={chosen['idempotency_key']}; "
        f"fingerprint={computed[:12]}…"
    )


def check_foreign_key_integrity(ctx: Context) -> str:
    fks = query_rows(
        ctx.validation_url,
        "SELECT c.conname, cn.nspname AS child_schema, cc.relname AS child_table, "
        "fn.nspname AS parent_schema, fc.relname AS parent_table, c.convalidated, "
        "(SELECT json_agg(a.attname ORDER BY k.ord) FROM unnest(c.conkey) "
        " WITH ORDINALITY k(attnum, ord) JOIN pg_attribute a "
        " ON a.attrelid = c.conrelid AND a.attnum = k.attnum) AS child_cols, "
        "(SELECT json_agg(a.attname ORDER BY k.ord) FROM unnest(c.confkey) "
        " WITH ORDINALITY k(attnum, ord) JOIN pg_attribute a "
        " ON a.attrelid = c.confrelid AND a.attnum = k.attnum) AS parent_cols "
        "FROM pg_constraint c "
        "JOIN pg_class cc ON cc.oid = c.conrelid "
        "JOIN pg_namespace cn ON cn.oid = cc.relnamespace "
        "JOIN pg_class fc ON fc.oid = c.confrelid "
        "JOIN pg_namespace fn ON fn.oid = fc.relnamespace "
        "WHERE c.contype = 'f' AND cn.nspname = 'public' ORDER BY c.conname",
    )
    _require(fks, "no foreign key constraints found")
    actual_fk_set = {
        (
            fk["child_table"],
            tuple(fk["child_cols"]),
            fk["parent_table"],
            tuple(fk["parent_cols"]),
        )
        for fk in fks
    }
    _require(
        actual_fk_set == EXPECTED_FK_SET,
        "foreign key set mismatch: extra="
        f"{sorted(actual_fk_set - EXPECTED_FK_SET)} missing="
        f"{sorted(EXPECTED_FK_SET - actual_fk_set)}",
    )
    for fk in fks:
        _require(
            bool(fk["convalidated"]),
            f"FK {fk['conname']} is not validated",
        )
        child_cols = fk["child_cols"]
        parent_cols = fk["parent_cols"]
        _require(
            len(child_cols) == len(parent_cols) and child_cols,
            f"FK {fk['conname']} has malformed columns",
        )
        child_table = (
            f'{_quote_ident(fk["child_schema"])}.{_quote_ident(fk["child_table"])}'
        )
        parent_table = (
            f'{_quote_ident(fk["parent_schema"])}.{_quote_ident(fk["parent_table"])}'
        )
        non_null = " AND ".join(
            f"c.{_quote_ident(col)} IS NOT NULL" for col in child_cols
        )
        match = " AND ".join(
            f"p.{_quote_ident(pcol)} = c.{_quote_ident(ccol)}"
            for ccol, pcol in zip(child_cols, parent_cols)
        )
        violations = query_int(
            ctx.validation_url,
            f"SELECT count(*) FROM {child_table} c WHERE {non_null} "
            f"AND NOT EXISTS (SELECT 1 FROM {parent_table} p WHERE {match})",
        )
        _require(
            violations == 0,
            f"FK {fk['conname']} has {violations} orphaned child rows",
        )

    invalid_checks = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM pg_constraint WHERE contype = 'c' "
        "AND connamespace = 'public'::regnamespace AND NOT convalidated",
    )
    _require(invalid_checks == 0, f"{invalid_checks} CHECK constraints not validated")
    check_count = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM pg_constraint WHERE contype = 'c' "
        "AND connamespace = 'public'::regnamespace",
    )
    _require(check_count > 0, "no CHECK constraints found")

    jsonb_columns = query_rows(
        ctx.validation_url,
        "SELECT table_name, column_name FROM information_schema.columns "
        "WHERE table_schema = 'public' AND data_type = 'jsonb' AND table_name IN ("
        + ", ".join(f"'{table}'" for table in APP_TABLES)
        + ") ORDER BY table_name, column_name",
    )
    expected_jsonb_columns = {
        ("auth_audit_events", "metadata"),
        ("import_errors", "raw_payload"),
        ("staging_product_nutrients", "raw_payload"),
        ("staging_product_servings", "raw_payload"),
        ("staging_products", "raw_payload"),
    }
    actual_jsonb_columns = {
        (col["table_name"], col["column_name"]) for col in jsonb_columns
    }
    _require(
        actual_jsonb_columns == expected_jsonb_columns,
        "jsonb column set mismatch: extra="
        f"{sorted(actual_jsonb_columns - expected_jsonb_columns)} missing="
        f"{sorted(expected_jsonb_columns - actual_jsonb_columns)}",
    )
    for table_name, column_name in (
        ("import_errors", "raw_payload"),
        ("auth_audit_events", "metadata"),
    ):
        fixture_count = query_int(
            ctx.validation_url,
            f"SELECT count(*) FROM {_quote_ident(table_name)} "
            f"WHERE {_quote_ident(column_name)} IS NOT NULL",
        )
        _require(
            fixture_count > 0,
            f"{table_name}.{column_name} has no non-null fixture rows",
        )

    both_items = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM food_logs "
        "WHERE (item_product_id IS NOT NULL)::int + (item_meal_id IS NOT NULL)::int > 1",
    )
    _require(both_items == 0, f"{both_items} food logs reference both product and meal")
    origin_bad = query_int(
        ctx.validation_url,
        "SELECT count(*) FROM products WHERE NOT ("
        "(source = 'USER' AND user_id IS NOT NULL AND source_id IS NULL AND barcode IS NULL) "
        "OR (source IN ('OFF', 'USDA', 'IFCT', 'INDB') AND user_id IS NULL "
        "AND source_id IS NOT NULL AND btrim(source_id) <> ''))",
    )
    _require(origin_bad == 0, f"{origin_bad} products violate origin consistency")
    return (
        f"fks={len(fks)} (explicit expected set) validated with 0 violations; "
        f"checks={check_count}; jsonb fixture columns verified; item/origin checks passed"
    )


def _load_snapshot_dir(directory: Path) -> tuple[dict[str, Any], dict[str, dict[str, Any]]]:
    index_path = directory / "index.json"
    _require(index_path.is_file(), f"snapshot index missing: {index_path}")
    index = json.loads(index_path.read_text(encoding="utf-8"))
    _require(isinstance(index.get("requests"), list), "snapshot index has no requests list")
    files: dict[str, dict[str, Any]] = {}
    for entry in index["requests"]:
        file_path = directory / entry["file"]
        _require(file_path.is_file(), f"snapshot file missing: {file_path}")
        files[entry["id"]] = json.loads(file_path.read_text(encoding="utf-8"))
    return index, files


def _assert_snapshot_clean(directory: Path) -> tuple[dict[str, Any], dict[str, dict[str, Any]]]:
    index, files = _load_snapshot_dir(directory)
    entries = {entry["id"]: entry for entry in index["requests"]}
    all_masks = {entry["id"]: tuple(entry.get("masks", [])) for entry in index["requests"]}
    for request_id, entry in entries.items():
        doc = files[request_id]
        _require(
            isinstance(doc, dict) and "status" in doc and "body" in doc,
            f"{request_id}: malformed snapshot file",
        )
        status = int(doc["status"])
        _require(status == int(entry["status"]), f"{request_id}: file/index status mismatch")
        _require(status == int(entry["expected_status"]), f"{request_id}: status != expected")
        _require(status < 500, f"{request_id}: recorded backend failure status {status}")
        normalized = snapshot.normalize_for_request(
            request_id, doc["body"], allowlist=all_masks
        )
        _require(
            normalized == doc["body"],
            f"{request_id}: snapshot body is not in normalized canonical form",
        )
    return index, files


def check_snapshot_request_list_coverage(ctx: Context) -> str:
    index, files = _assert_snapshot_clean(ctx.golden_dir)
    entries = {entry["id"]: entry for entry in index["requests"]}

    refs = snapshot.SeedRefs.from_file(ctx.seed_refs_path)
    specs = snapshot.build_request_specs(refs)
    spec_ids = [spec.id for spec in specs]
    _require(
        [entry["id"] for entry in index["requests"]] == spec_ids,
        "golden snapshot request list differs from the fixed request list",
    )
    expected_masks = {spec.id: list(spec.masks) for spec in specs if spec.masks}
    _require(
        index.get("mask_allowlist") == expected_masks,
        "snapshot mask allowlist differs from documented mask list",
    )
    _require(
        set(expected_masks) <= set(snapshot.MASK_ALLOWLIST),
        "snapshot masks include undocumented requests",
    )
    for spec in specs:
        entry = entries[spec.id]
        _require(entry["method"] == spec.method, f"{spec.id}: method mismatch")
        _require(entry["expected_status"] == spec.expected_status, f"{spec.id}: expected status mismatch")
        _require(entry["masks"] == list(spec.masks), f"{spec.id}: masks mismatch")

    refs_doc = refs.refs
    for user in ("alex", "sam"):
        # Search text/category/barcode + detail statuses.
        search_text = entries[f"{user}-foods-search-text"]
        _require(
            "/api/foods/search" in search_text["path"] and "q=apple" in search_text["path"],
            f"{user}: search text request missing",
        )
        category = entries[f"{user}-foods-search-category-filter"]
        decoded_category_path = urllib.parse.unquote(category["path"])
        expected_category_query = f'q=category:"{refs_doc["search:category"]}"'
        _require(
            expected_category_query in decoded_category_path
            or urllib.parse.quote(expected_category_query) in category["path"],
            f"{user}: category filter missing/incorrect: {category['path']!r}",
        )
        search_ids = (
            f"{user}-foods-search-text",
            f"{user}-foods-search-text-custom-scope",
            f"{user}-foods-search-text-history-scope",
            f"{user}-foods-search-category-filter",
        )
        for search_id in search_ids:
            search_entry = entries[search_id]
            _require(
                search_entry["status"] == 200,
                f"{search_id}: search request not 200",
            )
            _require(
                files[search_id]["body"].get("items"),
                f"{search_id}: search response items empty",
            )
        barcode = entries[f"{user}-foods-barcode-known"]
        _require(
            refs_doc["barcode:known"] in urllib.parse.unquote(barcode["path"]),
            f"{user}: known barcode request uses wrong barcode",
        )
        _require(entries[f"{user}-foods-detail-global"]["status"] == 200, f"{user}: global detail not 200")
        _require(entries[f"{user}-foods-detail-custom"]["status"] == 200, f"{user}: custom detail not 200")
        _require(entries[f"{user}-foods-detail-deleted"]["status"] == 404, f"{user}: deleted detail not 404")
        for edge_kind in ("zero", "tiny", "large"):
            _require(
                entries[f"{user}-foods-detail-edge-{edge_kind}"]["status"] == 200,
                f"{user}: edge-{edge_kind} detail not 200",
            )
        _require(
            refs_doc["product:global-sample-1"] in entries[f"{user}-foods-detail-global"]["path"],
            f"{user}: global detail path wrong",
        )
        _require(
            refs_doc["product:custom-07"] in entries[f"{user}-foods-detail-custom"]["path"],
            f"{user}: custom detail path wrong",
        )
        _require(
            refs_doc["product:deleted"] in entries[f"{user}-foods-detail-deleted"]["path"],
            f"{user}: deleted detail path wrong",
        )

        # Logs on DST days, zero day, sample days, summary/history surfaces.
        _require("log_date=2026-03-08" in entries[f"{user}-logs-dst-spring"]["path"], f"{user}: spring DST path")
        _require("log_date=2026-11-01" in entries[f"{user}-logs-dst-fall"]["path"], f"{user}: fall DST path")
        dates_doc = refs.raw.get("dates", {})
        zero_day = (
            dates_doc["empty_day_alex"]
            if user == "alex"
            else dates_doc["empty_day_sam"]
        )
        _require(
            f"log_date={zero_day}" in entries[f"{user}-logs-zero-day"]["path"],
            f"{user}: zero day path does not use {zero_day}",
        )
        _require(
            files[f"{user}-logs-zero-day"]["body"].get("items") == [],
            f"{user}: zero day response has logs",
        )
        _require(files[f"{user}-logs-dst-spring"]["body"].get("items"), f"{user}: DST spring day empty")
        _require(files[f"{user}-logs-dst-fall"]["body"].get("items"), f"{user}: DST fall day empty")
        for suffix in (
            "logs-summary",
            "logs-recent-items",
            "logs-latest-slots",
            "logs-last-used",
            "goal-before",
            "goal-between",
            "goal-after",
            "meals-list",
            "meal-detail",
            "meal-nutrients",
            "nutrition-details-dst-spring",
            "nutrition-details-goal-between",
        ):
            _require(
                entries[f"{user}-{suffix}"]["status"] == 200,
                f"{user}: {suffix} not 200",
            )
        _require(
            entries[f"{user}-meal-deleted-detail"]["status"] == 404
            and entries[f"{user}-meal-deleted-nutrients"]["status"] == 404,
            f"{user}: deleted-product meal did not record 404",
        )
        _require(
            refs_doc["meal:regular"] in entries[f"{user}-meal-detail"]["path"],
            f"{user}: regular meal path wrong",
        )
        _require(
            refs_doc["meal:with-deleted-product"] in entries[f"{user}-meal-deleted-detail"]["path"],
            f"{user}: deleted meal path wrong",
        )

        # Goal before/between/after expects the right effective version.
        goal_before = files[f"{user}-goal-before"]["body"]
        goal_between = files[f"{user}-goal-between"]["body"]
        goal_after = files[f"{user}-goal-after"]["body"]
        _require(goal_before.get("source") == "default", f"{user}: goal before not default")
        _require(goal_before.get("effective_from") is None, f"{user}: goal before effective_from not null")
        _require(goal_between.get("source") == "saved", f"{user}: goal between not saved")
        _require(goal_after.get("source") == "saved", f"{user}: goal after not saved")
        _require(
            goal_between.get("requested_date") == "2026-06-15"
            and goal_after.get("requested_date") == "2026-12-01",
            f"{user}: goal date echo mismatch",
        )

    sam_normal_day = refs.require_date("sam_normal_day")
    sam_normal_entry = entries.get("sam-logs-normal-day")
    _require(
        sam_normal_entry is not None
        and sam_normal_entry["status"] == 200
        and f"log_date={sam_normal_day}" in sam_normal_entry["path"],
        "sam normal-day log request missing or wrong date",
    )
    _require(
        files["sam-logs-normal-day"]["body"].get("items"),
        "sam normal-day log response is empty",
    )

    # Admin import status/errors for both imports.
    for request_id in (
        "admin-import-staged-status",
        "admin-import-staged-errors",
        "admin-import-errors-status",
        "admin-import-errors-errors",
    ):
        _require(entries[request_id]["status"] == 200, f"{request_id} not 200")
    _require(
        refs_doc["import:staged"] in entries["admin-import-staged-status"]["path"],
        "staged import path wrong",
    )
    _require(
        refs_doc["import:errors"] in entries["admin-import-errors-errors"]["path"],
        "errored import path wrong",
    )
    _require(
        len(files["admin-import-errors-errors"]["body"].get("items", [])) >= 2,
        "committed import errors snapshot has fewer than 2 items",
    )

    # Explicit expected 401/403/404 statuses are recorded, never 5xx.
    expected_statuses = {
        "anonymous-logs-unauthorized": 401,
        "alex-admin-import-forbidden": 403,
        "alex-api-key-session-only-route": 401,
        "alex-foods-detail-deleted": 404,
        "alex-meal-deleted-detail": 404,
    }
    for request_id, status in expected_statuses.items():
        _require(
            entries[request_id]["status"] == status
            and files[request_id]["status"] == status,
            f"{request_id}: expected recorded status {status}",
        )
    _require(
        all(int(entry["status"]) < 500 for entry in index["requests"]),
        "snapshot records a 5xx response",
    )

    # MCP tools/list and read-only tool calls.
    tools_entry = entries["mcp-alex-tools-list"]
    _require(
        tools_entry.get("mcp_method") == "tools/list"
        and tools_entry["status"] == 200,
        "MCP tools/list request missing",
    )
    tools_body = files["mcp-alex-tools-list"]["body"]
    tools = tools_body.get("result", {}).get("tools", [])
    tool_names = {tool.get("name") for tool in tools if isinstance(tool, dict)}
    required_tools = {
        "search_foods",
        "get_food",
        "list_custom_foods",
        "list_logs",
        "get_log",
        "get_daily_summary",
        "list_recent_items",
        "get_latest_slots",
        "get_last_used_items",
    }
    _require(
        required_tools <= tool_names,
        f"MCP tools/list missing tools: {sorted(required_tools - tool_names)}",
    )
    mcp_search_body = files["mcp-alex-call-search-foods"]["body"]
    mcp_search_payloads = []
    result = mcp_search_body.get("result", {}) if isinstance(mcp_search_body, dict) else {}
    content = result.get("content", []) if isinstance(result, dict) else []
    if isinstance(content, list):
        for item in content:
            if not isinstance(item, dict):
                continue
            text = item.get("text")
            if isinstance(text, dict):
                mcp_search_payloads.append(text)
            elif isinstance(text, str):
                try:
                    parsed = json.loads(text)
                except json.JSONDecodeError:
                    continue
                if isinstance(parsed, dict):
                    mcp_search_payloads.append(parsed)
    _require(
        entries["mcp-alex-call-search-foods"]["status"] == 200
        and any(payload.get("items") for payload in mcp_search_payloads),
        "mcp-alex-call-search-foods: search_foods returned no items",
    )
    called_tools = set()
    for entry in index["requests"]:
        if entry.get("mcp_kind") != "tools/call":
            continue
        _require(entry["status"] == 200, f"{entry['id']}: MCP tool call not 200")
        body = files[entry["id"]]["body"]
        result = body.get("result", {})
        _require(result.get("isError") is not True, f"{entry['id']}: MCP tool error result")
        if entry.get("mcp_tool"):
            called_tools.add(entry["mcp_tool"])
    _require(
        {"search_foods", "get_food", "list_custom_foods", "list_logs", "get_log",
         "get_daily_summary", "list_recent_items", "get_latest_slots",
         "get_last_used_items"} <= called_tools,
        f"MCP read-only tool calls incomplete: {sorted(called_tools)}",
    )
    _require(
        len(files) == len(specs),
        "golden snapshot file count differs from request count",
    )
    return (
        f"requests={len(index['requests'])}; snapshot files={len(files)}; "
        f"mcp_tools={len(tool_names)}; called_read_tools={len(called_tools)}; "
        f"masked_requests={len(expected_masks)}; statuses=never 5xx"
    )


def _env_with_uv() -> dict[str, str]:
    env = os.environ.copy()
    if shutil.which("uv", path=env.get("PATH")) is not None:
        return env
    for candidate in sorted(Path("/nix/store").glob("*-uv-*/bin/uv")):
        if candidate.is_file() and os.access(candidate, os.X_OK):
            env["PATH"] = str(candidate.parent) + os.pathsep + env.get("PATH", "")
            return env
    return env


def _run_validation_load(ctx: Context) -> None:
    just_binary = shutil.which("just")
    if just_binary:
        env = _env_with_uv()
        env["CALCO_VALIDATION_DB_URL"] = ctx.validation_url
        env["CALCO_VALIDATION_DUMP"] = str(ctx.dump_path)
        env["CALCO_VALIDATION_MANIFEST"] = str(ctx.manifest_path)
        env["CALCO_VALIDATION_GOLDEN_DIR"] = str(ctx.golden_dir)
        env["CALCO_VALIDATION_REFS"] = str(ctx.seed_refs_path)
        proc = subprocess.run(
            [just_binary, "validation-load"],
            cwd=REPO_ROOT,
            env=env,
            capture_output=True,
            text=True,
            timeout=180,
        )
        _require(
            proc.returncode == 0,
            f"just validation-load failed ({proc.returncode}): "
            f"{proc.stderr.strip() or proc.stdout.strip()}",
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
            capture_output=True,
            text=True,
            timeout=180,
        )
        _require(
            proc.returncode == 0,
            f"load.py failed ({proc.returncode}): {proc.stderr.strip() or proc.stdout.strip()}",
        )


def _recompute_manifest_matches(ctx: Context) -> None:
    expected = json.loads(ctx.manifest_path.read_text(encoding="utf-8"))
    actual = freeze.compute_manifest(ctx.validation_url)
    _require(
        actual.get("format_version") == expected.get("format_version")
        and actual["tables"] == expected.get("tables"),
        "restored DB manifest tables (row counts/checksums/column_types) "
        "differ from manifest.json",
    )


def _capture_snapshot(ctx: Context, out_dir: Path) -> None:
    proc = subprocess.run(
        [
            sys.executable,
            str(TOOL_DIR / "api_snapshot.py"),
            "capture",
            "--base-url",
            ctx.backend_url,
            "--refs",
            str(ctx.seed_refs_path),
            "--out",
            str(out_dir),
            "--db-url",
            ctx.validation_url,
        ],
        cwd=TOOL_DIR,
        capture_output=True,
        text=True,
        timeout=300,
    )
    _require(
        proc.returncode == 0,
        f"api_snapshot capture failed ({proc.returncode}): "
        f"{proc.stderr.strip() or proc.stdout.strip()}",
    )


def _diff_snapshot_dirs(old_dir: Path, new_dir: Path) -> None:
    old_files = sorted(p.name for p in old_dir.iterdir() if p.is_file())
    new_files = sorted(p.name for p in new_dir.iterdir() if p.is_file())
    _require(old_files == new_files, f"snapshot file lists differ: {old_files} vs {new_files}")
    for name in old_files:
        _require(
            (old_dir / name).read_bytes() == (new_dir / name).read_bytes(),
            f"snapshot file bytes differ: {name}",
        )
    proc = subprocess.run(
        [
            sys.executable,
            str(TOOL_DIR / "api_snapshot.py"),
            "diff",
            str(old_dir),
            str(new_dir),
        ],
        cwd=TOOL_DIR,
        capture_output=True,
        text=True,
        timeout=120,
    )
    _require(
        proc.returncode == 0,
        f"api_snapshot diff reported differences ({old_dir} vs {new_dir}): "
        f"{proc.stdout.strip()}",
    )


def check_restore_snapshot_idempotence(ctx: Context) -> str:
    _require(ctx.dump_path.is_file(), f"golden dump missing: {ctx.dump_path}")
    _require(ctx.manifest_path.is_file(), f"manifest missing: {ctx.manifest_path}")
    _require(ctx.seed_refs_path.is_file(), f"seed refs missing: {ctx.seed_refs_path}")
    _require(ctx.golden_dir.is_dir(), f"golden snapshot dir missing: {ctx.golden_dir}")

    # Ensure the golden snapshot itself is clean and free of backend failures.
    _assert_snapshot_clean(ctx.golden_dir)

    with tempfile.TemporaryDirectory(prefix="calco-restore-") as temp_root:
        dir_a = Path(temp_root) / "A"
        dir_b = Path(temp_root) / "B"
        backend = seed.BackendProcess(ctx.validation_url, ctx.backend_url)
        try:
            for target in (dir_a, dir_b):
                backend.stop()
                _run_validation_load(ctx)
                _recompute_manifest_matches(ctx)
                backend.start()
                _capture_snapshot(ctx, target)
                backend.stop()
        finally:
            backend.stop()

        _assert_snapshot_clean(dir_a)
        _assert_snapshot_clean(dir_b)
        _diff_snapshot_dirs(dir_a, dir_b)
        _diff_snapshot_dirs(dir_a, ctx.golden_dir)
        _diff_snapshot_dirs(dir_b, ctx.golden_dir)
        # Capture logs sessions in and can bump API-key last_used_at; leave the
        # validation database restored to the frozen golden state so follow-up
        # read-only checks (live counts == manifest) remain valid.
        _run_validation_load(ctx)
        _recompute_manifest_matches(ctx)
    return (
        "two load+capture cycles: manifest matched before each capture and after "
        "final restore; A==B==golden byte-for-byte; no 5xx recorded; left DB "
        "restored to frozen golden state"
    )


CHECK_FUNCTIONS: dict[str, Callable[[Context], str]] = {
    "dev_db_write_guard": check_dev_db_write_guard,
    "dev_db_row_counts_unchanged": check_dev_db_row_counts_unchanged,
    "schema_table_coverage": check_schema_table_coverage,
    "seed_catalog_and_journal_coverage": check_seed_catalog_and_journal_coverage,
    "seed_auth_and_import_coverage": check_seed_auth_and_import_coverage,
    "alex_date_and_slot_coverage": check_alex_date_and_slot_coverage,
    "sam_gaps_and_dst_coverage": check_sam_gaps_and_dst_coverage,
    "log_timezone_coherence": check_log_timezone_coherence,
    "created_at_uniqueness_and_timestamps": check_created_at_uniqueness_and_timestamps,
    "goal_versions_coherent": check_goal_versions_coherent,
    "session_and_api_key_security_stamps": check_session_and_api_key_security_stamps,
    "idempotency_fingerprints": check_idempotency_fingerprints,
    "foreign_key_integrity": check_foreign_key_integrity,
    "snapshot_request_list_coverage": check_snapshot_request_list_coverage,
    "restore_snapshot_idempotence": check_restore_snapshot_idempotence,
}


def _build_context() -> Context:
    validation_url = os.environ.get(
        "CALCO_VALIDATION_DB_URL", DEFAULT_VALIDATION_DB_URL
    )
    dev_url = os.environ.get("CALCO_DEV_DB_URL", DEFAULT_DEV_DB_URL)
    backend_url = require_validation_backend(
        os.environ.get("CALCO_VALIDATION_URL", DEFAULT_BACKEND_URL)
    )
    require_validation_target(validation_url)
    require_dev_source(dev_url)
    return Context(
        validation_url=validation_url,
        dev_url=dev_url,
        backend_url=backend_url,
        golden_dir=Path(
            os.environ.get("CALCO_VALIDATION_GOLDEN_DIR", str(DEFAULT_GOLDEN_DIR))
        ),
        manifest_path=Path(
            os.environ.get("CALCO_VALIDATION_MANIFEST", str(DEFAULT_MANIFEST))
        ),
        dump_path=Path(os.environ.get("CALCO_VALIDATION_DUMP", str(DEFAULT_DUMP))),
        seed_refs_path=Path(
            os.environ.get("CALCO_VALIDATION_REFS", str(DEFAULT_SEED_REFS))
        ),
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Run Phase 0 validation acceptance checks."
    )
    parser.add_argument(
        "--only",
        choices=CHECK_NAMES,
        default=None,
        help="run a single named check",
    )
    args = parser.parse_args(argv)
    try:
        ctx = _build_context()
    except (DbGuardError, CheckFailure) as exc:
        print(f"FAIL context: {exc}", file=sys.stderr)
        return 2
    names = [args.only] if args.only else list(CHECK_NAMES)

    try:
        before_dev = dev_content_snapshot(ctx.dev_url)
        ctx.dev_before_snapshot = before_dev
    except Exception as exc:
        print(f"FAIL dev_db_snapshot_before: {exc}", file=sys.stderr)
        return 1

    failures: list[str] = []
    try:
        for name in names:
            try:
                detail = CHECK_FUNCTIONS[name](ctx)
            except Exception as exc:  # noqa: BLE001 - report every check
                failures.append(name)
                print(f"FAIL {name}: {exc}")
            else:
                print(f"PASS {name}: {detail}")
    finally:
        try:
            after_dev = dev_content_snapshot(ctx.dev_url)
        except Exception as exc:
            failures.append("dev_db_snapshot_after")
            print(f"FAIL dev_db_snapshot_after: {exc}")
            after_dev = None
        if after_dev is not None and after_dev != before_dev:
            changed = [
                table
                for table in sorted(set(before_dev) | set(after_dev))
                if before_dev.get(table) != after_dev.get(table)
            ]
            failures.append("dev_db_row_counts_unchanged_wrapper")
            print(
                "FAIL dev_db_row_counts_unchanged: dev DB content checksums "
                f"changed for tables: {changed}"
            )

    if failures:
        print(f"\n{len(failures)} check(s) failed: {', '.join(failures)}")
        return 1
    print(f"\nAll {len(names)} check(s) passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
