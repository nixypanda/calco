//! MCP food-log tools: `get_log`, `update_log`, `create_ad_hoc_log`,
//! `create_logs_batch`, `list_recent_items`, `get_latest_slots`, and
//! `get_last_used_items`.

use axum::Router;
use axum::http::StatusCode;
use chrono::{DateTime, Utc};
use rust_decimal::Decimal;
use serde_json::{Value, json};
use sqlx::PgPool;
use uuid::Uuid;

use crate::common::mcp::*;
use crate::common::*;

/// Canonical ad-hoc payload from the plan. `extra_nutrients` adds FIBER_G and
/// IRON_MG so the response filter and the stored snapshot can be told apart.
fn ad_hoc_args(log_date: &str, extra_nutrients: bool) -> Value {
    let mut nutrients = vec![
        json!({"code": "ENERGY_KCAL", "amount": 520, "unit": "kcal"}),
        json!({"code": "PROTEIN_G", "amount": 24, "unit": "g"}),
        json!({"code": "CARBS_G", "amount": 48, "unit": "g"}),
        json!({"code": "FAT_G", "amount": 25, "unit": "g"}),
    ];
    if extra_nutrients {
        nutrients.push(json!({"code": "FIBER_G", "amount": 7, "unit": "g"}));
        nutrients.push(json!({"code": "IRON_MG", "amount": 3, "unit": "mg"}));
    }

    json!({
        "log_date": log_date,
        "meal_slot": "dinner",
        "device_timezone": "Asia/Kolkata",
        "name": "  Paneer tikka wrap  ",
        "brand": "  Home  ",
        "quantity": {"amount": 250, "unit": "g"},
        "nutrients": nutrients,
        "notes": "ad hoc"
    })
}

fn batch_item(product: &str, log_date: &str, amount: i64) -> Value {
    json!({
        "log_date": log_date,
        "meal_slot": "lunch",
        "item": {"type": "product", "id": product},
        "quantity": {"amount": amount, "unit": "g"}
    })
}

/// Canonicalizes a log document built by a different code path: rounds
/// timestamps, normalizes decimals, and sorts the unordered `nutrients` array.
fn log_parity(value: &Value) -> Value {
    let mut value = value.clone();
    normalize_timestamps(&mut value);
    normalize_decimal_amounts(&mut value);
    sort_nutrients(&mut value);
    value
}

fn sort_nutrients(value: &mut Value) {
    match value {
        Value::Object(object) => {
            if let Some(Value::Array(nutrients)) = object.get_mut("nutrients") {
                nutrients.sort_by_key(|nutrient| {
                    nutrient["code"].as_str().unwrap_or_default().to_owned()
                });
            }
            for inner in object.values_mut() {
                sort_nutrients(inner);
            }
        }
        Value::Array(values) => {
            for inner in values {
                sort_nutrients(inner);
            }
        }
        _ => {}
    }
}

/// Drops the per-row identity and clock fields so two separately created but
/// otherwise identical logs can be compared.
fn strip_log_identity(value: &Value) -> Value {
    let mut value = value.clone();
    assert!(value.is_object(), "log document must be an object: {value}");
    let object = value.as_object_mut().expect("checked object");
    object.remove("id");
    object.remove("created_at");
    object.remove("updated_at");
    value
}

/// Reads `log_id` back through `get_log` and asserts it matches the mutation
/// response, so an echo-only response cannot pass for a persisted change.
async fn assert_log_persisted(
    router: &Router,
    token: &str,
    call_id: i64,
    log_id: &str,
    response: &Value,
) {
    let fetched = tool_call_ok(router, token, call_id, "get_log", json!({"log_id": log_id})).await;
    assert_eq!(
        log_parity(&fetched),
        log_parity(response),
        "get_log must return the persisted log, not the mutation echo"
    );
}

fn parse_timestamp(value: &Value, field: &str) -> DateTime<Utc> {
    let text = value
        .as_str()
        .unwrap_or_else(|| panic!("{field} must be a string: {value}"));
    DateTime::parse_from_rfc3339(text)
        .unwrap_or_else(|error| panic!("{field} is not RFC 3339 ({error}): {text:?}"))
        .with_timezone(&Utc)
}

fn object_keys(value: &Value) -> Vec<String> {
    value
        .as_object()
        .unwrap_or_else(|| panic!("expected a JSON object: {value}"))
        .keys()
        .cloned()
        .collect()
}

/// REST helper: logs `product_id` at `amount` grams in a explicit meal slot.
async fn seed_slot_log(
    router: &Router,
    cookie: &str,
    product_id: &str,
    log_date: &str,
    meal_slot: &str,
    amount: i64,
) -> String {
    seed_slot_item_log(
        router, cookie, "product", product_id, log_date, meal_slot, amount,
    )
    .await
}

/// REST helper for either item kind (product or meal).
async fn seed_slot_item_log(
    router: &Router,
    cookie: &str,
    item_type: &str,
    item_id: &str,
    log_date: &str,
    meal_slot: &str,
    amount: i64,
) -> String {
    let created: Value = post_json(
        router,
        "/api/logs",
        cookie,
        &json!({
            "log_date": log_date,
            "meal_slot": meal_slot,
            "item": {"type": item_type, "id": item_id},
            "quantity": {"amount": amount, "unit": "g"}
        }),
        StatusCode::CREATED,
    )
    .await;
    created["id"].as_str().expect("created log id").to_owned()
}

fn amounts_by_code(nutrients: &Value) -> Vec<String> {
    nutrients
        .as_array()
        .unwrap_or_else(|| panic!("nutrients must be an array: {nutrients}"))
        .iter()
        .map(|nutrient| {
            nutrient["amount"]
                .as_str()
                .unwrap_or_else(|| panic!("amount must be a string: {nutrient}"))
                .to_owned()
        })
        .collect()
}

fn codes(nutrients: &Value) -> Vec<String> {
    nutrients
        .as_array()
        .unwrap_or_else(|| panic!("nutrients must be an array: {nutrients}"))
        .iter()
        .map(|nutrient| {
            nutrient["code"]
                .as_str()
                .unwrap_or_else(|| panic!("code must be a string: {nutrient}"))
                .to_owned()
        })
        .collect()
}

fn recent_item<'a>(document: &'a Value, item_id: &str) -> &'a Value {
    document["items"]
        .as_array()
        .unwrap_or_else(|| panic!("items must be an array: {document}"))
        .iter()
        .find(|item| item["item"]["id"] == item_id)
        .unwrap_or_else(|| panic!("item {item_id} missing: {document}"))
}

fn quantity_amounts(item: &Value) -> Vec<String> {
    item["top_quantities"]
        .as_array()
        .unwrap_or_else(|| panic!("top_quantities missing: {item}"))
        .iter()
        .map(|usage| {
            usage["quantity"]["amount"]
                .as_str()
                .unwrap_or_else(|| panic!("quantity amount missing: {usage}"))
                .to_owned()
        })
        .collect()
}

