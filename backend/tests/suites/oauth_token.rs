//! OAuth token endpoint + minted-key lifecycle integration tests (T2b).
//!
//! Covers plan §B O11-O19/O24/O25 adapted to the landed implementation.
//! Every error path pins the exact `{"error","error_description"}` body
//! (whole-object equality) and asserts no state changed (key counts / code
//! rows), per the mutation-report quality bar. Deviations from the plan are
//! pinned with comments where harmless.

use std::sync::Arc;

use axum::http::{HeaderMap, Method, StatusCode, header};
use chrono::{DateTime, Utc};
use serde_json::{Value, json};
use sqlx::PgPool;
use uuid::Uuid;

use crate::common::mcp::*;
use crate::common::oauth::*;
use crate::common::*;

// ─── Pinned token-error bodies (api/oauth.rs token_error_parts) ─────────────

fn invalid_grant_body() -> Value {
    json!({"error": "invalid_grant", "error_description": "The authorization grant is invalid or expired"})
}

fn invalid_request_body() -> Value {
    json!({"error": "invalid_request", "error_description": "The request is invalid"})
}

fn unsupported_grant_type_body() -> Value {
    json!({"error": "unsupported_grant_type", "error_description": "The grant type is not supported"})
}

fn invalid_target_body() -> Value {
    json!({"error": "invalid_target", "error_description": "The requested resource is invalid"})
}

fn temporarily_unavailable_body() -> Value {
    json!({"error": "temporarily_unavailable", "error_description": "Revoke an unused API key in CalCo Settings and try again"})
}

// ─── Local helpers ───────────────────────────────────────────────────────────

fn object_keys_sorted(value: &Value) -> Vec<String> {
    let mut keys: Vec<String> = value
        .as_object()
        .unwrap_or_else(|| panic!("expected JSON object: {value}"))
        .keys()
        .cloned()
        .collect();
    keys.sort();
    keys
}

/// Exact token-error pin: status, both cache headers, whole-object body.
fn assert_token_error(
    case: &str,
    status: StatusCode,
    headers: &HeaderMap,
    body: &Value,
    expected_status: StatusCode,
    expected_body: &Value,
) {
    assert_eq!(status, expected_status, "{case}: status, body: {body}");
    assert_eq!(
        header_str(headers, header::CACHE_CONTROL.as_str()),
        "no-store",
        "{case}: Cache-Control"
    );
    assert_eq!(header_str(headers, "pragma"), "no-cache", "{case}: Pragma");
    assert_eq!(body, expected_body, "{case}: error body");
    assert_eq!(
        object_keys_sorted(body),
        ["error", "error_description"],
        "{case}: error keys must be exactly error/error_description"
    );
}

/// Exact success-shape pin; returns the access token.
fn assert_token_success_shape(
    case: &str,
    body: &Value,
    expected_scope: &str,
    code: &str,
) -> String {
    assert_eq!(
        object_keys_sorted(body),
        ["access_token", "scope", "token_type"],
        "{case}: success keys, body: {body}"
    );
    assert_eq!(body["token_type"], "Bearer", "{case}");
    assert_eq!(body["scope"], expected_scope, "{case}");
    let token = body["access_token"]
        .as_str()
        .unwrap_or_else(|| panic!("{case}: access_token must be a string: {body}"))
        .to_string();
    assert!(
        token.starts_with("calco_pat_"),
        "{case}: token prefix: {token}"
    );
    assert_eq!(token.len(), 53, "{case}: token length: {token}");
    assert_ne!(token, code, "{case}: token must differ from code");
    token
}

async fn api_key_counts(pool: &PgPool, identity_id: Uuid) -> (i64, i64) {
    let total: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM api_keys WHERE identity_id = $1")
        .bind(identity_id)
        .fetch_one(pool)
        .await
        .expect("count api keys");
    let active: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM api_keys WHERE identity_id = $1 AND revoked_at IS NULL",
    )
    .bind(identity_id)
    .fetch_one(pool)
    .await
    .expect("count active api keys");
    (total, active)
}

async fn code_row_for_code(pool: &PgPool, raw_code: &str) -> OAuthCodeRow {
    let hash = code_hash_hex(raw_code);
    oauth_code_rows(pool)
        .await
        .into_iter()
        .find(|row| row.code_hash == hash)
        .unwrap_or_else(|| panic!("no code row for hash {hash}"))
}

async fn key_revoked_at(pool: &PgPool, key_id: Uuid) -> Option<DateTime<Utc>> {
    sqlx::query_scalar("SELECT revoked_at FROM api_keys WHERE id = $1")
        .bind(key_id)
        .fetch_one(pool)
        .await
        .expect("read api key revoked_at")
}

/// `replayed_at` is not part of the shared `OAuthCodeRow` probe, so read it
/// directly by the code hash (same SELECT the code-repo suite uses).
async fn code_replayed_at(pool: &PgPool, raw_code: &str) -> Option<DateTime<Utc>> {
    sqlx::query_scalar("SELECT replayed_at FROM oauth_authorization_codes WHERE code_hash = $1")
        .bind(code_hash_hex(raw_code))
        .fetch_one(pool)
        .await
        .expect("read oauth code replayed_at")
}

async fn token_owner_username(pool: &PgPool, token: &str) -> String {
    let hash = sha256_hex(token);
    sqlx::query_scalar(
        "SELECT i.username FROM api_keys k JOIN identities i ON i.id = k.identity_id \
         WHERE k.token_hash = $1",
    )
    .bind(hash)
    .fetch_one(pool)
    .await
    .expect("read token owner username")
}

fn oauth_create_args(product_id: &str, log_date: &str) -> Value {
    json!({
        "log_date": log_date,
        "meal_slot": "lunch",
        "device_timezone": "Asia/Kolkata",
        "item": {"type": "product", "id": product_id},
        "quantity": {"amount": 150, "unit": "g"},
        "notes": "OAuth token test"
    })
}

fn item_names_sorted(items: &[Value]) -> Vec<String> {
    let mut names: Vec<String> = items
        .iter()
        .map(|item| {
            item["name"]
                .as_str()
                .unwrap_or_else(|| panic!("api key item has no name: {item}"))
                .to_string()
        })
        .collect();
    names.sort();
    names
}

async fn assert_mcp_token_rejected(router: &axum::Router, token: &str, case: &str) {
    let (status, headers, bytes) =
        send_mcp(router, McpRequest::post(tools_list_body(99)).token(token)).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED, "{case}");
    assert_www_authenticate_oauth(&headers, OAUTH_BASE);
    let body: Value = serde_json::from_slice(&bytes).expect("MCP 401 body is JSON");
    assert_eq!(body["error"]["code"], "invalid_api_key", "{case}: {body}");
}

async fn fresh_oauth_code(router: &axum::Router, cookie: &str) -> String {
    approve_flow(router, cookie, &AuthorizeParams::default()).await
}

/// Exchange expecting success; returns the access token.
async fn exchange_ok(router: &axum::Router, code: &str) -> String {
    let (status, headers, body) = exchange(router, code, OAUTH_VERIFIER).await;
    assert_eq!(status, StatusCode::OK, "exchange_ok: {body}");
    assert_token_cache_headers(&headers);
    assert_token_success_shape("exchange_ok", &body, "read_write", code)
}

// ─── 1. Centrepiece: success shape + minted key works everywhere ─────────────

