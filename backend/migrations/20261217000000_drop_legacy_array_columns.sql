-- Step B, Migration 2: drop the legacy array columns (irreversible).
--
-- This is Migration 2 of Step B. It is irreversible: after it applies,
-- binaries older than this migration, including the Migration-1-era
-- dual-write binary, can no longer write products, staging rows or diary
-- preferences (their dual-writes reference the dropped columns). Deploy
-- with the backend stopped while migrating; the NixOS module already
-- guarantees this on `nixos-rebuild switch` (changed units are stopped
-- before activation, and `calco-migrate` runs before `calco-backend`
-- starts).
--
-- Parity between the legacy arrays and the child tables was verified on
-- local and production before writing this migration (zero symmetric
-- difference in both directions for all three pairs, no anomalies). The
-- fail-fast guard below re-checks that parity at apply time.
--
-- Keep pg_trgm and the products_name_trgm_idx / products_brand_trgm_idx
-- indexes: they are not array-related, the Python tool
-- tools/importers/personal-data/src/steps/generate_food_match_review.py
-- still calls similarity(), and the SQLite baseline simply will not create
-- them. Only the array GIN index is dropped here.
--
-- sqlx applies each migration exactly once and records it in
-- _sqlx_migrations; this file is never re-applied. The DROP COLUMN
-- statements intentionally have no IF EXISTS: if a column is missing the
-- migration must fail loudly rather than half-apply.

-- Lock affected tables so the guard is authoritative against concurrent writers.
LOCK TABLE products, product_categories, staging_products, staging_product_categories, diary_preferences, diary_preference_meal_slots IN ACCESS EXCLUSIVE MODE;

DO $$
DECLARE
    products_legacy_only bigint;
    products_child_only bigint;
    staging_legacy_only bigint;
    staging_child_only bigint;
    diary_legacy_only bigint;
    diary_child_only bigint;
    diary_empty_children bigint;
BEGIN
    WITH legacy AS (
        SELECT DISTINCT p.id, c
        FROM products p, unnest(p.categories) AS c
        WHERE btrim(c) <> ''
    ), child AS (
        SELECT product_id, category FROM product_categories
    )
    SELECT
        (SELECT count(*) FROM (SELECT * FROM legacy EXCEPT SELECT * FROM child) l),
        (SELECT count(*) FROM (SELECT * FROM child EXCEPT SELECT * FROM legacy) c)
    INTO products_legacy_only, products_child_only;

    WITH legacy AS (
        SELECT DISTINCT sp.import_id, sp.source, sp.source_id, c
        FROM staging_products sp, unnest(sp.categories) AS c
        WHERE btrim(c) <> ''
    ), child AS (
        SELECT import_id, source, source_id, category FROM staging_product_categories
    )
    SELECT
        (SELECT count(*) FROM (SELECT * FROM legacy EXCEPT SELECT * FROM child) l),
        (SELECT count(*) FROM (SELECT * FROM child EXCEPT SELECT * FROM legacy) c)
    INTO staging_legacy_only, staging_child_only;

    WITH legacy AS (
        SELECT DISTINCT dp.user_id, slot
        FROM diary_preferences dp, unnest(dp.enabled_meal_slots) AS slot
        WHERE btrim(slot) <> ''
    ), child AS (
        SELECT user_id, meal_slot FROM diary_preference_meal_slots
    )
    SELECT
        (SELECT count(*) FROM (SELECT * FROM legacy EXCEPT SELECT * FROM child) l),
        (SELECT count(*) FROM (SELECT * FROM child EXCEPT SELECT * FROM legacy) c)
    INTO diary_legacy_only, diary_child_only;

    SELECT count(*)
    INTO diary_empty_children
    FROM diary_preferences dp
    WHERE NOT EXISTS (
        SELECT 1 FROM diary_preference_meal_slots s WHERE s.user_id = dp.user_id
    );

    IF products_legacy_only > 0 OR products_child_only > 0
        OR staging_legacy_only > 0 OR staging_child_only > 0
        OR diary_legacy_only > 0 OR diary_child_only > 0
        OR diary_empty_children > 0
    THEN
        RAISE EXCEPTION
            'Migration 2 parity guard failed: products legacy-only=%, child-only=%; staging legacy-only=%, child-only=%; diary legacy-only=%, child-only=%, parent rows with zero child slots=%. Fix the divergence before migrating: run the reconcile step of tools/verify_array_backfill.py as of commit d08bbabe (git show d08bbabe:tools/verify_array_backfill.py).',
            products_legacy_only, products_child_only,
            staging_legacy_only, staging_child_only,
            diary_legacy_only, diary_child_only,
            diary_empty_children;
    END IF;
END $$;

DROP INDEX IF EXISTS products_categories_gin_idx;

ALTER TABLE products DROP COLUMN categories;
ALTER TABLE staging_products DROP COLUMN categories;
ALTER TABLE diary_preferences
    DROP CONSTRAINT diary_preferences_enabled_meal_slots_not_empty,
    DROP CONSTRAINT diary_preferences_enabled_meal_slots_known,
    DROP COLUMN enabled_meal_slots;
