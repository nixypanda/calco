use crate::common::*;
use axum::Router;
use axum::http::{Method, StatusCode};
use calco_backend::db::{DbPool, DbTimestamp};
use serde_json::{Value, json};
use uuid::Uuid;

async fn create_custom_product(
    router: &Router,
    user: &str,
    name: &str,
    brand: Option<&str>,
    categories: &[&str],
) -> String {
    create_custom_product_with_kcal(router, user, name, brand, categories, 100).await
}

async fn create_custom_product_with_kcal(
    router: &Router,
    user: &str,
    name: &str,
    brand: Option<&str>,
    categories: &[&str],
    energy_kcal: i64,
) -> String {
    let payload = json!({
        "name": name,
        "brand": brand,
        "categories": categories,
        "default_quantity": 1,
        "default_unit": "g",
        "nutrients": [
            { "code": "ENERGY_KCAL", "amount_per_100g": energy_kcal },
            { "code": "PROTEIN_G", "amount_per_100g": 10 },
            { "code": "CARBS_G", "amount_per_100g": 20 },
            { "code": "FAT_G", "amount_per_100g": 5 }
        ],
        "servings": [
            { "unit": "serving", "grams_per_unit": 100 }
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
    created["id"].as_str().expect("id missing").to_string()
}

async fn insert_external_product(
    pool: &DbPool,
    source_id: &str,
    name: &str,
    brand: Option<&str>,
    barcode: Option<&str>,
    categories: &[&str],
) -> String {
    let categories: Vec<String> = categories
        .iter()
        .map(|value| (*value).to_string())
        .collect();
    let id = Uuid::new_v4();
    let now = DbTimestamp::now();
    sqlx::query(
        r#"
        INSERT INTO products (
            id, source, source_id, visibility, name, brand, barcode,
            created_at, updated_at
        )
        VALUES ($1, 'OFF', $2, 'global', $3, $4, $5, $6, $6)
        "#,
    )
    .bind(id)
    .bind(source_id)
    .bind(name)
    .bind(brand)
    .bind(barcode)
    .bind(now)
    .execute(pool)
    .await
    .expect("insert external product");

    let mut seen_categories = std::collections::BTreeSet::new();
    for category in &categories {
        if category.trim().is_empty() || !seen_categories.insert(category.clone()) {
            continue;
        }
        sqlx::query("INSERT INTO product_categories (product_id, category) VALUES ($1, $2)")
            .bind(id)
            .bind(category.as_str())
            .execute(pool)
            .await
            .expect("insert external product category");
    }
    id.to_string()
}

async fn insert_custom_product_row(
    pool: &DbPool,
    user_id: Uuid,
    name: &str,
    categories: &[&str],
) -> Uuid {
    let id = Uuid::new_v4();
    let now = DbTimestamp::now();
    sqlx::query(
        r#"
        INSERT INTO products (
            id, source, user_id, visibility, name, created_at, updated_at
        )
        VALUES ($1, 'USER', $2, 'global', $3, $4, $4)
        "#,
    )
    .bind(id)
    .bind(user_id)
    .bind(name)
    .bind(now)
    .execute(pool)
    .await
    .expect("insert custom product row");

    let mut seen_categories = std::collections::BTreeSet::new();
    for category in categories {
        if category.trim().is_empty() || !seen_categories.insert(*category) {
            continue;
        }
        sqlx::query("INSERT INTO product_categories (product_id, category) VALUES ($1, $2)")
            .bind(id)
            .bind(*category)
            .execute(pool)
            .await
            .expect("insert custom product category");
    }
    id
}

async fn user_id_for(pool: &DbPool, username: &str) -> Uuid {
    sqlx::query_scalar::<_, Uuid>(
        r#"
        SELECT p.id
        FROM user_profiles p
        JOIN identities i ON i.id = p.identity_id
        WHERE i.username = $1
        "#,
    )
    .bind(username)
    .fetch_one(pool)
    .await
    .expect("user profile id")
}

async fn create_meal(
    router: &Router,
    user: &str,
    name: &str,
    total_amount: i64,
    total_unit: &str,
    components: &[(&str, i64, &str)],
) -> String {
    let components: Vec<Value> = components
        .iter()
        .map(|(product_id, amount, unit)| {
            json!({
                "item": { "type": "product", "id": product_id },
                "quantity": { "amount": amount, "unit": unit }
            })
        })
        .collect();
    let payload = json!({
        "name": name,
        "total_quantity": { "amount": total_amount, "unit": total_unit },
        "components": components
    });
    let created: Value = post_json(router, "/api/meals", user, &payload, StatusCode::CREATED).await;
    created["id"].as_str().expect("meal id missing").to_string()
}

async fn create_meal_without_total_quantity(
    router: &Router,
    user: &str,
    name: &str,
    components: &[(&str, i64, &str)],
) -> String {
    let components: Vec<Value> = components
        .iter()
        .map(|(product_id, amount, unit)| {
            json!({
                "item": { "type": "product", "id": product_id },
                "quantity": { "amount": amount, "unit": unit }
            })
        })
        .collect();
    let payload = json!({
        "name": name,
        "components": components
    });
    let created: Value = post_json(router, "/api/meals", user, &payload, StatusCode::CREATED).await;
    created["id"].as_str().expect("meal id missing").to_string()
}

async fn log_product(
    router: &Router,
    user: &str,
    product_id: &str,
    log_date: &str,
    amount: i64,
    unit: &str,
) {
    log_item(router, user, "product", product_id, log_date, amount, unit).await;
}

async fn log_meal(
    router: &Router,
    user: &str,
    meal_id: &str,
    log_date: &str,
    amount: i64,
    unit: &str,
) {
    log_item(router, user, "meal", meal_id, log_date, amount, unit).await;
}

async fn log_item(
    router: &Router,
    user: &str,
    item_type: &str,
    id: &str,
    log_date: &str,
    amount: i64,
    unit: &str,
) {
    let payload = json!({
        "log_date": log_date,
        "meal_slot": "breakfast",
        "item": { "type": item_type, "id": id },
        "quantity": { "amount": amount, "unit": unit }
    });
    let _: Value = post_json(router, "/api/logs", user, &payload, StatusCode::CREATED).await;
}

async fn search_log_items(router: &Router, user: &str, pairs: &[(&str, &str)]) -> Value {
    let mut serializer = url::form_urlencoded::Serializer::new(String::new());
    for (key, value) in pairs {
        serializer.append_pair(key, value);
    }
    let query = serializer.finish();
    get_json(router, &format!("/api/log-items/search?{query}"), user).await
}

async fn search_log_items_raw(
    router: &Router,
    cookie: Option<&str>,
    query: &str,
) -> (StatusCode, axum::http::HeaderMap, Value) {
    let request = empty_request(
        Method::GET,
        &format!("/api/log-items/search?{query}"),
        cookie,
    );
    let (status, headers, bytes) = send(router, request).await;
    let body = if bytes.is_empty() {
        Value::Null
    } else {
        parse_json::<Value>(&bytes)
    };
    (status, headers, body)
}

/// Sorted object keys, so assertions compare sets rather than declaration order.
fn keys(value: &Value) -> Vec<&str> {
    let mut keys: Vec<&str> = value
        .as_object()
        .unwrap_or_else(|| panic!("expected an object, got {value}"))
        .keys()
        .map(String::as_str)
        .collect();
    keys.sort_unstable();
    keys
}

fn assert_string_amount(value: &Value, expected: &str) {
    assert_eq!(
        value.as_str(),
        Some(expected),
        "amount must be a JSON string, got {value}"
    );
}

fn item_keys(body: &Value) -> Vec<(String, String)> {
    body["items"]
        .as_array()
        .expect("items missing")
        .iter()
        .map(|item| {
            let kind = item["type"].as_str().expect("type missing").to_string();
            let id = item[&kind]["id"]
                .as_str()
                .expect("item id missing")
                .to_string();
            (kind, id)
        })
        .collect()
}

fn meal_items(body: &Value) -> Vec<&Value> {
    body["items"]
        .as_array()
        .expect("items missing")
        .iter()
        .filter(|item| item["type"] == "meal")
        .collect()
}

fn find_item<'a>(body: &'a Value, kind: &str, id: &str) -> &'a Value {
    body["items"]
        .as_array()
        .expect("items missing")
        .iter()
        .find(|item| item["type"] == kind && item[kind]["id"] == id)
        .unwrap_or_else(|| panic!("{kind} {id} missing from {body}"))
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn all_scope_returns_matching_meals_and_products_with_wire_shape(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product_id = create_custom_product(&router, &user, "Chicken Product", None, &[]).await;
    let meal_id = create_meal(
        &router,
        &user,
        "Chicken Meal",
        100,
        "g",
        &[(&product_id, 100, "g")],
    )
    .await;

    let body = search_log_items(&router, &user, &[("q", "chicken"), ("scope", "all")]).await;

    assert_eq!(keys(&body), vec!["items", "next_offset"]);
    assert_eq!(body.get("next_offset"), Some(&Value::Null));
    assert_eq!(body["items"].as_array().unwrap().len(), 2);

    let meal = find_item(&body, "meal", &meal_id);
    assert_eq!(keys(meal), vec!["last_used", "meal", "type"]);
    assert_eq!(meal.get("last_used"), Some(&Value::Null));
    let meal_object = &meal["meal"];
    assert_eq!(
        keys(meal_object),
        vec![
            "component_count",
            "id",
            "name",
            "nutrition_summary",
            "total_quantity"
        ]
    );
    assert_eq!(meal_object["id"], meal_id);
    assert_eq!(meal_object["name"], "Chicken Meal");
    assert_eq!(meal_object["component_count"], 1);
    assert_eq!(keys(&meal_object["total_quantity"]), vec!["amount", "unit"]);
    assert_string_amount(&meal_object["total_quantity"]["amount"], "100");
    assert_eq!(meal_object["total_quantity"]["unit"], "g");
    let summary = &meal_object["nutrition_summary"];
    assert_eq!(
        keys(summary),
        vec!["carbs_g", "energy_kcal", "fat_g", "fiber_g", "protein_g"]
    );
    assert_string_amount(&summary["energy_kcal"], "100");
    assert_string_amount(&summary["protein_g"], "10");
    assert_string_amount(&summary["carbs_g"], "20");
    assert_string_amount(&summary["fat_g"], "5");
    assert_eq!(summary.get("fiber_g"), Some(&Value::Null));

    let product = find_item(&body, "product", &product_id);
    assert_eq!(keys(product), vec!["last_used", "product", "type"]);
    assert_eq!(product.get("last_used"), Some(&Value::Null));
    let product_object = &product["product"];
    assert_eq!(
        keys(product_object),
        vec![
            "barcode",
            "brand",
            "categories",
            "created_at",
            "id",
            "name",
            "nutrition_summary",
            "source",
            "source_id",
            "updated_at"
        ]
    );
    assert_eq!(product_object["id"], product_id);
    assert_eq!(product_object["name"], "Chicken Product");
    assert_eq!(product_object["source"], "USER");
    assert_eq!(product_object.get("source_id"), Some(&Value::Null));
    assert_eq!(product_object.get("barcode"), Some(&Value::Null));
    assert_eq!(product_object.get("brand"), Some(&Value::Null));
    assert_eq!(product_object["categories"], json!([]));
    assert!(product_object["created_at"].is_string());
    assert!(product_object["updated_at"].is_string());
    assert_eq!(keys(&product_object["nutrition_summary"]), vec!["per_100g"]);
    let per_100g = &product_object["nutrition_summary"]["per_100g"];
    assert_eq!(
        keys(per_100g),
        vec!["carbs_g", "energy_kcal", "fat_g", "fiber_g", "protein_g"]
    );
    assert_string_amount(&per_100g["energy_kcal"], "100");
    assert_string_amount(&per_100g["protein_g"], "10");
    assert_string_amount(&per_100g["carbs_g"], "20");
    assert_string_amount(&per_100g["fat_g"], "5");
    assert_eq!(per_100g.get("fiber_g"), Some(&Value::Null));
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn meal_without_total_quantity_serializes_the_key_as_null(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let component = create_custom_product(&router, &user, "Component", None, &[]).await;
    let meal_id = create_meal_without_total_quantity(
        &router,
        &user,
        "No Total Meal",
        &[(&component, 100, "g")],
    )
    .await;

    let body = search_log_items(&router, &user, &[("q", "no total"), ("scope", "my_meals")]).await;

    let meal = &find_item(&body, "meal", &meal_id)["meal"];
    let meal_object = meal
        .as_object()
        .unwrap_or_else(|| panic!("meal must be an object, got {meal}"));
    assert!(
        meal_object.contains_key("total_quantity"),
        "total_quantity key must be present even when null, got {meal}"
    );
    assert_eq!(meal.get("total_quantity"), Some(&Value::Null));
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn all_scope_equal_tier_meal_sorts_before_product(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let component = create_custom_product(&router, &user, "Component", None, &[]).await;
    let product_id = create_custom_product(&router, &user, "Chicken", None, &[]).await;
    let meal_id = create_meal(
        &router,
        &user,
        "Chicken",
        100,
        "g",
        &[(&component, 100, "g")],
    )
    .await;

    let body = search_log_items(&router, &user, &[("q", "chicken"), ("scope", "all")]).await;

    assert_eq!(
        item_keys(&body),
        vec![
            ("meal".to_string(), meal_id),
            ("product".to_string(), product_id)
        ]
    );
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn all_scope_name_prefix_product_sorts_above_equal_similarity_meal(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let component = create_custom_product(&router, &user, "Component", None, &[]).await;
    // Both names score the same trigram similarity for "alpha" (5 of 6 query
    // trigrams): the product matches as a prefix only because "alphabet"
    // continues past the query, and the meal matches only as a substring
    // because the query sits mid-name. With equal similarity, kind would put
    // the meal first, so only the tier comparison can order the product first.
    let product_id = create_custom_product(&router, &user, "Alphabet Soup", None, &[]).await;
    let meal_id = create_meal(
        &router,
        &user,
        "Beta Alpha Bowl",
        100,
        "g",
        &[(&component, 100, "g")],
    )
    .await;

    let body = search_log_items(&router, &user, &[("q", "alpha"), ("scope", "all")]).await;

    assert_eq!(
        item_keys(&body),
        vec![
            ("product".to_string(), product_id),
            ("meal".to_string(), meal_id)
        ]
    );
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn history_scope_orders_both_kinds_by_recency_and_hydrates_last_used(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let component = create_custom_product(&router, &user, "Component", None, &[]).await;
    let product_id = create_custom_product(&router, &user, "Chicken Product", None, &[]).await;
    let meal_id = create_meal(
        &router,
        &user,
        "Chicken Meal",
        100,
        "g",
        &[(&component, 100, "g")],
    )
    .await;
    log_product(&router, &user, &product_id, "2026-06-01", 100, "g").await;
    log_meal(&router, &user, &meal_id, "2026-06-02", 150, "g").await;

    let body = search_log_items(&router, &user, &[("q", "chicken"), ("scope", "history")]).await;

    assert_eq!(
        item_keys(&body),
        vec![
            ("meal".to_string(), meal_id.clone()),
            ("product".to_string(), product_id.clone())
        ]
    );
    let meal_last_used = &find_item(&body, "meal", &meal_id)["last_used"];
    assert_eq!(keys(meal_last_used), vec!["log_date", "quantity"]);
    assert_eq!(keys(&meal_last_used["quantity"]), vec!["amount", "unit"]);
    assert_eq!(
        *meal_last_used,
        json!({ "log_date": "2026-06-02", "quantity": { "amount": "150", "unit": "g" } })
    );
    let product_last_used = &find_item(&body, "product", &product_id)["last_used"];
    assert_eq!(keys(product_last_used), vec!["log_date", "quantity"]);
    assert_eq!(keys(&product_last_used["quantity"]), vec!["amount", "unit"]);
    assert_eq!(
        *product_last_used,
        json!({ "log_date": "2026-06-01", "quantity": { "amount": "100", "unit": "g" } })
    );
    assert_string_amount(&product_last_used["quantity"]["amount"], "100");
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn last_used_is_present_only_in_history_scope(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let component = create_custom_product(&router, &user, "Component", None, &[]).await;
    let product_id = create_custom_product(&router, &user, "Chicken Product", None, &[]).await;
    let meal_id = create_meal(
        &router,
        &user,
        "Chicken Meal",
        100,
        "g",
        &[(&component, 100, "g")],
    )
    .await;
    log_product(&router, &user, &product_id, "2026-06-01", 100, "g").await;
    log_meal(&router, &user, &meal_id, "2026-06-02", 150, "g").await;

    for scope in ["all", "my_foods", "my_meals"] {
        let body = search_log_items(&router, &user, &[("q", "chicken"), ("scope", scope)]).await;
        for item in body["items"].as_array().unwrap() {
            assert!(
                item.get("last_used") == Some(&Value::Null),
                "{scope} item must carry last_used: null, got {item}"
            );
        }
    }

    let body = search_log_items(&router, &user, &[("q", "chicken"), ("scope", "history")]).await;
    assert!(find_item(&body, "meal", &meal_id)["last_used"].is_object());
    assert!(find_item(&body, "product", &product_id)["last_used"].is_object());

    let my_meals =
        search_log_items(&router, &user, &[("q", "chicken"), ("scope", "my_meals")]).await;
    assert_eq!(my_meals["items"].as_array().unwrap().len(), 1);
    assert_eq!(my_meals["items"][0]["meal"]["id"], meal_id);
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn all_scope_category_filter_with_empty_text_returns_products_and_no_meals(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let yogurt = create_custom_product(&router, &user, "Yogurt", None, &["dairy"]).await;
    create_meal(
        &router,
        &user,
        "Yogurt Bowl",
        100,
        "g",
        &[(&yogurt, 100, "g")],
    )
    .await;

    let body = search_log_items(&router, &user, &[("q", "category:dairy"), ("scope", "all")]).await;

    let keys = item_keys(&body);
    assert!(
        keys.iter()
            .any(|(kind, id)| kind == "product" && id == &yogurt)
    );
    assert!(keys.iter().all(|(kind, _)| kind != "meal"));
    assert!(body["next_offset"].is_null());
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn all_scope_exclude_category_filter_keeps_meals(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let fruit = create_custom_product(&router, &user, "Fruit Apple", None, &["fruit"]).await;
    let oats = create_custom_product(&router, &user, "Plain Oats", None, &["grains"]).await;
    let component = create_custom_product(&router, &user, "Component", None, &[]).await;
    let meal_id = create_meal(
        &router,
        &user,
        "Breakfast Bowl",
        100,
        "g",
        &[(&component, 100, "g")],
    )
    .await;

    let body = search_log_items(
        &router,
        &user,
        &[("q", "-category:fruit"), ("scope", "all")],
    )
    .await;

    let keys = item_keys(&body);
    assert!(
        keys.iter()
            .any(|(kind, id)| kind == "meal" && id == &meal_id)
    );
    assert!(
        keys.iter()
            .any(|(kind, id)| kind == "product" && id == &oats)
    );
    assert!(
        !keys
            .iter()
            .any(|(kind, id)| kind == "product" && id == &fruit)
    );
    for item in body["items"].as_array().unwrap() {
        assert!(item["last_used"].is_null());
    }
    assert!(body.get("next_offset").is_some());
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn my_meals_scope_with_include_category_filter_returns_empty_page(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let component = create_custom_product(&router, &user, "Component", None, &["dairy"]).await;
    create_meal(
        &router,
        &user,
        "Dairy Meal",
        100,
        "g",
        &[(&component, 100, "g")],
    )
    .await;

    let body = search_log_items(
        &router,
        &user,
        &[("q", "category:dairy"), ("scope", "my_meals")],
    )
    .await;

    assert_eq!(body, json!({ "items": [], "next_offset": null }));
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn empty_query_without_filters_returns_empty_page_in_all_and_history(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let component = create_custom_product(&router, &user, "Component", None, &[]).await;
    let product_id = create_custom_product(&router, &user, "Existing Product", None, &[]).await;
    let meal_id = create_meal(
        &router,
        &user,
        "Existing Meal",
        100,
        "g",
        &[(&component, 100, "g")],
    )
    .await;
    log_product(&router, &user, &product_id, "2026-06-01", 100, "g").await;
    log_meal(&router, &user, &meal_id, "2026-06-02", 100, "g").await;

    for scope in ["all", "history"] {
        let body = search_log_items(&router, &user, &[("q", ""), ("scope", scope)]).await;
        assert_eq!(body["items"], json!([]));
        assert_eq!(body.get("next_offset"), Some(&Value::Null));
    }
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn my_foods_scope_text_searches_custom_products_only(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let custom = create_custom_product(&router, &user, "Apple Custom", None, &[]).await;
    let external =
        insert_external_product(&pool, "apple-external", "Apple External", None, None, &[]).await;

    let body = search_log_items(&router, &user, &[("q", "apple"), ("scope", "my_foods")]).await;

    assert_eq!(item_keys(&body), vec![("product".to_string(), custom)]);
    assert!(!item_keys(&body).iter().any(|(_, id)| id == &external));
    let product = &body["items"][0]["product"];
    assert_eq!(product["source"], "USER");
    assert_eq!(
        product["nutrition_summary"]["per_100g"]["energy_kcal"],
        "100"
    );
    assert!(body["items"][0]["last_used"].is_null());
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn my_meals_scope_text_searches_meals_only(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let component = create_custom_product(&router, &user, "Porridge Product", None, &[]).await;
    let meal_id = create_meal(
        &router,
        &user,
        "Porridge Bowl",
        100,
        "g",
        &[(&component, 100, "g")],
    )
    .await;

    let body = search_log_items(&router, &user, &[("q", "porridge"), ("scope", "my_meals")]).await;

    assert_eq!(item_keys(&body), vec![("meal".to_string(), meal_id)]);
    let meal = &body["items"][0]["meal"];
    assert_eq!(meal["name"], "Porridge Bowl");
    assert_eq!(meal["component_count"], 1);
    assert!(body["items"][0]["last_used"].is_null());
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn my_foods_browse_orders_custom_foods_a_to_z_and_excludes_barcoded_external(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    create_custom_product(&router, &user, "Zucchini Bar", None, &[]).await;
    create_custom_product(&router, &user, "Apple Crumble", None, &[]).await;
    insert_external_product(
        &pool,
        "barcoded-external",
        "A Barcoded",
        None,
        Some("000001"),
        &[],
    )
    .await;

    let body = search_log_items(
        &router,
        &user,
        &[("q", ""), ("scope", "my_foods"), ("limit", "25")],
    )
    .await;

    let names: Vec<&str> = body["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|item| item["product"]["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, vec!["Apple Crumble", "Zucchini Bar"]);
    assert!(body["next_offset"].is_null());
}

fn product_names(body: &Value) -> Vec<String> {
    body["items"]
        .as_array()
        .expect("items missing")
        .iter()
        .map(|item| item["product"]["name"].as_str().unwrap().to_string())
        .collect()
}

fn bulk_names(start: usize, end: usize) -> Vec<String> {
    (start..end)
        .map(|index| format!("Bulk food {index:03}"))
        .collect()
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn my_foods_browse_pages_with_next_offset_and_200_ceiling(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, _user) = bootstrap_and_user(&router).await;
    let user_id = user_id_for(&pool, "tester").await;
    for index in 0..205 {
        insert_custom_product_row(&pool, user_id, &format!("Bulk food {index:03}"), &[]).await;
    }

    let body = search_log_items(
        &router,
        &_user,
        &[
            ("q", ""),
            ("scope", "my_foods"),
            ("limit", "50"),
            ("offset", "0"),
        ],
    )
    .await;
    assert_eq!(product_names(&body), bulk_names(0, 50));
    assert_eq!(body["next_offset"], 50);

    let body = search_log_items(
        &router,
        &_user,
        &[
            ("q", ""),
            ("scope", "my_foods"),
            ("limit", "50"),
            ("offset", "50"),
        ],
    )
    .await;
    assert_eq!(product_names(&body), bulk_names(50, 100));
    assert_eq!(body["next_offset"], 100);

    let body = search_log_items(
        &router,
        &_user,
        &[
            ("q", ""),
            ("scope", "my_foods"),
            ("limit", "50"),
            ("offset", "150"),
        ],
    )
    .await;
    assert_eq!(product_names(&body), bulk_names(150, 200));
    assert!(body["next_offset"].is_null());

    let body = search_log_items(
        &router,
        &_user,
        &[
            ("q", ""),
            ("scope", "my_foods"),
            ("limit", "25"),
            ("offset", "190"),
        ],
    )
    .await;
    assert_eq!(product_names(&body), bulk_names(190, 200));
    assert!(body["next_offset"].is_null());

    let body = search_log_items(
        &router,
        &_user,
        &[
            ("q", ""),
            ("scope", "my_foods"),
            ("limit", "25"),
            ("offset", "200"),
        ],
    )
    .await;
    assert!(body["items"].as_array().unwrap().is_empty());
    assert!(body["next_offset"].is_null());

    let body = search_log_items(
        &router,
        &_user,
        &[
            ("q", ""),
            ("scope", "my_foods"),
            ("limit", "25"),
            ("offset", "175"),
        ],
    )
    .await;
    assert_eq!(product_names(&body), bulk_names(175, 200));
    assert!(body["next_offset"].is_null());
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn my_meals_browse_pages_with_next_offset(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let component = create_custom_product(&router, &user, "Component", None, &[]).await;
    for name in ["Alpha Meal", "Beta Meal", "Gamma Meal"] {
        create_meal(&router, &user, name, 100, "g", &[(&component, 100, "g")]).await;
    }

    let body = search_log_items(
        &router,
        &user,
        &[
            ("q", ""),
            ("scope", "my_meals"),
            ("limit", "2"),
            ("offset", "0"),
        ],
    )
    .await;
    let names: Vec<&str> = body["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|item| item["meal"]["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, vec!["Alpha Meal", "Beta Meal"]);
    assert_eq!(body["next_offset"], 2);

    let body = search_log_items(
        &router,
        &user,
        &[
            ("q", ""),
            ("scope", "my_meals"),
            ("limit", "2"),
            ("offset", "2"),
        ],
    )
    .await;
    let names: Vec<&str> = body["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|item| item["meal"]["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, vec!["Gamma Meal"]);
    assert!(body["next_offset"].is_null());
    assert!(body["items"][0]["last_used"].is_null());
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn degraded_meal_has_null_nutrition_summary_and_neighbours_stay_hydrated(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let a = create_custom_product_with_kcal(&router, &user, "Product A", None, &[], 100).await;
    let b = create_custom_product_with_kcal(&router, &user, "Product B", None, &[], 200).await;
    let c = create_custom_product_with_kcal(&router, &user, "Product C", None, &[], 300).await;
    let alpha = create_meal(
        &router,
        &user,
        "Porridge Alpha",
        100,
        "g",
        &[(&a, 100, "g")],
    )
    .await;
    let beta = create_meal(&router, &user, "Porridge Beta", 100, "g", &[(&c, 100, "g")]).await;
    let gamma = create_meal(
        &router,
        &user,
        "Porridge Gamma",
        100,
        "g",
        &[(&b, 100, "g")],
    )
    .await;
    delete_no_content(&router, &format!("/api/foods/custom/{c}"), &user).await;

    let body = search_log_items(&router, &user, &[("q", "porridge"), ("scope", "all")]).await;

    assert_eq!(meal_items(&body).len(), 3);
    let beta_item = find_item(&body, "meal", &beta);
    let beta_meal = beta_item["meal"].as_object().unwrap();
    assert!(
        beta_meal.contains_key("nutrition_summary"),
        "nutrition_summary key must be present even when null, got {beta_meal:?}"
    );
    assert!(beta_item["meal"]["nutrition_summary"].is_null());
    assert_eq!(beta_item["meal"]["component_count"], 1);
    assert_eq!(
        find_item(&body, "meal", &alpha)["meal"]["nutrition_summary"]["energy_kcal"],
        "100"
    );
    assert_eq!(
        find_item(&body, "meal", &gamma)["meal"]["nutrition_summary"]["energy_kcal"],
        "200"
    );
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn limit_is_clamped_between_one_and_fifty(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let user_id = user_id_for(&pool, "tester").await;
    for index in 0..55 {
        insert_custom_product_row(&pool, user_id, &format!("Bulk food {index:03}"), &[]).await;
    }

    let body = search_log_items(
        &router,
        &user,
        &[
            ("q", ""),
            ("scope", "my_foods"),
            ("limit", "0"),
            ("offset", "0"),
        ],
    )
    .await;
    assert_eq!(product_names(&body), bulk_names(0, 1));
    assert_eq!(body["next_offset"], 1);

    let body = search_log_items(
        &router,
        &user,
        &[
            ("q", ""),
            ("scope", "my_foods"),
            ("limit", "500"),
            ("offset", "0"),
        ],
    )
    .await;
    assert_eq!(product_names(&body).len(), 50);
    assert_eq!(body["next_offset"], 50);

    let body = search_log_items(
        &router,
        &user,
        &[
            ("q", ""),
            ("scope", "my_foods"),
            ("limit", "-5"),
            ("offset", "0"),
        ],
    )
    .await;
    assert_eq!(product_names(&body), bulk_names(0, 1));
    assert_eq!(body["next_offset"], 1);

    let body = search_log_items(&router, &user, &[("q", ""), ("scope", "my_foods")]).await;
    assert_eq!(product_names(&body).len(), 25);
    assert_eq!(body["next_offset"], 25);
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn invalid_scope_limit_or_offset_returns_validation_json_400(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    for query in [
        "scope=bogus",
        "scope=barcode",
        "limit=abc",
        "limit=1.5",
        "offset=-1",
        "offset=abc",
        "offset=1.5",
    ] {
        let (status, headers, body) = search_log_items_raw(&router, Some(&user), query).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "query {query} body {body}");
        assert_eq!(
            headers
                .get(axum::http::header::CONTENT_TYPE)
                .and_then(|value| value.to_str().ok()),
            Some("application/json"),
            "query {query}"
        );
        assert_eq!(keys(&body), vec!["error"], "query {query}");
        assert_eq!(
            keys(&body["error"]),
            vec!["code", "message"],
            "query {query}"
        );
        assert_eq!(body["error"]["code"], "validation", "query {query}");
        assert!(
            !body["error"]["message"].as_str().unwrap().is_empty(),
            "query {query}"
        );
    }
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn missing_q_is_accepted(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = create_custom_product(&router, &user, "No Query Product", None, &[]).await;

    let (status, _, body) = search_log_items_raw(&router, Some(&user), "scope=all").await;
    assert_eq!(status, StatusCode::OK);
    assert!(body["items"].is_array());
    assert_eq!(body.get("next_offset"), Some(&Value::Null));

    let (status, _, body) = search_log_items_raw(&router, Some(&user), "scope=my_foods").await;
    assert_eq!(status, StatusCode::OK);
    assert!(
        item_keys(&body)
            .iter()
            .any(|(kind, id)| kind == "product" && id == &product)
    );
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn unauthenticated_search_returns_401(pool: DbPool) {
    let router = app(pool).await;

    let (status, _, body) = search_log_items_raw(&router, None, "q=test&scope=all").await;

    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert_eq!(body["error"]["code"], "unauthorized");
    assert!(body["error"]["message"].is_string());
    assert_eq!(
        body["error"]
            .as_object()
            .unwrap()
            .keys()
            .collect::<Vec<_>>(),
        vec!["code", "message"]
    );
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn response_always_serializes_last_used_and_next_offset_as_null_when_absent(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let component = create_custom_product(&router, &user, "Component", None, &[]).await;
    create_custom_product(&router, &user, "Chicken Product", None, &[]).await;
    create_meal(
        &router,
        &user,
        "Chicken Meal",
        100,
        "g",
        &[(&component, 100, "g")],
    )
    .await;

    let empty = search_log_items(&router, &user, &[("q", ""), ("scope", "all")]).await;
    assert_eq!(empty.get("next_offset"), Some(&Value::Null));

    let body = search_log_items(&router, &user, &[("q", "chicken"), ("scope", "all")]).await;
    assert!(!body["items"].as_array().unwrap().is_empty());
    assert_eq!(body.get("next_offset"), Some(&Value::Null));
    for item in body["items"].as_array().unwrap() {
        assert_eq!(item.get("last_used"), Some(&Value::Null));
    }
}