#[sqlx::test]
async fn token_success_shape_minted_key_works_on_mcp_rest_and_is_listed(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "OAuth Token Flow Food", 100).await;
    let profile = profile_id(&router, &user).await;
    assert_eq!(count_logs_for_user(&pool, &profile).await, 0);

    let code = fresh_oauth_code(&router, &user).await;
    assert_eq!(code.len(), 43, "code: {code}");

    // Pre-exchange code row: hashed only, exact fields, 120 s TTL.
    let rows = oauth_code_rows(&pool).await;
    assert_eq!(count_oauth_codes(&pool).await, 1);
    assert_eq!(rows.len(), 1);
    let row = &rows[0];
    assert_eq!(
        row.code_hash,
        sha256_hex(&code),
        "stored hash is sha256(code)"
    );
    assert_ne!(row.code_hash, code, "raw code must never be stored");
    assert_eq!(row.client_id, OAUTH_CLIENT_ID);
    assert_eq!(row.client_name, "OpenCode");
    assert_eq!(row.redirect_uri, OAUTH_REDIRECT_URI);
    assert_eq!(row.code_challenge, OAUTH_CHALLENGE);
    assert_eq!(row.scope, "read_write");
    assert_eq!(row.resource.as_deref(), Some(OAUTH_RESOURCE));
    assert_eq!(row.consumed_at, None);
    assert_eq!(row.api_key_id, None);
    // Boundary at exactly 120 s is not clock-testable here; the stored
    // interval pins the TTL exactly instead (plan §E.1).
    assert_eq!(
        (row.expires_at - row.created_at).num_seconds(),
        120,
        "code TTL must be exactly 120 s"
    );
    let identity_id = identity_id_for_username(&pool, "tester").await;
    assert_eq!(row.identity_id, identity_id);
    assert_eq!(
        api_key_counts(&pool, identity_id).await,
        (0, 0),
        "no key before exchange"
    );

    // Token exchange: exact shape + cache headers.
    let (status, headers, body) = exchange_full(&router, &token_fields(&code)).await;
    assert_eq!(status, StatusCode::OK, "body: {body}");
    assert_token_cache_headers(&headers);
    assert!(
        header_str(&headers, header::CONTENT_TYPE.as_str()).starts_with("application/json"),
        "token success content-type: {headers:?}"
    );
    let token = assert_token_success_shape("success", &body, "read_write", &code);

    // DB after: code consumed + attached; stored token hash matches token.
    let row = code_row_for_code(&pool, &code).await;
    assert!(row.consumed_at.is_some(), "code consumed after exchange");
    let key_id = row.api_key_id.expect("api_key_id attached at mint");
    let stored_hash: String = sqlx::query_scalar("SELECT token_hash FROM api_keys WHERE id = $1")
        .bind(key_id)
        .fetch_one(&pool)
        .await
        .expect("read minted key token_hash");
    assert_eq!(
        stored_hash,
        sha256_hex(&token),
        "DB token_hash == sha256(token)"
    );
    assert_eq!(api_key_counts(&pool, identity_id).await, (1, 1));

    // Listed in Settings > API keys under the exact OAuth name.
    let items = list_api_keys_via_rest(&router, &user).await;
    assert_eq!(items.len(), 1, "items: {items:?}");
    assert_eq!(items[0]["name"], "OAuth: OpenCode");
    assert_eq!(items[0]["scope"], "read_write");
    assert_eq!(items[0]["token_hint"], &token[..18]);
    assert_eq!(
        items[0]["expires_at"],
        Value::Null,
        "OAuth keys never expire"
    );
    let listed_id = items[0]["id"].as_str().expect("listed key id");
    assert_eq!(
        Uuid::parse_str(listed_id).expect("listed id is UUID"),
        key_id
    );
    assert_eq!(
        active_oauth_key_names_for_username(&pool, "tester").await,
        vec!["OAuth: OpenCode".to_string()]
    );

    // Works as a bearer on MCP: tools/list (read_write set) + a real tool call.
    // (Default scope is read_write, so create_log must succeed here; the
    // read-scope negative pair lives in token_read_scope_* below.)
    let tools = list_tools(&router, &token, 2).await;
    assert_eq!(
        sorted_tool_names(&tools),
        [
            "create_log",
            "delete_log",
            "get_daily_summary",
            "get_food",
            "list_logs",
            "search_foods"
        ]
    );
    let created = tool_call_ok(
        &router,
        &token,
        3,
        "create_log",
        oauth_create_args(&product, "2026-11-01"),
    )
    .await;
    let log_id = created["id"].as_str().expect("created log id").to_string();
    Uuid::parse_str(&log_id).expect("created log id is a UUID");
    assert_eq!(count_logs_for_user(&pool, &profile).await, 1);

    // Works as a bearer on a REST read route.
    let rest: Value = get_json_bearer(&router, "/api/logs?log_date=2026-11-01", &token).await;
    let rest_ids: Vec<&str> = rest["items"]
        .as_array()
        .expect("rest items")
        .iter()
        .map(|item| item["id"].as_str().expect("rest log id"))
        .collect();
    assert_eq!(
        rest_ids,
        [log_id.as_str()],
        "REST bearer read must see the MCP-created log"
    );
}

// ─── 2. Wrong verifier: consumes, code dead, no echo, nothing minted ─────────

#[sqlx::test]
async fn token_wrong_verifier_consumes_code_and_mints_nothing(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;
    let code = fresh_oauth_code(&router, &user).await;

    let (status, headers, body) = exchange(&router, &code, OAUTH_WRONG_VERIFIER).await;
    assert_token_error(
        "wrong verifier",
        status,
        &headers,
        &body,
        StatusCode::BAD_REQUEST,
        &invalid_grant_body(),
    );
    // No echo: neither payload string may appear anywhere in the body.
    let body_text = body.to_string();
    assert!(
        !body_text.contains(&code),
        "error echoed the code: {body_text}"
    );
    assert!(
        !body_text.contains(OAUTH_WRONG_VERIFIER),
        "error echoed the verifier: {body_text}"
    );
    assert_eq!(
        api_key_counts(&pool, identity_id).await,
        (0, 0),
        "wrong verifier minted a key"
    );
    assert!(list_api_keys_via_rest(&router, &user).await.is_empty());
    let row = code_row_for_code(&pool, &code).await;
    assert!(
        row.consumed_at.is_some(),
        "wrong verifier must consume the code (single attempt)"
    );
    assert_eq!(row.api_key_id, None);

    // Replay of a code whose first exchange failed: correct verifier is now
    // also invalid_grant (identical body — no oracle), and nothing is revoked
    // because no key was ever minted (DB total stays 0).
    let (status2, headers2, body2) = exchange(&router, &code, OAUTH_VERIFIER).await;
    assert_token_error(
        "correct verifier after wrong verifier",
        status2,
        &headers2,
        &body2,
        StatusCode::BAD_REQUEST,
        &invalid_grant_body(),
    );
    assert_eq!(body2, body, "retry body must be identical (no oracle)");
    assert_eq!(
        api_key_counts(&pool, identity_id).await,
        (0, 0),
        "failed-exchange replay minted/revoked"
    );
    assert!(list_api_keys_via_rest(&router, &user).await.is_empty());
}

// ─── 3. Replay revokes the minted key ────────────────────────────────────────

#[sqlx::test]
async fn token_replay_revokes_the_minted_key(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;
    let code = fresh_oauth_code(&router, &user).await;
    let token = exchange_ok(&router, &code).await;
    let row = code_row_for_code(&pool, &code).await;
    let key_id = row.api_key_id.expect("minted key id");
    assert_eq!(
        key_revoked_at(&pool, key_id).await,
        None,
        "fresh key must be active"
    );
    assert_eq!(
        code_replayed_at(&pool, &code).await,
        None,
        "no replay has happened yet"
    );

    // Positive control: token works before replay.
    assert_eq!(list_tools(&router, &token, 2).await.len(), 6);

    // Replay the identical exchange.
    let (status, headers, body) = exchange(&router, &code, OAUTH_VERIFIER).await;
    assert_token_error(
        "replay",
        status,
        &headers,
        &body,
        StatusCode::BAD_REQUEST,
        &invalid_grant_body(),
    );

    // Minted key is now dead on MCP (401 + exact OAuth challenge) and REST.
    assert_mcp_token_rejected(&router, &token, "replayed token on MCP").await;
    let (rest_status, _h, rest_bytes) = send(
        &router,
        bearer_empty_request(Method::GET, "/api/logs?log_date=2026-11-01", &token),
    )
    .await;
    assert_eq!(
        rest_status,
        StatusCode::UNAUTHORIZED,
        "replayed token on REST read"
    );
    let rest_body: Value = serde_json::from_slice(&rest_bytes).expect("REST 401 JSON");
    assert_eq!(
        rest_body["error"]["code"], "invalid_api_key",
        "REST body: {rest_body}"
    );

    // Absent from the key list; DB revoked_at set; code row still points at it.
    assert!(
        list_api_keys_via_rest(&router, &user).await.is_empty(),
        "revoked key must not be listed"
    );
    assert!(
        key_revoked_at(&pool, key_id).await.is_some(),
        "replay must set api_keys.revoked_at"
    );
    assert_eq!(api_key_counts(&pool, identity_id).await, (1, 0));
    let row_after = code_row_for_code(&pool, &code).await;
    assert_eq!(
        row_after.api_key_id,
        Some(key_id),
        "code row keeps the (revoked) key id"
    );
    assert!(
        row_after.consumed_at.is_some(),
        "replayed code stays consumed"
    );
    assert!(
        code_replayed_at(&pool, &code).await.is_some(),
        "sequential replay after the winner finished must set replayed_at"
    );
}

// ─── 3b. Sequential replay pins replayed_at (winner finished / failed first) ──

#[sqlx::test]
async fn token_replay_after_winner_finished_sets_replayed_at_and_revokes_key(pool: PgPool) {
    // Strict replay semantics, sequential form: the winner has fully
    // finished (token returned, key attached) before the same code is
    // presented again. The replay must be flagged on the code row and the
    // already-attached key revoked, leaving zero active keys.
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;
    let code = fresh_oauth_code(&router, &user).await;
    let token = exchange_ok(&router, &code).await;

    let row = code_row_for_code(&pool, &code).await;
    let key_id = row.api_key_id.expect("minted key id");
    assert!(row.consumed_at.is_some(), "winner consumed the code");
    assert_eq!(
        code_replayed_at(&pool, &code).await,
        None,
        "replayed_at stays unset until an actual replay"
    );
    assert_eq!(api_key_counts(&pool, identity_id).await, (1, 1));
    assert_eq!(list_tools(&router, &token, 2).await.len(), 6);

    let (status, headers, body) = exchange(&router, &code, OAUTH_VERIFIER).await;
    assert_token_error(
        "sequential replay after winner finished",
        status,
        &headers,
        &body,
        StatusCode::BAD_REQUEST,
        &invalid_grant_body(),
    );
    assert!(
        !body.to_string().contains(&code),
        "replay error echoed the code"
    );
    assert!(
        !body.to_string().contains(&token),
        "replay error echoed the token"
    );

    assert!(
        code_replayed_at(&pool, &code).await.is_some(),
        "replay must set replayed_at on the code row"
    );
    assert!(
        key_revoked_at(&pool, key_id).await.is_some(),
        "replay must revoke the minted key"
    );
    assert_eq!(api_key_counts(&pool, identity_id).await, (1, 0));
    assert_mcp_token_rejected(&router, &token, "token after sequential replay").await;
}

