# SQLite Migration, Part 2: The Switch

**Status:** Agreed (to execute after Part 1 is deployed and verified)
**Prerequisite:** `docs/sqlite-pre-switch-plan.md` (Part 1) complete and the
Postgres-first items in `docs/sqlite-switch-blockers.md` DONE (Migration 2
dropped the legacy array columns, `pg_trgm` kept, `eq_any` replaced by
`is_in`, portable CTE upsert, `db::begin_write` seam, JSON decision).
**Goal:** run CalCo on SQLite everywhere (dev, tests, importers, production)
with no Docker and no external database service, preserving all production
data and the public API.

## Principles

1. **Tests are the portability oracle.** The same integration suite passes on
   Postgres and on SQLite before cutover (dual-engine CI during the
   transition).
2. **Rehearse on real data.** The migrator runs repeatedly against a restored
   production dump. Both backends serve the same data and their API responses
   are diffed.
3. **Postgres stays intact until SQLite is verified in production.**
4. **Wire format unchanged.** Ids are UUID strings, timestamps RFC 3339,
   amounts as Part 1 left them.
5. **Single writer.** One backend instance. Writes serialize on SQLite's lock.

## 1. Column encodings (decided)

Fixed up front so the code, the schema, the migrator and the Python tooling
agree.

### Type mapping summary

| Postgres today | Rust today | After Part 1 (still Postgres) | SQLite final | Rust final | JSON wire |
|---|---|---|---|---|---|
| `uuid` (42 cols) e.g. `0198c2e4-7a1b-7c3d-9e2f-112233445566` | `Uuid` | unchanged | `BLOB` 16 bytes, `X'0198C2E47A1B7C3D9E2F112233445566'`, `CHECK (length(id)=16)` | `Uuid` (sqlx native) | unchanged: `"0198c2e4-…"` |
| `timestamptz` (35) e.g. `2026-12-15 09:30:05.123456+00` | `DateTime<Utc>` | unchanged (SQL `NOW()` → bound from Rust; `DbTimestamp` pass-through) | `INTEGER` µs since epoch `1797327005123456` | `DateTime<Utc>` via `DbTimestamp` encode/decode | unchanged (RFC 3339) |
| `date` (3) e.g. `2026-12-15` | `NaiveDate` | unchanged | `TEXT` `'2026-12-15'` + GLOB check | `NaiveDate` | unchanged |
| `numeric` / `NUMERIC(28,12)` (~20) e.g. `52.345` | `Decimal` | `double precision` | `REAL` | `Amount(f64)` | string, ≤6 dp trimmed (was `Decimal` scale) |
| `text[]` `products.categories` e.g. `{dairy,snacks}` | `Vec<String>` | child table `product_categories` rows | same child table | `Vec<Category>` assembled from rows | unchanged |
| `text[]` `staging_products.categories` | `Vec<String>` | child table `staging_product_categories` | same | same | n/a |
| `text[]` `diary_preferences.enabled_meal_slots` | `Vec<String>` | child table `diary_preference_meal_slots` | same | same | unchanged |
| `jsonb` (5 `raw_payload`) | `serde_json::Value` | unchanged | `TEXT` + `json_valid()` | `sqlx::types::Json<T>` | unchanged |
| `integer` / `bigint` / `int` (~14) | `i32` / `i64` | unchanged | `INTEGER` (64-bit) | `i64` (`i32` decodes fine) | unchanged |
| `text` incl. enum-like + `CHECK (x IN …)` (63) | `String` / enums | unchanged | `TEXT`, same CHECKs | unchanged | unchanged |
| `DEFAULT gen_random_uuid()` (4 tables) | app mints `Uuid::new_v4()` | unused | dropped | unchanged | — |
| `DEFAULT NOW()` on `*_at` | — | still present, not relied on | dropped (app binds) | — | — |
| boolean | none today | — | `INTEGER CHECK (x IN (0,1))` if ever added | `bool` | — |

### Baseline: `STRICT` tables everywhere

