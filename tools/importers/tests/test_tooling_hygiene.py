"""Static hygiene checks for Python importer and harness tooling."""

from __future__ import annotations

import ast
import re
import unittest
from pathlib import Path

IMPORTERS_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = IMPORTERS_DIR.parents[1]

EXCLUDED_PARTS = {".venv", "data", "__pycache__", ".ruff_cache", ".git"}
ALLOWLIST = {
    "tests/test_pg_oracle_parity.py": (
        "Read-only PostgreSQL validation oracle/parity test; guarded URLs and "
        "explicit read-only sessions."
    ),
    "personal-data/src/calco_db.py": (
        "Shared PostgreSQL-compatibility helper module; the single place for "
        "DB id/timestamp/float/text conversions."
    ),
}
EXPECTED_ALLOWLIST_KEYS = frozenset(
    {
        "tests/test_pg_oracle_parity.py",
        "personal-data/src/calco_db.py",
    },
)
INLINE_SCAN_SKIP = {"personal-data/src/calco_db.py"}
SQLITE_SCAN_SKIP = {
    "personal-data/src/calco_db.py",
    "tests/test_pg_oracle_parity.py",
    "tests/test_tooling_hygiene.py",
}
FORBIDDEN_PG_TOKENS = tuple(
    prefix + suffix
    for prefix, suffix in (
        ("p", "sql"),
        ("psyc", "opg"),
        ("post", "gres://"),
        ("postgresql", "://"),
        ("::te", "xt"),
        ("::in", "t"),
        ("::big", "int"),
        ("::uu", "id"),
        ("::js", "on"),
        ("::num", "eric"),
        ("::timestam", "ptz"),
        ("string_", "agg"),
        ("json_", "agg"),
        ("json_build_", "object"),
        ("similari", "ty("),
        ("IL", "IKE"),
        ("ANY(", "ARRAY"),
        ("CREATE DATA", "BASE"),
        ("DROP DATA", "BASE"),
        ("information_", "schema"),
        ("CALCO_TEST_PG_", "URL"),
        ("uuid_", "send"),
        ("extract(ep", "och"),
    )
)
SQLITE_MATCHING_PATTERNS = (
    r"(?i)\b(?:i?like|glob)\b",
    r"(?i)\b(?:lower|upper)\s*\(",
    r"(?i)\bcollate\s+nocase\b",
    r"(?i)\bnocase\b",
)
INLINE_LITERAL_PATTERN = r"(?i)\bX'[0-9A-Fa-f]*'"


def _imported_python_files() -> list[Path]:
    files = []
    for path in sorted(IMPORTERS_DIR.rglob("*.py")):
        if any(part in EXCLUDED_PARTS for part in path.parts):
            continue
        files.append(path)
    return files


def _relative(path: Path) -> str:
    return path.relative_to(IMPORTERS_DIR).as_posix()


def _docstring_constant_ids(tree: ast.AST) -> set[int]:
    ids: set[int] = set()
    for node in ast.walk(tree):
        if isinstance(
            node,
            (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef),
        ):
            body = node.body
            if (
                body
                and isinstance(body[0], ast.Expr)
                and isinstance(body[0].value, ast.Constant)
                and isinstance(body[0].value.value, str)
            ):
                ids.add(id(body[0].value))
    return ids


def _frozen_header_constant_ids(tree: ast.AST, relative_path: str) -> set[int]:
    if relative_path != "tests/harness.py":
        return set()
    ids: set[int] = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Assign):
            for target in node.targets:
                if isinstance(target, ast.Name) and target.id == "_SNAPSHOT_QUERIES":
                    for child in ast.walk(node.value):
                        if isinstance(child, ast.Constant):
                            ids.add(id(child))
    return ids


def _contains_forbidden_pg_token(text: str) -> str | None:
    lowered = text.lower()
    ilike_pattern = (
        r"(?<![A-Za-z0-9_])" + "il" + "ike" + r"(?![A-Za-z0-9_])"
    )
    for forbidden in FORBIDDEN_PG_TOKENS:
        if forbidden.lower() == "il" + "ike":
            if re.search(ilike_pattern, text, re.IGNORECASE):
                return forbidden
            continue
        if forbidden.lower() in lowered:
            return forbidden
    return None