#[sqlx::test]
async fn token_replay_of_failed_exchange_sets_replayed_at_and_revokes_nothing(pool: PgPool) {
    // Strict replay semantics, failed-first-exchange form: the first
    // exchange fails pre-mint (wrong verifier consumes the code, no key),
    // so a later replay -- even with the correct verifier -- has nothing
    // to revoke. It must still be flagged via replayed_at, mint nothing,
    // and leave total keys at 0.
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;
    let code = fresh_oauth_code(&router, &user).await;

    let (status, headers, body) = exchange(&router, &code, OAUTH_WRONG_VERIFIER).await;
    assert_token_error(
        "wrong verifier first exchange",
        status,
        &headers,
        &body,
        StatusCode::BAD_REQUEST,
        &invalid_grant_body(),
    );
    let row = code_row_for_code(&pool, &code).await;
    assert!(
        row.consumed_at.is_some(),
        "failed first exchange consumes the code"
    );
    assert_eq!(row.api_key_id, None, "failed exchange minted no key");
    assert_eq!(
        code_replayed_at(&pool, &code).await,
        None,
        "a failed first exchange is not itself a replay"
    );
    assert_eq!(api_key_counts(&pool, identity_id).await, (0, 0));

    // Replay with the correct verifier: same generic body, key count stays
    // 0 (nothing to revoke), and the replay is now flagged on the row.
    let (status2, headers2, body2) = exchange(&router, &code, OAUTH_VERIFIER).await;
    assert_token_error(
        "replay of failed exchange with correct verifier",
        status2,
        &headers2,
        &body2,
        StatusCode::BAD_REQUEST,
        &invalid_grant_body(),
    );
    assert_eq!(body2, body, "replay body must be identical (no oracle)");
    assert!(
        code_replayed_at(&pool, &code).await.is_some(),
        "replay of a failed exchange must set replayed_at"
    );
    let row_after = code_row_for_code(&pool, &code).await;
    assert!(row_after.consumed_at.is_some());
    assert_eq!(row_after.api_key_id, None);
    assert_eq!(
        api_key_counts(&pool, identity_id).await,
        (0, 0),
        "replay of a failed exchange must revoke/mint nothing"
    );
    assert!(list_api_keys_via_rest(&router, &user).await.is_empty());
}

// ─── 4. Pre-lookup failures (DG6): never consume the code ────────────────────

#[sqlx::test]
async fn token_pre_lookup_failures_do_not_consume_code(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;
    let code = fresh_oauth_code(&router, &user).await;

    // PINNED (real): exchange_code checks grant_type first, so a missing or
    // empty grant_type is unsupported_grant_type, not invalid_request.
    let cases: Vec<(String, TokenParams, Value)> = vec![
        (
            "grant_type=password".into(),
            TokenParams::new(&code).grant_type("password"),
            unsupported_grant_type_body(),
        ),
        (
            "grant_type=client_credentials".into(),
            TokenParams::new(&code).grant_type("client_credentials"),
            unsupported_grant_type_body(),
        ),
        (
            "grant_type=refresh_token".into(),
            TokenParams::new(&code).grant_type("refresh_token"),
            unsupported_grant_type_body(),
        ),
        (
            "grant_type missing".into(),
            TokenParams::new(&code).without("grant_type"),
            unsupported_grant_type_body(),
        ),
        (
            "grant_type empty".into(),
            TokenParams::new(&code).grant_type(""),
            unsupported_grant_type_body(),
        ),
        (
            "missing redirect_uri".into(),
            TokenParams::new(&code).without("redirect_uri"),
            invalid_request_body(),
        ),
        (
            "missing client_id".into(),
            TokenParams::new(&code).without("client_id"),
            invalid_request_body(),
        ),
        (
            "missing code_verifier".into(),
            TokenParams::new(&code).without("code_verifier"),
            invalid_request_body(),
        ),
        (
            "missing code".into(),
            TokenParams::new(&code).without("code"),
            invalid_request_body(),
        ),
        (
            "verifier too short (42)".into(),
            TokenParams::new(&code).verifier("a".repeat(42)),
            invalid_request_body(),
        ),
        (
            "verifier too long (129)".into(),
            TokenParams::new(&code).verifier("a".repeat(129)),
            invalid_request_body(),
        ),
        (
            "verifier bad char +".into(),
            TokenParams::new(&code).verifier(format!("{}+", "a".repeat(42))),
            invalid_request_body(),
        ),
        (
            "verifier = padding".into(),
            TokenParams::new(&code).verifier(format!("{OAUTH_VERIFIER}=")),
            invalid_request_body(),
        ),
        (
            "verifier with space".into(),
            TokenParams::new(&code).verifier(format!("{} {}", "a".repeat(21), "a".repeat(21))),
            invalid_request_body(),
        ),
        (
            "verifier bad char %".into(),
            TokenParams::new(&code).verifier(format!("{}%", "a".repeat(42))),
            invalid_request_body(),
        ),
        (
            "verifier empty".into(),
            TokenParams::new(&code).verifier(""),
            invalid_request_body(),
        ),
        (
            "verifier multibyte".into(),
            TokenParams::new(&code).verifier("é".repeat(43)),
            invalid_request_body(),
        ),
    ];

    for (label, params, expected_body) in &cases {
        let (status, headers, body) = exchange_token_params(&router, params).await;
        assert_token_error(
            label,
            status,
            &headers,
            &body,
            StatusCode::BAD_REQUEST,
            expected_body,
        );
        let body_text = body.to_string();
        assert!(
            !body_text.contains(&code),
            "{label}: error echoed the code: {body_text}"
        );
        assert_eq!(
            api_key_counts(&pool, identity_id).await,
            (0, 0),
            "{label}: pre-lookup failure minted a key"
        );
        let row = code_row_for_code(&pool, &code).await;
        assert_eq!(
            row.consumed_at, None,
            "{label}: pre-lookup failure consumed the code"
        );
        assert_eq!(row.api_key_id, None, "{label}");
    }
    assert_eq!(count_oauth_codes(&pool).await, 1, "no extra code rows");

    // The same code still exchanges successfully afterwards.
    let token = exchange_ok(&router, &code).await;
    assert_eq!(api_key_counts(&pool, identity_id).await, (1, 1));
    assert_eq!(list_tools(&router, &token, 2).await.len(), 6);
}

// ─── 5. redirect_uri / client_id mismatch + unknown code: consume, no oracle ─

#[sqlx::test]
async fn token_redirect_and_client_mismatch_consume_code(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;

    let mutations: Vec<(&str, TokenParams)> = vec![
        // Token-endpoint comparison is exact-string: loopback port leniency
        // ends at authorize time.
        (
            "redirect different port",
            TokenParams::new("").redirect_uri("http://127.0.0.1:9999/callback"),
        ),
        (
            "redirect different host kind",
            TokenParams::new("").redirect_uri("http://localhost:19876/callback"),
        ),
        (
            "redirect different path",
            TokenParams::new("").redirect_uri("http://127.0.0.1:19876/other"),
        ),
        (
            "redirect trailing slash",
            TokenParams::new("").redirect_uri("http://127.0.0.1:19876/callback/"),
        ),
        (
            "client_id mismatch",
            TokenParams::new("").client_id("https://opencode.ai/other"),
        ),
    ];

    let mut first_bodies: Vec<Value> = Vec::new();
    for (index, (label, template)) in mutations.into_iter().enumerate() {
        let code = fresh_oauth_code(&router, &user).await;
        let mut params = template;
        params.code = Some(code.clone());
        let (status, headers, body) = exchange_token_params(&router, &params).await;
        assert_token_error(
            label,
            status,
            &headers,
            &body,
            StatusCode::BAD_REQUEST,
            &invalid_grant_body(),
        );
        first_bodies.push(body);
        let body_text = first_bodies[index].to_string();
        assert!(!body_text.contains(&code), "{label}: error echoed the code");
        assert_eq!(
            api_key_counts(&pool, identity_id).await,
            (0, 0),
            "{label}: minted a key"
        );
        let row = code_row_for_code(&pool, &code).await;
        assert!(
            row.consumed_at.is_some(),
            "{label}: mismatch must consume the code"
        );
        assert_eq!(row.api_key_id, None, "{label}");

        // Dead: a fully correct retry on the same code also fails.
        let (status2, headers2, body2) = exchange(&router, &code, OAUTH_VERIFIER).await;
        assert_token_error(
            &format!("{label} retry correct"),
            status2,
            &headers2,
            &body2,
            StatusCode::BAD_REQUEST,
            &invalid_grant_body(),
        );
        assert_eq!(
            api_key_counts(&pool, identity_id).await,
            (0, 0),
            "{label} retry: minted"
        );
    }
    // No oracle: every mismatch body is byte-identical as a Value.
    assert!(
        first_bodies
            .iter()
            .all(|body| *body == invalid_grant_body()),
        "mismatch bodies diverged: {first_bodies:?}"
    );
    assert_eq!(count_oauth_codes(&pool).await, 5);

    // Unknown code: same exact body, and no row is created/consumed.
    let unknown = "z".repeat(43);
    let (status, _h, body) = exchange(&router, &unknown, OAUTH_VERIFIER).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "unknown code: {body}");
    assert_eq!(
        body,
        invalid_grant_body(),
        "unknown code must match the generic body"
    );
    assert_eq!(
        count_oauth_codes(&pool).await,
        5,
        "unknown code created a row"
    );
    assert_eq!(api_key_counts(&pool, identity_id).await, (0, 0));
    assert!(list_api_keys_via_rest(&router, &user).await.is_empty());
}

// ─── 6. resource parameter: match / absent ok, mismatch invalid_target ───────