// ─── L1 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn get_log_matches_rest_and_the_create_response(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "MCP Get Food", 100).await;
    let write = create_mcp_api_key(&router, &user, "MCP get write", Some("read_write")).await;
    let read = create_mcp_api_key(&router, &user, "MCP get read", Some("read")).await;

    let created = tool_call_ok(
        &router,
        &write.token,
        1,
        "create_log",
        json!({
            "log_date": "2026-11-01",
            "meal_slot": "lunch",
            "device_timezone": "Asia/Kolkata",
            "item": {"type": "product", "id": product},
            "quantity": {"amount": 150, "unit": "g"},
            "notes": "note"
        }),
    )
    .await;
    let log_id = created["id"].as_str().expect("created log id").to_owned();

    let fetched = tool_call_ok(
        &router,
        &read.token,
        2,
        "get_log",
        json!({"log_id": log_id}),
    )
    .await;
    assert_eq!(
        log_parity(&created),
        log_parity(&fetched),
        "get_log must return the log create_log reported"
    );

    let rest: Value = get_json(&router, &format!("/api/logs/{log_id}"), &user).await;
    assert_eq!(
        log_parity(&fetched),
        log_parity(&rest),
        "get_log must match GET /api/logs/{{id}}"
    );

    assert_eq!(
        object_keys(&fetched),
        [
            "created_at",
            "device_timezone",
            "id",
            "item",
            "log_date",
            "meal_slot",
            "notes",
            "nutrients",
            "quantity",
            "updated_at"
        ]
    );
    assert_eq!(nutrient_amount(&fetched["nutrients"], "ENERGY_KCAL"), "150");
    assert_eq!(nutrient_amount(&fetched["nutrients"], "PROTEIN_G"), "15");
    assert_eq!(nutrient_amount(&fetched["nutrients"], "CARBS_G"), "30");
    assert_eq!(nutrient_amount(&fetched["nutrients"], "FAT_G"), "7.5");
    assert_eq!(
        fetched["item"],
        json!({
            "type": "product",
            "id": product,
            "name": "MCP Get Food",
            "brand": "MCP Brand"
        })
    );

    let text = tool_call_err_exact(
        &router,
        &read.token,
        3,
        "get_log",
        json!({"log_id": null}),
        "failed to deserialize parameters: invalid type: null, expected a formatted UUID string",
    )
    .await;
    assert_safe_tool_error_text(&text);

    let text = tool_call_err_exact(
        &router,
        &read.token,
        4,
        "get_log",
        json!({}),
        "failed to deserialize parameters: missing field `log_id`",
    )
    .await;
    assert_safe_tool_error_text(&text);

    let text = tool_call_err_exact(
        &router,
        &read.token,
        5,
        "get_log",
        json!({"log_id": "not-a-uuid"}),
        "failed to deserialize parameters: UUID parsing failed: invalid character: found `n` at 0",
    )
    .await;
    assert_safe_tool_error_text(&text);
}

// ─── L2 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn log_reads_and_updates_are_scoped_to_the_key_owner(pool: PgPool) {
    let router = app(pool).await;
    let (admin, user_a) = bootstrap_and_user(&router).await;
    let user_b = create_user_session(&router, &admin, "mcp-log-user-b", "testpassword").await;
    let product_a = seed_product(&router, &user_a, "MCP Log Owner A", 100).await;
    let product_b = seed_product(&router, &user_b, "MCP Log Owner B", 200).await;
    let log_a = seed_log(&router, &user_a, &product_a, "2026-11-02", 100).await;
    let log_b = seed_log(&router, &user_b, &product_b, "2026-11-02", 100).await;
    let write_a = create_mcp_api_key(&router, &user_a, "MCP log A write", Some("read_write")).await;

    let before: Value = get_json(&router, &format!("/api/logs/{log_b}"), &user_b).await;

    let get_text = tool_call_err_exact(
        &router,
        &write_a.token,
        1,
        "get_log",
        json!({"log_id": log_b}),
        "resource not found",
    )
    .await;
    assert_safe_tool_error_text(&get_text);
    assert!(
        !get_text.contains(&log_b),
        "foreign get_log leaked B's log id: {get_text:?}"
    );

    let update_text = tool_call_err_exact(
        &router,
        &write_a.token,
        2,
        "update_log",
        json!({"log_id": log_b, "notes": "stolen"}),
        "resource not found",
    )
    .await;
    assert_safe_tool_error_text(&update_text);
    assert!(
        !update_text.contains(&log_b),
        "foreign update_log leaked B's log id: {update_text:?}"
    );

    // Anti-enumeration: a random UUID produces byte-identical text.
    let random = Uuid::new_v4();
    let random_get_text = tool_call_err_exact(
        &router,
        &write_a.token,
        3,
        "get_log",
        json!({"log_id": random}),
        "resource not found",
    )
    .await;
    assert_eq!(
        random_get_text, get_text,
        "foreign and unknown log ids must be indistinguishable for get_log"
    );
    let random_update_text = tool_call_err_exact(
        &router,
        &write_a.token,
        4,
        "update_log",
        json!({"log_id": random, "notes": "stolen"}),
        "resource not found",
    )
    .await;
    assert_eq!(
        random_update_text, update_text,
        "foreign and unknown log ids must be indistinguishable for update_log"
    );

    // B's row is untouched.
    let after: Value = get_json(&router, &format!("/api/logs/{log_b}"), &user_b).await;
    assert_eq!(after["notes"], before["notes"]);
    assert_eq!(after["updated_at"], before["updated_at"]);
    assert_eq!(log_parity(&after), log_parity(&before));

    // Positive control: A can still read A's own log.
    let own = tool_call_ok(
        &router,
        &write_a.token,
        5,
        "get_log",
        json!({"log_id": log_a}),
    )
    .await;
    assert_eq!(own["id"], log_a);
}

// ─── L3 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn update_log_omitted_null_and_set_patch_semantics(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "MCP Patch Food", 100).await;
    let write = create_mcp_api_key(&router, &user, "MCP patch write", Some("read_write")).await;
    let profile = profile_id(&router, &user).await;

    let created = tool_call_ok(
        &router,
        &write.token,
        1,
        "create_log",
        json!({
            "log_date": "2026-11-01",
            "meal_slot": "lunch",
            "device_timezone": "Asia/Kolkata",
            "item": {"type": "product", "id": product},
            "quantity": {"amount": 150, "unit": "g"},
            "notes": "note"
        }),
    )
    .await;
    let log_id = created["id"].as_str().expect("created log id").to_owned();
    assert_eq!(count_logs_for_user(&pool, &profile).await, 1);

    // Row 1: an omitted field keeps its value (Unchanged, not Clear).
    let noop = tool_call_ok(
        &router,
        &write.token,
        2,
        "update_log",
        json!({"log_id": log_id}),
    )
    .await;
    assert_eq!(noop["log_date"], "2026-11-01");
    assert_eq!(noop["meal_slot"], "lunch");
    assert_eq!(noop["device_timezone"], "Asia/Kolkata");
    assert_eq!(noop["notes"], "note");
    assert_eq!(noop["item"], created["item"]);
    assert_eq!(noop["quantity"], json!({"amount": "150", "unit": "g"}));
    assert_eq!(nutrient_amount(&noop["nutrients"], "ENERGY_KCAL"), "150");
    assert_eq!(noop["created_at"], created["created_at"]);
    assert!(
        parse_timestamp(&noop["updated_at"], "updated_at")
            >= parse_timestamp(&noop["created_at"], "created_at"),
        "updated_at must not precede created_at: {noop}"
    );
    assert_eq!(count_logs_for_user(&pool, &profile).await, 1);
    assert_log_persisted(&router, &write.token, 30, &log_id, &noop).await;

    // Row 2: null clears meal_slot and leaves the other clearable fields.
    let cleared_slot = tool_call_ok(
        &router,
        &write.token,
        3,
        "update_log",
        json!({"log_id": log_id, "meal_slot": null}),
    )
    .await;
    assert_eq!(cleared_slot["meal_slot"], Value::Null);
    assert_eq!(cleared_slot["notes"], "note");
    assert_eq!(cleared_slot["device_timezone"], "Asia/Kolkata");
    assert_log_persisted(&router, &write.token, 31, &log_id, &cleared_slot).await;

    // Row 3: null clears notes too.
    let cleared_notes = tool_call_ok(
        &router,
        &write.token,
        4,
        "update_log",
        json!({"log_id": log_id, "notes": null}),
    )
    .await;
    assert_eq!(cleared_notes["notes"], Value::Null);
    assert_eq!(cleared_notes["meal_slot"], Value::Null);
    assert_log_persisted(&router, &write.token, 32, &log_id, &cleared_notes).await;

    // Row 4: null clears device_timezone.
    let cleared_timezone = tool_call_ok(
        &router,
        &write.token,
        5,
        "update_log",
        json!({"log_id": log_id, "device_timezone": null}),
    )
    .await;
    assert_eq!(cleared_timezone["device_timezone"], Value::Null);
    assert_log_persisted(&router, &write.token, 33, &log_id, &cleared_timezone).await;

    // Row 5: a blank timezone normalizes to "no timezone", like REST.
    let blank_timezone = tool_call_ok(
        &router,
        &write.token,
        6,
        "update_log",
        json!({"log_id": log_id, "device_timezone": "   "}),
    )
    .await;
    assert_eq!(blank_timezone["device_timezone"], Value::Null);
    assert_log_persisted(&router, &write.token, 34, &log_id, &blank_timezone).await;

    // Row 6: set all three.
    let set_all = tool_call_ok(
        &router,
        &write.token,
        7,
        "update_log",
        json!({
            "log_id": log_id,
            "meal_slot": "dinner",
            "notes": "changed",
            "device_timezone": "Europe/London"
        }),
    )
    .await;
    assert_eq!(set_all["meal_slot"], "dinner");
    assert_eq!(set_all["notes"], "changed");
    assert_eq!(set_all["device_timezone"], "Europe/London");
    assert_log_persisted(&router, &write.token, 35, &log_id, &set_all).await;

    // Row 7: clearing already-null fields is a no-op, not an error.
    let created_null = tool_call_ok(
        &router,
        &write.token,
        8,
        "create_log",
        json!({
            "log_date": "2026-11-02",
            "item": {"type": "product", "id": product},
            "quantity": {"amount": 100, "unit": "g"}
        }),
    )
    .await;
    let null_log_id = created_null["id"]
        .as_str()
        .expect("created null-metadata log id")
        .to_owned();
    assert_eq!(created_null["meal_slot"], Value::Null);
    assert_eq!(created_null["notes"], Value::Null);
    assert_eq!(created_null["device_timezone"], Value::Null);

    let cleared_nulls = tool_call_ok(
        &router,
        &write.token,
        9,
        "update_log",
        json!({
            "log_id": null_log_id,
            "meal_slot": null,
            "notes": null,
            "device_timezone": null
        }),
    )
    .await;
    assert_eq!(cleared_nulls["log_date"], "2026-11-02");
    assert_eq!(cleared_nulls["meal_slot"], Value::Null);
    assert_eq!(cleared_nulls["notes"], Value::Null);
    assert_eq!(cleared_nulls["device_timezone"], Value::Null);
    assert_log_persisted(&router, &write.token, 36, &null_log_id, &cleared_nulls).await;
    assert_eq!(count_logs_for_user(&pool, &profile).await, 2);
}

