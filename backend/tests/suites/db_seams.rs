//! Step C oracle: every production insert path supplies its own ids and
//! timestamps. This suite first pins the exact set of columns that still
//! carry a `now()`/`gen_random_uuid()` schema default in this schema, then
//! drops those defaults in this test's fresh database and exercises the
//! main flows against the real router. If any code path still relies on a
//! database-generated value, its insert fails with a NOT NULL violation.
//!
//! The allowlist test is the point: adding a new defaulted column (or a
//! migration gaining one) breaks this suite until the expectation is
//! updated deliberately. The list is the complete 21 columns at the time
//! of writing; the schema defaults themselves stay in place in
//! production migrations.

use std::collections::BTreeSet;
use std::time::Duration;

use crate::common::*;
use axum::http::StatusCode;
use calco_backend::db::{DbPool, DbTimestamp};
use chrono_tz::Tz;
use serde_json::{Value, json};
use uuid::Uuid;

/// The only non-clock defaults allowed to exist alongside the pinned
/// clock/uuid subset below. Anything else with a default fails this suite
/// until it is classified deliberately. Keyed by (table, column).
fn expected_benign_default_columns() -> BTreeSet<(String, String)> {
    [
        ("auth_audit_events", "metadata"),
        ("imports", "status"),
        ("products", "visibility"),
    ]
    .into_iter()
    .map(|(table, column)| (table.to_owned(), column.to_owned()))
    .collect()
}

#[cfg(feature = "engine-postgres")]
fn expected_defaulted_columns() -> BTreeSet<(String, String, String)> {
    // Exception recorded explicitly: `nutrients.id`/`created_at` are in
    // this list only because the nutrients catalog is seeded by the
    // initial migration itself (its INSERT relies on those defaults
    // before this test drops them). There is no production insert path
    // for nutrients; every other entry must be supplied by Rust code,
    // which the drop-defaults phase below proves.
    let gen_kind = "gen_random_uuid";
    let now = "now";
    [
        ("diary_preferences", "created_at", now),
        ("diary_preferences", "updated_at", now),
        ("food_logs", "created_at", now),
        ("food_logs", "updated_at", now),
        ("goal_target_versions", "created_at", now),
        ("goal_target_versions", "updated_at", now),
        ("import_errors", "created_at", now),
        ("import_errors", "id", gen_kind),
        ("imports", "created_at", now),
        ("meal_components", "created_at", now),
        ("meals", "created_at", now),
        ("meals", "updated_at", now),
        ("nutrients", "created_at", now),
        ("nutrients", "id", gen_kind),
        ("product_nutrients", "created_at", now),
        ("product_nutrients", "updated_at", now),
        ("product_servings", "created_at", now),
        ("product_servings", "id", gen_kind),
        ("products", "created_at", now),
        ("products", "id", gen_kind),
        ("products", "updated_at", now),
    ]
    .into_iter()
    .map(|(table, column, kind)| (table.to_owned(), column.to_owned(), kind.to_owned()))
    .collect()
}

/// Classify a column-default expression. Anything clock-shaped counts
/// as `now`, including spellings a narrower ILIKE filter would miss
/// (`CURRENT_TIMESTAMP`, `clock_timestamp()`, ...); everything else is
/// `other` and must fall under the benign allowlist.
fn classify_default(default: &str) -> &'static str {
    let lower = default.to_ascii_lowercase();
    if lower.contains("gen_random_uuid") {
        "gen_random_uuid"
    } else if lower.contains("now(")
        || lower.contains("clock_timestamp")
        || lower.contains("statement_timestamp")
        || lower.contains("current_timestamp")
        || lower.contains("timeofday")
    {
        "now"
    } else {
        "other"
    }
}

/// Every non-null column default in the public schema (sqlx's own
/// migrations table excluded), so differently-spelled clock defaults
/// cannot slip past the allowlist by evading a SQL filter.
#[cfg(feature = "engine-postgres")]
async fn all_column_defaults(pool: &DbPool) -> Vec<(String, String, String)> {
    sqlx::query_as(
        "SELECT table_name, column_name, column_default \
         FROM information_schema.columns \
         WHERE table_schema = 'public' AND column_default IS NOT NULL \
           AND table_name <> '_sqlx_migrations'",
    )
    .fetch_all(pool)
    .await
    .expect("query column defaults")
}

