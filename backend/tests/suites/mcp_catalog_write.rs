//! MCP custom-food catalog tools: `create_custom_food`, `update_custom_food`,
//! `delete_custom_food`, and `list_custom_foods`.

use axum::http::StatusCode;
use chrono::{DateTime, Utc};
use serde_json::{Value, json};
use sqlx::PgPool;
use uuid::Uuid;

use crate::common::mcp::*;
use crate::common::*;
use crate::suites::mcp_surface::{count_user_custom_foods, rest_custom_food_ids, sorted_item_ids};

/// Canonical create body shared by the catalog tests.
fn custom_food_body(name: &str, energy: i64) -> Value {
    json!({
        "name": name,
        "brand": "MCP Brand",
        "categories": ["mcp-tests", "breakfast"],
        "default_quantity": 1,
        "default_unit": "serving",
        "nutrients": [
            {"code": "ENERGY_KCAL", "amount_per_100g": energy},
            {"code": "PROTEIN_G", "amount_per_100g": 9},
            {"code": "CARBS_G", "amount_per_100g": 60},
            {"code": "FAT_G", "amount_per_100g": 15}
        ],
        "servings": [{"unit": "serving", "grams_per_unit": 50}]
    })
}

/// Canonicalizes a product document built by a different code path: rounds
/// timestamps, normalizes decimal strings, and sorts the unordered child
/// arrays (`nutrients` and `allowed_units` have no SQL `ORDER BY`).
fn product_parity(value: &Value) -> Value {
    let mut value = value.clone();
    normalize_timestamps(&mut value);
    normalize_decimal_amounts(&mut value);
    sort_coded_arrays(&mut value);
    value
}

/// [`product_parity`] for documents whose timestamps cannot match: an
/// in-memory create/update response carries the client clock while the
/// re-read row carries `now()` from PostgreSQL, so timestamps are dropped
/// after being shape-checked separately.
fn product_content_parity(value: &Value) -> Value {
    let mut value = product_parity(value);
    remove_timestamps(&mut value);
    value
}

fn sort_coded_arrays(value: &mut Value) {
    match value {
        Value::Object(object) => {
            for key in ["nutrients", "allowed_units"] {
                if let Some(Value::Array(items)) = object.get_mut(key) {
                    items.sort_by_key(|item| item["code"].as_str().unwrap_or_default().to_owned());
                }
            }
            for inner in object.values_mut() {
                sort_coded_arrays(inner);
            }
        }
        Value::Array(values) => {
            for inner in values {
                sort_coded_arrays(inner);
            }
        }
        _ => {}
    }
}

fn remove_timestamps(value: &mut Value) {
    match value {
        Value::Object(object) => {
            object.remove("created_at");
            object.remove("updated_at");
            for inner in object.values_mut() {
                remove_timestamps(inner);
            }
        }
        Value::Array(values) => {
            for inner in values {
                remove_timestamps(inner);
            }
        }
        _ => {}
    }
}

fn assert_rfc3339(value: &Value, field: &str) -> DateTime<Utc> {
    let text = value
        .as_str()
        .unwrap_or_else(|| panic!("{field} must be a string: {value}"));
    DateTime::parse_from_rfc3339(text)
        .unwrap_or_else(|error| panic!("{field} is not RFC 3339 ({error}): {text:?}"))
        .with_timezone(&Utc)
}

fn sorted_codes(value: &Value) -> Vec<String> {
    let mut codes: Vec<String> = value
        .as_array()
        .unwrap_or_else(|| panic!("expected an array: {value}"))
        .iter()
        .map(|item| {
            item["code"]
                .as_str()
                .unwrap_or_else(|| panic!("missing code: {item}"))
                .to_owned()
        })
        .collect();
    codes.sort();
    codes
}

