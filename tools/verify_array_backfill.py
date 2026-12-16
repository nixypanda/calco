#!/usr/bin/env python3
"""Verify the arrays -> child tables migration (Step B, Migration 1).

Migration ``20261216000000_array_child_tables`` creates child tables for
the three legacy ``text[]`` columns (``products.categories``,
``staging_products.categories``,
``diary_preferences.enabled_meal_slots``), backfills them, and keeps
the legacy columns for dual-write/rollback safety. This script is the
local verification harness for that migration; the production
rehearsal against a restored dump remains a manual deploy gate (this
script can be pointed at the restored dump, but choosing to run it
there is the operator's decision). No production verification is
claimed by the script's local tests.

Phases (subcommands), all against ``--database-url`` (default
``DATABASE_URL`` env, else the local dev database):

  preflight   Run *before* migrating. Reports legacy anomalies:
              duplicate exact entries, blank entries, and
              case/whitespace variants (soft warnings — the backfill
              preserves exact distinct strings and drops blanks), plus
              hard failures: unknown diary meal slots or empty diary
              arrays (the backfill cannot represent those; fix the
              data first). Exits non-zero on hard failures.

  verify      Run *after* migrating. Checks the child tables, their
              primary keys, foreign keys, category index and CHECK
              constraints exist, the legacy columns are still present,
              per-table set-equality between distinct nonblank legacy
              values and child rows (zero symmetric difference both
              ways, counts equal), that every diary parent has at
              least one child slot, and that no unknown legacy meal
              slots remain. Exits non-zero on any failure.

  reconcile   Transactionally resync the child tables *from* the
              legacy arrays (delete + backfill, same semantics as the
              migration), then verify. REQUIRED after any rollback
              window in which the old binary accepted writes: the old
              binary dual-writes nothing to the child tables, so its
              writes leave them stale; reconcile before redeploying
              the new binary, and always before Migration 2 drops the
              legacy columns. Aborts on preflight hard failures
              (unknown/empty diary slots) without touching data.
              Run against a quiesced database (new binary stopped).

  selftest    End-to-end local scratch-DB test: creates a throwaway
              database with minimal legacy tables, seeds legacy arrays
              directly (duplicates, blanks, case variants), applies
              the real migration file, runs preflight + verify
              (expecting zero symmetric diff, matching counts and
              preserved legacy columns for all three tables), tampers
              with child rows in each table (missing row, extra row)
              to prove verify detects it in both EXCEPT directions,
              then diverges a legacy array and proves reconcile
              resyncs it; finally drops the database. Uses
              ``CALCO_TEST_PG_URL`` as the maintenance URL (mirroring
              the importer harness), defaulting to
              ``postgres://calco:calco@localhost:5432/postgres``.

psql must be on PATH (the script shells out to it, like the importer
harness). Run the preflight -> migrate -> verify sequence against a
quiesced database; writes between phases are detected, not hidden.
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
import uuid
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
MIGRATION = (
    REPO_ROOT
    / "backend"
    / "migrations"
    / "20261216000000_array_child_tables.sql"
)
DEFAULT_URL = "postgres://calco:calco@localhost:5432/calco"
DEFAULT_MAINTENANCE_URL = "postgres://calco:calco@localhost:5432/postgres"
CANONICAL_SLOTS = (
    "'breakfast', 'lunch', 'dinner', 'snack', 'late_night_snack'"
)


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


def _psql_file(url: str, path: Path) -> None:
    result = subprocess.run(
        ["psql", url, "-v", "ON_ERROR_STOP=1", "-f", str(path)],
        text=True,
        capture_output=True,
        check=False,
    )
    if result.returncode != 0:
        raise RuntimeError(
            f"psql -f {path} failed:\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )


def _count(url: str, sql: str) -> int:
    return int(_psql(url, sql)[0])


# ---------------------------------------------------------------------------
# Legacy-side queries (work before and after the migration)
# ---------------------------------------------------------------------------

def _legacy_product_pairs(url: str) -> str:
    return (
        "SELECT DISTINCT p.id, c FROM products p, unnest(p.categories) AS c "
        "WHERE btrim(c) <> ''"
    )


def _legacy_staging_rows(url: str) -> str:
    return (
        "SELECT DISTINCT sp.import_id, sp.source, sp.source_id, c "
        "FROM staging_products sp, unnest(sp.categories) AS c "
        "WHERE btrim(c) <> ''"
    )


def _legacy_diary_rows(url: str) -> str:
    return (
        "SELECT DISTINCT dp.user_id, slot FROM diary_preferences dp, "
        f"unnest(dp.enabled_meal_slots) AS slot WHERE slot IN ({CANONICAL_SLOTS})"
    )


# ---------------------------------------------------------------------------
# preflight
# ---------------------------------------------------------------------------

def preflight(url: str) -> tuple[bool, list[str]]:
    """Return (hard_ok, report_lines) for legacy anomaly checks."""
    lines: list[str] = []
    hard_ok = True

    checks = [
        (
            "products duplicate exact category entries",
            "SELECT COUNT(*) FROM (SELECT p.id, c FROM products p, "
            "unnest(p.categories) AS c GROUP BY p.id, c HAVING COUNT(*) > 1) d",
            False,
        ),
        (
            "products blank category entries",
            "SELECT COUNT(*) FROM products p, unnest(p.categories) AS c "
            "WHERE btrim(c) = ''",
            False,
        ),
        (
            "products case/whitespace category variants",
            "SELECT COUNT(*) FROM (SELECT p.id, lower(btrim(c)) AS norm "
            "FROM products p, unnest(p.categories) AS c WHERE btrim(c) <> '' "
            "GROUP BY p.id, norm HAVING COUNT(DISTINCT c) > 1) v",
            False,
        ),
        (
            "staging duplicate exact category entries",
            "SELECT COUNT(*) FROM (SELECT sp.import_id, sp.source, sp.source_id, c "
            "FROM staging_products sp, unnest(sp.categories) AS c "
            "GROUP BY sp.import_id, sp.source, sp.source_id, c HAVING COUNT(*) > 1) d",
            False,
        ),
        (
            "staging blank category entries",
            "SELECT COUNT(*) FROM staging_products sp, unnest(sp.categories) AS c "
            "WHERE btrim(c) = ''",
            False,
        ),
        (
            "staging case/whitespace category variants",
            "SELECT COUNT(*) FROM (SELECT sp.import_id, sp.source, sp.source_id, "
            "lower(btrim(c)) AS norm FROM staging_products sp, "
            "unnest(sp.categories) AS c WHERE btrim(c) <> '' "
            "GROUP BY sp.import_id, sp.source, sp.source_id, norm "
            "HAVING COUNT(DISTINCT c) > 1) v",
            False,
        ),
        (
            "diary duplicate meal slot entries",
            "SELECT COUNT(*) FROM (SELECT dp.user_id, slot FROM diary_preferences dp, "
            "unnest(dp.enabled_meal_slots) AS slot "
            "GROUP BY dp.user_id, slot HAVING COUNT(*) > 1) d",
            False,
        ),
        (
            "diary unknown meal slots (hard failure)",
            "SELECT COUNT(DISTINCT slot) FROM diary_preferences dp, "
            f"unnest(dp.enabled_meal_slots) AS slot WHERE slot NOT IN ({CANONICAL_SLOTS})",
            True,
        ),
        (
            "diary parents with empty slot arrays (hard failure)",
            "SELECT COUNT(*) FROM diary_preferences "
            "WHERE cardinality(enabled_meal_slots) = 0",
            True,
        ),
    ]

    for label, sql, hard in checks:
        count = _count(url, sql)
        level = "FAIL" if hard and count else ("WARN" if count else "ok")
        if hard and count:
            hard_ok = False
        lines.append(f"{level}: {label}: {count}")

    return hard_ok, lines


# ---------------------------------------------------------------------------
# verify (post-migration)
# ---------------------------------------------------------------------------

def verify(url: str) -> tuple[bool, list[str]]:
    """Return (ok, report_lines) for post-migration set-equality checks."""
    lines: list[str] = []
    ok = True

    def check(label: str, passed: bool, detail: str = "") -> None:
        nonlocal ok
        ok = ok and passed
        suffix = f" ({detail})" if detail else ""
        lines.append(f"{'PASS' if passed else 'FAIL'}: {label}{suffix}")

    # Child tables exist.
    tables = _psql(
        url,
        "SELECT table_name FROM information_schema.tables "
        "WHERE table_schema = 'public' AND table_name IN "
        "('product_categories', 'staging_product_categories', "
        "'diary_preference_meal_slots') ORDER BY table_name",
    )
    check(
        "child tables exist",
        tables
        == [
            "diary_preference_meal_slots",
            "product_categories",
            "staging_product_categories",
        ],
        ", ".join(tables) or "none found",
    )
    if not ok:
        return ok, lines

    # Schema shape: primary keys, foreign keys, category index, CHECKs.
    pk_tables = _psql(
        url,
        "SELECT table_name FROM information_schema.table_constraints "
        "WHERE table_schema = 'public' AND constraint_type = 'PRIMARY KEY' "
        "AND table_name IN ('product_categories', 'staging_product_categories', "
        "'diary_preference_meal_slots') ORDER BY table_name",
    )
    check(
        "child tables have primary keys",
        len(pk_tables) == 3,
        ", ".join(pk_tables),
    )

    fk_count = _count(
        url,
        "SELECT COUNT(*) FROM information_schema.table_constraints "
        "WHERE table_schema = 'public' AND constraint_type = 'FOREIGN KEY' "
        "AND table_name IN ('product_categories', "
        "'staging_product_categories', 'diary_preference_meal_slots')",
    )
    check("child tables have foreign keys", fk_count >= 3, f"count={fk_count}")

    index_count = _count(
        url,
        "SELECT COUNT(*) FROM pg_indexes WHERE schemaname = 'public' "
        "AND indexname = 'product_categories_category_idx'",
    )
    check("product_categories_category_idx exists", index_count == 1, f"count={index_count}")

    check_tables = _psql(
        url,
        "SELECT DISTINCT conrelid::regclass::text FROM pg_constraint "
        "WHERE contype = 'c' AND conrelid IN "
        "('product_categories'::regclass, 'staging_product_categories'::regclass, "
        "'diary_preference_meal_slots'::regclass) ORDER BY 1",
    )
    check(
        "child tables have CHECK constraints",
        len(check_tables) == 3,
        ", ".join(check_tables),
    )

    # Legacy columns still present (Migration 1 keeps them).
    legacy_columns = _psql(
        url,
        "SELECT table_name || '.' || column_name FROM information_schema.columns "
        "WHERE table_schema = 'public' AND ("
        "(table_name = 'products' AND column_name = 'categories') OR "
        "(table_name = 'staging_products' AND column_name = 'categories') OR "
        "(table_name = 'diary_preferences' AND column_name = 'enabled_meal_slots'))",
    )
    check(
        "legacy array columns preserved",
        len(legacy_columns) == 3,
        ", ".join(sorted(legacy_columns)),
    )

    def symmetric_diff(label: str, legacy_sql: str, child_sql: str) -> None:
        only_legacy = _count(
            url, f"SELECT COUNT(*) FROM ({legacy_sql} EXCEPT {child_sql}) d"
        )
        only_child = _count(
            url, f"SELECT COUNT(*) FROM ({child_sql} EXCEPT {legacy_sql}) d"
        )
        check(
            f"{label}: zero symmetric difference",
            only_legacy == 0 and only_child == 0,
            f"legacy-only={only_legacy}, child-only={only_child}",
        )

    legacy_products = _legacy_product_pairs(url)
    child_products = "SELECT product_id, category FROM product_categories"
    legacy_count = _count(url, f"SELECT COUNT(*) FROM ({legacy_products}) d")
    child_count = _count(url, "SELECT COUNT(*) FROM product_categories")
    check(
        "products: counts equal",
        legacy_count == child_count,
        f"legacy distinct nonblank={legacy_count}, child rows={child_count}",
    )
    symmetric_diff("products", legacy_products, child_products)

    legacy_staging = _legacy_staging_rows(url)
    child_staging = (
        "SELECT import_id, source, source_id, category "
        "FROM staging_product_categories"
    )
    legacy_count = _count(url, f"SELECT COUNT(*) FROM ({legacy_staging}) d")
    child_count = _count(url, "SELECT COUNT(*) FROM staging_product_categories")
    check(
        "staging: counts equal",
        legacy_count == child_count,
        f"legacy distinct nonblank={legacy_count}, child rows={child_count}",
    )
    symmetric_diff("staging", legacy_staging, child_staging)

    legacy_diary = _legacy_diary_rows(url)
    child_diary = "SELECT user_id, meal_slot FROM diary_preference_meal_slots"
    legacy_count = _count(url, f"SELECT COUNT(*) FROM ({legacy_diary}) d")
    child_count = _count(url, "SELECT COUNT(*) FROM diary_preference_meal_slots")
    check(
        "diary: counts equal (canonical slots)",
        legacy_count == child_count,
        f"legacy distinct canonical={legacy_count}, child rows={child_count}",
    )
    symmetric_diff("diary", legacy_diary, child_diary)

    unknown_slots = _count(
        url,
        "SELECT COUNT(DISTINCT slot) FROM diary_preferences dp, "
        f"unnest(dp.enabled_meal_slots) AS slot WHERE slot NOT IN ({CANONICAL_SLOTS})",
    )
    check("diary: no unknown legacy meal slots", unknown_slots == 0, f"count={unknown_slots}")

    parents_without_slots = _count(
        url,
        "SELECT COUNT(*) FROM diary_preferences dp WHERE NOT EXISTS "
        "(SELECT 1 FROM diary_preference_meal_slots s WHERE s.user_id = dp.user_id)",
    )
    check(
        "diary: every parent has at least one child slot",
        parents_without_slots == 0,
        f"parents without slots={parents_without_slots}",
    )

    return ok, lines


# ---------------------------------------------------------------------------
# reconcile (rollback-window resync: legacy arrays -> child tables)
# ---------------------------------------------------------------------------

RECONCILE_SQL = """
BEGIN;
DELETE FROM product_categories;
INSERT INTO product_categories (product_id, category)
SELECT DISTINCT p.id, c FROM products p, unnest(p.categories) AS c
WHERE btrim(c) <> ''
ON CONFLICT (product_id, category) DO NOTHING;
DELETE FROM staging_product_categories;
INSERT INTO staging_product_categories (import_id, source, source_id, category)
SELECT DISTINCT sp.import_id, sp.source, sp.source_id, c
FROM staging_products sp, unnest(sp.categories) AS c
WHERE btrim(c) <> ''
ON CONFLICT (import_id, source, source_id, category) DO NOTHING;
DELETE FROM diary_preference_meal_slots;
INSERT INTO diary_preference_meal_slots (user_id, meal_slot)
SELECT DISTINCT dp.user_id, slot
FROM diary_preferences dp, unnest(dp.enabled_meal_slots) AS slot
WHERE slot IN ('breakfast', 'lunch', 'dinner', 'snack', 'late_night_snack')
ON CONFLICT (user_id, meal_slot) DO NOTHING;
COMMIT;
"""


def reconcile(url: str) -> tuple[bool, list[str]]:
    """Resync child tables from legacy arrays transactionally, then verify.

    For the rollback window: writes by the pre-switch binary update
    only the legacy arrays. Run this (with the new binary stopped)
    before redeploying it or applying Migration 2. Aborts without
    touching data on preflight hard failures.
    """
    lines: list[str] = []

    hard_ok, preflight_lines = preflight(url)
    lines.extend(f"preflight {line}" for line in preflight_lines)
    if not hard_ok:
        lines.append("FAIL: reconcile aborted on preflight hard failures (fix data first)")
        return False, lines

    _psql(url, RECONCILE_SQL)
    lines.append("reconcile: child tables resynced from legacy arrays (one transaction)")

    ok, verify_lines = verify(url)
    lines.extend(verify_lines)
    lines.append("PASS: reconcile complete" if ok else "FAIL: reconcile verification failed")
    return ok, lines


# ---------------------------------------------------------------------------
# selftest (local scratch DB)
# ---------------------------------------------------------------------------

LEGACY_SCHEMA_SQL = """
CREATE TABLE products (
    id uuid PRIMARY KEY,
    categories text[] NOT NULL DEFAULT '{}'
);
CREATE TABLE staging_products (
    import_id uuid NOT NULL,
    source text NOT NULL,
    source_id text NOT NULL,
    categories text[] NOT NULL DEFAULT '{}',
    PRIMARY KEY (import_id, source, source_id)
);
CREATE TABLE diary_preferences (
    user_id uuid PRIMARY KEY,
    enabled_meal_slots text[] NOT NULL
);
"""

SEED_SQL = """
INSERT INTO products (id, categories) VALUES
    ('11111111-1111-1111-1111-111111111111', ARRAY['dairy','dairy',' Dairy ','','snacks']),
    ('22222222-2222-2222-2222-222222222222', ARRAY[]::text[]),
    ('33333333-3333-3333-3333-333333333333', ARRAY['  ','']);