#[sqlx::test]
async fn token_resource_match_absent_and_mismatch(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;

    // (a) stored resource present, exchange repeats it exactly: ok.
    let code_a = fresh_oauth_code(&router, &user).await;
    let (status, _h, body) =
        exchange_token_params(&router, &TokenParams::new(&code_a).resource(OAUTH_RESOURCE)).await;
    assert_eq!(status, StatusCode::OK, "resource match: {body}");
    assert_token_success_shape("resource match", &body, "read_write", &code_a);
    assert_eq!(api_key_counts(&pool, identity_id).await, (1, 1));

    // (b) stored resource present, exchange omits resource: ok (replaces (a)).
    let code_b = fresh_oauth_code(&router, &user).await;
    let (status, _h, body) =
        exchange_token_params(&router, &TokenParams::new(&code_b).without("resource")).await;
    assert_eq!(status, StatusCode::OK, "resource absent: {body}");
    assert_token_success_shape("resource absent", &body, "read_write", &code_b);
    assert_eq!(
        api_key_counts(&pool, identity_id).await,
        (2, 1),
        "absent must replace, not add"
    );

    // (c) trailing-slash mismatch: invalid_target, code consumed, no new key.
    let code_c = fresh_oauth_code(&router, &user).await;
    let (status, headers, body) = exchange_token_params(
        &router,
        &TokenParams::new(&code_c).resource("http://localhost/api/mcp/"),
    )
    .await;
    assert_token_error(
        "resource trailing slash",
        status,
        &headers,
        &body,
        StatusCode::BAD_REQUEST,
        &invalid_target_body(),
    );
    assert_eq!(
        api_key_counts(&pool, identity_id).await,
        (2, 1),
        "mismatch minted a key"
    );
    let row_c = code_row_for_code(&pool, &code_c).await;
    assert!(
        row_c.consumed_at.is_some(),
        "resource mismatch must consume"
    );
    assert_eq!(row_c.api_key_id, None);
    let (status2, _h2, body2) = exchange(&router, &code_c, OAUTH_VERIFIER).await;
    assert_eq!(
        status2,
        StatusCode::BAD_REQUEST,
        "resource mismatch retry: {body2}"
    );
    assert_eq!(body2, invalid_grant_body(), "resource mismatch retry body");

    // (d) authorize without resource, exchange presents RESOURCE: ok — the
    // expected value falls back to BASE + /api/mcp when the row stores none.
    let no_resource_params = AuthorizeParams {
        resource: None,
        ..Default::default()
    };
    let code_d = approve_flow(&router, &user, &no_resource_params).await;
    let row_d = code_row_for_code(&pool, &code_d).await;
    assert_eq!(
        row_d.resource, None,
        "authorize without resource stores none"
    );
    let (status, _h, body) =
        exchange_token_params(&router, &TokenParams::new(&code_d).resource(OAUTH_RESOURCE)).await;
    assert_eq!(
        status,
        StatusCode::OK,
        "stored-none + matching resource: {body}"
    );
    assert_eq!(api_key_counts(&pool, identity_id).await, (3, 1));

    // (e) stored none + foreign resource: invalid_target, consumed, dead.
    let code_e = approve_flow(&router, &user, &no_resource_params).await;
    let (status, headers, body) = exchange_token_params(
        &router,
        &TokenParams::new(&code_e).resource("https://evil.example/api/mcp"),
    )
    .await;
    assert_token_error(
        "stored-none foreign resource",
        status,
        &headers,
        &body,
        StatusCode::BAD_REQUEST,
        &invalid_target_body(),
    );
    assert_eq!(
        api_key_counts(&pool, identity_id).await,
        (3, 1),
        "foreign resource minted"
    );
    let row_e = code_row_for_code(&pool, &code_e).await;
    assert!(
        row_e.consumed_at.is_some() && row_e.api_key_id.is_none(),
        "foreign resource consumed/dead"
    );
}

// ─── 7. Expired code ─────────────────────────────────────────────────────────

#[sqlx::test]
async fn token_expired_code_is_rejected_and_mints_nothing(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;
    let code = fresh_oauth_code(&router, &user).await;

    let row = code_row_for_code(&pool, &code).await;
    assert_eq!(
        (row.expires_at - row.created_at).num_seconds(),
        120,
        "stored TTL must be exactly 120 s"
    );
    assert_eq!(
        set_code_expired_for_raw(&pool, &code).await,
        1,
        "expire exactly one row"
    );

    let (status, headers, body) = exchange(&router, &code, OAUTH_VERIFIER).await;
    assert_token_error(
        "expired code",
        status,
        &headers,
        &body,
        StatusCode::BAD_REQUEST,
        &invalid_grant_body(),
    );
    assert!(
        !body.to_string().contains(&code),
        "expired error echoed the code"
    );
    assert_eq!(
        api_key_counts(&pool, identity_id).await,
        (0, 0),
        "expired minted a key"
    );
    assert!(list_api_keys_via_rest(&router, &user).await.is_empty());

    // PINNED (real deviation from plan O14): the PG consume is a single
    // UPDATE ... WHERE expires_at > now, so an expired row never transitions
    // and consumed_at stays NULL. Harmless: expired codes are unusable either
    // way (every exchange re-checks expiry in the same statement).
    let row_after = code_row_for_code(&pool, &code).await;
    assert_eq!(
        row_after.consumed_at, None,
        "expired row stays unconsumed (pinned)"
    );
    assert_eq!(row_after.api_key_id, None);
}

// ─── 8. scope=read mints a read-only key ─────────────────────────────────────

#[sqlx::test]
async fn token_read_scope_mints_read_only_key(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "OAuth Read Scope Food", 100).await;
    let log_id = seed_log(&router, &user, &product, "2026-11-01", 100).await;
    let profile = profile_id(&router, &user).await;
    assert_eq!(count_logs_for_user(&pool, &profile).await, 1);

    let params = AuthorizeParams {
        scope: Some("read".to_string()),
        ..Default::default()
    };
    let code = approve_flow(&router, &user, &params).await;
    let row = code_row_for_code(&pool, &code).await;
    assert_eq!(row.scope, "read", "code row must store the read scope");

    let (status, headers, body) = exchange(&router, &code, OAUTH_VERIFIER).await;
    assert_eq!(status, StatusCode::OK, "body: {body}");
    assert_token_cache_headers(&headers);
    let token = assert_token_success_shape("read scope", &body, "read", &code);

    let items = list_api_keys_via_rest(&router, &user).await;
    assert_eq!(items.len(), 1, "items: {items:?}");
    assert_eq!(items[0]["name"], "OAuth: OpenCode");
    assert_eq!(items[0]["scope"], "read");

    // Read key sees exactly the four read tools.
    let tools = list_tools(&router, &token, 2).await;
    assert_eq!(
        sorted_tool_names(&tools),
        ["get_daily_summary", "get_food", "list_logs", "search_foods"]
    );

    // Write blocked with the exact tool error; nothing written.
    let text = tool_call_err_exact(
        &router,
        &token,
        3,
        "create_log",
        oauth_create_args(&product, "2026-11-01"),
        "read_write API key scope required",
    )
    .await;
    assert_safe_tool_error_text(&text);
    assert_eq!(
        count_logs_for_user(&pool, &profile).await,
        1,
        "read key wrote a log"
    );

    // Reads work: list_logs via MCP returns exactly the seeded log.
    let listed = tool_call_ok(
        &router,
        &token,
        4,
        "list_logs",
        json!({"log_date": "2026-11-01"}),
    )
    .await;
    let listed_ids: Vec<&str> = listed["items"]
        .as_array()
        .expect("items")
        .iter()
        .map(|item| item["id"].as_str().expect("log id"))
        .collect();
    assert_eq!(listed_ids, [log_id.as_str()]);

    // REST pair: bearer read 200 with the log; bearer write 403 insufficient_scope.
    let rest: Value = get_json_bearer(&router, "/api/logs?log_date=2026-11-01", &token).await;
    let rest_ids: Vec<&str> = rest["items"]
        .as_array()
        .expect("rest items")
        .iter()
        .map(|item| item["id"].as_str().expect("rest log id"))
        .collect();
    assert_eq!(rest_ids, [log_id.as_str()], "REST bearer read");

    let (status, _h, bytes) = send(
        &router,
        bearer_json_request(
            Method::POST,
            "/api/logs",
            &token,
            &json!({
                "log_date": "2026-11-01",
                "meal_slot": "breakfast",
                "item": {"type": "product", "id": product},
                "quantity": {"amount": 10, "unit": "g"}
            }),
        ),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::FORBIDDEN,
        "REST bearer write with read key"
    );
    let err: Value = serde_json::from_slice(&bytes).expect("403 JSON");
    assert_eq!(err["error"]["code"], "insufficient_scope", "{err}");
    assert_eq!(err["error"]["message"], "insufficient_scope", "{err}");
    assert_eq!(
        count_logs_for_user(&pool, &profile).await,
        1,
        "REST write changed logs"
    );
}

// ─── 8b. scope=read_write explicit mints a read-write key ────────────────────

