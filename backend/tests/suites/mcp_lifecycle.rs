use std::sync::Arc;

use axum::Router;
use axum::body::{Body, Bytes};
use axum::http::{Method, Request, StatusCode, header};
use chrono::{Duration, NaiveDate};
use serde_json::{Value, json};
use sqlx::PgPool;
use uuid::Uuid;

use crate::common::mcp::*;
use crate::common::*;

async fn summary_energy(router: Router, token: String, date: &'static str) -> String {
    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tool_call_body(
            90,
            "get_daily_summary",
            json!({"from_date": date, "to_date": date}),
        ))
        .token(&token),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    let result = structured_result(&body);
    result["days"][0]["energy_kcal"]
        .as_str()
        .unwrap_or_else(|| panic!("missing summary energy: {result}"))
        .to_owned()
}

/// Collects and sorts the `id`s of a search `items` array (MCP structured
/// results and REST search responses share this shape).
fn sorted_search_item_ids(result: &Value) -> Vec<String> {
    let mut ids: Vec<String> = result["items"]
        .as_array()
        .unwrap_or_else(|| panic!("search items missing: {result}"))
        .iter()
        .map(|item| {
            item["id"]
                .as_str()
                .unwrap_or_else(|| panic!("search item id missing: {item}"))
                .to_owned()
        })
        .collect();
    ids.sort();
    ids
}

async fn mcp_search_item_ids(
    router: &Router,
    token: &str,
    id: i64,
    arguments: Value,
) -> Vec<String> {
    let result = tool_call_ok(router, token, id, "search_foods", arguments).await;
    sorted_search_item_ids(&result)
}

/// Parses an auth-error body, keeping the raw bytes in the panic message so a
/// non-JSON error body (or a wrong status) is diagnosable from the failure.
fn auth_body(bytes: &Bytes) -> Value {
    serde_json::from_slice(bytes).unwrap_or_else(|error| {
        panic!(
            "failed to parse auth error JSON: {error}\nbody: {}",
            String::from_utf8_lossy(bytes)
        )
    })
}

#[sqlx::test]
async fn initialize_and_tools_list_are_stateless(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP initialize", Some("read")).await;

    // Verify-first (probed against landed rmcp 3.10): unsupported requested
    // versions negotiate down to 2025-11-25, exactly as the old branch pinned.
    for (requested, negotiated) in [("2025-06-18", "2025-06-18"), ("2026-07-28", "2025-11-25")] {
        let (status, headers, bytes) = send_mcp(
            &router,
            McpRequest::post(initialize_body(1, requested))
                .protocol_version(Some(requested))
                .token(&key.token),
        )
        .await;
        let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);

        assert_no_session_headers(&headers);
        assert_eq!(body["result"]["protocolVersion"], negotiated);
        assert_eq!(body["result"]["serverInfo"]["name"], "calco");
        assert_eq!(
            body["result"]["serverInfo"]["version"],
            env!("CARGO_PKG_VERSION")
        );
        assert!(body["result"]["capabilities"]["tools"].is_object());
        assert!(body["result"]["capabilities"].get("resources").is_none());
        assert!(body["result"]["capabilities"].get("prompts").is_none());
    }

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tools_list_body(2)).token(&key.token),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_no_session_headers(&headers);

    let tools = body["result"]["tools"].as_array().expect("tools array");
    // Router merge order is an implementation detail: pin the exact set,
    // sorted, instead of the old raw-order vector.
    assert_eq!(
        sorted_tool_names(tools),
        ["get_daily_summary", "get_food", "list_logs", "search_foods"]
    );

    for tool in tools {
        assert_eq!(
            tool["annotations"]["readOnlyHint"], true,
            "tool is not marked read-only: {tool}"
        );
        assert!(
            tool["description"]
                .as_str()
                .is_some_and(|text| !text.is_empty()),
            "tool description missing: {tool}"
        );
    }
    assert_no_ownership_properties(tools);

    assert_eq!(required_names(tool_named(tools, "search_foods")), ["query"]);
    assert_eq!(required_names(tool_named(tools, "get_food")), ["food_id"]);
    assert_eq!(required_names(tool_named(tools, "list_logs")), ["log_date"]);
    assert_eq!(
        required_names(tool_named(tools, "get_daily_summary")),
        ["from_date", "to_date"]
    );

    let search_foods = tool_named(tools, "search_foods");
    assert_eq!(
        search_foods["inputSchema"]["properties"]["query"]["maxLength"],
        256
    );
    // Semantic pin (probed $defs name from landed schemars output), not a
    // substring search over the serialized schema.
    assert_eq!(
        search_foods["inputSchema"]["$defs"]["FoodSearchScopeParam"]["enum"],
        json!(["all", "custom", "history"])
    );
}

#[sqlx::test]
async fn direct_tools_list_and_tools_call_work_without_initialize(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP direct", Some("read")).await;

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tools_list_body(10)).token(&key.token),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_eq!(body["result"]["tools"].as_array().unwrap().len(), 4);

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tool_call_body(
            11,
            "search_foods",
            json!({"query": "nothing matches this", "scope": "all"}),
        ))
        .token(&key.token)
        .header(MCP_SESSION_HEADER, "bogus-session"),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_no_session_headers(&headers);
    let result = structured_result(&body);
    assert_eq!(result["items"], json!([]));

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tool_call_body(
            12,
            "get_daily_summary",
            json!({"from_date": "2026-08-01", "to_date": "2026-08-02"}),
        ))
        .token(&key.token),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    let result = structured_result(&body);
    assert_eq!(result["days"], json!([]));
}

#[sqlx::test]
async fn stateless_methods_and_bogus_session_headers(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP methods", Some("read")).await;

    for request in [
        McpRequest::get()
            .token(&key.token)
            .accept(Some("text/event-stream")),
        McpRequest::delete().token(&key.token),
        McpRequest::head().token(&key.token),
    ] {
        let (status, headers, bytes) = send_mcp(&router, request).await;
        assert_eq!(status, StatusCode::METHOD_NOT_ALLOWED, "body: {bytes:?}");
        assert_eq!(headers.get(header::ALLOW).unwrap(), "POST");
        assert_ne!(
            headers
                .get(header::CONTENT_TYPE)
                .and_then(|value| value.to_str().ok()),
            Some("text/event-stream")
        );
    }

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(initialize_body(20, "2025-06-18"))
            .token(&key.token)
            .header(MCP_SESSION_HEADER, "bogus-session"),
    )
    .await;
    let _ = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_no_session_headers(&headers);

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tools_list_body(21))
            .token(&key.token)
            .header(MCP_SESSION_HEADER, "bogus-session"),
    )
    .await;
    let _ = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_no_session_headers(&headers);
}