// ─── L4 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn update_log_changes_date_quantity_and_item(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product_a = seed_product(&router, &user, "MCP Update A", 100).await;
    let product_b = seed_product(&router, &user, "MCP Update B", 200).await;
    let write = create_mcp_api_key(&router, &user, "MCP update write", Some("read_write")).await;
    let read = create_mcp_api_key(&router, &user, "MCP update read", Some("read")).await;

    let created = tool_call_ok(
        &router,
        &write.token,
        1,
        "create_log",
        json!({
            "log_date": "2026-11-01",
            "meal_slot": "lunch",
            "device_timezone": "Asia/Kolkata",
            "item": {"type": "product", "id": product_a},
            "quantity": {"amount": 150, "unit": "g"},
            "notes": "note"
        }),
    )
    .await;
    let log_id = created["id"].as_str().expect("created log id").to_owned();
    let ad_hoc = tool_call_ok(
        &router,
        &write.token,
        2,
        "create_ad_hoc_log",
        ad_hoc_args("2026-11-01", false),
    )
    .await;
    let ad_hoc_id = ad_hoc["id"].as_str().expect("ad-hoc log id").to_owned();

    // Move the date; the ad-hoc log on the old day stays.
    let moved = tool_call_ok(
        &router,
        &write.token,
        3,
        "update_log",
        json!({"log_id": log_id, "log_date": "2026-11-05"}),
    )
    .await;
    assert_eq!(moved["log_date"], "2026-11-05");
    assert_log_persisted(&router, &read.token, 30, &log_id, &moved).await;

    let old_day = tool_call_ok(
        &router,
        &read.token,
        4,
        "list_logs",
        json!({"log_date": "2026-11-01"}),
    )
    .await;
    let old_items = old_day["items"].as_array().expect("old-day items");
    assert_eq!(old_items.len(), 1);
    assert_eq!(old_items[0]["id"], ad_hoc_id);

    let new_day = tool_call_ok(
        &router,
        &read.token,
        5,
        "list_logs",
        json!({"log_date": "2026-11-05"}),
    )
    .await;
    let new_items = new_day["items"].as_array().expect("new-day items");
    assert_eq!(new_items.len(), 1);
    assert_eq!(new_items[0]["id"], log_id);

    let summary = tool_call_ok(
        &router,
        &read.token,
        6,
        "get_daily_summary",
        json!({"from_date": "2026-11-05", "to_date": "2026-11-05"}),
    )
    .await;
    assert_eq!(summary["days"][0]["energy_kcal"], "150");

    // Scale the quantity; the nutrient snapshot follows.
    let scaled = tool_call_ok(
        &router,
        &write.token,
        7,
        "update_log",
        json!({"log_id": log_id, "quantity": {"amount": 200, "unit": "g"}}),
    )
    .await;
    assert_eq!(scaled["quantity"], json!({"amount": "200", "unit": "g"}));
    assert_eq!(nutrient_amount(&scaled["nutrients"], "ENERGY_KCAL"), "200");
    assert_eq!(nutrient_amount(&scaled["nutrients"], "PROTEIN_G"), "20");
    assert_eq!(nutrient_amount(&scaled["nutrients"], "CARBS_G"), "40");
    assert_eq!(nutrient_amount(&scaled["nutrients"], "FAT_G"), "10");
    assert_log_persisted(&router, &read.token, 31, &log_id, &scaled).await;

    // Swap the item; nutrition is recomputed from product B.
    let swapped = tool_call_ok(
        &router,
        &write.token,
        8,
        "update_log",
        json!({"log_id": log_id, "item": {"type": "product", "id": product_b}}),
    )
    .await;
    assert_eq!(swapped["item"]["id"], product_b);
    assert_eq!(swapped["item"]["name"], "MCP Update B");
    assert_eq!(nutrient_amount(&swapped["nutrients"], "ENERGY_KCAL"), "400");
    assert_log_persisted(&router, &read.token, 32, &log_id, &swapped).await;

    // log_date/item/quantity cannot be cleared: null means "no change".
    let unchanged = tool_call_ok(
        &router,
        &write.token,
        9,
        "update_log",
        json!({"log_id": log_id, "log_date": null, "item": null, "quantity": null}),
    )
    .await;
    assert_eq!(unchanged["log_date"], "2026-11-05");
    assert_eq!(unchanged["item"]["id"], product_b);
    assert_eq!(unchanged["quantity"]["amount"], "200");
    assert_log_persisted(&router, &read.token, 33, &log_id, &unchanged).await;

    // Ad-hoc logs keep their item.
    let text = tool_call_err_exact(
        &router,
        &write.token,
        10,
        "update_log",
        json!({"log_id": ad_hoc_id, "item": {"type": "product", "id": product_a}}),
        "the item of an ad-hoc food log cannot be changed",
    )
    .await;
    assert_safe_tool_error_text(&text);

    // …but their quantities still scale through the ad-hoc path.
    let ad_hoc_scaled = tool_call_ok(
        &router,
        &write.token,
        11,
        "update_log",
        json!({"log_id": ad_hoc_id, "quantity": {"amount": 500, "unit": "g"}}),
    )
    .await;
    assert_eq!(ad_hoc_scaled["item"]["type"], "ad_hoc");
    assert_eq!(
        nutrient_amount(&ad_hoc_scaled["nutrients"], "ENERGY_KCAL"),
        "1040",
        "doubling an ad-hoc portion must double its snapshot"
    );
    assert_log_persisted(&router, &read.token, 34, &ad_hoc_id, &ad_hoc_scaled).await;
}

