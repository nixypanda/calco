-- SQLite baseline for CalCo: the final schema after all Postgres migrations
-- plus the Part 1 SQLite portability changes.
--
-- Encodings:
--   UUIDs           16-byte BLOB, length CHECK on every UUID column
--   timestamps      INTEGER microseconds since 1970-01-01T00:00:00Z (> 0)
--   dates           TEXT 'YYYY-MM-DD' with GLOB CHECK
--   amounts         REAL
--   JSON            TEXT with json_valid() CHECK
--   tables          STRICT (wrong-typed writes error instead of coercing)
--
-- The Postgres-only objects (pg_trgm, GIN/trigram indexes, gen_random_uuid()
-- and now() defaults, NOT VALID steps, legacy array columns) are deliberately
-- absent. The baseline seeds the 12 units and 26 nutrients (including
-- ADDED_SUGAR_G) with fixed deterministic UUIDv5 ids; Postgres generated its
-- nutrient ids with gen_random_uuid().

CREATE TABLE identities (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    username TEXT NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    role TEXT NOT NULL
        CONSTRAINT identities_role_check CHECK (role IN ('user', 'admin')),
    status TEXT NOT NULL
        CONSTRAINT identities_status_check CHECK (status IN ('active', 'disabled')),
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0),
    updated_at INTEGER NOT NULL
        CONSTRAINT ts_updated_at CHECK (updated_at > 0),
    session_security_stamp BLOB NOT NULL
        CONSTRAINT uuid_session_security_stamp
        CHECK (length(session_security_stamp) = 16)
) STRICT;

CREATE TABLE user_profiles (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    identity_id BLOB NOT NULL UNIQUE
        CONSTRAINT uuid_identity_id CHECK (length(identity_id) = 16)
        REFERENCES identities(id),
    display_name TEXT NOT NULL,
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0),
    updated_at INTEGER NOT NULL
        CONSTRAINT ts_updated_at CHECK (updated_at > 0)
) STRICT;

CREATE TABLE sessions (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    identity_id BLOB NOT NULL
        CONSTRAINT uuid_identity_id CHECK (length(identity_id) = 16)
        REFERENCES identities(id),
    session_token_hash TEXT NOT NULL UNIQUE,
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0),
    last_seen_at INTEGER NOT NULL
        CONSTRAINT ts_last_seen_at CHECK (last_seen_at > 0),
    expires_at INTEGER NOT NULL
        CONSTRAINT ts_expires_at CHECK (expires_at > 0),
    revoked_at INTEGER
        CONSTRAINT ts_revoked_at CHECK (revoked_at IS NULL OR revoked_at > 0),
    identity_security_stamp BLOB NOT NULL
        CONSTRAINT uuid_identity_security_stamp
        CHECK (length(identity_security_stamp) = 16)
) STRICT;

CREATE TABLE auth_audit_events (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    actor_identity_id BLOB
        CONSTRAINT uuid_actor_identity_id
        CHECK (actor_identity_id IS NULL OR length(actor_identity_id) = 16)
        REFERENCES identities(id),
    target_identity_id BLOB
        CONSTRAINT uuid_target_identity_id
        CHECK (target_identity_id IS NULL OR length(target_identity_id) = 16)
        REFERENCES identities(id),
    event_type TEXT NOT NULL,
    metadata TEXT NOT NULL DEFAULT '{}'
        CONSTRAINT json_metadata CHECK (json_valid(metadata)),
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0)
) STRICT;

CREATE TABLE nutrients (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    code TEXT NOT NULL,
    name TEXT NOT NULL,
    unit TEXT NOT NULL,
    category TEXT NOT NULL,
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0)
) STRICT;

CREATE UNIQUE INDEX nutrients_code_idx ON nutrients (code);

CREATE TABLE units (
    code TEXT NOT NULL PRIMARY KEY,
    name TEXT NOT NULL,
    kind TEXT NOT NULL,
    canonical_grams REAL
) STRICT;