#[sqlx::test]
async fn auth_is_required_on_every_mcp_request(pool: PgPool) {
    let router = app(pool).await;
    let (admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP auth", Some("read")).await;
    let revoked = create_mcp_api_key(&router, &user, "MCP revoked", Some("read")).await;

    let unauthenticated = [
        McpRequest::post(initialize_body(30, "2025-06-18")),
        McpRequest::post(tools_list_body(31)),
        McpRequest::post(tool_call_body(
            32,
            "get_daily_summary",
            json!({"from_date": "2026-08-01", "to_date": "2026-08-01"}),
        )),
        McpRequest::post(notification_body("notifications/initialized")),
        McpRequest::get(),
        McpRequest::delete(),
        McpRequest::head(),
    ];

    for request in unauthenticated {
        let (status, headers, bytes) = send_mcp(&router, request).await;
        let body = auth_body(&bytes);
        assert_auth_error(status, &headers, &body);
    }

    for request in [
        McpRequest::post(initialize_body(33, "2025-06-18")).cookie(&user),
        McpRequest::post(initialize_body(34, "2025-06-18")).cookie(&admin),
        McpRequest::post(initialize_body(35, "2025-06-18"))
            .cookie(&user)
            .authorization("Bearer garbage"),
        McpRequest::post(initialize_body(36, "2025-06-18")).authorization("Basic abc"),
        McpRequest::post(initialize_body(37, "2025-06-18")).authorization("Bearer"),
        McpRequest::post(initialize_body(38, "2025-06-18")).authorization("Bearer two words"),
    ] {
        let (status, headers, bytes) = send_mcp(&router, request).await;
        let body = auth_body(&bytes);
        assert_auth_error(status, &headers, &body);
    }

    let duplicate_auth = format!("Bearer {}", key.token);
    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(initialize_body(381, "2025-06-18"))
            .header("authorization", &duplicate_auth)
            .header("authorization", &duplicate_auth),
    )
    .await;
    let body = auth_body(&bytes);
    assert_auth_error(status, &headers, &body);
    assert!(
        !String::from_utf8_lossy(&bytes).contains(&key.token),
        "auth error leaked the presented token: {bytes:?}"
    );

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tools_list_body(39)).token(&revoked.token),
    )
    .await;
    let _ = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    revoke_api_key(&router, &user, &revoked.id).await;

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tools_list_body(40)).token(&revoked.token),
    )
    .await;
    let body = auth_body(&bytes);
    assert_auth_error(status, &headers, &body);
    assert!(
        !String::from_utf8_lossy(&bytes).contains(&revoked.token),
        "auth error leaked the revoked token: {bytes:?}"
    );

    // Verify-first pin (probed): only the exact `/api/mcp` route exists, so
    // subpaths fall through routing entirely and return a bare 404 — with or
    // without auth, and without reaching the MCP auth middleware. This
    // replaces the old suite's `401 OR 404` disjunction.
    for uri in ["/api/mcp/", "/api/mcp/not-a-route"] {
        let (status, headers, bytes) = send_mcp(&router, McpRequest::get().uri(uri)).await;
        assert_eq!(
            status,
            StatusCode::NOT_FOUND,
            "unauthenticated MCP subpath {uri}: {bytes:?}"
        );
        assert!(
            headers.get(header::WWW_AUTHENTICATE).is_none(),
            "unmatched subpath {uri} must not reach MCP auth: {headers:?}"
        );
        let body = String::from_utf8_lossy(&bytes);
        assert!(
            !body.contains("structuredContent") && !body.contains("\"isError\""),
            "MCP subpath {uri} reached tool dispatch without auth: {body}"
        );
    }

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(notification_body("notifications/initialized")).token(&key.token),
    )
    .await;
    assert_status(status, StatusCode::ACCEPTED, &bytes);
    assert_no_session_headers(&headers);

    let write_key = create_mcp_api_key(&router, &user, "MCP write", Some("read_write")).await;
    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(initialize_body(41, "2025-06-18")).token(&write_key.token),
    )
    .await;
    let _ = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_no_session_headers(&headers);
}

#[sqlx::test]
async fn authorization_header_edge_cases(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP authz edges", Some("read")).await;

    // All of these reach the server (the request builder accepts an empty
    // value and trailing spaces) and must be rejected by bearer parsing.
    // Verify-first pin: "Bearer <token> " (trailing space) is rejected too —
    // `parse_bearer_token` rejects whitespace inside the token part.
    let rejected = [
        "".to_owned(),
        "Bearer".to_owned(),
        "Bearer ".to_owned(),
        "Bearer    ".to_owned(),
        format!("Bearer {} extra", key.token),
        format!("Bearer {} ", key.token),
        format!("Basic {}", key.token),
        "Bearer two words".to_owned(),
    ];
    for raw in &rejected {
        let (status, headers, bytes) = send_mcp(
            &router,
            McpRequest::post(tools_list_body(5)).authorization(raw),
        )
        .await;
        let body = auth_body(&bytes);
        assert_auth_error(status, &headers, &body);
        assert!(
            !String::from_utf8_lossy(&bytes).contains(&key.token),
            "auth error leaked the token for raw header {raw:?}: {bytes:?}"
        );
    }

    for raw in [
        format!("bearer {}", key.token),
        format!("BEARER {}", key.token),
        format!("Bearer    {}", key.token),
    ] {
        let (status, headers, bytes) = send_mcp(
            &router,
            McpRequest::post(tools_list_body(6)).authorization(&raw),
        )
        .await;
        let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
        assert_eq!(
            body["result"]["tools"]
                .as_array()
                .expect("tools array")
                .len(),
            4,
            "accepted authorization variant {raw:?} returned wrong tools: {body}"
        );
    }
}

#[sqlx::test]
async fn expired_api_key_is_rejected_for_reads(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let expired = create_mcp_api_key(&router, &user, "MCP expired", Some("read")).await;
    assert!(last_used_at(&pool, &expired.id).await.is_none());
    expire_api_key(&pool, &expired.id).await;

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tools_list_body(1)).token(&expired.token),
    )
    .await;
    let body = auth_body(&bytes);
    assert_auth_error(status, &headers, &body);
    assert!(
        !String::from_utf8_lossy(&bytes).contains(&expired.token),
        "auth error leaked the expired token: {bytes:?}"
    );
    assert!(
        last_used_at(&pool, &expired.id).await.is_none(),
        "expired-key authentication must not touch last_used_at"
    );

    // Positive control: a key with a future expires_at (set in SQL, since
    // REST creation requires >= 1 day) still works.
    let valid = create_mcp_api_key(&router, &user, "MCP future-expiry", Some("read")).await;
    sqlx::query("UPDATE api_keys SET expires_at = now() + interval '1 day' WHERE id = $1")
        .bind(Uuid::parse_str(&valid.id).expect("valid API key id"))
        .execute(&pool)
        .await
        .expect("set future expires_at");
    let tools = list_tools(&router, &valid.token, 2).await;
    assert_eq!(tools.len(), 4);
    assert!(
        last_used_at(&pool, &valid.id).await.is_some(),
        "successful future-expiry call must update last_used_at"
    );
}

