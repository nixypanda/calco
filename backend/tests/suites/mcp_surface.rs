//! Canonical MCP tool-surface tests: the exact `tools/list` sets for both key
//! scopes, schema inventory, read-key write rejection, and dispatch smoke.
//!
//! The name lists below are the single source of truth for every MCP suite;
//! `expected_read_tools()` / `expected_read_write_tools()` keep a rename or a
//! dropped tool pinned in one place.

use axum::Router;
use axum::http::StatusCode;
use serde_json::{Value, json};
use sqlx::PgPool;

use crate::common::mcp::*;
use crate::common::*;

/// Read-scope `tools/list` surface, sorted ASCII: 9 tools.
pub(crate) const READ_TOOL_NAMES: [&str; 9] = [
    "get_daily_summary",
    "get_food",
    "get_last_used_items",
    "get_latest_slots",
    "get_log",
    "list_custom_foods",
    "list_logs",
    "list_recent_items",
    "search_foods",
];

/// Write tools hidden from read keys, sorted ASCII: 8 tools.
pub(crate) const WRITE_TOOL_NAMES: [&str; 8] = [
    "create_ad_hoc_log",
    "create_custom_food",
    "create_log",
    "create_logs_batch",
    "delete_custom_food",
    "delete_log",
    "update_custom_food",
    "update_log",
];

pub(crate) fn expected_read_tools() -> Vec<String> {
    let mut names: Vec<String> = READ_TOOL_NAMES
        .iter()
        .map(|name| (*name).to_owned())
        .collect();
    names.sort();
    names
}

pub(crate) fn expected_read_write_tools() -> Vec<String> {
    let mut names: Vec<String> = READ_TOOL_NAMES
        .iter()
        .chain(WRITE_TOOL_NAMES.iter())
        .map(|name| (*name).to_owned())
        .collect();
    names.sort();
    names
}

// ─── Shared surface helpers ────────────────────────────────────────────

fn schema_property_names_tolerant(tool: &Value) -> Vec<String> {
    let mut names: Vec<String> = tool["inputSchema"]["properties"]
        .as_object()
        .map(|properties| properties.keys().cloned().collect())
        .unwrap_or_default();
    names.sort();
    names
}

