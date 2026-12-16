use crate::common::*;
use axum::http::StatusCode;
use calco_backend::db::{DbPool, DbTimestamp};
use serde_json::{Value, json};
use uuid::Uuid;

async fn profile_id(pool: &DbPool, username: &str) -> Uuid {
    sqlx::query_scalar(
        "SELECT up.id FROM user_profiles up \
         JOIN identities i ON i.id = up.identity_id WHERE i.username = $1",
    )
    .bind(username)
    .fetch_one(pool)
    .await
    .expect("profile id")
}

async fn stored_slot_rows(pool: &DbPool, user_id: Uuid) -> Vec<String> {
    sqlx::query_scalar(
        "SELECT meal_slot FROM diary_preference_meal_slots WHERE user_id = $1 ORDER BY meal_slot",
    )
    .bind(user_id)
    .fetch_all(pool)
    .await
    .expect("stored meal slot rows")
}

async fn stored_diary_stamps(pool: &DbPool, user_id: Uuid) -> (DbTimestamp, DbTimestamp) {
    sqlx::query_as("SELECT created_at, updated_at FROM diary_preferences WHERE user_id = $1")
        .bind(user_id)
        .fetch_one(pool)
        .await
        .expect("stored diary preference timestamps")
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn diary_prefs_save_and_reload(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let defaults: Value = get_json(&router, "/api/diary-preferences", &user).await;
    assert_eq!(
        defaults["enabled_meal_slots"],
        json!(["breakfast", "lunch", "dinner", "snack"])
    );

    let saved: Value = put_json(
        &router,
        "/api/diary-preferences",
        &user,
        &json!({ "enabled_meal_slots": ["breakfast", "lunch"] }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(saved["enabled_meal_slots"], json!(["breakfast", "lunch"]));

    let fetched: Value = get_json(&router, "/api/diary-preferences", &user).await;
    assert_eq!(fetched["enabled_meal_slots"], json!(["breakfast", "lunch"]));
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn diary_prefs_canonical_order_dedupe_and_raw_children(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let user_id = profile_id(&pool, "tester").await;

    // All five slots shuffled (plus a duplicate): the response is
    // canonical order (breakfast, lunch, dinner, snack, late_night_snack)
    // — which differs from alphabetical (breakfast, dinner,
    // late_night_snack, lunch, snack) — proving domain canonical
    // sorting, not SQL order.
    let saved: Value = put_json(
        &router,
        "/api/diary-preferences",
        &user,
        &json!({ "enabled_meal_slots": ["snack", "late_night_snack", "lunch", "dinner", "breakfast", "dinner"] }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(
        saved["enabled_meal_slots"],
        json!(["breakfast", "lunch", "dinner", "snack", "late_night_snack"])
    );
    let (created_first, updated_first) = stored_diary_stamps(&pool, user_id).await;

    // Raw child rows hold exactly that set (queried alphabetically).
    assert_eq!(
        stored_slot_rows(&pool, user_id).await,
        vec!["breakfast", "dinner", "late_night_snack", "lunch", "snack"]
    );

    // Replace-all: a second PUT swaps the whole set.
    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    let replaced: Value = put_json(
        &router,
        "/api/diary-preferences",
        &user,
        &json!({ "enabled_meal_slots": ["lunch"] }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(replaced["enabled_meal_slots"], json!(["lunch"]));
    assert_eq!(stored_slot_rows(&pool, user_id).await, vec!["lunch"]);
    let (created_second, updated_second) = stored_diary_stamps(&pool, user_id).await;
    assert_eq!(
        created_second, created_first,
        "created_at must be preserved across PUTs"
    );
    assert!(
        updated_second > updated_first,
        "updated_at must advance on the second PUT"
    );

    let fetched: Value = get_json(&router, "/api/diary-preferences", &user).await;
    assert_eq!(fetched["enabled_meal_slots"], json!(["lunch"]));
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn diary_prefs_reject_empty_and_unknown_slots_without_touching_stored(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let user_id = profile_id(&pool, "tester").await;

    let _: Value = put_json(
        &router,
        "/api/diary-preferences",
        &user,
        &json!({ "enabled_meal_slots": ["breakfast"] }),
        StatusCode::OK,
    )
    .await;

    // Empty and unknown slots are rejected at the boundary; the
    // previously stored prefs (parent and children) are untouched.
    let _: Value = put_json(
        &router,
        "/api/diary-preferences",
        &user,
        &json!({ "enabled_meal_slots": [] }),
        StatusCode::BAD_REQUEST,
    )
    .await;
    let _: Value = put_json(
        &router,
        "/api/diary-preferences",
        &user,
        &json!({ "enabled_meal_slots": ["brunch"] }),
        StatusCode::BAD_REQUEST,
    )
    .await;

    assert_eq!(stored_slot_rows(&pool, user_id).await, vec!["breakfast"]);
    let fetched: Value = get_json(&router, "/api/diary-preferences", &user).await;
    assert_eq!(fetched["enabled_meal_slots"], json!(["breakfast"]));
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn diary_prefs_corrupt_parent_without_children_is_error_not_defaults(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let user_id = profile_id(&pool, "tester").await;

    // No prefs row yet: defaults still apply.
    let defaults: Value = get_json(&router, "/api/diary-preferences", &user).await;
    assert_eq!(
        defaults["enabled_meal_slots"],
        json!(["breakfast", "lunch", "dinner", "snack"])
    );

    // Corrupt state reachable by raw SQL: a parent row with zero child
    // rows. The repo must surface a defined internal error, never
    // silently fall back to defaults or an empty slot set.
    sqlx::query(
        "INSERT INTO diary_preferences (user_id, created_at, updated_at) \
         VALUES ($1, $2, $2)",
    )
    .bind(user_id)
    .bind(DbTimestamp::now())
    .execute(&pool)
    .await
    .expect("insert corrupt parent row");

    let (status, _) = get_status(&router, "/api/diary-preferences", &user).await;
    assert_eq!(
        status,
        StatusCode::INTERNAL_SERVER_ERROR,
        "corrupt zero-child diary prefs must be a defined error, not defaults"
    );
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn diary_prefs_are_isolated_per_user(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (admin, user_a) = bootstrap_and_user(&router).await;
    let user_b = create_user_session(&router, &admin, "other-tester", "testpassword").await;
    let user_a_id = profile_id(&pool, "tester").await;
    let user_b_id = profile_id(&pool, "other-tester").await;

    let _: Value = put_json(
        &router,
        "/api/diary-preferences",
        &user_a,
        &json!({ "enabled_meal_slots": ["dinner"] }),
        StatusCode::OK,
    )
    .await;

    // User B still sees defaults and has no stored rows.
    let fetched_b: Value = get_json(&router, "/api/diary-preferences", &user_b).await;
    assert_eq!(
        fetched_b["enabled_meal_slots"],
        json!(["breakfast", "lunch", "dinner", "snack"])
    );
    assert_eq!(stored_slot_rows(&pool, user_a_id).await, vec!["dinner"]);
    assert!(
        stored_slot_rows(&pool, user_b_id).await.is_empty(),
        "user B must have no slot rows"
    );
}
