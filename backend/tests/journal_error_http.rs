//! HTTP-boundary regression coverage for journal errors.
//!
//! A meal aggregate whose component product cannot be resolved is a
//! `JournalError::MissingComponents`. That error must leave the real Axum
//! router as `404 missing_components`, not a generic `500 internal`. A meal id
//! that does not exist is a plain missing resource and must keep its distinct
//! `404 not_found` semantics.
use calco_backend::db::DbPool;

mod common;

use axum::{
    Router,
    body::Body,
    http::{Method, Request, StatusCode},
};
use common::*;
use serde_json::{Value, json};
use uuid::Uuid;

async fn assert_not_found_error(router: &Router, request: Request<Body>, expected_code: &str) {
    let (status, _headers, bytes) = send(router, request).await;
    assert_status(status, StatusCode::NOT_FOUND, &bytes);
    let body: Value = parse_json(&bytes);
    assert_eq!(body["error"]["code"], expected_code);
    assert!(
        body["error"]["message"]
            .as_str()
            .is_some_and(|message| !message.is_empty()),
        "expected a non-empty error message, got {body}"
    );
}

async fn seed_product(router: &Router, user: &str) -> String {
    let payload = json!({
        "name": "Regression Product",
        "categories": ["test"],
        "default_quantity": 1,
        "default_unit": "g",
        "nutrients": [
            { "code": "ENERGY_KCAL", "amount_per_100g": 100 },
            { "code": "PROTEIN_G", "amount_per_100g": 5 },
            { "code": "CARBS_G", "amount_per_100g": 10 },
            { "code": "FAT_G", "amount_per_100g": 2 }
        ],
        "servings": [{ "unit": "g", "grams_per_unit": 1 }]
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

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn create_meal_with_unresolvable_product_returns_404_missing_components(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    // `build_components` resolves every product before persisting the meal. A
    // random id cannot resolve, so the catalog NotFound becomes
    // JournalError::MissingComponents and must surface as 404.
    let payload = json!({
        "name": "Unresolvable Meal",
        "components": [{
            "item": { "type": "product", "id": Uuid::new_v4() },
            "quantity": { "amount": 100, "unit": "g" }
        }]
    });
    let request = json_request(Method::POST, "/api/meals", Some(&user), &payload);
    assert_not_found_error(&router, request, "missing_components").await;
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn update_meal_with_unresolvable_product_returns_404_missing_components(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let product_id = seed_product(&router, &user).await;
    let create_payload = json!({
        "name": "Valid Meal",
        "components": [{
            "item": { "type": "product", "id": product_id },
            "quantity": { "amount": 100, "unit": "g" }
        }]
    });
    let created: Value = post_json(
        &router,
        "/api/meals",
        &user,
        &create_payload,
        StatusCode::CREATED,
    )
    .await;
    let meal_id = created["id"].as_str().unwrap();

    // Replacing components takes the same resolution path as creation.
    let update_payload = json!({
        "components": [{
            "item": { "type": "product", "id": Uuid::new_v4() },
            "quantity": { "amount": 100, "unit": "g" }
        }]
    });
    let request = json_request(
        Method::PUT,
        &format!("/api/meals/{meal_id}"),
        Some(&user),
        &update_payload,
    );
    assert_not_found_error(&router, request, "missing_components").await;
}

async fn create_meal_using_product(
    router: &Router,
    user: &str,
    product_id: &str,
    name: &str,
) -> String {
    let payload = json!({
        "name": name,
        "components": [{
            "item": { "type": "product", "id": product_id },
            "quantity": { "amount": 100, "unit": "g" }
        }]
    });
    let created: Value = post_json(router, "/api/meals", user, &payload, StatusCode::CREATED).await;
    created["id"].as_str().unwrap().to_string()
}

/// A saved recipe whose component product no longer resolves.
///
/// Deleting a custom food is a soft delete (`products.deleted_at` is set), so
/// `meal_components.component_product_id` and the item CHECK constraint stay
/// intact. `resolve_products` filters soft-deleted rows out, so reading the
/// saved meal back degrades exactly the way the app's `missing_components`
/// handling targets.
async fn seed_degraded_meal(router: &Router, user: &str) -> String {
    let product_id = seed_product(router, user).await;
    let meal_id = create_meal_using_product(router, user, &product_id, "Saved Recipe").await;
    delete_no_content(router, &format!("/api/foods/custom/{product_id}"), user).await;
    meal_id
}

/// Same as `create_meal_using_product`, but declares a total quantity so the
/// response has a computable declared nutrition summary when products resolve.
async fn create_meal_with_total(
    router: &Router,
    user: &str,
    product_id: &str,
    name: &str,
) -> String {
    let payload = json!({
        "name": name,
        "total_quantity": { "amount": 100, "unit": "g" },
        "components": [{
            "item": { "type": "product", "id": product_id },
            "quantity": { "amount": 100, "unit": "g" }
        }]
    });
    let created: Value = post_json(router, "/api/meals", user, &payload, StatusCode::CREATED).await;
    created["id"].as_str().unwrap().to_string()
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn meal_list_keeps_healthy_and_degraded_entries_without_partial_totals(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let healthy_product_id = seed_product(&router, &user).await;
    let healthy_meal_id =
        create_meal_with_total(&router, &user, &healthy_product_id, "Healthy Recipe").await;

    let degraded_product_id = seed_product(&router, &user).await;
    let degraded_meal_id =
        create_meal_with_total(&router, &user, &degraded_product_id, "Degraded Recipe").await;
    delete_no_content(
        &router,
        &format!("/api/foods/custom/{degraded_product_id}"),
        &user,
    )
    .await;

    let list: Value = get_json(&router, "/api/meals", &user).await;
    let items = list["items"].as_array().expect("items must be an array");
    assert_eq!(items.len(), 2, "both meals must remain listable: {list}");

    let healthy = items
        .iter()
        .find(|item| item["id"] == healthy_meal_id)
        .expect("healthy meal must be locatable in list");
    let degraded = items
        .iter()
        .find(|item| item["id"] == degraded_meal_id)
        .expect("degraded meal must be locatable in list");

    // The healthy entry keeps its full declared summary: 100g of a product with
    // 100 kcal / 5 g protein per 100g, logged as a 100g portion.
    assert!(
        !healthy["nutrition_summary"].is_null(),
        "healthy meal lost its nutrition summary: {healthy}"
    );
    let kcal: f64 = healthy["nutrition_summary"]["energy_kcal"]
        .as_str()
        .expect("energy_kcal must be a decimal string")
        .parse()
        .unwrap();
    assert!(
        (kcal - 100.0).abs() < 0.001,
        "expected 100 kcal, got {kcal}"
    );
    let protein: f64 = healthy["nutrition_summary"]["protein_g"]
        .as_str()
        .expect("protein_g must be a decimal string")
        .parse()
        .unwrap();
    assert!(
        (protein - 5.0).abs() < 0.001,
        "expected 5 g protein, got {protein}"
    );

    // The degraded entry is still locatable with its declared total and item
    // reference, but carries no nutrition at all — no partial/zeroed totals
    // that a client could mistake for real data.
    let declared: f64 = degraded["total_quantity"]["amount"]
        .as_str()
        .expect("total_quantity.amount must be a decimal string")
        .parse()
        .unwrap();
    assert!(
        (declared - 100.0).abs() < 0.001,
        "degraded meal lost its declared total"
    );
    assert!(
        degraded["nutrition_summary"].is_null(),
        "degraded meal must not report a partial nutrition summary: {degraded}"
    );
    let components = degraded["components"]
        .as_array()
        .expect("components must be an array");
    assert_eq!(components.len(), 1);
    assert_eq!(components[0]["item"]["id"], degraded_product_id);
    assert!(
        components[0]["nutrition_summary"].is_null(),
        "degraded component must not report partial nutrition: {}",
        components[0]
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
async fn degraded_saved_meal_nutrients_returns_404_missing_components(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let meal_id = seed_degraded_meal(&router, &user).await;

    let (status, body) = get_status(
        &router,
        &format!("/api/meals/{meal_id}/nutrients?amount=100&unit=g"),
        &user,
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND, "body: {body}");
    assert_eq!(body["error"]["code"], "missing_components");
}

/// The app reads saved recipes through `GET /api/meals/{id}` as well, so the
/// same degraded state must be a structured 404 there too.
#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn degraded_saved_meal_detail_returns_404_missing_components(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let meal_id = seed_degraded_meal(&router, &user).await;

    let (status, body) = get_status(&router, &format!("/api/meals/{meal_id}"), &user).await;
    assert_eq!(status, StatusCode::NOT_FOUND, "body: {body}");
    assert_eq!(body["error"]["code"], "missing_components");
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn degraded_saved_meal_can_be_repaired(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let meal_id = seed_degraded_meal(&router, &user).await;

    let replacement_product_id = seed_product(&router, &user).await;
    let repair_payload = json!({
        "components": [{
            "item": { "type": "product", "id": replacement_product_id },
            "quantity": { "amount": 100, "unit": "g" }
        }]
    });
    let repaired: Value = put_json(
        &router,
        &format!("/api/meals/{meal_id}"),
        &user,
        &repair_payload,
        StatusCode::OK,
    )
    .await;
    assert_eq!(repaired["components"].as_array().unwrap().len(), 1);

    let detail: Value = get_json(&router, &format!("/api/meals/{meal_id}"), &user).await;
    assert_eq!(detail["id"], meal_id);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn degraded_saved_meal_can_be_deleted(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let meal_id = seed_degraded_meal(&router, &user).await;

    delete_no_content(&router, &format!("/api/meals/{meal_id}"), &user).await;
    let (status, _) = get_status(&router, &format!("/api/meals/{meal_id}"), &user).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn missing_meal_keeps_plain_404_not_found_semantics(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let missing_id = Uuid::new_v4();

    let (status, body) = get_status(&router, &format!("/api/meals/{missing_id}"), &user).await;
    assert_eq!(status, StatusCode::NOT_FOUND, "body: {body}");
    assert_eq!(body["error"]["code"], "not_found");

    let (status, body) = get_status(
        &router,
        &format!("/api/meals/{missing_id}/nutrients?amount=100&unit=g"),
        &user,
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND, "body: {body}");
    assert_eq!(body["error"]["code"], "not_found");
}
