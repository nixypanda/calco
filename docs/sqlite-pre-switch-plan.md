# SQLite Migration, Part 1: Pre-Switch Changes (on Postgres)

**Status:** Agreed
**Scope:** Engine-neutral refactors shipped and verified on PostgreSQL before
the engine switch. Part 2 is `docs/sqlite-switch-plan.md`, which also holds the
final SQLite column encodings these steps are designed around.
**Replaces:** `docs/postgres-to-sqlite-migration.md` (removed). Its integer-id
decision is reversed: UUIDs stay, stored as 16-byte BLOBs in SQLite.

## Why on Postgres first

Each step changes types/schema but not the engine, so any regression is
attributable to the refactor, the existing test suite runs unchanged against
Postgres, and production can be verified before the riskier engine cutover.

Order: **Step A (decimals)**, **Step B (arrays)**, then **Step C (DB seams)**.
A and B are independent; A is larger but mechanical, and B touches the
hairiest SQL (catalog upsert). C is small and can be done any time, even
first.

Ground rules for all steps:

- Wire format is unchanged. Elm (`Decode.string`), iOS and the MCP schemas
  see identical JSON. The only exception is numeric strings: they're
  normalized to ≤6 dp (see Step A), which doesn't change anything the UI
  displays.
- Take a `pg_dump` before each production migration (`data/backups/`).
- Never edit an applied migration. Add new ones.
- Run every new migration against a restored production dump before deploying.

---

## Step A: `rust_decimal::Decimal` → `f64`

### Current footprint

- 43 files across catalog, journal (food_log, meal, goals, guidance), import,
  assistant, tests.
- ~280 constructor call sites (`Decimal::new/from/ZERO/ONE/from_str/from_parts`),
  7 `round_dp`, 5 `normalize`, 2 `scale()` (in a proptest).
- 12 files derive `Eq` on structs holding `Decimal`. **Raw `f64` can't derive
  `Eq`/`Hash`**, which is the main source of churn.
- Wire: `rust_decimal`'s `serde` feature serializes as **strings**, and schemars
  (`rust_decimal1`) emits a string schema with a numeric `pattern`. The MCP tool
  schemas expose this.
- DB: `NUMERIC` columns (unbounded), `food_log_nutrients.amount NUMERIC(28,12)`,
  `goal_target_versions.*_target NUMERIC`, plus `CHECK (> 0 / >= 0)`
  constraints, which keep working on `double precision`.
- `sea-query`, `sea-query-sqlx` and `schemars` all enable `rust_decimal` features.

### Design: one shared `Amount` newtype, not bare `f64`

Add a small module (e.g. `src/shared/amount.rs`) with
`pub struct Amount(f64)`:

- **Invariant: finite.** The constructor rejects NaN/±∞. That's what makes
  `Eq`, `Ord` (via `total_cmp`) and `Hash` (via `to_bits`, with `-0.0`
  normalized to `0.0`) sound, so existing `#[derive(Eq)]` structs keep compiling.
- **Serialize** as a string using the canonical format below.
  **Deserialize** from a string *or* number, matching what `rust_decimal`
  accepted.
- **`JsonSchema`**: emit the same string+pattern schema as today, so the MCP
  tool schemas don't change. Snapshot-test the schema.
- **sqlx**: `#[sqlx(transparent)]` over `f64` (`FLOAT8`).
- Arithmetic: `Add/Sub/Mul/Div` plus `Sum`, with `ZERO`/`ONE` consts and
  `Amount::round_dp(n)` so call sites change shape minimally.

This makes Step A a mostly mechanical `Decimal` → `Amount` rename, instead of
touching every struct's derive and every serializer.

### Canonical number format (decided)

**Storage keeps full f64. JSON uses at most 6 decimals, trailing zeros
trimmed, never exponent notation. The UI displays at most 2 decimals.**

- f64 arithmetic produces artifacts (`0.1 + 0.2 = 0.30000000000000004`). The
  6 dp wire format hides them. 9 dp would leak artifacts on large values
  (`840000000.123456836`).
- Matches the catalog's existing 6 dp rounding (`AmountPer100g::SCALE`).
- Never round *storage* or the wire to 2 dp: µg/mg-per-100g values would
  become `0`, and errors compound when portions are scaled.