#[sqlx::test]
async fn two_user_summary_isolation_sequential_and_concurrent(pool: PgPool) {
    let router = app(pool).await;
    let (admin, user_a) = bootstrap_and_user(&router).await;
    let user_b = create_user_session(&router, &admin, "mcp-user-b", "testpassword").await;

    let product_a = seed_product(&router, &user_a, "MCPAlphaOnly Food", 111).await;
    // Deliberately dissimilar to A's name: the old "MCPBetaOnly" shares
    // enough trigrams with "MCPAlphaOnly" that fuzzy history search returns
    // B's own product for A's query token, which would invalidate the
    // exact-empty strengthening below.
    let product_b = seed_product(&router, &user_b, "QuinoaHarvest Bowl", 222).await;
    seed_log(&router, &user_a, &product_a, "2026-07-01", 100).await;
    seed_log(&router, &user_b, &product_b, "2026-07-01", 100).await;

    let key_a = create_mcp_api_key(&router, &user_a, "MCP isolation A", Some("read")).await;
    let key_b = create_mcp_api_key(&router, &user_b, "MCP isolation B", Some("read")).await;

    assert_eq!(
        summary_energy(router.clone(), key_a.token.clone(), "2026-07-01").await,
        "111"
    );
    assert_eq!(
        summary_energy(router.clone(), key_b.token.clone(), "2026-07-01").await,
        "222"
    );

    for _ in 0..3 {
        assert_eq!(
            summary_energy(router.clone(), key_a.token.clone(), "2026-07-01").await,
            "111"
        );
        assert_eq!(
            summary_energy(router.clone(), key_b.token.clone(), "2026-07-01").await,
            "222"
        );
    }

    // Foreign ownership arguments are ignored (pinned: params structs do not
    // deny unknown fields), so A's summary still reports A's totals.
    let profile_b = profile_id(&router, &user_b).await;
    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tool_call_body(
            50,
            "get_daily_summary",
            json!({
                "from_date": "2026-07-01",
                "to_date": "2026-07-01",
                "user_id": profile_b,
                "profile_id": profile_b,
                "owner_id": profile_b
            }),
        ))
        .token(&key_a.token),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_eq!(
        structured_result(&body)["days"][0]["energy_kcal"],
        "111",
        "extra arguments changed the caller identity"
    );

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tool_call_body(
            51,
            "get_daily_summary",
            json!({"from_date": "2026-07-01", "to_date": "2026-07-01"}),
        ))
        .token(&key_a.token)
        .cookie(&user_b),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_eq!(
        structured_result(&body)["days"][0]["energy_kcal"],
        "111",
        "bearer key must win over a foreign browser session"
    );

    // The query token is unique to A's product, so B's history result must
    // be exactly empty — not merely "does not contain A".
    let foreign = tool_call_ok(
        &router,
        &key_b.token,
        52,
        "search_foods",
        json!({"query": "MCPAlphaOnly", "scope": "history"}),
    )
    .await;
    assert_eq!(
        foreign["items"],
        json!([]),
        "history search leaked another user's history"
    );

    let own = tool_call_ok(
        &router,
        &key_a.token,
        53,
        "search_foods",
        json!({"query": "MCPAlphaOnly", "scope": "history"}),
    )
    .await;
    let own_ids: Vec<&str> = own["items"]
        .as_array()
        .expect("history items")
        .iter()
        .map(|item| item["id"].as_str().expect("item id"))
        .collect();
    assert_eq!(
        own_ids,
        [product_a.as_str()],
        "owner history search must return exactly its own logged product"
    );

    // Barrier-gated concurrency: without it the tasks could run sequentially
    // and the test would pass without ever racing.
    let barrier = Arc::new(tokio::sync::Barrier::new(8));
    let mut tasks = tokio::task::JoinSet::new();
    for _ in 0..4 {
        let router = router.clone();
        let token = key_a.token.clone();
        let barrier = Arc::clone(&barrier);
        tasks.spawn(async move {
            barrier.wait().await;
            summary_energy(router, token, "2026-07-01").await
        });
    }
    for _ in 0..4 {
        let router = router.clone();
        let token = key_b.token.clone();
        let barrier = Arc::clone(&barrier);
        tasks.spawn(async move {
            barrier.wait().await;
            summary_energy(router, token, "2026-07-01").await
        });
    }

    let mut a_results = 0;
    let mut b_results = 0;
    while let Some(result) = tasks.join_next().await {
        match result.expect("concurrent summary task") {
            value if value == "111" => a_results += 1,
            value if value == "222" => b_results += 1,
            other => panic!("unexpected concurrent summary owner/result: {other}"),
        }
    }
    assert_eq!((a_results, b_results), (4, 4));
}

#[sqlx::test]
async fn list_logs_is_scoped_to_key_owner(pool: PgPool) {
    let router = app(pool).await;
    let (admin, user_a) = bootstrap_and_user(&router).await;
    let user_b = create_user_session(&router, &admin, "mcp-list-b", "testpassword").await;

    let product_a = seed_product(&router, &user_a, "MCPListScope A", 100).await;
    let product_b = seed_product(&router, &user_b, "MCPListScope B", 200).await;
    let log_a = seed_log(&router, &user_a, &product_a, "2026-07-01", 100).await;
    let log_b = seed_log(&router, &user_b, &product_b, "2026-07-01", 100).await;

    let key_a = create_mcp_api_key(&router, &user_a, "MCP list scope A", Some("read")).await;
    let key_b = create_mcp_api_key(&router, &user_b, "MCP list scope B", Some("read")).await;

    let list_a = tool_call_ok(
        &router,
        &key_a.token,
        1,
        "list_logs",
        json!({"log_date": "2026-07-01"}),
    )
    .await;
    let ids_a: Vec<&str> = list_a["items"]
        .as_array()
        .expect("list items")
        .iter()
        .map(|item| item["id"].as_str().expect("log id"))
        .collect();
    assert_eq!(
        ids_a,
        [log_a.as_str()],
        "A's list_logs must contain only A's log"
    );
    assert_eq!(list_a["log_date"], "2026-07-01");

    let list_b = tool_call_ok(
        &router,
        &key_b.token,
        2,
        "list_logs",
        json!({"log_date": "2026-07-01"}),
    )
    .await;
    let ids_b: Vec<&str> = list_b["items"]
        .as_array()
        .expect("list items")
        .iter()
        .map(|item| item["id"].as_str().expect("log id"))
        .collect();
    assert_eq!(
        ids_b,
        [log_b.as_str()],
        "B's list_logs must contain only B's log"
    );
}

#[sqlx::test]
async fn cross_user_catalog_and_meal_visibility_matches_rest(pool: PgPool) {
    // Verify-first (probed): catalog view policy is permissive on main, so
    // cross-user product/meal visibility is parity between MCP and REST,
    // not isolation. Both sides succeed with identical visible data.
    let router = app(pool.clone()).await;
    let (admin, user_a) = bootstrap_and_user(&router).await;
    let user_b = create_user_session(&router, &admin, "mcp-xuser-b", "testpassword").await;

    let product_b = seed_product(&router, &user_b, "MCPXUserB Food", 321).await;
    let meal_b = seed_meal(&router, &user_b, "MCPXUserB Meal", &product_b, 100).await;
    let profile_a = profile_id(&router, &user_a).await;
    let profile_b = profile_id(&router, &user_b).await;

    let key_a = create_mcp_api_key(&router, &user_a, "MCP xuser read", Some("read")).await;

    let rest_detail: Value = get_json(&router, &format!("/api/foods/{product_b}"), &user_a).await;
    let mcp_detail = tool_call_ok(
        &router,
        &key_a.token,
        1,
        "get_food",
        json!({"food_id": product_b}),
    )
    .await;
    assert_eq!(
        mcp_detail, rest_detail,
        "cross-user get_food must match REST-as-A"
    );
    assert_eq!(
        mcp_detail["nutrition_summary"]["per_100g"]["energy_kcal"], "321",
        "absolute energy anchor for the parity assert"
    );

    // A logging B's meal: REST-as-A succeeds, and MCP-as-A must produce the
    // same item/quantity/nutrients (ids and timestamps differ per log).
    let rest_log: Value = post_json(
        &router,
        "/api/logs",
        &user_a,
        &json!({
            "log_date": "2026-07-02",
            "item": {"type": "meal", "id": meal_b},
            "quantity": {"amount": 100, "unit": "g"}
        }),
        StatusCode::CREATED,
    )
    .await;

    let key_aw = create_mcp_api_key(&router, &user_a, "MCP xuser write", Some("read_write")).await;
    let mcp_log = tool_call_ok(
        &router,
        &key_aw.token,
        2,
        "create_log",
        json!({
            "log_date": "2026-07-03",
            "item": {"type": "meal", "id": meal_b},
            "quantity": {"amount": 100, "unit": "g"}
        }),
    )
    .await;

    assert_eq!(mcp_log["item"], rest_log["item"]);
    assert_eq!(mcp_log["quantity"], rest_log["quantity"]);
    assert_eq!(mcp_log["nutrients"], rest_log["nutrients"]);
    assert_eq!(
        nutrient_amount(&mcp_log["nutrients"], "ENERGY_KCAL"),
        "321",
        "absolute meal energy anchor"
    );
    assert_eq!(count_logs_for_user(&pool, &profile_a).await, 2);
    assert_eq!(
        count_logs_for_user(&pool, &profile_b).await,
        0,
        "logging another user's meal must not create logs for that user"
    );
}