/// Product nutrients use `amount_per_100g`, unlike food-log snapshots.
fn nutrient_amount_per_100g(nutrients: &Value, code: &str) -> String {
    nutrients
        .as_array()
        .unwrap_or_else(|| panic!("nutrients must be an array: {nutrients}"))
        .iter()
        .find(|nutrient| nutrient["code"] == code)
        .unwrap_or_else(|| panic!("{code} missing: {nutrients}"))["amount_per_100g"]
        .as_str()
        .unwrap_or_else(|| panic!("{code} amount_per_100g is not a string: {nutrients}"))
        .to_owned()
}

// ─── C1 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn create_custom_food_returns_full_detail_and_matches_rest(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let write = create_mcp_api_key(&router, &user, "MCP catalog create", Some("read_write")).await;
    let profile = profile_id(&router, &user).await;
    let foods_before = count_user_custom_foods(&pool, &profile).await;
    assert_eq!(foods_before, 0);

    let created = tool_call_ok(
        &router,
        &write.token,
        1,
        "create_custom_food",
        custom_food_body("MCP Overnight Oats", 450),
    )
    .await;
    let id = created["id"]
        .as_str()
        .unwrap_or_else(|| panic!("missing created id: {created}"))
        .to_owned();
    Uuid::parse_str(&id).expect("created id must be a UUID");

    assert_eq!(created["source"], "USER");
    assert_eq!(created["visibility"], "global");
    assert_eq!(created["source_id"], Value::Null);
    assert_eq!(created["barcode"], Value::Null);
    assert_eq!(created["name"], "MCP Overnight Oats");
    assert_eq!(created["brand"], "MCP Brand");
    assert_eq!(created["categories"], json!(["mcp-tests", "breakfast"]));
    assert_eq!(created["default_quantity"], "1");
    assert_eq!(created["default_unit"], "serving");
    assert_eq!(
        created["servings"],
        json!([{"unit": "serving", "grams_per_unit": "50"}])
    );

    let nutrients = created["nutrients"].as_array().expect("nutrients array");
    assert_eq!(nutrients.len(), 4);
    assert_eq!(
        nutrient_amount_per_100g(&created["nutrients"], "ENERGY_KCAL"),
        "450"
    );
    assert_eq!(
        nutrient_amount_per_100g(&created["nutrients"], "PROTEIN_G"),
        "9"
    );
    assert_eq!(
        nutrient_amount_per_100g(&created["nutrients"], "CARBS_G"),
        "60"
    );
    assert_eq!(
        nutrient_amount_per_100g(&created["nutrients"], "FAT_G"),
        "15"
    );
    assert_eq!(
        created["nutrition_summary"]["per_100g"],
        json!({
            "energy_kcal": "450",
            "protein_g": "9",
            "carbs_g": "60",
            "fat_g": "15",
            "fiber_g": null
        })
    );

    let allowed_units = created["allowed_units"].as_array().expect("allowed_units");
    assert!(!allowed_units.is_empty(), "allowed_units must not be empty");
    assert_eq!(
        sorted_codes(&created["allowed_units"]),
        ["g", "kg", "mg", "serving", "ug"]
    );
    for unit in allowed_units {
        assert!(
            unit["name"].as_str().is_some_and(|name| !name.is_empty()),
            "unit name missing: {unit}"
        );
        assert!(
            unit["kind"].as_str().is_some_and(|kind| !kind.is_empty()),
            "unit kind missing: {unit}"
        );
    }

    assert_rfc3339(&created["created_at"], "created_at");
    assert_rfc3339(&created["updated_at"], "updated_at");

    let detail: Value = get_json(&router, &format!("/api/foods/{id}"), &user).await;
    assert_eq!(
        product_content_parity(&created),
        product_content_parity(&detail),
        "MCP create_custom_food must return the REST detail shape"
    );

    assert_eq!(count_user_custom_foods(&pool, &profile).await, 1);
}

