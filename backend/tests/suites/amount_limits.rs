use crate::common::*;
use axum::http::StatusCode;
use calco_backend::db::DbPool;
use serde_json::{Value, json};

const MAX_QUANTITY: i64 = 1_000_000;
const MAX_NUTRIENT: i64 = 1_000_000_000;

fn food(kcal: i64, serving_grams: i64, default_quantity: i64) -> Value {
    json!({
        "name": "Oats",
        "categories": [],
        "default_quantity": default_quantity,
        "default_unit": "g",
        "nutrients": [
            { "code": "ENERGY_KCAL", "amount_per_100g": kcal },
            { "code": "PROTEIN_G", "amount_per_100g": 5 },
            { "code": "CARBS_G", "amount_per_100g": 10 },
            { "code": "FAT_G", "amount_per_100g": 2 }
        ],
        "servings": [{ "unit": "cup", "grams_per_unit": serving_grams }]
    })
}

fn log(food_id: &str, amount: i64) -> Value {
    json!({
        "log_date": "2026-09-14",
        "meal_slot": "lunch",
        "device_timezone": "UTC",
        "item": { "type": "product", "id": food_id },
        "quantity": { "amount": amount, "unit": "g" }
    })
}

fn ad_hoc_log(amount: i64, kcal: i64) -> Value {
    json!({
        "log_date": "2026-09-14",
        "name": "Wrap",
        "quantity": { "amount": amount, "unit": "g" },
        "nutrients": [
            { "code": "ENERGY_KCAL", "amount": kcal, "unit": "kcal" },
            { "code": "PROTEIN_G", "amount": 24, "unit": "g" },
            { "code": "CARBS_G", "amount": 48, "unit": "g" },
            { "code": "FAT_G", "amount": 25, "unit": "g" }
        ]
    })
}

fn meal(food_id: &str, component: i64, total: i64) -> Value {
    json!({
        "name": "Porridge",
        "total_quantity": { "amount": total, "unit": "g" },
        "components": [{
            "item": { "type": "product", "id": food_id },
            "quantity": { "amount": component, "unit": "g" }
        }]
    })
}

#[sqlx::test]
async fn new_amounts_are_accepted_at_the_limit_and_rejected_above_it(pool: DbPool) {
    let router = app(pool).await;
    let (_, user) = bootstrap_and_user(&router).await;
    let created: Value = post_json(
        &router,
        "/api/foods/custom",
        &user,
        &food(MAX_NUTRIENT, MAX_QUANTITY, MAX_QUANTITY),
        StatusCode::CREATED,
    )
    .await;
    let food_id = created["id"].as_str().unwrap();

    for (uri, body) in [
        ("/api/logs", log(food_id, MAX_QUANTITY)),
        ("/api/logs/ad-hoc", ad_hoc_log(MAX_QUANTITY, MAX_NUTRIENT)),
        ("/api/meals", meal(food_id, MAX_QUANTITY, MAX_QUANTITY)),
    ] {
        let _: Value = post_json(&router, uri, &user, &body, StatusCode::CREATED).await;
    }

    for (uri, body) in [
        ("/api/foods/custom", food(MAX_NUTRIENT + 1, 1, 1)),
        ("/api/foods/custom", food(1, MAX_QUANTITY + 1, 1)),
        ("/api/foods/custom", food(1, 1, MAX_QUANTITY + 1)),
        ("/api/logs", log(food_id, MAX_QUANTITY + 1)),
        (
            "/api/logs/batch",
            json!({ "items": [log(food_id, MAX_QUANTITY + 1)] }),
        ),
        ("/api/logs/ad-hoc", ad_hoc_log(MAX_QUANTITY + 1, 1)),
        ("/api/logs/ad-hoc", ad_hoc_log(1, MAX_NUTRIENT + 1)),
        ("/api/meals", meal(food_id, MAX_QUANTITY + 1, 1)),
        ("/api/meals", meal(food_id, 1, MAX_QUANTITY + 1)),
    ] {
        let error: Value = post_json(&router, uri, &user, &body, StatusCode::BAD_REQUEST).await;
        let message = error["error"]["message"].as_str().unwrap();
        assert!(message.contains("too large"), "{uri}: {message}");
    }
}

