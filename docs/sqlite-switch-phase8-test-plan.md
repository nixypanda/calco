# SQLite switch Phase 8 — dev setup test plan

Scope: `docs/sqlite-switch-plan.md` §6 (no-Docker dev setup), plus the
user-required move of the real dev Postgres data into `data/calco.db`.
Deliverables under test:

- `justfile`: SQLite dev lifecycle, helpers, and the personal-data import
  recipe; removal of `db-up`/`db-wait`/`db-down`; preservation of the Postgres
  recipes still needed until cleanup.
- `tools/sqlite/shell-init.sql` (tracked SQLite CLI init file) and
  `tools/sqlite/tests/` (stdlib Python tests; no new third-party dependency).
- `flake.nix`: pinned-nixpkgs `sqlite` CLI and a SQLite-enabled `sqlx-cli`.
- `backend/AGENTS.md` §6 rules, root `AGENTS.md`, and active dev/testing docs.
- No production Rust behavior changes are expected. Do not change
  `backend/Cargo.toml` feature defaults, `backend/migrations/**`,
  `nix/backend.nix`, `nix/module.nix`, `docker-compose.yml`, or any validation
  tooling.

## Fixed decisions and environment facts

### 1. nixpkgs `sqlite3` has no `uuid` extension

Checked against the locked nixpkgs (`flake.lock` rev
`6774f7bc253789b113a4f39285dc0fa100abeacc`, `sqlite-3.53.3-bin`):

```text
sqlite3 --version -> 3.53.3
SELECT uuid_str(X'0198c2e47a1b7c3d9e2f112233445566');
  -> Parse error: no such function: uuid_str
SELECT uuid_blob('0198c2e4-7a1b-7c3d-9e2f-112233445566');
  -> Parse error: no such function: uuid_blob
.load uuid
  -> Error: dlopen(uuid.dylib, ...): no such file
PRAGMA compile_options -> no ENABLE_UUID / ENABLE_UUID_FUNCTION
```

Therefore `shell-init.sql` must **not** call `.load uuid`, `uuid_str()`, or
`uuid_blob()`. It defines session-local `TEMP` `*_v` views instead, and docs /
recipes use `just db-id` / `just db-ts` for literal conversion. Tests run under
`nix develop -c` with the nixpkgs `sqlite3` on `PATH` (a host
`/usr/bin/sqlite3` may differ and is not evidence).

### 2. Engine default stays `engine-postgres` in Phase 8

**Decision:** keep `default = ["engine-postgres"]` in `backend/Cargo.toml`
through Phase 8. Dev recipes explicitly opt into SQLite with
`--no-default-features --features engine-sqlite`. Do not flip the Cargo default
until cleanup (Phase 9 builds the production SQLite binary explicitly, and the
rollback window still requires the Postgres engine). Reasons to pin this now:

- Production still runs Postgres until Phase 9 cutover, and `nix/backend.nix`
  builds the default-feature production binary. Flipping the default in Phase 8
  would silently turn the deployable production artifact into a SQLite binary
  while `nix/module.nix` still configures Postgres.
- `docs/sqlite-switch-execution.md` requires every phase to land with Postgres
  as the default and `main` deployable.
- `just test-backend-pg` and `backend/scripts/check_engine_test_parity.py`
  currently use default features for the Postgres leg. `just test-backend` must
  keep running **both** full suites sequentially until cleanup, and
  `just check-engine-test-parity` must stay green with the existing baseline/
  allowlist.

If a future phase flips the default, it must change `nix/backend.nix` and both
test/parity recipes in the same commit; that is out of scope here.

### 3. Hard safety rules for every test and recipe

- Never write to the Postgres database `calco`. Only read-only `pg_dump` and
  read-only count queries (`PGOPTIONS='-c default_transaction_read_only=on'`,
  `BEGIN READ ONLY`) may touch it. No `migrate`, `psql -c` writes, `createdb`
  against it, `DROP`, or test fixture writes against `calco`.
- Never bind or test a server on port `3001`. Test backends use a free
  non-3001 port (for example `127.0.0.1:3110`) with a preflight free-port
  check, and are stopped in `finally`/traps. Tests check that port `3001` was
  not bound.
- Run repo/tool commands through `nix develop -c ...`. No servers or daemons
  are left running after tests.
- Dev DB, dumps, reports and migrated personal data stay in gitignored `data/`
  or private temp directories (`mktemp -d`, mode `0700`, files `0600`). Never
  commit or copy real personal data into tracked files or fixtures.

## Test suite and launchers

Add stdlib-only Python tests under `tools/sqlite/tests/` (for example
`test_dev_tools.py`, `test_shell_init.py`, `test_import_dev_db.py`) run with:

```bash
nix develop -c python3 -m unittest discover -s tools/sqlite/tests -p 'test_*.py' -v
```

Recipes are invoked from tests via `subprocess` with `nix develop -c` avoided
inside the already-entered shell when the test itself is launched under
`nix develop -c`; either way all subprocesses inherit the nix dev shell's
`sqlite3`/`sqlx`/`just`/`python3`. Automated tests use temp directories and
temp SQLite files, never the real `data/calco.db` and never write Postgres
`calco`. Reviewer-run acceptance may use `data/calco.db` in a fresh worktree.

## Acceptance criteria

### A. Dev DB file and gitignore

Deliverable behavior:

- Default dev URL is exactly `DATABASE_URL=sqlite://data/calco.db?mode=rwc`
  (repository-root relative). Running from the repo root must create
  `$REPO/data/calco.db`, never `$REPO/backend/data/calco.db`.
- `data/calco.db`, `data/calco.db-wal`, and `data/calco.db-shm` are ignored.
  `.gitignore` already ignores all of `data/`; tests must still prove it, and
  no DB/sidecar is ever reported by `git status --porcelain`.