CREATE TABLE products (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    source TEXT NOT NULL,
    source_id TEXT,
    user_id BLOB
        CONSTRAINT uuid_user_id CHECK (user_id IS NULL OR length(user_id) = 16)
        REFERENCES user_profiles(id),
    visibility TEXT NOT NULL DEFAULT 'global',
    barcode TEXT,
    name TEXT NOT NULL,
    brand TEXT,
    default_quantity REAL,
    default_unit TEXT,
    deleted_at INTEGER
        CONSTRAINT ts_deleted_at CHECK (deleted_at IS NULL OR deleted_at > 0),
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0),
    updated_at INTEGER NOT NULL
        CONSTRAINT ts_updated_at CHECK (updated_at > 0),
    UNIQUE (source, source_id),
    CONSTRAINT products_source_known
        CHECK (source IN ('USER', 'OFF', 'USDA', 'IFCT', 'INDB')),
    CONSTRAINT products_visibility_global_only
        CHECK (visibility = 'global'),
    CONSTRAINT products_default_quantity_positive
        CHECK (default_quantity IS NULL OR default_quantity > 0),
    CONSTRAINT products_origin_consistent
    CHECK (
        (
            source = 'USER'
            AND user_id IS NOT NULL
            AND source_id IS NULL
            AND barcode IS NULL
        )
        OR
        (
            source IN ('OFF', 'USDA', 'IFCT', 'INDB')
            AND user_id IS NULL
            AND source_id IS NOT NULL
            AND trim(source_id) <> ''
        )
    )
) STRICT;

CREATE TABLE product_nutrients (
    product_id BLOB NOT NULL
        CONSTRAINT uuid_product_id CHECK (length(product_id) = 16)
        REFERENCES products(id) ON DELETE CASCADE,
    nutrient_id BLOB NOT NULL
        CONSTRAINT uuid_nutrient_id CHECK (length(nutrient_id) = 16)
        REFERENCES nutrients(id),
    amount_per_100g REAL NOT NULL,
    source TEXT,
    confidence TEXT,
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0),
    updated_at INTEGER NOT NULL
        CONSTRAINT ts_updated_at CHECK (updated_at > 0),
    PRIMARY KEY (product_id, nutrient_id),
    CONSTRAINT product_nutrients_amount_non_negative
        CHECK (amount_per_100g >= 0)
) STRICT;

CREATE TABLE product_servings (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    product_id BLOB NOT NULL
        CONSTRAINT uuid_product_id CHECK (length(product_id) = 16)
        REFERENCES products(id) ON DELETE CASCADE,
    unit TEXT NOT NULL,
    grams_per_unit REAL NOT NULL,
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0),
    position INTEGER NOT NULL,
    CONSTRAINT product_servings_product_position_unique
        UNIQUE (product_id, position),
    CONSTRAINT product_servings_product_unit_unique
        UNIQUE (product_id, unit),
    CONSTRAINT product_servings_grams_per_unit_positive
        CHECK (grams_per_unit > 0),
    CONSTRAINT product_servings_position_non_negative
        CHECK (position >= 0)
) STRICT;

CREATE TABLE product_categories (
    product_id BLOB NOT NULL
        CONSTRAINT uuid_product_id CHECK (length(product_id) = 16)
        REFERENCES products(id) ON DELETE CASCADE,
    category TEXT NOT NULL
        CONSTRAINT product_categories_category_check CHECK (trim(category) <> ''),
    PRIMARY KEY (product_id, category)
) STRICT;

CREATE TABLE food_logs (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    user_id BLOB NOT NULL
        CONSTRAINT uuid_user_id CHECK (length(user_id) = 16)
        REFERENCES user_profiles(id),
    meal_slot TEXT,
    item_product_id BLOB
        CONSTRAINT uuid_item_product_id
        CHECK (item_product_id IS NULL OR length(item_product_id) = 16)
        REFERENCES products(id),
    item_meal_id BLOB
        CONSTRAINT uuid_item_meal_id
        CHECK (item_meal_id IS NULL OR length(item_meal_id) = 16),
    quantity REAL NOT NULL,
    unit TEXT NOT NULL,
    notes TEXT,
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0),
    updated_at INTEGER NOT NULL
        CONSTRAINT ts_updated_at CHECK (updated_at > 0),
    item_name TEXT NOT NULL,
    item_brand TEXT,
    log_date TEXT NOT NULL
        CONSTRAINT date_log_date
        CHECK (log_date GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'),
    device_timezone TEXT,
    idempotency_key TEXT,
    request_fingerprint TEXT,
    CONSTRAINT exactly_one_item CHECK (
        (item_product_id IS NOT NULL) + (item_meal_id IS NOT NULL) <= 1
    ),
    CONSTRAINT food_logs_idempotency_fields
        CHECK (request_fingerprint IS NULL OR idempotency_key IS NOT NULL),
    CONSTRAINT food_logs_idempotency_key_length
        CHECK (
            idempotency_key IS NULL
            OR (
                length(idempotency_key) >= 1
                AND length(idempotency_key) <= 128
            )
        ),
    CONSTRAINT food_logs_request_fingerprint_format
        CHECK (
            request_fingerprint IS NULL
            OR (
                length(request_fingerprint) = 64
                AND request_fingerprint NOT GLOB '*[^0-9a-f]*'
            )
        )
) STRICT;