// ─── L5 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn update_log_invalid_patches_are_tool_errors_and_write_nothing(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "MCP Invalid Patch Food", 100).await;
    let write = create_mcp_api_key(&router, &user, "MCP invalid patch", Some("read_write")).await;
    let profile = profile_id(&router, &user).await;

    let created = tool_call_ok(
        &router,
        &write.token,
        1,
        "create_log",
        json!({
            "log_date": "2026-11-01",
            "meal_slot": "lunch",
            "device_timezone": "Asia/Kolkata",
            "item": {"type": "product", "id": product},
            "quantity": {"amount": 150, "unit": "g"},
            "notes": "note"
        }),
    )
    .await;
    let log_id = created["id"].as_str().expect("created log id").to_owned();
    let baseline: Value = get_json(&router, &format!("/api/logs/{log_id}"), &user).await;
    let baseline = log_parity(&baseline);
    let count_before = count_logs_for_user(&pool, &profile).await;

    let cases = [
        (
            json!({"log_id": log_id, "log_date": "2026-1-1"}),
            "log_date must be a YYYY-MM-DD date",
        ),
        (
            json!({"log_id": log_id, "log_date": "2026-02-30"}),
            "log_date must be a YYYY-MM-DD date",
        ),
        (
            json!({"log_id": log_id, "meal_slot": "brunch"}),
            "failed to deserialize parameters: unknown variant `brunch`, expected one of \
             `breakfast`, `lunch`, `dinner`, `snack`, `late_night_snack`",
        ),
        (
            json!({"log_id": log_id, "quantity": {"amount": 0, "unit": "g"}}),
            "quantity amount must be positive",
        ),
        (
            json!({"log_id": log_id, "quantity": {"amount": 100, "unit": "cup"}}),
            "cannot convert 100 cup to grams",
        ),
        (
            json!({"log_id": log_id, "item": {"type": "product", "id": Uuid::new_v4()}}),
            "resource not found",
        ),
        (
            json!({"log_id": log_id, "item": {"type": "recipe", "id": product}}),
            "failed to deserialize parameters: unknown variant `recipe`, expected `product` or `meal`",
        ),
        (
            json!({"log_id": log_id, "device_timezone": "Bad Timezone!"}),
            "invalid device_timezone",
        ),
    ];

    for (index, (arguments, expected)) in cases.into_iter().enumerate() {
        let text = tool_call_err_exact(
            &router,
            &write.token,
            100 + index as i64,
            "update_log",
            arguments,
            expected,
        )
        .await;
        assert_safe_tool_error_text(&text);

        let after: Value = get_json(&router, &format!("/api/logs/{log_id}"), &user).await;
        assert_eq!(
            log_parity(&after),
            baseline,
            "invalid patch case {index} mutated the row"
        );
        assert_eq!(
            count_logs_for_user(&pool, &profile).await,
            count_before,
            "invalid patch case {index} changed the log count"
        );
    }
}

// ─── L6 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn create_ad_hoc_log_returns_a_filtered_nutrient_snapshot(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let write = create_mcp_api_key(&router, &user, "MCP ad-hoc write", Some("read_write")).await;
    let read = create_mcp_api_key(&router, &user, "MCP ad-hoc read", Some("read")).await;

    let created = tool_call_ok(
        &router,
        &write.token,
        1,
        "create_ad_hoc_log",
        ad_hoc_args("2026-11-02", true),
    )
    .await;
    let log_id = created["id"]
        .as_str()
        .expect("created ad-hoc log id")
        .to_owned();

    assert_eq!(
        created["item"],
        json!({"type": "ad_hoc", "name": "Paneer tikka wrap", "brand": "Home"}),
        "ad-hoc names/brands must be trimmed and carry no id"
    );
    assert_eq!(created["quantity"], json!({"amount": "250", "unit": "g"}));
    assert_eq!(created["meal_slot"], "dinner");
    assert_eq!(created["device_timezone"], "Asia/Kolkata");
    assert_eq!(created["notes"], "ad hoc");

    // The wire response filters to the summary codes (FIBER_G in, IRON_MG out).
    assert_eq!(
        codes(&created["nutrients"]),
        ["ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G", "FIBER_G"]
    );
    assert_eq!(
        amounts_by_code(&created["nutrients"]),
        ["520", "24", "48", "25", "7"]
    );

    // All six snapshots are stored; the item has no catalog ids.
    assert_eq!(count_log_nutrients(&pool, &log_id).await, 6);
    assert_eq!(log_item_ids(&pool, &log_id).await, (None, None));

    // get_log returns the same filtered snapshot as the create response.
    assert_log_persisted(&router, &read.token, 3, &log_id, &created).await;

    let summary = tool_call_ok(
        &router,
        &read.token,
        2,
        "get_daily_summary",
        json!({"from_date": "2026-11-02", "to_date": "2026-11-02"}),
    )
    .await;
    assert_eq!(
        summary["days"][0],
        json!({
            "date": "2026-11-02",
            "energy_kcal": "520",
            "protein_g": "24",
            "carbs_g": "48",
            "fat_g": "25"
        })
    );

    // REST parity: same body through POST /api/logs/ad-hoc.
    let rest: Value = post_json(
        &router,
        "/api/logs/ad-hoc",
        &user,
        &ad_hoc_args("2026-11-02", true),
        StatusCode::CREATED,
    )
    .await;
    assert_eq!(
        strip_log_identity(&log_parity(&created)),
        strip_log_identity(&log_parity(&rest)),
        "create_ad_hoc_log must match POST /api/logs/ad-hoc"
    );
}

// ─── L7 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn create_ad_hoc_log_validation_errors_are_tool_errors_and_write_nothing(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let write = create_mcp_api_key(&router, &user, "MCP ad-hoc invalid", Some("read_write")).await;
    let profile = profile_id(&router, &user).await;

    let base = ad_hoc_args("2026-11-02", true);

    let mut missing_fat = base.clone();
    missing_fat["nutrients"]
        .as_array_mut()
        .expect("nutrients")
        .retain(|nutrient| nutrient["code"] != "FAT_G");

    let mut wrong_unit = base.clone();
    wrong_unit["nutrients"][0]["unit"] = json!("g");

    let mut negative_fat = base.clone();
    negative_fat["nutrients"][3]["amount"] = json!(-1);

    let mut duplicate_protein = base.clone();
    let protein = duplicate_protein["nutrients"]
        .as_array()
        .expect("nutrients")[1]
        .clone();
    duplicate_protein["nutrients"]
        .as_array_mut()
        .expect("nutrients")
        .push(protein);

    let mut blank_name = base.clone();
    blank_name["name"] = json!("   ");

    let mut unknown_code = base.clone();
    unknown_code["nutrients"][4]["code"] = json!("NOPE_G");

    let mut bad_date = base.clone();
    bad_date["log_date"] = json!("2026-1-02");

    let mut bad_slot = base.clone();
    bad_slot["meal_slot"] = json!("brunch");

    let mut zero_quantity = base.clone();
    zero_quantity["quantity"]["amount"] = json!(0);

    let mut missing_amount = base.clone();
    missing_amount["nutrients"][0]
        .as_object_mut()
        .expect("nutrient")
        .remove("amount");

    let cases = [
        (
            "missing FAT_G",
            missing_fat,
            "missing required ad-hoc nutrient: FAT_G",
        ),
        (
            "wrong energy unit",
            wrong_unit,
            "ENERGY_KCAL must use unit kcal",
        ),
        (
            "negative FAT_G",
            negative_fat,
            "FAT_G amount must not be negative",
        ),
        (
            "duplicate PROTEIN_G",
            duplicate_protein,
            "duplicate ad-hoc nutrient: PROTEIN_G",
        ),
        (
            "blank name",
            blank_name,
            "ad-hoc food name must not be blank",
        ),
        (
            "unknown code",
            unknown_code,
            "unknown ad-hoc nutrient code: NOPE_G",
        ),
        ("bad date", bad_date, "log_date must be a YYYY-MM-DD date"),
        (
            "bad slot",
            bad_slot,
            "failed to deserialize parameters: unknown variant `brunch`, expected one of \
             `breakfast`, `lunch`, `dinner`, `snack`, `late_night_snack`",
        ),
        (
            "zero quantity",
            zero_quantity,
            "quantity amount must be positive",
        ),
        (
            "missing amount",
            missing_amount,
            "failed to deserialize parameters: missing field `amount`",
        ),
    ];

    for (index, (label, body, expected)) in cases.into_iter().enumerate() {
        let before = count_logs_for_user(&pool, &profile).await;
        let text = tool_call_err_exact(
            &router,
            &write.token,
            100 + index as i64,
            "create_ad_hoc_log",
            body,
            expected,
        )
        .await;
        assert_safe_tool_error_text(&text);
        assert_eq!(
            count_logs_for_user(&pool, &profile).await,
            before,
            "invalid ad-hoc case {label} wrote a log"
        );
    }

    assert_eq!(count_logs_for_user(&pool, &profile).await, 0);
}

