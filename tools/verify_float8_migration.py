#!/usr/bin/env python3
"""Verify the NUMERIC -> double precision migration (Step A rehearsal).

Two phases, run against one database URL:

  1. Before migrating (NUMERIC columns still in place)::

         DATABASE_URL=postgres://... python3 tools/verify_float8_migration.py snapshot

     Copies every amount column (with its primary key) into a
     ``float8_verify`` schema inside the same database.

  2. After ``sqlx migrate run`` applies
     ``20261215000000_numeric_to_double_precision``::

         DATABASE_URL=postgres://... python3 tools/verify_float8_migration.py compare

     Joins each snapshot back to the migrated table on its primary key and
     checks every row against the *nearest-f64* conversion oracle: the
     stored float8 (read back through Python ``float`` on psql's
     shortest-form text, which round-trips to the exact stored bits)
     must be the correctly rounded nearest double to the old NUMERIC
     value, i.e. ``|old - Decimal(stored)| <= 0.5 ulp(stored)`` per row
     (exactly zero when the old value is zero). This gate is tight
     enough to catch 6dp truncation or any other value mangling
     (error ~1e-16 relative for honest conversion), while row counts
     (old / new / matched) and null mismatches catch rows appearing,
     disappearing, or changing nullness between phases. Exits non-zero
     on any failure. Temporary index names in the snapshot schema are
     the script's own.

     Rows in flight: snapshot and compare are separate phases by
     design, so writes between them are detected, not hidden: inserts
     or deletes trip the count gate, amount updates trip the oracle.
     Run the rehearsal against a quiesced database (or accept that
     in-flight writes fail the gate and re-run). The snapshot is taken
     table by table, so a write during the snapshot itself can also
     surface as a count mismatch; quiesce writes for the whole
     snapshot -> migrate -> compare sequence.

  3. ``cleanup`` drops the ``float8_verify`` schema.

  4. API JSON diff (the deploy gate against a restored production
     dump): run the pre-switch backend against a restored dump on one
     port and the post-switch backend against the migrated copy on
     another, then::

         python3 tools/verify_float8_migration.py api-diff \
             --old-base-url http://127.0.0.1:4101 \
             --new-base-url http://127.0.0.1:4102 \
             --cookie-env CALCO_DIFF_COOKIE \
             --path '/api/products/search?q=apple' --path /api/goals/current ...

     (adjust paths to the fixed request list: product search/details,
     diary day, history, goals, meal nutrients; MCP needs its own
     transport-level check). The diff is deep JSON equality: amount
     strings must be identical except that legacy values with more
     than 6 decimal places are trimmed to 6dp on the wire and computed
     artifacts (e.g. ``0.30000000000000004``) collapse to their
     canonical form — review every reported difference against that
     rule before signing off. This step is a manual deploy gate: the
     script can fetch and diff, but choosing the request list and
     judging residual differences is the operator's job. No production
     verification is claimed by the script's local tests.

psql must be on PATH (the script shells out to it, like the importer
harness). No production data is accessed unless DATABASE_URL points at it;
the rehearsal was tested against a seeded local database.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import subprocess
import sys
import urllib.error
import urllib.request
from decimal import Decimal, getcontext

getcontext().prec = 80

# table -> (primary-key columns, amount column converted by the migration)
COLUMNS: dict[str, tuple[tuple[str, ...], str]] = {
    "units": (("code",), "canonical_grams"),
    "products": (("id",), "default_quantity"),
    "product_nutrients": (("product_id", "nutrient_id"), "amount_per_100g"),
    "product_servings": (("id",), "grams_per_unit"),
    "food_logs": (("id",), "quantity"),
    "food_log_nutrients": (("food_log_id", "nutrient_id"), "amount"),
    "meals": (("id",), "total_quantity_amount"),
    "meal_components": (("id",), "quantity"),
    "staging_product_nutrients": (
        ("import_id", "source", "source_id", "nutrient_code"),
        "amount_per_100g",
    ),
    "staging_product_servings": (
        ("import_id", "source", "source_id", "unit"),
        "grams_per_unit",
    ),
    "goal_target_versions": (("id",), "calorie_target"),
    "goal_target_versions_protein": (("id",), "protein_target_g"),
    "goal_target_versions_carbs": (("id",), "carbs_target_g"),
    "goal_target_versions_fat": (("id",), "fat_target_g"),
}

# goal_target_versions has four converted columns on one table; the map
# above keys them by snapshot name and resolves the live table below.
LIVE_TABLE = {
    name: "goal_target_versions" if name.startswith("goal_target_versions") else name
    for name in COLUMNS
}

SCHEMA = "float8_verify"
DEFAULT_URL = "postgres://calco:calco@localhost:5432/calco"


def _psql(url: str, sql: str) -> list[str]:
    result = subprocess.run(
        ["psql", url, "-A", "-t", "-v", "ON_ERROR_STOP=1", "-c", sql],
        text=True,
        capture_output=True,
        check=False,
    )
    if result.returncode != 0:
        raise RuntimeError(
            f"psql failed: {sql}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    return [line for line in result.stdout.splitlines() if line != ""]


def _udt_name(url: str, table: str, column: str) -> str:
    rows = _psql(
        url,
        "SELECT udt_name FROM information_schema.columns "
        f"WHERE table_schema = 'public' AND table_name = '{table}' "
        f"AND column_name = '{column}'",
    )
    if not rows:
        raise RuntimeError(f"column {table}.{column} not found")
    return rows[0]


def snapshot(url: str) -> None:
    _psql(url, f"CREATE SCHEMA IF NOT EXISTS {SCHEMA}")
    for name, (pk, column) in COLUMNS.items():
        table = LIVE_TABLE[name]
        udt = _udt_name(url, table, column)
        if udt != "numeric":
            raise RuntimeError(
                f"{table}.{column} is {udt}, expected numeric before migration; "
                "run snapshot before applying the float8 migration"
            )
        pk_sql = ", ".join(pk)
        _psql(url, f"DROP TABLE IF EXISTS {SCHEMA}.\"{name}\"")
        _psql(
            url,
            f'CREATE TABLE {SCHEMA}."{name}" AS '
            f'SELECT {pk_sql}, "{column}"::numeric AS old_amount FROM "{table}"',
        )
        # The compare joins run on these keys; without an index they are
        # quadratic on the large catalog/log tables (primary-key columns
        # are NOT NULL, so plain equality joins can use the index).
        _psql(
            url,
            f'CREATE INDEX "{name}_pk_idx" ON {SCHEMA}."{name}" ({pk_sql})',
        )
        _psql(url, f"ANALYZE {SCHEMA}.\"{name}\"")
        print(f"snapshot {table}.{column} -> {SCHEMA}.{name}", flush=True)
    print("snapshot complete")


def _column_diff_stats(
    old_text: str | None, new_text: str | None
) -> tuple[Decimal, Decimal, Decimal, bool]:
    """Per-row oracle check: (abs_diff, rel_diff, ulp_fraction, within_half_ulp).

    ``old_text`` is NUMERIC text (exact decimal), ``new_text`` is psql's
    shortest float8 text. Python ``float`` parses the latter back to the
    exact stored bits, and ``Decimal(float)`` is its exact binary value.
    An honest NUMERIC -> float8 conversion is correctly rounded, so the
    exact decimal difference is at most half an ulp of the stored value.
    """
    if old_text is None or new_text is None:
        return Decimal(0), Decimal(0), Decimal(0), old_text is new_text
    old = Decimal(old_text)
    stored = float(new_text)
    exact = Decimal(stored)
    diff = abs(old - exact)
    if old == 0:
        return diff, diff, diff, diff == 0
    ulp = Decimal(math.ulp(stored))
    rel = diff / abs(old)
    within = diff <= ulp / 2
    return diff, rel, (diff / ulp if ulp else diff), within


def compare(url: str, max_rel_tol: Decimal) -> dict[str, object]:
    report: dict[str, object] = {}
    ok = True
    for name, (pk, column) in COLUMNS.items():
        table = LIVE_TABLE[name]
        udt = _udt_name(url, table, column)
        if udt != "float8":
            raise RuntimeError(
                f"{table}.{column} is {udt}, expected float8 after migration"
            )
        join_sql = " AND ".join(f's."{c}" = l."{c}"' for c in pk)
        old_rows = int(
            _psql(url, f'SELECT COUNT(*) FROM {SCHEMA}."{name}"')[0]
        )
        new_rows = int(_psql(url, f'SELECT COUNT(*) FROM "{table}"')[0])
        rows = _psql(
            url,
            f"SELECT coalesce(s.old_amount::text, ''), "
            f"coalesce(l.\"{column}\"::text, '') "
            f'FROM {SCHEMA}."{name}" s JOIN "{table}" l ON {join_sql}',
        )
        matched = len(rows)
        max_abs = Decimal(0)
        max_rel = Decimal(0)
        max_ulp_frac = Decimal(0)
        failures = 0
        null_mismatch = 0
        for line in rows:
            old_text, _, new_text = line.partition("|")
            old_value = old_text or None
            new_value = new_text or None
            if (old_value is None) != (new_value is None):
                null_mismatch += 1
                failures += 1
                continue
            diff, rel, ulp_frac, within = _column_diff_stats(old_value, new_value)
            if not within or rel > max_rel_tol:
                failures += 1
            max_abs = max(max_abs, diff)
            max_rel = max(max_rel, rel)
            max_ulp_frac = max(max_ulp_frac, ulp_frac)
        # psql renders NULL as empty under -A -t; an actual empty numeric
        # text cannot occur, so the empty-string convention above is exact.
        counts_ok = old_rows == new_rows == matched
        column_ok = counts_ok and failures == 0
        ok = ok and column_ok
        report[f"{table}.{column}"] = {
            "old_rows": old_rows,
            "new_rows": new_rows,
            "matched_rows": matched,
            "null_mismatches": null_mismatch,
            "oracle_failures": failures,
            "max_abs_diff": str(max_abs),
            "max_rel_diff": str(max_rel),
            "max_ulp_fraction": str(max_ulp_frac),
            "ok": column_ok,
        }
        print(
            f"{table}.{column}: old={old_rows} new={new_rows} matched={matched} "
            f"null_mismatch={null_mismatch} oracle_failures={failures} "
            f"max_abs={max_abs} max_rel={max_rel} max_ulp_frac={max_ulp_frac} "
            f"{'OK' if column_ok else 'FAIL'}",
            flush=True,
        )
    report["_overall_ok"] = ok
    return report


def _fetch_json(base_url: str, path: str, cookie: str | None) -> object:
    request = urllib.request.Request(
        base_url.rstrip("/") + path,
        headers={
            "Accept": "application/json",
            **({"Cookie": cookie} if cookie else {}),
        },
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.loads(response.read().decode("utf-8"))


def _diff_json(old: object, new: object, path: str, diffs: list[str]) -> None:
    if type(old) is not type(new):
        # bool is a subclass of int in Python; keep JSON types strict.
        if not (isinstance(old, (int, float)) and isinstance(new, (int, float))
                and not isinstance(old, bool) and not isinstance(new, bool)):
            diffs.append(f"{path}: type differs old={old!r} new={new!r}")
            return
    if isinstance(old, dict):
        for key in sorted(set(old) | set(new)):
            if key not in old:
                diffs.append(f"{path}.{key}: only in new: {new[key]!r}")
            elif key not in new:
                diffs.append(f"{path}.{key}: only in old: {old[key]!r}")
            else:
                _diff_json(old[key], new[key], f"{path}.{key}", diffs)
    elif isinstance(old, list):
        if len(old) != len(new):
            diffs.append(f"{path}: length differs old={len(old)} new={len(new)}")
        for index, (old_item, new_item) in enumerate(zip(old, new, strict=False)):
            _diff_json(old_item, new_item, f"{path}[{index}]", diffs)
    elif old != new:
        diffs.append(f"{path}: old={old!r} new={new!r}")


def api_diff(
    old_base: str, new_base: str, paths: list[str], cookie: str | None
) -> dict[str, object]:
    all_diffs: list[str] = []
    for path in paths:
        try:
            old_value = _fetch_json(old_base, path, cookie)
            new_value = _fetch_json(new_base, path, cookie)
        except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as exc:
            all_diffs.append(f"{path}: fetch failed: {exc}")
            continue
        _diff_json(old_value, new_value, path, all_diffs)
    for diff in all_diffs:
        print(diff, flush=True)
    return {"differences": all_diffs, "_overall_ok": not all_diffs}


def cleanup(url: str) -> None:
    _psql(url, f"DROP SCHEMA IF EXISTS {SCHEMA} CASCADE")
    print(f"dropped schema {SCHEMA}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "phase", choices=("snapshot", "compare", "cleanup", "api-diff")
    )
    parser.add_argument(
        "--database-url",
        default=os.environ.get("DATABASE_URL", DEFAULT_URL),
    )
    parser.add_argument(
        "--max-rel-tol",
        default="1e-9",
        help="maximum tolerated per-row relative difference vs the "
        "nearest-f64 oracle (default 1e-9; honest conversion is ~1e-16)",
    )
    parser.add_argument("--old-base-url", default="")
    parser.add_argument("--new-base-url", default="")
    parser.add_argument("--path", action="append", default=[])
    parser.add_argument(
        "--cookie-env",
        default="",
        help="name of an environment variable holding a Cookie header "
        "value for authenticated API paths",
    )
    args = parser.parse_args()

    if args.phase == "api-diff":
        if not args.old_base_url or not args.new_base_url or not args.path:
            parser.error("api-diff requires --old-base-url, --new-base-url and at least one --path")
        cookie = os.environ.get(args.cookie_env) if args.cookie_env else None
        report = api_diff(args.old_base_url, args.new_base_url, args.path, cookie)
        print(json.dumps(report, indent=2, sort_keys=True))
        return 0 if report["_overall_ok"] else 1
    if args.phase == "snapshot":
        snapshot(args.database_url)
        return 0
    if args.phase == "cleanup":
        cleanup(args.database_url)
        return 0
    report = compare(args.database_url, Decimal(args.max_rel_tol))
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0 if report["_overall_ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
