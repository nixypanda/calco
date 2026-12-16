from __future__ import annotations

import os
import re

import pytest

from checks import schema_parity as sp

PG_URL = os.environ.get("CALCO_VALIDATION_DB_URL", sp.DEFAULT_VALIDATION_DB_URL)
BASELINE_SQL = sp.BASELINE_PATH.read_text()


def _assert_parity_fails(sql: str, *expected_fragments: str) -> list[str]:
    diffs = sp.diff_baseline_sql(PG_URL, sql)
    assert diffs, "expected schema parity to fail"
    rendered = "\n".join(diffs)
    for fragment in expected_fragments:
        assert fragment.lower() in rendered.lower(), (
            f"expected {fragment!r} in diffs:\n{rendered}"
        )
    return diffs


def _table_block(sql: str, table: str) -> tuple[int, int, str]:
    match = re.search(
        rf"CREATE TABLE {re.escape(table)} \(.*?\n\) STRICT;", sql, re.S
    )
    assert match is not None, f"table {table} not found in baseline"
    return match.start(), match.end(), match.group(0)


def _replace_in_table(sql: str, table: str, old: str, new: str) -> str:
    start, end, block = _table_block(sql, table)
    assert old in block, f"{old!r} not found in table {table}"
    return sql[:start] + block.replace(old, new, 1) + sql[end:]


def _remove_named_constraint(sql: str, table: str, name: str) -> str:
    start, end, block = _table_block(sql, table)
    match = re.search(rf"\bCONSTRAINT\s+{re.escape(name)}\b", block)
    assert match is not None, f"constraint {name} not found in table {table}"
    check_pos = block.lower().find("check", match.end())
    assert check_pos != -1, f"CHECK for {name} not found"
    open_paren = block.find("(", check_pos)
    assert open_paren != -1
    depth = 0
    close_paren = None
    index = open_paren
    while index < len(block):
        ch = block[index]
        if ch == "'":
            # Skip string literal ('' escapes handled by stepping to closing quote).
            index += 1
            while index < len(block):
                if block[index] == "'":
                    if index + 1 < len(block) and block[index + 1] == "'":
                        index += 2
                        continue
                    break
                index += 1
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                close_paren = index
                break
        index += 1
    assert close_paren is not None, f"unbalanced CHECK for {name}"
    line_start = block.rfind("\n", 0, match.start()) + 1
    before = block[:line_start]
    after = block[close_paren + 1 :]
    comma = re.match(r"\s*,", after)
    if comma:
        after = after[comma.end() :]
    elif before.rstrip().endswith(","):
        stripped = before.rstrip()
        before = stripped[:-1] + before[len(stripped) :]
    new_block = before + after
    return sql[:start] + new_block + sql[end:]


def test_parity_green_on_baseline():
    assert sp.diff_baseline_sql(PG_URL, BASELINE_SQL) == []


def test_missing_table_detected():
    sql = re.sub(
        r"CREATE TABLE auth_audit_events \(.*?\n\) STRICT;\n",
        "",
        BASELINE_SQL,
        count=1,
        flags=re.S,
    )
    assert sql != BASELINE_SQL
    _assert_parity_fails(sql, "missing table in SQLite: auth_audit_events")


def test_missing_column_detected():
    sql = _replace_in_table(
        BASELINE_SQL,
        "food_logs",
        "    request_fingerprint TEXT,\n",
        "",
    )
    sql = _remove_named_constraint(sql, "food_logs", "food_logs_idempotency_fields")
    sql = _remove_named_constraint(
        sql, "food_logs", "food_logs_request_fingerprint_format"
    )
    _assert_parity_fails(sql, "missing column in SQLite: food_logs.request_fingerprint")


def test_nullable_mismatch_detected():
    optional_to_not_null = _replace_in_table(
        BASELINE_SQL,
        "products",
        "    brand TEXT,\n",
        "    brand TEXT NOT NULL,\n",
    )
    _assert_parity_fails(
        optional_to_not_null, "nullability mismatch: products.brand"
    )

    required_to_nullable = _replace_in_table(
        BASELINE_SQL,
        "identities",
        "    password_hash TEXT NOT NULL,\n",
        "    password_hash TEXT,\n",
    )
    _assert_parity_fails(
        required_to_nullable, "nullability mismatch: identities.password_hash"
    )