// ─── L8 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn create_logs_batch_accepts_boundary_sizes_and_rejects_out_of_range(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "MCP Batch Food", 100).await;
    let write = create_mcp_api_key(&router, &user, "MCP batch write", Some("read_write")).await;
    let read = create_mcp_api_key(&router, &user, "MCP batch read", Some("read")).await;
    let profile = profile_id(&router, &user).await;

    // 1 item: pins the BatchLogResponse wrapper and the minItems boundary.
    let one = tool_call_ok(
        &router,
        &write.token,
        1,
        "create_logs_batch",
        json!({"items": [{
            "log_date": "2026-11-01",
            "meal_slot": "lunch",
            "device_timezone": "Asia/Kolkata",
            "item": {"type": "product", "id": product},
            "quantity": {"amount": 100, "unit": "g"},
            "notes": "batch note"
        }]}),
    )
    .await;
    assert_eq!(object_keys(&one), ["items"]);
    let single_items = one["items"].as_array().expect("batch items");
    assert_eq!(single_items.len(), 1);
    assert_eq!(
        object_keys(&single_items[0]).len(),
        10,
        "batch log shape must match create_log: {}",
        single_items[0]
    );
    assert_eq!(single_items[0]["meal_slot"], "lunch");
    assert_eq!(single_items[0]["device_timezone"], "Asia/Kolkata");
    assert_eq!(single_items[0]["notes"], "batch note");
    assert_eq!(
        nutrient_amount(&single_items[0]["nutrients"], "ENERGY_KCAL"),
        "100"
    );
    assert_eq!(count_logs_for_user(&pool, &profile).await, 1);

    // 50 items: the inclusive upper boundary.
    let fifty = json!({
        "items": (0..50)
            .map(|_| batch_item(&product, "2026-11-03", 100))
            .collect::<Vec<_>>()
    });
    assert!(serde_json::to_vec(&fifty).expect("serialize batch").len() < 65_536);
    let created = tool_call_ok(&router, &write.token, 2, "create_logs_batch", fifty).await;
    let created_items = created["items"].as_array().expect("batch items");
    assert_eq!(created_items.len(), 50);
    let mut ids: Vec<&str> = created_items
        .iter()
        .map(|item| item["id"].as_str().expect("batch log id"))
        .collect();
    ids.sort_unstable();
    ids.dedup();
    assert_eq!(ids.len(), 50, "batch ids are not unique");
    assert_eq!(
        count_logs_for_user_date(&pool, &profile, "2026-11-03").await,
        50
    );
    let summary = tool_call_ok(
        &router,
        &read.token,
        3,
        "get_daily_summary",
        json!({"from_date": "2026-11-03", "to_date": "2026-11-03"}),
    )
    .await;
    assert_eq!(summary["days"][0]["energy_kcal"], "5000");

    // 0 items: rejected before any write.
    let count_before = count_logs_for_user(&pool, &profile).await;
    let text = tool_call_err_exact(
        &router,
        &write.token,
        4,
        "create_logs_batch",
        json!({"items": []}),
        "batch must contain at least one log",
    )
    .await;
    assert_safe_tool_error_text(&text);
    assert_eq!(count_logs_for_user(&pool, &profile).await, count_before);

    // 51 items: rejected before any write.
    let fifty_one = json!({
        "items": (0..51)
            .map(|_| batch_item(&product, "2026-11-04", 100))
            .collect::<Vec<_>>()
    });
    assert!(
        serde_json::to_vec(&fifty_one)
            .expect("serialize batch")
            .len()
            < 65_536
    );
    let text = tool_call_err_exact(
        &router,
        &write.token,
        5,
        "create_logs_batch",
        fifty_one,
        "batch cannot contain more than 50 logs",
    )
    .await;
    assert_safe_tool_error_text(&text);
    assert_eq!(
        count_logs_for_user(&pool, &profile).await,
        count_before,
        "rejected batches must not write rows"
    );
}

// ─── L9 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn create_logs_batch_validation_failure_writes_nothing_and_resolves_refs(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product_a = seed_product(&router, &user, "MCP Batch Product", 100).await;
    let product_b = seed_product(&router, &user, "MCP Batch Meal Base", 250).await;
    let meal = seed_meal(&router, &user, "MCP Batch Meal", &product_b, 60).await;
    let write = create_mcp_api_key(&router, &user, "MCP batch refs", Some("read_write")).await;
    let profile = profile_id(&router, &user).await;

    // The invalid item is last: a per-item write loop would have committed the
    // first row by then.
    let text = tool_call_err_exact(
        &router,
        &write.token,
        1,
        "create_logs_batch",
        json!({
            "items": [
                batch_item(&product_a, "2026-11-04", 100),
                batch_item(&Uuid::new_v4().to_string(), "2026-11-04", 100)
            ]
        }),
        "resource not found",
    )
    .await;
    assert_safe_tool_error_text(&text);
    assert_eq!(
        count_logs_for_user(&pool, &profile).await,
        0,
        "a batch with one bad ref must not write any row"
    );

    let text = tool_call_err_exact(
        &router,
        &write.token,
        2,
        "create_logs_batch",
        json!({
            "items": [
                batch_item(&product_a, "2026-11-04", 100),
                batch_item(&product_a, "2026-1-1", 100)
            ]
        }),
        "log_date must be a YYYY-MM-DD date",
    )
    .await;
    assert_safe_tool_error_text(&text);
    assert_eq!(count_logs_for_user(&pool, &profile).await, 0);

    // Product and meal refs resolve to the right registry.
    let created = tool_call_ok(
        &router,
        &write.token,
        3,
        "create_logs_batch",
        json!({
            "items": [
                batch_item(&product_a, "2026-11-04", 100),
                {
                    "log_date": "2026-11-04",
                    "meal_slot": "dinner",
                    "device_timezone": "Europe/London",
                    "item": {"type": "meal", "id": meal},
                    "quantity": {"amount": 60, "unit": "g"},
                    "notes": "meal note"
                }
            ]
        }),
    )
    .await;
    let items = created["items"].as_array().expect("batch items");
    assert_eq!(items.len(), 2);
    assert_eq!(items[0]["item"]["type"], "product");
    assert_eq!(items[1]["item"]["type"], "meal");
    assert_eq!(items[1]["device_timezone"], "Europe/London");
    assert_eq!(items[1]["notes"], "meal note");
    let energies: Vec<Decimal> = items
        .iter()
        .map(|item| nutrient_amount_value(&item["nutrients"], "ENERGY_KCAL"))
        .collect();
    assert_eq!(energies, [Decimal::new(100, 0), Decimal::new(150, 0)]);

    let product_log = items[0]["id"].as_str().expect("product log id");
    let meal_log = items[1]["id"].as_str().expect("meal log id");
    let product_uuid = Uuid::parse_str(&product_a).expect("product uuid");
    let meal_uuid = Uuid::parse_str(&meal).expect("meal uuid");
    assert_eq!(
        log_item_ids(&pool, product_log).await,
        (Some(product_uuid), None)
    );
    assert_eq!(log_item_ids(&pool, meal_log).await, (None, Some(meal_uuid)));

    // Both created logs are readable through get_log with the same shape.
    assert_log_persisted(&router, &write.token, 5, product_log, &items[0]).await;
    assert_log_persisted(&router, &write.token, 6, meal_log, &items[1]).await;

    // Batch creation explicitly rejects a smuggled idempotency_key (the schema
    // does not advertise one) and writes nothing.
    let mut item = batch_item(&product_a, "2026-11-05", 100);
    item["idempotency_key"] = json!("x");
    let count_before = count_logs_for_user(&pool, &profile).await;
    let text = tool_call_err_exact(
        &router,
        &write.token,
        4,
        "create_logs_batch",
        json!({"items": [item]}),
        "idempotency_key is not supported for batch log creation",
    )
    .await;
    assert_safe_tool_error_text(&text);
    assert_eq!(
        count_logs_for_user(&pool, &profile).await,
        count_before,
        "a rejected batch idempotency key must not write a row"
    );
    assert_eq!(
        count_logs_for_user_date(&pool, &profile, "2026-11-05").await,
        0
    );
}

// ─── L10 ───────────────────────────────────────────────────────────────