def _identifier_texts(tree: ast.AST) -> list[tuple[int, str]]:
    values: list[tuple[int, str]] = []
    for node in ast.walk(tree):
        line = getattr(node, "lineno", 0)
        if isinstance(node, ast.Name):
            values.append((line, node.id))
        elif isinstance(node, ast.Attribute):
            values.append((line, node.attr))
        elif isinstance(node, ast.alias):
            values.append((line, node.name))
            if node.asname:
                values.append((line, node.asname))
        elif isinstance(node, ast.arg):
            values.append((line, node.arg))
        elif isinstance(node, ast.keyword) and node.arg:
            values.append((line, node.arg))
        elif isinstance(
            node,
            (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef),
        ):
            values.append((line, node.name))
        elif isinstance(node, ast.ImportFrom) and node.module:
            values.append((line, node.module))
        elif isinstance(node, (ast.Global, ast.Nonlocal)):
            for name in node.names:
                values.append((line, name))
        elif isinstance(node, ast.ExceptHandler) and node.name:
            values.append((line, node.name))
    return values


def _scan_pg_tokens(
    relative_path: str,
    source: str,
    *,
    allowlist: dict[str, str] = ALLOWLIST,
) -> list[str]:
    violations: list[str] = []
    if relative_path in allowlist:
        return violations
    tree = ast.parse(source)
    docstrings = _docstring_constant_ids(tree)
    frozen_headers = _frozen_header_constant_ids(tree, relative_path)
    for line, identifier in _identifier_texts(tree):
        match = _contains_forbidden_pg_token(identifier)
        if match is not None:
            violations.append(
                f"{relative_path}:{line}: forbidden token {match!r} in "
                f"identifier {identifier!r}",
            )
    for node in ast.walk(tree):
        if not isinstance(node, ast.Constant):
            continue
        if id(node) in docstrings or id(node) in frozen_headers:
            continue
        if not isinstance(node.value, str):
            continue
        match = _contains_forbidden_pg_token(node.value)
        if match is not None:
            violations.append(
                f"{relative_path}:{node.lineno}: forbidden token {match!r} "
                f"in string constant {node.value!r}",
            )
    return violations


def _collect_import_aliases(
    tree: ast.AST,
) -> tuple[dict[str, str], dict[str, str]]:
    modules: dict[str, str] = {}
    symbols: dict[str, str] = {}
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                if alias.asname:
                    modules[alias.asname] = alias.name
                else:
                    first = alias.name.split(".", 1)[0]
                    modules[first] = first
        elif isinstance(node, ast.ImportFrom) and node.module:
            for alias in node.names:
                local = alias.asname or alias.name
                symbols[local] = f"{node.module}.{alias.name}"
    return modules, symbols


def _resolve_call_target(
    node: ast.expr,
    modules: dict[str, str],
    symbols: dict[str, str],
) -> str | None:
    if isinstance(node, ast.Name):
        if node.id in symbols:
            return symbols[node.id]
        if node.id in modules:
            return modules[node.id]
        return node.id
    if isinstance(node, ast.Attribute):
        base = _resolve_call_target(node.value, modules, symbols)
        if base is None:
            return None
        return f"{base}.{node.attr}"
    return None


def _scan_inline_conversions(
    relative_path: str,
    source: str,
    *,
    skip: set[str] = INLINE_SCAN_SKIP,
) -> list[str]:
    if relative_path in skip:
        return []
    tree = ast.parse(source)
    docstrings = _docstring_constant_ids(tree)
    modules, symbols = _collect_import_aliases(tree)
    violations: list[str] = []
    for node in ast.walk(tree):
        if not isinstance(node, ast.Call):
            continue
        line = getattr(node, "lineno", 0)
        target = _resolve_call_target(node.func, modules, symbols)
        if isinstance(node.func, ast.Attribute):
            attribute = node.func.attr
            if attribute == "hex":
                violations.append(
                    f"{relative_path}:{line}: inline .hex() conversion call",
                )
            elif attribute == "timestamp":
                violations.append(
                    f"{relative_path}:{line}: inline .timestamp() conversion call",
                )
            elif attribute == "fromtimestamp":
                violations.append(
                    f"{relative_path}:{line}: inline fromtimestamp() conversion call",
                )
            elif attribute == "fromisoformat":
                violations.append(
                    f"{relative_path}:{line}: inline fromisoformat() conversion call",
                )
        if target in {"uuid.UUID", "bytes.fromhex"}:
            violations.append(
                f"{relative_path}:{line}: inline {target}() conversion call",
            )
        elif target == "uuid.uuid4":
            if relative_path != "personal-data/create_foods.py":
                violations.append(
                    f"{relative_path}:{line}: uuid.uuid4() allowed only in "
                    "personal-data/create_foods.py",
                )
        elif target is not None and (
            target == "fromtimestamp"
            or target.endswith(".fromtimestamp")
            or target == "fromisoformat"
            or target.endswith(".fromisoformat")
        ):
            violations.append(
                f"{relative_path}:{line}: inline {target}() conversion call",
            )
    for node in ast.walk(tree):
        if not isinstance(node, ast.Constant):
            continue
        if id(node) in docstrings or not isinstance(node.value, str):
            continue
        if re.search(INLINE_LITERAL_PATTERN, node.value):
            violations.append(
                f"{relative_path}:{node.lineno}: inline X'...' literal",
            )
    return violations


