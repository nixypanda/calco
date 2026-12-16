# SQLite Switch Phase 3 Test Plan

**Scope:** SQLite encoders (`DbTimestamp` µs sqlx + sea-query glue, Uuid BLOB, JSON TEXT, NaiveDate TEXT, Amount REAL), pool options, `BEGIN IMMEDIATE` write / deferred snapshot reads, engine-specific lock removal, chunk-size assert, engine-sqlite SQL grep check. See `docs/sqlite-switch-execution.md` Phase 3 and `docs/sqlite-switch-plan.md` §1/§3.

**Keep/delete bar (`docs/testing.md`):** each new test below is a regression guard for a storage-format or concurrency contract that cannot be proved by types alone; no trivial restatements, no new lifecycle suites.

**Phase 2 independence:** all new Phase 3 tests are `#[tokio::test]` / `#[test]` inline unit tests using in-memory or temp-file SQLite connections with ad-hoc `CREATE TABLE` statements. They do **not** use `#[sqlx::test]`, `migrations/sqlite`, or the Phase 2 baseline, so they compile and pass before Phase 2 lands.

## Gates

1. `cargo check --all-targets` (default PG) and `cargo check --no-default-features --features engine-sqlite --all-targets` both exit 0. Neither/both feature `compile_error!`s in `src/lib.rs` remain and remain the first error (`--no-default-features`; `--features engine-sqlite` with defaults). Remove only the Phase 3 `engine-sqlite not implemented yet` error.
2. `just test-backend` (PG, full suite) green; existing PG `db/mod.rs`/`amount.rs` tests unchanged or cfg-gated per engine, not weakened.
3. **Golden snapshot on PG unchanged:** `just validation-load`, start PG backend on `calco_validation:3101`, capture into a temp dir, `api_snapshot.py diff ../../data/validation/golden "$TMP"` exit 0 with no output, `just validation-load` to restore; never write `data/validation/` or the dev DB `calco`.
4. **Grep check** (below) clean under `engine-sqlite`.
5. No `.sqlx/` cache, no new migrations, no Phase 4 test-porting.

## SQLite-only tests (no baseline needed)

Place under `#[cfg(all(feature = "engine-sqlite", test))] mod sqlite_tests;` in `backend/src/db/mod.rs` (implementation in `backend/src/db/sqlite_tests.rs`) so one selection runs them all:

```bash
cd backend && cargo test --no-default-features --features engine-sqlite --lib db::
```

Expose the pool constructor from `db/mod.rs` (used by `main.rs`) so pool tests exercise the production options, not a copy.