fn sorted_required_names(schema: &Value) -> Vec<String> {
    let mut names: Vec<String> = schema["required"]
        .as_array()
        .map(|required| {
            required
                .iter()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default();
    names.sort();
    names
}

fn required_names_tolerant(tool: &Value) -> Vec<String> {
    sorted_required_names(&tool["inputSchema"])
}

/// Recursively true when a schema allows JSON `null`: either a `type` of
/// `"null"`/a type array containing `"null"`, or an `enum` containing `"null"`.
fn schema_mentions_null(value: &Value) -> bool {
    match value {
        Value::Object(object) => {
            let type_allows_null =
                object
                    .get("type")
                    .is_some_and(|schema_type| match schema_type {
                        Value::String(name) => name == "null",
                        Value::Array(names) => {
                            names.iter().any(|name| name.as_str() == Some("null"))
                        }
                        _ => false,
                    });
            let enum_allows_null = object
                .get("enum")
                .and_then(Value::as_array)
                .is_some_and(|values| values.iter().any(|value| value.as_str() == Some("null")));
            type_allows_null || enum_allows_null || object.values().any(schema_mentions_null)
        }
        Value::Array(values) => values.iter().any(schema_mentions_null),
        _ => false,
    }
}

/// Sorted `items[].id` values of a `{items: [...]}` document.
pub(crate) fn sorted_item_ids(value: &Value) -> Vec<String> {
    let mut ids: Vec<String> = value["items"]
        .as_array()
        .unwrap_or_else(|| panic!("missing items array: {value}"))
        .iter()
        .map(|item| {
            item["id"]
                .as_str()
                .unwrap_or_else(|| panic!("missing item id: {item}"))
                .to_owned()
        })
        .collect();
    ids.sort();
    ids
}

/// Counts live custom foods owned by `profile_id` directly in PostgreSQL, so a
/// rejected or partially applied write is visible even if the REST list lies.
pub(crate) async fn count_user_custom_foods(pool: &PgPool, profile_id: &str) -> i64 {
    sqlx::query_scalar(
        "SELECT COUNT(*) FROM products \
         WHERE user_id = $1 AND source = 'USER' AND deleted_at IS NULL",
    )
    .bind(uuid::Uuid::parse_str(profile_id).expect("valid profile id"))
    .fetch_one(pool)
    .await
    .expect("count user custom foods")
}

/// Sorted ids from `GET /api/foods/custom` as the given session.
pub(crate) async fn rest_custom_food_ids(router: &Router, cookie: &str) -> Vec<String> {
    let list: Value = get_json(router, "/api/foods/custom", cookie).await;
    sorted_item_ids(&list)
}

fn assert_read_key_surface(tools: &[Value]) {
    assert_eq!(sorted_tool_names(tools), expected_read_tools());

    let mut unique = sorted_tool_names(tools);
    unique.dedup();
    assert_eq!(unique.len(), tools.len(), "tool names are not unique");

    let names = sorted_tool_names(tools);
    for write_tool in WRITE_TOOL_NAMES {
        assert!(
            !names.iter().any(|name| name == write_tool),
            "read key saw write tool {write_tool}: {names:?}"
        );
    }

    for tool in tools {
        assert_eq!(
            tool["annotations"]["readOnlyHint"], true,
            "read tool is not marked read-only: {tool}"
        );
        assert_ne!(
            tool["annotations"]["destructiveHint"], true,
            "read tool has a destructive hint: {tool}"
        );
        assert!(
            tool["description"]
                .as_str()
                .is_some_and(|description| !description.is_empty()),
            "tool description missing: {tool}"
        );
        assert_eq!(
            tool["inputSchema"]["type"], "object",
            "inputSchema root must be an object: {tool}"
        );
    }
    assert_no_ownership_properties(tools);
}

fn assert_read_write_surface(tools: &[Value]) {
    assert_eq!(sorted_tool_names(tools), expected_read_write_tools());

    let mut unique = sorted_tool_names(tools);
    unique.dedup();
    assert_eq!(unique.len(), tools.len(), "tool names are not unique");

    for tool in tools {
        assert!(
            tool["description"]
                .as_str()
                .is_some_and(|description| !description.is_empty()),
            "tool description missing: {tool}"
        );
        assert_eq!(
            tool["inputSchema"]["type"], "object",
            "inputSchema root must be an object: {tool}"
        );
    }

    for read_tool in READ_TOOL_NAMES {
        let tool = tool_named(tools, read_tool);
        assert_eq!(
            tool["annotations"]["readOnlyHint"], true,
            "{read_tool} must stay read-only: {tool}"
        );
        assert_ne!(
            tool["annotations"]["destructiveHint"], true,
            "{read_tool} must not be destructive: {tool}"
        );
    }

    for write_tool in WRITE_TOOL_NAMES {
        let tool = tool_named(tools, write_tool);
        assert_eq!(
            tool["annotations"]["readOnlyHint"], false,
            "{write_tool} must not be marked read-only: {tool}"
        );
        let expected_destructive = matches!(write_tool, "delete_custom_food" | "delete_log");
        assert_eq!(
            tool["annotations"]["destructiveHint"], expected_destructive,
            "{write_tool} destructive hint mismatch: {tool}"
        );
    }

    assert_no_ownership_properties(tools);
}

// ─── T1 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn tools_list_for_read_key_is_exactly_the_nine_read_tools(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP surface read", Some("read")).await;

    let tools = list_tools(&router, &key.token, 1).await;
    assert_read_key_surface(&tools);
    // Literal pin: the helper derives from READ_TOOL_NAMES, so this catches an
    // accidental edit of the constant itself.
    assert_eq!(
        sorted_tool_names(&tools),
        [
            "get_daily_summary",
            "get_food",
            "get_last_used_items",
            "get_latest_slots",
            "get_log",
            "list_custom_foods",
            "list_logs",
            "list_recent_items",
            "search_foods"
        ]
    );

    // Same set on a 2026-07-28 request (cache hints are pinned in
    // mcp_write_lifecycle; only the tool set belongs here).
    let cache_request = json!({
        "jsonrpc": "2.0",
        "id": 2,
        "method": "tools/list",
        "params": {
            "_meta": {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": {}
            }
        }
    });
    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(cache_request)
            .token(&key.token)
            .protocol_version(Some("2026-07-28"))
            .header("mcp-method", "tools/list"),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    let cached_tools = body["result"]["tools"]
        .as_array()
        .unwrap_or_else(|| panic!("missing tools array: {body}"));
    assert_read_key_surface(cached_tools);
}

// ─── T2 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn tools_list_for_read_write_key_is_exactly_the_seventeen_tools(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP surface write", Some("read_write")).await;

    let tools = list_tools(&router, &key.token, 1).await;
    assert_read_write_surface(&tools);
    assert_eq!(
        sorted_tool_names(&tools),
        [
            "create_ad_hoc_log",
            "create_custom_food",
            "create_log",
            "create_logs_batch",
            "delete_custom_food",
            "delete_log",
            "get_daily_summary",
            "get_food",
            "get_last_used_items",
            "get_latest_slots",
            "get_log",
            "list_custom_foods",
            "list_logs",
            "list_recent_items",
            "search_foods",
            "update_custom_food",
            "update_log"
        ]
    );
}