#[sqlx::test]
async fn token_explicit_read_write_scope_mints_read_write_key(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "OAuth Explicit ReadWrite Food", 100).await;
    let profile = profile_id(&router, &user).await;
    assert_eq!(count_logs_for_user(&pool, &profile).await, 0);

    let params = AuthorizeParams {
        scope: Some("read_write".to_string()),
        ..Default::default()
    };
    let code = approve_flow(&router, &user, &params).await;
    let row = code_row_for_code(&pool, &code).await;
    assert_eq!(
        row.scope, "read_write",
        "code row must store the explicit read_write scope"
    );

    let (status, headers, body) = exchange(&router, &code, OAUTH_VERIFIER).await;
    assert_eq!(status, StatusCode::OK, "body: {body}");
    assert_token_cache_headers(&headers);
    let token = assert_token_success_shape("explicit read_write scope", &body, "read_write", &code);

    let items = list_api_keys_via_rest(&router, &user).await;
    assert_eq!(items.len(), 1, "items: {items:?}");
    assert_eq!(items[0]["name"], "OAuth: OpenCode");
    assert_eq!(items[0]["scope"], "read_write");
    let key_id = Uuid::parse_str(items[0]["id"].as_str().expect("listed key id"))
        .expect("listed key id is a UUID");
    let db_scope: String = sqlx::query_scalar("SELECT scope::text FROM api_keys WHERE id = $1")
        .bind(key_id)
        .fetch_one(&pool)
        .await
        .expect("read minted key scope from DB");
    assert_eq!(db_scope, "read_write", "DB api_keys.scope for minted key");

    // Write proof: the minted key can actually write via MCP create_log.
    let created = tool_call_ok(
        &router,
        &token,
        3,
        "create_log",
        oauth_create_args(&product, "2026-11-01"),
    )
    .await;
    let log_id = created["id"].as_str().expect("created log id").to_string();
    Uuid::parse_str(&log_id).expect("created log id is a UUID");
    assert_eq!(count_logs_for_user(&pool, &profile).await, 1);
}

// ─── 8c. DG4 amended: combined lists scope=read+read_write / read+read ───────

#[sqlx::test]
async fn token_combined_read_read_write_scope_mints_read_write_key_can_create_log(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "OAuth Combined ReadWrite Food", 100).await;
    let profile = profile_id(&router, &user).await;
    assert_eq!(count_logs_for_user(&pool, &profile).await, 0);

    // Real OpenCode form: scope=read+read_write ('+' is the space).
    let query = AuthorizeParams::default()
        .scope("read read_write")
        .to_query()
        .replace("scope=read%20read_write", "scope=read+read_write");
    assert!(
        query.contains("scope=read+read_write"),
        "query must use the '+' form: {query}"
    );
    let code = consent_then_approve(&router, &user, &query).await;
    let row = code_row_for_code(&pool, &code).await;
    assert_eq!(
        row.scope, "read_write",
        "code row must store read_write for read+read_write"
    );

    let (status, headers, body) = exchange(&router, &code, OAUTH_VERIFIER).await;
    assert_eq!(status, StatusCode::OK, "body: {body}");
    assert_token_cache_headers(&headers);
    let token =
        assert_token_success_shape("combined read+read_write scope", &body, "read_write", &code);

    // The minted key can actually write via MCP create_log.
    let created = tool_call_ok(
        &router,
        &token,
        3,
        "create_log",
        oauth_create_args(&product, "2026-11-01"),
    )
    .await;
    let log_id = created["id"].as_str().expect("created log id").to_string();
    Uuid::parse_str(&log_id).expect("created log id is a UUID");
    assert_eq!(count_logs_for_user(&pool, &profile).await, 1);
}

#[sqlx::test]
async fn token_combined_read_read_scope_mints_read_key_and_refuses_create_log(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product = seed_product(&router, &user, "OAuth Combined Read Food", 100).await;
    let profile = profile_id(&router, &user).await;
    assert_eq!(count_logs_for_user(&pool, &profile).await, 0);

    // Real form with only read tokens: scope=read+read.
    let query = AuthorizeParams::default()
        .scope("read read")
        .to_query()
        .replace("scope=read%20read", "scope=read+read");
    assert!(
        query.contains("scope=read+read"),
        "query must use the '+' form: {query}"
    );
    let code = consent_then_approve(&router, &user, &query).await;
    let row = code_row_for_code(&pool, &code).await;
    assert_eq!(row.scope, "read", "code row must store read for read+read");

    let (status, headers, body) = exchange(&router, &code, OAUTH_VERIFIER).await;
    assert_eq!(status, StatusCode::OK, "body: {body}");
    assert_token_cache_headers(&headers);
    let token = assert_token_success_shape("combined read+read scope", &body, "read", &code);

    // create_log is refused with the exact read-scope tool error.
    let text = tool_call_err_exact(
        &router,
        &token,
        3,
        "create_log",
        oauth_create_args(&product, "2026-11-01"),
        "read_write API key scope required",
    )
    .await;
    assert_safe_tool_error_text(&text);
    assert_eq!(
        count_logs_for_user(&pool, &profile).await,
        0,
        "read key wrote a log"
    );
}

// ─── 9. Replacement: 12 exchanges leave exactly one active OAuth key ─────────

#[sqlx::test]
async fn token_reauthorizing_twelve_times_leaves_one_active_key(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;

    let mut tokens: Vec<String> = Vec::new();
    for iteration in 0..12 {
        let code = fresh_oauth_code(&router, &user).await;
        let (status, headers, body) = exchange(&router, &code, OAUTH_VERIFIER).await;
        assert_eq!(status, StatusCode::OK, "iteration {iteration}: {body}");
        assert_token_cache_headers(&headers);
        let token = assert_token_success_shape(
            &format!("iteration {iteration}"),
            &body,
            "read_write",
            &code,
        );
        tokens.push(token);
        if iteration == 1 {
            // Replacement is immediate: iteration 1's token is already dead.
            assert_mcp_token_rejected(&router, &tokens[0], "first token after second exchange")
                .await;
            assert_eq!(
                list_api_keys_via_rest(&router, &user).await.len(),
                1,
                "list after iteration 2"
            );
        }
    }
    let unique: std::collections::BTreeSet<&String> = tokens.iter().collect();
    assert_eq!(
        unique.len(),
        12,
        "every exchange must mint a distinct token"
    );

    let items = list_api_keys_via_rest(&router, &user).await;
    assert_eq!(
        items.len(),
        1,
        "exactly one listed key after 12 exchanges: {items:?}"
    );
    assert_eq!(items[0]["name"], "OAuth: OpenCode");
    assert_eq!(
        active_oauth_key_names_for_username(&pool, "tester").await,
        vec!["OAuth: OpenCode".to_string()]
    );
    // 12 key rows exist (11 revoked + 1 active): replacement revokes, never deletes.
    assert_eq!(api_key_counts(&pool, identity_id).await, (12, 1));

    // Only the 12th token works; 11th and 1st are 401.
    assert_eq!(list_tools(&router, &tokens[11], 50).await.len(), 6);
    assert_mcp_token_rejected(&router, &tokens[10], "11th token").await;
    assert_mcp_token_rejected(&router, &tokens[0], "1st token").await;
    assert_eq!(count_oauth_codes(&pool).await, 12);
}

// ─── 10. Manual keys unaffected; same-named manual key IS replaced ───────────

#[sqlx::test]
async fn token_replacement_leaves_manual_keys_but_replaces_same_named_manual_key(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let manual_a = create_mcp_api_key(&router, &user, "Manual A", Some("read_write")).await;
    let manual_b = create_mcp_api_key(&router, &user, "Manual B", Some("read_write")).await;
    let manual_c = create_mcp_api_key(&router, &user, "Manual C", Some("read")).await;
    // Documented behaviour (pinned): replacement matches by exact key name
    // only, with no provenance distinction — a manually created key literally
    // named "OAuth: OpenCode" is revoked by the next OAuth exchange.
    let manual_oauth_named =
        create_mcp_api_key(&router, &user, "OAuth: OpenCode", Some("read_write")).await;
    let manual_oauth_id = Uuid::parse_str(&manual_oauth_named.id).expect("manual key id");

    for _ in 0..2 {
        let code = fresh_oauth_code(&router, &user).await;
        let _token = exchange_ok(&router, &code).await;
    }

    let items = list_api_keys_via_rest(&router, &user).await;
    assert_eq!(
        item_names_sorted(&items),
        ["Manual A", "Manual B", "Manual C", "OAuth: OpenCode"],
        "listed names after replacement: {items:?}"
    );

    // The three distinctly-named manual keys still work on MCP.
    for (case, key) in [
        ("Manual A", &manual_a),
        ("Manual B", &manual_b),
        ("Manual C", &manual_c),
    ] {
        let tools = list_tools(&router, &key.token, 7).await;
        assert!(!tools.is_empty(), "{case} manual token must still work");
    }

    // The same-named manual key was revoked by replacement.
    assert_mcp_token_rejected(&router, &manual_oauth_named.token, "same-named manual key").await;
    assert!(
        key_revoked_at(&pool, manual_oauth_id).await.is_some(),
        "same-named manual key must show revoked_at set (documented behaviour)"
    );
}

// ─── 10b. Replacement revokes only the exact same-name OAuth key ─────────────

