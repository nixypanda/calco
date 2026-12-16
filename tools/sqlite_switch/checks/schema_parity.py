#!/usr/bin/env python3
"""Schema-parity check: Postgres migrations vs the SQLite baseline.

Usage from tools/sqlite_switch:
    uv run python checks/schema_parity.py \
        --pg-url postgres://calco:calco@localhost:5432/calco_validation \
        --sqlite /tmp/calco-schema.db

The Postgres schema is read read-only from ``calco_validation`` through
``db_guard`` + ``pgtools`` (never from the dev/prod database ``calco``). The
SQLite side is a fresh file created by executing
``backend/migrations/sqlite/0001_baseline.sql``.

The comparator diffs tables, columns (type class, nullability, defaults),
primary keys, unique constraints, explicit indexes (columns, sort order,
partial predicates), foreign keys (columns/references/actions), named CHECK
constraints, STRICT flags, and the SQLite-only encoding guards. Intentional
differences must be listed explicitly in the allowlist below; entries are
exact keys, never wildcards.
"""

from __future__ import annotations

import argparse
import re
import sqlite3
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterable

TOOL_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = TOOL_DIR.parents[1]
if str(TOOL_DIR) not in sys.path:
    sys.path.insert(0, str(TOOL_DIR))

from db_guard import require_validation_target  # noqa: E402
from pgtools import PgToolsError, query_json_rows  # noqa: E402

BASELINE_PATH = REPO_ROOT / "backend" / "migrations" / "sqlite" / "0001_baseline.sql"
DEFAULT_VALIDATION_DB_URL = "postgres://calco:calco@localhost:5432/calco_validation"

# ---------------------------------------------------------------------------
# Explicit allowlist of intended Postgres -> SQLite differences.
# ---------------------------------------------------------------------------

# sqlx creates this bookkeeping table; the SQLite baseline is applied raw here.
MISSING_TABLE_ALLOWLIST: dict[str, str] = {
    "_sqlx_migrations": "sqlx bookkeeping table, created by the migrator, not part of the app baseline",
}

# Postgres-only full-text/trigram indexes kept deliberately (see blockers doc).
MISSING_INDEX_ALLOWLIST: dict[str, str] = {
    "products_name_trgm_idx": "Postgres pg_trgm GIN index; SQLite baseline has no pg_trgm",
    "products_brand_trgm_idx": "Postgres pg_trgm GIN partial index; SQLite baseline has no pg_trgm",
}