CREATE TABLE food_log_nutrients (
    food_log_id BLOB NOT NULL
        CONSTRAINT uuid_food_log_id CHECK (length(food_log_id) = 16)
        REFERENCES food_logs(id) ON DELETE CASCADE,
    nutrient_id BLOB NOT NULL
        CONSTRAINT uuid_nutrient_id CHECK (length(nutrient_id) = 16)
        REFERENCES nutrients(id),
    amount REAL NOT NULL,
    unit TEXT NOT NULL,
    PRIMARY KEY (food_log_id, nutrient_id)
) STRICT;

CREATE TABLE meals (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    user_id BLOB NOT NULL
        CONSTRAINT uuid_user_id CHECK (length(user_id) = 16)
        REFERENCES user_profiles(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    notes TEXT,
    total_quantity_amount REAL,
    total_quantity_unit TEXT,
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0),
    updated_at INTEGER NOT NULL
        CONSTRAINT ts_updated_at CHECK (updated_at > 0)
) STRICT;

CREATE TABLE meal_components (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    meal_id BLOB NOT NULL
        CONSTRAINT uuid_meal_id CHECK (length(meal_id) = 16)
        REFERENCES meals(id) ON DELETE CASCADE,
    component_product_id BLOB
        CONSTRAINT uuid_component_product_id
        CHECK (component_product_id IS NULL OR length(component_product_id) = 16)
        REFERENCES products(id) ON DELETE SET NULL,
    component_meal_id BLOB
        CONSTRAINT uuid_component_meal_id
        CHECK (component_meal_id IS NULL OR length(component_meal_id) = 16)
        REFERENCES meals(id) ON DELETE SET NULL,
    quantity REAL NOT NULL,
    unit TEXT NOT NULL,
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0),
    CONSTRAINT meal_components_item_check CHECK (
        (component_product_id IS NOT NULL AND component_meal_id IS NULL)
        OR (component_product_id IS NULL AND component_meal_id IS NOT NULL)
    )
) STRICT;

CREATE TABLE imports (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    source TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',
    created_by BLOB
        CONSTRAINT uuid_created_by
        CHECK (created_by IS NULL OR length(created_by) = 16)
        REFERENCES user_profiles(id),
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0),
    committed_at INTEGER
        CONSTRAINT ts_committed_at
        CHECK (committed_at IS NULL OR committed_at > 0),
    failed_at INTEGER
        CONSTRAINT ts_failed_at CHECK (failed_at IS NULL OR failed_at > 0),
    products_created INTEGER
        CONSTRAINT imports_products_created_check CHECK (products_created >= 0),
    products_updated INTEGER
        CONSTRAINT imports_products_updated_check CHECK (products_updated >= 0),
    nutrients_written INTEGER
        CONSTRAINT imports_nutrients_written_check
        CHECK (nutrients_written >= 0),
    servings_written INTEGER
        CONSTRAINT imports_servings_written_check
        CHECK (servings_written >= 0),
    errors_logged INTEGER
        CONSTRAINT imports_errors_logged_check CHECK (errors_logged >= 0)
) STRICT;

CREATE TABLE staging_products (
    import_id BLOB NOT NULL
        CONSTRAINT uuid_import_id CHECK (length(import_id) = 16)
        REFERENCES imports(id) ON DELETE CASCADE,
    source TEXT NOT NULL,
    source_id TEXT NOT NULL,
    barcode TEXT,
    name TEXT NOT NULL,
    brand TEXT,
    raw_payload TEXT
        CONSTRAINT json_raw_payload
        CHECK (raw_payload IS NULL OR json_valid(raw_payload)),
    row_number INTEGER,
    PRIMARY KEY (import_id, source, source_id)
) STRICT;