#[sqlx::test]
async fn search_get_food_and_summary_match_rest(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product_id = seed_product(&router, &user, "MCPParity Food", 321).await;
    seed_log(&router, &user, &product_id, "2026-09-10", 100).await;
    let key = create_mcp_api_key(&router, &user, "MCP parity", Some("read")).await;

    let rest_search: Value = get_json(&router, "/api/foods/search?q=MCPParity", &user).await;
    let mcp_search = tool_call_ok(
        &router,
        &key.token,
        60,
        "search_foods",
        json!({"query": "MCPParity"}),
    )
    .await;
    assert_eq!(mcp_search["items"], rest_search["items"]);
    // Absolute anchor alongside parity (321 kcal/100g at 100g logged = 321).
    assert_eq!(
        mcp_search["items"][0]["nutrition_summary"]["per_100g"]["energy_kcal"],
        "321"
    );

    let rest_detail: Value = get_json(&router, &format!("/api/foods/{product_id}"), &user).await;
    let mcp_detail = tool_call_ok(
        &router,
        &key.token,
        61,
        "get_food",
        json!({"food_id": product_id}),
    )
    .await;
    assert_eq!(mcp_detail, rest_detail);

    let rest_summary: Value = get_json(
        &router,
        "/api/logs/summary?from_date=2026-09-10&to_date=2026-09-10",
        &user,
    )
    .await;
    let mcp_summary = tool_call_ok(
        &router,
        &key.token,
        62,
        "get_daily_summary",
        json!({"from_date": "2026-09-10", "to_date": "2026-09-10"}),
    )
    .await;
    assert_eq!(mcp_summary, rest_summary);
    assert_eq!(mcp_summary["days"][0]["energy_kcal"], "321");

    let _: Value = put_json(
        &router,
        &format!("/api/foods/custom/{product_id}"),
        &user,
        &json!({
            "name": "MCPParity Food",
            "brand": "MCP Brand",
            "categories": ["mcp-tests"],
            "default_quantity": 100,
            "default_unit": "g",
            "nutrients": [
                { "code": "ENERGY_KCAL", "amount_per_100g": 999 },
                { "code": "PROTEIN_G", "amount_per_100g": 10 },
                { "code": "CARBS_G", "amount_per_100g": 20 },
                { "code": "FAT_G", "amount_per_100g": 5 }
            ],
            "servings": [{ "unit": "serving", "grams_per_unit": 50 }]
        }),
        StatusCode::OK,
    )
    .await;

    let mcp_detail = tool_call_ok(
        &router,
        &key.token,
        63,
        "get_food",
        json!({"food_id": product_id}),
    )
    .await;
    assert_eq!(
        mcp_detail["nutrition_summary"]["per_100g"]["energy_kcal"],
        "999"
    );

    let mcp_summary = tool_call_ok(
        &router,
        &key.token,
        64,
        "get_daily_summary",
        json!({"from_date": "2026-09-10", "to_date": "2026-09-10"}),
    )
    .await;
    assert_eq!(
        mcp_summary, rest_summary,
        "catalog edits must not rewrite historical log snapshots"
    );
}

/// GAP A (mutation review): pin `search_foods` scope wiring behaviourally.
/// `custom` must return exactly the custom (USER-source) products — both
/// users', matching REST (`search_lifecycle` semantics) — with no global
/// external product; an omitted scope must behave like REST's default
/// (`ProductSearchScope::parse` defaults to `all`, as does the MCP handler),
/// i.e. external + custom. Exact sorted id sets throughout, so remapping
/// `custom` -> `all` or defaulting omitted -> `custom` both fail.
#[sqlx::test]
async fn search_foods_custom_scope_and_default_scope_match_rest(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (admin, user_a) = bootstrap_and_user(&router).await;
    let user_b = create_user_session(&router, &admin, "mcp-scope-b", "testpassword").await;

    // Globally visible external product, inserted by SQL exactly as
    // `search_lifecycle::insert_external_product` does.
    let external_id: Uuid = sqlx::query_scalar(
        r#"
        INSERT INTO products (source, source_id, visibility, name, brand, barcode, categories)
        VALUES ('OFF', $1, 'global', $2, $3, $4, $5)
        RETURNING id
        "#,
    )
    .bind("mcp-scope-probe-external")
    .bind("MCPScopeProbe External")
    .bind(Option::<&str>::None)
    .bind(Option::<&str>::None)
    .bind(Vec::<String>::new())
    .fetch_one(&pool)
    .await
    .expect("insert external scope probe");
    let external = external_id.to_string();
    let custom_a = seed_product(&router, &user_a, "MCPScopeProbe Custom A", 100).await;
    let custom_b = seed_product(&router, &user_b, "MCPScopeProbe Custom B", 200).await;
    // History anchors: each user has logged only their own custom product.
    seed_log(&router, &user_a, &custom_a, "2026-08-10", 100).await;
    seed_log(&router, &user_b, &custom_b, "2026-08-10", 100).await;

    let key_a = create_mcp_api_key(&router, &user_a, "MCP scope A", Some("read")).await;
    let key_b = create_mcp_api_key(&router, &user_b, "MCP scope B", Some("read")).await;

    let mut custom_expected = vec![custom_a.clone(), custom_b.clone()];
    custom_expected.sort();
    let mut all_expected = vec![external.clone(), custom_a.clone(), custom_b.clone()];
    all_expected.sort();

    // 1. Explicit `custom`: exactly both custom products, no external.
    assert_eq!(
        mcp_search_item_ids(
            &router,
            &key_a.token,
            1,
            json!({"query": "MCPScopeProbe", "scope": "custom"}),
        )
        .await,
        custom_expected,
        "scope=custom must return exactly the custom products"
    );
    // 2. Omitted scope: REST parity default is `all` (external + custom).
    assert_eq!(
        mcp_search_item_ids(&router, &key_a.token, 2, json!({"query": "MCPScopeProbe"})).await,
        all_expected,
        "omitted scope must default to all, matching REST"
    );
    // 3. Explicit `all`: same set as omitted.
    assert_eq!(
        mcp_search_item_ids(
            &router,
            &key_a.token,
            3,
            json!({"query": "MCPScopeProbe", "scope": "all"}),
        )
        .await,
        all_expected,
        "scope=all must return external + custom products"
    );
    // 4. `history`: only the caller's own logged product, per user.
    assert_eq!(
        mcp_search_item_ids(
            &router,
            &key_a.token,
            4,
            json!({"query": "MCPScopeProbe", "scope": "history"}),
        )
        .await,
        vec![custom_a.clone()],
        "A's history scope must return exactly A's logged product"
    );
    assert_eq!(
        mcp_search_item_ids(
            &router,
            &key_b.token,
            5,
            json!({"query": "MCPScopeProbe", "scope": "history"}),
        )
        .await,
        vec![custom_b.clone()],
        "B's history scope must return exactly B's logged product"
    );

    // REST parity anchors (session auth as A): same exact id sets.
    let rest_custom: Value = get_json(
        &router,
        "/api/foods/search?q=MCPScopeProbe&scope=custom",
        &user_a,
    )
    .await;
    assert_eq!(
        sorted_search_item_ids(&rest_custom),
        custom_expected,
        "REST scope=custom anchor"
    );
    let rest_default: Value = get_json(&router, "/api/foods/search?q=MCPScopeProbe", &user_a).await;
    assert_eq!(
        sorted_search_item_ids(&rest_default),
        all_expected,
        "REST omitted-scope (default all) anchor"
    );
    let rest_all: Value = get_json(
        &router,
        "/api/foods/search?q=MCPScopeProbe&scope=all",
        &user_a,
    )
    .await;
    assert_eq!(
        sorted_search_item_ids(&rest_all),
        all_expected,
        "REST scope=all anchor"
    );
}

