.headers on
.mode box

-- Session-local read-only helper views for human inspection of the SQLite dev
-- database. Views live only in the TEMP schema and do not modify the main
-- database schema.
--
-- Timestamp conversion uses floor division and a positive microsecond
-- remainder so values before 1970 render correctly. SQLite strftime only
-- supports years 0000-9999; values outside that range (year >= 10000) fall
-- back to the raw integer microsecond text instead of SQL NULL, which is
-- reserved for a real NULL column value.

CREATE TEMP VIEW identities_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    username,
    password_hash,
    role,
    status,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at,
    CASE WHEN updated_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (updated_at - (((updated_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((updated_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(updated_at AS TEXT)) END AS updated_at,
    CASE WHEN session_security_stamp IS NULL THEN NULL ELSE lower(substr(hex(session_security_stamp),1,8)||'-'||substr(hex(session_security_stamp),9,4)||'-'||substr(hex(session_security_stamp),13,4)||'-'||substr(hex(session_security_stamp),17,4)||'-'||substr(hex(session_security_stamp),21,12)) END AS session_security_stamp
FROM main.identities;

CREATE TEMP VIEW user_profiles_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    CASE WHEN identity_id IS NULL THEN NULL ELSE lower(substr(hex(identity_id),1,8)||'-'||substr(hex(identity_id),9,4)||'-'||substr(hex(identity_id),13,4)||'-'||substr(hex(identity_id),17,4)||'-'||substr(hex(identity_id),21,12)) END AS identity_id,
    display_name,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at,
    CASE WHEN updated_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (updated_at - (((updated_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((updated_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(updated_at AS TEXT)) END AS updated_at
FROM main.user_profiles;

CREATE TEMP VIEW sessions_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    CASE WHEN identity_id IS NULL THEN NULL ELSE lower(substr(hex(identity_id),1,8)||'-'||substr(hex(identity_id),9,4)||'-'||substr(hex(identity_id),13,4)||'-'||substr(hex(identity_id),17,4)||'-'||substr(hex(identity_id),21,12)) END AS identity_id,
    session_token_hash,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at,
    CASE WHEN last_seen_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (last_seen_at - (((last_seen_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((last_seen_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(last_seen_at AS TEXT)) END AS last_seen_at,
    CASE WHEN expires_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (expires_at - (((expires_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((expires_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(expires_at AS TEXT)) END AS expires_at,
    CASE WHEN revoked_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (revoked_at - (((revoked_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((revoked_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(revoked_at AS TEXT)) END AS revoked_at,
    CASE WHEN identity_security_stamp IS NULL THEN NULL ELSE lower(substr(hex(identity_security_stamp),1,8)||'-'||substr(hex(identity_security_stamp),9,4)||'-'||substr(hex(identity_security_stamp),13,4)||'-'||substr(hex(identity_security_stamp),17,4)||'-'||substr(hex(identity_security_stamp),21,12)) END AS identity_security_stamp
FROM main.sessions;

CREATE TEMP VIEW auth_audit_events_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    CASE WHEN actor_identity_id IS NULL THEN NULL ELSE lower(substr(hex(actor_identity_id),1,8)||'-'||substr(hex(actor_identity_id),9,4)||'-'||substr(hex(actor_identity_id),13,4)||'-'||substr(hex(actor_identity_id),17,4)||'-'||substr(hex(actor_identity_id),21,12)) END AS actor_identity_id,
    CASE WHEN target_identity_id IS NULL THEN NULL ELSE lower(substr(hex(target_identity_id),1,8)||'-'||substr(hex(target_identity_id),9,4)||'-'||substr(hex(target_identity_id),13,4)||'-'||substr(hex(target_identity_id),17,4)||'-'||substr(hex(target_identity_id),21,12)) END AS target_identity_id,
    event_type,
    metadata,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at
FROM main.auth_audit_events;

CREATE TEMP VIEW nutrients_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    code,
    name,
    unit,
    category,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at
FROM main.nutrients;

CREATE TEMP VIEW units_v AS
SELECT
    code,
    name,
    kind,
    canonical_grams
FROM main.units;

CREATE TEMP VIEW products_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    source,
    source_id,
    CASE WHEN user_id IS NULL THEN NULL ELSE lower(substr(hex(user_id),1,8)||'-'||substr(hex(user_id),9,4)||'-'||substr(hex(user_id),13,4)||'-'||substr(hex(user_id),17,4)||'-'||substr(hex(user_id),21,12)) END AS user_id,
    visibility,
    barcode,
    name,
    brand,
    default_quantity,
    default_unit,
    CASE WHEN deleted_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (deleted_at - (((deleted_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((deleted_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(deleted_at AS TEXT)) END AS deleted_at,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at,
    CASE WHEN updated_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (updated_at - (((updated_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((updated_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(updated_at AS TEXT)) END AS updated_at,
    source_url,
    custom_barcode
FROM main.products;

CREATE TEMP VIEW product_nutrients_v AS
SELECT
    CASE WHEN product_id IS NULL THEN NULL ELSE lower(substr(hex(product_id),1,8)||'-'||substr(hex(product_id),9,4)||'-'||substr(hex(product_id),13,4)||'-'||substr(hex(product_id),17,4)||'-'||substr(hex(product_id),21,12)) END AS product_id,
    CASE WHEN nutrient_id IS NULL THEN NULL ELSE lower(substr(hex(nutrient_id),1,8)||'-'||substr(hex(nutrient_id),9,4)||'-'||substr(hex(nutrient_id),13,4)||'-'||substr(hex(nutrient_id),17,4)||'-'||substr(hex(nutrient_id),21,12)) END AS nutrient_id,
    amount_per_100g,
    source,
    confidence,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at,
    CASE WHEN updated_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (updated_at - (((updated_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((updated_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(updated_at AS TEXT)) END AS updated_at
FROM main.product_nutrients;

CREATE TEMP VIEW product_servings_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    CASE WHEN product_id IS NULL THEN NULL ELSE lower(substr(hex(product_id),1,8)||'-'||substr(hex(product_id),9,4)||'-'||substr(hex(product_id),13,4)||'-'||substr(hex(product_id),17,4)||'-'||substr(hex(product_id),21,12)) END AS product_id,
    unit,
    grams_per_unit,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at,
    position
FROM main.product_servings;

CREATE TEMP VIEW product_categories_v AS
SELECT
    CASE WHEN product_id IS NULL THEN NULL ELSE lower(substr(hex(product_id),1,8)||'-'||substr(hex(product_id),9,4)||'-'||substr(hex(product_id),13,4)||'-'||substr(hex(product_id),17,4)||'-'||substr(hex(product_id),21,12)) END AS product_id,
    category
FROM main.product_categories;

CREATE TEMP VIEW food_logs_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    CASE WHEN user_id IS NULL THEN NULL ELSE lower(substr(hex(user_id),1,8)||'-'||substr(hex(user_id),9,4)||'-'||substr(hex(user_id),13,4)||'-'||substr(hex(user_id),17,4)||'-'||substr(hex(user_id),21,12)) END AS user_id,
    meal_slot,
    CASE WHEN item_product_id IS NULL THEN NULL ELSE lower(substr(hex(item_product_id),1,8)||'-'||substr(hex(item_product_id),9,4)||'-'||substr(hex(item_product_id),13,4)||'-'||substr(hex(item_product_id),17,4)||'-'||substr(hex(item_product_id),21,12)) END AS item_product_id,
    CASE WHEN item_meal_id IS NULL THEN NULL ELSE lower(substr(hex(item_meal_id),1,8)||'-'||substr(hex(item_meal_id),9,4)||'-'||substr(hex(item_meal_id),13,4)||'-'||substr(hex(item_meal_id),17,4)||'-'||substr(hex(item_meal_id),21,12)) END AS item_meal_id,
    quantity,
    unit,
    notes,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at,
    CASE WHEN updated_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (updated_at - (((updated_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((updated_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(updated_at AS TEXT)) END AS updated_at,
    item_name,
    item_brand,
    log_date,
    device_timezone,
    idempotency_key,
    request_fingerprint
FROM main.food_logs;

CREATE TEMP VIEW food_log_nutrients_v AS
SELECT
    CASE WHEN food_log_id IS NULL THEN NULL ELSE lower(substr(hex(food_log_id),1,8)||'-'||substr(hex(food_log_id),9,4)||'-'||substr(hex(food_log_id),13,4)||'-'||substr(hex(food_log_id),17,4)||'-'||substr(hex(food_log_id),21,12)) END AS food_log_id,
    CASE WHEN nutrient_id IS NULL THEN NULL ELSE lower(substr(hex(nutrient_id),1,8)||'-'||substr(hex(nutrient_id),9,4)||'-'||substr(hex(nutrient_id),13,4)||'-'||substr(hex(nutrient_id),17,4)||'-'||substr(hex(nutrient_id),21,12)) END AS nutrient_id,
    amount,
    unit
FROM main.food_log_nutrients;

CREATE TEMP VIEW meals_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    CASE WHEN user_id IS NULL THEN NULL ELSE lower(substr(hex(user_id),1,8)||'-'||substr(hex(user_id),9,4)||'-'||substr(hex(user_id),13,4)||'-'||substr(hex(user_id),17,4)||'-'||substr(hex(user_id),21,12)) END AS user_id,
    name,
    notes,
    total_quantity_amount,
    total_quantity_unit,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at,
    CASE WHEN updated_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (updated_at - (((updated_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((updated_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(updated_at AS TEXT)) END AS updated_at
FROM main.meals;

CREATE TEMP VIEW meal_components_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    CASE WHEN meal_id IS NULL THEN NULL ELSE lower(substr(hex(meal_id),1,8)||'-'||substr(hex(meal_id),9,4)||'-'||substr(hex(meal_id),13,4)||'-'||substr(hex(meal_id),17,4)||'-'||substr(hex(meal_id),21,12)) END AS meal_id,
    CASE WHEN component_product_id IS NULL THEN NULL ELSE lower(substr(hex(component_product_id),1,8)||'-'||substr(hex(component_product_id),9,4)||'-'||substr(hex(component_product_id),13,4)||'-'||substr(hex(component_product_id),17,4)||'-'||substr(hex(component_product_id),21,12)) END AS component_product_id,
    CASE WHEN component_meal_id IS NULL THEN NULL ELSE lower(substr(hex(component_meal_id),1,8)||'-'||substr(hex(component_meal_id),9,4)||'-'||substr(hex(component_meal_id),13,4)||'-'||substr(hex(component_meal_id),17,4)||'-'||substr(hex(component_meal_id),21,12)) END AS component_meal_id,
    quantity,
    unit,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at
FROM main.meal_components;

CREATE TEMP VIEW imports_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    source,
    status,
    CASE WHEN created_by IS NULL THEN NULL ELSE lower(substr(hex(created_by),1,8)||'-'||substr(hex(created_by),9,4)||'-'||substr(hex(created_by),13,4)||'-'||substr(hex(created_by),17,4)||'-'||substr(hex(created_by),21,12)) END AS created_by,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at,
    CASE WHEN committed_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (committed_at - (((committed_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((committed_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(committed_at AS TEXT)) END AS committed_at,
    CASE WHEN failed_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (failed_at - (((failed_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((failed_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(failed_at AS TEXT)) END AS failed_at,
    products_created,
    products_updated,
    nutrients_written,
    servings_written,
    errors_logged
FROM main.imports;

CREATE TEMP VIEW staging_products_v AS
SELECT
    CASE WHEN import_id IS NULL THEN NULL ELSE lower(substr(hex(import_id),1,8)||'-'||substr(hex(import_id),9,4)||'-'||substr(hex(import_id),13,4)||'-'||substr(hex(import_id),17,4)||'-'||substr(hex(import_id),21,12)) END AS import_id,
    source,
    source_id,
    barcode,
    name,
    brand,
    raw_payload,
    row_number
FROM main.staging_products;

CREATE TEMP VIEW staging_product_nutrients_v AS
SELECT
    CASE WHEN import_id IS NULL THEN NULL ELSE lower(substr(hex(import_id),1,8)||'-'||substr(hex(import_id),9,4)||'-'||substr(hex(import_id),13,4)||'-'||substr(hex(import_id),17,4)||'-'||substr(hex(import_id),21,12)) END AS import_id,
    source,
    source_id,
    nutrient_code,
    amount_per_100g,
    raw_payload,
    row_number
FROM main.staging_product_nutrients;

CREATE TEMP VIEW staging_product_servings_v AS
SELECT
    CASE WHEN import_id IS NULL THEN NULL ELSE lower(substr(hex(import_id),1,8)||'-'||substr(hex(import_id),9,4)||'-'||substr(hex(import_id),13,4)||'-'||substr(hex(import_id),17,4)||'-'||substr(hex(import_id),21,12)) END AS import_id,
    source,
    source_id,
    unit,
    grams_per_unit,
    raw_payload,
    row_number
FROM main.staging_product_servings;

CREATE TEMP VIEW staging_product_categories_v AS
SELECT
    CASE WHEN import_id IS NULL THEN NULL ELSE lower(substr(hex(import_id),1,8)||'-'||substr(hex(import_id),9,4)||'-'||substr(hex(import_id),13,4)||'-'||substr(hex(import_id),17,4)||'-'||substr(hex(import_id),21,12)) END AS import_id,
    source,
    source_id,
    category
FROM main.staging_product_categories;

CREATE TEMP VIEW import_errors_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    CASE WHEN import_id IS NULL THEN NULL ELSE lower(substr(hex(import_id),1,8)||'-'||substr(hex(import_id),9,4)||'-'||substr(hex(import_id),13,4)||'-'||substr(hex(import_id),17,4)||'-'||substr(hex(import_id),21,12)) END AS import_id,
    row_number,
    error,
    raw_payload,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at
FROM main.import_errors;

CREATE TEMP VIEW goal_target_versions_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    CASE WHEN user_id IS NULL THEN NULL ELSE lower(substr(hex(user_id),1,8)||'-'||substr(hex(user_id),9,4)||'-'||substr(hex(user_id),13,4)||'-'||substr(hex(user_id),17,4)||'-'||substr(hex(user_id),21,12)) END AS user_id,
    effective_from,
    calorie_target,
    protein_target_g,
    carbs_target_g,
    fat_target_g,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at,
    CASE WHEN updated_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (updated_at - (((updated_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((updated_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(updated_at AS TEXT)) END AS updated_at
FROM main.goal_target_versions;

CREATE TEMP VIEW diary_preferences_v AS
SELECT
    CASE WHEN user_id IS NULL THEN NULL ELSE lower(substr(hex(user_id),1,8)||'-'||substr(hex(user_id),9,4)||'-'||substr(hex(user_id),13,4)||'-'||substr(hex(user_id),17,4)||'-'||substr(hex(user_id),21,12)) END AS user_id,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at,
    CASE WHEN updated_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (updated_at - (((updated_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((updated_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(updated_at AS TEXT)) END AS updated_at
FROM main.diary_preferences;

CREATE TEMP VIEW diary_preference_meal_slots_v AS
SELECT
    CASE WHEN user_id IS NULL THEN NULL ELSE lower(substr(hex(user_id),1,8)||'-'||substr(hex(user_id),9,4)||'-'||substr(hex(user_id),13,4)||'-'||substr(hex(user_id),17,4)||'-'||substr(hex(user_id),21,12)) END AS user_id,
    meal_slot
FROM main.diary_preference_meal_slots;

CREATE TEMP VIEW api_keys_v AS
SELECT
    CASE WHEN id IS NULL THEN NULL ELSE lower(substr(hex(id),1,8)||'-'||substr(hex(id),9,4)||'-'||substr(hex(id),13,4)||'-'||substr(hex(id),17,4)||'-'||substr(hex(id),21,12)) END AS id,
    CASE WHEN identity_id IS NULL THEN NULL ELSE lower(substr(hex(identity_id),1,8)||'-'||substr(hex(identity_id),9,4)||'-'||substr(hex(identity_id),13,4)||'-'||substr(hex(identity_id),17,4)||'-'||substr(hex(identity_id),21,12)) END AS identity_id,
    CASE WHEN identity_security_stamp IS NULL THEN NULL ELSE lower(substr(hex(identity_security_stamp),1,8)||'-'||substr(hex(identity_security_stamp),9,4)||'-'||substr(hex(identity_security_stamp),13,4)||'-'||substr(hex(identity_security_stamp),17,4)||'-'||substr(hex(identity_security_stamp),21,12)) END AS identity_security_stamp,
    name,
    token_hash,
    token_hint,
    scope,
    CASE WHEN created_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (created_at - (((created_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((created_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(created_at AS TEXT)) END AS created_at,
    CASE WHEN last_used_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (last_used_at - (((last_used_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((last_used_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(last_used_at AS TEXT)) END AS last_used_at,
    CASE WHEN expires_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (expires_at - (((expires_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((expires_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(expires_at AS TEXT)) END AS expires_at,
    CASE WHEN revoked_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%S', (revoked_at - (((revoked_at % 1000000) + 1000000) % 1000000)) / 1000000, 'unixepoch') || '.' || printf('%06d', ((revoked_at % 1000000) + 1000000) % 1000000) || 'Z', CAST(revoked_at AS TEXT)) END AS revoked_at
FROM main.api_keys;