#[sqlx::test]
async fn token_replacement_revokes_only_exact_same_name_oauth_key(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;

    // Seed active keys: the exact same-name key that replacement must revoke,
    // differently-named OAuth keys that must survive (N23a), and a manual key.
    let same_named =
        create_mcp_api_key(&router, &user, "OAuth: OpenCode", Some("read_write")).await;
    let other_app = create_mcp_api_key(&router, &user, "OAuth: OtherApp", Some("read_write")).await;
    let opencode2 =
        create_mcp_api_key(&router, &user, "OAuth: OpenCode2", Some("read_write")).await;
    let manual = create_mcp_api_key(&router, &user, "My script", Some("read_write")).await;
    let same_named_id = Uuid::parse_str(&same_named.id).expect("same-named key id");
    let other_app_id = Uuid::parse_str(&other_app.id).expect("OtherApp key id");
    let opencode2_id = Uuid::parse_str(&opencode2.id).expect("OpenCode2 key id");
    let manual_id = Uuid::parse_str(&manual.id).expect("manual key id");
    assert_eq!(api_key_counts(&pool, identity_id).await, (4, 4));

    // Standard consent -> approve -> exchange flow (client_name `OpenCode`).
    let code = fresh_oauth_code(&router, &user).await;
    let token = exchange_ok(&router, &code).await;

    // The exact same-name key is revoked; every differently-named key survives.
    assert!(
        key_revoked_at(&pool, same_named_id).await.is_some(),
        "exact same-name OAuth: OpenCode key must be revoked by replacement"
    );
    for (case, key_id) in [
        ("OAuth: OtherApp", other_app_id),
        ("OAuth: OpenCode2", opencode2_id),
        ("My script", manual_id),
    ] {
        assert_eq!(
            key_revoked_at(&pool, key_id).await,
            None,
            "{case} key must survive same-name replacement (revoked_at IS NULL)"
        );
    }
    assert_mcp_token_rejected(&router, &same_named.token, "replaced same-named key").await;

    // REST list: exactly the four surviving names, with the new OAuth key active.
    let items = list_api_keys_via_rest(&router, &user).await;
    assert_eq!(
        item_names_sorted(&items),
        [
            "My script",
            "OAuth: OpenCode",
            "OAuth: OpenCode2",
            "OAuth: OtherApp"
        ],
        "listed names after replacement: {items:?}"
    );
    let mut active_oauth_names = active_oauth_key_names_for_username(&pool, "tester").await;
    active_oauth_names.sort();
    assert_eq!(
        active_oauth_names,
        ["OAuth: OpenCode", "OAuth: OpenCode2", "OAuth: OtherApp"],
        "active OAuth-prefixed names after replacement"
    );
    // 4 seeded + 1 minted = 5 rows, exactly 4 active (same-named old revoked).
    assert_eq!(api_key_counts(&pool, identity_id).await, (5, 4));

    // The new OAuth: OpenCode key is the active one and its token works on MCP.
    let new_key = items
        .iter()
        .find(|item| item["name"] == "OAuth: OpenCode")
        .expect("listed OAuth: OpenCode key");
    let new_key_id =
        Uuid::parse_str(new_key["id"].as_str().expect("new key id")).expect("new key id is a UUID");
    assert_ne!(new_key_id, same_named_id);
    assert_eq!(key_revoked_at(&pool, new_key_id).await, None);
    assert_eq!(list_tools(&router, &token, 7).await.len(), 6);

    // The surviving differently-named OAuth keys still work on MCP too.
    assert_eq!(list_tools(&router, &other_app.token, 8).await.len(), 6);
    assert_eq!(list_tools(&router, &opencode2.token, 9).await.len(), 6);
}

// ─── 11. Capacity: 10 manual keys block exchange with 503 ────────────────────

#[sqlx::test]
async fn token_capacity_full_is_temporarily_unavailable_and_consumes_code(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;

    let mut manual_ids: Vec<String> = Vec::new();
    for index in 0..10 {
        let key =
            create_mcp_api_key(&router, &user, &format!("Key {index}"), Some("read_write")).await;
        manual_ids.push(key.id);
    }
    assert_eq!(api_key_counts(&pool, identity_id).await, (10, 10));

    let code = fresh_oauth_code(&router, &user).await;
    let (status, headers, body) = exchange(&router, &code, OAUTH_VERIFIER).await;
    assert_token_error(
        "capacity full",
        status,
        &headers,
        &body,
        StatusCode::SERVICE_UNAVAILABLE,
        &temporarily_unavailable_body(),
    );
    let body_text = body.to_string();
    assert!(!body_text.contains(&code), "capacity error echoed the code");
    assert!(
        !body_text.contains(OAUTH_VERIFIER),
        "capacity error echoed the verifier"
    );
    assert_eq!(
        api_key_counts(&pool, identity_id).await,
        (10, 10),
        "capacity minted a key"
    );
    assert_eq!(
        item_names_sorted(&list_api_keys_via_rest(&router, &user).await),
        (0..10).map(|i| format!("Key {i}")).collect::<Vec<_>>(),
        "manual keys unchanged after 503"
    );
    // The code was consumed by the failed mint attempt (consume precedes mint).
    let row = code_row_for_code(&pool, &code).await;
    assert!(
        row.consumed_at.is_some(),
        "capacity failure must consume the code"
    );
    assert_eq!(row.api_key_id, None);

    // Retry on the same code: generic invalid_grant, still nothing minted.
    let (status2, headers2, body2) = exchange(&router, &code, OAUTH_VERIFIER).await;
    assert_token_error(
        "capacity retry same code",
        status2,
        &headers2,
        &body2,
        StatusCode::BAD_REQUEST,
        &invalid_grant_body(),
    );
    assert_eq!(api_key_counts(&pool, identity_id).await, (10, 10));

    // Free one slot; a fresh authorize+exchange succeeds again.
    revoke_api_key(&router, &user, &manual_ids[0]).await;
    assert_eq!(api_key_counts(&pool, identity_id).await, (10, 9));
    let code2 = fresh_oauth_code(&router, &user).await;
    let token2 = exchange_ok(&router, &code2).await;
    let mut expected_names: Vec<String> = (1..10).map(|i| format!("Key {i}")).collect();
    expected_names.push("OAuth: OpenCode".to_string());
    expected_names.sort();
    assert_eq!(
        item_names_sorted(&list_api_keys_via_rest(&router, &user).await),
        expected_names,
        "list after recovery"
    );
    assert_eq!(list_tools(&router, &token2, 3).await.len(), 6);
}

// ─── 12. Cross-user isolation + token endpoint ignores cookie/Authorization ──

#[sqlx::test]
async fn token_cross_user_code_mints_key_for_code_owner_only(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (admin, user_a) = bootstrap_and_user(&router).await;
    let user_b = create_user_session(&router, &admin, "other", "otherpassword").await;

    let product_a = seed_product(&router, &user_a, "OAuth User A Food", 100).await;
    let product_b = seed_product(&router, &user_b, "OAuth User B Food", 200).await;
    let log_a = seed_log(&router, &user_a, &product_a, "2026-11-01", 100).await;
    let log_b = seed_log(&router, &user_b, &product_b, "2026-11-01", 100).await;

    // A approves; the exchange is presented with B's session cookie and a
    // junk Authorization header. The token endpoint is cookie-less: both must
    // be ignored and the key must still belong to A (the code's identity).
    let code_a = fresh_oauth_code(&router, &user_a).await;
    let fields = token_fields(&code_a);
    let request = token_form_with_headers(
        &fields,
        &[
            ("Cookie", user_b.as_str()),
            ("Authorization", "Bearer garbage-token-that-is-not-a-key"),
        ],
        None,
    );
    let (status, _h, bytes) = send(&router, request).await;
    assert_eq!(
        status,
        StatusCode::OK,
        "cookie-present exchange: {}",
        String::from_utf8_lossy(&bytes)
    );
    let body: Value = serde_json::from_slice(&bytes).expect("token JSON");
    let token_a = assert_token_success_shape(
        "cross-user A (B cookie presented)",
        &body,
        "read_write",
        &code_a,
    );

    let identity_a = identity_id_for_username(&pool, "tester").await;
    let identity_b = identity_id_for_username(&pool, "other").await;
    let row_a = code_row_for_code(&pool, &code_a).await;
    assert_eq!(row_a.identity_id, identity_a, "code issued to A");
    assert_eq!(
        token_owner_username(&pool, &token_a).await,
        "tester",
        "minted key owned by A"
    );
    assert_eq!(list_api_keys_via_rest(&router, &user_a).await.len(), 1);
    assert!(
        list_api_keys_via_rest(&router, &user_b).await.is_empty(),
        "B must have no key yet"
    );

    // B runs its own flow; replacement is per-identity and must not touch A.
    let code_b = fresh_oauth_code(&router, &user_b).await;
    let token_b = exchange_ok(&router, &code_b).await;
    assert_ne!(token_a, token_b);
    assert_eq!(
        token_owner_username(&pool, &token_b).await,
        "other",
        "minted key owned by B"
    );
    let items_a = list_api_keys_via_rest(&router, &user_a).await;
    let items_b = list_api_keys_via_rest(&router, &user_b).await;
    assert_eq!(items_a.len(), 1);
    assert_eq!(items_b.len(), 1);
    assert_ne!(
        items_a[0]["id"], items_b[0]["id"],
        "key ids must differ per user"
    );
    assert_eq!(items_a[0]["name"], "OAuth: OpenCode");
    assert_eq!(items_b[0]["name"], "OAuth: OpenCode");

    // Each minted token sees only its owner's logs (exact id sets).
    let listed_a = tool_call_ok(
        &router,
        &token_a,
        5,
        "list_logs",
        json!({"log_date": "2026-11-01"}),
    )
    .await;
    let ids_a: Vec<&str> = listed_a["items"]
        .as_array()
        .expect("items A")
        .iter()
        .map(|i| i["id"].as_str().expect("id A"))
        .collect();
    assert_eq!(ids_a, [log_a.as_str()], "token A must see only A's log");
    let listed_b = tool_call_ok(
        &router,
        &token_b,
        6,
        "list_logs",
        json!({"log_date": "2026-11-01"}),
    )
    .await;
    let ids_b: Vec<&str> = listed_b["items"]
        .as_array()
        .expect("items B")
        .iter()
        .map(|i| i["id"].as_str().expect("id B"))
        .collect();
    assert_eq!(ids_b, [log_b.as_str()], "token B must see only B's log");

    // B's mint did not revoke A's key.
    assert_eq!(
        list_tools(&router, &token_a, 7).await.len(),
        6,
        "token A still works after B minted"
    );
    assert_eq!(api_key_counts(&pool, identity_a).await, (1, 1));
    assert_eq!(api_key_counts(&pool, identity_b).await, (1, 1));
}

