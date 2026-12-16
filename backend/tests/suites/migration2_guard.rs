use calco_backend::db::DbPool;

const MIGRATION_2_VERSION: i64 = 20261217000000;

const PARITY_SEED: &str = r#"
INSERT INTO imports (id, source) VALUES ('00000000-0000-0000-0000-000000000001', 'OFF');

INSERT INTO staging_products (import_id, source, source_id, name, categories)
VALUES ('00000000-0000-0000-0000-000000000001', 'OFF', 'guard-staging', 'Guard staged',
        ARRAY['staged-cat', 'staged-cat']);
INSERT INTO staging_product_categories (import_id, source, source_id, category)
VALUES ('00000000-0000-0000-0000-000000000001', 'OFF', 'guard-staging', 'staged-cat');

INSERT INTO products (id, source, source_id, visibility, name, categories)
VALUES ('00000000-0000-0000-0000-000000000002', 'OFF', 'guard-product', 'global',
        'Guard product', ARRAY['dairy', 'dairy', '']);
INSERT INTO product_categories (product_id, category)
VALUES ('00000000-0000-0000-0000-000000000002', 'dairy');

INSERT INTO identities (id, username, password_hash, role, status,
                        created_at, updated_at, session_security_stamp)
VALUES ('00000000-0000-0000-0000-000000000003', 'guard-user', 'test-password-hash',
        'user', 'active', now(), now(), '00000000-0000-0000-0000-000000000009');
INSERT INTO user_profiles (id, identity_id, display_name, created_at, updated_at)
VALUES ('00000000-0000-0000-0000-000000000004', '00000000-0000-0000-0000-000000000003',
        'Guard User', now(), now());

INSERT INTO diary_preferences (user_id, enabled_meal_slots)
VALUES ('00000000-0000-0000-0000-000000000004', ARRAY['lunch', 'lunch']);
INSERT INTO diary_preference_meal_slots (user_id, meal_slot)
VALUES ('00000000-0000-0000-0000-000000000004', 'lunch');
"#;

const SCENARIOS: &[(&str, &str)] = &[
    (
        "products: legacy value without child row",
        "DELETE FROM product_categories WHERE product_id = '00000000-0000-0000-0000-000000000002'",
    ),
    (
        "products: child row absent from legacy array",
        "INSERT INTO product_categories (product_id, category) VALUES ('00000000-0000-0000-0000-000000000002', 'extra-cat')",
    ),
    (
        "staging: legacy value without child row",
        "DELETE FROM staging_product_categories WHERE import_id = '00000000-0000-0000-0000-000000000001'",
    ),
    (
        "staging: child row absent from legacy array",
        "INSERT INTO staging_product_categories (import_id, source, source_id, category) VALUES ('00000000-0000-0000-0000-000000000001', 'OFF', 'guard-staging', 'extra-staged')",
    ),
    (
        "diary: legacy value without child row",
        "UPDATE diary_preferences SET enabled_meal_slots = ARRAY['lunch', 'dinner'] WHERE user_id = '00000000-0000-0000-0000-000000000004'",
    ),
    (
        "diary: child row absent from legacy array",
        "INSERT INTO diary_preference_meal_slots (user_id, meal_slot) VALUES ('00000000-0000-0000-0000-000000000004', 'dinner')",
    ),
    (
        "diary: parent with zero child rows",
        "DELETE FROM diary_preference_meal_slots WHERE user_id = '00000000-0000-0000-0000-000000000004'",
    ),
    (
        "soft-deleted product still checked",
        "INSERT INTO products (id, source, source_id, visibility, name, categories, deleted_at) VALUES ('00000000-0000-0000-0000-000000000005', 'OFF', 'guard-deleted', 'global', 'Guard deleted', ARRAY['ghost'], now())",
    ),
];