#[sqlx::test]
async fn a_log_saved_before_the_limit_can_be_read_annotated_and_deleted(pool: DbPool) {
    let database = pool.clone();
    let router = app(pool).await;
    let (_, user) = bootstrap_and_user(&router).await;
    let created: Value = post_json(
        &router,
        "/api/foods/custom",
        &user,
        &food(520, 1, 1),
        StatusCode::CREATED,
    )
    .await;
    let food_id = created["id"].as_str().unwrap();
    let created: Value = post_json(
        &router,
        "/api/logs",
        &user,
        &log(food_id, 100),
        StatusCode::CREATED,
    )
    .await;
    let uri = format!("/api/logs/{}", created["id"].as_str().unwrap());
    sqlx::query("UPDATE food_logs SET quantity = 1e22")
        .execute(&database)
        .await
        .unwrap();

    let stored: Value = get_json(&router, &uri, &user).await;
    let quantity = &stored["quantity"];
    assert_eq!(quantity["amount"], "10000000000000000000000");

    for body in [
        json!({ "notes": "typo" }),
        json!({ "notes": "typo again", "quantity": quantity }),
    ] {
        let updated: Value = put_json(&router, &uri, &user, &body, StatusCode::OK).await;
        assert_eq!(updated["notes"], body["notes"]);
        assert_eq!(&updated["quantity"], quantity);
    }
    let _: Value = put_json(
        &router,
        &uri,
        &user,
        &json!({ "quantity": { "amount": 2_000_000, "unit": "g" } }),
        StatusCode::BAD_REQUEST,
    )
    .await;

    delete_no_content(&router, &uri, &user).await;
}

#[sqlx::test]
async fn a_resent_log_amount_matches_despite_the_rounding_of_responses(pool: DbPool) {
    let database = pool.clone();
    let router = app(pool).await;
    let (_, user) = bootstrap_and_user(&router).await;
    let created: Value = post_json(
        &router,
        "/api/logs/ad-hoc",
        &user,
        &ad_hoc_log(100, 520),
        StatusCode::CREATED,
    )
    .await;
    sqlx::query("UPDATE food_logs SET quantity = 1234567.12345678")
        .execute(&database)
        .await
        .unwrap();
    let uri = format!("/api/logs/{}", created["id"].as_str().unwrap());
    let stored: Value = get_json(&router, &uri, &user).await;
    let body = json!({ "notes": "typo", "quantity": stored["quantity"] });
    let updated: Value = put_json(&router, &uri, &user, &body, StatusCode::OK).await;
    assert_eq!(updated["notes"], "typo");
}

#[sqlx::test]
async fn meals_and_foods_saved_before_the_limit_can_be_renamed(pool: DbPool) {
    const STORED: i64 = MAX_QUANTITY * 2;
    const STORED_NUTRIENT: i64 = MAX_NUTRIENT * 2;
    let database = pool.clone();
    let router = app(pool).await;
    let (_, user) = bootstrap_and_user(&router).await;
    let created: Value = post_json(
        &router,
        "/api/foods/custom",
        &user,
        &food(1, 1, 1),
        StatusCode::CREATED,
    )
    .await;
    let food_id = created["id"].as_str().unwrap();
    let created: Value = post_json(
        &router,
        "/api/meals",
        &user,
        &meal(food_id, 1, 1),
        StatusCode::CREATED,
    )
    .await;
    let meal_uri = format!("/api/meals/{}", created["id"].as_str().unwrap());
    let food_uri = format!("/api/foods/custom/{food_id}");
    for sql in [
        "UPDATE products SET default_quantity = 2000000",
        "UPDATE product_servings SET grams_per_unit = 2000000",
        "UPDATE product_nutrients SET amount_per_100g = 2000000000 WHERE amount_per_100g = 1",
        "UPDATE meals SET total_quantity_amount = 2000000",
        "UPDATE meal_components SET quantity = 2000000",
    ] {
        let result = sqlx::query(sql).execute(&database).await.unwrap();
        assert_eq!(result.rows_affected(), 1, "{sql}");
    }

    for (uri, mut body) in [
        (&meal_uri, meal(food_id, STORED, STORED)),
        (&food_uri, food(STORED_NUTRIENT, STORED, STORED)),
    ] {
        body["name"] = json!("Renamed");
        let _: Value = put_json(&router, uri, &user, &body, StatusCode::OK).await;
    }
    for (uri, body) in [
        (&meal_uri, meal(food_id, STORED + 1, STORED)),
        (&meal_uri, meal(food_id, STORED, STORED + 1)),
        (&food_uri, food(STORED_NUTRIENT + 1, STORED, STORED)),
        (&food_uri, food(STORED_NUTRIENT, STORED + 1, STORED)),
        (&food_uri, food(STORED_NUTRIENT, STORED, STORED + 1)),
    ] {
        let _: Value = put_json(&router, uri, &user, &body, StatusCode::BAD_REQUEST).await;
    }
}

