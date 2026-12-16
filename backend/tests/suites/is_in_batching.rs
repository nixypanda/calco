use calco_backend::auth::domain::{IdentityId, IdentityRepo};
use calco_backend::auth::infra::db::PgIdentityRepo;
use calco_backend::catalog::domain::{Category, ProductId, ProductRepo};
use calco_backend::catalog::infra::PgProductRepo;
use calco_backend::db::{DbPool, DbTimestamp};
use calco_backend::journal::food_log::domain::{
    DateRange, FoodLogItemRef, FoodLogListFilter, FoodLogRepo,
};
use calco_backend::journal::food_log::infra::PgFoodLogRepo;
use calco_backend::journal::meal::domain::MealId;
use calco_backend::shared::amount::Amount;
use chrono::NaiveDate;
use std::collections::HashSet;
use uuid::Uuid;

async fn seed_identity_and_profile(pool: &DbPool) -> Uuid {
    let identity_id = Uuid::new_v4();
    let user_id = Uuid::new_v4();
    let now = DbTimestamp::now();
    sqlx::query(
        "INSERT INTO identities (id, username, password_hash, role, status, created_at, updated_at, session_security_stamp) \
         VALUES ($1, $2, 'test-password-hash', 'user', 'active', $3, $3, $4)",
    )
    .bind(identity_id)
    .bind(format!("batch-{identity_id}"))
    .bind(now)
    .bind(Uuid::new_v4())
    .execute(pool)
    .await
    .expect("seed identity");
    sqlx::query(
        "INSERT INTO user_profiles (id, identity_id, display_name, created_at, updated_at) \
         VALUES ($1, $2, 'Batch User', $3, $3)",
    )
    .bind(user_id)
    .bind(identity_id)
    .bind(now)
    .execute(pool)
    .await
    .expect("seed user profile");
    user_id
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn product_child_loads_span_more_than_one_batch(pool: DbPool) {
    let user_id = seed_identity_and_profile(&pool).await;
    let now = DbTimestamp::now();
    let nutrient_id: Uuid =
        sqlx::query_scalar("SELECT id FROM nutrients WHERE code = 'ENERGY_KCAL'")
            .fetch_one(&pool)
            .await
            .expect("seeded nutrient id");

    for n in 1..=501i64 {
        let product_id = Uuid::new_v4();
        sqlx::query(
            "INSERT INTO products (id, source, source_id, user_id, visibility, name, created_at, updated_at) \
             VALUES ($1, 'USER', NULL, $2, 'global', $3, $4, $4)",
        )
        .bind(product_id)
        .bind(user_id)
        .bind(format!("Batch Food {n}"))
        .bind(now)
        .execute(&pool)
        .await
        .expect("seed product");

        sqlx::query("INSERT INTO product_categories (product_id, category) VALUES ($1, $2)")
            .bind(product_id)
            .bind(format!("batch-cat-{n}"))
            .execute(&pool)
            .await
            .expect("seed product category");

        sqlx::query(
            "INSERT INTO product_nutrients (product_id, nutrient_id, amount_per_100g, created_at, updated_at) \
             VALUES ($1, $2, $3, $4, $4)",
        )
        .bind(product_id)
        .bind(nutrient_id)
        .bind(Amount::from(n))
        .bind(now)
        .execute(&pool)
        .await
        .expect("seed product nutrient");

        sqlx::query(
            "INSERT INTO product_servings (id, product_id, unit, grams_per_unit, position, created_at) \
             VALUES ($1, $2, $3, $4, 0, $5)",
        )
        .bind(Uuid::new_v4())
        .bind(product_id)
        .bind(format!("unit-{n}"))
        .bind(Amount::from(n))
        .bind(now)
        .execute(&pool)
        .await
        .expect("seed product serving");
    }

    let foods = PgProductRepo::new(pool.clone())
        .list_custom_foods()
        .await
        .unwrap();
    assert_eq!(foods.len(), 501);
    for food in &foods {
        let suffix = food
            .name
            .as_str()
            .strip_prefix("Batch Food ")
            .expect("seeded product name prefix");
        let n: i64 = suffix.parse().expect("numeric product suffix");
        assert_eq!(
            food.categories,
            vec![Category(format!("batch-cat-{n}"))],
            "categories for {}",
            food.name.as_str()
        );
        assert_eq!(
            food.nutrients.len(),
            1,
            "nutrients for {}",
            food.name.as_str()
        );
        let nutrient = &food.nutrients[0];
        assert_eq!(nutrient.nutrient_code.0, "ENERGY_KCAL");
        assert_eq!(nutrient.amount_per_100g.value(), Amount::from(n));
        assert_eq!(
            food.servings.len(),
            1,
            "servings for {}",
            food.name.as_str()
        );
        assert_eq!(food.servings[0].unit.0, format!("unit-{n}"));
    }
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn identity_lookup_spans_more_than_one_batch(pool: DbPool) {
    let now = DbTimestamp::now();
    for n in 1..=501i64 {
        sqlx::query(
            "INSERT INTO identities (id, username, password_hash, role, status, \
                                     created_at, updated_at, session_security_stamp) \
             VALUES ($1, $2, 'test-password-hash', 'user', 'active', $3, $3, $4)",
        )
        .bind(Uuid::new_v4())
        .bind(format!("batch-user-{n}"))
        .bind(now)
        .bind(Uuid::new_v4())
        .execute(&pool)
        .await
        .expect("seed identity");
    }

    let ids: Vec<IdentityId> =
        sqlx::query_scalar::<_, Uuid>("SELECT id FROM identities ORDER BY username")
            .fetch_all(&pool)
            .await
            .expect("load identity ids")
            .into_iter()
            .map(IdentityId)
            .collect();
    assert_eq!(ids.len(), 501);

    let found = PgIdentityRepo::new(pool.clone())
        .find_by_ids(&ids)
        .await
        .unwrap();
    assert_eq!(found.len(), 501);
    let found_ids: HashSet<IdentityId> = found.iter().map(|identity| identity.id).collect();
    let expected_ids: HashSet<IdentityId> = ids.iter().copied().collect();
    assert_eq!(found_ids, expected_ids);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn food_log_list_loads_snapshots_across_batches(pool: DbPool) {
    let profile_id = seed_identity_and_profile(&pool).await;
    let now = DbTimestamp::now();
    let product_id = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO products (id, source, source_id, visibility, name, created_at, updated_at) \
         VALUES ($1, 'OFF', 'snapshot-batch', 'global', 'Snapshot product', $2, $2)",
    )
    .bind(product_id)
    .bind(now)
    .execute(&pool)
    .await
    .expect("seed product");

    let log_date = NaiveDate::from_ymd_opt(2026, 6, 1).expect("valid log date");
    let nutrient_id: Uuid =
        sqlx::query_scalar("SELECT id FROM nutrients WHERE code = 'ENERGY_KCAL'")
            .fetch_one(&pool)
            .await
            .expect("seeded nutrient id");
    let nutrient_unit: String = sqlx::query_scalar("SELECT unit FROM nutrients WHERE id = $1")
        .bind(nutrient_id)
        .fetch_one(&pool)
        .await
        .expect("seeded nutrient unit");

    for _ in 0..501 {
        let log_id = Uuid::new_v4();
        sqlx::query(
            "INSERT INTO food_logs (id, user_id, log_date, meal_slot, device_timezone, \
                                    item_product_id, item_name, quantity, unit, created_at, updated_at) \
             VALUES ($1, $2, $3, 'breakfast', 'UTC', $4, 'Batch log', $5, 'g', $6, $6)",
        )
        .bind(log_id)
        .bind(profile_id)
        .bind(log_date)
        .bind(product_id)
        .bind(Amount::from(100))
        .bind(now)
        .execute(&pool)
        .await
        .expect("seed food log");

        sqlx::query(
            "INSERT INTO food_log_nutrients (food_log_id, nutrient_id, amount, unit) \
             VALUES ($1, $2, $3, $4)",
        )
        .bind(log_id)
        .bind(nutrient_id)
        .bind(Amount::from(10))
        .bind(&nutrient_unit)
        .execute(&pool)
        .await
        .expect("seed food log nutrient");
    }

    let logs = PgFoodLogRepo::new(pool.clone())
        .list_by_user_and_date(profile_id, NaiveDate::from_ymd_opt(2026, 6, 1).unwrap())
        .await
        .unwrap();
    assert_eq!(logs.len(), 501);
    for log in &logs {
        let snapshots = log.nutrient_snapshots();
        assert_eq!(snapshots.len(), 1, "snapshots for log {}", log.id().0);
        assert_eq!(snapshots[0].nutrient_code.0, "ENERGY_KCAL");
    }
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn food_log_filter_merges_item_batches_by_or(pool: DbPool) {
    let profile_id = seed_identity_and_profile(&pool).await;
    let now = DbTimestamp::now();
    let a = Uuid::new_v4();
    let b = Uuid::new_v4();
    let meal = Uuid::new_v4();

    for (id, source_id, name) in [(a, "filter-a", "Filter A"), (b, "filter-b", "Filter B")] {
        sqlx::query(
            "INSERT INTO products (id, source, source_id, visibility, name, created_at, updated_at) \
             VALUES ($1, 'OFF', $2, 'global', $3, $4, $4)",
        )
        .bind(id)
        .bind(source_id)
        .bind(name)
        .bind(now)
        .execute(&pool)
        .await
        .expect("seed product");
    }
    sqlx::query(
        "INSERT INTO meals (id, user_id, name, created_at, updated_at) \
         VALUES ($1, $2, 'Filter meal', $3, $3)",
    )
    .bind(meal)
    .bind(profile_id)
    .bind(now)
    .execute(&pool)
    .await
    .expect("seed meal");

    let date = NaiveDate::from_ymd_opt(2026, 6, 1).unwrap();
    let at = |hour: u32| date.and_hms_opt(hour, 0, 0).unwrap().and_utc();
    let log_a = Uuid::new_v4();
    let log_b = Uuid::new_v4();
    let log_meal = Uuid::new_v4();

    for (id, product_id, meal_id, item_name, created_at) in [
        (log_a, Some(a), None, "Filter A", at(8)),
        (log_b, Some(b), None, "Filter B", at(9)),
        (log_meal, None, Some(meal), "Filter meal", at(10)),
    ] {
        sqlx::query(
            "INSERT INTO food_logs (id, user_id, log_date, meal_slot, device_timezone, \
                                    item_product_id, item_meal_id, item_name, quantity, unit, \
                                    created_at, updated_at) \
             VALUES ($1, $2, $3, 'breakfast', 'UTC', $4, $5, $6, $7, 'g', $8, $8)",
        )
        .bind(id)
        .bind(profile_id)
        .bind(date)
        .bind(product_id)
        .bind(meal_id)
        .bind(item_name)
        .bind(Amount::from(100))
        .bind(DbTimestamp::from_datetime(created_at))
        .execute(&pool)
        .await
        .expect("seed food log");
    }

    let mut items = vec![FoodLogItemRef::Product(ProductId(a))];
    for _ in 0..499 {
        items.push(FoodLogItemRef::Product(ProductId(Uuid::new_v4())));
    }
    items.push(FoodLogItemRef::Product(ProductId(a)));
    items.push(FoodLogItemRef::Product(ProductId(b)));
    items.push(FoodLogItemRef::Meal(MealId(meal)));
    assert_eq!(items.len(), 503);
    assert!(matches!(&items[500], FoodLogItemRef::Product(id) if *id == ProductId(a)));
    let filter = FoodLogListFilter {
        user_id: profile_id,
        date_range: DateRange::inclusive(date, date).unwrap(),
        meal_slot: None,
        items,
    };
    let logs = PgFoodLogRepo::new(pool.clone())
        .list_by_filter(filter)
        .await
        .unwrap();
    let ids: Vec<Uuid> = logs.iter().map(|log| log.id().0).collect();
    assert_eq!(ids, vec![log_meal, log_b, log_a]);
}