Every SQLite table is declared `STRICT`. Only `INTEGER`, `REAL`, `TEXT`, `BLOB`
and `ANY` are allowed, and wrong-typed writes **error** instead of being
silently coerced (SQLite's default type affinity). Every encoding below relies
on this.

### UUIDs: `BLOB` (16 bytes), keep UUID values

**Decision:** keep the existing UUID values and store them as 16-byte `BLOB`s.
No integer ids and no id remapping.

```sql
CREATE TABLE products (
    id BLOB NOT NULL PRIMARY KEY CHECK (length(id) = 16),
    user_id BLOB REFERENCES user_profiles(id) CHECK (length(user_id) = 16),
    ...
) STRICT;
```

- **Rust:** sqlx-sqlite encodes `uuid::Uuid` as a 16-byte BLOB natively. No
  adapter code. Id newtypes and the wire format are untouched, so iOS, Elm and
  MCP `format: uuid` keep working.
- **Generation:** the app mints ids (`Uuid::new_v4()`). The SQLite schema has
  no id defaults (verified in Part 1, C2).
- **Data copy:** Postgres `uuid` and the SQLite BLOB are the same 16
  big-endian bytes. The migrator copies bytes (`uuid_send(id)` or
  `uuid.UUID(...).bytes`). FKs need no rewriting.
- **Guards:** `STRICT` rejects a TEXT id written into a BLOB column, and
  `CHECK (length(id) = 16)` rejects wrong-length blobs. That covers writes.
  **Reads remain the risk:** `WHERE id = '0198…'` returns 0 rows with no error.
- **Agent and human ergonomics (required, not optional):**
  - Add a rule to `backend/AGENTS.md`: "ids are 16-byte BLOBs. Never compare
    them to text. Use `X'…'` literals or the helpers below. An empty result
    for a pasted id is a query bug until proven otherwise."
  - `just db-id <uuid>` prints the `X'…'` literal. `just db-shell` opens
    `sqlite3` with an init file that sets a readable mode.
  - Check whether the nixpkgs `sqlite3` CLI ships the `uuid` extension
    (`uuid_str()`/`uuid_blob()`). If it does, use it in docs and the init
    file. If not, generate `*_v` views that expose hyphenated text ids for
    the main tables.
  - Python tooling: one shared helper (`to_db_id(str) -> bytes`,
    `from_db_id(bytes) -> str`) used by every importer query. No inline
    conversions.
- Optional and independent: mint UUIDv7 for new rows (time-ordered, which
  helps B-tree locality). Existing v4 ids are unaffected.

### Timestamps (`timestamptz`, 35 columns): `INTEGER` Unix microseconds (UTC)

**Decision:** `INTEGER` = microseconds since 1970-01-01T00:00:00Z.

- **Why it fits:** every timestamp is an absolute instant. Postgres
  `timestamptz` stores UTC internally, and Rust uses `DateTime<Utc>`
  exclusively (~100 uses, no `NaiveDateTime`/`FixedOffset`/`Local`). An epoch
  integer is inherently UTC, so no zone is stored or lost. Ordering and range
  comparisons are always correct, with no format-width pitfalls.
- **Precision:** Postgres stores µs, and i64 µs holds that exactly (range
  ±292k years). Postgres *rounds* to µs and `timestamp_micros()` *truncates*,
  so `DbTimestamp` truncates to µs on construction. That way the in-memory
  value equals the stored one and round-trip tests stay exact.
- **Rust:** a `DbTimestamp` newtype (or sqlx `Encode`/`Decode` impl) using
  `dt.timestamp_micros()` / `DateTime::from_timestamp_micros()`. sqlx-sqlite's
  default `DateTime` encoding is TEXT, so this custom impl is required.
- **sea-query glue:** switching only the sqlx impls is not enough. The
  sea-query glue in `backend/src/db/mod.rs` (`From<DbTimestamp> for Value`,
  `Nullable`, `ValueType`) currently maps to `Value::ChronoDateTimeUtc`, which
  `sea-query-sqlx` binds through sqlx-sqlite's TEXT datetime encoding and
  fails against `STRICT` INTEGER columns. Under `engine-sqlite` it must yield
  `i64` microseconds (`Value::BigInt`) and decode matching integers; update
  the `db/mod.rs` and `db/sqlite_tests.rs` sea-query tests for the engine-specific value variant.
- **Schema:** `created_at INTEGER NOT NULL CHECK (created_at > 0)` in STRICT
  tables. No SQL-side clocks: no `DEFAULT`, no `unixepoch()` in queries. The
  app always binds `Utc::now()` (Part 1, C1). `DbTimestamp` already exists
  (Part 1, C3); only its sqlx impls and the sea-query glue change here.
- **Local time stays out of these columns.** "Today" for goals is computed in
  Rust (`journal/goals/app.rs`, `chrono_tz`). `log_date` (the user's calendar
  day) and `device_timezone` stay TEXT.
- **Migrator:** `(extract(epoch FROM ts) * 1000000)::bigint`. `extract`
  returns exact `numeric` on PG 14+, and this project is on 16.
- **Agent and human ergonomics:** `WHERE created_at > '2026-12-01'` silently
  returns 0 rows, because in SQLite every INTEGER sorts below every TEXT. Add
  to `backend/AGENTS.md`: "timestamps are µs since epoch; read with
  `datetime(x/1e6,'unixepoch','subsec')`, filter with
  `unixepoch('2026-12-01','subsec')*1000000`." Also add helper views or a
  `just db-ts` recipe alongside the BLOB-id helpers.

### Dates (`date`, `log_date` etc.): `TEXT` `YYYY-MM-DD`

sqlx's `NaiveDate` encoding is already fixed-width and sorts correctly. Add
`CHECK (log_date GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]')`.
Timezone semantics don't change: the app computes `log_date` from
`device_timezone` in Rust.

### Decimals: `REAL`

Done in Part 1, Step A (`Amount(f64)`). REAL in a STRICT table rejects text writes.
The canonical string format applies only on the wire.

### `jsonb` (5 `raw_payload` columns): `TEXT` via `sqlx::types::Json<T>`

`CHECK (json_valid(raw_payload))`. `serde_json`'s `preserve_order` feature is
off in the dependency tree, so app writes are already canonical (sorted keys,
compact), and duplicate-error suppression in
`backend/src/import/infra/db.rs:417-431` is consistent among rows the app
writes. The only risk is an import in flight across the cutover: its earlier
rows come from Postgres `jsonb::text` (key order and whitespace preserved).
Mitigation: the migrator re-serialises every `raw_payload` through
`serde_json::Value` (and the runbook requires no running imports at cutover).
Keep a regression test covering duplicate import errors with differently
formatted but equivalent JSON payloads on SQLite.

### Integers, enums and text

- `integer`/`bigint` → `INTEGER` (64-bit). `COUNT(*)` decodes as `i64`, as
  today.
- Enum-like text columns keep their `CHECK (x IN (...))` constraints verbatim.
- There are no boolean columns today. If one is added, use `INTEGER CHECK (x
  IN (0,1))`.
- Case: SQLite's `lower()` and `LIKE` are ASCII-only, and `LIKE` is
  case-*insensitive* by default (it's case-sensitive in Postgres). The Rust
  code currently uses neither. Keep case folding and matching in Rust/Python
  and don't introduce `LIKE` in SQL.

### Constraints and transactions

- FKs: `PRAGMA foreign_keys = ON` on every connection (sqlx's
  `SqliteConnectOptions` enables it by default; assert it in a test).
  `ON DELETE CASCADE / SET NULL` behave the same.
- Partial unique indexes (`identities_single_admin_idx`, food-log idempotency)
  are supported as-is.
- Transactions: every write transaction already starts via `db::begin_write`
  (`backend/src/db/mod.rs`). Part 2 flips it to
  `pool.begin_with("BEGIN IMMEDIATE")` so the write lock is taken up front (a
  deferred transaction that reads then writes can fail with `SQLITE_BUSY` in
  WAL mode even with `busy_timeout`). `db::begin_read_snapshot`
  (`backend/src/db/mod.rs`) needs a SQLite equivalent: a plain deferred `BEGIN`,
  which gives snapshot isolation in WAL; drop the Postgres `SET TRANSACTION
  ISOLATION LEVEL REPEATABLE READ, READ ONLY`. Drop `LOCK TABLE`
  (`catalog/infra/db/product/mod.rs`) and `SELECT ... FOR UPDATE`
  (`import/infra/db.rs:383,403`) rather than converting them, since
  `BEGIN IMMEDIATE` already serialises writers. That is the chosen concurrency
  model, not a dedicated writer connection. See section 3.
- `PRAGMA foreign_keys = OFF` must be set on a dedicated connection before
  `BEGIN` for the migrator load; setting it inside a transaction is a no-op.
- `NOT VALID` / `VALIDATE CONSTRAINT` are irrelevant: the SQLite schema is
  written fresh with all constraints.

---

## 2. Schema

Array columns, `eq_any` and the portable CTE upsert are already done on
Postgres; see `docs/sqlite-switch-blockers.md`.

- [ ] Move existing migrations to `backend/migrations/postgres/` (content
      unchanged, so sqlx checksums stay valid) and update Nix packaging
      (`nix/backend.nix`) and `justfile` paths.
- [ ] Write `backend/migrations/sqlite/0001_baseline.sql`: the **final**
      schema (state after all Postgres migrations plus Part 1), not a replay
      of history.
  - Every table `STRICT`. Encodings per section 1: `BLOB` ids with
    `length = 16`, `INTEGER` µs timestamps with `> 0`, `TEXT` dates with
    GLOB, `REAL` amounts, `TEXT` JSON with `json_valid`.
  - All CHECK constraints carried over verbatim where expressible (enum
    `IN (...)`, `> 0`, `>= 0`, origin consistency, etc.), translating
    functions: `char_length` → `length`, `btrim` → `trim`,
    `cardinality`/`<@` gone with the Part 1 child tables. Partial unique
    indexes (`identities_single_admin_idx`, food-log idempotency) as-is.
  - Translate the Postgres-only CHECK expressions:
    `request_fingerprint ~ '^[0-9a-f]{64}$'` becomes
    `length(request_fingerprint) = 64 AND request_fingerprint NOT GLOB
    '*[^0-9a-f]*'`; `(item_product_id IS NOT NULL)::INT` in
    `exactly_one_item` becomes SQLite boolean/integer arithmetic or `CASE`.
  - Seed `units` and `nutrients` with explicit deterministic UUID BLOB rows
    (or seed them at startup). Postgres
    `backend/migrations/postgres/20260531000000_initial_schema.sql` seeds them and
    nutrient ids rely on `gen_random_uuid()`; SQLite has no id defaults.
    Verify `CatalogModule::build` and nutrient resolution work on a fresh
    SQLite file.
  - FKs with the same `ON DELETE CASCADE / SET NULL` semantics. Don't tighten
    (lax FKs stay lax).
  - Do not create on SQLite: `pg_trgm` and the trigram indexes (deliberately
    kept on Postgres; see `docs/sqlite-switch-blockers.md`), GIN indexes,
    `gen_random_uuid()`/`NOW()` defaults, `NOT VALID` steps.
- [ ] A schema-parity test: list tables, columns, NOT NULLs, indexes and FKs
      from both engines (information_schema vs `pragma_table_info`/
      `pragma_index_list`/`pragma_foreign_key_list`) and diff them against an
      explicit allowlist of intended differences.

## 3. Backend: driver, encoders, engine-specific SQL

- [ ] Cargo features `engine-postgres` (default until cutover) and
      `engine-sqlite`: sqlx `postgres`/`sqlite`, sea-query
      `backend-postgres`/`backend-sqlite`, `sea-query-sqlx` likewise. `src/db/mod.rs`
      (Part 1, C4) picks the aliases by feature.
- [ ] Encoders behind the feature:
  - `DbTimestamp` → `i64` µs (`timestamp_micros`/`from_timestamp_micros`).
    Change the `backend/src/db/mod.rs` sea-query glue too
    (`From<DbTimestamp> for Value` → `Value::BigInt`, matching `Nullable`
    and `ValueType` decode).
  - `Uuid` → native BLOB (no code). Assert in a test that the stored type is
    `blob` and the length is 16.
  - `Amount` → `REAL` (transparent `f64`, no change).
  - JSON → `TEXT` via `sqlx::types::Json<T>`.
  - `NaiveDate` → sqlx default `TEXT`.
- [ ] Pool (`SqliteConnectOptions`): production uses
      `connect_with(SqliteConnectOptions)` with `create_if_missing(true)`,
      `foreign_keys(true)`, `journal_mode(Wal)`, `synchronous(Normal)`,
      `busy_timeout(5s)` (`backend/src/main.rs:18-20` uses
      `max_connections(5)`; under `#[sqlx::test]` SQLite allows up to 1000
      connections). Test that `PRAGMA foreign_keys` is on for every pooled
      connection.
- [ ] Remaining engine-specific SQL:
  - Flip `db::begin_write` (`backend/src/db/mod.rs`) to
    `pool.begin_with("BEGIN IMMEDIATE")` on SQLite; every write transaction
    (including the read-then-write import ones in `import/infra/db.rs`)
    already goes through it, so this covers all of them. Drop
    `LOCK TABLE ... SHARE ROW EXCLUSIVE` in the catalog upsert
    (`catalog/infra/db/product/mod.rs`) and `SELECT ... FOR UPDATE`
    (`import/infra/db.rs:383,403`); `BEGIN IMMEDIATE` already serialises
    writers.
  - Give `db::begin_read_snapshot` (`backend/src/db/mod.rs`) a SQLite equivalent:
    a plain deferred `BEGIN`, which gives snapshot isolation in WAL mode.
  - `ON CONFLICT ... DO UPDATE` and `RETURNING`: supported by SQLite
    (≥3.24/3.35). Keep, but check `EXCLUDED.` usage compiles via
    sea-query/raw SQL on both.
  - Assert `SQLITE_MAX_VARIABLE_NUMBER` under `engine-sqlite` and
    derive/validate `PRODUCT_UPSERT_CHUNK_SIZE`
    (`catalog/infra/db/product/mod.rs`) against it.
  - Grep for any remaining `::type` casts, `btrim`, `NOW()` and Postgres-only
    functions. Make the grep a CI check under `engine-sqlite`.
- [x] Rename `infra/pg` modules → `infra/db` (mechanical, separate commit).
- [ ] Error mapping: food-log idempotency
      (`journal/food_log/infra/db.rs:232`) detects a duplicate via SQLSTATE
      `23505` **and** `constraint() == "food_logs_user_idempotency_key_idx"`.
      SQLite reports `SQLITE_CONSTRAINT_UNIQUE` (2067) but **no constraint
      name**; the message lists columns instead (`UNIQUE constraint failed:
      food_logs.user_id, food_logs.idempotency_key`). Use
      `INSERT ... ON CONFLICT (user_id, idempotency_key) WHERE
      idempotency_key IS NOT NULL DO NOTHING RETURNING id` (the index is
      partial, so the conflict target repeats its predicate) and treat "no
      row" as a duplicate. That works on both engines; it's done in Part 1, C5.
      Grep for any other `.code()`/`constraint()` checks.

## 4. Tests

- [ ] Make every `#[sqlx::test]` (146 uses) work on SQLite: sqlx creates a
      fresh database per test. Point `migrations = "migrations/sqlite"` (or
      `migrations/postgres` under `engine-postgres`) by feature with a wrapper
      macro or `cfg_attr`.
- [ ] Make the Postgres-specific tests engine-aware (portable queries where
      possible, `cfg`-gated engine-specific assertions where not):
  - `backend/tests/suites/db_seams.rs` (`information_schema`, `ALTER TABLE
    ... DROP DEFAULT`)
  - inline tests in `backend/src/shared/amount.rs` (`information_schema`,
    `$1::double precision`, `SELECT 'NaN'::double precision`)
  - `backend/tests/suites/array_child_tables.rs` (`information_schema`
    catalog queries asserting legacy columns/GIN index are absent; port to
    SQLite `pragma_*`)
  - `backend/tests/suites/product_repo.rs` (`LOCK TABLE`, `LIKE`)
- [ ] Add a SQLite regression test for duplicate import-error suppression
      with differently formatted but equivalent `raw_payload` JSON.
- [ ] `tests/common/mod.rs` uses `DbPool` (already aliased in Part 1).
- [ ] Redesign the Postgres-specific concurrency test in
      `tests/suites/product_repo.rs:381` (`LOCK TABLE`) around the
      single-writer model (`BEGIN IMMEDIATE`, not a dedicated writer):
      concurrent upserts serialize and counts stay correct. Add concurrency
      tests proving concurrent HTTP writes serialize cleanly on SQLite (no
      `SQLITE_BUSY` flakes) and keep write transactions free of network I/O
      awaits.
- [ ] CI runs the full backend suite twice: `--features engine-postgres` and
      `--no-default-features --features engine-sqlite` (there is no CI
      workflow configuration in the repo today). The full suite must pass on
      both engines before cutover, not a reduced subset.
- [ ] `just test-backend` on SQLite needs no running service.

## 5. Python tooling

- [ ] Port more than "2 files + harness": `tools/importers/tests/harness.py`
      (`psql`, database creation/drop, snapshot SQL),
      `tools/importers/tests/test_import_pipeline.py` (casts (`::text`,
      `::int`), `string_agg`), and
      `tools/importers/personal-data/src/steps/generate_food_match_review.py`
      (`psql`, `similarity()`, `ILIKE`, `json_agg`) all need SQLite/rapidfuzz
      rewrites.
- [ ] One shared helper module: `to_db_id(str) -> bytes`,
      `from_db_id(bytes) -> str`, `to_db_ts(datetime) -> int`,
      `from_db_ts(int) -> datetime`. No inline conversions anywhere.
- [ ] Importer fuzzy matching: `similarity()`/`%` → `rapidfuzz` (already a
      dependency); keep the documented thresholds (`>= 0.18` candidate, 0.3).
- [ ] Harness: throwaway Postgres databases → temp SQLite files. Snapshots
      format ids/timestamps via the helpers so they stay human-readable.
- [ ] Archive or remove the Part 1 Postgres verification scripts/tests
      (`tools/verify_float8_migration.py`, `tools/tests/...`) when no longer
      needed. (`tools/verify_array_backfill.py` and its test are already
      deleted; recoverable at commit `d08bbabe`.)
- [ ] `just test-importers-e2e` green.

## 6. Dev setup (no Docker)

- [ ] Dev DB file `data/calco.db` (gitignored, along with `-wal`/`-shm`).
      `DATABASE_URL=sqlite://data/calco.db?mode=rwc`.
- [ ] `justfile`:
  - `db-up`/`db-wait`/`db-down` removed. `dev` no longer starts a database.
  - `db-reset`: delete the file, then `migrate-backend`.
  - `migrate-backend`: `sqlx migrate run --source backend/migrations/sqlite`.
  - `db-shell`: `sqlite3 -init tools/sqlite/shell-init.sql data/calco.db`
    (`.headers on`, `.mode box`, helper views).
  - `db-id <uuid>` → prints `X'…'`. `db-ts <rfc3339>` → prints µs, and the
    reverse.
- [ ] Check whether nixpkgs `sqlite3` ships the `uuid` extension
      (`uuid_str`/`uuid_blob`). Use it in `shell-init.sql` if so; otherwise
      define `*_v` views with hyphenated ids and formatted timestamps for the
      main tables.
- [ ] `flake.nix`: add `sqlite` (CLI); `sqlx-cli` with the `sqlite` feature;
      drop the Postgres client if unused.
- [ ] Delete `docker-compose.yml`.
- [ ] `backend/AGENTS.md` rules:
  - ids are 16-byte BLOBs; use `X'…'`/`just db-id`; an empty result for a
    pasted id is a query bug until proven otherwise.
  - timestamps are µs since epoch; read with
    `datetime(x/1e6,'unixepoch','subsec')`, filter with
    `unixepoch('…','subsec')*1000000`.
  - single writer; never hold a write transaction across an `await` on
    network I/O.

## 7. Migrator (one-off, Postgres → SQLite)

- [ ] Input: a **restored and fully migrated** Postgres (restore the dump →
      `sqlx migrate run` with the Postgres migrations → export). Old dumps
      predate later migrations (e.g. `calco-production-pre-off-*.dump` still
      has `products.serving_size_g`).
- [ ] Output: a fresh SQLite file created from `migrations/sqlite`. Re-runnable
      and deterministic (always a new file). Apply `migrations/sqlite` through
      sqlx so the file carries a matching `_sqlx_migrations` table; otherwise
      the production migrate oneshot tries to re-run `0001_baseline.sql`.
- [ ] Per-table copy in FK order inside one transaction. Set `PRAGMA
      foreign_keys=OFF` on a dedicated connection before `BEGIN` (setting it
      inside a transaction is a no-op), then `PRAGMA foreign_key_check` (must
      be empty) and `PRAGMA integrity_check`.
- [ ] Conversions:
  - `uuid` → 16 bytes (`uuid_send(id)` or `UUID(...).bytes`). Ids are
    unchanged, so there's no remapping.
  - `timestamptz` → `(extract(epoch FROM ts) * 1000000)::bigint`.
  - `double precision` → REAL as is. `date` → `'YYYY-MM-DD'`. `jsonb` →
    `::text`, then re-serialise every `raw_payload` through
    `serde_json::Value` so stored JSON is canonical compact sorted-key text
    (the in-flight-import mitigation for duplicate-error equality; see
    `docs/sqlite-switch-blockers.md`). The runbook also requires no running
    imports at cutover.
  - Child tables (Part 1) copy straight across.
- [ ] Verification report: row counts per table; per-table checksum over a
      canonical rendering (ids hyphenated, timestamps RFC 3339, amounts ≤6 dp)
      equal on both sides; spot-check of the largest/smallest amounts.
- [ ] **API diff:** run the backend on Postgres and on the migrated SQLite
      file side by side and diff JSON for a fixed request list (search
      queries incl. category filters, diary days, history, goals, meals,
      nutrition details, MCP tool calls). Must be identical.
- [ ] Rehearse against the latest prod dump until clean. Keep the script in
      `tools/` until cleanup.

## 8. Production (Nix module)

- [ ] `nix/module.nix`:
  - `StateDirectory = "calco"` → `/var/lib/calco/calco.db`.
    `ReadWritePaths` covers the dir (db, `-wal`, `-shm`) under
    `ProtectSystem=strict`.
  - The migrate oneshot runs `sqlx migrate run` against
    `sqlite:///var/lib/calco/calco.db` before the backend starts.
  - Backups: a systemd timer running
    `sqlite3 calco.db ".backup /var/backup/calco/calco-$(date).db"` + zstd +
    retention, replacing `services.postgresqlBackup`. Optional: litestream
    for continuous replication.
  - Remove `services.postgresql` from the module only in cleanup (section
    10). During the rollback window the host keeps Postgres data untouched.
- [ ] Extend the module's VM test (`nix/module-test.nix`) beyond evaluation:
      service starts, migrates, serves, and the backup timer produces a
      restorable file.
- [ ] `docs/deployment.md`: SQLite setup, backup and restore (copy the file
      back, with the service stopped).

## 9. Cutover runbook

1. Announce a short maintenance window. Stop `calco-backend` (freezes writes
   and stops any running imports).
2. `pg_dump` production plus capture `_sqlx_migrations`. Keep the Postgres
   data directory as is.
3. Restore the dump into a separately named database (e.g.
   `calco_prod_restore`; the migrator refuses any source named `calco`) and
   run `tools/sqlite_switch/migrate.py migrate --allow-source-database
   calco_prod_restore` → `calco.db`; the verification report must be clean.
4. Deploy the SQLite build and module, and place `calco.db` in
   `/var/lib/calco/`.
5. Start. Smoke test: login, search, log food, diary, history, goals, MCP
   tool call, iOS app.
6. Take an immediate `.backup`, confirm the timer works.

**Migration deploy order:** Migration 2
(`backend/migrations/postgres/20261217000000_drop_legacy_array_columns.sql`) is
irreversible and closes the Part 1 rollback window. The Nix migrate oneshot
runs before the backend restarts, so the window should be nil, but note: if
the old binary is still running after Migration 2 applies, its writes to the
dropped columns fail until it restarts. Keep the migrate step and backend
restart together.

**Rollback** (any time during the window, e.g. 2–4 weeks): stop the backend,
redeploy the Postgres build and module, start. Writes made on SQLite after
cutover are lost unless back-ported, so decide quickly and keep the window
short.

## 10. Cleanup (after the rollback window)

- [ ] Remove the `engine-postgres` feature, Postgres encoders and
      Postgres-only tests. Single-engine CI.
- [ ] Remove `services.postgresql` from the module. Archive
      `migrations/postgres/` (or delete; git keeps history).
- [ ] Remove the migrator and any `psql` leftovers.
- [ ] Update README, root and backend `AGENTS.md` ("Database: SQLite file …;
      no Docker"), `docs/local-development.md`, `docs/testing.md`,
      `docs/backend.md`, `docs/architecture.md`, `docs/qa-runbook.md`.

## Definition of done

- `just dev` and `just test` run with no Docker and no database service.
- Backend suite green on SQLite. The same suite was green on Postgres before
  cutover.
- `just test-importers-e2e` green on SQLite.
- Production runs from `/var/lib/calco/calco.db` with nightly verified
  backups, and the restore procedure is documented and tested once.
- No client changes: web, iOS and MCP schemas unchanged.