// ─── C2 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn custom_food_create_list_update_delete_roundtrip(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let write =
        create_mcp_api_key(&router, &user, "MCP catalog roundtrip", Some("read_write")).await;
    let read = create_mcp_api_key(&router, &user, "MCP catalog roundtrip read", Some("read")).await;
    let profile = profile_id(&router, &user).await;

    let created = tool_call_ok(
        &router,
        &write.token,
        1,
        "create_custom_food",
        custom_food_body("MCP Overnight Oats", 450),
    )
    .await;
    let id = created["id"].as_str().expect("created id").to_owned();

    // 1. list_custom_foods matches REST and contains the new food.
    let listed = tool_call_ok(&router, &read.token, 2, "list_custom_foods", json!({})).await;
    assert_eq!(
        listed
            .as_object()
            .expect("list response object")
            .keys()
            .collect::<Vec<_>>(),
        ["items"]
    );
    let rest_list: Value = get_json(&router, "/api/foods/custom", &user).await;
    assert_eq!(
        product_parity(&listed),
        product_parity(&rest_list),
        "list_custom_foods must match GET /api/foods/custom"
    );
    assert!(
        sorted_item_ids(&listed)
            .iter()
            .any(|listed_id| listed_id == &id),
        "new food missing from list_custom_foods: {listed}"
    );

    // 2. Replace via update_custom_food. `piece` is a configured unit (unlike
    // an arbitrary serving label), so allowed_units can report it.
    let update_body = json!({
        "food_id": id,
        "name": "MCP Overnight Oats v2",
        "brand": "MCP Brand 2",
        "categories": ["mcp-tests"],
        "default_quantity": 2,
        "default_unit": "piece",
        "nutrients": [
            {"code": "ENERGY_KCAL", "amount_per_100g": 999},
            {"code": "PROTEIN_G", "amount_per_100g": 9},
            {"code": "CARBS_G", "amount_per_100g": 60},
            {"code": "FAT_G", "amount_per_100g": 15}
        ],
        "servings": [{"unit": "piece", "grams_per_unit": 40}]
    });
    let updated = tool_call_ok(&router, &write.token, 3, "update_custom_food", update_body).await;
    assert_eq!(updated["name"], "MCP Overnight Oats v2");
    assert_eq!(updated["brand"], "MCP Brand 2");
    assert_eq!(updated["default_quantity"], "2");
    assert_eq!(updated["default_unit"], "piece");
    assert_eq!(
        nutrient_amount_per_100g(&updated["nutrients"], "ENERGY_KCAL"),
        "999"
    );
    assert_eq!(
        sorted_codes(&updated["allowed_units"]),
        ["g", "kg", "mg", "piece", "ug"],
        "stale `serving` survived the replace: {updated}"
    );
    let created_at = assert_rfc3339(&updated["created_at"], "created_at");
    let updated_at = assert_rfc3339(&updated["updated_at"], "updated_at");
    assert!(
        updated_at > created_at,
        "update_custom_food must advance updated_at: {updated}"
    );

    // 3. get_food reads the persisted row, not an echo of the request. Full
    // parity (including timestamps) is possible because the update response
    // carries the same `updated_at` the repository persists.
    let detail = tool_call_ok(&router, &read.token, 4, "get_food", json!({"food_id": id})).await;
    assert_eq!(
        product_parity(&updated),
        product_parity(&detail),
        "get_food must return the persisted update"
    );
    assert_eq!(
        nutrient_amount_per_100g(&detail["nutrients"], "ENERGY_KCAL"),
        "999"
    );

    // 4. PUT is replace, not merge: omitted brand/categories/default clear.
    let replaced = tool_call_ok(
        &router,
        &write.token,
        5,
        "update_custom_food",
        json!({
            "food_id": id,
            "name": "MCP Overnight Oats v3",
            "nutrients": [
                {"code": "ENERGY_KCAL", "amount_per_100g": 800},
                {"code": "PROTEIN_G", "amount_per_100g": 9},
                {"code": "CARBS_G", "amount_per_100g": 60},
                {"code": "FAT_G", "amount_per_100g": 15}
            ],
            "servings": [{"unit": "serving", "grams_per_unit": 50}]
        }),
    )
    .await;
    assert_eq!(replaced["brand"], Value::Null);
    assert_eq!(replaced["categories"], json!([]));
    assert_eq!(replaced["default_quantity"], Value::Null);
    assert_eq!(replaced["default_unit"], Value::Null);

    // …and the replace is actually persisted, not only echoed in the response.
    let replaced_detail =
        tool_call_ok(&router, &read.token, 10, "get_food", json!({"food_id": id})).await;
    assert_eq!(
        product_parity(&replaced),
        product_parity(&replaced_detail),
        "omitted fields must be cleared in the stored row too"
    );
    assert_eq!(replaced_detail["name"], "MCP Overnight Oats v3");
    assert_eq!(replaced_detail["brand"], Value::Null);
    assert_eq!(replaced_detail["categories"], json!([]));

    // 5. Delete returns exactly the documented wire shape.
    let deleted = tool_call_ok(
        &router,
        &write.token,
        6,
        "delete_custom_food",
        json!({"food_id": id}),
    )
    .await;
    assert_eq!(deleted, json!({"deleted": true}));

    // 6. Gone from REST, MCP list, and REST list.
    let (status, _) = get_status(&router, &format!("/api/foods/{id}"), &user).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    let listed_after = tool_call_ok(&router, &read.token, 7, "list_custom_foods", json!({})).await;
    assert!(
        !sorted_item_ids(&listed_after).contains(&id),
        "deleted food still listed by MCP: {listed_after}"
    );
    assert!(
        !rest_custom_food_ids(&router, &user).await.contains(&id),
        "deleted food still listed by REST"
    );
    assert_eq!(count_user_custom_foods(&pool, &profile).await, 0);

    // 7. Deleting or reading it again reports the collapsed not-found text.
    let text = tool_call_err_exact(
        &router,
        &write.token,
        8,
        "delete_custom_food",
        json!({"food_id": id}),
        "food not found",
    )
    .await;
    assert_safe_tool_error_text(&text);
    let text = tool_call_err_exact(
        &router,
        &read.token,
        9,
        "get_food",
        json!({"food_id": id}),
        "food not found",
    )
    .await;
    assert_safe_tool_error_text(&text);
}

