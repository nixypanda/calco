use axum::http::{StatusCode, header};
use calco_backend::db::DbPool;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::common::mcp::*;
use crate::common::*;

const READ_TOOLS: [&str; 9] = [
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

const WRITE_TOOLS: [&str; 8] = [
    "create_ad_hoc_log",
    "create_custom_food",
    "create_log",
    "create_logs_batch",
    "delete_custom_food",
    "delete_log",
    "update_custom_food",
    "update_log",
];

fn write_tool_args(name: &str) -> Value {
    let id = Uuid::new_v4();
    let log = json!({
        "log_date": "2026-10-01",
        "item": {"type": "product", "id": id},
        "quantity": {"amount": 100, "unit": "g"}
    });
    let food = json!({"name": "Probe", "nutrients": [], "servings": []});
    match name {
        "create_ad_hoc_log" => json!({
            "log_date": "2026-10-01",
            "name": "Probe",
            "quantity": {"amount": 1, "unit": "serving"},
            "nutrients": []
        }),
        "create_custom_food" => food,
        "update_custom_food" => {
            json!({"food_id": id, "name": "Probe", "nutrients": [], "servings": []})
        }
        "create_log" => log,
        "create_logs_batch" => json!({"items": [log]}),
        "delete_custom_food" => json!({"food_id": id}),
        "delete_log" | "update_log" => json!({"log_id": id}),
        other => panic!("no probe arguments for {other}"),
    }
}

fn auth_body(bytes: &[u8]) -> Value {
    serde_json::from_slice(bytes).unwrap_or_else(|error| {
        panic!(
            "failed to parse auth error JSON: {error}\nbody: {}",
            String::from_utf8_lossy(bytes)
        )
    })
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn stateless_transport_answers_initialize_ping_and_notifications(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP transport", Some("read")).await;

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(initialize_body(1, "2025-06-18"))
            .token(&key.token)
            .header(MCP_SESSION_HEADER, "bogus-session"),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_no_session_headers(&headers);
    assert_eq!(body["result"]["protocolVersion"], "2025-06-18");
    assert_eq!(body["result"]["serverInfo"]["name"], "calco");
    assert!(body["result"]["capabilities"]["tools"].is_object());

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(json!({"jsonrpc": "2.0", "id": 2, "method": "ping"})).token(&key.token),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_eq!(body["result"], json!({}));

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(notification_body("notifications/initialized")).token(&key.token),
    )
    .await;
    assert_status(status, StatusCode::ACCEPTED, &bytes);
    assert_no_session_headers(&headers);

    for request in [
        McpRequest::get()
            .token(&key.token)
            .accept(Some("text/event-stream")),
        McpRequest::delete().token(&key.token),
    ] {
        let (status, headers, _bytes) = send_mcp(&router, request).await;
        assert_eq!(status, StatusCode::METHOD_NOT_ALLOWED);
        assert_eq!(headers.get(header::ALLOW).unwrap(), "POST");
    }
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn tools_list_and_write_access_follow_the_key_scope(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let profile = profile_id(&router, &user).await;
    let read = create_mcp_api_key(&router, &user, "MCP read", Some("read")).await;
    let write = create_mcp_api_key(&router, &user, "MCP write", Some("read_write")).await;

    let read_tools = list_tools(&router, &read.token, 1).await;
    assert_eq!(sorted_tool_names(&read_tools), READ_TOOLS);
    for tool in &read_tools {
        assert_eq!(tool["annotations"]["readOnlyHint"], true, "{tool}");
    }
    assert_eq!(
        tool_named(&read_tools, "search_foods")["inputSchema"]["properties"]["query"]["maxLength"],
        256
    );

    let all_tools = list_tools(&router, &write.token, 2).await;
    let mut expected: Vec<&str> = READ_TOOLS.iter().chain(&WRITE_TOOLS).copied().collect();
    expected.sort_unstable();
    assert_eq!(sorted_tool_names(&all_tools), expected);
    assert_no_ownership_properties(&all_tools);
    for name in WRITE_TOOLS {
        let tool = tool_named(&all_tools, name);
        assert_eq!(tool["annotations"]["readOnlyHint"], false, "{tool}");
        assert_eq!(
            tool["annotations"]["destructiveHint"],
            name.starts_with("delete_"),
            "{tool}"
        );
    }

    // The tool list depends on the caller, so cache hints must be private.
    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/list",
            "params": {
                "_meta": {
                    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                    "io.modelcontextprotocol/clientCapabilities": {}
                }
            }
        }))
        .token(&read.token)
        .protocol_version(Some("2026-07-28"))
        .header("mcp-method", "tools/list"),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_eq!(body["result"]["ttlMs"], 0, "{body}");
    assert_eq!(body["result"]["cacheScope"], "private", "{body}");

    // Write tools are hidden from read keys and also refuse them on call.
    for (id, name) in (10..).zip(WRITE_TOOLS) {
        tool_call_err_exact(
            &router,
            &read.token,
            id,
            name,
            write_tool_args(name),
            "read_write API key scope required",
        )
        .await;
    }
    assert_eq!(count_logs_for_user(&pool, &profile).await, 0);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn bearer_api_key_is_required_and_tracked(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP auth", Some("read")).await;
    let expired = create_mcp_api_key(&router, &user, "MCP expired", Some("read")).await;
    let revoked = create_mcp_api_key(&router, &user, "MCP revoked", Some("read")).await;
    expire_api_key(&pool, &expired.id).await;
    revoke_api_key(&router, &user, &revoked.id).await;

    let rejected = [
        McpRequest::post(tools_list_body(1)),
        McpRequest::post(tools_list_body(2)).cookie(&user),
        McpRequest::post(tools_list_body(3)).authorization("Basic abc"),
        McpRequest::post(tools_list_body(4)).token("calco_pat_unknown"),
        McpRequest::post(tools_list_body(5)).token(&expired.token),
        McpRequest::post(tools_list_body(6)).token(&revoked.token),
        McpRequest::get(),
    ];
    for request in rejected {
        let (status, headers, bytes) = send_mcp(&router, request).await;
        assert_auth_error(status, &headers, &auth_body(&bytes));
    }
    assert!(last_used_at(&pool, &key.id).await.is_none());
    assert!(last_used_at(&pool, &expired.id).await.is_none());

    // A tool error still counts as a successful authentication.
    tool_call_err_exact(
        &router,
        &key.token,
        7,
        "get_food",
        json!({"food_id": Uuid::new_v4()}),
        "food not found",
    )
    .await;
    assert!(last_used_at(&pool, &key.id).await.is_some());
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn host_origin_and_cors_are_enforced(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP host", Some("read")).await;

    let (status, _headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tools_list_body(1))
            .token(&key.token)
            .host("evil.example"),
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN, "body: {bytes:?}");

    let custom = app_with_config(
        pool,
        test_config_with_mcp(&["https://app.example"], &["mcp.example.test"]),
    )
    .await;

    let (status, headers, bytes) = send_mcp(
        &custom,
        McpRequest::post(tools_list_body(2))
            .token(&key.token)
            .host("mcp.example.test:8443")
            .header(header::ORIGIN.as_str(), "https://app.example"),
    )
    .await;
    let _ = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_eq!(
        headers.get(header::ACCESS_CONTROL_ALLOW_ORIGIN).unwrap(),
        "https://app.example"
    );

    let (status, _headers, bytes) = send_mcp(
        &custom,
        McpRequest::post(tools_list_body(3))
            .token(&key.token)
            .host("localhost"),
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN, "body: {bytes:?}");

    let (status, _headers, bytes) = send_mcp(
        &custom,
        McpRequest::post(tools_list_body(4))
            .token(&key.token)
            .host("mcp.example.test")
            .header(header::ORIGIN.as_str(), "https://evil.example"),
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN, "body: {bytes:?}");

    let (status, headers, _bytes) = send(
        &custom,
        preflight(
            "https://app.example",
            "mcp.example.test",
            "authorization,content-type,mcp-protocol-version",
        ),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        headers.get(header::ACCESS_CONTROL_ALLOW_ORIGIN).unwrap(),
        "https://app.example"
    );
    let allowed = headers
        .get(header::ACCESS_CONTROL_ALLOW_HEADERS)
        .unwrap()
        .to_str()
        .unwrap()
        .to_ascii_lowercase();
    for name in ["authorization", "content-type", "mcp-protocol-version"] {
        assert!(allowed.contains(name), "missing {name}: {allowed}");
    }
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn transport_rejects_bad_headers_and_oversized_bodies(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let key = create_mcp_api_key(&router, &user, "MCP limits", Some("read")).await;

    let cases = [
        (
            McpRequest::post(tools_list_body(1))
                .token(&key.token)
                .accept(Some("application/json")),
            StatusCode::NOT_ACCEPTABLE,
        ),
        (
            McpRequest::post(tools_list_body(2))
                .token(&key.token)
                .content_type(Some("text/plain")),
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
        ),
        (
            McpRequest::post(json!({
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/list",
                "params": {"padding": "x".repeat(64 * 1024)}
            }))
            .token(&key.token),
            StatusCode::PAYLOAD_TOO_LARGE,
        ),
    ];
    for (request, expected) in cases {
        let (status, _headers, bytes) = send_mcp(&router, request).await;
        assert_eq!(status, expected, "body: {bytes:?}");
    }
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn protocol_and_tool_failures_use_their_own_envelopes(pool: DbPool) {
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "MCP Error Food", 120).await;
    seed_log(&router, &user, &product, "2026-10-01", 100).await;
    let key = create_mcp_api_key(&router, &user, "MCP errors", Some("read")).await;

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(json!({"jsonrpc": "2.0", "id": 1, "method": "no/such"})).token(&key.token),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_rpc_error(&body, -32601);

    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tool_call_body(2, "no_such_tool", json!({}))).token(&key.token),
    )
    .await;
    let body = assert_json_response(status, &headers, &bytes, StatusCode::OK);
    assert_rpc_error(&body, -32602);

    tool_call_err(
        &router,
        &key.token,
        3,
        "get_food",
        json!({"food_id": "not-a-uuid"}),
        "failed to deserialize parameters",
    )
    .await;
    tool_call_err_exact(
        &router,
        &key.token,
        4,
        "list_logs",
        json!({"log_date": "2026-1-1"}),
        "log_date must be a YYYY-MM-DD date",
    )
    .await;
    tool_call_err_exact(
        &router,
        &key.token,
        5,
        "search_foods",
        json!({"query": "q".repeat(257)}),
        "query must be at most 256 characters",
    )
    .await;

    sqlx::query("ALTER TABLE food_log_nutrients RENAME TO food_log_nutrients_broken")
        .execute(&pool)
        .await
        .expect("break summary dependency");
    tool_call_err_exact(
        &router,
        &key.token,
        6,
        "get_daily_summary",
        json!({"from_date": "2026-10-01", "to_date": "2026-10-01"}),
        "internal service error",
    )
    .await;
}