#[cfg(feature = "engine-postgres")]
fn clock_defaulted_columns(
    defaults: &[(String, String, String)],
) -> BTreeSet<(String, String, String)> {
    defaults
        .iter()
        .filter_map(|(table, column, default)| {
            let kind = classify_default(default);
            (kind != "other").then(|| (table.clone(), column.clone(), kind.to_owned()))
        })
        .collect()
}

#[cfg(feature = "engine-postgres")]
async fn assert_and_remove_schema_defaults(pool: &DbPool) {
    // Pin the exact defaulted-column allowlist, then drop every default.
    let expected = expected_defaulted_columns();
    assert_eq!(expected.len(), 21, "allowlist must stay exhaustive");
    let all_defaults = all_column_defaults(pool).await;
    let actual = clock_defaulted_columns(&all_defaults);
    assert_eq!(
        actual, expected,
        "columns with clock/uuid defaults changed; update the allowlist deliberately.\nall defaults: {all_defaults:?}"
    );
    let benign_actual: BTreeSet<(String, String)> = all_defaults
        .iter()
        .filter(|(_, _, default)| classify_default(default) == "other")
        .map(|(table, column, _)| (table.clone(), column.clone()))
        .collect();
    assert_eq!(
        benign_actual,
        expected_benign_default_columns(),
        "non-clock column defaults changed; classify deliberately.\nall defaults: {all_defaults:?}"
    );
    for (table, column, _kind) in &actual {
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "ALTER TABLE \"{table}\" ALTER COLUMN \"{column}\" DROP DEFAULT"
        )))
        .execute(pool)
        .await
        .expect("drop column default");
    }
    assert!(
        clock_defaulted_columns(&all_column_defaults(pool).await).is_empty(),
        "all clock/uuid defaults should be dropped"
    );
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
async fn assert_and_remove_schema_defaults(pool: &DbPool) {
    // The SQLite baseline deliberately has no clock/uuid defaults and no
    // DROP DEFAULT syntax; the app must bind every id and timestamp itself.
    let tables: Vec<String> = sqlx::query_scalar(
        "SELECT name FROM sqlite_master \
         WHERE type = 'table' AND name NOT LIKE 'sqlite_%' \
           AND name <> '_sqlx_migrations' \
         ORDER BY name",
    )
    .fetch_all(pool)
    .await
    .expect("list sqlite tables");
    let mut clock_or_uuid = Vec::new();
    let mut benign = BTreeSet::new();
    for table in tables {
        let rows: Vec<(i64, String, String, i64, Option<String>, i64)> = sqlx::query_as(
            sqlx::AssertSqlSafe(format!("PRAGMA table_info(\"{table}\")")),
        )
        .fetch_all(pool)
        .await
        .expect("read table_info");
        for (_cid, column, _ty, _notnull, default, _pk) in rows {
            let Some(default) = default else { continue };
            let kind = classify_default(&default);
            if kind == "other" {
                benign.insert((table.clone(), column));
            } else {
                clock_or_uuid.push((table.clone(), column, kind.to_owned()));
            }
        }
    }
    assert!(
        clock_or_uuid.is_empty(),
        "SQLite baseline must not carry clock/uuid defaults: {clock_or_uuid:?}"
    );
    assert_eq!(
        benign,
        expected_benign_default_columns(),
        "non-clock column defaults changed; classify deliberately"
    );
}

async fn create_product(
    router: &axum::Router,
    user: &str,
    name: &str,
    kcal_per_100g: i64,
) -> String {
    let payload = json!({
        "name": name,
        "brand": "SeamCo",
        "categories": ["seam"],
        "default_quantity": 1,
        "default_unit": "g",
        "nutrients": [
            { "code": "ENERGY_KCAL", "amount_per_100g": kcal_per_100g },
            { "code": "PROTEIN_G", "amount_per_100g": 5 },
            { "code": "CARBS_G", "amount_per_100g": 10 },
            { "code": "FAT_G", "amount_per_100g": 2 }
        ],
        "servings": [
            { "unit": "serving", "grams_per_unit": 50 },
            { "unit": "g", "grams_per_unit": 1 }
        ]
    });
    let created: Value = post_json(
        router,
        "/api/foods/custom",
        user,
        &payload,
        StatusCode::CREATED,
    )
    .await;
    created["id"].as_str().expect("product id").to_owned()
}

fn today_in_timezone(timezone: &str) -> String {
    let tz: Tz = timezone.parse().unwrap();
    chrono::Utc::now()
        .with_timezone(&tz)
        .date_naive()
        .format("%Y-%m-%d")
        .to_string()
}