// ─── C3 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn custom_food_update_and_delete_are_creator_only(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (admin, user_a) = bootstrap_and_user(&router).await;
    let user_b = create_user_session(&router, &admin, "mcp-catalog-user-b", "testpassword").await;
    let write_a = create_mcp_api_key(&router, &user_a, "MCP catalog A", Some("read_write")).await;
    let write_b = create_mcp_api_key(&router, &user_b, "MCP catalog B", Some("read_write")).await;
    let read_b = create_mcp_api_key(&router, &user_b, "MCP catalog B read", Some("read")).await;

    let created = tool_call_ok(
        &router,
        &write_a.token,
        1,
        "create_custom_food",
        custom_food_body("MCP Overnight Oats", 450),
    )
    .await;
    let food = created["id"].as_str().expect("created id").to_owned();

    // B cannot update A's food and must not learn the id.
    let mut foreign_update = custom_food_body("Stolen Food", 999);
    foreign_update["food_id"] = json!(food);
    let update_text = tool_call_err_exact(
        &router,
        &write_b.token,
        2,
        "update_custom_food",
        foreign_update.clone(),
        "food not found",
    )
    .await;
    assert_safe_tool_error_text(&update_text);
    assert!(
        !update_text.contains(&food),
        "foreign update leaked A's food id: {update_text:?}"
    );

    let delete_text = tool_call_err_exact(
        &router,
        &write_b.token,
        3,
        "delete_custom_food",
        json!({"food_id": food}),
        "food not found",
    )
    .await;
    assert_safe_tool_error_text(&delete_text);
    assert!(
        !delete_text.contains(&food),
        "foreign delete leaked A's food id: {delete_text:?}"
    );

    // Anti-enumeration: a random UUID produces byte-identical text.
    let random = Uuid::new_v4();
    let mut random_update = custom_food_body("Stolen Food", 999);
    random_update["food_id"] = json!(random);
    let random_update_text = tool_call_err_exact(
        &router,
        &write_b.token,
        4,
        "update_custom_food",
        random_update,
        "food not found",
    )
    .await;
    assert_eq!(
        random_update_text, update_text,
        "foreign and unknown update ids must be indistinguishable"
    );
    let random_delete_text = tool_call_err_exact(
        &router,
        &write_b.token,
        5,
        "delete_custom_food",
        json!({"food_id": random}),
        "food not found",
    )
    .await;
    assert_eq!(
        random_delete_text, delete_text,
        "foreign and unknown delete ids must be indistinguishable"
    );

    // A's food is untouched.
    let detail: Value = get_json(&router, &format!("/api/foods/{food}"), &user_a).await;
    assert_eq!(detail["name"], "MCP Overnight Oats");
    assert_eq!(detail["brand"], "MCP Brand");
    assert_eq!(
        nutrient_amount_per_100g(&detail["nutrients"], "ENERGY_KCAL"),
        "450"
    );

    // Custom foods are globally visible; only mutation is creator-only.
    let b_list = tool_call_ok(&router, &read_b.token, 6, "list_custom_foods", json!({})).await;
    assert!(
        sorted_item_ids(&b_list).iter().any(|id| id == &food),
        "A's food must stay visible to B: {b_list}"
    );
}