#[sqlx::test]
async fn summary_only_returns_logged_days_and_rejects_367_day_difference(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product_id = seed_product(&router, &user, "MCP Range Food", 100).await;
    for date in ["2025-01-01", "2025-01-03", "2025-01-05"] {
        seed_log(&router, &user, &product_id, date, 100).await;
    }
    let key = create_mcp_api_key(&router, &user, "MCP range", Some("read")).await;

    let result = tool_call_ok(
        &router,
        &key.token,
        70,
        "get_daily_summary",
        json!({"from_date": "2025-01-01", "to_date": "2025-01-05"}),
    )
    .await;
    let dates: Vec<&str> = result["days"]
        .as_array()
        .unwrap()
        .iter()
        .map(|day| day["date"].as_str().unwrap())
        .collect();
    assert_eq!(dates, vec!["2025-01-01", "2025-01-03", "2025-01-05"]);

    let rest: Value = get_json(
        &router,
        "/api/logs/summary?from_date=2025-01-01&to_date=2025-01-05",
        &user,
    )
    .await;
    assert_eq!(result, rest);

    // 366-day difference is allowed; assert the structured payload, not just
    // HTTP framing (the old suite only checked the envelope here).
    let wide = tool_call_ok(
        &router,
        &key.token,
        71,
        "get_daily_summary",
        json!({"from_date": "2025-01-01", "to_date": "2026-01-02"}),
    )
    .await;
    let wide_dates: Vec<&str> = wide["days"]
        .as_array()
        .expect("wide summary days")
        .iter()
        .map(|day| day["date"].as_str().unwrap())
        .collect();
    assert_eq!(wide_dates, vec!["2025-01-01", "2025-01-03", "2025-01-05"]);

    let text = tool_call_err_exact(
        &router,
        &key.token,
        72,
        "get_daily_summary",
        json!({"from_date": "2025-01-01", "to_date": "2026-01-03"}),
        "date range cannot exceed 366 days",
    )
    .await;
    assert_safe_tool_error_text(&text);
}

#[sqlx::test]
async fn summary_output_can_cover_367_inclusive_days(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let user_id = profile_id(&router, &user).await;
    let key = create_mcp_api_key(&router, &user, "MCP bulk range", Some("read")).await;

    let start = NaiveDate::from_ymd_opt(2025, 1, 1).unwrap();
    let dates: Vec<NaiveDate> = (0..367)
        .map(|offset| start + Duration::days(offset))
        .collect();
    let ids: Vec<Uuid> = (0..367).map(|_| Uuid::new_v4()).collect();
    // Columns verified against the current schema: `logged_at` was dropped
    // for `log_date`, `item_name` is NOT NULL, and ad-hoc logs (both item
    // ids NULL) are allowed by the relaxed exactly-one-item check.
    sqlx::query(
        r#"
        INSERT INTO food_logs (id, user_id, log_date, meal_slot, item_name, quantity, unit)
        SELECT id, $1, log_date, NULL, 'Bulk MCP Summary', 1, 'g'
        FROM UNNEST($2::uuid[], $3::date[]) AS rows(id, log_date)
        "#,
    )
    .bind(Uuid::parse_str(&user_id).unwrap())
    .bind(&ids)
    .bind(&dates)
    .execute(&pool)
    .await
    .expect("seed 367 summary days");

    let result = tool_call_ok(
        &router,
        &key.token,
        80,
        "get_daily_summary",
        json!({"from_date": "2025-01-01", "to_date": "2026-01-02"}),
    )
    .await;
    let days = result["days"].as_array().expect("summary days");
    assert_eq!(days.len(), 367);
    assert_eq!(days.first().unwrap()["date"], "2025-01-01");
    assert_eq!(days.last().unwrap()["date"], "2026-01-02");
    assert!(
        days.windows(2)
            .all(|pair| pair[0]["date"].as_str() < pair[1]["date"].as_str()),
        "summary days must be ascending"
    );
}

#[sqlx::test]
async fn host_origin_and_cors_are_enforced(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP transport security", Some("read")).await;

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(initialize_body(90, "2025-06-18")).token(&key.token),
    )
    .await;
    let _ = assert_json_response(status, &headers, &bytes, StatusCode::OK);

    let (status, _headers, bytes) = send_mcp(
        &router,
        McpRequest::post(initialize_body(91, "2025-06-18"))
            .token(&key.token)
            .host("evil.example"),
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN, "body: {bytes:?}");
    assert!(String::from_utf8_lossy(&bytes).contains("Host header is not allowed"));

    let custom = app_with_config(
        pool.clone(),
        test_config_with_mcp(&["https://app.example"], &["mcp.example.test"]),
    )
    .await;

    let (status, headers, bytes) = send_mcp(
        &custom,
        McpRequest::post(initialize_body(92, "2025-06-18"))
            .token(&key.token)
            .host("mcp.example.test"),
    )
    .await;
    let _ = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    // No Origin header at all is allowed and yields no ACAO header.
    assert!(
        headers.get(header::ACCESS_CONTROL_ALLOW_ORIGIN).is_none(),
        "originless request must not receive ACAO: {headers:?}"
    );

    let (status, _headers, bytes) = send_mcp(
        &custom,
        McpRequest::post(initialize_body(93, "2025-06-18"))
            .token(&key.token)
            .host("localhost"),
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN, "body: {bytes:?}");

    let (status, headers, bytes) = send_mcp(
        &custom,
        McpRequest::post(initialize_body(94, "2025-06-18"))
            .token(&key.token)
            .host("mcp.example.test")
            .header(header::ORIGIN.as_str(), "https://app.example"),
    )
    .await;
    let _ = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_eq!(
        headers.get(header::ACCESS_CONTROL_ALLOW_ORIGIN).unwrap(),
        "https://app.example"
    );

    for origin in ["https://evil.example", "null", "not a uri"] {
        let (status, _headers, bytes) = send_mcp(
            &custom,
            McpRequest::post(initialize_body(95, "2025-06-18"))
                .token(&key.token)
                .host("mcp.example.test")
                .header(header::ORIGIN.as_str(), origin),
        )
        .await;
        assert_eq!(status, StatusCode::FORBIDDEN, "origin {origin}: {bytes:?}");
        assert!(String::from_utf8_lossy(&bytes).contains("Origin"));
    }

    let preflight_key = create_mcp_api_key(&router, &user, "MCP preflight", Some("read")).await;
    // The preflight builder below sends no Authorization header (browsers
    // never send credentials on preflight, and the CORS layer short-circuits
    // it before auth), so the untouched-timestamp asserts only have teeth
    // together with the credentialed contrast further down: a real request
    // carrying this key MUST move last_used_at.
    assert!(last_used_at(&pool, &preflight_key.id).await.is_none());
    let requested_headers = "authorization,content-type,mcp-protocol-version,mcp-method,mcp-name";
    let (status, headers, _bytes) = send(
        &custom,
        preflight("https://app.example", "mcp.example.test", requested_headers),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        headers.get(header::ACCESS_CONTROL_ALLOW_ORIGIN).unwrap(),
        "https://app.example"
    );
    assert_eq!(
        headers
            .get(header::ACCESS_CONTROL_ALLOW_CREDENTIALS)
            .unwrap(),
        "true"
    );
    let allowed_headers = headers
        .get(header::ACCESS_CONTROL_ALLOW_HEADERS)
        .unwrap()
        .to_str()
        .unwrap()
        .to_ascii_lowercase();
    for name in [
        "authorization",
        "content-type",
        "mcp-protocol-version",
        "mcp-method",
        "mcp-name",
    ] {
        assert!(
            allowed_headers.contains(name),
            "missing {name}: {allowed_headers}"
        );
    }
    assert!(
        headers
            .get(header::ACCESS_CONTROL_ALLOW_METHODS)
            .unwrap()
            .to_str()
            .unwrap()
            .contains("POST")
    );
    assert!(
        last_used_at(&pool, &preflight_key.id).await.is_none(),
        "credential-less preflight must not authenticate or touch last_used_at"
    );

    // Credentialed contrast: the same key on a real MCP request must touch
    // last_used_at, proving the asserts above could have failed.
    let _ = list_tools(&router, &preflight_key.token, 96).await;
    assert!(
        last_used_at(&pool, &preflight_key.id).await.is_some(),
        "credentialed contrast must update last_used_at"
    );

    let (status, headers, _bytes) = send(
        &custom,
        preflight(
            "https://evil.example",
            "mcp.example.test",
            requested_headers,
        ),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(headers.get(header::ACCESS_CONTROL_ALLOW_ORIGIN).is_none());
}