- Comparisons that used exact decimal equality (e.g.
  `assistant/domain.rs:245`, `grams.round_dp(6) != total_weight_grams`) round
  both sides to the same dp before comparing.

| Case | JSON before (`Decimal`) | JSON after (`f64`) | UI (≤2 dp) |
|---|---|---|---|
| whole `250` | `"250"` | `"250"` | 250 |
| artifact `0.1+0.2` | `"0.3"` | `"0.3"` | 0.3 |
| scaled 52.345/100 g × 37 g | `"19.36765"` | `"19.36765"` | 19.37 |
| µg `0.000001` | `"0.000001"` | `"0.000001"` | 0 |
| tiny scaled `0.0000003` | `"0.0000003"` | `"0"` (stored exactly) | 0 |
| legacy 12 dp `33.333333333333` | `"33.333333333333"` | `"33.333333"` | 33.33 |
| input `0.333333333` | `"0.333333333"` | `"0.333333"` | 0.33 |
| DB scale `100.0` | `"100.0"` | `"100"` | 100 |
| `-0.0` | n/a | `"0"` | 0 |
| NaN / ∞ input | rejected | rejected | — |

#### UI follow-up (separate frontend change)

The UI doesn't yet follow "≤2 dp": `frontend-web/src/View/Nutrients.elm:648`
shows 3 dp padded, `Component/FoodEditor.elm:659` shows 3 dp trimmed, and
others use 1 dp or whole numbers. Switch the display helpers to
`Number.toFixedTrimmed 2` (plus the iOS equivalent). Edit forms must pre-fill
the full wire value, or send only changed fields, so an untouched save doesn't
overwrite `28.349523` with `28.35`.

### Database migration

One migration converting every `NUMERIC` column to `DOUBLE PRECISION`:

```sql
ALTER TABLE product_nutrients ALTER COLUMN amount_per_100g TYPE double precision;
-- ... every NUMERIC column, including staging_* and goal_target_versions
```

- sqlx type-checks strictly: decoding `NUMERIC` into `f64` fails at runtime.
  The migration and the code **must ship together**, and the app must not
  start against an un-migrated DB (it already doesn't, because the migrate
  oneshot runs first).
- Precision: values up to ~8.4e8 with 8 decimals exceed f64's ~15–16
  significant digits in the last place. That's acceptable for nutrition data,
  but the verification step checks the max relative error.
- `ALTER ... TYPE` rewrites tables. At ~10k products and tens of thousands of
  log nutrients that's seconds. Do it in a deploy window anyway.

### Python tooling

- `psql` prints `float8` in shortest form, which can be **exponent notation**
  (`1e-06`). Audit parsers in `tools/importers/personal-data/` (`history_import`,
  `create_foods`, `fix_macro_mismatches`, `generate_*`) and
  `tools/importers/tests/harness.py` snapshot strings. Parse with `float()`, or
  format in SQL explicitly.
- Run `just test-importers-e2e`.

### Checklist

- [ ] Add `Amount` with unit tests and proptests: finite invariant, `Eq`/`Hash`
      consistency, serde round-trip, string-or-number input, no exponent
      output, ≤6 dp trimmed formatting, schema snapshot equal to the current
      `Decimal` schema.
- [ ] Replace `Decimal` → `Amount` context by context (catalog → journal →
      import → assistant), with `cargo test` green after each.
- [ ] Rewrite the `scale() <= 6` proptests (`catalog/domain/mod.rs:1556`) as
      "round-trips through 6 dp formatting".
- [ ] Migration `NUMERIC` → `double precision` (all columns, including
      staging).
- [ ] Remove the `rust_decimal` dep and its features from `sqlx`, `sea-query`,
      `sea-query-sqlx`, `schemars`.
- [ ] Python tooling audit, then `just test-importers-e2e`.
- [ ] Verify against a restored prod dump: per-column max abs/rel diff between
      old NUMERIC and new float8, and JSON responses for a sample of
      products/logs diffed before vs after (should be identical strings except
      artifact cleanup).
- [ ] Backup → deploy → spot-check web + iOS.

---