#[sqlx::test]
async fn quantities_below_the_smallest_shown_amount_are_rejected_but_zero_nutrients_are_not(
    pool: DbPool,
) {
    let router = app(pool).await;
    let (_, user) = bootstrap_and_user(&router).await;
    let created: Value = post_json(
        &router,
        "/api/foods/custom",
        &user,
        &food(0, 1, 1),
        StatusCode::CREATED,
    )
    .await;
    let food_id = created["id"].as_str().unwrap();

    for (amount, status) in [
        ("0.000001", StatusCode::CREATED),
        ("0.0000009", StatusCode::BAD_REQUEST),
        ("1e-28", StatusCode::BAD_REQUEST),
    ] {
        let mut tiny_component = meal(food_id, 1, 1_000_000);
        tiny_component["components"][0]["quantity"]["amount"] = json!(amount);
        let mut tiny_log = log(food_id, 1);
        tiny_log["quantity"]["amount"] = json!(amount);
        for (uri, body) in [("/api/meals", tiny_component), ("/api/logs", tiny_log)] {
            let _: Value = post_json(&router, uri, &user, &body, status).await;
        }
    }
}

#[sqlx::test]
async fn a_stored_meal_that_overflows_only_loses_its_own_nutrition(pool: DbPool) {
    let database = pool.clone();
    let router = app(pool).await;
    let (admin, alice) = bootstrap_and_user(&router).await;
    let bob = create_user_session(&router, &admin, "bob", "testpassword").await;
    let created: Value = post_json(
        &router,
        "/api/foods/custom",
        &alice,
        &food(100, 1, 1),
        StatusCode::CREATED,
    )
    .await;
    let body = meal(created["id"].as_str().unwrap(), 1, 1_000_000);
    let created: Value = post_json(&router, "/api/meals", &alice, &body, StatusCode::CREATED).await;
    let uri = format!("/api/meals/{}", created["id"].as_str().unwrap());
    sqlx::query("UPDATE meal_components SET quantity = 1e-28")
        .execute(&database)
        .await
        .unwrap();

    let list: Value = get_json(&router, "/api/meals", &bob).await;
    assert_eq!(list["items"][0]["name"], "Porridge");
    assert!(list["items"][0]["nutrition_summary"].is_null());
    for query in ["scope=my_meals", "q=Porridge"] {
        let uri = format!("/api/log-items/search?{query}");
        let found: Value = get_json(&router, &uri, &bob).await;
        assert!(!found["items"].as_array().unwrap().is_empty(), "{query}");
    }
    let renamed: Value = put_json(
        &router,
        &uri,
        &alice,
        &json!({ "name": "Fixed" }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(renamed["name"], "Fixed");

    let mut whole_meal = renamed.clone();
    whole_meal["name"] = json!("Fixed again");
    assert_eq!(whole_meal["components"][0]["quantity"]["amount"], "0");
    let _: Value = put_json(&router, &uri, &alice, &whole_meal, StatusCode::OK).await;
    assert_eq!(stored_amount(&database, "meal_components").await, 1e-28);

    whole_meal["components"][0]["quantity"]["unit"] = json!("kg");
    let _: Value = put_json(&router, &uri, &alice, &whole_meal, StatusCode::BAD_REQUEST).await;
}

async fn stored_amount(database: &DbPool, table: &str) -> f64 {
    sqlx::query_scalar(sqlx::AssertSqlSafe(format!("SELECT quantity FROM {table}")))
        .fetch_one(database)
        .await
        .unwrap()
}

#[sqlx::test]
async fn overflowing_requests_are_rejected_and_save_nothing(pool: DbPool) {
    let database = pool.clone();
    let router = app(pool).await;
    let (_, user) = bootstrap_and_user(&router).await;
    let created: Value = post_json(
        &router,
        "/api/foods/custom",
        &user,
        &food(1, 1, 1),
        StatusCode::CREATED,
    )
    .await;
    let food_id = created["id"].as_str().unwrap();
    let created: Value = post_json(
        &router,
        "/api/meals",
        &user,
        &meal(food_id, 100, 100),
        StatusCode::CREATED,
    )
    .await;
    let nutrients_uri = format!(
        "/api/meals/{}/nutrients?amount=7e28&unit=kg",
        created["id"].as_str().unwrap()
    );
    for uri in [
        nutrients_uri.as_str(),
        "/api/logs/latest-slots?before=-262143-01-20",
    ] {
        let (status, _) = get_status(&router, uri, &user).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{uri}");
    }

    let created: Value = post_json(
        &router,
        "/api/logs/ad-hoc",
        &user,
        &ad_hoc_log(1, MAX_NUTRIENT),
        StatusCode::CREATED,
    )
    .await;
    sqlx::query("UPDATE food_logs SET quantity = 1e-28")
        .execute(&database)
        .await
        .unwrap();
    let _: Value = put_json(
        &router,
        &format!("/api/logs/{}", created["id"].as_str().unwrap()),
        &user,
        &json!({ "quantity": { "amount": MAX_QUANTITY, "unit": "g" } }),
        StatusCode::BAD_REQUEST,
    )
    .await;
    for (unit, status) in [("g", StatusCode::OK), ("kg", StatusCode::BAD_REQUEST)] {
        let _: Value = put_json(
            &router,
            &format!("/api/logs/{}", created["id"].as_str().unwrap()),
            &user,
            &json!({ "notes": "x", "quantity": { "amount": "0", "unit": unit } }),
            status,
        )
        .await;
    }
    assert_eq!(stored_amount(&database, "food_logs").await, 1e-28);

    // Imported nutrients have no maximum.
    sqlx::query("UPDATE product_nutrients SET amount_per_100g = 7e28 WHERE amount_per_100g = 1")
        .execute(&database)
        .await
        .unwrap();
    for (uri, body) in [
        ("/api/logs", log(food_id, 1000)),
        ("/api/meals", meal(food_id, 100, 1000)),
    ] {
        let _: Value = post_json(&router, uri, &user, &body, StatusCode::BAD_REQUEST).await;
    }
    let meals: Value = get_json(&router, "/api/meals", &user).await;
    assert_eq!(meals["items"].as_array().unwrap().len(), 1);
}

#[sqlx::test]
async fn a_meal_total_that_is_not_a_mass_still_saves_without_nutrition(pool: DbPool) {
    let router = app(pool).await;
    let (_, user) = bootstrap_and_user(&router).await;
    let created: Value = post_json(
        &router,
        "/api/foods/custom",
        &user,
        &food(1, 1, 1),
        StatusCode::CREATED,
    )
    .await;
    let mut body = meal(created["id"].as_str().unwrap(), 100, 1);
    body["total_quantity"]["unit"] = json!("serving");
    let saved: Value = post_json(&router, "/api/meals", &user, &body, StatusCode::CREATED).await;
    assert!(saved["nutrition_summary"].is_null());
}

#[sqlx::test]
async fn day_totals_stop_at_the_largest_amount(pool: DbPool) {
    let database = pool.clone();
    let router = app(pool).await;
    let (_, user) = bootstrap_and_user(&router).await;
    for _ in 0..2 {
        let _: Value = post_json(
            &router,
            "/api/logs/ad-hoc",
            &user,
            &ad_hoc_log(1, 5),
            StatusCode::CREATED,
        )
        .await;
    }
    sqlx::query("UPDATE food_log_nutrients SET amount = 5e28 WHERE amount = 5")
        .execute(&database)
        .await
        .unwrap();
    let summary: Value = get_json(
        &router,
        "/api/logs/summary?from_date=2026-09-14&to_date=2026-09-14",
        &user,
    )
    .await;
    assert!(summary.to_string().contains("79228162514264"), "{summary}");
    let _: Value = get_json(&router, "/api/nutrition/details?date=2026-09-14", &user).await;
}
