use crate::common::*;
use axum::http::StatusCode;
use calco_backend::catalog::domain::{ProductId, ProductRepo};
use calco_backend::catalog::infra::PgProductRepo;
use calco_backend::db::{DbPool, DbTimestamp};
use calco_backend::shared::amount::Amount;
use chrono::NaiveDate;
use serde_json::{Value, json};
use std::collections::HashSet;
use uuid::Uuid;

// Inserted in reverse alphabetical order so physical/insertion order differs
// from the canonical display order (which follows static nutrient guidance).
const INSERTED_CODES: [&str; 5] = ["PROTEIN_G", "FIBER_G", "FAT_G", "ENERGY_KCAL", "CARBS_G"];
const EXPECTED_CODES: [&str; 5] = ["ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G", "FIBER_G"];

fn id(n: u128) -> Uuid {
    Uuid::from_u128(n)
}

fn same_ts() -> DbTimestamp {
    DbTimestamp::from_timestamp_micros(1_780_000_000_000_000).expect("valid fixture timestamp")
}

async fn tester_profile_id(pool: &DbPool) -> Uuid {
    sqlx::query_scalar(
        "SELECT up.id FROM user_profiles up \
         JOIN identities i ON i.id = up.identity_id WHERE i.username = 'tester'",
    )
    .fetch_one(pool)
    .await
    .expect("tester profile id")
}

async fn insert_external_product(
    pool: &DbPool,
    product_id: Uuid,
    barcode: &str,
    name: &str,
    ts: DbTimestamp,
) {
    sqlx::query(
        "INSERT INTO products \
         (id, source, source_id, visibility, barcode, name, created_at, updated_at) \
         VALUES ($1, 'OFF', $2, 'global', $3, $4, $5, $5)",
    )
    .bind(product_id)
    .bind(format!("source-{product_id}"))
    .bind(barcode)
    .bind(name)
    .bind(ts)
    .execute(pool)
    .await
    .expect("insert external product");
}

async fn insert_custom_product(
    pool: &DbPool,
    product_id: Uuid,
    owner_id: Uuid,
    name: &str,
    ts: DbTimestamp,
) {
    sqlx::query(
        "INSERT INTO products \
         (id, source, user_id, visibility, name, created_at, updated_at) \
         VALUES ($1, 'USER', $2, 'global', $3, $4, $4)",
    )
    .bind(product_id)
    .bind(owner_id)
    .bind(name)
    .bind(ts)
    .execute(pool)
    .await
    .expect("insert custom product");
}

async fn insert_product_nutrients(
    pool: &DbPool,
    product_id: Uuid,
    codes: &[&str],
    ts: DbTimestamp,
) {
    for code in codes {
        sqlx::query(
            "INSERT INTO product_nutrients \
             (product_id, nutrient_id, amount_per_100g, created_at, updated_at) \
             SELECT $1, id, $3, $4, $4 FROM nutrients WHERE code = $2",
        )
        .bind(product_id)
        .bind(*code)
        .bind(Amount::from(10))
        .bind(ts)
        .execute(pool)
        .await
        .expect("insert product nutrient");
    }
}

async fn insert_log_nutrients(pool: &DbPool, food_log_id: Uuid, codes: &[&str]) {
    for code in codes {
        sqlx::query(
            "INSERT INTO food_log_nutrients (food_log_id, nutrient_id, amount, unit) \
             SELECT $1, id, $3, unit FROM nutrients WHERE code = $2",
        )
        .bind(food_log_id)
        .bind(*code)
        .bind(Amount::from(10))
        .execute(pool)
        .await
        .expect("insert food log nutrient");
    }
}

fn codes(nutrients: &Value) -> Vec<String> {
    nutrients
        .as_array()
        .expect("nutrients array")
        .iter()
        .map(|nutrient| nutrient["code"].as_str().expect("nutrient code").to_owned())
        .collect()
}

fn assert_codes(nutrients: &Value, expected: &[&str]) {
    assert_eq!(
        codes(nutrients),
        expected
            .iter()
            .map(|code| (*code).to_owned())
            .collect::<Vec<_>>()
    );
}

