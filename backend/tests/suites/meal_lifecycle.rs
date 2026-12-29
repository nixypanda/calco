use crate::common::*;
use axum::http::StatusCode;
use calco_backend::db::DbPool;
use serde_json::{Value, json};

async fn seed_product(router: &axum::Router, user: &str, name: &str, kcal: i64) -> String {
    let payload = json!({
        "name": name,
        "categories": ["test"],
        "default_quantity": 1,
        "default_unit": "g",
        "nutrients": [
            { "code": "ENERGY_KCAL", "amount_per_100g": kcal },
            { "code": "PROTEIN_G", "amount_per_100g": 5 },
            { "code": "CARBS_G", "amount_per_100g": 10 },
            { "code": "FAT_G", "amount_per_100g": 2 }
        ],
        "servings": [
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
    created["id"].as_str().unwrap().to_string()
}

#[sqlx::test]
async fn meal_lifecycle_create_read_list_update_nutrients_delete(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let oats_id = seed_product(&router, &user, "Oats", 380).await;
    let milk_id = seed_product(&router, &user, "Milk", 60).await;

    // ── Create meal ─────────────────────────────────────────────────────
    // Total component weight: 50 + 200 = 250g; set total_quantity to match.
    let create_payload = json!({
        "name": "Porridge",
        "notes": "morning meal",
        "total_quantity": { "amount": 250, "unit": "g" },
        "components": [
            { "item": { "type": "product", "id": oats_id }, "quantity": { "amount": 50, "unit": "g" } },
            { "item": { "type": "product", "id": milk_id }, "quantity": { "amount": 200, "unit": "g" } }
        ]
    });
    let created: Value = post_json(
        &router,
        "/api/meals",
        &user,
        &create_payload,
        StatusCode::CREATED,
    )
    .await;
    let meal_id = created["id"].as_str().unwrap().to_string();
    assert_eq!(created["name"], "Porridge");
    assert_eq!(created["components"].as_array().unwrap().len(), 2);
    assert_amount(&created["nutrition_summary"]["energy_kcal"], 310.0);
    assert_amount(&created["nutrition_summary"]["protein_g"], 12.5);
    assert_amount(
        &created["components"][0]["nutrition_summary"]["energy_kcal"],
        190.0,
    );

    // ── Read by id ──────────────────────────────────────────────────────
    let fetched: Value = get_json(&router, &format!("/api/meals/{meal_id}"), &user).await;
    assert_eq!(fetched["id"], meal_id);
    assert_amount(&fetched["nutrition_summary"]["energy_kcal"], 310.0);

    // ── List ────────────────────────────────────────────────────────────
    let list: Value = get_json(&router, "/api/meals", &user).await;
    assert!(
        list["items"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["id"] == meal_id)
    );

    // ── Nutrients for the full 250g portion ─────────────────────────────
    // Oats: 50g * 380 kcal / 100g = 190 kcal
    // Milk: 200g * 60  kcal / 100g = 120 kcal
    // Total at 250g: 310 kcal
    let nutrients: Value = get_json(
        &router,
        &format!("/api/meals/{meal_id}/nutrients?amount=250&unit=g"),
        &user,
    )
    .await;
    assert_amount(&nutrients["nutrition_summary"]["energy_kcal"], 310.0);
    assert_amount(&nutrients["nutrition_summary"]["protein_g"], 12.5);
    let kcal = nutrients["nutrients"]
        .as_array()
        .unwrap()
        .iter()
        .find(|n| n["code"] == "ENERGY_KCAL")
        .expect("ENERGY_KCAL missing from meal nutrients");
    let kcal_amount: f64 = kcal["amount"].as_str().unwrap().parse().unwrap();
    assert!(
        (kcal_amount - 310.0).abs() < 0.001,
        "expected 310 kcal, got {kcal_amount}"
    );

    // ── Update ──────────────────────────────────────────────────────────
    let update_payload = json!({
        "name": "Oat Porridge",
        "components": [
            { "item": { "type": "product", "id": oats_id }, "quantity": { "amount": 80, "unit": "g" } }
        ]
    });
    let updated: Value = put_json(
        &router,
        &format!("/api/meals/{meal_id}"),
        &user,
        &update_payload,
        StatusCode::OK,
    )
    .await;
    assert_eq!(updated["name"], "Oat Porridge");
    assert_eq!(updated["components"].as_array().unwrap().len(), 1);

    // ── Delete ──────────────────────────────────────────────────────────
    delete_no_content(&router, &format!("/api/meals/{meal_id}"), &user).await;
    let (status, _) = get_status(&router, &format!("/api/meals/{meal_id}"), &user).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
}

fn assert_amount(value: &Value, expected: f64) {
    let actual: f64 = value.as_str().unwrap().parse().unwrap();
    assert!(
        (actual - expected).abs() < 0.001,
        "expected {expected}, got {actual}"
    );
}

#[sqlx::test]
async fn null_clears_a_meals_notes_and_total_but_an_omitted_field_keeps_them(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let oats = seed_product(&router, &user, "Oats", 380).await;
    let body = json!({
        "name": "Porridge",
        "notes": "morning",
        "total_quantity": { "amount": 50, "unit": "g" },
        "components": [
            { "item": { "type": "product", "id": oats }, "quantity": { "amount": 50, "unit": "g" } }
        ]
    });
    let created: Value = post_json(&router, "/api/meals", &user, &body, StatusCode::CREATED).await;
    let uri = format!("/api/meals/{}", created["id"].as_str().unwrap());

    let kept: Value = put_json(
        &router,
        &uri,
        &user,
        &json!({ "name": "Oats" }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(kept["notes"], "morning");
    assert_eq!(kept["total_quantity"]["unit"], "g");

    let nulls = json!({ "notes": null, "total_quantity": null });
    let cleared: Value = put_json(&router, &uri, &user, &nulls, StatusCode::OK).await;
    assert!(cleared["notes"].is_null());
    assert!(cleared["total_quantity"].is_null());
}

#[sqlx::test]
async fn a_meal_whose_food_was_deleted_can_still_be_renamed(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let oats = seed_product(&router, &user, "Oats", 380).await;
    let body = json!({
        "name": "Before",
        "components": [
            { "item": { "type": "product", "id": oats }, "quantity": { "amount": 50, "unit": "g" } }
        ]
    });
    let created: Value = post_json(&router, "/api/meals", &user, &body, StatusCode::CREATED).await;
    delete_no_content(&router, &format!("/api/foods/custom/{oats}"), &user).await;

    let renamed: Value = put_json(
        &router,
        &format!("/api/meals/{}", created["id"].as_str().unwrap()),
        &user,
        &json!({ "name": "After" }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(renamed["name"], "After");
}

#[sqlx::test]
async fn a_new_meal_total_is_positive_and_in_a_known_unit(pool: DbPool) {
    let database = pool.clone();
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let oats = seed_product(&router, &user, "Oats", 380).await;
    let body = |amount: i64, unit: &str| {
        json!({
            "name": "Porridge",
            "total_quantity": { "amount": amount, "unit": unit },
            "components": [
                { "item": { "type": "product", "id": oats }, "quantity": { "amount": 50, "unit": "g" } }
            ]
        })
    };
    let created: Value = post_json(
        &router,
        "/api/meals",
        &user,
        &body(5, "g"),
        StatusCode::CREATED,
    )
    .await;
    let uri = format!("/api/meals/{}", created["id"].as_str().unwrap());
    for (amount, unit) in [(-5, "g"), (0, "g"), (5, "banana")] {
        let bad = body(amount, unit);
        let _: Value = post_json(&router, "/api/meals", &user, &bad, StatusCode::BAD_REQUEST).await;
        let _: Value = put_json(&router, &uri, &user, &bad, StatusCode::BAD_REQUEST).await;
    }

    for (amount, unit) in [(-5, "g"), (5, "banana")] {
        sqlx::query("UPDATE meals SET total_quantity_amount = $1, total_quantity_unit = $2")
            .bind(amount as f64)
            .bind(unit)
            .execute(&database)
            .await
            .unwrap();
        let _: Value = put_json(&router, &uri, &user, &body(amount, unit), StatusCode::OK).await;
    }
    let changed = body(6, "banana");
    let _: Value = put_json(&router, &uri, &user, &changed, StatusCode::BAD_REQUEST).await;
}
