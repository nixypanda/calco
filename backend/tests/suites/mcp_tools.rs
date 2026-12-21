use axum::http::StatusCode;
use calco_backend::db::DbPool;
use serde_json::{Value, json};

use crate::common::mcp::*;
use crate::common::*;

/// Normalizes a document built in memory so it compares with the same
/// document read back from the database.
fn canonical(value: &Value) -> Value {
    fn sort_by_code(value: &mut Value) {
        match value {
            Value::Array(values) => {
                values.iter_mut().for_each(sort_by_code);
                if values.iter().all(|value| value["code"].is_string()) {
                    values.sort_by_key(|value| value["code"].as_str().unwrap().to_owned());
                }
            }
            Value::Object(object) => object.values_mut().for_each(sort_by_code),
            _ => {}
        }
    }

    let mut value = value.clone();
    normalize_timestamps(&mut value);
    normalize_amount_values(&mut value);
    sort_by_code(&mut value);
    value
}

fn id_of(value: &Value) -> String {
    value["id"]
        .as_str()
        .unwrap_or_else(|| panic!("missing id: {value}"))
        .to_owned()
}

fn custom_food_args(name: &str, energy: i64) -> Value {
    json!({
        "name": name,
        "brand": "MCP Brand",
        "categories": [
            "  Snacks ",
            "dairy",
            "DAIRY",
            "beta",
            "whole-grain",
            "whole milks"
        ],
        "default_quantity": 1,
        "default_unit": "serving",
        "nutrients": [
            {"code": "ENERGY_KCAL", "amount_per_100g": energy},
            {"code": "PROTEIN_G", "amount_per_100g": 10},
            {"code": "CARBS_G", "amount_per_100g": 20},
            {"code": "FAT_G", "amount_per_100g": 5}
        ],
        "servings": [{"unit": "serving", "grams_per_unit": 80}]
    })
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn read_tools_match_rest_for_the_key_owner(pool: DbPool) {
    let router = app(pool).await;
    let (admin, user_a) = bootstrap_and_user(&router).await;
    let user_b = create_user_session(&router, &admin, "mcp-user-b", "testpassword").await;
    let product = seed_product(&router, &user_a, "MCPParity Food", 321).await;
    let log_id = seed_log(&router, &user_a, &product, "2026-09-10", 100).await;
    let key_a = create_mcp_api_key(&router, &user_a, "MCP read A", Some("read")).await;
    let key_b = create_mcp_api_key(&router, &user_b, "MCP read B", Some("read")).await;

    let cases = [
        (
            "search_foods",
            json!({"query": "MCPParity"}),
            "/api/foods/search?q=MCPParity".to_owned(),
        ),
        (
            "search_foods",
            json!({"query": "MCPParity", "scope": "history"}),
            "/api/foods/search?q=MCPParity&scope=history".to_owned(),
        ),
        (
            "get_food",
            json!({"food_id": product}),
            format!("/api/foods/{product}"),
        ),
        (
            "list_custom_foods",
            json!({}),
            "/api/foods/custom".to_owned(),
        ),
        (
            "get_daily_summary",
            json!({"from_date": "2026-09-10", "to_date": "2026-09-10"}),
            "/api/logs/summary?from_date=2026-09-10&to_date=2026-09-10".to_owned(),
        ),
        (
            "list_logs",
            json!({"log_date": "2026-09-10"}),
            "/api/logs?log_date=2026-09-10".to_owned(),
        ),
        (
            "get_log",
            json!({"log_id": log_id}),
            format!("/api/logs/{log_id}"),
        ),
    ];
    for (id, (tool, arguments, uri)) in (1..).zip(cases) {
        let mcp = tool_call_ok(&router, &key_a.token, id, tool, arguments).await;
        let rest: Value = get_json(&router, &uri, &user_a).await;
        assert_eq!(mcp, rest, "{tool} must match GET {uri}");
        assert_ne!(
            mcp.to_string(),
            r#"{"items":[]}"#,
            "{tool} parity is vacuous"
        );
    }

    let history = tool_call_ok(
        &router,
        &key_b.token,
        10,
        "search_foods",
        json!({"query": "MCPParity", "scope": "history"}),
    )
    .await;
    assert_eq!(history["items"], json!([]));

    let listed = tool_call_ok(
        &router,
        &key_b.token,
        11,
        "list_logs",
        json!({"log_date": "2026-09-10"}),
    )
    .await;
    assert_eq!(listed["items"], json!([]));
    tool_call_err_exact(
        &router,
        &key_b.token,
        12,
        "get_log",
        json!({"log_id": log_id}),
        "resource not found",
    )
    .await;
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn food_log_tools_roundtrip_through_rest(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (admin, user) = bootstrap_and_user(&router).await;
    let other = create_user_session(&router, &admin, "mcp-other", "testpassword").await;
    let profile = profile_id(&router, &user).await;
    let product = seed_product(&router, &user, "MCP Log Food", 100).await;
    let key = create_mcp_api_key(&router, &user, "MCP write", Some("read_write")).await;
    let other_key = create_mcp_api_key(&router, &other, "MCP other", Some("read_write")).await;
    let date = "2026-11-01";

    let create_args = json!({
        "log_date": date,
        "meal_slot": "lunch",
        "device_timezone": "Asia/Kolkata",
        "item": {"type": "product", "id": product},
        "quantity": {"amount": 150, "unit": "g"},
        "notes": "note",
        "idempotency_key": "mcp-key-1"
    });
    let created = tool_call_ok(&router, &key.token, 1, "create_log", create_args.clone()).await;
    let log_id = id_of(&created);
    let rest: Value = get_json(&router, &format!("/api/logs/{log_id}"), &user).await;
    assert_eq!(canonical(&created), canonical(&rest));
    assert_eq!(nutrient_amount(&created["nutrients"], "ENERGY_KCAL"), "150");

    let replayed = tool_call_ok(&router, &key.token, 2, "create_log", create_args.clone()).await;
    assert_eq!(id_of(&replayed), log_id);
    let mut conflicting = create_args;
    conflicting["quantity"]["amount"] = json!(200);
    tool_call_err_exact(
        &router,
        &key.token,
        3,
        "create_log",
        conflicting,
        "idempotency_key was already used with a different request",
    )
    .await;

    let updated = tool_call_ok(
        &router,
        &key.token,
        4,
        "update_log",
        json!({
            "log_id": log_id,
            "log_date": "2026-11-02",
            "meal_slot": null,
            "notes": "changed",
            "quantity": {"amount": 200, "unit": "g"}
        }),
    )
    .await;
    assert_eq!(updated["log_date"], "2026-11-02");
    assert_eq!(updated["meal_slot"], Value::Null);
    assert_eq!(updated["notes"], "changed");
    assert_eq!(updated["device_timezone"], "Asia/Kolkata");
    assert_eq!(nutrient_amount(&updated["nutrients"], "ENERGY_KCAL"), "200");
    let rest: Value = get_json(&router, &format!("/api/logs/{log_id}"), &user).await;
    assert_eq!(canonical(&updated), canonical(&rest));

    let ad_hoc = tool_call_ok(
        &router,
        &key.token,
        5,
        "create_ad_hoc_log",
        json!({
            "log_date": date,
            "meal_slot": "dinner",
            "name": "Paneer wrap",
            "quantity": {"amount": 1, "unit": "serving"},
            "nutrients": [
                {"code": "ENERGY_KCAL", "amount": 520, "unit": "kcal"},
                {"code": "PROTEIN_G", "amount": 24, "unit": "g"},
                {"code": "CARBS_G", "amount": 48, "unit": "g"},
                {"code": "FAT_G", "amount": 25, "unit": "g"}
            ]
        }),
    )
    .await;
    let rest: Value = get_json(&router, &format!("/api/logs/{}", id_of(&ad_hoc)), &user).await;
    assert_eq!(canonical(&ad_hoc), canonical(&rest));

    let meal = seed_meal(&router, &user, "MCP Meal", &product, 200).await;
    let meal_log = tool_call_ok(
        &router,
        &key.token,
        13,
        "create_log",
        json!({
            "log_date": date,
            "item": {"type": "meal", "id": meal},
            "quantity": {"amount": 100, "unit": "g"}
        }),
    )
    .await;
    assert_eq!(meal_log["item"]["type"], "meal");
    assert_eq!(meal_log["item"]["id"], meal.as_str());
    let rest: Value = get_json(&router, &format!("/api/logs/{}", id_of(&meal_log)), &user).await;
    assert_eq!(canonical(&meal_log), canonical(&rest));

    let batch_item = json!({
        "log_date": date,
        "item": {"type": "product", "id": product},
        "quantity": {"amount": 50, "unit": "g"}
    });
    let batch = tool_call_ok(
        &router,
        &key.token,
        6,
        "create_logs_batch",
        json!({"items": [batch_item, batch_item]}),
    )
    .await;
    assert_eq!(batch["items"].as_array().unwrap().len(), 2);
    assert_eq!(count_logs_for_user(&pool, &profile).await, 5);

    let unknown_item = json!({
        "log_date": date,
        "item": {"type": "product", "id": uuid::Uuid::new_v4()},
        "quantity": {"amount": 50, "unit": "g"}
    });
    tool_call_err_exact(
        &router,
        &key.token,
        7,
        "create_logs_batch",
        json!({"items": [batch_item, unknown_item]}),
        "resource not found",
    )
    .await;
    tool_call_err_exact(
        &router,
        &key.token,
        14,
        "create_logs_batch",
        json!({"items": []}),
        "batch must contain at least one log",
    )
    .await;
    assert_eq!(
        count_logs_for_user(&pool, &profile).await,
        5,
        "a failed batch must not write any of its items"
    );

    let listed = tool_call_ok(
        &router,
        &key.token,
        8,
        "list_logs",
        json!({"log_date": date}),
    )
    .await;
    let rest: Value = get_json(&router, &format!("/api/logs?log_date={date}"), &user).await;
    assert_eq!(listed, rest);

    for (id, tool, arguments) in [
        (
            9,
            "update_log",
            json!({"log_id": log_id, "notes": "stolen"}),
        ),
        (10, "delete_log", json!({"log_id": log_id})),
    ] {
        tool_call_err_exact(
            &router,
            &other_key.token,
            id,
            tool,
            arguments,
            "resource not found",
        )
        .await;
    }

    let deleted = tool_call_ok(
        &router,
        &key.token,
        11,
        "delete_log",
        json!({"log_id": log_id}),
    )
    .await;
    assert_eq!(deleted, json!({"deleted": true}));
    tool_call_err_exact(
        &router,
        &key.token,
        12,
        "get_log",
        json!({"log_id": log_id}),
        "resource not found",
    )
    .await;
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn history_tools_match_rest(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "MCP History Food", 100).await;
    seed_log(&router, &user, &product, "2026-06-01", 150).await;
    seed_log(&router, &user, &product, "2026-06-02", 100).await;
    let key = create_mcp_api_key(&router, &user, "MCP history", Some("read")).await;

    let recent = tool_call_ok(
        &router,
        &key.token,
        1,
        "list_recent_items",
        json!({"from_date": "2026-06-01", "to_date": "2026-06-02", "meal_slot": "breakfast"}),
    )
    .await;
    let rest: Value = get_json(
        &router,
        "/api/logs/recent-items?from_date=2026-06-01&to_date=2026-06-02&meal_slot=breakfast",
        &user,
    )
    .await;
    assert_eq!(recent, rest);
    assert_eq!(recent["items"][0]["item"]["id"], product);

    let latest = tool_call_ok(
        &router,
        &key.token,
        2,
        "get_latest_slots",
        json!({"before": "2026-06-03"}),
    )
    .await;
    let rest: Value = get_json(&router, "/api/logs/latest-slots?before=2026-06-03", &user).await;
    assert_eq!(latest, rest);
    assert_eq!(latest["slots"][0]["source_date"], "2026-06-02");

    let last_used_args = json!({
        "from_date": "2026-06-01",
        "to_date": "2026-06-02",
        "items": [{"type": "product", "id": product}]
    });
    let last_used = tool_call_ok(
        &router,
        &key.token,
        3,
        "get_last_used_items",
        last_used_args.clone(),
    )
    .await;
    let rest: Value = post_json(
        &router,
        "/api/logs/last-used",
        &user,
        &last_used_args,
        StatusCode::OK,
    )
    .await;
    assert_eq!(last_used, rest);
    assert_eq!(last_used["items"][0]["quantity"]["amount"], "100");

    let none = tool_call_ok(
        &router,
        &key.token,
        4,
        "get_last_used_items",
        json!({"from_date": "2026-06-01", "to_date": "2026-06-02", "items": []}),
    )
    .await;
    assert_eq!(none["items"], json!([]));
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn get_latest_slots_defaults_lookback_to_30_days_at_the_boundary(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "MCP Lookback Food", 100).await;

    // Exactly 30 days before `before` is inside the default window; 31 days is not.
    for (log_date, meal_slot) in [("2026-05-23", "breakfast"), ("2026-05-22", "lunch")] {
        let _: Value = post_json(
            &router,
            "/api/logs",
            &user,
            &json!({
                "log_date": log_date,
                "meal_slot": meal_slot,
                "item": {"type": "product", "id": product},
                "quantity": {"amount": 50, "unit": "g"}
            }),
            StatusCode::CREATED,
        )
        .await;
    }
    let key = create_mcp_api_key(&router, &user, "MCP lookback", Some("read")).await;

    let latest = tool_call_ok(
        &router,
        &key.token,
        1,
        "get_latest_slots",
        json!({"before": "2026-06-22"}),
    )
    .await;
    let rest: Value = get_json(&router, "/api/logs/latest-slots?before=2026-06-22", &user).await;
    assert_eq!(latest, rest);
    let slots = latest["slots"].as_array().unwrap();
    assert_eq!(slots.len(), 1);
    assert_eq!(slots[0]["meal_slot"], "breakfast");
    assert_eq!(slots[0]["source_date"], "2026-05-23");
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn custom_food_tools_roundtrip_and_are_creator_only(pool: DbPool) {
    let router = app(pool).await;
    let (admin, user) = bootstrap_and_user(&router).await;
    let other = create_user_session(&router, &admin, "mcp-other", "testpassword").await;
    let key = create_mcp_api_key(&router, &user, "MCP foods", Some("read_write")).await;
    let other_key = create_mcp_api_key(&router, &other, "MCP other", Some("read_write")).await;

    let created = tool_call_ok(
        &router,
        &key.token,
        1,
        "create_custom_food",
        custom_food_args("Overnight oats", 350),
    )
    .await;
    let food_id = id_of(&created);
    assert_eq!(
        created["categories"],
        json!(["beta", "dairy", "snacks", "whole milks", "whole-grain"])
    );
    let rest: Value = get_json(&router, &format!("/api/foods/{food_id}"), &user).await;
    assert_eq!(rest["categories"], created["categories"]);
    // Product inserts take their timestamps from the database clock, so only
    // the update response is expected to echo the stored timestamps.
    let without_timestamps = |value: &Value| {
        let mut value = canonical(value);
        let object = value.as_object_mut().unwrap();
        object.remove("created_at");
        object.remove("updated_at");
        value
    };
    assert_eq!(without_timestamps(&created), without_timestamps(&rest));
    assert!(
        created["allowed_units"]
            .as_array()
            .is_some_and(|units| units.iter().any(|unit| unit["code"] == "serving")),
        "{created}"
    );

    let listed = tool_call_ok(&router, &other_key.token, 2, "list_custom_foods", json!({})).await;
    assert_eq!(listed["items"][0]["id"], food_id.as_str());

    let mut update = custom_food_args("Overnight oats", 400);
    update["food_id"] = json!(food_id);
    tool_call_err_exact(
        &router,
        &other_key.token,
        3,
        "update_custom_food",
        update.clone(),
        "food not found",
    )
    .await;
    tool_call_err_exact(
        &router,
        &other_key.token,
        4,
        "delete_custom_food",
        json!({"food_id": food_id}),
        "food not found",
    )
    .await;

    let updated = tool_call_ok(&router, &key.token, 5, "update_custom_food", update).await;
    assert_eq!(
        updated["nutrition_summary"]["per_100g"]["energy_kcal"],
        "400"
    );
    let rest: Value = get_json(&router, &format!("/api/foods/{food_id}"), &user).await;
    assert_eq!(canonical(&updated), canonical(&rest));

    tool_call_err_exact(
        &router,
        &key.token,
        6,
        "create_custom_food",
        json!({"name": "Half portion", "default_quantity": 1, "nutrients": [], "servings": []}),
        "default quantity and default unit must be provided together",
    )
    .await;

    let deleted = tool_call_ok(
        &router,
        &key.token,
        7,
        "delete_custom_food",
        json!({"food_id": food_id}),
    )
    .await;
    assert_eq!(deleted, json!({"deleted": true}));
    tool_call_err_exact(
        &router,
        &key.token,
        8,
        "get_food",
        json!({"food_id": food_id}),
        "food not found",
    )
    .await;
}
