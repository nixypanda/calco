# SQLite Switch Phase 1 Test Plan

**Scope:** mechanical `infra/pg` → `infra/db` rename plus `engine-postgres` (default) / `engine-sqlite` Cargo features; zero behavior change. See `docs/sqlite-switch-execution.md` Phase 1 and `docs/sqlite-switch-plan.md` §3.

**Keep/delete bar:** commit **no new tests**: the existing suite and golden snapshot are the oracle, and `compile_error!` is self-enforcing. Verify the feature matrix with one-off cargo commands (a cargo-spawning test would be slow, brittle, and restate the compiler). Existing test diffs are import paths only.

## Rename gate

```bash
rg -n 'infra/pg|infra::pg|\bmod pg\b|\bpg::|\bpg\.rs\b|infra/[^ ]*\bpg/' \
  backend docs nix justfile \
  -g '!docs/deterministic-ordering-test-plan.md' \
  -g '!docs/sqlite-pre-switch-plan.md' \
  -g '!docs/sqlite-switch-blockers.md' \
  -g '!docs/sqlite-switch-plan.md' \
  -g '!docs/sqlite-switch-execution.md' \
  -g '!docs/sqlite-switch-phase0-test-plan.md' \
  -g '!docs/sqlite-switch-phase1-test-plan.md'
find backend/src -type d -name pg -o -type f -name pg.rs   # empty
git diff -M --stat && git diff -M --summary
just check-backend-format
```

- Grep: no output. The seven excluded files are historical plans plus this test plan; live docs `backend/AGENTS.md`, `docs/backend.md`, `docs/architecture.md` must be updated. Allowed: `Pg*` Rust type names (`PgProductRepo`, `PgImportRepo`, …), `sqlx::postgres`/`Postgres`/`PgPoolOptions` in `backend/src/db/mod.rs`, engine names in Cargo features/`Cargo.lock`, prose/SQL like `pg_trgm`.
- New tree: `auth/infra/db/{mod,api_key_repo,identity_repo,session_repo,user_profile_repo}.rs`, `catalog/infra/db/{mod,iden,unit_repo,nutrient_repo,shared}.rs` + `product/{mod,rows,statements,children,tests}.rs`, and `{import,journal/{diary_prefs,food_log,goals,meal}}/infra/db.rs`.
- `--summary`: pure renames, `(100%)` except files with an internal `use crate::...::infra::pg` line (`catalog/.../children.rs`, `food_log/db.rs`, `user_profile_repo.rs`, `api_key_repo.rs`), which may show small similarity loss; no delete+add pairs for renamed files. Non-rename diff is only `Cargo.toml`/`Cargo.lock`, `src/db/mod.rs`, `infra/mod.rs`, `module.rs`/test import paths, live docs. Format exits 0 (`pg`→`db` is 2→2 chars, no reflow).

## Feature matrix (run from `backend/`)

`[features]` must have `default = ["engine-postgres"]`; base `sqlx`, `sea-query`, `sea-query-sqlx` deps must not unconditionally enable `postgres` or `sqlx-postgres`/`backend-postgres`.

| Command | Expected |
| --- | --- |
| `cargo build --locked` | exit 0; inverse trees `cargo tree --locked -e features -i sqlx-postgres` list `sqlx-postgres v0.9.0`, while `-i sqlx-sqlite` and `-i libsqlite3-sys` print only `warning: nothing to print.` on stderr (no tree); `-i sqlx`/`-i sea-query`/`-i sea-query-sqlx` show the postgres features (`postgres`/`backend-postgres`/`sqlx-postgres`) and no sqlite feature |
| `cargo tree --locked --no-default-features --features engine-sqlite -i <pkg>` | inverse trees list `sqlx-sqlite` and `libsqlite3-sys`, and `-i sqlx-postgres` prints only `warning: nothing to print.` on stderr (no tree); `-i sqlx`/`-i sea-query`/`-i sea-query-sqlx` show `sqlite`/`backend-sqlite`/`sqlx-sqlite` and no postgres feature |
| `cargo check --locked --all-targets --no-default-features --features engine-postgres` | exit 0 (tests compile without default features; catches unification hiding) |
| `cargo check --locked --no-default-features` | nonzero; first error is `no database engine feature enabled; enable exactly one of engine-postgres or engine-sqlite` (cascading alias errors may follow) |
| `cargo check --locked --no-default-features --features engine-sqlite` | nonzero; first error is `engine-sqlite not implemented yet (Phase 3)` (cascading encoder errors may follow) |
| `cargo check --locked --features engine-sqlite` | nonzero; first error is `database engine features engine-postgres and engine-sqlite are mutually exclusive` |