## Step B: Arrays → child tables

### Current footprint

| Column | Used by |
|---|---|
| `products.categories text[]` (GIN index) | include/exclude filters (`@>`, `&&` in `statements.rs:189`), category counts (unnest), catalog upsert (`mod.rs:~480`, `ROW(...) IS DISTINCT FROM` including `categories`), row decode (`rows.rs`) |
| `staging_products.categories text[]` | import staging insert/select (`import/infra/pg.rs:59,180`) |
| `diary_preferences.enabled_meal_slots text[]` | `diary_prefs/infra/pg.rs`; `CHECK cardinality > 0` and `<@ ARRAY[...]` |

### Schema (one migration, data-preserving)

```sql
CREATE TABLE product_categories (
    product_id uuid NOT NULL REFERENCES products(id) ON DELETE CASCADE,
    category   text NOT NULL CHECK (btrim(category) <> ''),
    PRIMARY KEY (product_id, category)
);
CREATE INDEX product_categories_category_idx ON product_categories (category);
INSERT INTO product_categories
    SELECT DISTINCT id, c FROM products, unnest(categories) AS c WHERE btrim(c) <> '';

CREATE TABLE staging_product_categories (
    import_id uuid NOT NULL, source text NOT NULL, source_id text NOT NULL,
    category text NOT NULL,
    PRIMARY KEY (import_id, source, source_id, category),
    FOREIGN KEY (import_id, source, source_id)
        REFERENCES staging_products (import_id, source, source_id) ON DELETE CASCADE
);
-- backfill similarly

CREATE TABLE diary_preference_meal_slots (
    user_id   uuid NOT NULL REFERENCES diary_preferences(user_id) ON DELETE CASCADE,
    meal_slot text NOT NULL CHECK (meal_slot IN
        ('breakfast','lunch','dinner','snack','late_night_snack')),
    PRIMARY KEY (user_id, meal_slot)
);
-- backfill
```

- Adjust the staging FK to the real staging PK (verify it before writing the
  migration).
- **Ordering:** arrays are ordered and tables aren't. Categories are already
  sorted at write (`ARRAY_AGG ... ORDER BY`). Read back with `ORDER BY
  category`. Meal slots have a canonical order in the domain, so sort in Rust
  and don't rely on insertion order.
- **"At least one meal slot"** can't be a portable CHECK. It's enforced in the
  domain, which already validates it, and covered by a repo test.
- **Drop the old columns in a second, later migration** after prod
  verification. The first migration only adds and backfills, so rollback is
  just redeploying the old binary.

### Query changes

- **Include (has all):**
  `id IN (SELECT product_id FROM product_categories WHERE category IN (...)
  GROUP BY product_id HAVING COUNT(*) = :n)`. Dedupe the input first so `:n`
  is correct.
- **Exclude (has none):**
  `NOT EXISTS (SELECT 1 FROM product_categories pc WHERE pc.product_id = id
  AND pc.category IN (...))`.
- **Counts:** `SELECT category, COUNT(*) FROM product_categories JOIN products
  ... WHERE <same visibility/deleted filters> GROUP BY category`.
- **Product reads:** fetch categories for the page of product ids in one
  query (`WHERE product_id IN (...)`) and attach them in Rust. Don't use a
  per-row query or a Postgres-only `array_agg`.
- **Catalog upsert (the risky part):** take `categories` out of the
  `ROW(...) IS DISTINCT FROM` comparison and sync per chunk. While rewriting
  it, also replace the row-value comparison with column-wise
  `a IS DISTINCT FROM b OR ...` and drop the `NULL::timestamptz` cast. Both
  Postgres and SQLite (3.39+) support scalar `IS DISTINCT FROM`, so this query
  survives the switch unchanged.
  1. Load existing `(product_id, category)` for the chunk's ids.
  2. Diff in Rust against incoming.
  3. Delete removed and insert added (`push_values`).
  4. Count a product as *updated* if either its scalar row changed or its
     category set changed, so `ImportResult.updated` semantics are preserved.
     The existing repo tests for counts are the oracle.
- Diary prefs: replace-all in one transaction (delete then insert).
- The category-count `UNNEST`/`btrim` custom functions (`statements.rs:153`)
  and the `PgBinOper::Overlap` filter disappear with this step.

