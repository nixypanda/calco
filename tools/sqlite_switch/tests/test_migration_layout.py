from __future__ import annotations

import hashlib
import re
import subprocess
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
MIGRATIONS_DIR = REPO_ROOT / "backend" / "migrations"
POSTGRES_DIR = MIGRATIONS_DIR / "postgres"
SQLITE_DIR = MIGRATIONS_DIR / "sqlite"

EXPECTED_SHA256 = {
    "20260531000000_initial_schema.sql": "4795ff0b3a077789a173084e590f37dc573a92927d59e8b1f112a45b78f3823f",
    "20260531010000_product_categories_array.sql": "c1886e01d2a08b4c79c7c9d0d6a7d1743e56b3e6fb2e32ae4b757d7de1d072a2",
    "20260531020000_search_trigram_indexes.sql": "0630af86d227a9d5ea65eb54b787331fa303e15c0c0c74c38c89d11c44e57f12",
    "20260601000000_single_admin_unique_index.sql": "cd601865320efff3b66852134784a08346290d0d085ed42b0b0efb7dde7df44f",
    "20260605000000_food_log_item_display_snapshot.sql": "030b322287385cd663c481fa37d0a92c9d8aa1ee294fc6886751d53c76f56db0",
    "20260605010000_food_log_date_timezone.sql": "c0c7157d6240953e006bf206fadf9fbf681301ffd965e2d55fdac4b38ed85a5e",
    "20260616000000_goal_target_versions.sql": "def1b0a83e1a4528e863a11b04580c1b00f980beec7968b84e18edb8eb964e62",
    "20260628000000_round_custom_food_nutrients.sql": "4d03bc6aa5a22f9a4f4a369897355dab4bece3d8e87e874a166915366c2718b0",
    "20260711000000_diary_preferences.sql": "30d8b89235ddabc0cb00ca79457a5bb8935f58edf7903ff766772291e60503b5",
    "20260729000000_constrain_food_log_nutrient_amount.sql": "1ddede5b370df5e0b79a5f298eb4f860d9be71be6b93047eed9ea28205a45ae4",
    "20260814000000_add_added_sugar_nutrient.sql": "a4304a07e9c31623180db4bf6088d3300928e0c1b24a0cfad01138f0913274c7",
    "20260816000000_nutrition_defense_in_depth_constraints.sql": "61dec3bb3258f65619799db9f00659bbe21d28b35d25a934453336200641cd38",
    "20260816010000_global_shared_catalog.sql": "43fd96c2ae3eb41dc5bacc2039d1f2bcd691953038eac102faf4f271d38a9047",
    "20260905000000_reorganize_product_portions.sql": "41bb004eb84e71ecfe4dcd441873ae9883b0727a5cef87fee844fd9dce8111a0",
    "20260906000000_simplify_product_servings.sql": "1ba2fad7c47f867810fb56a4c8033a9b6d3fb43507a00c2514dc9fcdd6c46ea0",
    "20260911000000_remove_identity_last_login.sql": "04a578023730cc013cd8de2c85c5732daf6b78c54942d0c4451700b03a5c2975",
    "20260911010000_add_session_security_stamps.sql": "e4a1a079482b8911a9809ebd948c3e5525e0d6089c54053a26a3db7aa11e877b",
    "20260912000000_persist_import_commit_results.sql": "0e7b6f47ff3407017aea1048422e12fc24fb56b4afeb425ff60a0dc40b381250",
    "20260913000000_constrain_product_origin.sql": "8fc46aeffcc0733df690bc16af0068b0ebf185eb4cf209c1743acd6e646c1db8",
    "20260914000000_allow_ad_hoc_food_logs.sql": "db4dbdd4bcc3b0e02ce2ce8c26d5af43a632af1455a016b71ce70848db6d8cb6",
    "20261026000000_api_keys.sql": "7983484766bcd6ae9c3da1f7dd566aca52947f6339d84686bb7cfaa8d65fbb12",
    "20261115000001_food_log_idempotency.sql": "38853e579c3cc3352f17f5e5eccc8601298a905860ad9bd95e419b50bb7508aa",
    "20261215000000_numeric_to_double_precision.sql": "acbaeca69e52b2380f0fb8366d0b344cd556b3eb2f3cf5a0246bf1b6e4303cb9",
    "20261216000000_array_child_tables.sql": "823b9eeee64e683c2a017fe6d3e70ebb814836e110f9417d0db9180770424354",
    "20261217000000_drop_legacy_array_columns.sql": "789e516648d6978e8272d9d1f1d0500d9bf5ee40d55849630033a2ca73b4db5d",
}