#[sqlx::test]
async fn host_origin_and_preflight_edges(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP host edges", Some("read")).await;

    // Missing Host (verify-first pin): the landed rmcp transport answers
    // 400 "Bad Request: missing Host header", not the 403 the plan guessed.
    let no_host = Request::builder()
        .method(Method::POST)
        .uri(MCP_URI)
        .header(header::AUTHORIZATION, format!("Bearer {}", key.token))
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::ACCEPT, MCP_ACCEPT)
        .header(MCP_PROTOCOL_HEADER, MCP_PROTOCOL_VERSION)
        .body(Body::from(
            serde_json::to_vec(&initialize_body(1, "2025-06-18")).expect("serialize"),
        ))
        .expect("build request without Host");
    let (status, _headers, bytes) = send(&router, no_host).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "body: {bytes:?}");
    assert!(
        String::from_utf8_lossy(&bytes).contains("missing Host header"),
        "body: {bytes:?}"
    );

    let custom = app_with_config(
        pool.clone(),
        test_config_with_mcp(&["https://app.example"], &["mcp.example.test"]),
    )
    .await;

    // Port semantics (verify-first pin, DEVIATION from the plan): a
    // portless allowlist entry matches the host on ANY port, so
    // `mcp.example.test:8443` is accepted here. Host matching is also
    // case-insensitive.
    for host in ["mcp.example.test:8443", "MCP.EXAMPLE.TEST"] {
        let (status, headers, bytes) = send_mcp(
            &custom,
            McpRequest::post(initialize_body(2, "2025-06-18"))
                .token(&key.token)
                .host(host),
        )
        .await;
        let _ = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    }

    // An allowlist entry WITH a port requires that exact authority: the
    // commented port and the bare host are both rejected.
    let custom_port = app_with_config(
        pool.clone(),
        test_config_with_mcp(&[], &["mcp.example.test:8443"]),
    )
    .await;
    let (status, headers, bytes) = send_mcp(
        &custom_port,
        McpRequest::post(initialize_body(3, "2025-06-18"))
            .token(&key.token)
            .host("mcp.example.test:8443"),
    )
    .await;
    let _ = assert_json_response(status, &headers, &bytes, StatusCode::OK);

    for host in ["mcp.example.test", "mcp.example.test:9999"] {
        let (status, _headers, bytes) = send_mcp(
            &custom_port,
            McpRequest::post(initialize_body(4, "2025-06-18"))
                .token(&key.token)
                .host(host),
        )
        .await;
        assert_eq!(status, StatusCode::FORBIDDEN, "host {host}: {bytes:?}");
        assert!(
            String::from_utf8_lossy(&bytes).contains("Host header is not allowed"),
            "host {host}: {bytes:?}"
        );
    }

    // The landed CORS layer exposes no Access-Control-Expose-Headers
    // (verify-first pin: `mcp-session-id`/`mcp-protocol-version` are NOT
    // exposed). Pinned as absence so adding expose headers is a deliberate
    // test update, not a silent drift.
    let (status, headers, bytes) = send_mcp(
        &custom,
        McpRequest::post(initialize_body(5, "2025-06-18"))
            .token(&key.token)
            .host("mcp.example.test")
            .header(header::ORIGIN.as_str(), "https://app.example"),
    )
    .await;
    let _ = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_eq!(
        headers.get(header::ACCESS_CONTROL_ALLOW_ORIGIN).unwrap(),
        "https://app.example"
    );
    assert!(
        headers.get(header::ACCESS_CONTROL_EXPOSE_HEADERS).is_none(),
        "landed CORS layer must not expose headers (pinned): {headers:?}"
    );

    // Preflight may request the extra MCP headers; both must come back in
    // Access-Control-Allow-Headers.
    let (status, headers, _bytes) = send(
        &custom,
        preflight(
            "https://app.example",
            "mcp.example.test",
            "mcp-session-id,last-event-id",
        ),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let allowed_headers = headers
        .get(header::ACCESS_CONTROL_ALLOW_HEADERS)
        .unwrap()
        .to_str()
        .unwrap()
        .to_ascii_lowercase();
    for name in ["mcp-session-id", "last-event-id"] {
        assert!(
            allowed_headers.contains(name),
            "preflight allow-headers missing {name}: {allowed_headers}"
        );
    }
}

#[sqlx::test]
async fn transport_accept_content_type_and_body_limit(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP transport", Some("read")).await;

    for request in [
        McpRequest::post(initialize_body(100, "2025-06-18"))
            .token(&key.token)
            .accept(None),
        McpRequest::post(initialize_body(101, "2025-06-18"))
            .token(&key.token)
            .accept(Some("application/json")),
    ] {
        let (status, _headers, bytes) = send_mcp(&router, request).await;
        assert_eq!(status, StatusCode::NOT_ACCEPTABLE, "body: {bytes:?}");
        assert!(String::from_utf8_lossy(&bytes).contains("Not Acceptable"));
    }

    for request in [
        McpRequest::post(initialize_body(102, "2025-06-18"))
            .token(&key.token)
            .content_type(Some("text/plain")),
        McpRequest::post(initialize_body(103, "2025-06-18"))
            .token(&key.token)
            .content_type(None),
    ] {
        let (status, _headers, bytes) = send_mcp(&router, request).await;
        assert_eq!(
            status,
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
            "body: {bytes:?}"
        );
        assert!(String::from_utf8_lossy(&bytes).contains("Unsupported Media Type"));
    }

    let oversized = json!({
        "jsonrpc": "2.0",
        "id": 104,
        "method": "initialize",
        "params": {
            "protocolVersion": "2025-06-18",
            "capabilities": {},
            "clientInfo": {"name": "test", "version": "1"},
            "padding": "x".repeat(70 * 1024)
        }
    });
    let (status, _headers, bytes) =
        send_mcp(&router, McpRequest::post(oversized).token(&key.token)).await;
    assert_eq!(status, StatusCode::PAYLOAD_TOO_LARGE, "body: {bytes:?}");
    assert!(String::from_utf8_lossy(&bytes).contains("Payload Too Large"));

    // Exact boundary: 65536 serialized bytes is accepted, 65537 is not.
    let make_padded = |padding: usize| -> Vec<u8> {
        serde_json::to_vec(&json!({
            "jsonrpc": "2.0",
            "id": 105,
            "method": "initialize",
            "params": {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "x".repeat(padding), "version": "1"}
            }
        }))
        .expect("serialize padded initialize")
    };
    let base_len = make_padded(0).len();
    for target in [65536usize, 65537] {
        let serialized = make_padded(target - base_len);
        assert_eq!(serialized.len(), target);
        let (status, headers, bytes) =
            send_mcp(&router, McpRequest::post_raw(serialized).token(&key.token)).await;
        if target == 65536 {
            let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
            assert_eq!(body["result"]["protocolVersion"], "2025-06-18");
        } else {
            assert_eq!(status, StatusCode::PAYLOAD_TOO_LARGE, "body: {bytes:?}");
            assert!(
                String::from_utf8_lossy(&bytes)
                    .contains("Payload Too Large: request body exceeds 65536 bytes"),
                "body: {bytes:?}"
            );
        }
    }
}