### Checklist

- [x] Migration 1: create tables, backfill, keep old columns.
- [x] Switch reads and writes to the child tables (catalog, import staging,
      diary prefs). Stop writing the array columns, or dual-write until
      migration 2 if you want a no-downtime rollback.
- [x] Rework the upsert category sync, keeping `created/updated` counts
      identical (`tests/suites/product_repo.rs`, `import_lifecycle.rs`).
- [x] Update `harness.py:399` (`array_to_string(categories, ',')`) to a
      `string_agg` over the child table, and any other importer SQL.
- [x] Verify on the restored dump: per-product category sets equal before and
      after, meal-slot sets equal, and search results (include/exclude/
      suggestions) identical for a fixed query list.
- [x] Backup → deploy → verify.
- [x] Migration 2 (later): drop `categories`, `enabled_meal_slots`, the GIN
      index, and the now-unused `pg_trgm` indexes and extension.

Step B landed as `backend/migrations/postgres/20261216000000_array_child_tables.sql`
(Migration 1) and
`backend/migrations/postgres/20261217000000_drop_legacy_array_columns.sql` (Migration
2); `pg_trgm` and the trigram indexes were deliberately kept — see
`docs/sqlite-switch-blockers.md`.

---

## Step C: DB seams (small, portable, do any time)

Changes that behave identically on both engines, so landing them on Postgres
proves something, and that shrink Part 2 to "swap encoders, schema and data".

### C1. No SQL-side clocks

Replace the 3 SQL `NOW()` calls with `Utc::now()` bound from Rust:
`catalog/infra/pg/product/mod.rs:489`, `import/infra/pg.rs:249,266`. Leave the
schema `DEFAULT NOW()`s in place on Postgres (harmless); add a test that every
insert path supplies its timestamps.

### C2. No DB-generated ids

The app mints ids (`Uuid::new_v4()`). Confirm no insert relies on the
`DEFAULT gen_random_uuid()` on the 4 initial-schema tables, and cover it with a
test (e.g. insert paths always bind `id`).

### C3. `DbTimestamp` newtype

Introduce `DbTimestamp` wrapping `DateTime<Utc>`, truncated to µs on
construction, and use it for every timestamp column in rows and binds. On
Postgres its sqlx impl passes through to `timestamptz`. In Part 2 only its impl
changes (to `INTEGER` µs since epoch).

### C4. Engine aliases

Add one module (e.g. `src/db/mod.rs`) with `pub type Db = Postgres;`,
`pub type DbPool = Pool<Db>;`, `pub type DbRow`, and the sea-query builder
(`pub const QB: PostgresQueryBuilder`). Replace the direct uses: `PgPool`/
`Postgres`/`PgRow` (21 files, ~89 hits), `PostgresQueryBuilder` (13 files,
~84 hits), and `tests/common/mod.rs`. This is a mechanical rename now, and the
switch becomes an alias flip plus fixing whatever no longer compiles.

### C5. Idempotency conflict without constraint names

`journal/food_log/infra/pg.rs:232` detects duplicate idempotency keys via
SQLSTATE `23505` plus the constraint name. SQLite reports no constraint name.
Switch to `INSERT ... ON CONFLICT (user_id, idempotency_key) WHERE
idempotency_key IS NOT NULL DO NOTHING RETURNING id` and map "no row returned"
to `DuplicateIdempotencyKey`. The existing idempotency tests are the oracle.

### Checklist

- [ ] C1 `NOW()` → bound timestamps, plus test.
- [ ] C2 id-default audit, plus test.
- [ ] C3 `DbTimestamp` (µs truncation, round-trip test).
- [ ] C4 engine aliases; `cargo test` green; no behavior change.
- [ ] C5 idempotency via `ON CONFLICT ... DO NOTHING RETURNING`.

---

## Next

Part 2, `docs/sqlite-switch-plan.md`: SQLite schema and encodings, remaining
engine-specific SQL (`LOCK TABLE`, `FOR UPDATE`), dual-engine test suite,
migrator, Python tooling, Nix and dev setup (no Docker), and cutover.
