# SQLite Switch Phase 4 Test Plan

**Scope:** make the **full** backend suite pass with unchanged meaning on both engines: `cargo test` (default `engine-postgres`, PG) and `--no-default-features --features engine-sqlite` with no running DB service. See `docs/sqlite-switch-execution.md` Phase 4 and `docs/sqlite-switch-plan.md` §1/§3/§4.

## Gates and invariants

- **Baseline:** before edits record sorted test lists per target and engine: `cargo test --lib -- --list`, `cargo test --test all -- --list`, `cargo test --test journal_error_http -- --list`. Prompt floor is 432 lib / 108 all / 8 journal_error_http; measured on `fb48772f`, `--lib` lists 436 — freeze the actual HEAD lists as authoritative. PG counts must not drop. SQLite runs the same tests as PG except entries in `backend/engine-test-allowlist.tsv` (columns: exact test path, engine, justification, counterpart test). New tests pass on both engines; a one-engine test needs an allowlist entry and a meaningful counterpart where meaningful.
- **No hiding failures:** no `#[ignore]`, no blanket `cfg` around tests/modules/functions, no deleting tests, no weakening assertions (e.g. replacing domain-variant/constraint checks with `is_err()`), no test retry swallowing `SQLITE_BUSY`, no asserting the other engine's behavior. Engine-branched tests must assert the engine's real behavior (types, errors, ordering). Failures revealing production bugs are fixed in production code with the test kept strict; add a parity test if coverage was missing.
- **Silent-skip detection:** add `just check-engine-test-parity` (script/recipe) running `cargo test <target> -- --list` for both feature sets and all three targets; sort names, diff PG vs SQLite, fail on unallowlisted differences or stale allowlist entries; also grep-gate `#[ignore]` and `cfg(engine-*)` on test items/modules.
- **Allowlist:** PG-only: `suites::migration2_guard::migration2_guard_rejects_array_child_divergence_and_drops_columns_on_parity` (tests PG Migration 2's DDL guard; SQLite baseline never had legacy array columns; counterpart is ported `migration2_child_tables_exist_and_legacy_columns_are_absent` + schema parity). SQLite-only: exactly 10 `db::sqlite_tests::*` encoder/pool/tx tests (counterpart PG `db::tests`/`shared::amount::tests` round-trip tests), 8 `architecture_tests::sqlite_sql_scan::*` scanner tests, and new `sqlite_test_pool_foreign_keys_enabled` (counterpart FK/cascade tests + `pool_options_apply_to_every_connection`). Enumerate exact paths in the file.
- **Schema changes:** any change to `backend/migrations/sqlite/0001_baseline.sql` (or a new migration) must be reported explicitly, not silently made to pass a test: the Phase 5 migrator and Phase 2 parity allowlist depend on the baseline. No `.sqlx/` cache, no `query!` macros.

## Per-engine `#[sqlx::test]` migrations

- Replace all 148 `#[sqlx::test(migrations = "migrations/postgres")]` occurrences (35 inline `src`, 113 integration/error suites) with a wrapper macro or two mutually exclusive `cfg_attr`s selecting `migrations/postgres` under `engine-postgres` and `migrations/sqlite` under `engine-sqlite`; use the same mechanism for unit and integration tests and verify sqlx 0.9 expansion on both.
- Keep `migrations = false`: the two `db/mod.rs` inline tests become engine-agnostic (remove PG cfg; no schema needed); `migration2_guard` stays PG-only.
- `#[sqlx::test]` SQLite pools use sqlx/SQLite defaults (`journal_mode=DELETE`, `synchronous=FULL`, default busy timeout, `foreign_keys=ON`), **not** production `connect_pool` pragmas. Generic suites must not assume WAL/production pragmas; concurrency tests use the production file pool below.

## Remove Phase 3 gating and port existing tests

- Remove `#[cfg(all(feature = "engine-postgres", test))]` from test modules in `auth/infra/db/{api_key_repo,identity_repo,session_repo,user_profile_repo}.rs`, `journal/{food_log,goals,meal}/infra/db.rs`, `catalog/infra/db/product/mod.rs` (`mod tests;`), and `#[cfg(feature = "engine-postgres")]` from the 4 `shared/amount.rs` tests, 2 `db/mod.rs` tests, and 2 `product_repo.rs` tests. Production cfg gates for PG encoders/`LOCK TABLE`/`FOR UPDATE` stay.
- `tests/suites/db_seams.rs`: per-engine defaults introspection. PG keeps 21 clock/uuid + 3 benign defaults and drops clock/uuid via `ALTER TABLE ... DROP DEFAULT`; SQLite queries `sqlite_master` + `pragma_table_info`, asserts only the 3 benign defaults and zero clock/uuid defaults (real baseline behavior; no DROP available), then runs the same HTTP flows.
- `src/shared/amount.rs`: per-engine casts/schema checks. PG keeps `information_schema`/`::double precision` and NaN/Inf/-0 casts; SQLite uses `pragma_table_info` (declared `REAL`, `notnull`, 14 amount columns) and SQLite's real non-finite/negative-zero decode behavior. SQLite inserts supply explicit id/timestamps/required columns; keep exact f64-bit assertions.
- `src/db/mod.rs` inline tests: un-gate; per-engine round-trip SQL (`$1::timestamptz` vs SQLite `$1`/STRICT table), asserting µs truncation/pre-epoch/sea-query path on both.
- `tests/suites/array_child_tables.rs`: per-engine catalog helper (PG `information_schema`/`pg_indexes`; SQLite `sqlite_master`/`pragma_table_info`/`pragma_index_list`); assert child tables exist, legacy columns absent, category index exists, GIN index absent; constraints/cascades stay portable.
- `tests/suites/product_repo.rs`: un-gate both tests; replace `ANY($1)` with portable bound `IN`/`QueryBuilder` or Rust-side set checks; replace `LIKE` with Rust prefix filtering. Redesign the `LOCK TABLE` test as `external_upsert_serializes_with_competing_writer_and_allows_reads`: hold `db::begin_write` writing `products`, spawn an upsert and assert it waits, assert ordinary reads succeed, release blocker, assert upsert completes with correct counts (PG lock + SQLite single-writer `BEGIN IMMEDIATE`).
- `deterministic_ordering.rs`: bind `NaiveDate` instead of `DATE '2026-06-01'`. `is_in_batching.rs`: replace `generate_series`/`gen_random_uuid`/`split_part`/`::int`/`DATE '...'` with Rust-generated ids/dates/values and portable bound inserts; keep all 4 batch-boundary tests.
- `product_lifecycle.rs`: replace SQLSTATE `"23514"` assertion with `DatabaseError::is_check_violation()` (real both engines). `migration2_guard.rs`: `#[cfg(feature = "engine-postgres")]` module gate (allowlisted), keep `sqlx::migrate!("migrations/postgres")`.
- All seeds bind explicit ids/timestamps (`DbTimestamp`), never rely on PG defaults or SQL clocks; no PG-only SQL tokens in non-allowlisted tests.

## New tests (names and what they prove)

| Test | Location / engines | Proof |
| --- | --- | --- |
| `duplicate_import_errors_suppressed_for_equivalent_raw_payload_json` | `tests/suites/import_lifecycle.rs`, both | Seed a stored `import_errors` row with non-canonical JSON text (raw SQL: SQLite TEXT; PG `::jsonb`), then stage the same error via repo/HTTP with a semantically equal `serde_json::Value` differing in key order/whitespace/nesting; assert one row. A genuinely different payload inserts a second. Current `raw_payload IS NOT DISTINCT FROM $5` compares TEXT on SQLite: fix production `import/infra/db.rs` to compare semantic JSON on both engines. |
| `sqlite_test_pool_foreign_keys_enabled` | `array_child_tables.rs` or `db_seams.rs`, SQLite-only allowlisted | `#[sqlx::test(migrations = "migrations/sqlite")]`; acquire/hold multiple pooled connections, assert `PRAGMA foreign_keys = 1` on each; orphan insert fails FK. Proves the pool used by all suites enforces FKs. |
| `concurrent_http_keyed_log_writes_serialize_without_busy_errors` | new `tests/suites/http_concurrency.rs`, same name both | Barrier + JoinSet parallel in-process HTTP writes on multi-thread runtime: same idempotency key gives one CREATED, rest replay OK; conflicting-payload race gives CREATED+CONFLICT(409); no 5xx/`SQLITE_BUSY`; one DB row. |
| `concurrent_http_distinct_writes_all_persist` | same suite, both | Parallel distinct HTTP writes (custom foods, logs, import stage/commit) all succeed with exact row counts and no 5xx/`SQLITE_BUSY`, proving pool-wide serialization. |
| `concurrent_http_reads_succeed_while_writer_holds_lock` | same suite, both | Hold a `begin_write` transaction uncommitted; GET through router succeeds within timeout (WAL/MVCC); commit then verify visibility. |
| `constraint_violations_classify_identically_on_both_engines` | new `tests/suites/error_mapping.rs`, both | Raw unique/FK/CHECK violations against real schema assert `DatabaseError::is_unique_violation`/`is_foreign_key_violation`/`is_check_violation` classification and no surviving failed rows. |
| `idempotency_fk_and_check_errors_map_to_same_domain_errors_on_both_engines` | same file, both | Repository/HTTP failures map to same domain variants both: duplicate key -> `JournalError::DuplicateIdempotencyKey`, FK -> `JournalError::Database`/`AuthError::Database`, duplicate identity/admin -> `AuthError::UsernameTaken`/`AdminAlreadyExists`, PK collision -> `CatalogError::Database`, CHECK -> `is_check_violation`; ungated existing repo tests remain parity guards. |

**SQLite concurrency pool decision:** these HTTP concurrency tests must not use the default `#[sqlx::test]` SQLite pool. On SQLite each test creates a unique temp file URL, opens it with `calco_backend::db::connect_pool` (production WAL, NORMAL, 5s busy timeout, max_connections=5), runs `sqlx::migrate!("migrations/sqlite").run(&pool)`, and builds the router; close pool and remove `.db`/`-wal`/`-shm` in a drop guard. On PG the same test name uses `#[sqlx::test(migrations = "migrations/postgres")]` injected pool and shared body helper. If `SQLITE_BUSY`/locking failures appear, fix production (`begin_write`/pool/busy timeout), never retries/sleeps in tests.

## Recipes

- `just test-backend-pg`: `cargo test --manifest-path backend/Cargo.toml --locked` (default `engine-postgres`; requires `just db-up && just db-wait`).
- `just test-backend-sqlite`: `cargo test --manifest-path backend/Cargo.toml --locked --no-default-features --features engine-sqlite`; must pass with PG stopped and no `DATABASE_URL`/service (acceptance run with `just db-down` / unset `DATABASE_URL`).
- `just test-backend`: run PG then SQLite sequentially (never parallel against the PG cluster; makes `just test` and `check-backend` cover both). Update `docs/testing.md` recipe notes. Add `just check-engine-test-parity` from the gates.

## Likely SQLite failures -> fix production code, add tests

- **JSON `raw_payload` equality:** TEXT vs PG jsonb semantic equality (import-error dedup); fix production comparison/canonicalization, keep regression test.
- **Case sensitivity:** SQLite `LIKE` is ASCII-case-insensitive and `lower()` ASCII-only; PG differs. Keep matching/ranking in Rust; if case/Unicode divergence appears, fix production and add a case/Unicode search test both engines; do not introduce `LIKE`/`lower()` in SQL.
- **NULL ordering/collation:** PG ASC defaults NULLS LAST, SQLite NULLS FIRST; text collations differ. Make nullable sorts explicit (`NULLS LAST/FIRST`, both >=3.30) or sort in Rust; preserve deterministic tie-breakers.
- **Floats:** SQLite REAL/STRICT and integer/real rules; avoid integer division in SQL, preserve exact f64 bits, keep wire formatting in Rust (`Amount`).
- **Datetimes:** only `DbTimestamp` (integer µs) binds/decodes; no raw chrono values, SQL clocks, or `DATE '...'`; comparisons/aggregates (`MAX(created_at)`) must decode both engines.
- **`RETURNING`/`ON CONFLICT`:** verify no-row duplicate detection and `rows_affected` semantics (`DO NOTHING` vs insert count, CTE `UPDATE ... RETURNING` only changed rows) on SQLite; fix production SQL if different.
- **Constraint/error mapping:** SQLite reports no constraint name; idempotency `DO NOTHING RETURNING` and identity re-read mapping must yield same domain errors; CHECK/FK classification uses sqlx predicates, not SQLSTATE strings.
- **FKs/defaults:** `PRAGMA foreign_keys=ON` in test and production pools; STRICT rejects wrong types; only 3 benign schema defaults may exist and code must bind every id/timestamp.

## Adversarial hazards

- Macro/cfg_attr typo silently dropping a test on one engine; parity `--list` diff and count check catch it; inspect expansion once.
- Over-broad cfg hiding a failing suite; only `migration2_guard` and allowlisted SQLite-only tests may be single-engine; `#[ignore]` forbidden.
- Test seeding relying on PG defaults, SQL clocks, `DATE '...'`, arrays, casts, `ANY`, `generate_series`, `gen_random_uuid`, information_schema, or SQLSTATE.
- `:memory:` pools create separate DBs per connection; file tests need unique temp paths, WAL/SHM cleanup, pool close before delete, and multi-thread runtime to expose races.
- SQLite default test pool is DELETE/FULL (not WAL/production connection cap); generic `#[sqlx::test]` tests do not prove production concurrency.
- Write transactions must stay free of network I/O awaits (single writer); audit `begin_write` call sites/scan; no retry loops masking lock misuse.
- Never weaken float/timestamp/order/error assertions or normalize seed data to hide SQLite behavior; never bind canonical JSON in the dedup seed (raw SQL seed is required).
- Any baseline schema change or production fix changing PG behavior must be reported; keep PG full suite green and rerun schema parity if baseline touched.