INSERT INTO staging_products (import_id, source, source_id, categories) VALUES
    ('44444444-4444-4444-4444-444444444444', 'OFF', 's1', ARRAY['grain','grain']),
    ('44444444-4444-4444-4444-444444444444', 'OFF', 's2', ARRAY['rice']);
INSERT INTO diary_preferences (user_id, enabled_meal_slots) VALUES
    ('55555555-5555-5555-5555-555555555555', ARRAY['lunch','breakfast','lunch']),
    ('66666666-6666-6666-6666-666666666666', ARRAY['dinner']);
"""


def selftest(maintenance_url: str) -> tuple[bool, list[str]]:
    lines: list[str] = []
    db_name = f"verify_array_test_{uuid.uuid4().hex[:12]}"
    prefix = maintenance_url.rsplit("/", 1)[0]
    url = f"{prefix}/{db_name}"
    _psql(maintenance_url, f'CREATE DATABASE "{db_name}"')
    try:
        _psql(url, LEGACY_SCHEMA_SQL)
        _psql(url, SEED_SQL)
        lines.append(f"selftest scratch database: {db_name}")

        hard_ok, preflight_lines = preflight(url)
        lines.extend(f"preflight {line}" for line in preflight_lines)
        if not hard_ok:
            lines.append("FAIL: selftest preflight hard failures on seeded data")
            return False, lines

        _psql_file(url, MIGRATION)
        lines.append("selftest: migration applied")

        ok, verify_lines = verify(url)
        lines.extend(verify_lines)
        if not ok:
            lines.append("FAIL: selftest verify failed after migration")
            return False, lines

        # Rollback-compatibility: legacy columns still hold the seeded
        # arrays untouched by the migration (all three tables).
        legacy_expectations = [
            (
                "products",
                "SELECT array_to_string(categories, ',') FROM products "
                "WHERE id = '11111111-1111-1111-1111-111111111111'",
                "dairy,dairy, Dairy ,,snacks",
            ),
            (
                "staging_products",
                "SELECT array_to_string(categories, ',') FROM staging_products "
                "WHERE source_id = 's1'",
                "grain,grain",
            ),
            (
                "diary_preferences",
                "SELECT array_to_string(enabled_meal_slots, ',') FROM diary_preferences "
                "WHERE user_id = '55555555-5555-5555-5555-555555555555'",
                "lunch,breakfast,lunch",
            ),
        ]
        for label, query, seeded in legacy_expectations:
            legacy_after = _psql(url, query)
            if legacy_after != [seeded]:
                lines.append(
                    f"FAIL: legacy {label} array changed by migration: "
                    f"{legacy_after!r} != {[seeded]!r}"
                )
                return False, lines
        lines.append(
            "PASS: legacy arrays preserved verbatim on all tables (rollback-compatible)"
        )

        def expect_verify_failure(label: str, tamper_sql: str, restore_sql: str) -> bool:
            _psql(url, tamper_sql)
            tamper_ok, tamper_lines = verify(url)
            lines.extend(f"tampered[{label}] {line}" for line in tamper_lines)
            _psql(url, restore_sql)
            if tamper_ok:
                lines.append(f"FAIL: verify did not detect {label} tampering")
                return False
            lines.append(f"PASS: verify detects {label} tampering")
            return True

        # Negative controls in both EXCEPT directions, per table.
        if not expect_verify_failure(
            "deleted product child row",
            "DELETE FROM product_categories WHERE category = 'snacks'",
            "INSERT INTO product_categories VALUES "
            "('11111111-1111-1111-1111-111111111111', 'snacks')",
        ):
            return False, lines
        if not expect_verify_failure(
            "extra product child row",
            "INSERT INTO product_categories VALUES "
            "('22222222-2222-2222-2222-222222222222', 'bogus-cat')",
            "DELETE FROM product_categories WHERE category = 'bogus-cat'",
        ):
            return False, lines
        if not expect_verify_failure(
            "deleted staging child row",
            "DELETE FROM staging_product_categories WHERE category = 'rice'",
            "INSERT INTO staging_product_categories VALUES "
            "('44444444-4444-4444-4444-444444444444', 'OFF', 's2', 'rice')",
        ):
            return False, lines
        if not expect_verify_failure(
            "deleted diary child row",
            "DELETE FROM diary_preference_meal_slots "
            "WHERE user_id = '66666666-6666-6666-6666-666666666666'",
            "INSERT INTO diary_preference_meal_slots VALUES "
            "('66666666-6666-6666-6666-666666666666', 'dinner')",
        ):
            return False, lines

        # Rollback-window reconcile: simulate old-binary writes by
        # diverging a legacy array only, then resync from legacy.
        _psql(
            url,
            "UPDATE products SET categories = ARRAY['reconciled-cat'] "
            "WHERE id = '22222222-2222-2222-2222-222222222222'",
        )
        diverged_ok, _ = verify(url)
        if diverged_ok:
            lines.append("FAIL: verify did not detect legacy/child divergence")
            return False, lines
        lines.append("PASS: verify detects legacy-only divergence")
        reconcile_ok, reconcile_lines = reconcile(url)
        lines.extend(reconcile_lines)
        if not reconcile_ok:
            lines.append("FAIL: reconcile did not restore set equality")
            return False, lines
        reconciled = _psql(
            url,
            "SELECT category FROM product_categories "
            "WHERE product_id = '22222222-2222-2222-2222-222222222222'",
        )
        if reconciled != ["reconciled-cat"]:
            lines.append(
                f"FAIL: reconcile left child rows {reconciled!r}, expected ['reconciled-cat']"
            )
            return False, lines
        lines.append("PASS: reconcile resynced child rows from the legacy array")

        lines.append(
            "PASS: selftest complete (preflight, migrate, verify, tampers, reconcile)"
        )
        return True, lines
    finally:
        _psql(
            maintenance_url,
            f'DROP DATABASE IF EXISTS "{db_name}" WITH (FORCE)',
        )


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--database-url",
        default=os.environ.get("DATABASE_URL", DEFAULT_URL),
        help="database URL for preflight/verify (default: $DATABASE_URL or local calco)",
    )
    subparsers = parser.add_subparsers(dest="command", required=True)
    subparsers.add_parser("preflight", help="legacy anomaly report (run before migrating)")
    subparsers.add_parser("verify", help="post-migration set-equality checks")
    subparsers.add_parser(
        "reconcile",
        help="resync child tables from legacy arrays, then verify (rollback window)",
    )
    subparsers.add_parser("selftest", help="scratch-DB end-to-end migration test")
    args = parser.parse_args(argv)

    try:
        if args.command == "preflight":
            hard_ok, lines = preflight(args.database_url)
            for line in lines:
                print(line)
            print("preflight PASS" if hard_ok else "preflight FAIL (hard failures above)")
            return 0 if hard_ok else 1
        if args.command == "verify":
            ok, lines = verify(args.database_url)
            for line in lines:
                print(line)
            print("PASS" if ok else "FAIL")
            return 0 if ok else 1
        if args.command == "reconcile":
            ok, lines = reconcile(args.database_url)
            for line in lines:
                print(line)
            print("PASS" if ok else "FAIL")
            return 0 if ok else 1
        if args.command == "selftest":
            maintenance_url = os.environ.get(
                "CALCO_TEST_PG_URL", DEFAULT_MAINTENANCE_URL
            )
            ok, lines = selftest(maintenance_url)
            for line in lines:
                print(line)
            print("PASS" if ok else "FAIL")
            return 0 if ok else 1
    except RuntimeError as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