CREATE TABLE staging_product_nutrients (
    import_id BLOB NOT NULL
        CONSTRAINT uuid_import_id CHECK (length(import_id) = 16)
        REFERENCES imports(id) ON DELETE CASCADE,
    source TEXT NOT NULL,
    source_id TEXT NOT NULL,
    nutrient_code TEXT NOT NULL,
    amount_per_100g REAL NOT NULL,
    raw_payload TEXT
        CONSTRAINT json_raw_payload
        CHECK (raw_payload IS NULL OR json_valid(raw_payload)),
    row_number INTEGER,
    PRIMARY KEY (import_id, source, source_id, nutrient_code)
) STRICT;

CREATE TABLE staging_product_servings (
    import_id BLOB NOT NULL
        CONSTRAINT uuid_import_id CHECK (length(import_id) = 16)
        REFERENCES imports(id) ON DELETE CASCADE,
    source TEXT NOT NULL,
    source_id TEXT NOT NULL,
    unit TEXT NOT NULL,
    grams_per_unit REAL NOT NULL,
    raw_payload TEXT
        CONSTRAINT json_raw_payload
        CHECK (raw_payload IS NULL OR json_valid(raw_payload)),
    row_number INTEGER,
    PRIMARY KEY (import_id, source, source_id, unit),
    CONSTRAINT staging_product_servings_grams_per_unit_positive
        CHECK (grams_per_unit > 0)
) STRICT;

CREATE TABLE staging_product_categories (
    import_id BLOB NOT NULL
        CONSTRAINT uuid_import_id CHECK (length(import_id) = 16),
    source TEXT NOT NULL,
    source_id TEXT NOT NULL,
    category TEXT NOT NULL
        CONSTRAINT staging_product_categories_category_check
        CHECK (trim(category) <> ''),
    PRIMARY KEY (import_id, source, source_id, category),
    FOREIGN KEY (import_id, source, source_id)
        REFERENCES staging_products(import_id, source, source_id)
        ON DELETE CASCADE
) STRICT;

CREATE TABLE import_errors (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    import_id BLOB NOT NULL
        CONSTRAINT uuid_import_id CHECK (length(import_id) = 16)
        REFERENCES imports(id) ON DELETE CASCADE,
    row_number INTEGER,
    error TEXT NOT NULL,
    raw_payload TEXT
        CONSTRAINT json_raw_payload
        CHECK (raw_payload IS NULL OR json_valid(raw_payload)),
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0)
) STRICT;

CREATE TABLE goal_target_versions (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    user_id BLOB NOT NULL
        CONSTRAINT uuid_user_id CHECK (length(user_id) = 16)
        REFERENCES user_profiles(id) ON DELETE CASCADE,
    effective_from TEXT NOT NULL
        CONSTRAINT date_effective_from
        CHECK (effective_from GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'),
    calorie_target REAL NOT NULL,
    protein_target_g REAL NOT NULL,
    carbs_target_g REAL NOT NULL,
    fat_target_g REAL NOT NULL,
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0),
    updated_at INTEGER NOT NULL
        CONSTRAINT ts_updated_at CHECK (updated_at > 0),
    UNIQUE (user_id, effective_from)
) STRICT;

CREATE TABLE diary_preferences (
    user_id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_user_id CHECK (length(user_id) = 16)
        REFERENCES user_profiles(id) ON DELETE CASCADE,
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0),
    updated_at INTEGER NOT NULL
        CONSTRAINT ts_updated_at CHECK (updated_at > 0)
) STRICT;

CREATE TABLE diary_preference_meal_slots (
    user_id BLOB NOT NULL
        CONSTRAINT uuid_user_id CHECK (length(user_id) = 16)
        REFERENCES diary_preferences(user_id) ON DELETE CASCADE,
    meal_slot TEXT NOT NULL
        CONSTRAINT diary_preference_meal_slots_meal_slot_check
        CHECK (meal_slot IN ('breakfast', 'lunch', 'dinner', 'snack', 'late_night_snack')),
    PRIMARY KEY (user_id, meal_slot)
) STRICT;