// ─── T3 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn new_tool_schemas_pin_params_and_hide_ownership_fields(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP surface schema", Some("read_write")).await;

    let tools = list_tools(&router, &key.token, 1).await;
    assert_eq!(tools.len(), 17, "unexpected tool count: {tools:?}");

    let expected: [(&str, &[&str], &[&str]); 11] = [
        ("list_custom_foods", &[], &[]),
        (
            "create_custom_food",
            &["name", "nutrients", "servings"],
            &[
                "brand",
                "categories",
                "default_quantity",
                "default_unit",
                "name",
                "nutrients",
                "servings",
            ],
        ),
        (
            "update_custom_food",
            &["food_id", "name", "nutrients", "servings"],
            &[
                "brand",
                "categories",
                "default_quantity",
                "default_unit",
                "food_id",
                "name",
                "nutrients",
                "servings",
            ],
        ),
        ("delete_custom_food", &["food_id"], &["food_id"]),
        ("get_log", &["log_id"], &["log_id"]),
        (
            "create_ad_hoc_log",
            &["log_date", "name", "nutrients", "quantity"],
            &[
                "brand",
                "device_timezone",
                "log_date",
                "meal_slot",
                "name",
                "notes",
                "nutrients",
                "quantity",
            ],
        ),
        ("create_logs_batch", &["items"], &["items"]),
        (
            "update_log",
            &["log_id"],
            &[
                "device_timezone",
                "item",
                "log_date",
                "log_id",
                "meal_slot",
                "notes",
                "quantity",
            ],
        ),
        (
            "list_recent_items",
            &["from_date", "to_date"],
            &["from_date", "meal_slot", "to_date"],
        ),
        (
            "get_latest_slots",
            &["before"],
            &["before", "lookback_days"],
        ),
        (
            "get_last_used_items",
            &["from_date", "items", "to_date"],
            &["from_date", "items", "meal_slot", "to_date"],
        ),
    ];

    for (name, required, properties) in expected {
        let tool = tool_named(&tools, name);
        assert_eq!(
            required_names_tolerant(tool),
            required,
            "{name} required params drifted: {tool}"
        );
        assert_eq!(
            schema_property_names_tolerant(tool),
            properties,
            "{name} root properties drifted: {tool}"
        );
    }

    // create_custom_food must not accept an id (that is the update shape).
    let create_food = tool_named(&tools, "create_custom_food");
    assert!(
        !schema_property_names_tolerant(create_food)
            .iter()
            .any(|name| name == "food_id"),
        "create_custom_food must not take food_id: {create_food}"
    );

    // update_custom_food flattens the REST body; no nested `food` object.
    let update_food = tool_named(&tools, "update_custom_food");
    assert!(
        !schema_property_names_tolerant(update_food)
            .iter()
            .any(|name| name == "food"),
        "update_custom_food must not nest the body under `food`: {update_food}"
    );

    // create_ad_hoc_log takes name/brand, not an item reference.
    let ad_hoc = tool_named(&tools, "create_ad_hoc_log");
    let ad_hoc_properties = &ad_hoc["inputSchema"]["properties"];
    assert!(
        ad_hoc_properties.get("item").is_none(),
        "create_ad_hoc_log must not take an item ref: {ad_hoc}"
    );
    assert_eq!(
        ad_hoc_properties["quantity"]["$ref"], "#/$defs/LogQuantityParam",
        "unexpected ad-hoc quantity schema: {ad_hoc}"
    );
    assert_eq!(
        ad_hoc_properties["nutrients"]["items"]["$ref"], "#/$defs/NutrientSnapshotParam",
        "unexpected ad-hoc nutrients schema: {ad_hoc}"
    );
    let description = ad_hoc["description"]
        .as_str()
        .expect("create_ad_hoc_log description");
    for nutrient_code in ["ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G"] {
        assert!(
            description.contains(nutrient_code),
            "create_ad_hoc_log description must name {nutrient_code}: {description:?}"
        );
    }

    // create_logs_batch bounds and item ref.
    let batch = tool_named(&tools, "create_logs_batch");
    let batch_items = &batch["inputSchema"]["properties"]["items"];
    assert_eq!(
        batch_items["type"], "array",
        "unexpected batch items: {batch}"
    );
    assert_eq!(
        batch_items["minItems"], 1,
        "unexpected batch minItems: {batch}"
    );
    assert_eq!(
        batch_items["maxItems"], 50,
        "unexpected batch maxItems: {batch}"
    );
    assert_eq!(
        batch_items["items"]["$ref"], "#/$defs/BatchLogItemParam",
        "unexpected batch item ref: {batch}"
    );

    // get_last_used_items uses the same tagged item enum as create_log.
    let last_used = tool_named(&tools, "get_last_used_items");
    assert_eq!(
        last_used["inputSchema"]["properties"]["items"]["items"]["$ref"], "#/$defs/LogItemParam",
        "unexpected last-used item ref: {last_used}"
    );

    // get_latest_slots.lookback_days is an optional integer.
    let latest_slots = tool_named(&tools, "get_latest_slots");
    let lookback_type = latest_slots["inputSchema"]["properties"]["lookback_days"]["type"]
        .as_array()
        .unwrap_or_else(|| panic!("lookback_days must be a nullable type array: {latest_slots}"));
    assert!(
        lookback_type.iter().any(|name| name == "integer"),
        "lookback_days must be an integer: {latest_slots}"
    );
    assert!(
        lookback_type.iter().any(|name| name == "null"),
        "lookback_days must be nullable: {latest_slots}"
    );

    // update_log: the Patch<T> contract must be visible on the wire.
    let update_log = tool_named(&tools, "update_log");
    let update_properties = &update_log["inputSchema"]["properties"];
    let meal_slot = &update_properties["meal_slot"];
    assert!(
        schema_mentions_null(meal_slot),
        "meal_slot must allow null (clear): {update_log}"
    );
    let meal_slot_any_of = meal_slot["anyOf"]
        .as_array()
        .unwrap_or_else(|| panic!("meal_slot must expose anyOf: {update_log}"));
    assert!(
        meal_slot_any_of
            .iter()
            .any(|branch| branch.get("type") == Some(&json!("null"))),
        "meal_slot anyOf must contain a null branch: {update_log}"
    );
    assert!(
        meal_slot_any_of.iter().any(|branch| {
            branch.get("$ref").and_then(Value::as_str) == Some("#/$defs/MealSlotParam")
        }),
        "meal_slot anyOf must reference MealSlotParam: {update_log}"
    );
    assert_eq!(
        update_log["inputSchema"]["$defs"]["MealSlotParam"]["enum"],
        json!(["breakfast", "lunch", "dinner", "snack", "late_night_snack"]),
        "unexpected MealSlotParam enum: {update_log}"
    );
    for field in ["notes", "device_timezone", "log_date"] {
        assert_eq!(
            update_properties[field]["type"],
            json!(["string", "null"]),
            "{field} must be a nullable string: {update_log}"
        );
        assert!(
            schema_mentions_null(&update_properties[field]),
            "{field} must allow null: {update_log}"
        );
    }
    let defs = update_log["inputSchema"]["$defs"]
        .as_object()
        .unwrap_or_else(|| panic!("missing $defs: {update_log}"));
    assert!(
        !defs.keys().any(|name| name.contains("Patch")),
        "the internal Patch type must not leak into the schema: {defs:?}"
    );

    // Batch item shape: no idempotency_key, and the documented required trio.
    let batch_item = &batch["inputSchema"]["$defs"]["BatchLogItemParam"];
    assert_eq!(
        sorted_required_names(batch_item),
        ["item", "log_date", "quantity"],
        "BatchLogItemParam required drifted: {batch_item}"
    );
    let batch_item_properties: Vec<String> = batch_item["properties"]
        .as_object()
        .expect("BatchLogItemParam properties")
        .keys()
        .cloned()
        .collect();
    assert_eq!(
        batch_item_properties,
        [
            "device_timezone",
            "item",
            "log_date",
            "meal_slot",
            "notes",
            "quantity"
        ],
        "BatchLogItemParam must not accept idempotency_key: {batch_item}"
    );

    let nutrient_snapshot = &ad_hoc["inputSchema"]["$defs"]["NutrientSnapshotParam"];
    assert_eq!(
        sorted_required_names(nutrient_snapshot),
        ["amount", "code", "unit"],
        "NutrientSnapshotParam required drifted"
    );
    assert_eq!(
        sorted_required_names(&create_food["inputSchema"]["$defs"]["CreateProductNutrientDto"]),
        ["amount_per_100g", "code"],
        "CreateProductNutrientDto required drifted"
    );
    assert_eq!(
        sorted_required_names(&create_food["inputSchema"]["$defs"]["CreateProductServingDto"]),
        ["grams_per_unit", "unit"],
        "CreateProductServingDto required drifted"
    );
}