#[sqlx::test]
async fn list_recent_items_matches_rest_and_excludes_adhoc(pool: PgPool) {
    let router = app(pool).await;
    let (admin, user_a) = bootstrap_and_user(&router).await;
    let user_b = create_user_session(&router, &admin, "mcp-recent-user-b", "testpassword").await;
    let product_a = seed_product(&router, &user_a, "MCP Recent A", 100).await;
    let product_b = seed_product(&router, &user_a, "MCP Recent B", 200).await;

    seed_slot_log(&router, &user_a, &product_a, "2026-06-01", "breakfast", 150).await;
    seed_slot_log(&router, &user_a, &product_b, "2026-06-02", "dinner", 200).await;
    seed_slot_log(&router, &user_a, &product_a, "2026-06-03", "breakfast", 100).await;
    let _: Value = post_json(
        &router,
        "/api/logs/ad-hoc",
        &user_a,
        &ad_hoc_args("2026-06-03", false),
        StatusCode::CREATED,
    )
    .await;

    let read_a = create_mcp_api_key(&router, &user_a, "MCP recent read A", Some("read")).await;

    let result = tool_call_ok(
        &router,
        &read_a.token,
        1,
        "list_recent_items",
        json!({"from_date": "2026-06-01", "to_date": "2026-06-03"}),
    )
    .await;
    assert_eq!(object_keys(&result), ["items"]);

    let rest: Value = get_json(
        &router,
        "/api/logs/recent-items?from_date=2026-06-01&to_date=2026-06-03",
        &user_a,
    )
    .await;
    assert_eq!(
        log_parity(&result),
        log_parity(&rest),
        "list_recent_items must match GET /api/logs/recent-items"
    );

    let items = result["items"].as_array().expect("recent items");
    assert_eq!(items.len(), 2, "ad-hoc logs must be excluded: {result}");
    let mut ids: Vec<String> = items
        .iter()
        .map(|item| {
            item["item"]["id"]
                .as_str()
                .unwrap_or_else(|| panic!("recent item id missing: {item}"))
                .to_owned()
        })
        .collect();
    ids.sort();
    let mut expected_ids = vec![product_a.clone(), product_b.clone()];
    expected_ids.sort();
    assert_eq!(ids, expected_ids);
    assert!(
        items
            .iter()
            .all(|item| item["item"]["type"].as_str() != Some("ad_hoc")),
        "recent items must not contain ad-hoc entries: {result}"
    );

    let item_a = recent_item(&result, &product_a);
    assert_eq!(item_a["last_used_date"], "2026-06-03");
    assert_eq!(item_a["quantity"], json!({"amount": "100", "unit": "g"}));
    assert_eq!(quantity_amounts(item_a), ["100", "150"]);
    let usages = item_a["top_quantities"].as_array().expect("top quantities");
    assert_eq!(usages.len(), 2);
    for usage in usages {
        assert_eq!(object_keys(usage), ["log_count", "quantity"]);
        assert_eq!(usage["log_count"], 1);
    }

    for item in items {
        assert_eq!(
            object_keys(item),
            [
                "item",
                "last_used_date",
                "meal_slot",
                "nutrition_summary",
                "quantity",
                "top_quantities"
            ]
        );
        assert_eq!(
            object_keys(&item["nutrition_summary"]),
            ["carbs_g", "energy_kcal", "fat_g", "fiber_g", "protein_g"]
        );
    }

    // Meal-slot filter.
    let dinner = tool_call_ok(
        &router,
        &read_a.token,
        2,
        "list_recent_items",
        json!({"from_date": "2026-06-01", "to_date": "2026-06-03", "meal_slot": "dinner"}),
    )
    .await;
    let dinner_items = dinner["items"].as_array().expect("dinner items");
    assert_eq!(dinner_items.len(), 1);
    assert_eq!(dinner_items[0]["item"]["id"], product_b);

    // Inclusive range boundaries.
    let single_day = tool_call_ok(
        &router,
        &read_a.token,
        3,
        "list_recent_items",
        json!({"from_date": "2026-06-02", "to_date": "2026-06-02"}),
    )
    .await;
    let single_day_items = single_day["items"].as_array().expect("single-day items");
    assert_eq!(single_day_items.len(), 1);
    assert_eq!(single_day_items[0]["item"]["id"], product_b);

    let empty_day = tool_call_ok(
        &router,
        &read_a.token,
        4,
        "list_recent_items",
        json!({"from_date": "2026-06-04", "to_date": "2026-06-04"}),
    )
    .await;
    assert_eq!(empty_day, json!({"items": []}));

    // Range validation.
    let text = tool_call_err_exact(
        &router,
        &read_a.token,
        5,
        "list_recent_items",
        json!({"from_date": "2025-01-01", "to_date": "2026-01-03"}),
        "date range cannot exceed 366 days",
    )
    .await;
    assert_safe_tool_error_text(&text);
    let text = tool_call_err_exact(
        &router,
        &read_a.token,
        6,
        "list_recent_items",
        json!({"from_date": "2026-06-03", "to_date": "2026-06-01"}),
        "from_date must be on or before to_date",
    )
    .await;
    assert_safe_tool_error_text(&text);

    // Cross-user isolation.
    let product_c = seed_product(&router, &user_b, "MCP Recent C", 300).await;
    seed_slot_log(&router, &user_b, &product_c, "2026-06-03", "lunch", 100).await;
    let read_b = create_mcp_api_key(&router, &user_b, "MCP recent read B", Some("read")).await;
    let b_result = tool_call_ok(
        &router,
        &read_b.token,
        7,
        "list_recent_items",
        json!({"from_date": "2026-06-01", "to_date": "2026-06-03"}),
    )
    .await;
    let mut b_ids: Vec<String> = b_result["items"]
        .as_array()
        .expect("B recent items")
        .iter()
        .map(|item| item["item"]["id"].as_str().expect("B item id").to_owned())
        .collect();
    b_ids.sort();
    assert_eq!(b_ids, vec![product_c.clone()]);

    let a_again = tool_call_ok(
        &router,
        &read_a.token,
        8,
        "list_recent_items",
        json!({"from_date": "2026-06-01", "to_date": "2026-06-03"}),
    )
    .await;
    assert!(
        a_again["items"]
            .as_array()
            .expect("A recent items")
            .iter()
            .all(|item| item["item"]["id"] != product_c),
        "A's recent items leaked B's product: {a_again}"
    );
}

// ─── L11 ───────────────────────────────────────────────────────────────