# These Phase 3 engine-only tests do not touch tables and remain bare until
# Phase 4 wires migrations per engine (cfg_attr or wrapper macro).
BARE_SQLX_TEST_ALLOWLIST: dict[tuple[str, str], str] = {
    (
        "backend/src/db/mod.rs",
        "postgres_round_trip_is_exact_after_truncation",
    ): "Phase 3 engine-only test; no tables touched; Phase 4 wires migrations",
    (
        "backend/src/db/mod.rs",
        "sea_query_path_truncates_sub_microsecond_input",
    ): "Phase 3 engine-only test; no tables touched; Phase 4 wires migrations",
}

# The Phase 2 acceptance spec quotes the stale patterns it asks the test to
# detect, so it is not itself a production reference to scan.
REFERENCE_SCAN_SKIP_FILES = {
    "docs/sqlite-switch-phase2-test-plan.md",
}

TEXT_SUFFIXES = {".rs", ".py", ".nix", ".md", ".sql", ".toml", ".json", ".txt", ""}
SKIP_DIRS = {
    ".git",
    "target",
    "node_modules",
    ".venv",
    "__pycache__",
    ".pytest_cache",
    "data",
    ".playwright-mcp",
    "frontend-web",
    "frontend-ios",
}
SCAN_TARGETS = [
    REPO_ROOT / "backend",
    REPO_ROOT / "docs",
    REPO_ROOT / "nix",
    REPO_ROOT / "tools",
    REPO_ROOT / "justfile",
    REPO_ROOT / "AGENTS.md",
]


def _iter_reference_files():
    for target in SCAN_TARGETS:
        if target.is_file():
            yield target
            continue
        for path in target.rglob("*"):
            if not path.is_file():
                continue
            if any(part in SKIP_DIRS for part in path.parts):
                continue
            if path == Path(__file__).resolve():
                continue
            if str(path.relative_to(REPO_ROOT)).replace("\\", "/") in REFERENCE_SCAN_SKIP_FILES:
                continue
            if path.suffix not in TEXT_SUFFIXES and path.name != "justfile":
                continue
            yield path


def test_moved_files_byte_identical():
    top_level_sql = list(MIGRATIONS_DIR.glob("*.sql"))
    assert top_level_sql == [], f"duplicate .sql left at migrations root: {top_level_sql}"

    actual_names = sorted(path.name for path in POSTGRES_DIR.glob("*.sql"))
    assert actual_names == sorted(EXPECTED_SHA256)

    for name, expected_hash in EXPECTED_SHA256.items():
        content = (POSTGRES_DIR / name).read_bytes()
        actual_hash = hashlib.sha256(content).hexdigest()
        assert actual_hash == expected_hash, f"{name} content changed during move"
        # Prefer git history while HEAD still has the pre-move path; fall back
        # to the pinned SHA-256 list once the move is committed.
        git_show = subprocess.run(
            ["git", "show", f"HEAD:backend/migrations/{name}"],
            cwd=REPO_ROOT,
            capture_output=True,
        )
        if git_show.returncode == 0:
            assert content == git_show.stdout, (
                f"{name} differs from HEAD:backend/migrations/{name}"
            )

    sqlite_files = sorted(path.name for path in SQLITE_DIR.glob("*.sql"))
    assert sqlite_files == ["0001_baseline.sql"]

    versions = {int(name.split("_", 1)[0]) for name in actual_names}
    assert {20261216000000, 20261217000000} <= versions


STALE_REFERENCE_PATTERNS = {
    "stale_version_path": re.compile(
        r"(?:backend/)?migrations/(?!postgres/|sqlite/)[0-9]{14}_"
    ),
    "source_directory": re.compile(
        r"--source\s+\S*migrations(?!/?(?:postgres|sqlite)\b)[A-Za-z0-9_/-]*"
        r"(?=[\s`'\"]|$)"
    ),
    "root_glob": re.compile(r"(?:backend/)?migrations/\*\.sql"),
    "near_migrate": re.compile(
        r"(?i)(?:migrate|sqlx)[^\n]{0,80}migrations/(?!postgres\b|sqlite\b)"
    ),
    "bare_directory": re.compile(r"backend/migrations(?!/)"),
}


def _stale_reference_hits(text: str) -> list[str]:
    hits: list[str] = []
    for label, pattern in STALE_REFERENCE_PATTERNS.items():
        for match in pattern.finditer(text):
            line = text.count("\n", 0, match.start()) + 1
            hits.append(f"{line}: {label}: {match.group(0)}")
    return hits