// ─── T4 ────────────────────────────────────────────────────────────────

fn scope_probe_food_body(name: &str, energy: i64) -> Value {
    json!({
        "name": name,
        "brand": "Scope Probe Brand",
        "categories": ["mcp-tests"],
        "default_quantity": 100,
        "default_unit": "g",
        "nutrients": [
            {"code": "ENERGY_KCAL", "amount_per_100g": energy},
            {"code": "PROTEIN_G", "amount_per_100g": 10},
            {"code": "CARBS_G", "amount_per_100g": 20},
            {"code": "FAT_G", "amount_per_100g": 5}
        ],
        "servings": [{"unit": "serving", "grams_per_unit": 50}]
    })
}

fn scope_probe_ad_hoc_body() -> Value {
    json!({
        "log_date": "2026-11-21",
        "meal_slot": "dinner",
        "device_timezone": "Asia/Kolkata",
        "name": "Scope Probe Ad Hoc",
        "quantity": {"amount": 100, "unit": "g"},
        "nutrients": [
            {"code": "ENERGY_KCAL", "amount": 100, "unit": "kcal"},
            {"code": "PROTEIN_G", "amount": 10, "unit": "g"},
            {"code": "CARBS_G", "amount": 20, "unit": "g"},
            {"code": "FAT_G", "amount": 5, "unit": "g"}
        ]
    })
}