CREATE TABLE api_keys (
    id BLOB NOT NULL PRIMARY KEY
        CONSTRAINT uuid_id CHECK (length(id) = 16),
    identity_id BLOB NOT NULL
        CONSTRAINT uuid_identity_id CHECK (length(identity_id) = 16)
        REFERENCES identities(id),
    identity_security_stamp BLOB NOT NULL
        CONSTRAINT uuid_identity_security_stamp
        CHECK (length(identity_security_stamp) = 16),
    name TEXT NOT NULL,
    token_hash TEXT NOT NULL UNIQUE,
    token_hint TEXT NOT NULL,
    scope TEXT NOT NULL
        CONSTRAINT api_keys_scope_check CHECK (scope IN ('read', 'read_write')),
    created_at INTEGER NOT NULL
        CONSTRAINT ts_created_at CHECK (created_at > 0),
    last_used_at INTEGER
        CONSTRAINT ts_last_used_at
        CHECK (last_used_at IS NULL OR last_used_at > 0),
    expires_at INTEGER
        CONSTRAINT ts_expires_at CHECK (expires_at IS NULL OR expires_at > 0),
    revoked_at INTEGER
        CONSTRAINT ts_revoked_at CHECK (revoked_at IS NULL OR revoked_at > 0),
    CONSTRAINT api_keys_name_length
        CHECK (length(name) >= 1 AND length(name) <= 64),
    CONSTRAINT api_keys_expiry_after_creation
        CHECK (expires_at IS NULL OR expires_at > created_at)
) STRICT;

CREATE INDEX identities_username_idx ON identities (username);
CREATE INDEX sessions_token_hash_idx ON sessions (session_token_hash);
CREATE INDEX sessions_identity_id_idx ON sessions (identity_id);
CREATE INDEX sessions_expires_at_idx ON sessions (expires_at);
CREATE INDEX products_barcode_idx ON products (barcode);
CREATE INDEX products_source_idx ON products (source);
CREATE INDEX products_user_id_idx ON products (user_id);
CREATE INDEX products_brand_idx ON products (brand);
CREATE INDEX idx_food_logs_user_date ON food_logs (user_id, log_date);
CREATE INDEX idx_food_logs_user_date_meal ON food_logs (user_id, log_date, meal_slot);
CREATE INDEX meal_components_meal_id_idx ON meal_components (meal_id);
CREATE INDEX meals_user_id_idx ON meals (user_id);
CREATE INDEX import_errors_import_id_idx ON import_errors (import_id);
CREATE INDEX staging_products_import_id_idx ON staging_products (import_id);
CREATE INDEX staging_nutrients_import_id_idx ON staging_product_nutrients (import_id);
CREATE INDEX staging_servings_import_id_idx ON staging_product_servings (import_id);
CREATE INDEX goal_target_versions_user_effective_from_idx
    ON goal_target_versions (user_id, effective_from DESC);
CREATE INDEX product_categories_category_idx ON product_categories (category);
CREATE INDEX api_keys_identity_id_idx ON api_keys (identity_id);
CREATE UNIQUE INDEX identities_single_admin_idx
    ON identities (role)
    WHERE role = 'admin';
CREATE UNIQUE INDEX food_logs_user_idempotency_key_idx
    ON food_logs (user_id, idempotency_key)
    WHERE idempotency_key IS NOT NULL;

INSERT INTO units (code, name, kind, canonical_grams) VALUES
    ('g', 'Gram', 'mass', 1.0),
    ('kg', 'Kilogram', 'mass', 1000.0),
    ('mg', 'Milligram', 'mass', 0.001),
    ('ug', 'Microgram', 'mass', 0.000001),
    ('ml', 'Millilitre', 'volume', NULL),
    ('l', 'Litre', 'volume', NULL),
    ('serving', 'Serving', 'serving', NULL),
    ('piece', 'Piece', 'count', NULL),
    ('packet', 'Packet', 'count', NULL),
    ('cup', 'Cup', 'volume', NULL),
    ('tbsp', 'Tablespoon', 'volume', NULL),
    ('tsp', 'Teaspoon', 'volume', NULL);