def test_stale_reference_patterns_cover_directory_level_refs():
    for stale in (
        "sqlx migrate run --source backend/migrations",
        "sqlx migrate run --source migrations/ --ignore-missing",
        "no duplicate .sql left at `backend/migrations/*.sql`",
        "run sqlx against migrations/ directly",
        "documents live in backend/migrations",
    ):
        assert _stale_reference_hits(stale), stale
    for valid in (
        "sqlx migrate run --source backend/migrations/postgres",
        "sqlx migrate run --source migrations/sqlite",
        "migrations/postgres/ and migrations/sqlite/",
        "migrations = \"migrations/postgres\"",
    ):
        assert not _stale_reference_hits(valid), valid


def test_all_references_updated():
    stale_hits: list[str] = []
    for path in _iter_reference_files():
        try:
            text = path.read_text()
        except UnicodeDecodeError:
            continue
        for hit in _stale_reference_hits(text):
            stale_hits.append(f"{path.relative_to(REPO_ROOT)}:{hit}")
    assert stale_hits == [], "\n".join(stale_hits)

    seed_text = (REPO_ROOT / "tools" / "sqlite_switch" / "seed_fake_year.py").read_text()
    assert re.search(
        r'"--source",\s*str\(REPO_ROOT / "backend" / "migrations" / "postgres"\)',
        seed_text,
    ), "seed_fake_year.py::run_migrations must pass --source .../postgres"

    acceptance_text = (
        REPO_ROOT / "tools" / "sqlite_switch" / "checks" / "phase0_acceptance.py"
    ).read_text()
    assert (
        '(REPO_ROOT / "backend" / "migrations" / "postgres").glob("*.sql")'
        in acceptance_text
    )

    harness_text = (
        REPO_ROOT / "tools" / "importers" / "tests" / "harness.py"
    ).read_text()
    assert (
        'str(REPO_ROOT / "backend" / "migrations" / "postgres")' in harness_text
    )

    verify_text = (
        REPO_ROOT / "tools" / "tests" / "test_verify_float8_migration.py"
    ).read_text()
    assert '/ "migrations"\n    / "postgres"' in verify_text

    migration2_guard = (
        REPO_ROOT
        / "backend"
        / "tests"
        / "suites"
        / "migration2_guard.rs"
    ).read_text()
    assert '#[sqlx::test(migrations = false)]' in migration2_guard
    assert 'sqlx::migrate!("migrations/postgres")' in migration2_guard

    for path in (REPO_ROOT / "backend").rglob("*.rs"):
        if any(part in SKIP_DIRS for part in path.parts):
            continue
        relative = str(path.relative_to(REPO_ROOT)).replace("\\", "/")
        text = path.read_text()
        lines = text.splitlines()
        for index, line in enumerate(lines):
            stripped = line.strip()
            if stripped.startswith("//"):
                continue
            assert "sqlx::migrate!()" not in line, (
                f"bare sqlx::migrate!() in {relative}:{index + 1}"
            )
            if re.match(r"#\[sqlx::test\]\s*(?://.*)?$", stripped):
                fn_name = None
                for later in lines[index + 1 :]:
                    match = re.search(r"\bfn\s+([A-Za-z0-9_]+)", later)
                    if match:
                        fn_name = match.group(1)
                        break
                assert fn_name is not None, (
                    f"could not find test function after bare #[sqlx::test] "
                    f"in {relative}:{index + 1}"
                )
                key = (relative, fn_name)
                assert key in BARE_SQLX_TEST_ALLOWLIST, (
                    f"bare #[sqlx::test] in {relative}: {fn_name}"
                )
        for match in re.finditer(r"#\[sqlx::test\(([^)]*)\)\]", text):
            args = match.group(1)
            assert (
                'migrations = "migrations/postgres"' in args
                or "migrations = false" in args
            ), f"unexpected sqlx::test args in {relative}: {args}"

    justfile = (REPO_ROOT / "justfile").read_text()
    migrate_line = next(
        line for line in justfile.splitlines() if "sqlx migrate run" in line
    )
    assert "--source backend/migrations/sqlite" in migrate_line
    assert "--database-url" in migrate_line
    assert "sqlite://data/calco.db?mode=rwc" in migrate_line
    assert "migrations/postgres" not in migrate_line
    assert "check-schema-parity:" in justfile
    assert "checks/schema_parity.py" in justfile

    backend_nix = (REPO_ROOT / "nix" / "backend.nix").read_text()
    assert "migrations/postgres}" in backend_nix
    assert "migrations/sqlite}" in backend_nix
    assert "cp -r ${../backend/migrations} $out/share/calco/migrations" not in backend_nix

    module_nix = (REPO_ROOT / "nix" / "module.nix").read_text()
    assert "${cfg.backendPackage}/share/calco/migrations/postgres" in module_nix

    assert (MIGRATIONS_DIR / "sqlite" / "0001_baseline.sql").is_file()
    assert (REPO_ROOT / "tools" / "sqlite_switch" / "checks" / "schema_parity.py").is_file()
