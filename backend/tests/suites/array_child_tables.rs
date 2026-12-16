//! Step B, Migration 2 schema oracle on a fresh migrated database:
//! the child tables/indexes/FKs/checks survive and behave, while the
//! legacy array columns, their constraints, and the categories GIN
//! index are gone.

use calco_backend::db::{DbPool, DbTimestamp};
use uuid::Uuid;

async fn seed_profile(pool: &DbPool) -> Uuid {
    let identity_id = Uuid::new_v4();
    let user_id = Uuid::new_v4();
    let now = DbTimestamp::now();
    sqlx::query(
        "INSERT INTO identities (id, username, password_hash, role, status, created_at, updated_at, session_security_stamp) \
         VALUES ($1, $2, 'test-password-hash', 'user', 'active', $3, $3, $4)",
    )
    .bind(identity_id)
    .bind(format!("array-child-{identity_id}"))
    .bind(now)
    .bind(Uuid::new_v4())
    .execute(pool)
    .await
    .expect("seed identity");
    sqlx::query(
        "INSERT INTO user_profiles (id, identity_id, display_name, created_at, updated_at) \
         VALUES ($1, $2, 'Array Child', $3, $3)",
    )
    .bind(user_id)
    .bind(identity_id)
    .bind(now)
    .execute(pool)
    .await
    .expect("seed user profile");
    user_id
}

async fn seed_product(pool: &DbPool) -> Uuid {
    let product_id = Uuid::new_v4();
    let now = DbTimestamp::now();
    sqlx::query(
        "INSERT INTO products (id, source, source_id, visibility, name, created_at, updated_at) \
         VALUES ($1, 'OFF', 'array-child-product', 'global', 'Array Child Product', $2, $2)",
    )
    .bind(product_id)
    .bind(now)
    .execute(pool)
    .await
    .expect("seed product");
    product_id
}

#[sqlx::test(migrations = "migrations/postgres")]
async fn migration2_child_tables_exist_and_legacy_columns_are_absent(pool: DbPool) {
    let tables: Vec<String> = sqlx::query_scalar(
        "SELECT table_name FROM information_schema.tables \
         WHERE table_schema = 'public' AND table_name IN \
           ('product_categories', 'staging_product_categories', 'diary_preference_meal_slots') \
         ORDER BY table_name",
    )
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(
        tables,
        vec![
            "diary_preference_meal_slots",
            "product_categories",
            "staging_product_categories"
        ]
    );

    // Migration 2 dropped all three legacy array columns.
    let legacy_columns: Vec<String> = sqlx::query_scalar(
        "SELECT table_name || '.' || column_name FROM information_schema.columns \
         WHERE table_schema = 'public' AND ( \
           (table_name = 'products' AND column_name = 'categories') OR \
           (table_name = 'staging_products' AND column_name = 'categories') OR \
           (table_name = 'diary_preferences' AND column_name = 'enabled_meal_slots')) \
         ORDER BY 1",
    )
    .fetch_all(&pool)
    .await
    .unwrap();
    assert!(
        legacy_columns.is_empty(),
        "legacy columns remain: {legacy_columns:?}"
    );

    let category_index_count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM pg_indexes \
         WHERE schemaname = 'public' AND indexname = 'product_categories_category_idx'",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(category_index_count, 1);

    let legacy_index_count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM pg_indexes \
         WHERE schemaname = 'public' AND indexname = 'products_categories_gin_idx'",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(legacy_index_count, 0);
}

