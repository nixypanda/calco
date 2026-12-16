# SQLite Switch: Postgres-first prerequisites

**Companion to:** `docs/sqlite-switch-plan.md` (switch-time work lives there)
**Purpose:** Record what landed on Postgres before the engine switch, plus the
one design decision that needs no code now.

Everything below is **DONE** on Postgres, except the JSON item, which is
**DECIDED** and folded into the switch plan.

## DONE: Legacy array columns dropped (Migration 2)

`backend/migrations/postgres/20261217000000_drop_legacy_array_columns.sql` drops
`products.categories`, `staging_products.categories` and
`diary_preferences.enabled_meal_slots` (with their constraints) plus the array
GIN index, after a fail-fast parity guard that re-checks arrays vs child tables
at apply time. This closes the Part 1 rollback window deliberately.

Written after a read-only validation on 2026-12-16 showed exact parity on
production: 13,065 products / 16,352 category rows; 12,802 staging rows /
16,066 category rows; 1 diary row / 4 slots; zero symmetric difference in both
directions and no anomalies. Production applies it on the next deploy; the
guard re-checks parity at that point.

Dual-writes removed; `postgres-array` removed from the `sea-query` and
`sea-query-sqlx` features (`backend/Cargo.toml`);
`tools/verify_array_backfill.py` and its test deleted (recoverable at commit
`d08bbabe`).

## DONE: `pg_trgm` and trigram indexes kept deliberately

`pg_trgm` and the `products_name_trgm_idx` / `products_brand_trgm_idx` indexes
stay on Postgres: they are not array-related, and
`tools/importers/personal-data/src/steps/generate_food_match_review.py` still
uses `similarity()`. The SQLite baseline simply will not create them. This
corrects the earlier blockers doc, which said to drop them.

## DONE: `eq_any` / `PgExpr` replaced by `is_in`

All 10 uses in `backend/src/catalog/infra/pg/product/statements.rs`,
`backend/src/auth/infra/pg/identity_repo.rs` and
`backend/src/journal/food_log/infra/pg.rs` now use `is_in`, with 500-element
batching where input is unbounded. No `PgExpr` imports remain.

## DONE: Bulk upsert uses a portable CTE

`backend/src/catalog/infra/pg/product/mod.rs` uses
`WITH incoming(...) AS (VALUES ...) UPDATE ... FROM incoming ... RETURNING id`.
It parses on SQLite (checked with sqlite3 3.54). `RETURNING product.id` is
rejected by SQLite, so it stays `RETURNING id`.

## DONE: Single write-transaction entry point

Every write transaction starts through `db::begin_write`, and read snapshots
through `db::begin_read_snapshot` (`backend/src/db/mod.rs`); a guard test enforces
no bare `.begin()` outside `db/mod.rs`. Part 2 flips `begin_write` to
`BEGIN IMMEDIATE` and gives `begin_read_snapshot` a plain deferred `BEGIN`.
That is the chosen concurrency model, not a dedicated writer connection.

## DECIDED (no code now): JSON payload equality (old section 3)

`serde_json`'s `preserve_order` feature is off in the dependency tree, so app
writes are canonical (sorted keys, compact), and duplicate-error suppression in
`backend/src/import/infra/pg.rs` is consistent among rows the app writes. The
only risk is an import in flight across the cutover: its earlier rows come from
Postgres `jsonb::text`. Mitigation, to be done in the switch: the migrator
re-serialises every `raw_payload` through `serde_json::Value` (or the runbook
requires no running imports at cutover). Keep the regression test idea
(differently formatted but equivalent JSON payloads on SQLite).

## Definition of ready to start the switch

- [x] All Postgres-first prerequisites above are done.
- Remaining switch-time work is tracked in `docs/sqlite-switch-plan.md`
  (schema/baseline, encoders and sea-query glue, pool/pragmas/concurrency
  tests, dual-engine suite, Python tooling, dev setup, migrator, production,
  cutover).