#[sqlx::test]
async fn read_key_is_rejected_by_every_write_tool_without_mutating_state(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let read_key = create_mcp_api_key(&router, &user, "MCP scope probe read", Some("read")).await;
    let profile = profile_id(&router, &user).await;

    let food = seed_product(&router, &user, "MCP Scope Probe Food", 100).await;
    let log = seed_log(&router, &user, &food, "2026-11-20", 100).await;

    let logs_before = count_logs_for_user(&pool, &profile).await;
    let foods_before = count_user_custom_foods(&pool, &profile).await;
    assert_eq!(logs_before, 1);
    assert_eq!(foods_before, 1);

    let mut update_food_body = scope_probe_food_body("Scope Probe Food v2", 200);
    update_food_body["food_id"] = json!(food);

    let cases = [
        (
            "create_custom_food",
            scope_probe_food_body("Scope Probe Food", 100),
        ),
        ("update_custom_food", update_food_body),
        ("delete_custom_food", json!({"food_id": food})),
        ("create_ad_hoc_log", scope_probe_ad_hoc_body()),
        // An empty batch must hit the scope check before batch-length
        // validation, so the scope error wins.
        ("create_logs_batch", json!({"items": []})),
        ("update_log", json!({"log_id": log, "notes": "nope"})),
        (
            "create_log",
            json!({
                "log_date": "2026-11-22",
                "item": {"type": "product", "id": food},
                "quantity": {"amount": 100, "unit": "g"}
            }),
        ),
        // Deserialize-valid but domain-invalid: the scope check must win over
        // `parse_strict_date` (write_user runs before any domain validation).
        (
            "create_log",
            json!({
                "log_date": "2026-1-1",
                "item": {"type": "product", "id": food},
                "quantity": {"amount": 100, "unit": "g"}
            }),
        ),
        // Same pin for the numeric validation branch.
        (
            "create_log",
            json!({
                "log_date": "2026-11-23",
                "item": {"type": "product", "id": food},
                "quantity": {"amount": 0, "unit": "g"}
            }),
        ),
        ("delete_log", json!({"log_id": log})),
    ];

    for (index, (name, arguments)) in cases.into_iter().enumerate() {
        let text = tool_call_err_exact(
            &router,
            &read_key.token,
            100 + index as i64,
            name,
            arguments,
            "read_write API key scope required",
        )
        .await;
        assert_safe_tool_error_text(&text);
        assert!(
            !text.contains(&food) && !text.contains(&log),
            "{name} scope error leaked a seeded id: {text:?}"
        );
    }

    assert_eq!(count_logs_for_user(&pool, &profile).await, logs_before);
    assert_eq!(count_user_custom_foods(&pool, &profile).await, foods_before);

    // The seeded rows still exist and are readable by the owner over REST.
    let fetched: Value = get_json(&router, &format!("/api/logs/{log}"), &user).await;
    assert_eq!(fetched["id"], log);
    let ids = rest_custom_food_ids(&router, &user).await;
    assert!(
        ids.iter().any(|id| id == &food),
        "seeded food vanished: {ids:?}"
    );
}

// ─── T5 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn read_write_key_dispatches_every_registered_tool(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP dispatch write", Some("read_write")).await;

    for (index, name) in expected_read_write_tools().into_iter().enumerate() {
        let body = send_tool_call(&router, &key.token, 100 + index as i64, &name, json!({})).await;
        assert!(
            body.get("error").is_none(),
            "{name} is listed but not routable: {body}"
        );

        if name == "list_custom_foods" {
            assert_eq!(
                body["result"]["isError"], false,
                "list_custom_foods must succeed with empty arguments: {body}"
            );
            continue;
        }

        let text = assert_tool_error(&body, "failed to deserialize parameters:");
        assert_safe_tool_error_text(&text);
        assert_ne!(text, "read_write API key scope required", "{name}: {text}");
        assert_ne!(text, "tool not found", "{name}: {text}");
    }
}