#[sqlx::test]
async fn get_latest_slots_returns_newest_slot_days_and_enforces_lookback(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "MCP Latest Food", 100).await;
    let read = create_mcp_api_key(&router, &user, "MCP latest read", Some("read")).await;

    seed_slot_log(&router, &user, &product, "2026-06-01", "breakfast", 100).await;
    seed_slot_log(&router, &user, &product, "2026-06-03", "breakfast", 120).await;
    // A second breakfast log on the same newest day: both must be returned.
    seed_slot_log(&router, &user, &product, "2026-06-03", "breakfast", 80).await;
    seed_slot_log(&router, &user, &product, "2026-06-02", "lunch", 100).await;
    seed_slot_log(&router, &user, &product, "2026-06-01", "dinner", 100).await;
    // 34 days before `before`: outside the default 30-day lookback, inside 90.
    seed_slot_log(&router, &user, &product, "2026-05-01", "snack", 90).await;
    let _: Value = post_json(
        &router,
        "/api/logs/ad-hoc",
        &user,
        &ad_hoc_args("2026-06-03", false),
        StatusCode::CREATED,
    )
    .await;
    // Must be excluded by `before`.
    seed_slot_log(&router, &user, &product, "2026-06-04", "breakfast", 100).await;

    let result = tool_call_ok(
        &router,
        &read.token,
        1,
        "get_latest_slots",
        json!({"before": "2026-06-04"}),
    )
    .await;
    assert_eq!(object_keys(&result), ["slots"]);
    let slots = result["slots"].as_array().expect("slots");
    let sequence: Vec<(String, String)> = slots
        .iter()
        .map(|slot| {
            (
                slot["meal_slot"]
                    .as_str()
                    .unwrap_or_else(|| panic!("slot meal_slot missing: {slot}"))
                    .to_owned(),
                slot["source_date"]
                    .as_str()
                    .unwrap_or_else(|| panic!("slot source_date missing: {slot}"))
                    .to_owned(),
            )
        })
        .collect();
    assert_eq!(
        sequence,
        [
            ("breakfast".to_string(), "2026-06-03".to_string()),
            ("lunch".to_string(), "2026-06-02".to_string()),
            ("dinner".to_string(), "2026-06-01".to_string()),
        ]
    );
    assert!(
        slots.iter().all(|slot| slot["meal_slot"] != "snack"),
        "the 34-day-old snack log is outside the default 30-day lookback: {result}"
    );

    for slot in slots {
        assert_eq!(object_keys(slot), ["items", "meal_slot", "source_date"]);
        for item in slot["items"].as_array().expect("slot items") {
            assert_ne!(
                item["item"]["type"], "ad_hoc",
                "ad-hoc logs must not appear in latest slots: {slot}"
            );
        }
    }

    let breakfast = &slots[0];
    let breakfast_items = breakfast["items"].as_array().expect("breakfast items");
    assert_eq!(
        breakfast_items.len(),
        2,
        "both logs on the newest breakfast day are returned: {breakfast}"
    );
    let mut breakfast_amounts: Vec<String> = breakfast_items
        .iter()
        .map(|item| {
            item["quantity"]["amount"]
                .as_str()
                .unwrap_or_else(|| panic!("breakfast quantity missing: {item}"))
                .to_owned()
        })
        .collect();
    breakfast_amounts.sort();
    assert_eq!(
        breakfast_amounts,
        ["120", "80"],
        "the older breakfast day must not leak into the newest day: {breakfast}"
    );

    let rest: Value = get_json(&router, "/api/logs/latest-slots?before=2026-06-04", &user).await;
    assert_eq!(
        log_parity(&result),
        log_parity(&rest),
        "get_latest_slots must match GET /api/logs/latest-slots"
    );

    // Lookback boundaries: `before - lookback` is inclusive.
    let two_days = tool_call_ok(
        &router,
        &read.token,
        2,
        "get_latest_slots",
        json!({"before": "2026-06-04", "lookback_days": 2}),
    )
    .await;
    let two_day_slots: Vec<&str> = two_days["slots"]
        .as_array()
        .expect("two-day slots")
        .iter()
        .map(|slot| slot["meal_slot"].as_str().expect("slot name"))
        .collect();
    assert_eq!(two_day_slots, ["breakfast", "lunch"]);

    let one_day = tool_call_ok(
        &router,
        &read.token,
        3,
        "get_latest_slots",
        json!({"before": "2026-06-04", "lookback_days": 1}),
    )
    .await;
    let one_day_slots: Vec<&str> = one_day["slots"]
        .as_array()
        .expect("one-day slots")
        .iter()
        .map(|slot| slot["meal_slot"].as_str().expect("slot name"))
        .collect();
    assert_eq!(one_day_slots, ["breakfast"]);

    for (index, lookback) in [0, 91].into_iter().enumerate() {
        let text = tool_call_err_exact(
            &router,
            &read.token,
            100 + index as i64,
            "get_latest_slots",
            json!({"before": "2026-06-04", "lookback_days": lookback}),
            "lookback_days must be between 1 and 90",
        )
        .await;
        assert_safe_tool_error_text(&text);
    }

    let ninety = tool_call_ok(
        &router,
        &read.token,
        4,
        "get_latest_slots",
        json!({"before": "2026-06-04", "lookback_days": 90}),
    )
    .await;
    let ninety_slots = ninety["slots"].as_array().expect("90-day slots");
    let ninety_slot_names: Vec<&str> = ninety_slots
        .iter()
        .map(|slot| slot["meal_slot"].as_str().expect("slot name"))
        .collect();
    assert_eq!(
        ninety_slot_names,
        ["breakfast", "lunch", "dinner", "snack"],
        "a 90-day lookback must reach the 34-day-old snack: {ninety}"
    );
    let snack = ninety_slots
        .iter()
        .find(|slot| slot["meal_slot"] == "snack")
        .expect("snack slot inside 90 days");
    assert_eq!(snack["source_date"], "2026-05-01");
    assert_eq!(
        snack["items"].as_array().expect("snack items").len(),
        1,
        "the snack slot contains its only log: {snack}"
    );

    let text = tool_call_err_exact(
        &router,
        &read.token,
        5,
        "get_latest_slots",
        json!({"before": "2026-6-04"}),
        "before must be a YYYY-MM-DD date",
    )
    .await;
    assert_safe_tool_error_text(&text);
}

// ─── L12 ───────────────────────────────────────────────────────────────