def _scan_sqlite_matching(
    relative_path: str,
    source: str,
    *,
    skip: set[str] = SQLITE_SCAN_SKIP,
) -> list[str]:
    if relative_path in skip:
        return []
    tree = ast.parse(source)
    docstrings = _docstring_constant_ids(tree)
    violations: list[str] = []
    for node in ast.walk(tree):
        if not isinstance(node, ast.Constant):
            continue
        if id(node) in docstrings or not isinstance(node.value, str):
            continue
        for pattern in SQLITE_MATCHING_PATTERNS:
            if re.search(pattern, node.value):
                violations.append(
                    f"{relative_path}:{node.lineno}: SQLite matching token in "
                    f"{node.value!r}",
                )
                break
    return violations


class ToolingHygieneTests(unittest.TestCase):
    def test_allowlist_is_exact_and_documented(self) -> None:
        assert set(ALLOWLIST) == EXPECTED_ALLOWLIST_KEYS
        for relative_path, reason in ALLOWLIST.items():
            assert reason.strip(), relative_path
            assert (IMPORTERS_DIR / relative_path).is_file(), relative_path

    def test_no_postgres_tokens_in_importer_or_harness_code(self) -> None:
        violations: list[str] = []
        for path in _imported_python_files():
            relative_path = _relative(path)
            violations.extend(
                _scan_pg_tokens(relative_path, path.read_text(encoding="utf-8")),
            )
        assert violations == [], "\n".join(violations)

    def test_adjacent_string_literals_are_folded_before_scanning(self) -> None:
        source = (
            'QUERY = "SELECT simi"'
            + ' "larity(a)"\n'
        )
        violations = _scan_pg_tokens("fake.py", source)
        assert any("forbidden token" in violation for violation in violations)

    def test_harness_frozen_snapshot_headers_are_not_a_loophole(self) -> None:
        harness_path = IMPORTERS_DIR / "tests" / "harness.py"
        source = harness_path.read_text(encoding="utf-8")
        tree = ast.parse(source)
        snapshot_nodes = [
            node
            for node in ast.walk(tree)
            if isinstance(node, ast.Assign)
            and any(
                isinstance(target, ast.Name) and target.id == "_SNAPSHOT_QUERIES"
                for target in node.targets
            )
        ]
        assert len(snapshot_nodes) == 1
        value = snapshot_nodes[0].value
        assert isinstance(value, ast.Tuple)
        assert len(value.elts) == 5
        assert all(isinstance(element, ast.Constant) for element in value.elts)
        violations = _scan_pg_tokens(
            "tests/harness.py",
            source + '\n_EXTRA = "SELECT 1::te' + 'xt FROM p' + 'sql"\n',
        )
        assert any("forbidden token" in violation for violation in violations)

    def test_no_inline_conversions_outside_calco_db(self) -> None:
        violations: list[str] = []
        for path in _imported_python_files():
            relative_path = _relative(path)
            violations.extend(
                _scan_inline_conversions(
                    relative_path,
                    path.read_text(encoding="utf-8"),
                ),
            )
        assert violations == [], "\n".join(violations)

    def test_inline_conversion_ast_mutations(self) -> None:
        cases = (
            "import uuid\nuuid.UUID(value)\n",
            "import uuid as u\nu.UUID(value)\n",
            "from uuid import UUID\nUUID(value)\n",
            "from uuid import UUID as U\nU(value)\n",
            "from bytes import fromhex as fh\nfh(data)\n",
            "bytes.fromhex(data)\n",
            "value.hex()\n",
            "value.timestamp()\n",
            "import datetime as dt\ndt.datetime.fromtimestamp(0)\n",
            "from datetime import datetime as D\nD.fromtimestamp(0)\n",
            "from datetime import fromisoformat\nfromisoformat(value)\n",
            "value.fromisoformat()\n",
            'SELECT = "'
            + chr(88)
            + chr(39)
            + "0123"
            + chr(39)
            + '"\n',
        )
        for source in cases:
            assert _scan_inline_conversions("fake.py", source), source
        assert _scan_inline_conversions(
            "personal-data/create_foods.py",
            "import uuid\nvalue = uuid.uuid4()\n",
        ) == []
        assert _scan_inline_conversions(
            "personal-data/create_foods.py",
            "import uuid\nuuid.UUID(value)\n",
        ), "UUID conversion is still forbidden in create_foods.py"
        assert _scan_inline_conversions(
            "personal-data/src/calco_db.py",
            "import uuid\nvalue = uuid.UUID(\"00000000-0000-0000-0000-000000000000\")\n",
        ) == []

    def test_allowlist_cannot_hide_a_forbidden_token(self) -> None:
        fake_path = "fake_module.py"
        source = (
            'QUERY = "SELECT simi' + 'larity(a) FROM p' + 'sql"\n'
        )
        assert _scan_pg_tokens(fake_path, source), "scanner must detect forbidden tokens"
        assert _scan_pg_tokens(
            fake_path,
            source,
            allowlist={fake_path: "test-only"},
        ) == []
        assert set(ALLOWLIST) == EXPECTED_ALLOWLIST_KEYS

    def test_no_sqlite_like_lower_matching(self) -> None:
        violations: list[str] = []
        for path in _imported_python_files():
            relative_path = _relative(path)
            violations.extend(
                _scan_sqlite_matching(
                    relative_path,
                    path.read_text(encoding="utf-8"),
                ),
            )
        assert violations == [], "\n".join(violations)
        mutations = (
            'QUERY = "SELECT lower(name) FROM products"\n',
            'QUERY = "SELECT name FROM products WHERE name LIKE ?"\n',
            'QUERY = "SELECT name FROM products WHERE name COLLATE NOCASE = ?"\n',
            'QUERY = "SELECT name FROM products ORDER BY name COLLATE nocase"\n',
            'QUERY = "SELECT name FROM products WHERE name GLOB ?"\n',
        )
        for source in mutations:
            found = _scan_sqlite_matching(
                "personal-data/src/steps/generate_food_match_review.py",
                source,
            )
            assert found, source

    def test_harness_uses_sqlite_migrations_and_feature_build(self) -> None:
        source = (
            IMPORTERS_DIR / "tests" / "harness.py"
        ).read_text(encoding="utf-8")
        assert (
            'SQLITE_MIGRATIONS_DIR = REPO_ROOT / "backend" / "migrations" / "sqlite"'
            in source
        )
        assert '"--no-default-features"' in source
        assert '"engine-sqlite"' in source
        assert '"sqlite://{self.path}"' in source
        assert ("CALCO_TEST_PG_" + "URL") not in source

    def test_oracle_skip_requires_explicit_environment_flag(self) -> None:
        source = (
            IMPORTERS_DIR / "tests" / "test_pg_oracle_parity.py"
        ).read_text(encoding="utf-8")
        assert (
            'SKIP_LIVE_ORACLE = os.environ.get("CALCO_SKIP_VALIDATION_ORACLE") == "1"'
            in source
        )
        assert "@unittest.skipIf(" in source
        assert "SKIP_LIVE_ORACLE" in source.split("@unittest.skipIf(", 1)[1]
        assert "skipTest(" not in source
        assert "unittest.SkipTest" not in source

    def test_postgres_era_tooling_removed(self) -> None:
        removed = (
            REPO_ROOT / "tools" / ("verify_" + "float8_migration.py"),
            REPO_ROOT
            / "tools"
            / "tests"
            / ("test_" + "verify_" + "float8_migration.py"),
        )
        for path in removed:
            assert not path.exists(), path
        justfile = (REPO_ROOT / "justfile").read_text(encoding="utf-8")
        assert ("test-" + "verify-tools") not in justfile
        assert ("verify_" + "float8") not in justfile
        assert (REPO_ROOT / "tools" / "sqlite_switch").is_dir()


if __name__ == "__main__":
    unittest.main(verbosity=2)