- `data/` may contain other ignored user artifacts (`data/backups`,
  `data/validation`); recipes create the directory but never wipe it.

Tests (in a temp worktree, where no `data/` exists):

| Test | Pass condition |
|---|---|
| `test_dev_db_paths_ignored` | `git check-ignore -v` succeeds for `data/calco.db`, `data/calco.db-wal`, `data/calco.db-shm`; `git ls-files 'data/calco.db*'` is empty; after creating all three files `git status --porcelain` has no matching entries. |
| `test_default_url_and_root_location` | `just --show migrate-backend` and `just --show dev-backend` contain `sqlite://data/calco.db?mode=rwc`; running `migrate-backend` with no `data/` creates `data/calco.db` at the repo root and no `backend/data/calco.db`. |
| `test_stale_dotenv_does_not_redirect_dev` | With a root `.env` and `backend/.env` containing `DATABASE_URL=postgres://calco:calco@localhost:5432/calco` (or an unreachable Postgres URL) and `DATABASE_URL` unset in the environment, `migrate-backend`/`dev-backend` still use the SQLite file. Recipes must pass the URL explicitly (or `--database-url`/`--no-dotenv` for sqlx); `dotenvy` must not override the recipe environment. |

### B. `just migrate-backend` and `just db-reset`

`migrate-backend` must run from the repo root (not `cd backend`, which would
misplace the relative SQLite URL) and execute:

```text
sqlx migrate run --source backend/migrations/sqlite --database-url <default or DATABASE_URL>
```

(or equivalent env assignment overriding `.env`; `--ignore-missing` is not
needed for the fresh SQLite baseline). It must not use
`backend/migrations/postgres`.

`db-reset` deletes only the SQLite dev DB files
`data/calco.db`, `data/calco.db-wal`, `data/calco.db-shm` (optionally
`-journal`), creates `data/` if needed, and then runs `migrate-backend`. It
must not invoke Docker, Postgres, or `rm -rf data`.

| Test | Pass condition |
|---|---|
| `test_migrate_fresh_no_docker` | In a fresh worktree with `DATABASE_URL` unset and `DOCKER_HOST=unix:///nonexistent/docker.sock`, `migrate-backend` exits 0, creates `data/calco.db`, and applies exactly one migration: `_sqlx_migrations` has version `1`, description `baseline`, `success=1`; all 24 app tables + `_sqlx_migrations` exist; `units=12`, `nutrients=26` including `ADDED_SUGAR_G`; `identities=0`, `products=0`, `food_logs=0`; `PRAGMA integrity_check` is `ok`; `sqlx migrate info --source backend/migrations/sqlite --database-url sqlite://<abs>` reports installed 1 / pending 0. |
| `test_migrate_idempotent_and_preserves_data` | Insert a probe row into the migrated DB, rerun `migrate-backend`; exit 0, probe row still present, counts unchanged, no new migration row. |
| `test_migrate_respects_override` | `DATABASE_URL=sqlite://<temp>/other.db?mode=rwc` creates/migrates only `<temp>/other.db`; it does not touch a pre-existing sentinel at `data/calco.db`. |
| `test_db_reset_recreates_only_dev_db` | Create `data/calco.db` with a probe row (and `-wal`/`-shm` present), plus sentinel files `data/backups/keep` and `data/validation/keep`. Run `db-reset` (with invalid `DOCKER_HOST`): exits 0; old DB and sidecars are gone/recreated fresh with `units=12`, `nutrients=26`, zero user rows, no probe row; both sentinels survive; running `db-reset` with no `data/` works; no Docker invocation. |

### C. `just db-shell` and `tools/sqlite/shell-init.sql`

Contract:

- `db-shell` invokes `sqlite3 -init tools/sqlite/shell-init.sql data/calco.db`
  (no Docker). The init file sets `.headers on` and `.mode box`.
- Views are **session-local** (`CREATE TEMP VIEW ...`) so opening the shell
  never writes views/triggers into the main database. Each view selects from
  `main.<table>`, preserves all column names and order, and converts:
  - every 16-byte UUID column (all UUID columns, including
    `session_security_stamp`, `identity_security_stamp`) to lowercase
    hyphenated text:
    `lower(substr(hex(col),1,8)||'-'||substr(hex(col),9,4)||'-'||substr(hex(col),13,4)||'-'||substr(hex(col),17,4)||'-'||substr(hex(col),21,12))`
  - every timestamp column (`created_at`, `updated_at`, `deleted_at`,
    `last_seen_at`, `expires_at`, `revoked_at`, `committed_at`, `failed_at`,
    `last_used_at`) to RFC 3339 UTC with six fractional digits:
    `strftime('%Y-%m-%dT%H:%M:%S', col/1000000, 'unixepoch') || '.' || printf('%06d', col%1000000) || 'Z'`
  - `NULL` stays SQL `NULL`; date/text/REAL/INTEGER values pass through
    unchanged.
- Define `<table>_v` for all 24 application tables (the `APP_TABLES` set):
  `identities_v`, `user_profiles_v`, `sessions_v`, `auth_audit_events_v`,
  `nutrients_v`, `units_v`, `products_v`, `product_nutrients_v`,
  `product_servings_v`, `product_categories_v`, `food_logs_v`,
  `food_log_nutrients_v`, `meals_v`, `meal_components_v`, `imports_v`,
  `staging_products_v`, `staging_product_nutrients_v`,
  `staging_product_servings_v`, `staging_product_categories_v`,
  `import_errors_v`, `goal_target_versions_v`, `diary_preferences_v`,
  `diary_preference_meal_slots_v`, `api_keys_v`.
- No `.load uuid`, `uuid_str`, `uuid_blob`, or extension dependency.

View tests: create a fresh temp DB via `migrate-backend` (or
`sqlx migrate run`), insert synthetic probe rows, then run the real nixpkgs
`sqlite3 -init tools/sqlite/shell-init.sql <tmp.db>` with `.mode list` /
`.separator '|'` / `.headers off` piped after init so results are parseable.
Use fixed probe values:

```text
UUID blob  K = X'0198C2E47A1B7C3D9E2F112233445566'
UUID text     = 0198c2e4-7a1b-7c3d-9e2f-112233445566
Timestamp  T = 1797327005123456
Timestamp text= 2026-12-15T09:30:05.123456Z
```

For each non-seed view below, insert a minimal valid probe row with the listed
marker and every UUID column set to `K` and every timestamp column set to `T`
(explicit column names in the fixture; choose required values satisfying the
baseline CHECK/FK constraints). Assert the marker row is present and every
UUID column in the view equals the expected UUID text and every timestamp
column equals the expected timestamp text. Nullable probe rows also set optional
UUID/timestamp columns to `NULL` and assert SQL `NULL`, not empty string.

| View | Probe marker row | Required transformed assertions |
|---|---|---|
| `identities_v` | `username='probe_identity'` | `id`, `session_security_stamp` -> UUID text; `created_at`, `updated_at` -> TS text |
| `user_profiles_v` | `display_name='Probe Profile'` | `id`, `identity_id` -> UUID text; timestamps -> TS text |
| `sessions_v` | `session_token_hash='probe-session'` | `id`, `identity_id`, `identity_security_stamp` -> UUID; timestamps -> TS; `revoked_at NULL` stays NULL |
| `auth_audit_events_v` | `event_type='probe_event'`, `actor_identity_id NULL` | `id` -> UUID; `actor_identity_id`/`target_identity_id` NULL; `created_at` -> TS |
| `nutrients_v` | seeded `code='ENERGY_KCAL'` | `id = a0495ff1-13dc-5f34-bf05-f542e23dd568`, `created_at = 2026-01-01T00:00:00.000000Z` |
| `units_v` | seeded `code='g'` | row is `g|Gram|mass|1.0`; all columns unchanged |
| `products_v` | `source='USDA'`, `source_id='probe-1'`, `name='Probe Food'`, `user_id NULL` | `id` -> UUID; `user_id` NULL; `deleted_at` NULL; `created_at`/`updated_at` -> TS |
| `product_nutrients_v` | product probe + nutrient probe, `amount_per_100g=1.0` | `product_id`, `nutrient_id` -> UUID; `created_at`/`updated_at` -> TS |
| `product_servings_v` | product probe, `unit='serving'`, `position=0`, `grams_per_unit=100.0` | `id`, `product_id` -> UUID; `created_at` -> TS |
| `product_categories_v` | product probe, `category='probe'` | `product_id` -> UUID; `category='probe'` |
| `food_logs_v` | `item_name='Probe Log'`, `log_date='2026-12-15'`, `quantity=1.0`, `unit='g'`, `item_product_id NULL` | `id`, `user_id` -> UUID; `item_product_id` NULL; `created_at`/`updated_at` -> TS; `log_date` unchanged |
| `food_log_nutrients_v` | log probe + nutrient probe, `amount=1.0`, `unit='g'` | `food_log_id`, `nutrient_id` -> UUID |
| `meals_v` | `name='Probe Meal'` | `id`, `user_id` -> UUID; timestamps -> TS |
| `meal_components_v` | meal probe, `component_product_id` set, `component_meal_id NULL`, `quantity=1.0`, `unit='g'` | `id`, `meal_id`, `component_product_id` -> UUID; `component_meal_id` NULL; `created_at` -> TS |
| `imports_v` | `source='probe'`, `created_by NULL` | `id` -> UUID; `created_by` NULL; `committed_at`/`failed_at` NULL; `created_at` -> TS |
| `staging_products_v` | import probe, `source='probe'`, `source_id='probe-1'`, `name='Probe Staged'`, `raw_payload='{}'` | `import_id` -> UUID; JSON text unchanged |
| `staging_product_nutrients_v` | import probe + staged product, `nutrient_code='ENERGY_KCAL'`, `amount_per_100g=1.0` | `import_id` -> UUID |
| `staging_product_servings_v` | import probe + staged product, `unit='serving'`, `grams_per_unit=100.0` | `import_id` -> UUID |
| `staging_product_categories_v` | parent staged product, `category='probe'` | `import_id` -> UUID |
| `import_errors_v` | import probe, `error='probe error'` | `id`, `import_id` -> UUID; `created_at` -> TS |
| `goal_target_versions_v` | `effective_from='2026-12-15'`, targets `2000/100/200/50` | `id`, `user_id` -> UUID; `created_at`/`updated_at` -> TS |
| `diary_preferences_v` | user probe | `user_id` -> UUID; timestamps -> TS |
| `diary_preference_meal_slots_v` | user probe, `meal_slot='breakfast'` | `user_id` -> UUID; `meal_slot` unchanged |
| `api_keys_v` | `name='Probe Key'`, `token_hash='probe-hash'`, `token_hint='calco_pat_probe'`, `scope='read'` | `id`, `identity_id`, `identity_security_stamp` -> UUID; `created_at` -> TS; `last_used_at`/`expires_at`/`revoked_at` NULL |

Additional shell tests:

- `test_views_are_temp_and_preserve_columns`: within the shell session
  `SELECT count(*) FROM sqlite_temp_master WHERE type='view'` is 24; after
  exit `SELECT count(*) FROM main.sqlite_master WHERE type IN ('view','trigger')`
  is 0 and the main schema/objects are unchanged. Each view's column names and
  order equal its base table's (`PRAGMA table_info(<table>)` vs the view
  output header count/names).
- `test_shell_presentation`: piping `.headers` and `.mode` into the session
  reports `headers on` and `box`; a query returns box-drawing borders, header
  row, and value (`ENERGY_KCAL`).