// ─── C4 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn custom_food_validation_errors_pass_through_and_write_nothing(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let write = create_mcp_api_key(&router, &user, "MCP catalog invalid", Some("read_write")).await;
    let profile = profile_id(&router, &user).await;

    let base = custom_food_body("MCP Overnight Oats", 450);

    let mut missing_fat = base.clone();
    missing_fat["nutrients"]
        .as_array_mut()
        .expect("nutrients")
        .retain(|nutrient| nutrient["code"] != "FAT_G");

    let mut duplicate_fat = base.clone();
    let fat = duplicate_fat["nutrients"].as_array().expect("nutrients")[3].clone();
    duplicate_fat["nutrients"]
        .as_array_mut()
        .expect("nutrients")
        .push(fat);

    let mut unknown_code = base.clone();
    unknown_code["nutrients"][2]["code"] = json!("NOPE");

    let mut negative_amount = base.clone();
    negative_amount["nutrients"][0]["amount_per_100g"] = json!(-1);

    let mut blank_name = base.clone();
    blank_name["name"] = json!("   ");

    let mut missing_name = base.clone();
    missing_name.as_object_mut().expect("object").remove("name");

    let mut no_servings = base.clone();
    no_servings["servings"] = json!([]);

    let mut half_default = base.clone();
    half_default
        .as_object_mut()
        .expect("object")
        .remove("default_unit");

    let mut zero_serving = base.clone();
    zero_serving["servings"] = json!([{"unit": "serving", "grams_per_unit": 0}]);

    let cases = [
        (
            "missing FAT_G",
            missing_fat,
            "custom food is missing required nutrient(s): FAT_G",
        ),
        (
            "duplicate FAT_G",
            duplicate_fat,
            "duplicate nutrient code: FAT_G",
        ),
        ("unknown code", unknown_code, "unknown nutrient code: NOPE"),
        (
            "negative amount",
            negative_amount,
            "nutrient amount must be non-negative",
        ),
        ("blank name", blank_name, "food name is required"),
        (
            "missing name",
            missing_name,
            "failed to deserialize parameters: missing field `name`",
        ),
        (
            "serving not configured",
            no_servings,
            "default portion must be grams or use a configured serving unit: serving",
        ),
        (
            "half default portion",
            half_default,
            "default quantity and default unit must be provided together",
        ),
        (
            "zero grams per unit",
            zero_serving,
            "serving grams per unit must be positive",
        ),
    ];

    for (index, (label, body, expected)) in cases.into_iter().enumerate() {
        let before = count_user_custom_foods(&pool, &profile).await;
        let text = tool_call_err_exact(
            &router,
            &write.token,
            100 + index as i64,
            "create_custom_food",
            body,
            expected,
        )
        .await;
        assert_safe_tool_error_text(&text);
        assert_eq!(
            count_user_custom_foods(&pool, &profile).await,
            before,
            "invalid create_custom_food case {label} wrote a row"
        );
    }

    assert_eq!(count_user_custom_foods(&pool, &profile).await, 0);
}