fn ids_in_order(items: &[Value]) -> Vec<String> {
    items
        .iter()
        .map(|item| item["id"].as_str().expect("item id").to_owned())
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
async fn catalog_nutrient_and_custom_food_orders(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let user_id = tester_profile_id(&pool).await;
    let ts = same_ts();

    let external_id = id(1);
    insert_external_product(
        &pool,
        external_id,
        "order-barcode-123",
        "Ordered External",
        ts,
    )
    .await;
    insert_product_nutrients(&pool, external_id, &INSERTED_CODES, ts).await;

    let detail: Value = get_json(&router, &format!("/api/foods/{external_id}"), &user).await;
    assert_codes(&detail["nutrients"], &EXPECTED_CODES);

    let barcode: Value = get_json(&router, "/api/foods/barcode/order-barcode-123", &user).await;
    assert_codes(&barcode["nutrients"], &EXPECTED_CODES);

    let custom_ids = [id(2), id(3), id(4), id(5)];
    for (index, product_id) in custom_ids.iter().enumerate() {
        insert_custom_product(&pool, *product_id, user_id, &format!("Custom {index}"), ts).await;
        insert_product_nutrients(&pool, *product_id, &INSERTED_CODES, ts).await;
    }

    let custom: Value = get_json(&router, "/api/foods/custom", &user).await;
    let items = custom["items"].as_array().expect("custom items");
    let expected_ids: Vec<String> = custom_ids
        .iter()
        .rev()
        .map(|value| value.to_string())
        .collect();
    assert_eq!(ids_in_order(items), expected_ids);
    for item in items {
        assert_codes(&item["nutrients"], &EXPECTED_CODES);
    }

    let repo = PgProductRepo::new(pool.clone());
    let summaries = repo
        .find_search_summaries(&[ProductId(external_id)])
        .await
        .expect("find search summaries");
    assert_eq!(summaries.len(), 1);
    let summary_codes: Vec<&str> = summaries[0]
        .nutrients
        .iter()
        .map(|nutrient| nutrient.nutrient_code.0.as_str())
        .collect();
    assert_eq!(summary_codes, EXPECTED_CODES);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn food_log_list_detail_and_create_nutrient_order(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let user_id = tester_profile_id(&pool).await;
    let ts = same_ts();

    let log_ids = [id(1), id(2), id(3), id(4)];
    let log_date = NaiveDate::from_ymd_opt(2026, 6, 1).expect("valid log date");
    for (index, log_id) in log_ids.iter().enumerate() {
        sqlx::query(
            "INSERT INTO food_logs \
             (id, user_id, log_date, meal_slot, device_timezone, item_name, \
              quantity, unit, created_at, updated_at) \
             VALUES ($1, $2, $3, 'breakfast', 'UTC', $4, 100, 'g', $5, $5)",
        )
        .bind(*log_id)
        .bind(user_id)
        .bind(log_date)
        .bind(format!("Seed log {index}"))
        .bind(ts)
        .execute(&pool)
        .await
        .expect("insert food log");
        insert_log_nutrients(&pool, *log_id, &INSERTED_CODES).await;
    }

    let listed: Value = get_json(&router, "/api/logs?log_date=2026-06-01", &user).await;
    let items = listed["items"].as_array().expect("log items");
    let expected_ids: Vec<String> = log_ids
        .iter()
        .rev()
        .map(|value| value.to_string())
        .collect();
    assert_eq!(ids_in_order(items), expected_ids);
    for item in items {
        assert_codes(&item["nutrients"], &EXPECTED_CODES);
    }

    let detail: Value = get_json(&router, &format!("/api/logs/{}", log_ids[0]), &user).await;
    assert_codes(&detail["nutrients"], &EXPECTED_CODES);

    let product_payload = json!({
        "name": "Reverse Nutrient Product",
        "categories": [],
        "nutrients": INSERTED_CODES
            .iter()
            .map(|code| json!({ "code": code, "amount_per_100g": 10 }))
            .collect::<Vec<_>>(),
        "servings": []
    });
    let created_product: Value = post_json(
        &router,
        "/api/foods/custom",
        &user,
        &product_payload,
        StatusCode::CREATED,
    )
    .await;
    let product_id = created_product["id"].as_str().expect("product id");
    let created_log: Value = post_json(
        &router,
        "/api/logs",
        &user,
        &json!({
            "log_date": "2026-06-02",
            "meal_slot": "lunch",
            "item": { "type": "product", "id": product_id },
            "quantity": { "amount": 100, "unit": "g" }
        }),
        StatusCode::CREATED,
    )
    .await;
    assert_codes(&created_log["nutrients"], &EXPECTED_CODES);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn ad_hoc_log_create_response_nutrients_use_canonical_order(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let nutrients: Vec<Value> = EXPECTED_CODES
        .iter()
        .rev()
        .map(|code| {
            let unit = if *code == "ENERGY_KCAL" { "kcal" } else { "g" };
            json!({ "code": code, "amount": 10, "unit": unit })
        })
        .collect();
    let created: Value = post_json(
        &router,
        "/api/logs/ad-hoc",
        &user,
        &json!({
            "log_date": "2026-06-03",
            "meal_slot": "snack",
            "name": "Reverse ad-hoc",
            "brand": null,
            "quantity": { "amount": 1, "unit": "serving" },
            "nutrients": nutrients,
            "notes": null
        }),
        StatusCode::CREATED,
    )
    .await;
    assert_codes(&created["nutrients"], &EXPECTED_CODES);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn meal_list_component_and_nutrient_order(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let user_id = tester_profile_id(&pool).await;
    let ts = same_ts();

    let product_id = id(100);
    insert_custom_product(&pool, product_id, user_id, "Meal Component Food", ts).await;
    insert_product_nutrients(&pool, product_id, &INSERTED_CODES, ts).await;

    let meal_ids = [id(1), id(2), id(3), id(4)];
    for (index, meal_id) in meal_ids.iter().enumerate() {
        sqlx::query(
            "INSERT INTO meals (id, user_id, name, created_at, updated_at) \
             VALUES ($1, $2, $3, $4, $4)",
        )
        .bind(*meal_id)
        .bind(user_id)
        .bind(format!("Meal {index}"))
        .bind(ts)
        .execute(&pool)
        .await
        .expect("insert meal");
    }

    let component_ids = [id(101), id(102), id(103), id(104)];
    for component_id in component_ids.iter().rev() {
        sqlx::query(
            "INSERT INTO meal_components \
             (id, meal_id, component_product_id, quantity, unit, created_at) \
             VALUES ($1, $2, $3, 25, 'g', $4)",
        )
        .bind(*component_id)
        .bind(meal_ids[0])
        .bind(product_id)
        .bind(ts)
        .execute(&pool)
        .await
        .expect("insert meal component");
    }

    let listed: Value = get_json(&router, "/api/meals", &user).await;
    let items = listed["items"].as_array().expect("meal items");
    let expected_ids: Vec<String> = meal_ids
        .iter()
        .rev()
        .map(|value| value.to_string())
        .collect();
    assert_eq!(ids_in_order(items), expected_ids);

    let meal: Value = get_json(&router, &format!("/api/meals/{}", meal_ids[0]), &user).await;
    let components = meal["components"].as_array().expect("components");
    let expected_component_ids: Vec<String> = component_ids
        .iter()
        .map(|value| value.to_string())
        .collect();
    assert_eq!(ids_in_order(components), expected_component_ids);

    let nutrients: Value = get_json(
        &router,
        &format!("/api/meals/{}/nutrients?amount=100&unit=g", meal_ids[0]),
        &user,
    )
    .await;
    assert_codes(&nutrients["nutrients"], &EXPECTED_CODES);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn auth_list_tie_breaks(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let user = create_user_session(&router, &admin, "tester", "testpassword").await;
    let ts = same_ts();

    let (identity_id, security_stamp): (Uuid, Uuid) = sqlx::query_as(
        "SELECT id, session_security_stamp FROM identities WHERE username = 'tester'",
    )
    .fetch_one(&pool)
    .await
    .expect("tester identity");

    let key_ids = [id(1), id(2), id(3), id(4)];
    for (index, key_id) in key_ids.iter().enumerate() {
        let n = index + 1;
        sqlx::query(
            "INSERT INTO api_keys \
             (id, identity_id, identity_security_stamp, name, token_hash, \
              token_hint, scope, created_at) \
             VALUES ($1, $2, $3, $4, $5, $6, 'read', $7)",
        )
        .bind(*key_id)
        .bind(identity_id)
        .bind(security_stamp)
        .bind(format!("Seeded key {n}"))
        .bind(format!("seeded-token-hash-{n}"))
        .bind(format!("calco_pat_seeded_{n}"))
        .bind(ts)
        .execute(&pool)
        .await
        .expect("insert api key");
    }

    let keys: Value = get_json(&router, "/api/auth/api-keys", &user).await;
    let key_items = keys["items"].as_array().expect("api key items");
    let expected_key_ids: Vec<String> = key_ids
        .iter()
        .rev()
        .map(|value| value.to_string())
        .collect();
    assert_eq!(ids_in_order(key_items), expected_key_ids);

    let seeded_ids = [id(11), id(12), id(13), id(14)];
    for (index, seeded_id) in seeded_ids.iter().enumerate() {
        let n = index + 1;
        sqlx::query(
            "INSERT INTO identities \
             (id, username, password_hash, role, status, created_at, updated_at, \
              session_security_stamp) \
             VALUES ($1, $2, 'test-password-hash', 'user', 'active', $3, $3, $4)",
        )
        .bind(*seeded_id)
        .bind(format!("seeded-user-{n}"))
        .bind(ts)
        .bind(id(9_000 + n as u128))
        .execute(&pool)
        .await
        .expect("insert seeded identity");
        sqlx::query(
            "INSERT INTO user_profiles \
             (id, identity_id, display_name, created_at, updated_at) \
             VALUES ($1, $2, $3, $4, $4)",
        )
        .bind(*seeded_id)
        .bind(*seeded_id)
        .bind(format!("Seeded user {n}"))
        .bind(ts)
        .execute(&pool)
        .await
        .expect("insert seeded profile");
    }

    let users: Value = get_json(&router, "/api/admin/users", &admin).await;
    let seeded_set: HashSet<String> = seeded_ids.iter().map(|value| value.to_string()).collect();
    let listed_user_ids: Vec<String> = users["users"]
        .as_array()
        .expect("users")
        .iter()
        .filter_map(|user| user["id"].as_str().map(str::to_owned))
        .filter(|user_id| seeded_set.contains(user_id))
        .collect();
    let expected_user_ids: Vec<String> = seeded_ids
        .iter()
        .rev()
        .map(|value| value.to_string())
        .collect();
    assert_eq!(listed_user_ids, expected_user_ids);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn import_errors_created_at_then_id(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let ts = same_ts();
    let import_id = id(50);

    sqlx::query(
        "INSERT INTO imports (id, source, status, created_at) \
         VALUES ($1, 'OFF', 'pending', $2)",
    )
    .bind(import_id)
    .bind(ts)
    .execute(&pool)
    .await
    .expect("insert import");

    for n in (1u128..=4).rev() {
        sqlx::query(
            "INSERT INTO import_errors (id, import_id, row_number, error, created_at) \
             VALUES ($1, $2, $3, $4, $5)",
        )
        .bind(id(n))
        .bind(import_id)
        .bind(n as i32)
        .bind(format!("error {n}"))
        .bind(ts)
        .execute(&pool)
        .await
        .expect("insert import error");
    }

    let errors: Value =
        get_json(&router, &format!("/api/imports/{import_id}/errors"), &admin).await;
    let row_numbers: Vec<i64> = errors["items"]
        .as_array()
        .expect("errors items")
        .iter()
        .map(|item| item["row_number"].as_i64().expect("row number"))
        .collect();
    assert_eq!(row_numbers, vec![1, 2, 3, 4]);
}
