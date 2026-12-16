#!/usr/bin/env python3
"""Fail if the Postgres and SQLite backend test suites silently diverge or hide tests.

Checks:
1. `cargo test -- --list` for all targets (`--lib`, `--test all`,
   `--test journal_error_http`) under both engine feature sets. Sorted test
   names must match the committed per-target/per-engine baseline file
   (`backend/engine-test-baseline.tsv`) exactly, so removing a test on both
   engines fails unless the baseline is deliberately updated. PG-only and
   SQLite-only tests must be listed in `backend/engine-test-allowlist.tsv`,
   and stale allowlist entries fail too.
2. `cargo test -- --ignored --list` must match the exact allowlist of
   pre-existing ignored tests on both engines.
3. Robust attribute scan: any `ignore` form (including whitespace, multiple
   attributes per line, and `cfg_attr(..., ignore)`) fails unless it is one of
   the three pre-existing slow/manual ignores.
4. Any `cfg!(`, `#[cfg(`, or `#[cfg_attr(` inside a test function body fails
   unless that test is in the explicit per-engine-introspection allowlist.
   Engine cfg attributes on test items/modules must be allowlisted (or be a
   same-name wrapper verified present on both engines). Non-canonical
   `cfg_attr(... engine ... sqlx::test ...)` wrappers fail.

Run from anywhere; paths are resolved from this script. Pass
`--write-baseline` to regenerate the baseline after deliberate test changes.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

BACKEND_DIR = Path(__file__).resolve().parents[1]
ALLOWLIST_PATH = BACKEND_DIR / "engine-test-allowlist.tsv"
BASELINE_PATH = BACKEND_DIR / "engine-test-baseline.tsv"

TARGETS: list[tuple[str, list[str]]] = [
    ("lib", ["--lib"]),
    ("all", ["--test", "all"]),
    ("journal_error_http", ["--test", "journal_error_http"]),
]

ENGINES: dict[str, list[str]] = {
    "postgres": [],
    "sqlite": ["--no-default-features", "--features", "engine-sqlite"],
}

# Pre-existing ignored tests. Both the attribute gate and `--ignored --list`
# must agree exactly with this allowlist on both engines.
EXPECTED_IGNORED_TESTS: dict[str, set[str]] = {
    "lib": {
        "assistant::infra::images::tests::downscales_slow_large_images_to_expected_dimensions::case_1",
        "assistant::infra::images::tests::downscales_slow_large_images_to_expected_dimensions::case_2",
        "assistant::infra::images::tests::strips_jpeg_metadata_and_downscales_large_images",
        "catalog::domain::search_ranking::tests::benchmark_rank_catalog_13k_candidates",
    },
    "all": set(),
    "journal_error_http": set(),
}

ALLOWED_IGNORES: dict[str, list[str]] = {
    "src/assistant/infra/images.rs": [
        'ignore = "slow"',
        'ignore = "slow"',
    ],
    "src/catalog/domain/search_ranking.rs": [
        'ignore = "manual performance check for the ~13k product catalog"',
    ],
}

# Test modules gated to one engine; the tests inside them must be in the
# engine allowlist (verified by the list diff above).
ALLOWED_ENGINE_TEST_MODULES: dict[tuple[str, str], str] = {
    ("tests/suites/mod.rs", "migration2_guard"): (
        "Postgres-only Migration 2 DDL guard module; its single test is allowlisted"
    ),
    ("src/db/mod.rs", "sqlite_tests"): (
        "SQLite-only encoder/pool/transaction test module; all 10 tests are allowlisted"
    ),
}

ALLOWED_ENGINE_TEST_INNER_FILES: dict[str, str] = {
    "src/architecture_tests/sqlite_sql_scan/tests.rs": (
        "SQLite-only SQL/encoder scanner module; all 8 tests are allowlisted"
    ),
}

# Tests whose Postgres and SQLite wrappers have the same name (different
# runtime/pool construction per engine). Presence of each name on both engines
# is checked by the list diff; this set lets the cfg-gate recognise them.
SAME_NAME_ENGINE_WRAPPERS: set[str] = {
    "suites::http_concurrency::concurrent_http_keyed_log_writes_serialize_without_busy_errors",
    "suites::http_concurrency::concurrent_http_distinct_writes_all_persist",
    "suites::http_concurrency::concurrent_http_reads_succeed_while_writer_holds_lock",
}

# Legitimate per-engine introspection tests that branch inside their body with
# cfg/cfg! to assert each engine's real SQL/types/introspection behavior.
ALLOWED_CFG_BODY_TESTS: dict[tuple[str, str], str] = {
    (
        "src/shared/amount.rs",
        "sqlx_round_trip_and_non_finite_decode_fails",
    ): "Asserts Postgres vs SQLite non-finite/negative-zero Amount decode behavior.",
    (
        "src/shared/amount.rs",
        "fresh_database_has_no_numeric_columns_and_checks_survive",
    ): "Per-engine schema introspection (information_schema vs pragma_table_info).",
    (
        "src/shared/amount.rs",
        "postgres_storage_is_exact_f64_while_wire_rounds",
    ): "Per-engine bound-expression SQL (`::double precision` vs plain `$1`).",
    (
        "src/db/mod.rs",
        "postgres_round_trip_is_exact_after_truncation",
    ): "Per-engine timestamp round-trip SQL/type probing.",
    (
        "src/db/mod.rs",
        "sea_query_value_type_try_from_truncates",
    ): "Per-engine sea-query ValueType decode behavior.",
    (
        "tests/suites/array_child_tables.rs",
        "migration2_child_tables_exist_and_legacy_columns_are_absent",
    ): "Per-engine catalog introspection (information_schema/pg_indexes vs sqlite_master/pragma_table_info).",
}

# Current legitimate test/helper items that branch on engine features outside
# test functions (raw SQL seeds, temp-file production-pool setup, per-engine
# catalog introspection helpers). Each entry must be used or fails as stale.
ALLOWED_TEST_HELPERS: dict[tuple[str, str], str] = {
    (
        "tests/suites/import_lifecycle.rs",
        "fn seed_stored_import_error",
    ): "Per-engine raw SQL seed ($5::jsonb vs SQLite TEXT) for import-error dedup tests.",
    (
        "tests/suites/json_dedup.rs",
        "fn seed_raw_error",
    ): "Per-engine raw SQL seed ($5::jsonb vs SQLite TEXT) for the canonical payload table test.",
    (
        "tests/suites/http_concurrency.rs",
        "struct TempDbFile",
    ): "SQLite production-pool tests need a unique temp-file DB and drop cleanup guard.",
    (
        "tests/suites/http_concurrency.rs",
        "impl TempDbFile",
    ): "SQLite temp-file guard helpers (URL and cleanup) only exist for SQLite tests.",
    (
        "tests/suites/http_concurrency.rs",
        "impl Drop for TempDbFile",
    ): "SQLite temp-file cleanup guard removes .db/-wal/-shm on drop.",
    (
        "tests/suites/http_concurrency.rs",
        "fn setup_sqlite",
    ): "Builds the SQLite production connect_pool + migrations + router for concurrency tests.",
    (
        "tests/suites/db_seams.rs",
        "fn expected_defaulted_columns",
    ): "Postgres-only clock/uuid default allowlist for db_seams introspection.",
    (
        "tests/suites/db_seams.rs",
        "fn all_column_defaults",
    ): "Postgres information_schema column-default introspection helper.",
    (
        "tests/suites/db_seams.rs",
        "fn clock_defaulted_columns",
    ): "Filters Postgres defaulted columns to clock/uuid kinds for db_seams.",
    (
        "tests/suites/db_seams.rs",
        "fn assert_and_remove_schema_defaults",
    ): "Per-engine schema-default assertion/drop helper (PG DROP DEFAULT vs SQLite pragma check).",
    (
        "src/db/mod.rs",
        "fn null_timestamp_sql",
    ): "Per-engine SQL cast for the dual-engine DbTimestamp NULL-decode test.",
}

# Environment lookups in test code are forbidden unless explicitly allowlisted
# (DATABASE_URL is consumed inside sqlx's #[sqlx::test] macro expansion, not
# by test code itself).
ALLOWED_ENV_LOOKUPS: dict[tuple[str, str], str] = {}

CANONICAL_TEST_CFG_ATTRS = {
    '#[cfg_attr(feature = "engine-postgres", sqlx::test(migrations = "migrations/postgres"))]',
    '#[cfg_attr(all(feature = "engine-sqlite", not(feature = "engine-postgres")), sqlx::test(migrations = "migrations/sqlite"))]',
}


class ParityError(Exception):
    pass


@dataclass(frozen=True)
class AllowlistEntry:
    test_path: str
    engine: str
    justification: str
    counterpart: str


@dataclass(frozen=True)
class Attribute:
    start: int
    end: int
    line: int
    content: str
    full_view: str
    is_inner: bool


def load_allowlist() -> list[AllowlistEntry]:
    if not ALLOWLIST_PATH.is_file():
        raise ParityError(f"missing allowlist: {ALLOWLIST_PATH}")
    entries: list[AllowlistEntry] = []
    seen: set[tuple[str, str]] = set()
    for line_no, raw_line in enumerate(
        ALLOWLIST_PATH.read_text().splitlines(), start=1
    ):
        if not raw_line.strip() or raw_line.startswith("#"):
            continue
        parts = raw_line.split("\t")
        if len(parts) != 4:
            raise ParityError(
                f"{ALLOWLIST_PATH}:{line_no}: expected 4 tab-separated columns, got {len(parts)}"
            )
        test_path, engine, justification, counterpart = (
            part.strip() for part in parts
        )
        if engine not in {"postgres", "sqlite"}:
            raise ParityError(
                f"{ALLOWLIST_PATH}:{line_no}: engine must be postgres or sqlite, got {engine!r}"
            )
        if not test_path or not justification or not counterpart:
            raise ParityError(
                f"{ALLOWLIST_PATH}:{line_no}: empty column in allowlist entry"
            )
        key = (test_path, engine)
        if key in seen:
            raise ParityError(
                f"{ALLOWLIST_PATH}:{line_no}: duplicate allowlist entry {key}"
            )
        seen.add(key)
        entries.append(
            AllowlistEntry(test_path, engine, justification, counterpart)
        )
    return entries


def run_cargo_test_list(
    engine: str,
    target_args: list[str],
    *,
    ignored: bool = False,
) -> set[str]:
    command = [
        "cargo",
        "test",
        "--locked",
        *ENGINES[engine],
        *target_args,
        "--",
        *(["--ignored"] if ignored else []),
        "--list",
    ]
    result = subprocess.run(
        command,
        cwd=BACKEND_DIR,
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        raise ParityError(
            "test listing failed for "
            + " ".join(command)
            + f"\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    names: set[str] = set()
    for line in result.stdout.splitlines():
        if line.endswith(": test"):
            names.add(line[: -len(": test")])
    return names


def check_list_parity(
    entries: list[AllowlistEntry],
) -> dict[str, dict[str, set[str]]]:
    listings: dict[str, dict[str, set[str]]] = {engine: {} for engine in ENGINES}
    for engine in ENGINES:
        for target_name, target_args in TARGETS:
            names = run_cargo_test_list(engine, target_args)
            if not names:
                raise ParityError(
                    f"no tests listed for {engine} --{target_name}"
                )
            listings[engine][target_name] = names
            print(f"{engine:8} --{target_name}: {len(names)} tests")

    pg_all = set().union(*listings["postgres"].values())
    sq_all = set().union(*listings["sqlite"].values())
    pg_only = pg_all - sq_all
    sq_only = sq_all - pg_all

    allowlisted_pg = {e.test_path for e in entries if e.engine == "postgres"}
    allowlisted_sq = {e.test_path for e in entries if e.engine == "sqlite"}

    errors: list[str] = []
    for path in sorted(pg_only - allowlisted_pg):
        errors.append(f"PG-only test not in allowlist: {path}")
    for path in sorted(sq_only - allowlisted_sq):
        errors.append(f"SQLite-only test not in allowlist: {path}")
    for path in sorted(allowlisted_pg - pg_only):
        errors.append(f"stale PG allowlist entry (not PG-only): {path}")
    for path in sorted(allowlisted_sq - sq_only):
        errors.append(f"stale SQLite allowlist entry (not SQLite-only): {path}")
    if errors:
        raise ParityError("\n".join(errors))

    print(
        "list parity OK: "
        f"postgres={len(pg_all)} sqlite={len(sq_all)} "
        f"pg_only={len(pg_only)} (allowlisted) "
        f"sqlite_only={len(sq_only)} (allowlisted)"
    )
    return listings


def check_ignored_lists() -> None:
    errors: list[str] = []
    for engine in ENGINES:
        for target_name, target_args in TARGETS:
            actual = run_cargo_test_list(engine, target_args, ignored=True)
            expected = EXPECTED_IGNORED_TESTS[target_name]
            if actual != expected:
                errors.append(
                    f"ignored test list mismatch for {engine} --{target_name}: "
                    f"missing={sorted(expected - actual)} extra={sorted(actual - expected)}"
                )
    if errors:
        raise ParityError("\n".join(errors))
    print(
        "ignored-test list OK: "
        f"{len(EXPECTED_IGNORED_TESTS['lib'])} pre-existing ignored tests on both engines"
    )


def load_baseline() -> dict[tuple[str, str], set[str]]:
    if not BASELINE_PATH.is_file():
        raise ParityError(
            f"missing baseline: {BASELINE_PATH} "
            "(regenerate deliberately with --write-baseline)"
        )
    baseline: dict[tuple[str, str], set[str]] = {
        (engine, target_name): set()
        for engine in ENGINES
        for target_name, _ in TARGETS
    }
    seen: set[tuple[str, str, str]] = set()
    for line_no, raw_line in enumerate(
        BASELINE_PATH.read_text().splitlines(), start=1
    ):
        if not raw_line.strip() or raw_line.startswith("#"):
            continue
        parts = raw_line.split("\t")
        if len(parts) != 3:
            raise ParityError(
                f"{BASELINE_PATH}:{line_no}: expected 3 tab-separated columns"
            )
        engine, target_name, test_path = parts
        if (engine, target_name) not in baseline:
            raise ParityError(
                f"{BASELINE_PATH}:{line_no}: unknown engine/target {engine!r}/{target_name!r}"
            )
        key = (engine, target_name, test_path)
        if key in seen:
            raise ParityError(f"{BASELINE_PATH}:{line_no}: duplicate {key}")
        seen.add(key)
        baseline[(engine, target_name)].add(test_path)
    return baseline


def write_baseline(listings: dict[str, dict[str, set[str]]]) -> None:
    lines = ["# engine\ttarget\ttest_path"]
    for engine in ("postgres", "sqlite"):
        for target_name, _ in TARGETS:
            for test_path in sorted(listings[engine][target_name]):
                lines.append(f"{engine}\t{target_name}\t{test_path}")
    BASELINE_PATH.write_text("\n".join(lines) + "\n")


def check_baseline(
    listings: dict[str, dict[str, set[str]]],
    baseline: dict[tuple[str, str], set[str]],
) -> None:
    errors: list[str] = []
    for engine in ENGINES:
        for target_name, _ in TARGETS:
            expected = baseline[(engine, target_name)]
            actual = listings[engine][target_name]
            missing = sorted(expected - actual)
            added = sorted(actual - expected)
            if missing:
                errors.append(
                    f"baseline test(s) missing from {engine} --{target_name} "
                    "(deleting tests requires a deliberate baseline update): "
                    + ", ".join(missing)
                )
            if added:
                errors.append(
                    f"test(s) not in baseline for {engine} --{target_name} "
                    "(update baseline deliberately): " + ", ".join(added)
                )
    if errors:
        raise ParityError("\n".join(errors))
    total = sum(
        len(baseline[(engine, target_name)])
        for engine in ENGINES
        for target_name, _ in TARGETS
    )
    print(f"baseline OK: {total} listings match engine-test-baseline.tsv exactly")


def strip_comments_and_raw_strings(text: str) -> str:
    """Blank comments and raw string literals, preserving normal strings/length."""
    out: list[str] = []
    i = 0
    n = len(text)
    block_depth = 0
    line_comment = False

    def blank(chunk: str) -> str:
        return "".join("\n" if ch == "\n" else " " for ch in chunk)

    while i < n:
        ch = text[i]
        if line_comment:
            if ch == "\n":
                line_comment = False
                out.append("\n")
            else:
                out.append(" ")
            i += 1
            continue
        if block_depth > 0:
            if text.startswith("/*", i):
                block_depth += 1
                out.append("  ")
                i += 2
            elif text.startswith("*/", i):
                block_depth -= 1
                out.append("  ")
                i += 2
            else:
                out.append("\n" if ch == "\n" else " ")
                i += 1
            continue
        if text.startswith("//", i):
            line_comment = True
            out.append("  ")
            i += 2
            continue
        if text.startswith("/*", i):
            block_depth = 1
            out.append("  ")
            i += 2
            continue
        raw_prefix = None
        raw_hashes = 0
        if text.startswith("br", i) or text.startswith("cr", i):
            j = i + 2
            hashes = 0
            while j < n and text[j] == "#":
                hashes += 1
                j += 1
            if j < n and text[j] == '"':
                raw_prefix = j + 1
                raw_hashes = hashes
                prefix_len = j + 1 - i
        elif ch == "r":
            j = i + 1
            hashes = 0
            while j < n and text[j] == "#":
                hashes += 1
                j += 1
            if j < n and text[j] == '"':
                raw_prefix = j + 1
                raw_hashes = hashes
                prefix_len = j + 1 - i
        if raw_prefix is not None:
            end_marker = '"' + "#" * raw_hashes
            end_idx = text.find(end_marker, raw_prefix)
            if end_idx == -1:
                consumed_end = n
            else:
                consumed_end = end_idx + len(end_marker)
            out.append(" " * prefix_len)
            out.append(blank(text[raw_prefix:consumed_end]))
            i = consumed_end
            continue
        if ch == '"':
            out.append('"')
            i += 1
            escaped = False
            while i < n:
                c = text[i]
                out.append(c)
                if escaped:
                    escaped = False
                elif c == "\\":
                    escaped = True
                elif c == '"':
                    i += 1
                    break
                i += 1
            continue
        if ch == "'":
            if i + 3 < n and text[i + 1] == "\\" and text[i + 3] == "'":
                out.append(text[i : i + 4])
                i += 4
                continue
            if i + 2 < n and text[i + 2] == "'":
                out.append(text[i : i + 3])
                i += 3
                continue
        out.append(ch)
        i += 1
    result = "".join(out)
    if len(result) != len(text):
        raise AssertionError("stripper changed text length")
    return result


def strip_comments_and_all_strings(text: str) -> str:
    """Blank comments and all string/char literals, preserving length/newlines."""
    out: list[str] = []
    i = 0
    n = len(text)
    block_depth = 0
    line_comment = False

    def blank_char(ch: str) -> str:
        return "\n" if ch == "\n" else " "

    while i < n:
        ch = text[i]
        if line_comment:
            if ch == "\n":
                line_comment = False
                out.append("\n")
            else:
                out.append(" ")
            i += 1
            continue
        if block_depth > 0:
            if text.startswith("/*", i):
                block_depth += 1
                out.append("  ")
                i += 2
            elif text.startswith("*/", i):
                block_depth -= 1
                out.append("  ")
                i += 2
            else:
                out.append(blank_char(ch))
                i += 1
            continue
        if text.startswith("//", i):
            line_comment = True
            out.append("  ")
            i += 2
            continue
        if text.startswith("/*", i):
            block_depth = 1
            out.append("  ")
            i += 2
            continue
        raw_prefix = None
        raw_hashes = 0
        if text.startswith("br", i) or text.startswith("cr", i):
            j = i + 2
            hashes = 0
            while j < n and text[j] == "#":
                hashes += 1
                j += 1
            if j < n and text[j] == '"':
                raw_prefix = j + 1
                raw_hashes = hashes
        elif ch == "r":
            j = i + 1
            hashes = 0
            while j < n and text[j] == "#":
                hashes += 1
                j += 1
            if j < n and text[j] == '"':
                raw_prefix = j + 1
                raw_hashes = hashes
        if raw_prefix is not None:
            end_marker = '"' + "#" * raw_hashes
            end_idx = text.find(end_marker, raw_prefix)
            consumed_end = n if end_idx == -1 else end_idx + len(end_marker)
            for c in text[i:consumed_end]:
                out.append(blank_char(c))
            i = consumed_end
            continue
        if ch == '"':
            out.append(" ")
            i += 1
            escaped = False
            while i < n:
                c = text[i]
                out.append(blank_char(c))
                if escaped:
                    escaped = False
                elif c == "\\":
                    escaped = True
                elif c == '"':
                    i += 1
                    break
                i += 1
            continue
        if ch == "'":
            if i + 3 < n and text[i + 1] == "\\" and text[i + 3] == "'":
                out.append("    ")
                i += 4
                continue
            if i + 2 < n and text[i + 2] == "'":
                out.append("   ")
                i += 3
                continue
            out.append("'")
            i += 1
            continue
        out.append(ch)
        i += 1
    result = "".join(out)
    if len(result) != len(text):
        raise AssertionError("all-strings stripper changed text length")
    return result


def scan_attributes(code_only: str, attr_view: str) -> list[Attribute]:
    attrs: list[Attribute] = []
    pattern = re.compile(r"#\s*!?\s*\[")
    pos = 0
    while True:
        match = pattern.search(code_only, pos)
        if not match:
            break
        open_idx = match.end() - 1
        depth = 0
        end_idx = None
        for index in range(open_idx, len(code_only)):
            c = code_only[index]
            if c == "[":
                depth += 1
            elif c == "]":
                depth -= 1
                if depth == 0:
                    end_idx = index
                    break
        if end_idx is None:
            raise ParityError("unbalanced attribute bracket in source")
        attrs.append(
            Attribute(
                start=match.start(),
                end=end_idx + 1,
                line=code_only.count("\n", 0, match.start()) + 1,
                content=attr_view[open_idx + 1 : end_idx],
                full_view=attr_view[match.start() : end_idx + 1],
                is_inner="!" in match.group(0),
            )
        )
        pos = end_idx + 1
    return attrs


def normalize_attr(attr_text: str) -> str:
    normalized = re.sub(r"\s+", " ", attr_text.strip())
    normalized = re.sub(r"^#\s*!", "#!", normalized)
    normalized = re.sub(r"^#\s*\[", "#[", normalized)
    normalized = re.sub(r"\(\s+", "(", normalized)
    normalized = re.sub(r"\s+\)", ")", normalized)
    normalized = re.sub(r"\s+,", ",", normalized)
    return normalized


def attribute_engine(attr_text: str) -> str | None:
    normalized = normalize_attr(attr_text)
    if 'not(feature = "engine-postgres")' in normalized:
        return "sqlite"
    if 'feature = "engine-postgres"' in normalized:
        return "postgres"
    if 'feature = "engine-sqlite"' in normalized:
        return "sqlite"
    return None


def is_cfg_attr_engine(attr_text: str) -> bool:
    normalized = normalize_attr(attr_text)
    return normalized.startswith("#[cfg_attr(") and "engine-" in normalized


def is_cfg_engine(attr_text: str) -> bool:
    normalized = normalize_attr(attr_text)
    return (
        normalized.startswith("#[cfg(") or normalized.startswith("#![cfg(")
    ) and "engine-" in normalized


def is_test_attr(attr_text: str) -> bool:
    normalized = normalize_attr(attr_text)
    if normalized.startswith("#[cfg_attr(") and "sqlx::test(" in normalized:
        return True
    return bool(
        re.match(
            r"^#\[(?:test|tokio::test|sqlx::test|rstest)\b",
            normalized,
        )
    )


def iter_source_files() -> list[Path]:
    return sorted(
        [
            *BACKEND_DIR.joinpath("src").rglob("*.rs"),
            *BACKEND_DIR.joinpath("tests").rglob("*.rs"),
        ]
    )


def check_ignore_gate(paths: list[Path]) -> None:
    errors: list[str] = []
    found: dict[str, list[tuple[int, str]]] = {
        rel: [] for rel in ALLOWED_IGNORES
    }
    ignore_word = re.compile(r"(?<![A-Za-z0-9_])ignore(?![A-Za-z0-9_])")
    for path in paths:
        rel = path.relative_to(BACKEND_DIR).as_posix()
        text = path.read_text()
        code_only = strip_comments_and_all_strings(text)
        attr_view = strip_comments_and_raw_strings(text)
        for attr in scan_attributes(code_only, attr_view):
            content = re.sub(r"\s+", " ", attr.content.strip())
            if ignore_word.search(content):
                if rel in ALLOWED_IGNORES:
                    found[rel].append((attr.line, content))
                else:
                    errors.append(
                        f"unexpected ignore attribute at {rel}:{attr.line}: [{content}]"
                    )
    for rel, allowed in ALLOWED_IGNORES.items():
        actual_contents = sorted(content for _, content in found.get(rel, []))
        expected_contents = sorted(allowed)
        if actual_contents != expected_contents:
            errors.append(
                f"ignore allowlist mismatch in {rel}: expected {expected_contents}, "
                f"found {actual_contents}"
            )
    if errors:
        raise ParityError("\n".join(errors))
    print("ignore gate OK: only three pre-existing slow/manual ignores allowed")


def find_item_after(
    code_only: str,
    attrs: list[Attribute],
    attr_index: int,
) -> tuple[int, list[Attribute]]:
    group = [attrs[attr_index]]
    cursor = attrs[attr_index].end
    next_index = attr_index + 1
    while True:
        while cursor < len(code_only) and code_only[cursor].isspace():
            cursor += 1
        if next_index < len(attrs) and attrs[next_index].start == cursor:
            group.append(attrs[next_index])
            cursor = attrs[next_index].end
            next_index += 1
            continue
        return cursor, group


def match_brace(code_only: str, open_index: int) -> int:
    depth = 0
    for index in range(open_index, len(code_only)):
        c = code_only[index]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return index
    raise ParityError("unbalanced brace in test function body")


def is_cfg_contains_test(attr_text: str) -> bool:
    normalized = normalize_attr(attr_text)
    return (
        normalized.startswith("#[cfg(") or normalized.startswith("#![cfg(")
    ) and bool(re.search(r"\btest\b", normalized))


def item_label(code_only: str, item_start: int) -> str:
    text = code_only[item_start:]
    first_line = text.split("\n", 1)[0].strip()
    match = re.match(
        r"^(?:pub(?:\s*\([^)]*\))?\s+)?(?:const\s+)?(?:async\s+)?(?:unsafe\s+)?fn\s+([A-Za-z0-9_]+)\b",
        first_line,
    )
    if match:
        return f"fn {match.group(1)}"
    match = re.match(
        r"^(?:pub(?:\s*\([^)]*\))?\s+)?mod\s+([A-Za-z0-9_]+)\b", first_line
    )
    if match:
        return f"mod {match.group(1)}"
    match = re.match(
        r"^(?:pub(?:\s*\([^)]*\))?\s+)?(struct|enum|union|trait|type|const|static)\s+([A-Za-z0-9_]+)\b",
        first_line,
    )
    if match:
        return f"{match.group(1)} {match.group(2)}"
    if re.match(r"^impl\b", first_line):
        head = first_line.split("{", 1)[0].strip()
        return re.sub(r"\s+", " ", head)
    match = re.match(r"^macro_rules!\s*([A-Za-z0-9_]+)", first_line)
    if match:
        return f"macro_rules {match.group(1)}"
    return first_line[:80]


def item_span_end(code_only: str, item_start: int) -> int:
    open_idx = code_only.find("{", item_start)
    semi_idx = code_only.find(";", item_start)
    if open_idx != -1 and (semi_idx == -1 or open_idx < semi_idx):
        return match_brace(code_only, open_idx) + 1
    if semi_idx != -1:
        return semi_idx + 1
    return len(code_only)


def merge_intervals(intervals: list[tuple[int, int]]) -> list[tuple[int, int]]:
    merged: list[tuple[int, int]] = []
    for start, end in sorted(intervals):
        if merged and start <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], end))
        else:
            merged.append((start, end))
    return merged


def resolve_external_mod_file(rel: str, mod_name: str) -> str | None:
    path = Path(rel)
    parent = path.parent
    stem = path.stem
    base = parent / stem if stem not in {"mod", "lib", "main"} else parent
    for candidate in (base / f"{mod_name}.rs", base / mod_name / "mod.rs"):
        if (BACKEND_DIR / candidate).is_file():
            return candidate.as_posix()
    return None


def compute_test_regions(
    infos: dict[str, dict],
) -> tuple[set[str], dict[str, list[tuple[int, int]]]]:
    full_test_files: set[str] = set()
    for rel in infos:
        if (
            rel.startswith("tests/")
            or rel.startswith("src/architecture_tests/")
            or Path(rel).name in {"tests.rs", "test_support.rs", "sqlite_tests.rs"}
        ):
            full_test_files.add(rel)
    inline_regions: dict[str, list[tuple[int, int]]] = {
        rel: [] for rel in infos
    }
    for rel, info in infos.items():
        if not rel.startswith("src/"):
            continue
        code = info["code"]
        attrs = info["attrs"]
        processed: set[int] = set()
        for attr_index, attr in enumerate(attrs):
            if attr.is_inner:
                if is_cfg_contains_test(attr.full_view):
                    inline_regions[rel].append((0, len(code)))
                continue
            if not is_cfg_contains_test(attr.full_view):
                continue
            item_start, group = find_item_after(code, attrs, attr_index)
            if item_start in processed:
                continue
            processed.add(item_start)
            if not any(is_cfg_contains_test(a.full_view) for a in group):
                continue
            item_text = code[item_start:]
            if re.match(
                r"^\s*(?:pub(?:\s*\([^)]*\))?\s+)?mod\s+[A-Za-z0-9_]+\s*\{",
                item_text,
            ):
                open_idx = code.find("{", item_start)
                close_idx = match_brace(code, open_idx)
                inline_regions[rel].append((open_idx + 1, close_idx))
                continue
            mod_match = re.match(
                r"^\s*(?:pub(?:\s*\([^)]*\))?\s+)?mod\s+([A-Za-z0-9_]+)\s*;",
                item_text,
            )
            if mod_match:
                target = resolve_external_mod_file(rel, mod_match.group(1))
                if target in infos:
                    full_test_files.add(target)
                continue
            inline_regions[rel].append(
                (item_start, item_span_end(code, item_start))
            )
        inline_regions[rel] = merge_intervals(inline_regions[rel])
    return full_test_files, inline_regions


def offset_in_intervals(offset: int, intervals: list[tuple[int, int]]) -> bool:
    return any(start <= offset < end for start, end in intervals)


def find_span_key(
    offset: int,
    spans: list[tuple[int, int, tuple[str, str]]],
) -> tuple[str, str] | None:
    for start, end, key in spans:
        if start <= offset < end:
            return key
    return None


def match_cfg_macro_arg(code_only: str, open_paren: int) -> int:
    depth = 0
    for index in range(open_paren, len(code_only)):
        c = code_only[index]
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return index
    raise ParityError("unbalanced cfg! macro parentheses in source")


def check_cfg_gate(
    paths: list[Path],
    listings: dict[str, dict[str, set[str]]],
) -> None:
    errors: list[str] = []
    entries = load_allowlist()
    allowlisted = {
        "postgres": {e.test_path for e in entries if e.engine == "postgres"},
        "sqlite": {e.test_path for e in entries if e.engine == "sqlite"},
    }
    pg_all = set().union(*listings["postgres"].values())
    sq_all = set().union(*listings["sqlite"].values())
    seen_wrappers: dict[str, int] = {name: 0 for name in SAME_NAME_ENGINE_WRAPPERS}
    seen_body: set[tuple[str, str]] = set()
    seen_helpers: set[tuple[str, str]] = set()
    seen_env: set[tuple[str, str]] = set()

    infos: dict[str, dict] = {}
    for path in paths:
        rel = path.relative_to(BACKEND_DIR).as_posix()
        text = path.read_text()
        code_only = strip_comments_and_all_strings(text)
        attr_view = strip_comments_and_raw_strings(text)
        attrs = scan_attributes(code_only, attr_view)
        infos[rel] = {
            "code": code_only,
            "view": attr_view,
            "attrs": attrs,
        }

    full_test_files, inline_regions = compute_test_regions(infos)

    # Global canonical-cfg_attr check and allowed spans collection.
    allowed_body_spans: dict[str, list[tuple[int, int, tuple[str, str]]]] = {}
    allowed_helper_spans: dict[str, list[tuple[int, int, tuple[str, str]]]] = {}
    for rel, info in infos.items():
        code = info["code"]
        attrs = info["attrs"]
        for attr in attrs:
            if is_cfg_attr_engine(attr.full_view):
                normalized = normalize_attr(attr.full_view)
                if normalized not in CANONICAL_TEST_CFG_ATTRS:
                    errors.append(
                        f"non-canonical engine cfg_attr at {rel}:{attr.line}: {normalized}"
                    )

        processed_bodies: set[int] = set()
        for attr_index, attr in enumerate(attrs):
            if attr.is_inner or not is_test_attr(attr.full_view):
                continue
            item_start, _group = find_item_after(code, attrs, attr_index)
            if item_start in processed_bodies:
                continue
            processed_bodies.add(item_start)
            fn_match = re.match(
                r"^\s*(?:pub(?:\s*\([^)]*\))?\s+)?(?:const\s+)?(?:async\s+)?(?:unsafe\s+)?fn\s+([A-Za-z0-9_]+)\b",
                code[item_start:],
            )
            if not fn_match:
                continue
            fn_name = fn_match.group(1)
            key = (rel, fn_name)
            if key in ALLOWED_CFG_BODY_TESTS:
                open_idx = code.find("{", item_start)
                if open_idx != -1:
                    close_idx = match_brace(code, open_idx)
                    allowed_body_spans.setdefault(rel, []).append(
                        (open_idx, close_idx + 1, key)
                    )

        processed_helpers: set[int] = set()
        for attr_index in range(len(attrs)):
            attr = attrs[attr_index]
            if attr.is_inner:
                continue
            item_start, _group = find_item_after(code, attrs, attr_index)
            if item_start in processed_helpers:
                continue
            processed_helpers.add(item_start)
            label = item_label(code, item_start)
            key = (rel, label)
            if key in ALLOWED_TEST_HELPERS:
                end = item_span_end(code, item_start)
                allowed_helper_spans.setdefault(rel, []).append(
                    (item_start, end, key)
                )

    cfg_macro_re = re.compile(r"\bcfg\s*!\s*\(")
    env_lookup_re = re.compile(
        r"\boption_env\s*!|(?:\bstd\s*::\s*)?\benv\s*::\s*var(?:_os)?\b"
    )

    for rel, info in infos.items():
        code = info["code"]
        attr_view = info["view"]
        attrs = info["attrs"]
        regions = (
            [(0, len(code))]
            if rel in full_test_files
            else inline_regions.get(rel, [])
        )
        if not regions:
            continue
        body_spans = allowed_body_spans.get(rel, [])
        helper_spans = allowed_helper_spans.get(rel, [])

        for attr in attrs:
            if not offset_in_intervals(attr.start, regions):
                continue
            if is_cfg_attr_engine(attr.full_view):
                normalized = normalize_attr(attr.full_view)
                if normalized in CANONICAL_TEST_CFG_ATTRS:
                    continue
                continue
            if not is_cfg_engine(attr.full_view):
                continue
            engine = attribute_engine(attr.full_view)
            body_key = find_span_key(attr.start, body_spans)
            if body_key is not None:
                seen_body.add(body_key)
                continue
            helper_span_key = find_span_key(attr.start, helper_spans)
            if helper_span_key is not None:
                seen_helpers.add(helper_span_key)
                continue
            if attr.is_inner:
                if rel in ALLOWED_ENGINE_TEST_INNER_FILES and engine == "sqlite":
                    continue
                errors.append(
                    f"engine cfg on file/test module not allowlisted at {rel}:{attr.line}: "
                    f"{normalize_attr(attr.full_view)}"
                )
                continue
            item_start, group = find_item_after(code, attrs, attrs.index(attr))
            item_text = code[item_start:]
            mod_match = re.match(
                r"^\s*(?:pub(?:\s*\([^)]*\))?\s+)?mod\s+([A-Za-z0-9_]+)\b",
                item_text,
            )
            if mod_match:
                mod_name = mod_match.group(1)
                if (rel, mod_name) in ALLOWED_ENGINE_TEST_MODULES:
                    continue
                errors.append(
                    f"engine cfg on test module not allowlisted at {rel}:{attr.line}: "
                    f"mod {mod_name}"
                )
                continue
            fn_match = re.match(
                r"^\s*(?:pub(?:\s*\([^)]*\))?\s+)?(?:const\s+)?(?:async\s+)?(?:unsafe\s+)?fn\s+([A-Za-z0-9_]+)\b",
                item_text,
            )
            if fn_match and any(is_test_attr(member.full_view) for member in group):
                fn_name = fn_match.group(1)
                if rel.startswith("tests/suites/") and rel.endswith(".rs"):
                    stem = Path(rel).stem
                    test_path = f"suites::{stem}::{fn_name}"
                elif rel == "tests/journal_error_http.rs":
                    test_path = fn_name
                else:
                    test_path = f"<src>::{rel}::{fn_name}"
                if engine in allowlisted and test_path in allowlisted[engine]:
                    continue
                if test_path in SAME_NAME_ENGINE_WRAPPERS and (
                    rel == "tests/suites/http_concurrency.rs"
                ):
                    seen_wrappers[test_path] += 1
                    continue
                errors.append(
                    f"engine cfg on test item not allowlisted at {rel}:{attr.line}: "
                    f"{test_path} ({engine})"
                )
                continue
            label = item_label(code, item_start)
            helper_key = (rel, label)
            if helper_key in ALLOWED_TEST_HELPERS:
                seen_helpers.add(helper_key)
                continue
            errors.append(
                f"engine cfg in test code not allowlisted at {rel}:{attr.line}: "
                f"{label} ({engine})"
            )

        # cfg!(...) macro invocations in test code mentioning an engine.
        for macro_match in cfg_macro_re.finditer(code):
            offset = macro_match.start()
            if not offset_in_intervals(offset, regions):
                continue
            open_paren = code.find("(", macro_match.end() - 1)
            close_paren = match_cfg_macro_arg(code, open_paren)
            argument = attr_view[open_paren + 1 : close_paren]
            if "engine-" not in argument:
                continue
            line = code.count("\n", 0, offset) + 1
            body_key = find_span_key(offset, body_spans)
            if body_key is not None:
                seen_body.add(body_key)
                continue
            helper_span_key = find_span_key(offset, helper_spans)
            if helper_span_key is not None:
                seen_helpers.add(helper_span_key)
                continue
            snippet = re.sub(r"\s+", " ", attr_view[offset : close_paren + 1])
            errors.append(
                f"engine cfg! in test code not allowlisted at {rel}:{line}: {snippet}"
            )

        # Environment-based runtime skips/lookups in test code.
        for env_match in env_lookup_re.finditer(code):
            offset = env_match.start()
            if not offset_in_intervals(offset, regions):
                continue
            lookup = re.sub(r"\s+", "", env_match.group(0))
            key = (rel, lookup)
            if key in ALLOWED_ENV_LOOKUPS:
                seen_env.add(key)
                continue
            line = code.count("\n", 0, offset) + 1
            errors.append(
                f"environment lookup in test code not allowlisted at {rel}:{line}: "
                f"{env_match.group(0)}"
            )

    for test_path, count in seen_wrappers.items():
        if test_path not in pg_all or test_path not in sq_all:
            errors.append(
                f"same-name engine wrapper missing from an engine test list: {test_path}"
            )
        if count != 2:
            errors.append(
                f"same-name engine wrapper {test_path} expected 2 cfg-gated wrappers, found {count}"
            )
    for key in ALLOWED_CFG_BODY_TESTS:
        if key not in seen_body:
            errors.append(
                f"stale cfg-body allowlist entry with no matching test body cfg: {key}"
            )
    for key in ALLOWED_TEST_HELPERS:
        if key not in seen_helpers:
            errors.append(
                f"stale helper allowlist entry with no matching cfg usage: {key}"
            )
    for key in ALLOWED_ENV_LOOKUPS:
        if key not in seen_env:
            errors.append(
                f"stale env-lookup allowlist entry with no matching usage: {key}"
            )
    if errors:
        raise ParityError("\n".join(errors))
    print(
        "cfg/env gate OK: "
        f"{len(ALLOWED_ENGINE_TEST_MODULES)} allowed test modules, "
        f"{len(ALLOWED_ENGINE_TEST_INNER_FILES)} allowed inner file, "
        f"{len(SAME_NAME_ENGINE_WRAPPERS)} same-name wrappers, "
        f"{len(ALLOWED_CFG_BODY_TESTS)} allowed per-engine-introspection test bodies, "
        f"{len(ALLOWED_TEST_HELPERS)} allowed helpers, "
        f"{len(ALLOWED_ENV_LOOKUPS)} allowed env lookups"
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--write-baseline",
        action="store_true",
        help="regenerate engine-test-baseline.tsv from current test listings",
    )
    args = parser.parse_args()
    try:
        entries = load_allowlist()
        listings = check_list_parity(entries)
    except ParityError as error:
        print(f"engine test parity failed:\n{error}", file=sys.stderr)
        return 1

    errors: list[str] = []
    checks = []
    if args.write_baseline:
        write_baseline(listings)
        print(f"wrote baseline: {BASELINE_PATH}")
    else:
        checks.append(
            ("baseline", lambda: check_baseline(listings, load_baseline()))
        )
    checks.append(("ignored lists", check_ignored_lists))
    paths = iter_source_files()
    checks.append(("ignore attributes", lambda: check_ignore_gate(paths)))
    checks.append(("cfg gate", lambda: check_cfg_gate(paths, listings)))
    for _name, check in checks:
        try:
            check()
        except ParityError as error:
            errors.append(str(error))
    if errors:
        print("engine test parity failed:\n" + "\n".join(errors), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