Failures must come from the `compile_error!`, not an unknown feature/crate error, and the intended `compile_error!` must be the first error. Cascading diagnostics after it are accepted under neither/sqlite-alone for this interim phase; under both it is currently the only diagnostic. Commit `Cargo.lock` in sync (`--locked`; Nix consumes it).

## Runtime and snapshot gate

```bash
just db-up && just db-wait
just test-backend                      # full suite, default features, green
just validation-load                   # restore golden.dump into calco_validation
cd tools/sqlite_switch && uv run python -c "import json, freeze; from pathlib import Path; exp=json.loads(Path('../../data/validation/manifest.json').read_text()); act=freeze.compute_manifest('postgres://calco:calco@localhost:5432/calco_validation'); assert act['format_version']==exp['format_version'] and act['tables']==exp['tables']; print('manifest OK')"
# Start backend from current tree on 127.0.0.1:3101 with env per tools/sqlite_switch/README.md
# (DATABASE_URL=.../calco_validation, APP_HOST=127.0.0.1, APP_PORT=3101,
#  SESSION_COOKIE_SECURE=false, MCP_ALLOWED_HOSTS=127.0.0.1:3101,localhost:3101)
TMP=$(mktemp -d)
uv run python api_snapshot.py capture --base-url http://127.0.0.1:3101 \
  --refs ../../data/validation/seed_refs.json --out "$TMP" \
  --db-url postgres://calco:calco@localhost:5432/calco_validation
uv run python api_snapshot.py diff ../../data/validation/golden "$TMP"   # exit 0, no output
# Stop backend; restore frozen state (capture writes sessions/last_used_at):
just validation-load
```

- Manifest check compares `format_version` + `tables` (counts/checksums/column_types); provenance is intentionally ignored.
- Scripted equivalent: `just validation-check --only restore_snapshot_idempotence` (two load→manifest→cargo build current tree→start backend→capture→diff cycles, restores DB) must print `PASS`.
- Optional Nix check: `nix build .#backend` (flake `packages.backend`; clean sandbox build with no cargo cache, so run if cheap; otherwise `--dry-run` plus `--locked` cargo checks cover lock sync).

## Adversarial Hazards

- **Over-broad rename:** never blanket `pg`→`db`; corrupts `pg_trgm`, `pg_dump`, postgres URLs, `Pg*` type names. Rename modules/paths/`mod pg`/`pg::` imports only, including inline test imports and `use crate::catalog::infra::pg as nutrient_batch;` aliases.
- **CFG typos:** typos in `cfg(feature = "engine-...")` only warn; the default build can silently skip an engine. Grep exact feature strings in `src/db/mod.rs` and run the matrix; neither/both must hit their own `compile_error!`.
- **Feature unification:** dev-deps, `tests/`, or unconditional `sqlx`/`sea-query` features re-enabling postgres mask no-default/sqlite failures. `--all-targets --no-default-features --features engine-postgres` and the inverse `cargo tree` checks must show no sqlite leakage; if deps are optional, enable via `dep:sqlx` and forward features deliberately.
- **`.sqlx/` cache:** none exists (runtime queries only, `nix/backend.nix`); do not create or commit it.
- **Architecture tests:** `backend/src/lib.rs` forbids `sqlx::postgres`/`PgPool`/`PgRow`/`Postgres` outside `src/db/mod.rs`; keep aliases there and leave test assertions untouched (only `is_in_batching.rs` path changes).
- **Snapshot side effects:** capture into a temp dir only, diff against `data/validation/golden`, then reload; never overwrite golden, point tools at dev DB `calco`, or commit `data/validation/` artifacts.