fn component_product_ids(meal: &Value) -> Vec<String> {
    meal["components"]
        .as_array()
        .expect("meal components")
        .iter()
        .map(|component| {
            component["item"]["id"]
                .as_str()
                .expect("component product id")
                .to_owned()
        })
        .collect()
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn no_database_defaults_are_relied_on(pool: DbPool) {
    assert_and_remove_schema_defaults(&pool).await;

    let router = app(pool.clone()).await;
    let (admin, user) = bootstrap_and_user(&router).await;

    // Session introspection proves bootstrap + login sessions round-trip.
    let session: Value = get_json(&router, "/api/auth/session", &user).await;
    assert!(session["profile"]["id"].is_string(), "got: {session}");

    // Personal API key: creation inserts the key row; bearer auth then
    // exercises the last-used update path on later requests.
    let key: Value = post_json(
        &router,
        "/api/auth/api-keys",
        &user,
        &json!({ "name": "db-seams key", "scope": "read_write" }),
        StatusCode::CREATED,
    )
    .await;
    let token = key["token"].as_str().expect("raw token").to_owned();
    let bearer_search: Value = get_json_bearer(&router, "/api/foods/search?q=seam", &token).await;
    assert!(bearer_search["items"].is_array());

    // Catalog: create (nutrients + servings child rows), update (child
    // replacement), and soft delete with a bound deleted_at.
    let oats_id = create_product(&router, &user, "Seam Oats", 380).await;
    let update_payload = json!({
        "name": "Seam Oats Updated",
        "brand": "SeamCo",
        "categories": ["seam"],
        "default_quantity": 1,
        "default_unit": "g",
        "nutrients": [
            { "code": "ENERGY_KCAL", "amount_per_100g": 390 },
            { "code": "PROTEIN_G", "amount_per_100g": 6 },
            { "code": "CARBS_G", "amount_per_100g": 11 },
            { "code": "FAT_G", "amount_per_100g": 3 }
        ],
        "servings": [{ "unit": "serving", "grams_per_unit": 60 }]
    });
    let _: Value = put_json(
        &router,
        &format!("/api/foods/custom/{oats_id}"),
        &user,
        &update_payload,
        StatusCode::OK,
    )
    .await;
    let detail: Value = get_json(&router, &format!("/api/foods/{oats_id}"), &user).await;
    assert_eq!(detail["name"], "Seam Oats Updated");
    assert_eq!(detail["nutrients"].as_array().unwrap().len(), 4);
    assert_eq!(
        detail["servings"],
        json!([{ "unit": "serving", "grams_per_unit": "60" }])
    );

    let delete_me_id = create_product(&router, &user, "Seam Delete Me", 10).await;
    delete_no_content(&router, &format!("/api/foods/custom/{delete_me_id}"), &user).await;
    let (status, _) = get_status(&router, &format!("/api/foods/{delete_me_id}"), &user).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    let deleted_at: Option<DbTimestamp> =
        sqlx::query_scalar("SELECT deleted_at FROM products WHERE id = $1")
            .bind(Uuid::parse_str(&delete_me_id).unwrap())
            .fetch_one(&pool)
            .await
            .unwrap();
    assert!(deleted_at.is_some(), "soft delete must bind deleted_at");

    // Bearer read still works after the catalog writes above.
    let _: Value = get_json_bearer(&router, "/api/foods/search?q=seam+oats", &token).await;

    // Meal: create with two components, verify order, then update with
    // the components reversed and verify the new order (distinct
    // per-component created_at values make this deterministic).
    let milk_id = create_product(&router, &user, "Seam Milk", 60).await;
    let meal_payload = json!({
        "name": "Seam Porridge",
        "total_quantity": { "amount": 250, "unit": "g" },
        "components": [
            { "item": { "type": "product", "id": oats_id }, "quantity": { "amount": 50, "unit": "g" } },
            { "item": { "type": "product", "id": milk_id }, "quantity": { "amount": 200, "unit": "g" } }
        ]
    });
    let meal: Value = post_json(
        &router,
        "/api/meals",
        &user,
        &meal_payload,
        StatusCode::CREATED,
    )
    .await;
    let meal_id = meal["id"].as_str().expect("meal id").to_owned();
    assert_eq!(
        component_product_ids(&meal),
        vec![oats_id.clone(), milk_id.clone()]
    );

    let reversed_payload = json!({
        "name": "Seam Porridge",
        "components": [
            { "item": { "type": "product", "id": milk_id }, "quantity": { "amount": 200, "unit": "g" } },
            { "item": { "type": "product", "id": oats_id }, "quantity": { "amount": 50, "unit": "g" } }
        ]
    });
    let updated_meal: Value = put_json(
        &router,
        &format!("/api/meals/{meal_id}"),
        &user,
        &reversed_payload,
        StatusCode::OK,
    )
    .await;
    assert_eq!(
        component_product_ids(&updated_meal),
        vec![milk_id.clone(), oats_id.clone()]
    );
    let fetched_meal: Value = get_json(&router, &format!("/api/meals/{meal_id}"), &user).await;
    assert_eq!(
        component_product_ids(&fetched_meal),
        vec![milk_id.clone(), oats_id.clone()],
        "component order must survive a reload"
    );

    // Food log: create with nutrient snapshots, update, delete.
    let log_payload = json!({
        "log_date": "2026-06-01",
        "meal_slot": "breakfast",
        "device_timezone": "UTC",
        "item": { "type": "product", "id": oats_id },
        "quantity": { "amount": 150, "unit": "g" }
    });
    let log: Value = post_json(
        &router,
        "/api/logs",
        &user,
        &log_payload,
        StatusCode::CREATED,
    )
    .await;
    let log_id = log["id"].as_str().expect("log id").to_owned();
    let updated_log: Value = put_json(
        &router,
        &format!("/api/logs/{log_id}"),
        &user,
        &json!({ "quantity": { "amount": 200, "unit": "g" } }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(updated_log["quantity"]["amount"], "200");
    delete_no_content(&router, &format!("/api/logs/{log_id}"), &user).await;

    // Diary preferences: two upserts. The domain carries no timestamps,
    // so the repository binds both; created_at must be preserved and
    // updated_at must advance on the second write.
    let profile_id: Uuid = sqlx::query_scalar(
        "SELECT up.id FROM user_profiles up \
         JOIN identities i ON i.id = up.identity_id WHERE i.username = 'tester'",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    let read_diary_stamps = |pool: &DbPool, profile_id: Uuid| {
        let pool = pool.clone();
        async move {
            sqlx::query_as::<_, (DbTimestamp, DbTimestamp)>(
                "SELECT created_at, updated_at FROM diary_preferences WHERE user_id = $1",
            )
            .bind(profile_id)
            .fetch_one(&pool)
            .await
            .unwrap()
        }
    };
    let _: Value = put_json(
        &router,
        "/api/diary-preferences",
        &user,
        &json!({ "enabled_meal_slots": ["breakfast", "lunch"] }),
        StatusCode::OK,
    )
    .await;
    let (diary_created, diary_updated_first) = read_diary_stamps(&pool, profile_id).await;
    tokio::time::sleep(Duration::from_millis(5)).await;
    let _: Value = put_json(
        &router,
        "/api/diary-preferences",
        &user,
        &json!({ "enabled_meal_slots": ["dinner"] }),
        StatusCode::OK,
    )
    .await;
    let (diary_created_second, diary_updated_second) = read_diary_stamps(&pool, profile_id).await;
    assert_eq!(
        diary_created_second, diary_created,
        "created_at must be preserved"
    );
    assert!(
        diary_updated_second > diary_updated_first,
        "updated_at must advance on the second upsert"
    );
    let prefs: Value = get_json(&router, "/api/diary-preferences", &user).await;
    assert_eq!(prefs["enabled_meal_slots"], json!(["dinner"]));

    // Goals: save then overwrite today's targets (upsert conflict path).
    let timezone = "Asia/Kolkata";
    let today = today_in_timezone(timezone);
    let read_goal_stamps = |pool: &DbPool, profile_id: Uuid| {
        let pool = pool.clone();
        async move {
            sqlx::query_as::<_, (DbTimestamp, DbTimestamp)>(
                "SELECT created_at, updated_at FROM goal_target_versions WHERE user_id = $1",
            )
            .bind(profile_id)
            .fetch_one(&pool)
            .await
            .unwrap()
        }
    };
    let _: Value = put_json(
        &router,
        "/api/goal",
        &user,
        &json!({
            "local_date": today,
            "device_timezone": timezone,
            "calorie_target": 2100,
            "protein_target_g": 150,
            "carbs_target_g": 240,
            "fat_target_g": 60
        }),
        StatusCode::OK,
    )
    .await;
    let (goal_created, goal_updated_first) = read_goal_stamps(&pool, profile_id).await;
    tokio::time::sleep(Duration::from_millis(5)).await;
    let _: Value = put_json(
        &router,
        "/api/goal",
        &user,
        &json!({
            "local_date": today,
            "device_timezone": timezone,
            "calorie_target": 2290,
            "protein_target_g": 160,
            "carbs_target_g": 255,
            "fat_target_g": 70
        }),
        StatusCode::OK,
    )
    .await;
    let saved_goal: Value = get_json(&router, &format!("/api/goal?date={today}"), &user).await;
    assert_eq!(saved_goal["calorie_target"], "2290");
    let (goal_created_second, goal_updated_second) = read_goal_stamps(&pool, profile_id).await;
    assert_eq!(
        goal_created_second, goal_created,
        "goal created_at must be preserved"
    );
    assert!(
        goal_updated_second > goal_updated_first,
        "goal updated_at must advance"
    );

    // Import happy path: staging, then commit through the catalog
    // upsert (products, nutrients, servings) with a bound committed_at.
    let import: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = import["id"].as_str().expect("import id").to_owned();
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &json!({ "rows": [{
            "row_number": 1,
            "source": "OFF",
            "source_id": "seam-import-1",
            "barcode": "999001",
            "name": "Seam Imported Yogurt",
            "brand": "ImportCo",
            "categories": ["dairy"]
        }] }),
        StatusCode::OK,
    )
    .await;
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/nutrients"),
        &admin,
        &json!({ "rows": [{
            "row_number": 1,
            "source": "OFF",
            "source_id": "seam-import-1",
            "nutrient_code": "ENERGY_KCAL",
            "amount_per_100g": 90
        }] }),
        StatusCode::OK,
    )
    .await;
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/servings"),
        &admin,
        &json!({ "rows": [{
            "row_number": 1,
            "source": "OFF",
            "source_id": "seam-import-1",
            "unit": "cup",
            "grams_per_unit": 245
        }] }),
        StatusCode::OK,
    )
    .await;
    let committed: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(committed["status"], "committed");
    assert_eq!(committed["products_created"], 1);
    assert_eq!(committed["nutrients_written"], 1);
    assert_eq!(committed["servings_written"], 1);
    let committed_at: Option<DbTimestamp> =
        sqlx::query_scalar("SELECT committed_at FROM imports WHERE id = $1")
            .bind(Uuid::parse_str(&import_id).unwrap())
            .fetch_one(&pool)
            .await
            .unwrap();
    assert!(committed_at.is_some(), "commit must bind committed_at");
    let imported: Value = get_json(&router, "/api/foods/barcode/999001", &user).await;
    assert_eq!(imported["name"], "Seam Imported Yogurt");

    // Failing import: an invalid staged row writes an import_errors row
    // (bound id + created_at), then a commit that fails validation binds
    // failed_at.
    let failing: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let failing_id = failing["id"]
        .as_str()
        .expect("failing import id")
        .to_owned();
    let staged_invalid: Value = post_json(
        &router,
        &format!("/api/imports/{failing_id}/foods"),
        &admin,
        &json!({ "rows": [{
            "row_number": null,
            "source": "",
            "source_id": "",
            "name": "",
            "categories": []
        }] }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(staged_invalid["rejected"], 1);
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{failing_id}/foods"),
        &admin,
        &json!({ "rows": [
            { "row_number": 1, "source": "OFF", "source_id": "seam-duplicate", "name": "First", "categories": [] },
            { "row_number": 2, "source": "OFF", "source_id": " seam-duplicate ", "name": "Second", "categories": [] }
        ] }),
        StatusCode::OK,
    )
    .await;
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{failing_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::BAD_REQUEST,
    )
    .await;
    let failed_status: Value =
        get_json(&router, &format!("/api/imports/{failing_id}"), &admin).await;
    assert_eq!(failed_status["status"], "failed");
    assert!(failed_status["failed_at"].is_string());
    let failed_at: Option<DbTimestamp> =
        sqlx::query_scalar("SELECT failed_at FROM imports WHERE id = $1")
            .bind(Uuid::parse_str(&failing_id).unwrap())
            .fetch_one(&pool)
            .await
            .unwrap();
    assert!(failed_at.is_some(), "failed commit must bind failed_at");
    let errors: Value = get_json(
        &router,
        &format!("/api/imports/{failing_id}/errors"),
        &admin,
    )
    .await;
    assert_eq!(errors["items"].as_array().unwrap().len(), 1);
    let error_stamps: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM import_errors WHERE import_id = $1 AND created_at IS NOT NULL",
    )
    .bind(Uuid::parse_str(&failing_id).unwrap())
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(error_stamps, 1, "import_errors rows must bind created_at");
}