// ─── 13. Disabled user: exchange is invalid_grant ────────────────────────────

#[sqlx::test]
async fn token_disabled_user_exchange_is_invalid_grant(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;
    let profile = profile_id(&router, &user).await;

    let code = fresh_oauth_code(&router, &user).await;

    // Disable via the admin API (same path as auth_lifecycle's workflow test).
    let disable_req = json_request(
        Method::POST,
        &format!("/api/admin/users/{profile}/disable"),
        Some(&admin),
        &json!({}),
    );
    let (disable_status, _h, disable_bytes) = send(&router, disable_req).await;
    assert_status(disable_status, StatusCode::OK, &disable_bytes);

    let (status, headers, body) = exchange(&router, &code, OAUTH_VERIFIER).await;
    assert_token_error(
        "disabled user exchange",
        status,
        &headers,
        &body,
        StatusCode::BAD_REQUEST,
        &invalid_grant_body(),
    );
    assert!(
        !body.to_string().contains(&code),
        "disabled error echoed the code"
    );
    assert_eq!(
        api_key_counts(&pool, identity_id).await,
        (0, 0),
        "disabled user got a key"
    );
    assert_eq!(
        active_oauth_key_names_for_username(&pool, "tester").await,
        Vec::<String>::new()
    );
    // Consumption precedes the identity check, so the code is spent.
    let row = code_row_for_code(&pool, &code).await;
    assert!(
        row.consumed_at.is_some(),
        "disabled exchange must consume the code"
    );
    assert_eq!(row.api_key_id, None);
}

// ─── 14. Client display-name edges ───────────────────────────────────────────

async fn approve_and_exchange_with_client_name(
    pool: PgPool,
    client_name: &str,
) -> (axum::Router, String, String, String) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::new().with_valid_doc(
        OAUTH_CLIENT_ID,
        client_name,
        &[OAUTH_LISTED_LOOPBACK_127, OAUTH_LISTED_LOOPBACK_LOCALHOST],
    ));
    let (router, _handle) = app_with_fake_oauth(pool, fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let code = fresh_oauth_code(&router, &user).await;
    let token = exchange_ok(&router, &code).await;
    (router, user, code, token)
}

#[sqlx::test]
async fn token_client_name_zero_width_space_falls_back_to_host_key_name(pool: PgPool) {
    // Parse-time fallback (pinned): `parse_client_metadata` now rejects
    // invisible/format characters in `client_name` (U+200B zero-width space
    // included) and falls back to the client_id host before the name is
    // ever stored, so the code row itself carries `opencode.ai` -- not the
    // raw U+200B name -- and the minted key is `OAuth: opencode.ai`. (This
    // replaces the older two-stage behaviour where parsing kept U+200B and
    // only `ApiKeyName` rejected it at mint time.)
    let (router, user, code, _token) =
        approve_and_exchange_with_client_name(pool.clone(), "Open\u{200B}Code").await;
    let row = code_row_for_code(&pool, &code).await;
    assert_eq!(
        row.client_name, "opencode.ai",
        "U+200B name must fall back to the host at parse time"
    );
    let items = list_api_keys_via_rest(&router, &user).await;
    assert_eq!(items.len(), 1, "items: {items:?}");
    assert_eq!(
        items[0]["name"], "OAuth: opencode.ai",
        "ZWSP name must fall back to host"
    );
}

#[sqlx::test]
async fn token_client_name_invisible_and_blank_names_fall_back_at_parse_time(pool: PgPool) {
    // Parse-time name sanitising table: every invisible/format character
    // class (`oauth_client_metadata_name_char_is_forbidden` in domain.rs)
    // and a whitespace-only name must fall back to the client_id host --
    // visibly, in the stored code-row `client_name` and in the minted key
    // name -- while an ordinary accented/emoji name is kept as is.
    // Each row uses its own client_id (so the 5-minute validated-document
    // cache cannot cross-wire names between rows) and its own user (so
    // same-name replacement cannot couple rows either).
    let cases: Vec<(&str, String, &str)> = vec![
        // (label, raw document client_name, expected stored name)
        (
            "right-to-left override U+202E",
            "Open\u{202E}Code".to_string(),
            "opencode.ai",
        ),
        (
            "byte order mark U+FEFF",
            "Open\u{FEFF}Code".to_string(),
            "opencode.ai",
        ),
        (
            "soft hyphen U+00AD",
            "Open\u{00AD}Code".to_string(),
            "opencode.ai",
        ),
        (
            "tag char U+E0041",
            "Open\u{E0041}Code".to_string(),
            "opencode.ai",
        ),
        (
            "variation selector U+FE0F",
            "Open\u{FE0F}Code".to_string(),
            "opencode.ai",
        ),
        ("whitespace only", "   ".to_string(), "opencode.ai"),
        ("accented + emoji kept", "Café 🍔".to_string(), "Café 🍔"),
    ];

    let fetcher = Arc::new(FakeClientMetadataFetcher::new());
    for (index, (_label, raw_name, _expected)) in cases.iter().enumerate() {
        let client_id = format!("https://opencode.ai/name-case-{index}.json");
        fetcher.register_valid_doc(
            &client_id,
            raw_name,
            &[OAUTH_LISTED_LOOPBACK_127, OAUTH_LISTED_LOOPBACK_LOCALHOST],
        );
    }
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (admin, _tester) = bootstrap_and_user(&router).await;

    for (index, (label, _raw_name, expected_name)) in cases.iter().enumerate() {
        let client_id = format!("https://opencode.ai/name-case-{index}.json");
        let user = create_user_session(
            &router,
            &admin,
            &format!("namecase{index}"),
            "namecasepassword",
        )
        .await;
        let params = AuthorizeParams::default().client_id(client_id.clone());
        let code = approve_flow(&router, &user, &params).await;

        let (status, _headers, body) =
            exchange_for_authorize_params(&router, &params, &code, OAUTH_VERIFIER).await;
        assert_eq!(
            status,
            StatusCode::OK,
            "{label}: exchange must succeed, body: {body}"
        );
        assert_token_success_shape(label, &body, "read_write", &code);

        let row = code_row_for_code(&pool, &code).await;
        assert_eq!(row.client_id, client_id, "{label}: stored client_id");
        assert_eq!(
            row.client_name, *expected_name,
            "{label}: stored client_name must be the parse-time result"
        );

        let items = list_api_keys_via_rest(&router, &user).await;
        assert_eq!(items.len(), 1, "{label}: items: {items:?}");
        assert_eq!(
            items[0]["name"],
            format!("OAuth: {expected_name}"),
            "{label}: minted key name"
        );
    }
}

#[sqlx::test]
async fn token_client_name_over_64_chars_falls_back_to_host_key_name(pool: PgPool) {
    // parse_client_metadata falls back to the host for names over 64 chars.
    let long_name = "a".repeat(65);
    let (router, user, code, _token) =
        approve_and_exchange_with_client_name(pool.clone(), &long_name).await;
    let row = code_row_for_code(&pool, &code).await;
    assert_eq!(
        row.client_name, "opencode.ai",
        "overlong name falls back at parse time"
    );
    let items = list_api_keys_via_rest(&router, &user).await;
    assert_eq!(items.len(), 1, "items: {items:?}");
    assert_eq!(items[0]["name"], "OAuth: opencode.ai");
}

#[sqlx::test]
async fn token_client_name_exactly_64_chars_truncates_key_name(pool: PgPool) {
    // A legal 64-char client_name survives parsing; minting truncates
    // "OAuth: " + name to 64 chars total. Truncation must never error.
    let name64 = "b".repeat(64);
    let (router, user, code, _token) =
        approve_and_exchange_with_client_name(pool.clone(), &name64).await;
    let row = code_row_for_code(&pool, &code).await;
    assert_eq!(row.client_name, name64);
    let expected = format!("OAuth: {}", "b".repeat(57));
    assert_eq!(expected.chars().count(), 64);
    let items = list_api_keys_via_rest(&router, &user).await;
    assert_eq!(items.len(), 1, "items: {items:?}");
    assert_eq!(
        items[0]["name"],
        expected.as_str(),
        "key name truncated to 64 chars"
    );
}

#[sqlx::test]
async fn token_client_name_multibyte_truncates_on_char_boundary(pool: PgPool) {
    // 60 two-byte chars: byte-truncation would split a char (or panic); the
    // mint must truncate on a char boundary to exactly 64 chars.
    let name = "é".repeat(60);
    let (router, user, code, _token) =
        approve_and_exchange_with_client_name(pool.clone(), &name).await;
    let row = code_row_for_code(&pool, &code).await;
    assert_eq!(row.client_name, name);
    let expected = format!("OAuth: {}", "é".repeat(57));
    assert_eq!(expected.chars().count(), 64);
    let items = list_api_keys_via_rest(&router, &user).await;
    assert_eq!(items.len(), 1, "items: {items:?}");
    assert_eq!(
        items[0]["name"],
        expected.as_str(),
        "multibyte truncation must be char-safe"
    );
    assert_eq!(
        items[0]["name"].as_str().expect("name str").chars().count(),
        64,
        "stored key name must be exactly 64 chars"
    );
}