#[sqlx::test]
async fn get_last_used_items_matches_rest_and_handles_empty_and_unknown_refs(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product_a = seed_product(&router, &user, "MCP LastUsed A", 100).await;
    let product_b = seed_product(&router, &user, "MCP LastUsed Meal Base", 250).await;
    let meal = seed_meal(&router, &user, "MCP LastUsed Meal", &product_b, 60).await;
    let read = create_mcp_api_key(&router, &user, "MCP last-used read", Some("read")).await;

    seed_slot_log(&router, &user, &product_a, "2026-06-01", "breakfast", 150).await;
    seed_slot_log(&router, &user, &product_a, "2026-06-03", "breakfast", 100).await;
    seed_slot_item_log(&router, &user, "meal", &meal, "2026-06-02", "dinner", 60).await;

    let items = json!([
        {"type": "product", "id": product_a},
        {"type": "meal", "id": meal}
    ]);
    let result = tool_call_ok(
        &router,
        &read.token,
        1,
        "get_last_used_items",
        json!({"from_date": "2026-06-01", "to_date": "2026-06-03", "items": items}),
    )
    .await;
    let result_items = result["items"].as_array().expect("last-used items");
    assert_eq!(result_items.len(), 2);

    let rest: Value = post_json(
        &router,
        "/api/logs/last-used",
        &user,
        &json!({
            "from_date": "2026-06-01",
            "to_date": "2026-06-03",
            "items": [
                {"type": "product", "id": product_a},
                {"type": "meal", "id": meal}
            ]
        }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(
        log_parity(&result),
        log_parity(&rest),
        "get_last_used_items must match POST /api/logs/last-used"
    );

    let item_a = recent_item(&result, &product_a);
    assert_eq!(item_a["last_used_date"], "2026-06-03");
    assert_eq!(quantity_amounts(item_a), ["100", "150"]);
    assert_eq!(item_a["meal_slot"], "breakfast");
    let item_meal = recent_item(&result, &meal);
    assert_eq!(item_meal["last_used_date"], "2026-06-02");
    assert_eq!(item_meal["item"]["type"], "meal");
    assert_eq!(item_meal["meal_slot"], "dinner");

    // A dinner log for product A, added after the unfiltered assertions above.
    seed_slot_log(&router, &user, &product_a, "2026-06-02", "dinner", 200).await;

    // The meal_slot filter must select logs, not just relabel the result.
    let breakfast_only = tool_call_ok(
        &router,
        &read.token,
        20,
        "get_last_used_items",
        json!({
            "from_date": "2026-06-01",
            "to_date": "2026-06-03",
            "meal_slot": "breakfast",
            "items": items
        }),
    )
    .await;
    let breakfast_items = breakfast_only["items"]
        .as_array()
        .expect("breakfast-filtered items");
    assert_eq!(
        breakfast_items.len(),
        1,
        "the dinner-only meal must drop out of a breakfast filter: {breakfast_only}"
    );
    assert_eq!(breakfast_items[0]["item"]["id"], product_a);
    assert_eq!(breakfast_items[0]["meal_slot"], "breakfast");
    assert_eq!(breakfast_items[0]["last_used_date"], "2026-06-03");
    assert_eq!(quantity_amounts(&breakfast_items[0]), ["100", "150"]);

    let dinner_only = tool_call_ok(
        &router,
        &read.token,
        21,
        "get_last_used_items",
        json!({
            "from_date": "2026-06-01",
            "to_date": "2026-06-03",
            "meal_slot": "dinner",
            "items": items
        }),
    )
    .await;
    let dinner_items = dinner_only["items"]
        .as_array()
        .expect("dinner-filtered items");
    assert_eq!(dinner_items.len(), 2, "{dinner_only}");
    assert!(
        dinner_items
            .iter()
            .all(|item| item["meal_slot"] == "dinner"),
        "dinner filter returned another slot: {dinner_only}"
    );
    let dinner_a = recent_item(&dinner_only, &product_a);
    assert_eq!(dinner_a["last_used_date"], "2026-06-02");
    assert_eq!(dinner_a["quantity"], json!({"amount": "200", "unit": "g"}));
    let dinner_meal = recent_item(&dinner_only, &meal);
    assert_eq!(dinner_meal["last_used_date"], "2026-06-02");

    // An empty item list is an empty result, not an error (read-scope tool).
    let empty = tool_call_ok(
        &router,
        &read.token,
        2,
        "get_last_used_items",
        json!({
            "from_date": "2026-06-01",
            "to_date": "2026-06-03",
            "items": []
        }),
    )
    .await;
    assert_eq!(empty, json!({"items": []}));

    // Unknown refs are filtered, not errors.
    let filtered = tool_call_ok(
        &router,
        &read.token,
        3,
        "get_last_used_items",
        json!({
            "from_date": "2026-06-01",
            "to_date": "2026-06-03",
            "items": [
                {"type": "product", "id": Uuid::new_v4()},
                {"type": "product", "id": product_a}
            ]
        }),
    )
    .await;
    let filtered_items = filtered["items"].as_array().expect("filtered items");
    assert_eq!(filtered_items.len(), 1);
    assert_eq!(filtered_items[0]["item"]["id"], product_a);

    let text = tool_call_err_exact(
        &router,
        &read.token,
        4,
        "get_last_used_items",
        json!({
            "from_date": "2026-06-01",
            "to_date": "2026-06-03",
            "items": [{"type": "recipe", "id": product_a}]
        }),
        "failed to deserialize parameters: unknown variant `recipe`, expected `product` or `meal`",
    )
    .await;
    assert_safe_tool_error_text(&text);

    // Range validation shared with list_recent_items.
    let text = tool_call_err_exact(
        &router,
        &read.token,
        5,
        "get_last_used_items",
        json!({
            "from_date": "2025-01-01",
            "to_date": "2026-01-03",
            "items": [{"type": "product", "id": product_a}]
        }),
        "date range cannot exceed 366 days",
    )
    .await;
    assert_safe_tool_error_text(&text);
    let text = tool_call_err_exact(
        &router,
        &read.token,
        6,
        "get_last_used_items",
        json!({
            "from_date": "2026-06-03",
            "to_date": "2026-06-01",
            "items": [{"type": "product", "id": product_a}]
        }),
        "from_date must be on or before to_date",
    )
    .await;
    assert_safe_tool_error_text(&text);

    // Strict dates.
    let text = tool_call_err_exact(
        &router,
        &read.token,
        7,
        "get_last_used_items",
        json!({
            "from_date": "2026-6-01",
            "to_date": "2026-06-03",
            "items": [{"type": "product", "id": product_a}]
        }),
        "from_date must be a YYYY-MM-DD date",
    )
    .await;
    assert_safe_tool_error_text(&text);
    let text = tool_call_err_exact(
        &router,
        &read.token,
        8,
        "get_last_used_items",
        json!({
            "from_date": "2026-06-01",
            "to_date": "2026-06-31",
            "items": [{"type": "product", "id": product_a}]
        }),
        "to_date must be a YYYY-MM-DD date",
    )
    .await;
    assert_safe_tool_error_text(&text);
}

// ─── L13 ───────────────────────────────────────────────────────────────

#[sqlx::test]
async fn log_date_parsing_is_strict_for_every_new_date_param(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "MCP Strict Date Food", 100).await;
    let log = seed_log(&router, &user, &product, "2026-11-01", 100).await;
    let write = create_mcp_api_key(&router, &user, "MCP strict write", Some("read_write")).await;
    let read = create_mcp_api_key(&router, &user, "MCP strict read", Some("read")).await;
    let profile = profile_id(&router, &user).await;
    let count_before = count_logs_for_user(&pool, &profile).await;
    assert_eq!(count_before, 1);

    let bad_dates = [
        "2026-1-1",
        "2026-02-30",
        "2026/01/01",
        "2026-01-01T00:00:00Z",
        "",
    ];
    let mut call_id = 100_i64;

    for bad_date in bad_dates {
        let mut ad_hoc = ad_hoc_args("2026-11-02", false);
        ad_hoc["log_date"] = json!(bad_date);
        call_id += 1;
        tool_call_err_exact(
            &router,
            &write.token,
            call_id,
            "create_ad_hoc_log",
            ad_hoc,
            "log_date must be a YYYY-MM-DD date",
        )
        .await;

        let mut item = batch_item(&product, "2026-11-02", 100);
        item["log_date"] = json!(bad_date);
        call_id += 1;
        tool_call_err_exact(
            &router,
            &write.token,
            call_id,
            "create_logs_batch",
            json!({"items": [item]}),
            "log_date must be a YYYY-MM-DD date",
        )
        .await;

        call_id += 1;
        tool_call_err_exact(
            &router,
            &write.token,
            call_id,
            "update_log",
            json!({"log_id": log, "log_date": bad_date}),
            "log_date must be a YYYY-MM-DD date",
        )
        .await;

        call_id += 1;
        tool_call_err_exact(
            &router,
            &read.token,
            call_id,
            "list_recent_items",
            json!({"from_date": bad_date, "to_date": "2026-11-02"}),
            "from_date must be a YYYY-MM-DD date",
        )
        .await;

        call_id += 1;
        tool_call_err_exact(
            &router,
            &read.token,
            call_id,
            "list_recent_items",
            json!({"from_date": "2026-11-01", "to_date": bad_date}),
            "to_date must be a YYYY-MM-DD date",
        )
        .await;

        call_id += 1;
        tool_call_err_exact(
            &router,
            &read.token,
            call_id,
            "get_latest_slots",
            json!({"before": bad_date}),
            "before must be a YYYY-MM-DD date",
        )
        .await;

        let items = json!([{"type": "product", "id": product}]);
        call_id += 1;
        tool_call_err_exact(
            &router,
            &read.token,
            call_id,
            "get_last_used_items",
            json!({"from_date": bad_date, "to_date": "2026-11-02", "items": items}),
            "from_date must be a YYYY-MM-DD date",
        )
        .await;

        let items = json!([{"type": "product", "id": product}]);
        call_id += 1;
        tool_call_err_exact(
            &router,
            &read.token,
            call_id,
            "get_last_used_items",
            json!({"from_date": "2026-11-01", "to_date": bad_date, "items": items}),
            "to_date must be a YYYY-MM-DD date",
        )
        .await;
    }

    assert_eq!(count_logs_for_user(&pool, &profile).await, count_before);
}

// ─── L14 ───────────────────────────────────────────────────────────────

#[sqlx::test]
async fn journal_internal_failure_is_a_safe_tool_error(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "MCP Internal Journal", 100).await;
    let log = seed_log(&router, &user, &product, "2026-11-01", 100).await;
    let write = create_mcp_api_key(&router, &user, "MCP internal write", Some("read_write")).await;
    let read = create_mcp_api_key(&router, &user, "MCP internal read", Some("read")).await;
    let profile = profile_id(&router, &user).await;
    let count_before = count_logs_for_user(&pool, &profile).await;

    sqlx::query("ALTER TABLE food_log_nutrients RENAME TO food_log_nutrients_mcp_new_broken")
        .execute(&pool)
        .await
        .expect("rename food_log_nutrients");

    let get_body = send_tool_call(&router, &read.token, 1, "get_log", json!({"log_id": log})).await;
    let create_body = send_tool_call(
        &router,
        &write.token,
        2,
        "create_ad_hoc_log",
        ad_hoc_args("2026-11-02", false),
    )
    .await;

    // Restore before asserting so a failure cannot leave a broken schema.
    sqlx::query("ALTER TABLE food_log_nutrients_mcp_new_broken RENAME TO food_log_nutrients")
        .execute(&pool)
        .await
        .expect("restore food_log_nutrients");

    let text = assert_tool_error_exact(&get_body, "internal service error");
    assert_safe_tool_error_text(&text);
    let text = assert_tool_error_exact(&create_body, "internal service error");
    assert_safe_tool_error_text(&text);
    assert_eq!(count_logs_for_user(&pool, &profile).await, count_before);

    // Positive control: reading works again after the restore.
    let fetched = tool_call_ok(&router, &read.token, 3, "get_log", json!({"log_id": log})).await;
    assert_eq!(fetched["id"], log);
}