| Test | Contract asserted |
| --- | --- |
| `timestamp_round_trip_via_sqlx` | `DbTimestamp` bind/decode against `CREATE TABLE t (ts INTEGER NOT NULL) STRICT`: stored `typeof(ts) = 'integer'`, value == `timestamp_micros()`; `Option<DbTimestamp>` Some/NULL; sub-µs input truncates (floor) before storage including pre-1970 negative µs. **Decision:** encoder accepts pre-1970/negative i64 as-is (round-trips exactly; no encoder-side sign check). The baseline's `CHECK (created_at > 0)` is a schema rule and may reject negative writes in the real schema; the encoder test uses a table without that check. |
| `timestamp_sea_query_path_is_integer` (sea-path regression guard) | Build `Query::insert().value("ts", DbTimestamp)` + `Expr::val(ts)` and `Option::<DbTimestamp>::None`, execute via `build_sqlx(QB)`; assert `typeof(ts) = 'integer'` (not `'text'`), stored µs, decode back equal, `None` stored NULL. Also assert `From<DbTimestamp> for Value` yields `Value::BigInt(Some(micros))`, `Nullable::null()` yields `Value::BigInt(None)`, `ValueType::try_from` accepts `BigInt(Some)` and rejects `ChronoDateTimeUtc`/wrong variants. Existing `sea_query_value_type_try_from_truncates` becomes cfg-per-engine (PG keeps `ChronoDateTimeUtc`, sqlite uses `BigInt`). |
| `uuid_encodes_as_16_byte_blob` | sqlx and sea-query binds of `Uuid`, `Option<Uuid>`: `typeof(id) = 'blob'`, `length(id) = 16`, bytes == `uuid.as_bytes()` (big-endian), decode round-trips; NULL for `None`. |
| `json_text_and_date_round_trip` | `sqlx::types::Json<serde_json::Value>` and `Option<...>`: `typeof = 'text'`, `json_valid(raw_payload) = 1`, round-trip equality, NULL for `None`; `NaiveDate` stored as `TEXT 'YYYY-MM-DD'` (`typeof = 'text'`) and round-trips, ordering compares lexicographically. |
| `amount_real_round_trip` | `Amount` stored `typeof = 'real'`, exact f64 bits round-trip (incl. `0.0000003`, `-2.5`, `MAX_ABS`), `Option<Amount>` NULL. |
| `pool_options_apply_to_every_connection` | Using the production pool constructor on a fresh temp file (not `:memory:`, where each connection is a separate DB): file created (`create_if_missing`), pool size >= 5, acquire and hold 5 connections simultaneously, on each assert `PRAGMA foreign_keys = 1`, `journal_mode = wal`, `synchronous = 1` (Normal), `busy_timeout = 5000`. |
| `begin_write_is_begin_immediate` | Two connections on one temp file with a short busy timeout: open `begin_write` on conn A (no statement executed yet); spawn `begin_write` on conn B; assert B has not completed (write lock taken at `BEGIN`, not first write); rollback A; B then succeeds. Fails if `begin_write` is plain deferred `BEGIN`. |
| `begin_read_snapshot_sees_stable_snapshot_under_wal` | On a WAL temp file: open `begin_read_snapshot`, read row count; on another connection `begin_write` insert+commit; reader re-reads inside the same snapshot and still sees the old value, and the writer was not blocked by the reader; reader commits, new read sees the new row. Fails if snapshot uses PG `SET TRANSACTION ...` or starts a write transaction. |
| `upsert_bind_budget_fits_sqlite_variable_limit` | Probe the runtime limit by preparing/executing a bound-parameter statement with the exact upsert bind count (`PRODUCT_UPSERT_CHUNK_SIZE` × 10 binds, plus resolve batch 2×chunk where applicable) and assert success without `SQLITE_ERROR`/too-many-variables; also build and execute the real `product_insert_external_statement` for one full chunk shape or assert all batch constants (`PRODUCT_LOAD_BATCH_SIZE`×1, category pairs 500×2, delete 400+1) fit. Fails if chunk size is raised past the engine limit. No hardcoded compile-option string. Make the product constants `pub(crate)` for this test (or place the test in `product::tests` and add it to the selection). |
| `sqlite_supports_required_syntax` | Assert `sqlite_version()` >= 3.39 (covers `RETURNING` 3.35, `ON CONFLICT` partial-target/`DO UPDATE` 3.24, `IS DISTINCT FROM` 3.39) so the portable SQL in product/import/food-log repos is actually supported. |

Phase 2-baseline-dependent tests (written now only if they compile without the baseline, otherwise Phase 2/4):
- duplicate import-error suppression with equivalent-but-differently-formatted `raw_payload` JSON on SQLite (`docs/sqlite-switch-plan.md` §4) — needs migrated schema, runs once `migrations/sqlite/0001_baseline.sql` exists.
- schema-parity test, `#[sqlx::test]` suites, `product_repo` single-writer concurrency redesign — Phase 2/4.

## Engine-gating decisions

- **`LOCK TABLE`** (`catalog/infra/db/product/mod.rs`): `#[cfg(feature = "engine-postgres")]` around the statement; under sqlite omit it (`begin_write` = `BEGIN IMMEDIATE` serialises writers). **Keep on Postgres**, do not drop: PG concurrency and `product_repo` lock tests depend on it, and `BEGIN IMMEDIATE` does not exist on PG. Add a sqlite-only or grep assertion that it is absent under `engine-sqlite`.
- **`FOR UPDATE`** (`import/infra/db.rs` `lock_pending_job`/`lock_job_status`): same — cfg-gate the `FOR UPDATE` suffix (or branch query), keep on Postgres. Under sqlite the read inside `BEGIN IMMEDIATE` already holds the write lock. Status transitions are covered by Phase 4 repo tests; Phase 3's grep check and the sqlite-gated scan assert no `FOR UPDATE` remains in non-PG-gated code.
- `begin_read_snapshot`: PG keeps `SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY`; sqlite is plain `pool.begin()` (deferred `BEGIN`). `begin_write`: PG plain `begin()`, sqlite `begin_with("BEGIN IMMEDIATE")`.
- Existing `write_transactions_start_through_db_begin_write` scan must allow the sqlite `begin_with` inside `db/mod.rs` only (already excludes `db/mod.rs`); keep it passing on both engines.
- Existing SQL-clock architecture test (`production_code_has_no_sql_clocks`) stays; it already forbids `NOW()` in non-test production code.

## Grep check for Postgres-only SQL under `engine-sqlite`

Implement as a Rust architecture test in `src/lib.rs` gated `#[cfg(feature = "engine-sqlite")]` (runs in `--lib` selection) plus a `just check-backend-sqlite-sql` recipe invoking the same scan so it is callable standalone. Scan `src/` Rust string literals (after stripping comments), and for tokens: `::` type casts (`::text`, `::int`, `::bigint`, `::double precision`, `::timestamptz`, `::uuid`, `::numeric`), `btrim`, `ILIKE`, `~` regex operator (SQL context), `gen_random_uuid`, `FOR UPDATE`, `LOCK TABLE`, `information_schema`, `pg_trgm`, `similarity(`, `string_agg`, `array_agg`, `ARRAY[`, `split_part`, `EXTRACT(EPOCH`, `NULLS LAST` is allowed (SQLite >=3.30). Do not flag `::` in Rust paths (scan string contents, or require SQL-keyword context).