#[sqlx::test]
async fn search_query_length_is_bounded(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP query length", Some("read")).await;

    let allowed = tool_call_ok(
        &router,
        &key.token,
        115,
        "search_foods",
        json!({"query": "q".repeat(256)}),
    )
    .await;
    assert_eq!(allowed["items"], json!([]));

    let text = tool_call_err_exact(
        &router,
        &key.token,
        116,
        "search_foods",
        json!({"query": "q".repeat(257)}),
        "query must be at most 256 characters",
    )
    .await;
    assert_safe_tool_error_text(&text);

    // Rune counting, not bytes: "é" is 2 bytes in UTF-8 but 1 char.
    let unicode_ok = tool_call_ok(
        &router,
        &key.token,
        117,
        "search_foods",
        json!({"query": "é".repeat(256)}),
    )
    .await;
    assert_eq!(unicode_ok["items"], json!([]));

    let unicode_text = tool_call_err_exact(
        &router,
        &key.token,
        118,
        "search_foods",
        json!({"query": "é".repeat(257)}),
        "query must be at most 256 characters",
    )
    .await;
    assert_safe_tool_error_text(&unicode_text);

    // Empty and whitespace-only queries: pinned parity with REST (both
    // return no items, verified by probe).
    for (query, encoded) in [("", ""), ("   ", "%20%20%20")] {
        let mcp = tool_call_ok(
            &router,
            &key.token,
            119,
            "search_foods",
            json!({"query": query}),
        )
        .await;
        let rest: Value = get_json(&router, &format!("/api/foods/search?q={encoded}"), &user).await;
        assert_eq!(
            mcp["items"], rest["items"],
            "query {query:?} must match REST"
        );
        assert_eq!(mcp["items"], json!([]), "query {query:?} absolute pin");
    }
}

#[sqlx::test]
async fn mcp_errors_and_tool_failures(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product_id = seed_product(&router, &user, "MCP Error Food", 120).await;
    seed_log(&router, &user, &product_id, "2026-10-01", 100).await;
    let key = create_mcp_api_key(&router, &user, "MCP errors", Some("read")).await;

    // Malformed JSON (verify-first pin against landed rmcp 3.10): HTTP 415
    // with a plain-text deserialize error body — no JSON-RPC error envelope,
    // no content-type, and no tool-result fields.
    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post_raw("not valid json".to_owned()).token(&key.token),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::UNSUPPORTED_MEDIA_TYPE,
        "rmcp documents a 415 transport rejection for non-JSON bodies: {bytes:?}"
    );
    assert!(
        headers.get(header::CONTENT_TYPE).is_none(),
        "malformed-JSON rejection is pinned text, not JSON: {headers:?}"
    );
    let malformed_body = String::from_utf8_lossy(&bytes);
    assert!(
        malformed_body.contains("fail to deserialize request body"),
        "unexpected malformed-json body: {malformed_body}"
    );
    assert!(
        !malformed_body.contains("structuredContent") && !malformed_body.contains("\"isError\""),
        "malformed JSON reached tool dispatch: {malformed_body}"
    );

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(json!({"jsonrpc":"2.0","id":110,"method":"no/such","params":{}}))
            .token(&key.token),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_rpc_error(&body, -32601);
    assert_eq!(body["error"]["message"], "no/such");

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tool_call_body(111, "no_such_tool", json!({}))).token(&key.token),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_rpc_error(&body, -32602);
    assert_eq!(body["error"]["message"], "tool not found");

    let text = tool_call_err_exact(
        &router,
        &key.token,
        112,
        "search_foods",
        json!({"query": "anything", "scope": "private"}),
        "failed to deserialize parameters: unknown variant `private`, expected one of `all`, `custom`, `history`",
    )
    .await;
    assert_safe_tool_error_text(&text);

    let text = tool_call_err_exact(
        &router,
        &key.token,
        113,
        "get_daily_summary",
        json!({"from_date": "not-a-date", "to_date": "2026-10-01"}),
        "from_date must be a YYYY-MM-DD date",
    )
    .await;
    assert_safe_tool_error_text(&text);

    let text = tool_call_err_exact(
        &router,
        &key.token,
        114,
        "get_daily_summary",
        json!({"from_date": "2026-10-02", "to_date": "2026-10-01"}),
        "from_date must be on or before to_date",
    )
    .await;
    assert_safe_tool_error_text(&text);

    let text = tool_call_err_exact(
        &router,
        &key.token,
        115,
        "get_food",
        json!({"food_id": Uuid::new_v4().to_string()}),
        "food not found",
    )
    .await;
    assert_safe_tool_error_text(&text);

    // Broken dependency: the summary tool must fail as a safe tool error.
    // The table is restored BEFORE the asserts (the #[sqlx::test] database
    // is per-test, so this cannot leak) and a positive control proves the
    // restore took effect.
    sqlx::query("ALTER TABLE food_log_nutrients RENAME TO food_log_nutrients_mcp_broken")
        .execute(&pool)
        .await
        .expect("break summary dependency");
    let body = send_tool_call(
        &router,
        &key.token,
        116,
        "get_daily_summary",
        json!({"from_date": "2026-10-01", "to_date": "2026-10-01"}),
    )
    .await;
    sqlx::query("ALTER TABLE food_log_nutrients_mcp_broken RENAME TO food_log_nutrients")
        .execute(&pool)
        .await
        .expect("restore summary dependency");
    let text = assert_tool_error_exact(&body, "internal service error");
    assert_safe_tool_error_text(&text);

    assert_eq!(
        summary_energy(router.clone(), key.token.clone(), "2026-10-01").await,
        "120",
        "summary must work again after restoring the renamed table"
    );
}

/// Strict `YYYY-MM-DD` dates are promised by the tool descriptions, so every
/// date field must reject non-padded / malformed values before any lenient
/// parse. The exact landed fragment is `"<field> must be a YYYY-MM-DD date"`.
#[sqlx::test]
async fn non_padded_dates_are_rejected(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP strict dates", Some("read")).await;

    let bad_values = [
        "2026-1-1",
        "2026-1-01",
        "2026-01-1",
        "26-01-01",
        "2026/01/01",
        "2026-02-30",
        "not-a-date",
        "",
        "2026-01-01T00:00:00Z",
        " 2026-01-01",
    ];

    for bad in bad_values {
        let text = tool_call_err_exact(
            &router,
            &key.token,
            1131,
            "get_daily_summary",
            json!({"from_date": bad, "to_date": "2026-10-01"}),
            "from_date must be a YYYY-MM-DD date",
        )
        .await;
        assert_safe_tool_error_text(&text);

        let text = tool_call_err_exact(
            &router,
            &key.token,
            1132,
            "get_daily_summary",
            json!({"from_date": "2026-10-01", "to_date": bad}),
            "to_date must be a YYYY-MM-DD date",
        )
        .await;
        assert_safe_tool_error_text(&text);

        let text = tool_call_err_exact(
            &router,
            &key.token,
            1133,
            "list_logs",
            json!({"log_date": bad}),
            "log_date must be a YYYY-MM-DD date",
        )
        .await;
        assert_safe_tool_error_text(&text);
    }
}

