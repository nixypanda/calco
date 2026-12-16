-- Step B, Migration 1: array columns -> child tables (data-preserving).
--
-- Creates child tables for the three text[] columns that still store
-- ordered lists, and backfills them from the legacy arrays:
--   products.categories                       -> product_categories
--   staging_products.categories               -> staging_product_categories
--   diary_preferences.enabled_meal_slots      -> diary_preference_meal_slots
--
-- The legacy array columns, their constraints and indexes are KEPT in
-- this migration. The application dual-writes them while reading the
-- child tables, so rolling back to the pre-switch binary stays safe.
-- Migration 2 (a separate, later deploy) drops the old columns.
--
-- ROLLBACK HAZARD: dual-write protects a rollback to the old binary,
-- but writes made BY the old binary during a rollback window update
-- only the legacy arrays, leaving the child tables stale. Before
-- redeploying the new binary (and always before Migration 2), run
-- the reconcile step of tools/verify_array_backfill.py, which
-- transactionally resyncs the child tables from the legacy arrays
-- and re-verifies set equality.
--
-- Backfill preserves the exact stored strings (no trimming/lowering):
-- only blank-after-trim entries are dropped and exact duplicates are
-- collapsed via DISTINCT, mirroring the child tables' primary keys.
-- Diary backfill dedupes duplicate slots via DISTINCT, but corrupt
-- diary data (empty arrays or unknown meal slots) aborts the
-- migration via the fail-fast DO block below instead of being
-- silently filtered; fix the data first (see the verify script's
-- preflight, which reports the same conditions).
--
-- sqlx applies each migration exactly once and records it in
-- _sqlx_migrations; this file is never re-applied. The CREATEs
-- therefore intentionally have no IF NOT EXISTS: if the file is ever
-- run by hand against a partially applied database it fails loudly
-- instead of half-applying. (The backfill INSERTs' ON CONFLICT
-- clauses are belt-and-braces for statement-level idempotency, not
-- a licence to re-run the file.)

CREATE TABLE product_categories (
    product_id uuid NOT NULL REFERENCES products(id) ON DELETE CASCADE,
    category   text NOT NULL CHECK (btrim(category) <> ''),
    PRIMARY KEY (product_id, category)
);
CREATE INDEX product_categories_category_idx ON product_categories (category);

INSERT INTO product_categories (product_id, category)
SELECT DISTINCT p.id, c
FROM products p, unnest(p.categories) AS c
WHERE btrim(c) <> ''
ON CONFLICT (product_id, category) DO NOTHING;

CREATE TABLE staging_product_categories (
    import_id  uuid NOT NULL,
    source     text NOT NULL,
    source_id  text NOT NULL,
    category   text NOT NULL CHECK (btrim(category) <> ''),
    PRIMARY KEY (import_id, source, source_id, category),
    FOREIGN KEY (import_id, source, source_id)
        REFERENCES staging_products (import_id, source, source_id)
        ON DELETE CASCADE
);

INSERT INTO staging_product_categories (import_id, source, source_id, category)
SELECT DISTINCT sp.import_id, sp.source, sp.source_id, c
FROM staging_products sp, unnest(sp.categories) AS c
WHERE btrim(c) <> ''
ON CONFLICT (import_id, source, source_id, category) DO NOTHING;

CREATE TABLE diary_preference_meal_slots (
    user_id   uuid NOT NULL REFERENCES diary_preferences(user_id) ON DELETE CASCADE,
    meal_slot text NOT NULL CHECK (meal_slot IN
        ('breakfast', 'lunch', 'dinner', 'snack', 'late_night_snack')),
    PRIMARY KEY (user_id, meal_slot)
);

-- Fail fast on corrupt diary data instead of silently filtering it in
-- the backfill below. The legacy CHECK constraints normally prevent
-- both conditions, so reaching either raise means the constraints
-- were bypassed or dropped; operator intervention is required.
-- Duplicate slots need no check: DISTINCT below dedupes them.
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM diary_preferences
        WHERE cardinality(enabled_meal_slots) = 0
    ) THEN
        RAISE EXCEPTION 'diary_preferences has rows with empty enabled_meal_slots; fix corrupt data before migrating';
    END IF;
    IF EXISTS (
        SELECT 1 FROM diary_preferences dp,
            unnest(dp.enabled_meal_slots) AS slot
        WHERE slot NOT IN
            ('breakfast', 'lunch', 'dinner', 'snack', 'late_night_snack')
    ) THEN
        RAISE EXCEPTION 'diary_preferences has unknown meal slots; fix corrupt data before migrating';
    END IF;
END $$;

INSERT INTO diary_preference_meal_slots (user_id, meal_slot)
SELECT DISTINCT dp.user_id, slot
FROM diary_preferences dp, unnest(dp.enabled_meal_slots) AS slot
WHERE slot IN ('breakfast', 'lunch', 'dinner', 'snack', 'late_night_snack')
ON CONFLICT (user_id, meal_slot) DO NOTHING;