-- Deterministic nutrient ids: UUIDv5(NAMESPACE_URL, 'calco:nutrient:<code>').
INSERT INTO nutrients (id, code, name, unit, category, created_at) VALUES
    (X'A0495FF113DC5F34BF05F542E23DD568', 'ENERGY_KCAL', 'Energy', 'kcal', 'macro', 1767225600000000),
    (X'279375C6BFEA5285B016FC2060DAC0C5', 'PROTEIN_G', 'Protein', 'g', 'macro', 1767225600000000),
    (X'F33F5C1B3A195DBCB49C4B5B0674F992', 'CARBS_G', 'Carbohydrates', 'g', 'macro', 1767225600000000),
    (X'46FF4A297FCD588DB82B6D7083370EF7', 'FAT_G', 'Fat', 'g', 'macro', 1767225600000000),
    (X'2F1FC73CB9665667BFDB3A551CA0A80F', 'FIBER_G', 'Fiber', 'g', 'macro', 1767225600000000),
    (X'3595282B4923502B967CE5962FED0F59', 'SUGAR_G', 'Sugar', 'g', 'macro', 1767225600000000),
    (X'46DA16CABE01507CA8042D2D5F1D6558', 'SATURATED_FAT_G', 'Saturated Fat', 'g', 'macro', 1767225600000000),
    (X'79202A3DA4295128B8595AF758CFCDA8', 'TRANS_FAT_G', 'Trans Fat', 'g', 'macro', 1767225600000000),
    (X'186D2634D9355A11B2013D9039809F1B', 'SODIUM_MG', 'Sodium', 'mg', 'micro', 1767225600000000),
    (X'65E5D63E24945F1381F6154079E6E09F', 'CHOLESTEROL_MG', 'Cholesterol', 'mg', 'micro', 1767225600000000),
    (X'AC1A8C16ED61525AA6AAF2168F20DC6F', 'POTASSIUM_MG', 'Potassium', 'mg', 'micro', 1767225600000000),
    (X'C78DE5A72CC05161BD16E245A008FA58', 'CALCIUM_MG', 'Calcium', 'mg', 'micro', 1767225600000000),
    (X'1E84E020109858E1B99ECD878A30724F', 'IRON_MG', 'Iron', 'mg', 'micro', 1767225600000000),
    (X'818862483E2855BD9E31B15071977F38', 'MAGNESIUM_MG', 'Magnesium', 'mg', 'micro', 1767225600000000),
    (X'F002AC4CC80C51099609D2678F928B05', 'ZINC_MG', 'Zinc', 'mg', 'micro', 1767225600000000),
    (X'223158F530CD54F786F28E95048F2DDA', 'PHOSPHORUS_MG', 'Phosphorus', 'mg', 'micro', 1767225600000000),
    (X'F5205DB4ADE95B9BB6488753CA635CA0', 'VITAMIN_A_UG', 'Vitamin A', 'ug', 'micro', 1767225600000000),
    (X'25BD38D9E746578C8367759011BA1F96', 'VITAMIN_C_MG', 'Vitamin C', 'mg', 'micro', 1767225600000000),
    (X'15D2BA33A9C257A6BDB019D176C7B847', 'VITAMIN_D_UG', 'Vitamin D', 'ug', 'micro', 1767225600000000),
    (X'50EBE98CF4E357C789C1D9D30DA03682', 'VITAMIN_E_MG', 'Vitamin E', 'mg', 'micro', 1767225600000000),
    (X'6F16530C74A75AF0B1D1A1EB88824562', 'VITAMIN_B6_MG', 'Vitamin B6', 'mg', 'micro', 1767225600000000),
    (X'C227941FC8A75BE4AACCD1E0C3E4576C', 'VITAMIN_B12_UG', 'Vitamin B12', 'ug', 'micro', 1767225600000000),
    (X'C151BD3665F859E8ADDEC883BB7F169A', 'FOLATE_UG', 'Folate', 'ug', 'micro', 1767225600000000),
    (X'4C76A54F0EF85D6BB3D6A2E43649B7DF', 'MONOUNSATURATED_FAT_G', 'Monounsaturated Fat', 'g', 'macro', 1767225600000000),
    (X'B9E6DB38006C5F578D637DBAF50C862C', 'POLYUNSATURATED_FAT_G', 'Polyunsaturated Fat', 'g', 'macro', 1767225600000000),
    (X'A564AACE39095F82BB53D95D8526B693', 'ADDED_SUGAR_G', 'Added Sugars', 'g', 'macro', 1767225600000000);