- `test_shell_uses_no_uuid_extension`: run on the nixpkgs `sqlite3` (which
  lacks `uuid_str`); `shell-init.sql` contains no `.load uuid`, `uuid_str`,
  or `uuid_blob`; all 24 views query successfully.
- `test_db_shell_recipe`: in a fresh worktree after `migrate-backend`, pipe
  `SELECT code FROM nutrients_v WHERE code='ENERGY_KCAL';` through
  `just db-shell`; stdout has box headers plus `ENERGY_KCAL`; exit 0; no
  persistent views added and no Docker invocation.

### D. `just db-id` and `just db-ts` helpers (including reverse)

Exact CLI contract (stdout is exactly the value plus one trailing newline;
`just`'s command echo goes to stderr and must not contaminate stdout):

| Command | Exact stdout |
|---|---|
| `just db-id 0198c2e4-7a1b-7c3d-9e2f-112233445566` | `X'0198C2E47A1B7C3D9E2F112233445566'` |
| `just db-id --reverse "X'0198C2E47A1B7C3D9E2F112233445566'"` | `0198c2e4-7a1b-7c3d-9e2f-112233445566` |
| `just db-ts 2026-12-15T09:30:05.123456Z` | `1797327005123456` |
| `just db-ts 2026-12-15T15:00:05.123456+05:30` | `1797327005123456` |
| `just db-ts 2026-01-01T00:00:00Z` | `1767225600000000` |
| `just db-ts 2026-01-01T00:00:00.5Z` | `1767225600500000` |
| `just db-ts --reverse 1797327005123456` | `2026-12-15T09:30:05.123456Z` |
| `just db-ts --reverse 1767225600000000` | `2026-01-01T00:00:00.000000Z` |

Rules and tests:

- `db-id` accepts a canonical hyphenated UUID case-insensitively and emits an
  uppercase `X'<32 uppercase hex>'` SQLite BLOB literal. `--reverse` accepts
  `X'...'` (lowercase `x` and mixed-case hex accepted) and emits lowercase
  hyphenated UUID. Both directions round-trip.
- `db-ts` accepts strict RFC 3339 with `Z` or `±HH:MM` offset, optional 1–6
  fractional digits (missing fraction = `.000000`), and converts to signed
  integer UTC microseconds using exact integer arithmetic (no float
  `timestamp()` rounding). `--reverse` emits canonical UTC RFC 3339 with exactly
  six fractional digits and `Z`. Reverse round-trips forward.
- Invalid/naive timestamps, >6 fractional digits, malformed UUIDs, wrong blob
  lengths, missing/extra args: nonzero exit, non-empty stderr, empty stdout.
  Implementation must not use the SQLite `uuid` extension.
- Tests: exact table above via subprocess stdout/stderr/exit checks; both
  directions; offset equivalence; error cases; run in a clean worktree without
  a DB file.

### E. `just dev` and `just dev-backend` (no Docker, non-3001 test port)

Contract:

- `dev` no longer starts/waits for a database and has no `db-up`/`db-wait` or
  Docker invocation; it starts `dev-backend` and `dev-frontend` and waits.
- `dev-backend` runs the SQLite engine explicitly, e.g.
  `cargo run --no-default-features --features engine-sqlite --manifest-path backend/Cargo.toml`,
  with `DATABASE_URL` defaulting to `sqlite://data/calco.db?mode=rwc` and
  `CALCO_CONFIG_FILE` default unchanged. It creates `data/` if needed and
  overrides any stale `.env` Postgres URL.
- Normal human defaults remain backend port 3001 / Vite 1234; tests never
  bind 3001. For tests set `APP_PORT=3110` (or another free non-3001 port),
  `APP_HOST=127.0.0.1`, `API_TARGET=http://127.0.0.1:3110`, and run in an
  isolated process group/session so cleanup only kills the test's children.

| Test | Pass condition |
|---|---|
| `test_dev_backend_health_no_docker` | In a fresh worktree after `migrate-backend`, run `dev-backend` with `APP_PORT=3110`, `APP_HOST=127.0.0.1`, `DATABASE_URL` unset, stale `.env` present, and `DOCKER_HOST=unix:///nonexistent/docker.sock`. Poll `http://127.0.0.1:3110/api/health`: HTTP 200 body `ok`. No Postgres process/container is required; no listener on `127.0.0.1:3001`. Stop the process group; port 3110 closes. |
| `test_just_dev_smoke_no_docker` | In a fresh worktree (port 1234 free), run `just dev` with `APP_PORT=3110`, `APP_HOST=127.0.0.1`, `API_TARGET=http://127.0.0.1:3110`, invalid `DOCKER_HOST`, `DATABASE_URL` unset. `http://127.0.0.1:3110/api/health` -> 200 `ok`; Vite `http://127.0.0.1:1234/` -> 200 HTML; browser/API requests proxied through Vite reach the SQLite-backed backend. Verify no Docker invocation; terminate only the test process group; 3110/1234 close; 3001 untouched. |
| `test_recipe_static_contract` | `just --show dev` has no `db-up`/`db-wait`/`db-down`/`docker compose`; `just --show dev-backend` contains explicit `--no-default-features --features engine-sqlite` and default SQLite URL. `db-up`, `db-wait`, `db-down` are absent from `just --list`. |

### F. Default engine mentions / feature-selection guards

Static and command-level assertions:

- `backend/Cargo.toml` still has `default = ["engine-postgres"]`;
  `nix/backend.nix` has no feature override (still builds the default Postgres
  production binary); `nix/module.nix` is unchanged.
- `just dev-backend` selects SQLite explicitly (test class above).
  `just build-backend` remains the default-feature build (Postgres).
- `just test-backend-pg` still runs `cargo test --manifest-path
  backend/Cargo.toml --locked` (default `engine-postgres`).
- `just test-backend-sqlite` still runs `cargo test --manifest-path
  backend/Cargo.toml --locked --no-default-features --features engine-sqlite`,
  and must pass with Postgres stopped, no service, `DATABASE_URL` unset, and
  invalid `DOCKER_HOST`.
- `just test-backend` still runs **both** recipes sequentially (Postgres then
  SQLite). Do not drop or parallelize the Postgres leg before cleanup.
- `just check-engine-test-parity` runs unchanged and exits 0; no edits to
  `backend/engine-test-baseline.tsv` / `engine-test-allowlist.tsv` are expected
  (Phase 8 adds no Rust tests). `cargo test --no-run` compiles both feature
  sets without needing a database (`cargo test --manifest-path backend/Cargo.toml
  --locked --no-run` and with `--no-default-features --features engine-sqlite`).
- Full `just test-backend` acceptance (when Postgres is available):
  Postgres suite green then SQLite suite green; the Postgres leg must not
  target `calco` for writes. Reviewer may rely on the Phase 4 gate plus
  unchanged recipes and `--no-run`/`check-engine-test-parity` rather than
  rerunning PG integration tests if touching the default `calco` DB is a
  concern.
- Definition-of-done note: `just test` still includes the Postgres leg until
  cleanup, so "no Docker" in Phase 8 is proven for `just dev`,
  `just migrate-backend`, `just db-reset`, helpers, and
  `just test-backend-sqlite`; full `just test-backend` without Postgres is a
  cleanup goal.

### G. Postgres recipes and `docker-compose.yml` stay until cleanup

Preservation checks:

- `docker-compose.yml` still exists and is byte-identical to the pre-Phase-8
  version (`git diff <base> -- docker-compose.yml` empty).
- These recipes still exist with unchanged bodies/URLs/source paths:
  `test-backend-pg`, `test-backend-sqlite`, `test-backend`,
  `check-engine-test-parity`, `check-schema-parity`, `validation-build`,
  `validation-load`, `validation-snapshot`, `validation-check`,
  `validation-migrate`, `phase6-check`, `sqlite-migrate`, and
  `test-importers-e2e`. In particular validation recipes still reference
  `calco_validation`, `migrations/postgres`, `data/validation/*`, and ports
  `3101`/`3102` conventions; `phase6-check` is untouched.
- Removed recipes are only `db-up`, `db-down`, `db-wait` (and their
  `default_database_url` usage in dev commands). No preserved recipe calls
  them.
- Automated/static checks: recipe-body comparison for the preserved set
  against the pre-Phase-8 commit; `just --list` contains all preserved names
  and none of the removed ones; `just --dry-run` succeeds for `validation-build`,
  `validation-load`, `validation-snapshot`, `validation-check`,
  `validation-migrate`, `phase6-check`, `check-schema-parity`,
  `sqlite-migrate` with a dummy target (dry-run executes nothing); no recipe
  except `import-dev-db`'s read-only `pg_dump` references the dev database URL
  `postgres://...:5432/calco`.
- With a reachable Postgres service, `test-backend-pg` must remain runnable as
  before (no recipe dependency on removed `db-up`); validation/phase6 scripts
  remain runnable against `calco_validation` using the existing local Postgres
  service (started manually, not via removed recipes).

### H. Personal dev data migration recipe: `just import-dev-db`

Deliverable: a recipe named `import-dev-db` that moves the real dev Postgres
data into a fresh `data/calco.db` **without ever writing to Postgres database
`calco`**. Default target is `<repo-root>/data/calco.db`; if the target (or its
`-wal`/`-shm`) exists, fail before any dump/restore/work and leave it untouched.
The dump and any report are private temp files (`mktemp -d`, `0700`, `0600`)
and are removed on success or failure. The scratch database is named
`calco_dev_restore`; refuse/report if it already exists, and always drop it in a
trap (`DROP DATABASE IF EXISTS calco_dev_restore WITH (FORCE)` via the
`postgres` maintenance connection) so no scratch DB remains after success or
failure.

Required steps (shell or helper Python using existing `pgtools`/`db_guard`
idioms; never add a new dependency):

1. `pg_dump` the dev source `postgres://calco:calco@localhost:5432/calco` in
   custom format (`--format=custom --no-owner --no-privileges`) with
   `PGOPTIONS='-c default_transaction_read_only=on'`. Use the server-matched
   `docker exec calco-db pg_dump` when available (as `pgtools` does for the
   current container) or host `pg_dump`. `pg_dump` is the only operation
   against `calco`; never pass `calco` to `psql`, `sqlx`, `pg_restore`, or the
   migrator, and never pass `--allow-source-database=calco`.
2. Create a fresh scratch database `calco_dev_restore` on the same server
   (maintenance URL database `/postgres`).
3. Restore the dump into the scratch database with `pg_restore --no-owner
   --no-privileges --exit-on-error --dbname postgres://.../calco_dev_restore`.
4. Bring the scratch restore fully up to date with the Postgres migrations
   (`sqlx migrate run --source backend/migrations/postgres --ignore-missing`
   with the scratch database URL explicitly and `--no-dotenv`/explicit env so
   `.env` cannot redirect it). Do not run this against `calco`.
5. Run the Phase 5 migrator into the fresh target:
   `tools/sqlite_switch/migrate.py migrate --source-url
   postgres://calco:calco@localhost:5432/calco_dev_restore --allow-source-database
   calco_dev_restore --target <repo-root>/data/calco.db` (plus a private
   `--report` file if desired). The migrator must exit 0 with a clean
   verification report; recipe fails nonzero if `"clean"` is not true or
   `"failures"` is non-empty. Target placement is no-clobber; on failure
   remove no partial target (migrator guarantees) and leave no temp/scratch DB.
6. Print the clean report JSON to stdout (or make it parseable) so the
   representative report fields below can be checked; do not commit the report.

Acceptance data and tests:

- **Dev DB untouched:** before and after the recipe, read-only count queries on
  `calco` (using `PGOPTIONS='-c default_transaction_read_only=on'`, `BEGIN READ
  ONLY`) return exactly: `food_logs=4615`, `products=10044`, `identities=6`,
  `sessions=1028`. The recipe's trap/guards and static scan show no write
  statement, migration, restore, or DDL against `calco`.
- **Clean verification report:** stdout/report has `format_version` 1,
  `source_database="calco_dev_restore"`, `clean=true`, `failures=[]`,
  `checks.manifest.checked=false` (no golden manifest for dev data), snapshot
  checks exported/used, seed validation clean, per-table row counts and typed
  checksums matching source for all 24 tables, and `checks` reporting clean
  foreign-key and integrity checks. In particular report tables show
  `food_logs` 4615, `products` 10044, `identities` 6, `sessions` 1028.
- **Target correctness:** `data/calco.db` exists; independent SQLite reads
  match source counts for those four tables and all 24 tables equal report
  counts; `PRAGMA foreign_key_check` empty; `PRAGMA integrity_check` `ok`;
  `sqlx migrate info --source backend/migrations/sqlite --database-url
  sqlite://<abs>` shows 1 installed / 0 pending; `_sqlx_migrations` baseline
  checksum matches the SQLite baseline bytes; `food_logs`, `products` rows have
  expected canonical values in report.
- **Cleanup/guards:** after success, no `calco_dev_restore` database exists
  (`psql maintenance -tAc "SELECT 1 FROM pg_database WHERE datname =
  'calco_dev_restore'"` empty); temp dump/report directory removed. Running
  with pre-existing target or scratch DB exits nonzero before dumping/creating
  anything, leaves existing target/scratch untouched, and does not write
  `calco`. Simulate a mid-run failure (e.g. mock migrator/restore failure via
  PATH stub or invalid dump) and assert scratch DB is dropped and target is
  absent; use unit tests with mocked subprocesses so automated tests never
  connect to `calco` except read-only reviewer acceptance.
- Automated unit tests for argument construction/guards verify the only URL
  containing `/calco` ever passed to `pg_dump` is the dump source; no
  `psql`/`sqlx`/`pg_restore`/migrator command targets `calco`; scratch
  allowlist accepts only `calco_dev_restore`; target no-clobber guard works.
- Reviewer acceptance runs the actual recipe once in a fresh temporary
  worktree (so the target is that worktree's `data/calco.db`), parses the
  report and checks the before/after read-only counts on `calco`. Personal data
  stays ignored/temporary.

### I. `flake.nix`

- Default dev shell includes the pinned nixpkgs `sqlite` CLI package so
  `sqlite3` resolves from `/nix/store/...-sqlite-...` (not host
  `/usr/bin/sqlite3`). Version is whatever the locked nixpkgs provides (today
  `3.53.3`, which lacks the uuid extension — views must work).
- `sqlx-cli` is provided with SQLite support enabled. Reuse the module.nix
  pattern if needed (`pkgs.sqlx-cli.overrideAttrs (old: { buildInputs =
  (old.buildInputs or []) ++ [ pkgs.sqlite ]; })`) so the CLI links/builds
  SQLite; it must run SQLite migrations functionally, not merely print help.
- `shellHook` no longer advertises `just db-up`; lists current dev commands
  (e.g. `just migrate-backend`, `just dev-backend`, `just dev-frontend`).
- Tests (all `nix develop -c`):

| Test | Pass condition |
|---|---|
| `test_sqlite_cli_from_nix` | `command -v sqlite3` starts with `/nix/store/`; `sqlite3 --version` works; `sqlite3 -init tools/sqlite/shell-init.sql <temp migrated db> ...` uses views successfully without uuid extension. |
| `test_sqlx_cli_sqlite_migrate` | Fresh temp target: `sqlx migrate run --source backend/migrations/sqlite --database-url sqlite://<temp>/fresh.db` exits 0 and creates baseline tables + `_sqlx_migrations` row (`sqlx migrate info` shows 1 installed / 0 pending). `sqlx --version` exits 0. |
| `test_flake_static` | `flake.nix` references `sqlite` in devShell buildInputs and a SQLite-enabled `sqlx-cli`; shellHook contains no `db-up`; `nix develop -c true` exits 0. `nix/backend.nix`/`nix/module.nix` unchanged (default engine decision). |

### J. `backend/AGENTS.md` rules and docs updates

`backend/AGENTS.md` must contain (in substance, with the exact code/literals):

- ids are 16-byte BLOBs. Never compare them to text; use `X'…'` literals or
  `just db-id`. An empty result for a pasted id is a query bug until proven
  otherwise.
- timestamps are integer microseconds since epoch. Read with
  `datetime(x/1e6,'unixepoch','subsec')`; filter with
  `unixepoch('2026-12-01','subsec')*1000000`. Never compare timestamp columns
  to date strings.
- single writer: never hold a write transaction across an `await` on network
  I/O.
- Migrations/tests section updated for SQLite dev default and dual-engine test
  suite: `just test-backend-pg` (needs local Postgres) and
  `just test-backend-sqlite` (no service); `just test-backend` runs both; no
  stale `just db-up && just db-wait` instruction.

Docs updates (active docs only; historical `docs/sqlite-switch-*` plans may
retain history):

- `AGENTS.md`: Database/Common Commands reflect SQLite dev file
  (`sqlite://data/calco.db?mode=rwc`), `just dev` no Docker, removed
  `db-up`/`db-wait`/`db-down`, `just migrate-backend`, dual-engine tests until
  cleanup.
- `docs/local-development.md`: first-run flow is `nix develop` ->
  `just migrate-backend` (or `just db-reset`) -> `just dev`; Local Services
  section replaced with SQLite commands (`migrate-backend`, `db-reset`,
  `db-shell`, `db-id`, `db-ts`, and `import-dev-db` for moving personal dev
  data safely with never-write-`calco` warning); Environment section says
  `DATABASE_URL=sqlite://data/calco.db?mode=rwc` and explains untracked
  `.env`/`backend/.env` should be updated/removed; Backend/Migrations examples
  use SQLite and `backend/migrations/sqlite`; explain legacy Postgres
  validation/test recipes still need a manually started local Postgres until
  cleanup (no removed `just db-*` recipes referenced).
- `docs/testing.md`: Required Environment for SQLite suite is none; Postgres
  is still required for `test-backend-pg` and `just test-backend`'s first leg
  until cleanup; replace `just db-up`/`just db-wait`/`just db-down` commands
  with instructions to have a local Postgres / `docker compose up -d` manually
  for Postgres-only commands; keep both-engine/parity sections accurate;
  mention SQLite runs after the Postgres service is stopped with no
  `DATABASE_URL`.
- `docs/backend.md`: Database section uses `DATABASE_URL=sqlite://data/calco.db?mode=rwc
  just migrate-backend` and SQLite baseline path; describes engine features
  (default Postgres until cleanup, dev recipes SQLite) and links/points to the
  BLOB-id/µs-timestamp/single-writer rules.
- `docs/imports.md`: remove `just db-up db-wait`; say the importer e2e test
  still requires a reachable Postgres and start/show it manually until cleanup
  (or note Phase 7 port status, but do not instruct a removed recipe).
- Active docs/scripts (`AGENTS.md`, `backend/AGENTS.md`, `docs/local-development.md`,
  `docs/testing.md`, `docs/backend.md`, `docs/imports.md`, `flake.nix`
  shellHook, harness comments if mentioning Postgres for `just dev`) must have
  no references to `just db-up`, `just db-wait`, or `just db-down` and must not
  claim `just dev` requires Docker/Postgres.

Automated doc/static tests:

- Required substrings present in `backend/AGENTS.md` (blob/`just db-id`,
  `datetime(x/1e6,'unixepoch','subsec')`,
  `unixepoch('2026-12-01','subsec')*1000000`, single-writer/no-network-await
  rule, dual-engine commands).
- Active docs grep for `db-up|db-wait|db-down` is empty (excluding historical
  `docs/sqlite-switch-*`, `docs/sqlite-pre-switch-plan.md`,
  `docs/sqlite-switch-blockers.md`, `docs/deterministic-ordering-test-plan.md`,
  and this test plan); grep confirms
  `DATABASE_URL=sqlite://data/calco.db?mode=rwc`, `just db-shell`, `just
  db-reset`, `just import-dev-db`, `backend/migrations/sqlite`, and
  Postgres-recipe-until-cleanup note are present where required.
- `docs/local-development.md`/`docs/testing.md` no longer show
  `DATABASE_URL=postgres://... just migrate-backend` as the dev command.

## Reviewer verification

Run everything from a clean `nix develop -c` shell in a temporary worktree
(`git worktree add --detach <tmp> HEAD` after the implementation commit) so no
ignored `data/` or `.env` from the main checkout interferes, except where a
stale-`.env` test intentionally adds one. Never start anything on port 3001.

1. **Gate and tool tests:** run `nix develop -c just check-engine-test-parity`
   (must pass; baseline unchanged), `nix develop -c python3 -m unittest
   discover -s tools/sqlite/tests -p 'test_*.py' -v`, and compile both feature
   sets with `cargo test --no-run` (no DB needed). Optionally run
   `just test-backend-sqlite` with Postgres stopped and `DATABASE_URL` unset;
   it must be green with no service.
2. **Fresh clone flow:** in the temp worktree with `DATABASE_URL` unset,
   `DOCKER_HOST=unix:///nonexistent/docker.sock`, verify no `data/` exists;
   run `nix develop -c just migrate-backend`; inspect the fresh DB
   (`_sqlx_migrations` baseline, 12 units, 26 nutrients, 24 app tables, no
   user rows); run `just db-reset` with sentinels in `data/backups`/`data/validation`
   and confirm they survive; exercise `db-shell` views, `db-id`, and `db-ts`
   against the exact expected outputs above.
3. **Dev smoke (`just dev`):** choose a free non-3001 port such as 3110 and
   ensure port 1234 is free. Start
   `env APP_PORT=3110 APP_HOST=127.0.0.1 API_TARGET=http://127.0.0.1:3110 DOCKER_HOST=unix:///nonexistent/docker.sock DATABASE_URL= just dev`
   in its own process group; poll `curl -fsS http://127.0.0.1:3110/api/health`
   (`ok`, HTTP 200) and Vite `http://127.0.0.1:1234/`; confirm no Postgres
   dependency/no Docker invocation and no listener on 3001; kill only the test
   process group and verify ports close.
4. **Personal data move:** before any recipe, run read-only counts on `calco`
   (`PGOPTIONS='-c default_transaction_read_only=on'`, `BEGIN READ ONLY`) and
   record `food_logs=4615`, `products=10044`, `identities=6`, `sessions=1028`.
   In the temp worktree ensure `data/calco.db` is absent and
   `calco_dev_restore` does not exist; run `nix develop -c just import-dev-db`;
   parse the clean JSON report (`clean=true`, `failures=[]`,
   `source_database=calco_dev_restore`, counts/checksums match) and verify
   target counts/`foreign_key_check`/`integrity_check`/`sqlx migrate info`.
   Re-run the read-only counts on `calco`: must be identical; verify scratch DB
   and temp dump/report are gone. Do not write `calco`.
5. **Web login against the migrated dev file:** with the temp worktree's
   migrated `data/calco.db` (personal data snapshot), start the SQLite backend
   on a non-3001 port (`DATABASE_URL=sqlite://<abs>/data/calco.db?mode=rwc`,
   `APP_HOST=127.0.0.1`, `APP_PORT=3110`, `SESSION_COOKIE_SECURE=false`,
   `DOCKER_HOST` invalid) and the Vite frontend with
   `API_TARGET=http://127.0.0.1:3110` on a non-conflicting port (e.g. 1235).
   Sign in through the web UI with the operator's known existing dev
   credentials (never reset the DB or create users; the operator supplies
   credentials); confirm login/session succeeds and Diary/search/history load
   real migrated data (a known date has logs; foods search returns catalog
   results). Login writes a session row to the SQLite copy—if checking exact
   row counts afterward, use a copy or account for that session; never touch
   Postgres `calco`. Stop servers and verify ports close.
6. **Postgres preservation and docs:** `git diff <default-base> --
   docker-compose.yml nix/backend.nix nix/module.nix` is empty; recipe bodies
   for `validation-*`, `phase6-check`, `test-backend-pg`, `test-backend`,
   `check-engine-test-parity`, `sqlite-migrate` are unchanged; `just --list`
   lacks `db-up`/`db-wait`/`db-down`; `just --dry-run` works for preserved
   recipes; active-doc grep and AGENTS rules checks pass. If Postgres is
   reachable, `just test-backend-pg` remains runnable as before (do not run it
   if it would write `calco`; per-test databases are expected).

## Mutation sanity checks (must fail a test)

| Break | Expected failure |
|---|---|
| Leave `db-up`/`db-wait` call in `dev`, or invoke `docker` from dev recipes | `test_just_dev_smoke_no_docker` / static recipe contract fails under invalid `DOCKER_HOST`. |
| Remove `--no-default-features --features engine-sqlite` from `dev-backend` | Dev smoke with no Postgres/Docker fails to compile/connect or picks Postgres default. |
| Change `migrate-backend` source to `migrations/postgres`, or `cd backend` before running the relative SQLite URL | Fresh DB lacks SQLite baseline/lands at `backend/data/calco.db`; migrate/root-location tests fail. |
| Remove `DATABASE_URL` explicit default/`--no-dotenv` and rely on `.env` | Stale-`.env` test redirects to Postgres and fails; default SQLite file missing. |
| Remove `mkdir -p data` or `rm -rf data` in reset | Fresh clone migrate/dev fails; sentinel-survival test fails; `-wal`/`-shm` leftovers fail reset test. |
| Make shell-init views persistent (`CREATE VIEW` without `TEMP`) | Main schema view-count/schema mutation test fails; DB altered on shell open. |
| Use `uuid_str`/`uuid_blob`/`.load uuid` in shell-init or a view returns uppercase/non-hyphenated ids, millisecond/local timestamps, or string `'NULL'` | `test_shell_uses_no_uuid_extension` (nixpkgs CLI lacks extension) and known-row view tests fail. |
| Break `db-id` case/hyphens/reverse, or `db-ts` offset/µs/float rounding/canonical reverse | Exact helper table tests fail. |
| Flip Cargo default to `engine-sqlite`, or edit `nix/backend.nix`/`module.nix` | Default-engine static assertions fail; production/default parity concern is explicit. |
| Drop Postgres leg from `test-backend`, alter `test-backend-pg`, break parity gate, or remove/alter validation recipes or `docker-compose.yml` | Preservation/static checks and `check-engine-test-parity` fail. |
| Change `import-dev-db` to pass `calco` to migrator (or allow-source `calco`), omit `--allow-source-database calco_dev_restore`, or run writes on `calco` | Guard/refusal unit tests and read-only source checks fail; row-count acceptance catches changes; migrator refuses `calco` anyway. |
| Remove trap/drop of `calco_dev_restore` or target no-clobber guard in `import-dev-db` | Failure-path test leaves scratch DB/target or overwrites existing target; cleanup/no-clobber tests fail. |
| Remove `sqlite` package from flake or use plain sqlx-cli without SQLite support | `command -v sqlite3` is not `/nix/store/...`; fresh sqlx SQLite migrate test fails. |
| Reintroduce `just db-up` in active docs/shellHook or drop required AGENTS timestamp/blob/single-writer rules | Static doc/AGENTS substring and stale-recipe grep tests fail. |
| Break a migrated dev view row conversion (wrong timestamp expression/modulo) | Per-view known-row assertions fail with exact expected `2026-12-15T09:30:05.123456Z`. |

## Adversarial hazards

- **Relative path trap:** `sqlite://data/calco.db` resolves against process
  cwd. Migrations/dev recipes must run from repo root; tests assert file
  location and absence of `backend/data/calco.db`.
- **Hidden `.env`:** root and `backend/.env` are gitignored and may still
  contain the old Postgres URL. Recipes must explicitly override; tests run
  both without `.env` and with a stale Postgres `.env`.
- **Persistent view writes:** `just db-shell` opening the dev DB must not
  mutate its schema (`TEMP` views only); migrations/verification assume the
  baseline schema and no extra objects.
- **Personal data leakage:** `import-dev-db` dumps/targets contain real
  personal history. Keep temp files private and cleaned; never commit, never
  use as test fixtures, never run the dev data through a write path.
- **Postgres `calco` safety:** only read-only `pg_dump` and read-only count
  queries may touch `calco`; scratch DB must be named/allowlisted
  `calco_dev_restore`, created only after guards, and dropped in a trap. Do not
  use removed `db-up`/`db-reset` Postgres workflows.
- **Test port/process hygiene:** never bind 3001; use free non-3001 ports and
  isolated process groups; kill only test-owned processes; clean temp
  worktrees/SQLite sidecars in `finally`; verify ports and scratch DBs are gone.
- **Nix package drift:** tests use the dev shell's `sqlite3`/`sqlx`/`just`, not
  host binaries; if the locked nixpkgs changes, re-check whether `uuid`
  extension appears (views remain valid either way) and keep tests runnable.