// ─── 15. Transport edges: GET, wrong content type, oversize, duplicate field ─

#[sqlx::test]
async fn token_transport_edges_get_content_type_oversize_and_duplicate(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;

    // GET on the token URL: only POST is routed (pinned 405 from axum).
    let (status, _h, bytes) = send(
        &router,
        empty_request(Method::GET, "/api/oauth/token", None),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::METHOD_NOT_ALLOWED,
        "GET /token: {}",
        String::from_utf8_lossy(&bytes)
    );

    // Wrong content type: 400 invalid_request (handler gate), code untouched,
    // then the correct form exchange on the same code succeeds.
    let code_json = fresh_oauth_code(&router, &user).await;
    let json_fields = token_fields(&code_json);
    let (status, headers, bytes) = send(
        &router,
        token_form_with_headers(&json_fields, &[], Some("application/json")),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::BAD_REQUEST,
        "json content-type: {}",
        String::from_utf8_lossy(&bytes)
    );
    let body: Value = serde_json::from_slice(&bytes).expect("json-CT error JSON");
    assert_token_error(
        "json content-type",
        status,
        &headers,
        &body,
        StatusCode::BAD_REQUEST,
        &invalid_request_body(),
    );
    assert_eq!(
        code_row_for_code(&pool, &code_json).await.consumed_at,
        None,
        "json-CT consumed the code"
    );
    let _token = exchange_ok(&router, &code_json).await;

    // Body over the 16 KiB route limit: 413 from the body-limit layer (these
    // rejections bypass the handler, so no token cache headers are asserted).
    // PINNED real status: 413 Payload Too Large.
    let code_big = fresh_oauth_code(&router, &user).await;
    let mut owned = token_fields_owned(&code_big, OAUTH_VERIFIER);
    let pad = "x".repeat(17_000);
    set_pair(&mut owned, "pad", Some(&pad));
    let borrowed: Vec<(&str, &str)> = owned
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();
    let (status, _h, bytes) = send(&router, token_form(&borrowed)).await;
    assert_eq!(
        status,
        StatusCode::PAYLOAD_TOO_LARGE,
        "oversize body: {}",
        String::from_utf8_lossy(&bytes)
    );
    assert_eq!(
        code_row_for_code(&pool, &code_big).await.consumed_at,
        None,
        "oversize consumed the code"
    );
    let _token = exchange_ok(&router, &code_big).await;

    // Duplicate form field: parse rejection (400 invalid_request), untouched.
    let code_dup = fresh_oauth_code(&router, &user).await;
    let dup_fields: Vec<(&str, &str)> = vec![
        ("grant_type", "authorization_code"),
        ("code", &code_dup),
        ("code", &code_dup),
        ("redirect_uri", OAUTH_REDIRECT_URI),
        ("client_id", OAUTH_CLIENT_ID),
        ("code_verifier", OAUTH_VERIFIER),
        ("resource", OAUTH_RESOURCE),
    ];
    let (status, headers, body) = exchange_full(&router, &dup_fields).await;
    assert_token_error(
        "duplicate code field",
        status,
        &headers,
        &body,
        StatusCode::BAD_REQUEST,
        &invalid_request_body(),
    );
    assert_eq!(
        code_row_for_code(&pool, &code_dup).await.consumed_at,
        None,
        "duplicate consumed the code"
    );
    let _token = exchange_ok(&router, &code_dup).await;

    // Three sequential successes, each replacing the previous OAuth key.
    assert_eq!(api_key_counts(&pool, identity_id).await, (3, 1));
    assert_eq!(count_oauth_codes(&pool).await, 3);
}

// ─── 16. Concurrency: 8 parallel exchanges of one code (strict replay) ──────
//
// STRICT replay semantics (B1 fix): ANY second presentation of a code --
// concurrent duplicates included -- leaves NO active key minted from that
// code. The atomic consume lets exactly one racer reach minting, but the
// other seven observe `AlreadyConsumed` and flag the code via
// `mark_replayed`: if the winner has not attached yet, `attach_api_key`
// reports the replay to it and it revokes its just-minted key instead of
// returning a live token; if it has attached already, a loser revokes the
// attached key directly. Either ordering ends with the single minted key
// revoked. That makes the winner count nondeterministic (0 if a loser
// flagged the replay during the mint, 1 if the winner finished before any
// loser flagged it) but the end state deterministic: one key row total,
// zero active, `replayed_at` set.

#[sqlx::test]
async fn token_concurrent_duplicates_leave_no_active_key(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _handle) = app_with_fake_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;
    let code = fresh_oauth_code(&router, &user).await;

    // All eight exchanges are released together by the barrier and exchange
    // the same, fully-valid request concurrently.
    async fn exchange_once(
        router: &axum::Router,
        barrier: &tokio::sync::Barrier,
        code: &str,
    ) -> (StatusCode, HeaderMap, Value) {
        barrier.wait().await;
        let (status, headers, bytes) = send(router, token_form(&token_fields(code))).await;
        let body: Value = if bytes.is_empty() {
            Value::Null
        } else {
            serde_json::from_slice(&bytes).unwrap_or(Value::Null)
        };
        (status, headers, body)
    }
    let barrier = tokio::sync::Barrier::new(8);
    let (r0, r1, r2, r3, r4, r5, r6, r7) = tokio::join!(
        exchange_once(&router, &barrier, &code),
        exchange_once(&router, &barrier, &code),
        exchange_once(&router, &barrier, &code),
        exchange_once(&router, &barrier, &code),
        exchange_once(&router, &barrier, &code),
        exchange_once(&router, &barrier, &code),
        exchange_once(&router, &barrier, &code),
        exchange_once(&router, &barrier, &code)
    );
    let results = [r0, r1, r2, r3, r4, r5, r6, r7];

    let mut winners: Vec<String> = Vec::new();
    let mut error_bodies: Vec<String> = Vec::new();
    for (index, (status, headers, body)) in results.iter().enumerate() {
        if *status == StatusCode::OK {
            let token = assert_token_success_shape(
                &format!("concurrent winner (task {index})"),
                body,
                "read_write",
                &code,
            );
            winners.push(token);
        } else {
            assert_token_error(
                &format!("concurrent loser (task {index})"),
                *status,
                headers,
                body,
                StatusCode::BAD_REQUEST,
                &invalid_grant_body(),
            );
            error_bodies.push(body.to_string());
            // No raw code (and, checked below once any winner token is
            // known, no raw token) may appear in an error body.
            assert!(
                !body.to_string().contains(&code),
                "concurrent loser (task {index}) echoed the code: {body}"
            );
        }
    }
    // Nondeterministic winner count under strict replay: 0 if a loser
    // flagged the replay while the winner was minting (the winner then
    // revokes its own just-minted key and returns invalid_grant), 1 if the
    // winner finished before any loser flagged it (a loser then revokes
    // the attached key). Never more than one: the consume is atomic.
    assert!(
        winners.len() <= 1,
        "at most one exchange may return 200, got {winners:?}"
    );
    assert_eq!(
        error_bodies.len() + winners.len(),
        8,
        "every racer must be accounted for"
    );
    for error_text in &error_bodies {
        for token in &winners {
            assert!(
                !error_text.contains(token),
                "error body echoed the winner token: {error_text}"
            );
        }
    }

    // Deterministic end state: exactly one key row was minted for this
    // identity under the OAuth name, and ZERO active keys remain -- the
    // winner revoked its own key when `attach_api_key` reported the replay
    // flag, or a loser revoked it after the attach (`mark_replayed`
    // returning the attached id). No ordering leaves a live key.
    let (total, active) = api_key_counts(&pool, identity_id).await;
    assert_eq!(total, 1, "exactly one key row minted in total");
    assert_eq!(active, 0, "strict replay must leave no active key");
    let oauth_named_total: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM api_keys WHERE identity_id = $1 AND name = $2")
            .bind(identity_id)
            .bind("OAuth: OpenCode")
            .fetch_one(&pool)
            .await
            .expect("count OAuth-named api keys");
    assert_eq!(
        oauth_named_total, 1,
        "the single minted row must carry the OAuth name"
    );

    let row = code_row_for_code(&pool, &code).await;
    assert!(row.consumed_at.is_some(), "code row must be consumed");
    assert!(
        code_replayed_at(&pool, &code).await.is_some(),
        "concurrent duplicates must set replayed_at on the code row"
    );
    let key_id = row.api_key_id.expect("winner key attached to code row");
    assert!(
        key_revoked_at(&pool, key_id).await.is_some(),
        "the single minted key must end revoked"
    );
    assert!(
        list_api_keys_via_rest(&router, &user).await.is_empty(),
        "no active OAuth key may be listed after concurrent duplicates"
    );

    if let Some(winner_token) = winners.first() {
        // The one minted key is the winner's, even though that token was
        // returned: every loser error body above was also checked against
        // it, and the key behind it must already be dead.
        let stored_hash: String =
            sqlx::query_scalar("SELECT token_hash FROM api_keys WHERE id = $1")
                .bind(key_id)
                .fetch_one(&pool)
                .await
                .expect("read concurrent key hash");
        assert_eq!(
            stored_hash,
            sha256_hex(winner_token),
            "the one minted key is the winner's"
        );
        // Dead on arrival: POST /api/mcp must answer 401 with the OAuth
        // resource_metadata challenge (assert_mcp_token_rejected pins both).
        assert_mcp_token_rejected(
            &router,
            winner_token,
            "winner token after concurrent duplicates",
        )
        .await;
    }
    assert_eq!(count_oauth_codes(&pool).await, 1);
}