@pytest.mark.parametrize(
    ("index_name", "statement_pattern"),
    [
        (
            "food_logs_user_idempotency_key_idx",
            r"CREATE UNIQUE INDEX food_logs_user_idempotency_key_idx\b.*?;",
        ),
        (
            "identities_single_admin_idx",
            r"CREATE UNIQUE INDEX identities_single_admin_idx\b.*?;",
        ),
        (
            "meal_components_meal_id_idx",
            r"CREATE INDEX meal_components_meal_id_idx\b.*?;",
        ),
    ],
)
def test_missing_index_detected(index_name: str, statement_pattern: str):
    sql = re.sub(statement_pattern, "", BASELINE_SQL, count=1, flags=re.S)
    assert sql != BASELINE_SQL
    _assert_parity_fails(sql, "missing index in SQLite", index_name)


def test_partial_predicate_diff_detected():
    sql = BASELINE_SQL.replace(
        "WHERE idempotency_key IS NOT NULL;",
        "WHERE idempotency_key IS NOT NULL AND user_id IS NOT NULL;",
        1,
    )
    assert sql != BASELINE_SQL
    _assert_parity_fails(
        sql, "index predicate mismatch: food_logs.food_logs_user_idempotency_key_idx"
    )

    dropped = BASELINE_SQL.replace(
        "    WHERE idempotency_key IS NOT NULL;", ";", 1
    )
    _assert_parity_fails(
        dropped,
        "index predicate mismatch: food_logs.food_logs_user_idempotency_key_idx",
    )

    changed_admin = BASELINE_SQL.replace(
        "    WHERE role = 'admin';", "    WHERE role = 'user';", 1
    )
    _assert_parity_fails(
        changed_admin,
        "index predicate mismatch: identities.identities_single_admin_idx",
    )


def test_collate_column_detected():
    sql = _replace_in_table(
        BASELINE_SQL,
        "identities",
        "    username TEXT NOT NULL UNIQUE,\n",
        "    username TEXT NOT NULL UNIQUE COLLATE NOCASE,\n",
    )
    _assert_parity_fails(
        sql,
        "unlisted baseline clause COLLATE on identities",
        "column collation mismatch: identities.username",
    )


def test_collate_index_detected():
    old = "CREATE INDEX identities_username_idx ON identities (username);"
    new = (
        "CREATE INDEX identities_username_idx ON identities "
        "(username COLLATE NOCASE);"
    )
    assert old in BASELINE_SQL
    sql = BASELINE_SQL.replace(old, new, 1)
    _assert_parity_fails(
        sql,
        "unlisted baseline clause COLLATE on identities",
        "index collation mismatch: identities.identities_username_idx",
    )


def test_unique_on_conflict_clause_detected():
    sql = _replace_in_table(
        BASELINE_SQL,
        "identities",
        "    username TEXT NOT NULL UNIQUE,\n",
        "    username TEXT NOT NULL UNIQUE ON CONFLICT REPLACE,\n",
    )
    _assert_parity_fails(sql, "unlisted baseline clause ON CONFLICT on identities")


def test_unknown_pg_type_fails_closed():
    pg = sp.Schema(
        tables={
            "weird": sp.TableSchema(
                name="weird",
                columns=[
                    sp.ColumnSchema(
                        name="payload",
                        type_name="mystery_type",
                        not_null=True,
                        default=None,
                        position=1,
                        collation=None,
                    )
                ],
            )
        }
    )
    sqlite = sp.Schema(
        tables={
            "weird": sp.TableSchema(
                name="weird",
                columns=[
                    sp.ColumnSchema(
                        name="payload",
                        type_name="TEXT",
                        not_null=True,
                        default=None,
                        position=1,
                        collation="BINARY",
                    )
                ],
                strict=True,
            )
        }
    )
    diffs = sp.compare_schemas(pg, sqlite)
    assert any(
        "unknown Postgres type (fail closed): weird.payload" in diff
        and "mystery_type" in diff
        for diff in diffs
    ), diffs


def test_fk_on_delete_mismatch_detected():
    cascade_to_no_action = _replace_in_table(
        BASELINE_SQL,
        "product_nutrients",
        "REFERENCES products(id) ON DELETE CASCADE",
        "REFERENCES products(id) ON DELETE NO ACTION",
    )
    _assert_parity_fails(
        cascade_to_no_action,
        "foreign-key mismatch on product_nutrients",
        "ON DELETE NO ACTION",
    )

    set_null_to_cascade = _replace_in_table(
        BASELINE_SQL,
        "meal_components",
        "REFERENCES products(id) ON DELETE SET NULL",
        "REFERENCES products(id) ON DELETE CASCADE",
    )
    _assert_parity_fails(
        set_null_to_cascade,
        "foreign-key mismatch on meal_components",
        "ON DELETE CASCADE",
    )


