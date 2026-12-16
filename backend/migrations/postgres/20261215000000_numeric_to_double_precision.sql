-- Convert every remaining NUMERIC amount column to double precision.
--
-- The application now stores amounts as f64 (Amount) instead of exact
-- decimals. sqlx decodes strictly, so this migration and the code change
-- ship together; the app never starts against an un-migrated database.
-- CHECK constraints on these columns (positivity / non-negativity) are
-- preserved by ALTER COLUMN TYPE and keep being enforced.
--
-- Effective column list after all prior migrations (14 columns):
--   units.canonical_grams
--   products.default_quantity
--   product_nutrients.amount_per_100g
--   product_servings.grams_per_unit
--   food_logs.quantity
--   food_log_nutrients.amount (was NUMERIC(28, 12))
--   meals.total_quantity_amount
--   meal_components.quantity
--   staging_product_nutrients.amount_per_100g
--   staging_product_servings.grams_per_unit
--   goal_target_versions.calorie_target
--   goal_target_versions.protein_target_g
--   goal_target_versions.carbs_target_g
--   goal_target_versions.fat_target_g

ALTER TABLE units
    ALTER COLUMN canonical_grams TYPE double precision;

ALTER TABLE products
    ALTER COLUMN default_quantity TYPE double precision;

ALTER TABLE product_nutrients
    ALTER COLUMN amount_per_100g TYPE double precision;

ALTER TABLE product_servings
    ALTER COLUMN grams_per_unit TYPE double precision;

ALTER TABLE food_logs
    ALTER COLUMN quantity TYPE double precision;

ALTER TABLE food_log_nutrients
    ALTER COLUMN amount TYPE double precision;

ALTER TABLE meals
    ALTER COLUMN total_quantity_amount TYPE double precision;

ALTER TABLE meal_components
    ALTER COLUMN quantity TYPE double precision;

ALTER TABLE staging_product_nutrients
    ALTER COLUMN amount_per_100g TYPE double precision;

ALTER TABLE staging_product_servings
    ALTER COLUMN grams_per_unit TYPE double precision;

ALTER TABLE goal_target_versions
    ALTER COLUMN calorie_target TYPE double precision;

ALTER TABLE goal_target_versions
    ALTER COLUMN protein_target_g TYPE double precision;

ALTER TABLE goal_target_versions
    ALTER COLUMN carbs_target_g TYPE double precision;

ALTER TABLE goal_target_versions
    ALTER COLUMN fat_target_g TYPE double precision;