Allowlist:
- lines/blocks inside `#[cfg(feature = "engine-postgres")]` items (including `db/mod.rs` PG encoder impls, PG-only `LOCK TABLE`/`FOR UPDATE` branches, PG-only test modules);
- `#[cfg(test)]` modules in `src/` and all of `backend/tests/` (PG integration suites are ported in Phase 4); allowlist by file list, not blanket silence of `src/`;
- `src/db/mod.rs` PG `Type`/`Encode`/`Decode` impls and PG-only strings under cfg;
- historical docs excluded.

Mutation check (must fail the recipe/test): add `NOW()` or `::text`/`btrim` to a non-cfg-gated query in `journal/food_log/infra/db.rs` (e.g. `SELECT NOW()`); confirm `just check-backend-sqlite-sql` and the sqlite-gated architecture test report that file/line; also temporarily remove the `#[cfg(feature = "engine-postgres")]` on `LOCK TABLE` and confirm it is flagged under `engine-sqlite`. Revert mutations.

## PG side

- `db/mod.rs` PG round-trip tests and `amount.rs` PG tests remain green under default features (`just test-backend`).
- `sea_query_value_type_try_from_truncates` must be cfg-split so default PG still asserts `ChronoDateTimeUtc` and sqlite asserts `BigInt`; do not delete the PG assertions.
- Golden snapshot gate above; no API/wire output changes from Phase 3 (encoders are storage-only, so a diff means a bug).

## Adversarial hazards to verify

- **sqlx SQLite `DateTime<Utc>` default encodes TEXT:** never bind/decode raw `DateTime<Utc>` or `sqlx::types::chrono::DateTime` in queries; grep/architecture test (extend grep check or add a scan) for `DateTime<Utc>` in bind/decode/row contexts outside `DbTimestamp`/domain conversions; row structs use `DbTimestamp`, binds wrap `DbTimestamp::from_datetime`.
- **sea-query `Expr::value(Utc::now())` / `Value::ChronoDateTimeUtc`:** would bypass `DbTimestamp` and bind TEXT; grep `ChronoDateTimeUtc` and raw `Utc::now()` into sea-query values outside `db/mod.rs` PG impls; sea-path test must fail if glue is left on `ChronoDateTimeUtc` (would store `'text'` or fail STRICT).
- **`query_as!`/`query!` macros:** none today; do not introduce (would need `.sqlx` and engine-specific offline metadata).
- **RETURNING/ON CONFLICT/version:** covered by `sqlite_supports_required_syntax`; bundled sqlx SQLite must be >= 3.39 (check `libsqlite3-sys` build; if system SQLite is used, assert at test and startup).
- **Feature unification:** verify `cargo tree --no-default-features --features engine-sqlite -i sqlx-postgres` prints nothing, and `--all-targets` doesn't re-enable PG; dev-dependencies must not enable `sqlx/postgres`/`sea-query/backend-postgres`.
- **In-memory vs file:** pool/PRAGMA/transaction tests need a real temp file; `:memory:` pools create separate databases per connection. Clean up temp files (use tempdir under `/private/var/folders/.../T/opencode` or `std::env::temp_dir()` with unique name, remove on drop).
- **PRAGMA inside transaction:** `foreign_keys` is a no-op inside `BEGIN`; pool options apply it at connect time; test holds distinct connections rather than one sequential connection (SQLite pool may reuse the same connection, hiding missing per-connection options).
- **JSON canonical form:** `serde_json` `preserve_order` stays off; JSON test asserts stored text is compact/sorted and `json_valid`.
- **BLOB length check:** Uuid test asserts `length = 16` and blob bytes, not just `.decode::<Uuid>()` succeeding (TEXT would fail decode but silent `WHERE` mismatches are the risk).

## Phase 4 note: `#[sqlx::test]` SQLite pool settings

`#[sqlx::test]` provisions its SQLite pools with sqlx/SQLite defaults
(`journal_mode=DELETE`, `synchronous=FULL`, default busy timeout), not the
production `connect_pool` settings (`journal_mode=WAL`,
`synchronous=NORMAL`, 5s busy timeout). Tests that assert the production pool
pragmas must use `connect_pool` on a temp file (as
`pool_options_apply_to_every_connection` does), not a `#[sqlx::test]` pool.
Phase 4's engine-aware suites should not assume WAL or production pragmas just
because the test receives a SQLite pool.