// ─── C5 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn delete_custom_food_rejects_external_and_unknown_ids(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let write =
        create_mcp_api_key(&router, &user, "MCP catalog external", Some("read_write")).await;
    let read = create_mcp_api_key(&router, &user, "MCP catalog external read", Some("read")).await;

    // Globally visible external product, inserted by SQL exactly as
    // `mcp_lifecycle::search_foods_custom_scope_and_default_scope_match_rest`.
    let external_id: Uuid = sqlx::query_scalar(
        r#"
        INSERT INTO products (source, source_id, visibility, name, brand, barcode, categories)
        VALUES ('OFF', $1, 'global', $2, $3, $4, $5)
        RETURNING id
        "#,
    )
    .bind("mcp-catalog-probe-external")
    .bind("MCPCatalogProbe External")
    .bind(Option::<&str>::None)
    .bind(Option::<&str>::None)
    .bind(Vec::<String>::new())
    .fetch_one(&pool)
    .await
    .expect("insert external catalog probe");
    let external = external_id.to_string();

    // The custom-food listing only contains USER-source custom foods.
    let listed = tool_call_ok(&router, &read.token, 4, "list_custom_foods", json!({})).await;
    assert!(
        !sorted_item_ids(&listed).contains(&external),
        "external products must not appear in list_custom_foods: {listed}"
    );

    let delete_text = tool_call_err_exact(
        &router,
        &write.token,
        1,
        "delete_custom_food",
        json!({"food_id": external}),
        "food not found",
    )
    .await;
    assert_safe_tool_error_text(&delete_text);
    assert!(
        !delete_text.contains(&external),
        "external delete leaked the id: {delete_text:?}"
    );

    // The shared catalog row survives.
    let detail: Value = get_json(&router, &format!("/api/foods/{external}"), &user).await;
    assert_eq!(detail["name"], "MCPCatalogProbe External");
    assert_eq!(detail["source"], "OFF");

    let random_text = tool_call_err_exact(
        &router,
        &write.token,
        2,
        "delete_custom_food",
        json!({"food_id": Uuid::new_v4()}),
        "food not found",
    )
    .await;
    assert_eq!(
        random_text, delete_text,
        "external and unknown delete ids must be indistinguishable"
    );

    let mut external_update = custom_food_body("Stolen External", 999);
    external_update["food_id"] = json!(external);
    let update_text = tool_call_err_exact(
        &router,
        &write.token,
        3,
        "update_custom_food",
        external_update,
        "food not found",
    )
    .await;
    assert_eq!(
        update_text, delete_text,
        "external update must collapse to the same not-found text"
    );

    // Still readable and unchanged after the rejected mutations.
    let detail: Value = get_json(&router, &format!("/api/foods/{external}"), &user).await;
    assert_eq!(detail["name"], "MCPCatalogProbe External");
}

// ─── C6 ────────────────────────────────────────────────────────────────