def test_pk_and_unique_diff_detected():
    pk_changed = _replace_in_table(
        BASELINE_SQL,
        "food_log_nutrients",
        "PRIMARY KEY (food_log_id, nutrient_id)",
        "PRIMARY KEY (food_log_id)",
    )
    _assert_parity_fails(pk_changed, "primary key mismatch: food_log_nutrients")

    goal_unique_removed = _replace_in_table(
        BASELINE_SQL,
        "goal_target_versions",
        ",\n    UNIQUE (user_id, effective_from)",
        "",
    )
    _assert_parity_fails(
        goal_unique_removed, "unique constraint mismatch: goal_target_versions"
    )

    serving_unique_removed = _replace_in_table(
        BASELINE_SQL,
        "product_servings",
        "    CONSTRAINT product_servings_product_unit_unique\n"
        "        UNIQUE (product_id, unit),\n",
        "",
    )
    _assert_parity_fails(
        serving_unique_removed, "unique constraint mismatch: product_servings"
    )


@pytest.mark.parametrize(
    ("table", "constraint"),
    [
        ("products", "products_origin_consistent"),
        ("food_logs", "food_logs_idempotency_fields"),
        ("product_servings", "product_servings_grams_per_unit_positive"),
        ("products", "products_default_quantity_positive"),
    ],
)
def test_check_presence_diff_detected(table: str, constraint: str):
    sql = _remove_named_constraint(BASELINE_SQL, table, constraint)
    _assert_parity_fails(
        sql, f"missing CHECK constraint in SQLite: {table}.{constraint}"
    )


def test_check_expression_diff_detected():
    sql = _replace_in_table(
        BASELINE_SQL,
        "product_nutrients",
        "CHECK (amount_per_100g >= 0)",
        "CHECK (amount_per_100g >= -1)",
    )
    _assert_parity_fails(
        sql,
        "CHECK expression mismatch: product_nutrients."
        "product_nutrients_amount_non_negative",
    )


def test_allowlist_not_overbroad():
    extra_table_sql = BASELINE_SQL + (
        "\nCREATE TABLE _sqlx_migrations_extra (id INTEGER NOT NULL PRIMARY KEY) STRICT;\n"
    )
    _assert_parity_fails(
        extra_table_sql, "extra table in SQLite: _sqlx_migrations_extra"
    )

    wrong_type = _replace_in_table(
        BASELINE_SQL,
        "food_logs",
        "    quantity REAL NOT NULL,",
        "    quantity TEXT NOT NULL,",
    )
    _assert_parity_fails(wrong_type, "column type mismatch: food_logs.quantity")

    for table in sp.MISSING_TABLE_ALLOWLIST:
        assert "*" not in table and "?" not in table
    for index in sp.MISSING_INDEX_ALLOWLIST:
        assert "*" not in index and "?" not in index
    for table, column in sp.DROPPED_DEFAULT_ALLOWLIST:
        assert "*" not in table and "*" not in column
    for table, check in sp.CHECK_EXPRESSION_ALLOWLIST:
        assert "*" not in table and "*" not in check
    for table, clause in sp.BASELINE_CLAUSE_ALLOWLIST:
        assert "*" not in table and "*" not in clause


def test_strict_detected():
    sql = _replace_in_table(BASELINE_SQL, "identities", ") STRICT;", ");")
    _assert_parity_fails(sql, "table not STRICT in SQLite: identities")


def test_extra_element_in_baseline_reported():
    sql = _replace_in_table(
        BASELINE_SQL,
        "units",
        "    canonical_grams REAL\n) STRICT;",
        "    canonical_grams REAL,\n    extra_col TEXT\n) STRICT;",
    )
    _assert_parity_fails(sql, "extra column in SQLite: units.extra_col")


def test_encoding_guard_missing_detected():
    # Drop the timestamp guard from nutrients; parity must notice the missing
    # encoding check, not silently treat it as an app-level difference.
    sql = _replace_in_table(
        BASELINE_SQL,
        "nutrients",
        "    created_at INTEGER NOT NULL\n"
        "        CONSTRAINT ts_created_at CHECK (created_at > 0)\n",
        "    created_at INTEGER NOT NULL\n",
    )
    _assert_parity_fails(
        sql, "missing encoding check in SQLite: nutrients.ts_created_at"
    )