#[sqlx::test]
async fn invalid_tools_call_envelopes_are_pinned(pool: PgPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP envelopes", Some("read")).await;

    // Verify-first pins (probed against landed rmcp): envelope-level
    // malformations that rmcp cannot even route to a tool return RPC
    // -32601 with message "tools/call"; envelopes rmcp routes to the tool
    // with unusable arguments (absent or null) surface as tool errors.
    let rpc_cases: Vec<Value> = vec![
        json!({"jsonrpc":"2.0","id":1,"method":"tools/call"}),
        json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"arguments":{"query":"x"}}}),
        json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_foods","arguments":[]}}),
        json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_foods","arguments":"x"}}),
    ];
    for envelope in rpc_cases {
        let (status, headers, bytes) = send_mcp(
            &router,
            McpRequest::post(envelope.clone()).token(&key.token),
        )
        .await;
        let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
        assert_rpc_error(&body, -32601);
        assert_eq!(
            body["error"]["message"], "tools/call",
            "envelope {envelope} must fail at rmcp routing"
        );
        // Real pin on the RPC-error body itself (the old check probed
        // `body["result"]`, which is Null here, so it could never fail):
        // `result` must be present-but-null and the error object must carry
        // exactly `code` + `message` — no tool-result envelope at all.
        assert_eq!(
            body["result"],
            Value::Null,
            "RPC error must not carry a tool result: {body}"
        );
        let error_keys: Vec<&str> = body["error"]
            .as_object()
            .unwrap_or_else(|| panic!("RPC error object missing: {body}"))
            .keys()
            .map(String::as_str)
            .collect();
        assert_eq!(
            error_keys,
            ["code", "message"],
            "RPC error object must carry exactly code+message: {body}"
        );
    }

    let tool_error_cases: Vec<Value> = vec![
        json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_foods"}}),
        json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_foods","arguments":null}}),
    ];
    for envelope in tool_error_cases {
        let (status, headers, bytes) = send_mcp(
            &router,
            McpRequest::post(envelope.clone()).token(&key.token),
        )
        .await;
        let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
        let text = assert_tool_error_exact(
            &body,
            "failed to deserialize parameters: missing field `query`",
        );
        // Real `structuredContent`-absence check on an actual tool-error
        // result object (here `result` is an object, so the key lookup can
        // genuinely fail) — replaces the old tautological probe of the
        // Null result on RPC-error bodies above.
        assert!(
            body["result"]
                .as_object()
                .is_some_and(|result| !result.contains_key("structuredContent")),
            "tool-error result must not carry structuredContent: {body}"
        );
        assert!(
            text.contains("missing field `query`"),
            "envelope {envelope} detail: {text:?}"
        );
        assert_safe_tool_error_text(&text);
    }
}

#[sqlx::test]
async fn per_tool_invalid_params_are_tool_errors(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let profile = profile_id(&router, &user).await;
    let key = create_mcp_api_key(&router, &user, "MCP invalid params", Some("read")).await;
    assert_eq!(count_logs_for_user(&pool, &profile).await, 0);

    // Every row is a well-formed envelope with bad tool arguments, so rmcp
    // surfaces a tool error whose text starts with the deserialize wrapper.
    let cases: Vec<(&str, Value, &str)> = vec![
        (
            "get_food",
            json!({}),
            "failed to deserialize parameters: missing field `food_id`",
        ),
        (
            "get_food",
            json!({"food_id": null}),
            "failed to deserialize parameters: invalid type: null, expected a formatted UUID string",
        ),
        (
            "get_food",
            json!({"food_id": "not-a-uuid"}),
            "failed to deserialize parameters: UUID parsing failed: invalid character: found `n` at 0",
        ),
        (
            "get_food",
            json!({"food_id": 123}),
            "failed to deserialize parameters: invalid type: integer `123`, expected a formatted UUID string",
        ),
        (
            "search_foods",
            json!({}),
            "failed to deserialize parameters: missing field `query`",
        ),
        (
            "search_foods",
            json!({"query": null}),
            "failed to deserialize parameters: invalid type: null, expected a string",
        ),
        (
            "search_foods",
            json!({"query": 42}),
            "failed to deserialize parameters: invalid type: integer `42`, expected a string",
        ),
        (
            "search_foods",
            json!({"query": "x", "scope": 7}),
            "failed to deserialize parameters: invalid type: integer `7`, expected string or map",
        ),
    ];
    for (tool, arguments, expected) in cases {
        let text = tool_call_err_exact(&router, &key.token, 7, tool, arguments, expected).await;
        assert_safe_tool_error_text(&text);
    }

    assert_eq!(
        count_logs_for_user(&pool, &profile).await,
        0,
        "invalid read params must not write state"
    );
}

#[sqlx::test]
async fn ping_method_returns_empty_result(pool: PgPool) {
    // Verify-first (probed): the landed rmcp server answers `ping` itself.
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP ping", Some("read")).await;

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(json!({"jsonrpc":"2.0","id":1,"method":"ping"})).token(&key.token),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_eq!(body["result"], json!({}));
    assert_no_session_headers(&headers);
}

#[sqlx::test]
async fn last_used_at_updates_on_success_but_not_failed_auth(pool: PgPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP last used", Some("read")).await;

    assert!(last_used_at(&pool, &key.id).await.is_none());

    let (status, _headers, _bytes) = send(
        &router,
        preflight("https://evil.example", "localhost", "authorization"),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    // `preflight()` carries no Authorization header, so this pins only that
    // a credential-less preflight does not authenticate; the credentialed
    // contrast is the successful call immediately below, which must set
    // last_used_at on this same key.
    assert!(
        last_used_at(&pool, &key.id).await.is_none(),
        "credential-less CORS preflight must not touch last_used_at"
    );

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tool_call_body(
            120,
            "search_foods",
            json!({"query": "last-used-success"}),
        ))
        .token(&key.token),
    )
    .await;
    let _ = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    let touched = last_used_at(&pool, &key.id)
        .await
        .expect("successful MCP call must update last_used_at");

    revoke_api_key(&router, &user, &key.id).await;
    let sentinel = "calco_pat_sentinel_should_not_leak";
    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tools_list_body(121)).token(sentinel),
    )
    .await;
    let body = auth_body(&bytes);
    assert_auth_error(status, &headers, &body);
    assert!(!String::from_utf8_lossy(&bytes).contains(sentinel));
    assert_eq!(
        last_used_at(&pool, &key.id).await,
        Some(touched),
        "failed authentication changed last_used_at"
    );
}

#[sqlx::test]
async fn last_used_at_refreshes_after_throttle_window(pool: PgPool) {
    // The 60s refresh throttle means an immediate second call must NOT move
    // last_used_at; backdating (never sleeping) past the window must let
    // the next successful call refresh it again.
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP last used throttle", Some("read")).await;

    let _ = list_tools(&router, &key.token, 1).await;
    let first = last_used_at(&pool, &key.id)
        .await
        .expect("first successful call must set last_used_at");

    let _ = list_tools(&router, &key.token, 2).await;
    assert_eq!(
        last_used_at(&pool, &key.id).await,
        Some(first),
        "immediate second call must be throttled (pinned 60s refresh window)"
    );

    backdate_last_used_at(&pool, &key.id, 120).await;
    let backdated = last_used_at(&pool, &key.id)
        .await
        .expect("backdated last_used_at");
    assert!(
        backdated < first,
        "backdate helper must move last_used_at into the past: {backdated} !< {first}"
    );

    let _ = list_tools(&router, &key.token, 3).await;
    let refreshed = last_used_at(&pool, &key.id)
        .await
        .expect("refreshed last_used_at");
    assert_ne!(
        refreshed, backdated,
        "call after throttle window must refresh"
    );
    assert!(
        refreshed > backdated,
        "refreshed last_used_at {refreshed} must be after backdated {backdated}"
    );
}

#[sqlx::test]
async fn tool_errors_touch_last_used_at_after_successful_auth(pool: PgPool) {
    // A tool error is not an auth failure: authentication succeeded, so the
    // key's last_used_at heartbeat still fires.
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP tool error heartbeat", Some("read")).await;
    assert!(last_used_at(&pool, &key.id).await.is_none());

    let text = tool_call_err_exact(
        &router,
        &key.token,
        1,
        "get_food",
        json!({"food_id": Uuid::new_v4().to_string()}),
        "food not found",
    )
    .await;
    assert_safe_tool_error_text(&text);
    assert!(
        last_used_at(&pool, &key.id).await.is_some(),
        "successful auth with a failing tool must still update last_used_at"
    );
}