#[sqlx::test]
async fn catalog_internal_failure_is_a_safe_tool_error(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let write =
        create_mcp_api_key(&router, &user, "MCP catalog internal", Some("read_write")).await;
    let read = create_mcp_api_key(&router, &user, "MCP catalog internal read", Some("read")).await;
    let profile = profile_id(&router, &user).await;
    let _seed = seed_product(&router, &user, "MCP Catalog Seed", 100).await;
    let foods_before = count_user_custom_foods(&pool, &profile).await;
    assert_eq!(foods_before, 1);

    sqlx::query("ALTER TABLE product_servings RENAME TO product_servings_mcp_broken")
        .execute(&pool)
        .await
        .expect("rename product_servings");

    let list_body = send_tool_call(&router, &read.token, 1, "list_custom_foods", json!({})).await;
    let create_body = send_tool_call(
        &router,
        &write.token,
        2,
        "create_custom_food",
        custom_food_body("MCP Broken Food", 100),
    )
    .await;

    // Restore before asserting so a failure cannot leak a broken schema into
    // the next test database.
    sqlx::query("ALTER TABLE product_servings_mcp_broken RENAME TO product_servings")
        .execute(&pool)
        .await
        .expect("restore product_servings");

    let text = assert_tool_error_exact(&list_body, "internal service error");
    assert_safe_tool_error_text(&text);
    let text = assert_tool_error_exact(&create_body, "internal service error");
    assert_safe_tool_error_text(&text);
    assert_eq!(count_user_custom_foods(&pool, &profile).await, foods_before);

    // Positive control: the same tools work after the restore.
    let listed = tool_call_ok(&router, &read.token, 3, "list_custom_foods", json!({})).await;
    assert!(
        listed["items"]
            .as_array()
            .is_some_and(|items| !items.is_empty()),
        "positive control list_custom_foods must return the seeded food: {listed}"
    );
}

// ─── C7 ────────────────────────────────────────────────────────────────

/// A unit lookup on the write path must happen before the mutation; otherwise a
/// failing lookup after the write would leave a committed row with no response.
#[sqlx::test]
async fn failing_unit_lookup_does_not_commit_custom_food_writes(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let write = create_mcp_api_key(
        &router,
        &user,
        "MCP catalog unit failure",
        Some("read_write"),
    )
    .await;
    let profile = profile_id(&router, &user).await;
    let seeded = seed_product(&router, &user, "MCP Unit Failure Seed", 100).await;
    let foods_before = count_user_custom_foods(&pool, &profile).await;
    assert_eq!(foods_before, 1);

    sqlx::query("ALTER TABLE units RENAME TO units_mcp_broken")
        .execute(&pool)
        .await
        .expect("rename units");

    let create_text = tool_call_err_exact(
        &router,
        &write.token,
        1,
        "create_custom_food",
        custom_food_body("MCP Unit Failure New", 100),
        "internal service error",
    )
    .await;
    let mut update_body = custom_food_body("MCP Unit Failure Renamed", 100);
    update_body["food_id"] = json!(seeded);
    let update_text = tool_call_err_exact(
        &router,
        &write.token,
        2,
        "update_custom_food",
        update_body,
        "internal service error",
    )
    .await;

    // Restore before asserting so a failure cannot leave a broken schema.
    sqlx::query("ALTER TABLE units_mcp_broken RENAME TO units")
        .execute(&pool)
        .await
        .expect("restore units");

    assert_safe_tool_error_text(&create_text);
    assert_safe_tool_error_text(&update_text);

    // Neither the create nor the update may have committed a row (or a rename).
    assert_eq!(
        count_user_custom_foods(&pool, &profile).await,
        foods_before,
        "a failed unit lookup must not create a custom food"
    );
    let detail: Value = get_json(&router, &format!("/api/foods/{seeded}"), &user).await;
    assert_eq!(
        detail["name"], "MCP Unit Failure Seed",
        "a failed unit lookup must not commit the update"
    );

    // Positive control: the same create succeeds once units are back.
    let created = tool_call_ok(
        &router,
        &write.token,
        3,
        "create_custom_food",
        custom_food_body("MCP Unit Failure New", 100),
    )
    .await;
    assert_eq!(created["name"], "MCP Unit Failure New");
    assert_eq!(
        count_user_custom_foods(&pool, &profile).await,
        foods_before + 1
    );
}