#[sqlx::test(migrations = "migrations/postgres")]
async fn migration2_child_constraints_and_cascades(pool: DbPool) {
    let user_id = seed_profile(&pool).await;
    let product_id = seed_product(&pool).await;
    let now = DbTimestamp::now();

    // Happy-path child rows.
    sqlx::query("INSERT INTO product_categories (product_id, category) VALUES ($1, 'dairy')")
        .bind(product_id)
        .execute(&pool)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO diary_preferences (user_id, created_at, updated_at) \
         VALUES ($1, $2, $2)",
    )
    .bind(user_id)
    .bind(now)
    .execute(&pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO diary_preference_meal_slots (user_id, meal_slot) VALUES ($1, 'lunch')",
    )
    .bind(user_id)
    .execute(&pool)
    .await
    .unwrap();

    // Blank category rejected by CHECK.
    let blank =
        sqlx::query("INSERT INTO product_categories (product_id, category) VALUES ($1, '   ')")
            .bind(product_id)
            .execute(&pool)
            .await;
    assert!(blank.is_err(), "blank category must violate CHECK");

    // Duplicate (product, category) rejected by the primary key.
    let duplicate =
        sqlx::query("INSERT INTO product_categories (product_id, category) VALUES ($1, 'dairy')")
            .bind(product_id)
            .execute(&pool)
            .await;
    assert!(duplicate.is_err(), "duplicate category must violate PK");

    // Unknown meal slot rejected by CHECK.
    let bad_slot = sqlx::query(
        "INSERT INTO diary_preference_meal_slots (user_id, meal_slot) VALUES ($1, 'brunch')",
    )
    .bind(user_id)
    .execute(&pool)
    .await;
    assert!(bad_slot.is_err(), "unknown meal slot must violate CHECK");

    // Staging child row without a staging parent rejected by FK.
    let orphan = sqlx::query(
        "INSERT INTO staging_product_categories (import_id, source, source_id, category) \
         VALUES ($1, 'OFF', 'missing-parent', 'dairy')",
    )
    .bind(Uuid::new_v4())
    .execute(&pool)
    .await;
    assert!(orphan.is_err(), "orphan staging category must violate FK");

    // ON DELETE CASCADE: removing the product removes its categories;
    // removing the user removes their diary slots.
    sqlx::query("DELETE FROM products WHERE id = $1")
        .bind(product_id)
        .execute(&pool)
        .await
        .unwrap();
    let remaining_categories: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM product_categories WHERE product_id = $1")
            .bind(product_id)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(remaining_categories, 0);

    sqlx::query("DELETE FROM user_profiles WHERE id = $1")
        .bind(user_id)
        .execute(&pool)
        .await
        .unwrap();
    let remaining_slots: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM diary_preference_meal_slots WHERE user_id = $1")
            .bind(user_id)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(remaining_slots, 0);
}

#[sqlx::test(migrations = "migrations/postgres")]
async fn migration2_staging_constraints_cascade_and_orphan_fks(pool: DbPool) {
    let now = DbTimestamp::now();
    let import_id = Uuid::new_v4();

    sqlx::query("INSERT INTO imports (id, source, created_at) VALUES ($1, 'OFF', $2)")
        .bind(import_id)
        .bind(now)
        .execute(&pool)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO staging_products (import_id, source, source_id, name) \
         VALUES ($1, 'OFF', 'cascade-probe', 'Cascade Probe')",
    )
    .bind(import_id)
    .execute(&pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO staging_product_categories (import_id, source, source_id, category) \
         VALUES ($1, 'OFF', 'cascade-probe', 'dairy')",
    )
    .bind(import_id)
    .execute(&pool)
    .await
    .unwrap();

    // Blank staging category rejected by CHECK.
    let blank = sqlx::query(
        "INSERT INTO staging_product_categories (import_id, source, source_id, category) \
         VALUES ($1, 'OFF', 'cascade-probe', '  ')",
    )
    .bind(import_id)
    .execute(&pool)
    .await;
    assert!(blank.is_err(), "blank staging category must violate CHECK");

    // Orphan child rows rejected by FKs on all three child tables.
    let orphan_product =
        sqlx::query("INSERT INTO product_categories (product_id, category) VALUES ($1, 'dairy')")
            .bind(Uuid::new_v4())
            .execute(&pool)
            .await;
    assert!(
        orphan_product.is_err(),
        "orphan product category must violate FK"
    );

    let orphan_slot = sqlx::query(
        "INSERT INTO diary_preference_meal_slots (user_id, meal_slot) VALUES ($1, 'lunch')",
    )
    .bind(Uuid::new_v4())
    .execute(&pool)
    .await;
    assert!(orphan_slot.is_err(), "orphan diary slot must violate FK");

    // ON DELETE CASCADE from the staging parent.
    sqlx::query(
        "DELETE FROM staging_products WHERE import_id = $1 AND source_id = 'cascade-probe'",
    )
    .bind(import_id)
    .execute(&pool)
    .await
    .unwrap();
    let remaining: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM staging_product_categories WHERE import_id = $1")
            .bind(import_id)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(
        remaining, 0,
        "deleting the staging parent must cascade to child rows"
    );
}