# SQL-side clocks and UUID defaults are dropped; the app binds them in Rust.
DROPPED_DEFAULT_ALLOWLIST: dict[tuple[str, str], str] = {
    (table, column): reason
    for table, column, reason in [
        ("products", "id", "gen_random_uuid() default dropped; app mints a 16-byte UUID BLOB"),
        ("products", "created_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("products", "updated_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("nutrients", "id", "gen_random_uuid() default dropped; seed rows use fixed UUIDv5 BLOB ids"),
        ("nutrients", "created_at", "now() default dropped; seed rows use a fixed positive timestamp"),
        ("product_servings", "id", "gen_random_uuid() default dropped; app mints a 16-byte UUID BLOB"),
        ("product_servings", "created_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("product_nutrients", "created_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("product_nutrients", "updated_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("food_logs", "created_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("food_logs", "updated_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("meals", "created_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("meals", "updated_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("meal_components", "created_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("goal_target_versions", "created_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("goal_target_versions", "updated_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("diary_preferences", "created_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("diary_preferences", "updated_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("import_errors", "id", "gen_random_uuid() default dropped; app mints a 16-byte UUID BLOB"),
        ("import_errors", "created_at", "now() default dropped; app binds DbTimestamp microseconds"),
        ("imports", "created_at", "now() default dropped; app binds DbTimestamp microseconds"),
    ]
}

# Named CHECK expressions that intentionally differ because SQLite has no
# regex operator. Each entry pins the exact Postgres AND SQLite canonical
# expressions so changing either side still fails parity.
CHECK_EXPRESSION_ALLOWLIST: dict[
    tuple[str, str], tuple[str, str, str]
] = {
    ("food_logs", "food_logs_request_fingerprint_format"): (
        "((request_fingerprint is null) or (request_fingerprint ~ '^[0-9a-f]{64}$'))",
        "((request_fingerprint is null) or ((length(request_fingerprint) = 64) and (request_fingerprint not glob '*[^0-9a-f]*')))",
        "regex ~ '^[0-9a-f]{64}$' translated to length=64 + NOT GLOB '*[^0-9a-f]*'",
    ),
}

# SQLite schema clauses that are rejected in the baseline unless an exact
# (table/object, clause) key is listed here. COLLATE would diverge from the
# Postgres default collation and ON CONFLICT changes conflict semantics.
BASELINE_CLAUSE_ALLOWLIST: dict[tuple[str, str], str] = {}



PG_TO_SQLITE_TYPE: dict[str, str] = {
    "uuid": "BLOB",
    "timestamptz": "INTEGER",
    "date": "TEXT",
    "float8": "REAL",
    "int4": "INTEGER",
    "int8": "INTEGER",
    "text": "TEXT",
    "jsonb": "TEXT",
}

PG_ACTION = {
    "a": "NO ACTION",
    "r": "RESTRICT",
    "c": "CASCADE",
    "n": "SET NULL",
    "d": "SET DEFAULT",
}


class SchemaParityError(RuntimeError):
    """The SQLite baseline diverges from the Postgres schema."""

    def __init__(self, diffs: list[str]):
        self.diffs = diffs
        super().__init__(
            "schema parity failed:\n" + "\n".join(f"  - {d}" for d in diffs)
        )


# ---------------------------------------------------------------------------
# SQL CHECK/index predicate canonicalizer
# ---------------------------------------------------------------------------

Token = tuple[str, str]


def _tokenize(expr: str) -> list[Token]:
    tokens: list[Token] = []
    i = 0
    n = len(expr)
    two_char_ops = {"<>", "<=", ">=", "!=", "||", "!~", "->", "::"}
    single_char_ops = set("(),+-*/=<>~[];.")
    while i < n:
        ch = expr[i]
        if ch.isspace():
            i += 1
            continue
        if expr.startswith("--", i):
            nl = expr.find("\n", i + 2)
            i = n if nl == -1 else nl + 1
            continue
        if expr.startswith("/*", i):
            end = expr.find("*/", i + 2)
            if end == -1:
                raise ValueError(f"unterminated comment in expression: {expr!r}")
            i = end + 2
            continue
        if ch == "'":
            j = i + 1
            buf = ["'"]
            while j < n:
                if expr[j] == "'":
                    if j + 1 < n and expr[j + 1] == "'":
                        buf.append("''")
                        j += 2
                        continue
                    buf.append("'")
                    j += 1
                    break
                buf.append(expr[j])
                j += 1
            else:
                raise ValueError(f"unterminated string in expression: {expr!r}")
            tokens.append(("str", "".join(buf)))
            i = j
            continue
        if ch == '"':
            j = i + 1
            parts: list[str] = []
            while j < n:
                if expr[j] == '"':
                    if j + 1 < n and expr[j + 1] == '"':
                        parts.append('"')
                        j += 2
                        continue
                    j += 1
                    break
                parts.append(expr[j])
                j += 1
            tokens.append(("word", "".join(parts).lower()))
            i = j
            continue
        if ch.isdigit():
            match = re.match(r"\d+(?:\.\d+)?(?:[eE][+-]?\d+)?", expr[i:])
            assert match is not None
            tokens.append(("num", match.group(0)))
            i += len(match.group(0))
            continue
        if ch.isalpha() or ch == "_":
            j = i + 1
            while j < n and (expr[j].isalnum() or expr[j] == "_"):
                j += 1
            tokens.append(("word", expr[i:j].lower()))
            i = j
            continue
        if expr[i : i + 2] in two_char_ops:
            tokens.append(("op", expr[i : i + 2]))
            i += 2
            continue
        if ch in single_char_ops:
            tokens.append(("op", ch))
            i += 1
            continue
        raise ValueError(f"unexpected character {ch!r} in expression: {expr!r}")
    return tokens


def _strip_casts(tokens: list[Token]) -> list[Token]:
    out: list[Token] = []
    i = 0
    type_tail_words = {"precision", "varying", "with", "without", "time", "zone"}
    while i < len(tokens):
        kind, value = tokens[i]
        if kind == "op" and value == "::":
            i += 1
            if i >= len(tokens):
                raise ValueError("dangling cast operator")
            if tokens[i][0] == "word":
                i += 1
                while (
                    i < len(tokens)
                    and tokens[i][0] == "word"
                    and tokens[i][1] in type_tail_words
                ):
                    i += 1
            else:
                i += 1
            while i < len(tokens) and tokens[i] == ("op", "["):
                while i < len(tokens) and tokens[i] != ("op", "]"):
                    i += 1
                if i < len(tokens):
                    i += 1
            if i < len(tokens) and tokens[i] == ("op", "("):
                depth = 0
                while i < len(tokens):
                    if tokens[i] == ("op", "("):
                        depth += 1
                    elif tokens[i] == ("op", ")"):
                        depth -= 1
                    i += 1
                    if depth == 0:
                        break
            continue
        out.append(tokens[i])
        i += 1
    return out


def _rewrite_any_array(tokens: list[Token]) -> list[Token]:
    out: list[Token] = []
    i = 0
    while i < len(tokens):
        if (
            i + 5 < len(tokens)
            and tokens[i] == ("op", "=")
            and tokens[i + 1] == ("word", "any")
            and tokens[i + 2] == ("op", "(")
            and tokens[i + 3] == ("word", "array")
            and tokens[i + 4] == ("op", "[")
        ):
            depth = 0
            j = i + 4
            while j < len(tokens):
                if tokens[j] == ("op", "["):
                    depth += 1
                elif tokens[j] == ("op", "]"):
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            if j >= len(tokens) or tokens[j + 1 : j + 2] != [("op", ")")]:
                raise ValueError(f"malformed ANY(ARRAY[...]) at token {i}")
            content = tokens[i + 5 : j]
            out.extend([("word", "in"), ("op", "("), *content, ("op", ")")])
            i = j + 2
            continue
        out.append(tokens[i])
        i += 1
    return out


Node = tuple[Any, ...]


class _ExprParser:
    def __init__(self, tokens: list[Token]):
        self.tokens = tokens
        self.pos = 0

    def peek(self) -> Token | None:
        if self.pos >= len(self.tokens):
            return None
        return self.tokens[self.pos]

    def accept_word(self, word: str) -> bool:
        if self.peek() == ("word", word):
            self.pos += 1
            return True
        return False

    def expect_word(self, word: str) -> None:
        if not self.accept_word(word):
            raise ValueError(f"expected word {word!r} at token {self.pos}")

    def accept_op(self, op: str) -> bool:
        if self.peek() == ("op", op):
            self.pos += 1
            return True
        return False

    def expect_op(self, op: str) -> None:
        if not self.accept_op(op):
            raise ValueError(f"expected operator {op!r} at token {self.pos}")

    def parse(self) -> Node:
        node = self.parse_or()
        if self.pos != len(self.tokens):
            raise ValueError(
                f"unexpected trailing token {self.tokens[self.pos]!r} at {self.pos}"
            )
        return node

    def parse_or(self) -> Node:
        node = self.parse_and()
        while self.accept_word("or"):
            node = ("or", node, self.parse_and())
        return node

    def parse_and(self) -> Node:
        node = self.parse_not()
        while self.accept_word("and"):
            node = ("and", node, self.parse_not())
        return node

    def parse_not(self) -> Node:
        if self.accept_word("not"):
            return ("not", self.parse_not())
        return self.parse_comparison()

    def parse_comparison(self) -> Node:
        node = self.parse_additive()
        while True:
            if self.accept_word("is"):
                negated = self.accept_word("not")
                self.expect_word("null")
                node = ("is_not_null" if negated else "is_null", node)
                continue
            if self.accept_word("in"):
                node = ("in", node, self._parse_paren_list())
                continue
            if self.accept_word("not"):
                if self.accept_word("in"):
                    node = ("not_in", node, self._parse_paren_list())
                    continue
                if self.accept_word("glob"):
                    node = ("not_glob", node, self.parse_additive())
                    continue
                raise ValueError(f"unexpected NOT at token {self.pos - 1}")
            if self.accept_word("glob"):
                node = ("glob", node, self.parse_additive())
                continue
            tok = self.peek()
            if tok is not None and tok[0] == "op" and tok[1] in {
                "=",
                "<>",
                "!=",
                "<",
                "<=",
                ">",
                ">=",
                "~",
                "!~",
            }:
                op = tok[1]
                self.pos += 1
                if op == "!=":
                    op = "<>"
                node = ("cmp", op, node, self.parse_additive())
                continue
            break
        return node

    def parse_additive(self) -> Node:
        node = self.parse_multiplicative()
        while True:
            tok = self.peek()
            if tok is not None and tok[0] == "op" and tok[1] in {"+", "-"}:
                self.pos += 1
                node = ("bin", tok[1], node, self.parse_multiplicative())
            else:
                break
        return node

    def parse_multiplicative(self) -> Node:
        node = self.parse_unary()
        while True:
            tok = self.peek()
            if tok is not None and tok[0] == "op" and tok[1] in {"*", "/"}:
                self.pos += 1
                node = ("bin", tok[1], node, self.parse_unary())
            else:
                break
        return node

    def parse_unary(self) -> Node:
        if self.accept_op("-"):
            return ("neg", self.parse_unary())
        if self.accept_op("+"):
            return self.parse_unary()
        return self.parse_primary()

    def parse_primary(self) -> Node:
        tok = self.peek()
        if tok is None:
            raise ValueError("unexpected end of expression")
        kind, value = tok
        if tok == ("op", "("):
            self.pos += 1
            node = self.parse_or()
            self.expect_op(")")
            return node
        if kind in {"str", "num"}:
            self.pos += 1
            return (kind, value)
        if kind == "word":
            self.pos += 1
            if self.peek() == ("op", "("):
                self.pos += 1
                args: list[Node] = []
                if not self.accept_op(")"):
                    args.append(self.parse_or())
                    while self.accept_op(","):
                        args.append(self.parse_or())
                    self.expect_op(")")
                if value == "char_length":
                    value = "length"
                elif value == "btrim":
                    value = "trim"
                return ("func", value, args)
            return ("ident", value)
        raise ValueError(f"unexpected token {tok!r} at {self.pos}")

    def _parse_paren_list(self) -> list[Node]:
        self.expect_op("(")
        items: list[Node] = []
        if not self.accept_op(")"):
            items.append(self.parse_or())
            while self.accept_op(","):
                items.append(self.parse_or())
            self.expect_op(")")
        return items


def _render(node: Node) -> str:
    kind = node[0]
    if kind in {"ident", "str", "num"}:
        return str(node[1])
    if kind == "func":
        args = ", ".join(_render(arg) for arg in node[2])
        return f"{node[1]}({args})"
    if kind == "neg":
        return f"(-{_render(node[1])})"
    if kind in {"is_null", "is_not_null"}:
        suffix = "is null" if kind == "is_null" else "is not null"
        return f"({_render(node[1])} {suffix})"
    if kind in {"in", "not_in"}:
        keyword = "in" if kind == "in" else "not in"
        items = ", ".join(_render(item) for item in node[2])
        return f"({_render(node[1])} {keyword} ({items}))"
    if kind in {"glob", "not_glob"}:
        keyword = "glob" if kind == "glob" else "not glob"
        return f"({_render(node[1])} {keyword} {_render(node[2])})"
    if kind == "cmp":
        return f"({_render(node[2])} {node[1]} {_render(node[3])})"
    if kind == "bin":
        return f"({_render(node[2])} {node[1]} {_render(node[3])})"
    if kind in {"and", "or"}:
        return f"({_render(node[1])} {kind} {_render(node[2])})"
    if kind == "not":
        return f"(not {_render(node[1])})"
    raise ValueError(f"unknown AST node {kind!r}")


def canonicalize_tokens(tokens: list[Token]) -> str:
    cleaned = _rewrite_any_array(_strip_casts(tokens))
    return _render(_ExprParser(cleaned).parse())


def canonicalize_expression(expr: str) -> str:
    return canonicalize_tokens(_tokenize(expr))


def _scan_clause_violations(sql_text: str) -> list[str]:
    """Reject COLLATE and ON CONFLICT clauses unless exactly allowlisted."""
    tokens = _tokenize(sql_text)
    diffs: list[str] = []
    context: str | None = None
    i = 0
    while i < len(tokens):
        token = tokens[i]
        if token == ("op", ";"):
            context = None
            i += 1
            continue
        if token == ("word", "create"):
            j = i + 1
            while (
                j < len(tokens)
                and tokens[j][0] == "word"
                and tokens[j][1] in {"unique", "temp", "temporary"}
            ):
                j += 1
            if j < len(tokens) and tokens[j] == ("word", "table"):
                if j + 1 < len(tokens) and tokens[j + 1][0] == "word":
                    context = tokens[j + 1][1]
                i = j + 2
                continue
            if j < len(tokens) and tokens[j] == ("word", "index"):
                k = j + 1
                while k < len(tokens) and tokens[k] not in {
                    ("word", "on"),
                    ("op", ";"),
                }:
                    k += 1
                if (
                    k < len(tokens)
                    and tokens[k] == ("word", "on")
                    and k + 1 < len(tokens)
                    and tokens[k + 1][0] == "word"
                ):
                    context = tokens[k + 1][1]
                i = k + 2
                continue
        if token == ("word", "insert"):
            j = i + 1
            while (
                j < len(tokens)
                and tokens[j] != ("word", "into")
                and tokens[j] != ("op", ";")
            ):
                j += 1
            if (
                j < len(tokens)
                and tokens[j] == ("word", "into")
                and j + 1 < len(tokens)
                and tokens[j + 1][0] == "word"
            ):
                context = tokens[j + 1][1]
            i = j + 2
            continue
        if token == ("word", "collate"):
            object_name = context or "<baseline>"
            key = (object_name, "COLLATE")
            if key not in BASELINE_CLAUSE_ALLOWLIST:
                collation = tokens[i + 1][1] if i + 1 < len(tokens) else ""
                diffs.append(
                    f"unlisted baseline clause COLLATE on {object_name} "
                    f"({collation})"
                )
            i += 1
            continue
        if (
            token == ("word", "on")
            and i + 1 < len(tokens)
            and tokens[i + 1] == ("word", "conflict")
        ):
            object_name = context or "<baseline>"
            key = (object_name, "ON CONFLICT")
            if key not in BASELINE_CLAUSE_ALLOWLIST:
                diffs.append(
                    f"unlisted baseline clause ON CONFLICT on {object_name}"
                )
            i += 2
            continue
        i += 1
    return diffs


def _extract_column_collations(table_sql: str) -> dict[str, str]:
    """Map declared column names to their SQLite collation (default BINARY)."""
    tokens = _tokenize(table_sql)
    try:
        open_idx = next(
            index for index, token in enumerate(tokens) if token == ("op", "(")
        )
    except StopIteration:
        return {}
    segments: list[list[Token]] = []
    current: list[Token] = []
    depth = 0
    for token in tokens[open_idx + 1 :]:
        if token == ("op", "("):
            depth += 1
            current.append(token)
        elif token == ("op", ")"):
            if depth == 0:
                segments.append(current)
                break
            depth -= 1
            current.append(token)
        elif token == ("op", ",") and depth == 0:
            segments.append(current)
            current = []
        else:
            current.append(token)
    constraint_starters = {"constraint", "primary", "unique", "foreign", "check"}
    collations: dict[str, str] = {}
    for segment in segments:
        if not segment or segment[0][0] != "word":
            continue
        first = segment[0][1]
        if first in constraint_starters:
            continue
        collation = "BINARY"
        for index, token in enumerate(segment):
            if (
                token == ("word", "collate")
                and index + 1 < len(segment)
                and segment[index + 1][0] == "word"
            ):
                collation = segment[index + 1][1].upper()
        collations[first.lower()] = collation
    return collations


def _normalize_pg_collation(collation: str | None) -> str | None:
    if collation is None:
        return None
    value = collation.strip().lower()
    return "default" if value == "default" else value


def _normalize_sqlite_collation(collation: str | None) -> str:
    if collation is None:
        return "default"
    value = collation.strip().upper()
    return "default" if value == "BINARY" else value.lower()


def _collations_equivalent(
    pg_collation: str | None, sqlite_collation: str | None
) -> bool:
    pg_normalized = _normalize_pg_collation(pg_collation)
    sqlite_normalized = _normalize_sqlite_collation(sqlite_collation)
    if pg_normalized is None:
        # Non-collatable Postgres type: SQLite must still use its default.
        return sqlite_normalized == "default"
    return pg_normalized == sqlite_normalized


# ---------------------------------------------------------------------------
# Schema data model and loaders
# ---------------------------------------------------------------------------


@dataclass
class ColumnSchema:
    name: str
    type_name: str  # PG udt_name or SQLite declared type
    not_null: bool
    default: str | None
    position: int
    collation: str | None = None


@dataclass
class IndexSchema:
    name: str
    table: str
    unique: bool
    columns: tuple[tuple[str, bool], ...]
    predicate: str | None
    method: str = "btree"
    collations: tuple[str | None, ...] = ()


@dataclass(frozen=True)
class ForeignKeySchema:
    table: str
    columns: tuple[str, ...]
    ref_table: str
    ref_columns: tuple[str, ...]
    on_update: str
    on_delete: str


@dataclass
class TableSchema:
    name: str
    columns: list[ColumnSchema] = field(default_factory=list)
    pk: tuple[str, ...] = ()
    uniques: set[tuple[str, ...]] = field(default_factory=set)
    indexes: dict[str, IndexSchema] = field(default_factory=dict)
    fks: tuple[ForeignKeySchema, ...] = ()
    checks: dict[str, str] = field(default_factory=dict)
    unnamed_checks: list[str] = field(default_factory=list)
    strict: bool = True

    @property
    def column_map(self) -> dict[str, ColumnSchema]:
        return {column.name: column for column in self.columns}


@dataclass
class Schema:
    tables: dict[str, TableSchema]
    clause_diffs: list[str] = field(default_factory=list)


def _load_pg_schema(pg_url: str) -> Schema:
    require_validation_target(pg_url)
    table_rows = query_json_rows(
        pg_url,
        "SELECT table_name FROM information_schema.tables "
        "WHERE table_schema = 'public' AND table_type = 'BASE TABLE' "
        "ORDER BY table_name",
        readonly=True,
    )
    column_rows = query_json_rows(
        pg_url,
        "SELECT ic.table_name, ic.column_name, ic.udt_name, ic.is_nullable, "
        "ic.column_default, ic.ordinal_position, "
        "(SELECT coll.collname FROM pg_collation coll "
        " WHERE coll.oid = a.attcollation) AS collation_name "
        "FROM information_schema.columns ic "
        "JOIN pg_namespace n ON n.nspname = ic.table_schema "
        "JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = ic.table_name "
        "JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = "
        "  (SELECT attnum FROM pg_attribute WHERE attrelid = c.oid "
        "   AND attname = ic.column_name AND attnum > 0) "
        "WHERE ic.table_schema = 'public' "
        "ORDER BY ic.table_name, ic.ordinal_position",
        readonly=True,
    )
    pk_rows = query_json_rows(
        pg_url,
        "SELECT rc.relname AS table_name, "
        "array_agg(a.attname ORDER BY u.ordinality) AS columns "
        "FROM pg_constraint c "
        "JOIN pg_class rc ON rc.oid = c.conrelid "
        "JOIN pg_namespace rn ON rn.oid = rc.relnamespace "
        "JOIN LATERAL unnest(c.conkey) WITH ORDINALITY AS u(attnum, ordinality) ON true "
        "JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = u.attnum "
        "WHERE rn.nspname = 'public' AND c.contype = 'p' "
        "GROUP BY rc.relname, c.oid ORDER BY rc.relname",
        readonly=True,
    )
    unique_rows = query_json_rows(
        pg_url,
        "SELECT rc.relname AS table_name, "
        "array_agg(a.attname ORDER BY u.ordinality) AS columns "
        "FROM pg_constraint c "
        "JOIN pg_class rc ON rc.oid = c.conrelid "
        "JOIN pg_namespace rn ON rn.oid = rc.relnamespace "
        "JOIN LATERAL unnest(c.conkey) WITH ORDINALITY AS u(attnum, ordinality) ON true "
        "JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = u.attnum "
        "WHERE rn.nspname = 'public' AND c.contype = 'u' "
        "GROUP BY rc.relname, c.oid ORDER BY rc.relname, c.oid",
        readonly=True,
    )
    check_rows = query_json_rows(
        pg_url,
        "SELECT rc.relname AS table_name, con.conname AS constraint_name, "
        "pg_get_constraintdef(con.oid) AS definition "
        "FROM pg_constraint con "
        "JOIN pg_class rc ON rc.oid = con.conrelid "
        "JOIN pg_namespace rn ON rn.oid = rc.relnamespace "
        "WHERE rn.nspname = 'public' AND con.contype = 'c' "
        "ORDER BY rc.relname, con.conname",
        readonly=True,
    )
    index_rows = query_json_rows(
        pg_url,
        "SELECT tc.relname AS table_name, ic.relname AS index_name, "
        "ix.indisunique AS is_unique, am.amname AS method, "
        "pg_get_expr(ix.indpred, ix.indrelid) AS predicate, "
        "(SELECT json_agg(json_build_object("
        "  'expr', pg_get_indexdef(ix.indexrelid, k, true), "
        "  'descending', pg_index_column_has_property(ix.indexrelid, k, 'desc')"
        ") ORDER BY k) "
        " FROM generate_series(1, ix.indnkeyatts) AS k) AS columns, "
        "(SELECT json_agg(("
        "  SELECT coll.collname FROM pg_collation coll "
        "  WHERE coll.oid = ix.indcollation[k - 1]"
        ") ORDER BY k) "
        " FROM generate_series(1, ix.indnkeyatts) AS k) AS collations "
        "FROM pg_index ix "
        "JOIN pg_class ic ON ic.oid = ix.indexrelid "
        "JOIN pg_class tc ON tc.oid = ix.indrelid "
        "JOIN pg_namespace tn ON tn.oid = tc.relnamespace "
        "JOIN pg_am am ON am.oid = ic.relam "
        "WHERE tn.nspname = 'public' "
        "AND NOT EXISTS ("
        "  SELECT 1 FROM pg_constraint con "
        "  WHERE con.conindid = ix.indexrelid AND con.contype IN ('p', 'u')"
        ") ORDER BY tc.relname, ic.relname",
        readonly=True,
    )
    fk_rows = query_json_rows(
        pg_url,
        "SELECT tc.relname AS table_name, con.conname AS constraint_name, "
        "rc.relname AS ref_table, "
        "array_agg(ta.attname ORDER BY ku.ord) AS columns, "
        "array_agg(ra_attr.attname ORDER BY ku.ord) AS ref_columns, "
        "con.confupdtype AS on_update, con.confdeltype AS on_delete "
        "FROM pg_constraint con "
        "JOIN pg_class tc ON tc.oid = con.conrelid "
        "JOIN pg_namespace tn ON tn.oid = tc.relnamespace "
        "JOIN pg_class rc ON rc.oid = con.confrelid "
        "JOIN LATERAL unnest(con.conkey, con.confkey) "
        "  WITH ORDINALITY AS ku(ca, ra, ord) ON true "
        "JOIN pg_attribute ta ON ta.attrelid = con.conrelid AND ta.attnum = ku.ca "
        "JOIN pg_attribute ra_attr ON ra_attr.attrelid = con.confrelid "
        "  AND ra_attr.attnum = ku.ra "
        "WHERE tn.nspname = 'public' AND con.contype = 'f' "
        "GROUP BY tc.relname, con.conname, rc.relname, con.confupdtype, con.confdeltype "
        "ORDER BY tc.relname, con.conname",
        readonly=True,
    )

    schema = Schema(tables={})
    for row in table_rows:
        schema.tables[row["table_name"]] = TableSchema(name=row["table_name"])
    for row in column_rows:
        table = schema.tables[row["table_name"]]
        table.columns.append(
            ColumnSchema(
                name=row["column_name"],
                type_name=row["udt_name"],
                not_null=row["is_nullable"] == "NO",
                default=row["column_default"],
                position=int(row["ordinal_position"]),
                collation=row["collation_name"],
            )
        )
    for row in pk_rows:
        if row["table_name"] in schema.tables:
            schema.tables[row["table_name"]].pk = tuple(row["columns"])
    for row in unique_rows:
        if row["table_name"] in schema.tables:
            schema.tables[row["table_name"]].uniques.add(tuple(row["columns"]))
    for row in check_rows:
        if row["table_name"] not in schema.tables:
            continue
        tokens = _tokenize(row["definition"])
        if not tokens or tokens[0] != ("word", "check") or tokens[1] != ("op", "("):
            raise SchemaParityError(
                [f"unexpected Postgres check definition: {row['definition']}"]
            )
        depth = 0
        end = None
        for idx in range(1, len(tokens)):
            if tokens[idx] == ("op", "("):
                depth += 1
            elif tokens[idx] == ("op", ")"):
                depth -= 1
                if depth == 0:
                    end = idx
                    break
        if end is None:
            raise SchemaParityError(
                [f"unbalanced Postgres check definition: {row['definition']}"]
            )
        schema.tables[row["table_name"]].checks[row["constraint_name"]] = (
            canonicalize_tokens(tokens[2:end])
        )
    for row in index_rows:
        if row["table_name"] not in schema.tables:
            continue
        columns = tuple(
            (re.sub(r"\s+", "", (entry["expr"] or "").strip().strip('"')).lower(),
             bool(entry["descending"]))
            for entry in (row["columns"] or [])
        )
        predicate = (
            canonicalize_expression(row["predicate"]) if row["predicate"] else None
        )
        schema.tables[row["table_name"]].indexes[row["index_name"]] = IndexSchema(
            name=row["index_name"],
            table=row["table_name"],
            unique=bool(row["is_unique"]),
            columns=columns,
            predicate=predicate,
            method=row["method"],
            collations=tuple(row["collations"] or []),
        )
    fks_by_table: dict[str, list[ForeignKeySchema]] = {}
    for row in fk_rows:
        if row["table_name"] not in schema.tables:
            continue
        fks_by_table.setdefault(row["table_name"], []).append(
            ForeignKeySchema(
                table=row["table_name"],
                columns=tuple(row["columns"]),
                ref_table=row["ref_table"],
                ref_columns=tuple(row["ref_columns"]),
                on_update=PG_ACTION[row["on_update"]],
                on_delete=PG_ACTION[row["on_delete"]],
            )
        )
    for table_name, fks in fks_by_table.items():
        schema.tables[table_name].fks = tuple(
            sorted(
                fks,
                key=lambda fk: (fk.columns, fk.ref_table, fk.ref_columns, fk.on_delete),
            )
        )
    return schema


def _quote_ident(name: str) -> str:
    return '"' + name.replace('"', '""') + '"'


def _extract_checks(table_sql: str) -> tuple[dict[str, str], list[str]]:
    tokens = _tokenize(table_sql)
    named: dict[str, str] = {}
    unnamed: list[str] = []
    i = 0
    while i < len(tokens):
        if tokens[i] == ("word", "constraint"):
            if (
                i + 3 < len(tokens)
                and tokens[i + 1][0] == "word"
                and tokens[i + 2] == ("word", "check")
                and tokens[i + 3] == ("op", "(")
            ):
                name = tokens[i + 1][1]
                depth = 0
                j = i + 3
                while j < len(tokens):
                    if tokens[j] == ("op", "("):
                        depth += 1
                    elif tokens[j] == ("op", ")"):
                        depth -= 1
                        if depth == 0:
                            break
                    j += 1
                if j >= len(tokens):
                    raise SchemaParityError(
                        [f"unbalanced CHECK constraint {name} in table SQL"]
                    )
                if name in named:
                    raise SchemaParityError(
                        [f"duplicate named CHECK constraint {name}"]
                    )
                named[name] = canonicalize_tokens(tokens[i + 4 : j])
                i = j + 1
                continue
            i += 1
            continue
        if tokens[i] == ("word", "check") and tokens[i + 1 : i + 2] == [("op", "(")]:
            depth = 0
            j = i + 1
            while j < len(tokens):
                if tokens[j] == ("op", "("):
                    depth += 1
                elif tokens[j] == ("op", ")"):
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            if j >= len(tokens):
                raise SchemaParityError(["unbalanced unnamed CHECK constraint"])
            unnamed.append(canonicalize_tokens(tokens[i + 2 : j]))
            i = j + 1
            continue
        i += 1
    return named, unnamed


def _extract_index_predicate(index_sql: str) -> str | None:
    tokens = _tokenize(index_sql)
    depth = 0
    for i, token in enumerate(tokens):
        if token == ("op", "("):
            depth += 1
        elif token == ("op", ")"):
            depth -= 1
        elif token == ("word", "where") and depth == 0:
            expr_tokens = tokens[i + 1 :]
            while expr_tokens and expr_tokens[-1] == ("op", ";"):
                expr_tokens.pop()
            return canonicalize_tokens(expr_tokens)
    return None


def _load_sqlite_schema(sqlite_path: Path) -> Schema:
    conn = sqlite3.connect(str(sqlite_path))
    try:
        table_rows = conn.execute(
            "SELECT name, sql FROM sqlite_master "
            "WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
        ).fetchall()
        schema_sql_rows = conn.execute(
            "SELECT sql FROM sqlite_master "
            "WHERE type IN ('table', 'index') AND sql IS NOT NULL "
            "ORDER BY type, name"
        ).fetchall()
        clause_diffs: list[str] = []
        for (sql_text,) in schema_sql_rows:
            clause_diffs.extend(_scan_clause_violations(sql_text))
        table_list = {
            row[1]: row
            for row in conn.execute("PRAGMA table_list").fetchall()
            if row[0] == "main"
        }
        schema = Schema(tables={}, clause_diffs=clause_diffs)
        for name, table_sql in table_rows:
            table = TableSchema(name=name)
            table.strict = bool(table_list.get(name, (None, None, None, None, None, 0))[5])
            column_collations = _extract_column_collations(table_sql or "")
            info_rows = conn.execute(
                f"PRAGMA table_info({_quote_ident(name)})"
            ).fetchall()
            pk_pairs: list[tuple[int, str]] = []
            for _cid, col_name, col_type, notnull, default, pk in info_rows:
                table.columns.append(
                    ColumnSchema(
                        name=col_name,
                        type_name=(col_type or "").strip().upper(),
                        not_null=bool(notnull),
                        default=default,
                        position=len(table.columns) + 1,
                        collation=column_collations.get(
                            col_name.lower(), "BINARY"
                        ),
                    )
                )
                if pk:
                    pk_pairs.append((int(pk), col_name))
            table.pk = tuple(col for _order, col in sorted(pk_pairs))
            table.checks, table.unnamed_checks = _extract_checks(table_sql or "")
            for _seq, index_name, unique, origin, partial in conn.execute(
                f"PRAGMA index_list({_quote_ident(name)})"
            ).fetchall():
                xinfo = [
                    row
                    for row in conn.execute(
                        f"PRAGMA index_xinfo({_quote_ident(index_name)})"
                    ).fetchall()
                    if row[5] == 1
                ]
                index_columns = tuple(
                    ((row[2] or "").lower(), bool(row[3])) for row in xinfo
                )
                index_collations = tuple(
                    (row[4] or "BINARY").upper() for row in xinfo
                )
                if origin == "u":
                    table.uniques.add(tuple(col for col, _desc in index_columns))
                elif origin == "c":
                    sql_row = conn.execute(
                        "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = ?",
                        (index_name,),
                    ).fetchone()
                    index_sql = sql_row[0] if sql_row else ""
                    table.indexes[index_name] = IndexSchema(
                        name=index_name,
                        table=name,
                        unique=bool(unique),
                        columns=index_columns,
                        predicate=_extract_index_predicate(index_sql)
                        if partial
                        else None,
                        method="btree",
                        collations=index_collations,
                    )
            fk_groups: dict[int, list[tuple[Any, ...]]] = {}
            for row in conn.execute(
                f"PRAGMA foreign_key_list({_quote_ident(name)})"
            ).fetchall():
                fk_id, seq, ref_table, from_col, to_col, on_update, on_delete, _match = row
                fk_groups.setdefault(int(fk_id), []).append(
                    (int(seq), ref_table, from_col, to_col, on_update, on_delete)
                )
            fks = []
            for group in fk_groups.values():
                ordered = sorted(group, key=lambda entry: entry[0])
                fks.append(
                    ForeignKeySchema(
                        table=name,
                        columns=tuple(entry[2] for entry in ordered),
                        ref_table=ordered[0][1].lower(),
                        ref_columns=tuple(entry[3] for entry in ordered),
                        on_update=ordered[0][4].upper(),
                        on_delete=ordered[0][5].upper(),
                    )
                )
            table.fks = tuple(
                sorted(
                    fks,
                    key=lambda fk: (
                        fk.columns,
                        fk.ref_table,
                        fk.ref_columns,
                        fk.on_delete,
                    ),
                )
            )
            schema.tables[name] = table
        return schema
    finally:
        conn.close()


def apply_baseline(sqlite_path: Path, sql_text: str | None = None) -> None:
    """Create a fresh SQLite database file from the baseline SQL."""
    path = Path(sqlite_path)
    if path.exists():
        if path.stat().st_size != 0:
            raise ValueError(
                f"refusing to overwrite non-empty SQLite file {path}; pass a fresh path"
            )
        path.unlink()
    path.parent.mkdir(parents=True, exist_ok=True)
    script = BASELINE_PATH.read_text() if sql_text is None else sql_text
    conn = sqlite3.connect(str(path))
    try:
        conn.executescript(script)
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# Comparator
# ---------------------------------------------------------------------------


def _normalize_pg_default(default: str | None) -> str | None:
    if default is None:
        return None
    value = default.strip()
    lowered = value.lower()
    if re.fullmatch(r"now\(\)", lowered):
        return "clock:now()"
    if re.fullmatch(r"gen_random_uuid\(\)", lowered):
        return "uuid:gen_random_uuid()"
    # Drop trailing Postgres type-cast on literal defaults, e.g. 'global'::text.
    value = re.sub(r"::[A-Za-z_][A-Za-z_ ]*$", "", value).strip()
    return value


def _normalize_sqlite_default(default: str | None) -> str | None:
    if default is None:
        return None
    return default.strip()


def _encoding_checks_for_pg_table(
    table: TableSchema,
) -> tuple[dict[str, str], dict[str, str]]:
    """Return (expected check name -> canonical expr, column name -> expected type)."""
    expected_checks: dict[str, str] = {}
    expected_types: dict[str, str] = {}
    for column in table.columns:
        pg_type = column.type_name
        sqlite_type = PG_TO_SQLITE_TYPE.get(pg_type)
        if sqlite_type is None:
            continue
        expected_types[column.name] = sqlite_type
        name = column.name
        if pg_type == "uuid":
            check_name = f"uuid_{name}"
            expr = (
                f"length({name}) = 16"
                if column.not_null
                else f"{name} IS NULL OR length({name}) = 16"
            )
            expected_checks[check_name] = canonicalize_expression(expr)
        elif pg_type == "timestamptz":
            check_name = f"ts_{name}"
            expr = (
                f"{name} > 0" if column.not_null else f"{name} IS NULL OR {name} > 0"
            )
            expected_checks[check_name] = canonicalize_expression(expr)
        elif pg_type == "date":
            check_name = f"date_{name}"
            expr = (
                f"{name} GLOB "
                "'[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'"
            )
            expected_checks[check_name] = canonicalize_expression(expr)
        elif pg_type == "jsonb":
            check_name = f"json_{name}"
            expr = (
                f"json_valid({name})"
                if column.not_null
                else f"{name} IS NULL OR json_valid({name})"
            )
            expected_checks[check_name] = canonicalize_expression(expr)
    return expected_checks, expected_types


def compare_schemas(pg: Schema, sqlite: Schema) -> list[str]:
    diffs: list[str] = list(dict.fromkeys(sqlite.clause_diffs))
    pg_tables = set(pg.tables)
    sqlite_tables = set(sqlite.tables)

    for name in sorted(pg_tables - sqlite_tables):
        if name in MISSING_TABLE_ALLOWLIST:
            continue
        diffs.append(f"missing table in SQLite: {name}")
    for name in sorted(sqlite_tables - pg_tables):
        diffs.append(f"extra table in SQLite: {name}")

    for name in sorted(pg_tables & sqlite_tables):
        if name in MISSING_TABLE_ALLOWLIST:
            continue
        pg_table = pg.tables[name]
        sq_table = sqlite.tables[name]
        if not sq_table.strict:
            diffs.append(f"table not STRICT in SQLite: {name}")

        pg_cols = pg_table.column_map
        sq_cols = sq_table.column_map
        for col_name in sorted(set(pg_cols) - set(sq_cols)):
            diffs.append(f"missing column in SQLite: {name}.{col_name}")
        for col_name in sorted(set(sq_cols) - set(pg_cols)):
            diffs.append(f"extra column in SQLite: {name}.{col_name}")

        expected_encodings, expected_types = _encoding_checks_for_pg_table(pg_table)
        for col_name in [col.name for col in pg_table.columns]:
            if col_name not in sq_cols:
                continue
            pg_col = pg_cols[col_name]
            sq_col = sq_cols[col_name]
            expected_type = expected_types.get(col_name)
            if pg_col.type_name not in PG_TO_SQLITE_TYPE:
                diffs.append(
                    f"unknown Postgres type (fail closed): {name}.{col_name} "
                    f"({pg_col.type_name})"
                )
            elif expected_type is not None and sq_col.type_name != expected_type:
                diffs.append(
                    f"column type mismatch: {name}.{col_name} "
                    f"(Postgres {pg_col.type_name} -> expected SQLite {expected_type}, "
                    f"got {sq_col.type_name})"
                )
            if not _collations_equivalent(pg_col.collation, sq_col.collation):
                diffs.append(
                    f"column collation mismatch: {name}.{col_name} "
                    f"(Postgres {pg_col.collation!r}, SQLite {sq_col.collation!r})"
                )
            if pg_col.not_null != sq_col.not_null:
                diffs.append(
                    f"nullability mismatch: {name}.{col_name} "
                    f"(Postgres {'NOT NULL' if pg_col.not_null else 'nullable'}, "
                    f"SQLite {'NOT NULL' if sq_col.not_null else 'nullable'})"
                )
            pg_default = _normalize_pg_default(pg_col.default)
            sq_default = _normalize_sqlite_default(sq_col.default)
            if pg_default != sq_default:
                key = (name, col_name)
                if (
                    key in DROPPED_DEFAULT_ALLOWLIST
                    and pg_default in {"clock:now()", "uuid:gen_random_uuid()"}
                    and sq_default is None
                ):
                    pass
                else:
                    diffs.append(
                        f"default mismatch: {name}.{col_name} "
                        f"(Postgres {pg_default!r}, SQLite {sq_default!r})"
                    )

        pg_order = [col.name for col in pg_table.columns if col.name in sq_cols]
        sq_order = [col.name for col in sq_table.columns if col.name in pg_cols]
        if pg_order != sq_order:
            diffs.append(f"column order mismatch: {name}")

        if pg_table.pk != sq_table.pk:
            diffs.append(
                f"primary key mismatch: {name} "
                f"(Postgres {pg_table.pk}, SQLite {sq_table.pk})"
            )
        if pg_table.uniques != sq_table.uniques:
            diffs.append(
                f"unique constraint mismatch: {name} "
                f"(Postgres {sorted(pg_table.uniques)}, "
                f"SQLite {sorted(sq_table.uniques)})"
            )

        pg_index_names = set(pg_table.indexes)
        sq_index_names = set(sq_table.indexes)
        for index_name in sorted(pg_index_names - sq_index_names):
            if index_name in MISSING_INDEX_ALLOWLIST:
                continue
            diffs.append(f"missing index in SQLite: {name}.{index_name}")
        for index_name in sorted(sq_index_names - pg_index_names):
            diffs.append(f"extra index in SQLite: {name}.{index_name}")
        for index_name in sorted(pg_index_names & sq_index_names):
            pg_index = pg_table.indexes[index_name]
            sq_index = sq_table.indexes[index_name]
            if pg_index.unique != sq_index.unique:
                diffs.append(
                    f"index uniqueness mismatch: {name}.{index_name} "
                    f"(Postgres unique={pg_index.unique}, SQLite unique={sq_index.unique})"
                )
            if pg_index.columns != sq_index.columns:
                diffs.append(
                    f"index columns mismatch: {name}.{index_name} "
                    f"(Postgres {pg_index.columns}, SQLite {sq_index.columns})"
                )
            if pg_index.predicate != sq_index.predicate:
                diffs.append(
                    f"index predicate mismatch: {name}.{index_name} "
                    f"(Postgres {pg_index.predicate!r}, SQLite {sq_index.predicate!r})"
                )
            if len(pg_index.collations) != len(sq_index.collations):
                diffs.append(
                    f"index collation count mismatch: {name}.{index_name} "
                    f"(Postgres {pg_index.collations!r}, "
                    f"SQLite {sq_index.collations!r})"
                )
            else:
                for position, (pg_collation, sq_collation) in enumerate(
                    zip(pg_index.collations, sq_index.collations)
                ):
                    if not _collations_equivalent(pg_collation, sq_collation):
                        diffs.append(
                            f"index collation mismatch: {name}.{index_name} "
                            f"column {position} (Postgres {pg_collation!r}, "
                            f"SQLite {sq_collation!r})"
                        )

        if pg_table.fks != sq_table.fks:
            pg_fk_set = set(pg_table.fks)
            sq_fk_set = set(sq_table.fks)
            for fk in sorted(pg_fk_set - sq_fk_set, key=repr):
                diffs.append(
                    f"missing/foreign-key mismatch on {name}: "
                    f"({', '.join(fk.columns)}) -> {fk.ref_table}"
                    f"({', '.join(fk.ref_columns)}) "
                    f"ON UPDATE {fk.on_update} ON DELETE {fk.on_delete}"
                )
            for fk in sorted(sq_fk_set - pg_fk_set, key=repr):
                diffs.append(
                    f"extra foreign key on {name}: "
                    f"({', '.join(fk.columns)}) -> {fk.ref_table}"
                    f"({', '.join(fk.ref_columns)}) "
                    f"ON UPDATE {fk.on_update} ON DELETE {fk.on_delete}"
                )

        # Encoding guards: SQLite-only length/timestamp/date/JSON checks must
        # exist exactly as expected; they are not compared to PG checks.
        sq_checks = sq_table.checks
        for check_name, expected_expr in sorted(expected_encodings.items()):
            if check_name not in sq_checks:
                diffs.append(f"missing encoding check in SQLite: {name}.{check_name}")
            elif sq_checks[check_name] != expected_expr:
                diffs.append(
                    f"encoding check mismatch in SQLite: {name}.{check_name} "
                    f"(expected {expected_expr!r}, got {sq_checks[check_name]!r})"
                )
        sq_semantic_checks = {
            check_name: expr
            for check_name, expr in sq_checks.items()
            if check_name not in expected_encodings
        }
        for unnamed in sq_table.unnamed_checks:
            diffs.append(f"unnamed CHECK constraint in SQLite: {name}: {unnamed}")

        pg_checks = pg_table.checks
        for check_name in sorted(set(pg_checks) - set(sq_semantic_checks)):
            diffs.append(f"missing CHECK constraint in SQLite: {name}.{check_name}")
        for check_name in sorted(set(sq_semantic_checks) - set(pg_checks)):
            diffs.append(f"extra CHECK constraint in SQLite: {name}.{check_name}")
        for check_name in sorted(set(pg_checks) & set(sq_semantic_checks)):
            pg_expr = pg_checks[check_name]
            sq_expr = sq_semantic_checks[check_name]
            if pg_expr == sq_expr:
                continue
            allowed = CHECK_EXPRESSION_ALLOWLIST.get((name, check_name))
            if allowed is not None:
                expected_pg, expected_sq, _reason = allowed
                if pg_expr == expected_pg and sq_expr == expected_sq:
                    continue
            diffs.append(
                f"CHECK expression mismatch: {name}.{check_name} "
                f"(Postgres {pg_expr!r}, SQLite {sq_expr!r})"
            )
    return diffs


def check_parity(
    pg_url: str = DEFAULT_VALIDATION_DB_URL,
    sqlite_path: Path | str | None = None,
    *,
    baseline_sql: str | None = None,
) -> list[str]:
    """Build a fresh SQLite baseline (unless sqlite_path exists) and diff schemas.

    If ``sqlite_path`` is supplied and already exists, it is loaded as-is. If
    it is None, a temporary fresh file is used. Raises SchemaParityError when
    any unexpected difference exists; returns the (empty) diff list otherwise.
    """
    import tempfile

    raw_clause_diffs: list[str] = []
    if sqlite_path is None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "schema.db"
            script = BASELINE_PATH.read_text() if baseline_sql is None else baseline_sql
            raw_clause_diffs = _scan_clause_violations(script)
            apply_baseline(path, script)
            sqlite_schema = _load_sqlite_schema(path)
            pg_schema = _load_pg_schema(pg_url)
            diffs = list(
                dict.fromkeys(
                    raw_clause_diffs + compare_schemas(pg_schema, sqlite_schema)
                )
            )
    else:
        path = Path(sqlite_path)
        if baseline_sql is not None:
            raw_clause_diffs = _scan_clause_violations(baseline_sql)
            apply_baseline(path, baseline_sql)
        elif not path.exists():
            script = BASELINE_PATH.read_text()
            raw_clause_diffs = _scan_clause_violations(script)
            apply_baseline(path, script)
        sqlite_schema = _load_sqlite_schema(path)
        pg_schema = _load_pg_schema(pg_url)
        diffs = list(
            dict.fromkeys(
                raw_clause_diffs + compare_schemas(pg_schema, sqlite_schema)
            )
        )
    if diffs:
        raise SchemaParityError(diffs)
    return diffs


def diff_baseline_sql(
    pg_url: str, baseline_sql: str
) -> list[str]:
    """Helper for tests: apply arbitrary baseline SQL and return raw diffs."""
    import tempfile

    raw_clause_diffs = _scan_clause_violations(baseline_sql)
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "schema.db"
        apply_baseline(path, baseline_sql)
        sqlite_schema = _load_sqlite_schema(path)
    pg_schema = _load_pg_schema(pg_url)
    return list(
        dict.fromkeys(raw_clause_diffs + compare_schemas(pg_schema, sqlite_schema))
    )


def main(argv: Iterable[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--pg-url",
        default=DEFAULT_VALIDATION_DB_URL,
        help="Postgres validation database URL (must be calco_validation)",
    )
    parser.add_argument(
        "--sqlite",
        required=True,
        help="Path for a fresh SQLite database file to create from the baseline",
    )
    parser.add_argument(
        "--baseline",
        default=str(BASELINE_PATH),
        help="SQLite baseline SQL file to apply (defaults to the repo baseline)",
    )
    args = parser.parse_args(list(argv) if argv is not None else None)
    try:
        baseline_text = Path(args.baseline).read_text()
        raw_clause_diffs = _scan_clause_violations(baseline_text)
        apply_baseline(Path(args.sqlite), baseline_text)
        sqlite_schema = _load_sqlite_schema(Path(args.sqlite))
        pg_schema = _load_pg_schema(args.pg_url)
        diffs = list(
            dict.fromkeys(
                raw_clause_diffs + compare_schemas(pg_schema, sqlite_schema)
            )
        )
    except (SchemaParityError, PgToolsError, ValueError) as exc:
        print(f"schema parity check failed: {exc}", file=sys.stderr)
        return 1
    if diffs:
        print("schema parity check failed:", file=sys.stderr)
        for diff in diffs:
            print(f"  - {diff}", file=sys.stderr)
        return 1
    print("schema parity check passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