async fn legacy_column_count(pool: &DbPool) -> i64 {
    sqlx::query_scalar(
        "SELECT COUNT(*) FROM information_schema.columns \
         WHERE table_schema = 'public' AND ( \
           (table_name = 'products' AND column_name = 'categories') OR \
           (table_name = 'staging_products' AND column_name = 'categories') OR \
           (table_name = 'diary_preferences' AND column_name = 'enabled_meal_slots'))",
    )
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn index_count(pool: &DbPool, index_name: &str) -> i64 {
    sqlx::query_scalar(
        "SELECT COUNT(*) FROM pg_indexes WHERE schemaname = 'public' AND indexname = $1",
    )
    .bind(index_name)
    .fetch_one(pool)
    .await
    .unwrap()
}

#[sqlx::test(migrations = false)]
async fn migration2_guard_rejects_array_child_divergence_and_drops_columns_on_parity(pool: DbPool) {
    let migrator = sqlx::migrate!("migrations/postgres");
    let migration2 = migrator
        .iter()
        .find(|m| m.version == MIGRATION_2_VERSION)
        .expect("Migration 2 must exist (update the const if it is renumbered)")
        .clone();
    let pre_migrations: Vec<_> = migrator
        .iter()
        .filter(|m| m.version < MIGRATION_2_VERSION)
        .collect();

    // 1. Apply every migration before Migration 2 by hand, honouring no_tx.
    if pre_migrations.iter().any(|migration| migration.no_tx) {
        for migration in pre_migrations {
            if migration.no_tx {
                sqlx::raw_sql(migration.sql.clone())
                    .execute(&pool)
                    .await
                    .unwrap_or_else(|e| panic!("pre-migration {} failed: {e}", migration.version));
            } else {
                let mut tx = pool.begin().await.unwrap();
                sqlx::raw_sql(migration.sql.clone())
                    .execute(&mut *tx)
                    .await
                    .unwrap_or_else(|e| panic!("pre-migration {} failed: {e}", migration.version));
                tx.commit().await.unwrap();
            }
        }
    } else {
        let mut tx = pool.begin().await.unwrap();
        for migration in pre_migrations {
            sqlx::raw_sql(migration.sql.clone())
                .execute(&mut *tx)
                .await
                .unwrap_or_else(|e| panic!("pre-migration {} failed: {e}", migration.version));
        }
        tx.commit().await.unwrap();
    }

    // 2. Seed parity data (committed).
    sqlx::raw_sql(PARITY_SEED).execute(&pool).await.unwrap();

    // 3. Each divergence must abort the guard and roll back the DDL.
    for (label, mutation) in SCENARIOS {
        let mut tx = pool.begin().await.unwrap();
        sqlx::raw_sql(sqlx::AssertSqlSafe(*mutation))
            .execute(&mut *tx)
            .await
            .unwrap();
        let error = sqlx::raw_sql(migration2.sql.clone())
            .execute(&mut *tx)
            .await
            .err()
            .unwrap_or_else(|| panic!("{label}: guard must reject"));
        let message = error.to_string();
        assert!(
            message.contains("Migration 2 parity guard failed"),
            "{label}: {message}"
        );
        assert!(message.contains("d08bbabe"), "{label}: {message}");
        tx.rollback().await.unwrap();
        assert_eq!(
            legacy_column_count(&pool).await,
            3,
            "{label}: drops must roll back"
        );
    }

    // 4. Parity data applies cleanly and only the legacy pieces disappear.
    let mut tx = pool.begin().await.unwrap();
    sqlx::raw_sql(migration2.sql.clone())
        .execute(&mut *tx)
        .await
        .expect("parity data must pass the guard");
    tx.commit().await.unwrap();

    assert_eq!(legacy_column_count(&pool).await, 0);
    // GIN array index gone; trigram indexes (and pg_trgm) kept.
    assert_eq!(index_count(&pool, "products_categories_gin_idx").await, 0);
    assert_eq!(
        index_count(&pool, "products_name_trgm_idx").await
            + index_count(&pool, "products_brand_trgm_idx").await,
        2
    );
    // Child rows and diary parent survive the DDL.
    let counts: (i64, i64, i64) = sqlx::query_as(
        "SELECT (SELECT COUNT(*) FROM product_categories),
                (SELECT COUNT(*) FROM staging_product_categories),
                (SELECT COUNT(*) FROM diary_preference_meal_slots)",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(counts, (1, 1, 1));
    assert_eq!(
        sqlx::query_scalar::<_, i64>("SELECT COUNT(*) FROM diary_preferences")
            .fetch_one(&pool)
            .await
            .unwrap(),
        1
    );
}
