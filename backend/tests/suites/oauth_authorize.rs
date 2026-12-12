//! Discovery + authorize (GET/POST) + consent page + CSRF + CIMD handling.
//!
//! Implements plan §B O1–O10, O20, O21, O22 (CIMD part), O23, and the
//! authorize parts of O2/O3/O24, under the orchestrator rulings DG1–DG9 in
//! `/tmp/oauth-design.md`. Token-exchange behaviours (O11+) are owned by
//! `oauth_token.rs` (T2b); the approve tests here pin only the code row.
//!
//! Pins of real behaviour that differ from the plan's first reading are
//! commented inline (see the uppercase-client_id, oversize, numeric
//! client_name, code_challenge-tamper, and session-first-on-GET notes).
//! GET /authorize is session-first (after query parsing): no session means
//! a `/login?return=…` redirect with no CIMD fetch and no validation.

use std::collections::BTreeMap;
use std::sync::Arc;

use axum::Router;
use axum::body::Body;
use axum::http::{HeaderMap, Method, Request, StatusCode, header};
use calco_backend::auth::domain::ClientMetadataFetchError;
use serde_json::{Value, json};
use sqlx::PgPool;

use crate::common::mcp::*;
use crate::common::oauth::*;
use crate::common::*;

const INVALID_REQUEST_TEXT: &str = "This sign-in request is invalid";
const VERIFY_APPLICATION_TEXT: &str = "Could not verify the application";
const FETCH_MARKER: &str = "upstream-secret-marker-7f3a";
const CSP: &str =
    "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'";

// ─── File-local helpers ────────────────────────────────────────────────────

fn borrowed(pairs: &[(String, String)]) -> Vec<(&str, &str)> {
    pairs
        .iter()
        .map(|(key, value)| (key.as_str(), value.as_str()))
        .collect()
}

fn hidden_pairs(html: &str, decision: &str) -> Vec<(String, String)> {
    let mut pairs: Vec<(String, String)> = hidden_fields(html).into_iter().collect();
    pairs.push(("decision".to_string(), decision.to_string()));
    pairs
}

async fn get_consent_html(router: &Router, cookie: &str, query: &str, label: &str) -> String {
    let (status, _headers, bytes) = send(router, get_authorize(Some(cookie), query)).await;
    assert_status(status, StatusCode::OK, &bytes);
    let html = String::from_utf8(bytes.to_vec()).expect("consent page is UTF-8");
    assert!(!html.is_empty(), "{label}: empty consent page");
    html
}

fn assert_oauth_code_shape(code: &str, label: &str) {
    assert_eq!(code.len(), 43, "{label}: code length: {code}");
    assert!(
        code.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')),
        "{label}: code alphabet: {code}"
    );
}

fn default_hidden_map() -> BTreeMap<String, String> {
    let mut map = BTreeMap::new();
    map.insert("response_type".to_string(), "code".to_string());
    map.insert("client_id".to_string(), OAUTH_CLIENT_ID.to_string());
    map.insert("redirect_uri".to_string(), OAUTH_REDIRECT_URI.to_string());
    map.insert("code_challenge".to_string(), OAUTH_CHALLENGE.to_string());
    map.insert("code_challenge_method".to_string(), "S256".to_string());
    map.insert("state".to_string(), OAUTH_STATE.to_string());
    map.insert("resource".to_string(), OAUTH_RESOURCE.to_string());
    map
}

async fn assert_code_count(pool: &PgPool, expected: i64, label: &str) {
    assert_eq!(
        count_oauth_codes(pool).await,
        expected,
        "{label}: oauth_authorization_codes row count"
    );
}

fn assert_consent_security_headers(headers: &HeaderMap, label: &str) {
    assert_eq!(
        header_str(headers, header::CONTENT_TYPE.as_str()),
        "text/html; charset=utf-8",
        "{label}"
    );
    assert_eq!(
        header_str(headers, "content-security-policy"),
        CSP,
        "{label}: CSP (exact equality also proves there is no form-action)"
    );
    assert_eq!(header_str(headers, "x-frame-options"), "DENY", "{label}");
    // `same-origin`, never `no-referrer`: with `no-referrer` real browsers send
    // `Origin: null` on the consent form's POST, which the CSRF check rejects
    // (found by a real-browser run). `same-origin` keeps `Origin` correct and
    // still sends no referrer to the cross-origin loopback callback.
    assert_eq!(
        header_str(headers, "referrer-policy"),
        "same-origin",
        "{label}"
    );
    assert_no_store(headers);
}

fn assert_html_error_with_text(
    status: StatusCode,
    headers: &HeaderMap,
    bytes: &axum::body::Bytes,
    expected: StatusCode,
    text: &str,
    _label: &str,
) {
    // Exact whole-body equality (in `assert_html_error`) pins `text` as the
    // page's only message and thereby proves the fetcher marker cannot be
    // embedded anywhere in the body.
    assert_html_error(status, headers, bytes, expected, text);
}

// ─── O1: discovery ─────────────────────────────────────────────────────────

#[sqlx::test]
async fn discovery_documents_are_exact_when_oauth_enabled(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool, fetcher.clone()).await;

    let expected_protected = json!({
        "resource": "http://localhost/api/mcp",
        "authorization_servers": ["http://localhost"],
        "bearer_methods_supported": ["header"],
        "scopes_supported": ["read", "read_write"],
    });
    for uri in [
        "/.well-known/oauth-protected-resource",
        "/.well-known/oauth-protected-resource/api/mcp",
    ] {
        let (status, headers, bytes) = send(&router, empty_request(Method::GET, uri, None)).await;
        assert_status(status, StatusCode::OK, &bytes);
        assert_eq!(
            header_str(&headers, header::CONTENT_TYPE.as_str()),
            "application/json",
            "uri: {uri}"
        );
        assert_no_store(&headers);
        let body: Value = serde_json::from_slice(&bytes).expect("protected-resource is JSON");
        assert_eq!(body, expected_protected, "uri: {uri}");
    }

    let expected_as = json!({
        "issuer": "http://localhost",
        "authorization_endpoint": "http://localhost/api/oauth/authorize",
        "token_endpoint": "http://localhost/api/oauth/token",
        "response_types_supported": ["code"],
        "grant_types_supported": ["authorization_code"],
        "code_challenge_methods_supported": ["S256"],
        "token_endpoint_auth_methods_supported": ["none"],
        "scopes_supported": ["read", "read_write"],
        "client_id_metadata_document_supported": true,
        "authorization_response_iss_parameter_supported": true,
    });
    let (status, headers, bytes) = send(
        &router,
        empty_request(Method::GET, "/.well-known/oauth-authorization-server", None),
    )
    .await;
    assert_status(status, StatusCode::OK, &bytes);
    assert_eq!(
        header_str(&headers, header::CONTENT_TYPE.as_str()),
        "application/json"
    );
    assert_no_store(&headers);
    let body: Value = serde_json::from_slice(&bytes).expect("authorization-server is JSON");
    assert_eq!(body, expected_as);

    // Well-known documents live at the root, not under /api; the token
    // endpoint likewise lives only under /api.
    let (status, headers, _bytes) = send(
        &router,
        empty_request(
            Method::GET,
            "/api/.well-known/oauth-authorization-server",
            None,
        ),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND, "nested well-known must 404");
    assert!(headers.get(header::LOCATION).is_none());

    let root_token = Request::builder()
        .method(Method::POST)
        .uri("/oauth/token")
        .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded")
        .body(Body::from(form_encode_pairs(&token_fields(
            "a".repeat(43).as_str(),
        ))))
        .expect("build root token request");
    let (status, headers, _bytes) = send(&router, root_token).await;
    assert_eq!(status, StatusCode::NOT_FOUND, "root /oauth/token must 404");
    assert!(headers.get(header::LOCATION).is_none());

    assert_eq!(
        fetcher.calls(),
        Vec::<String>::new(),
        "discovery must never fetch CIMD"
    );
}

// ─── O2: disabled everywhere ───────────────────────────────────────────────

#[sqlx::test]
async fn oauth_disabled_returns_404_everywhere_and_keeps_plain_bearer_401(pool: PgPool) {
    // DG1: default app() keeps OAuth disabled (public_base_url: None).
    let router = app(pool.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let params = AuthorizeParams::default();
    let authorize_uri = format!("/api/oauth/authorize?{}", params.to_query());

    for uri in [
        "/.well-known/oauth-protected-resource",
        "/.well-known/oauth-protected-resource/api/mcp",
        "/.well-known/oauth-authorization-server",
    ] {
        let (status, _headers, bytes) = send(&router, empty_request(Method::GET, uri, None)).await;
        assert_eq!(
            status,
            StatusCode::NOT_FOUND,
            "uri: {uri}, body: {}",
            String::from_utf8_lossy(&bytes)
        );
        assert!(
            bytes.is_empty(),
            "uri: {uri}: disabled 404 body must be empty"
        );
    }

    for (label, req) in [
        (
            "authorize GET without cookie",
            empty_request(Method::GET, &authorize_uri, None),
        ),
        (
            "authorize GET with user cookie",
            empty_request(Method::GET, &authorize_uri, Some(&user)),
        ),
    ] {
        let (status, headers, _bytes) = send(&router, req).await;
        assert_eq!(status, StatusCode::NOT_FOUND, "{label}");
        assert!(headers.get(header::LOCATION).is_none(), "{label}");
    }

    let mut post_fields: Vec<(String, String)> = params.to_pairs();
    post_fields.push(("decision".to_string(), "approve".to_string()));
    let (status, headers, _bytes) = send(
        &router,
        post_authorize_form(Some(&user), &borrowed(&post_fields), &[]),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::NOT_FOUND,
        "authorize POST when disabled"
    );
    assert!(headers.get(header::LOCATION).is_none());

    let code = "a".repeat(43);
    let (status, headers, _bytes) = send(&router, token_form(&token_fields(&code))).await;
    assert_eq!(status, StatusCode::NOT_FOUND, "token POST when disabled");
    assert!(headers.get(header::LOCATION).is_none());

    // MCP 401 stays exactly `Bearer` (no resource_metadata) when disabled.
    for (label, request) in [
        (
            "missing Authorization header",
            McpRequest::post(tools_list_body(1)),
        ),
        (
            "bogus bearer token",
            McpRequest::post(tools_list_body(2)).token("bogus-token-that-was-never-issued-000000"),
        ),
    ] {
        let (status, headers, bytes) = send_mcp(&router, request).await;
        let body: Value = serde_json::from_slice(&bytes).expect("401 body is JSON");
        assert_eq!(status, StatusCode::UNAUTHORIZED, "{label}: {body}");
        assert_eq!(
            header_str(&headers, header::WWW_AUTHENTICATE.as_str()),
            "Bearer",
            "{label}: disabled challenge must be exactly Bearer"
        );
        assert_eq!(body["error"]["code"], "invalid_api_key", "{label}: {body}");
    }

    assert_code_count(&pool, 0, "disabled app").await;
}

// ─── O3: MCP 401 challenge on every failure path ───────────────────────────

#[sqlx::test]
async fn mcp_401_challenge_carries_resource_metadata_on_every_auth_failure_when_enabled(
    pool: PgPool,
) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let expected_body = json!({"error": {"code": "invalid_api_key", "message": "invalid_api_key"}});
    let check_401 =
        |status: StatusCode, headers: &HeaderMap, bytes: &axum::body::Bytes, label: &str| {
            assert_eq!(status, StatusCode::UNAUTHORIZED, "{label}");
            assert_www_authenticate_oauth(headers, OAUTH_BASE);
            let body: Value = serde_json::from_slice(bytes).expect("401 body is JSON");
            assert_eq!(body, expected_body, "{label}");
        };

    // Missing Authorization header.
    let (status, headers, bytes) = send_mcp(&router, McpRequest::post(tools_list_body(1))).await;
    check_401(status, &headers, &bytes, "missing Authorization header");

    // Duplicate Authorization headers (two Bearer values).
    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tools_list_body(2))
            .token("first-token-value-that-is-long-enough-00000")
            .header(
                "Authorization",
                "Bearer second-token-value-that-is-long-enough-000",
            ),
    )
    .await;
    check_401(status, &headers, &bytes, "duplicate Authorization headers");

    // Malformed bearer values.
    for (label, raw) in [
        ("scheme only, no token", "Bearer"),
        ("wrong scheme", "Basic abcdefghij"),
        ("space inside token", "Bearer tok en"),
        ("no scheme at all", "abcdefghij"),
    ] {
        let (status, headers, bytes) = send_mcp(
            &router,
            McpRequest::post(tools_list_body(3)).authorization(raw),
        )
        .await;
        check_401(status, &headers, &bytes, label);
    }

    // Syntactically valid but unknown key.
    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tools_list_body(4))
            .token("calco_pat_unknown-but-well-formed-token-value-0"),
    )
    .await;
    check_401(status, &headers, &bytes, "unknown API key");

    // Revoked key.
    let revoked = create_mcp_api_key(&router, &user, "OAuth challenge revoked", None).await;
    revoke_api_key(&router, &user, &revoked.id).await;
    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tools_list_body(5)).token(&revoked.token),
    )
    .await;
    check_401(status, &headers, &bytes, "revoked API key");

    // Expired key.
    let expired = create_mcp_api_key(&router, &user, "OAuth challenge expired", None).await;
    expire_api_key(&pool, &expired.id).await;
    let (status, headers, bytes) = send_mcp(
        &router,
        McpRequest::post(tools_list_body(6)).token(&expired.token),
    )
    .await;
    check_401(status, &headers, &bytes, "expired API key");

    // Positive control: a live read_write key still authenticates (the
    // challenge only appears on 401s). A scope-less manual key defaults to
    // read scope, hence the explicit Some("read_write").
    let live = create_mcp_api_key(&router, &user, "OAuth challenge live", Some("read_write")).await;
    let tools = list_tools(&router, &live.token, 7).await;
    assert_eq!(
        sorted_tool_names(&tools),
        [
            "create_log",
            "delete_log",
            "get_daily_summary",
            "get_food",
            "list_logs",
            "search_foods"
        ],
        "live read_write key must list exactly the six tools"
    );

    assert_code_count(&pool, 0, "MCP 401 challenge test must mint no codes").await;
}

// ─── O4/O5: unauthenticated GET, session before any validation ─────────────

#[sqlx::test]
async fn unauthenticated_authorize_redirects_to_login_without_any_fetch(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let params = AuthorizeParams::default();
    let query = params.to_query();

    // Literal expected Location: the percent-encoding of the full original
    // path+query, written out in full (not recomputed with the test encoder).
    let expected_login = "/login?return=%2Fapi%2Foauth%2Fauthorize%3Fresponse_type%3Dcode%26client_id%3Dhttps%253A%252F%252Fopencode.ai%252Foauth%252Fopencode%252Fclient.json%26redirect_uri%3Dhttp%253A%252F%252F127.0.0.1%253A19876%252Fcallback%26code_challenge%3DE9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM%26code_challenge_method%3DS256%26state%3Dstate-123%26resource%3Dhttp%253A%252F%252Flocalhost%252Fapi%252Fmcp";

    let before = fetcher.calls().len();
    let (status, headers, bytes) = send(&router, get_authorize(None, &query)).await;
    assert_eq!(
        status,
        StatusCode::FOUND,
        "body: {}",
        String::from_utf8_lossy(&bytes)
    );
    assert_eq!(location_header(&headers), expected_login);
    assert_no_store(&headers);
    assert_eq!(header_str(&headers, "referrer-policy"), "no-referrer");
    assert_eq!(
        fetcher.calls().len() - before,
        0,
        "unauthenticated GET must redirect to login WITHOUT any fetch"
    );

    // Garbage session cookie behaves exactly like no cookie (no fetch).
    let before = fetcher.calls().len();
    let (status, headers, _bytes) = send(
        &router,
        get_authorize(Some("calco_session=garbage"), &query),
    )
    .await;
    assert_eq!(status, StatusCode::FOUND, "garbage cookie");
    assert_eq!(location_header(&headers), expected_login, "garbage cookie");
    assert_eq!(
        fetcher.calls().len() - before,
        0,
        "garbage cookie must not trigger any fetch"
    );

    // Ordering: invalid client_id while logged out is also the login
    // redirect (session first: no validation, no fetch, never a 400 here).
    let bad_client = AuthorizeParams::default()
        .client_id("https://opencode.ai.evil.com/oauth/opencode/client.json");
    let bad_client_query = bad_client.to_query();
    let expected_bad_login = format!(
        "/login?return={}",
        percent_encode_component(&format!("/api/oauth/authorize?{bad_client_query}"))
    );
    let before = fetcher.calls().len();
    let (status, headers, _bytes) = send(&router, get_authorize(None, &bad_client_query)).await;
    assert_eq!(status, StatusCode::FOUND, "invalid client while logged out");
    assert_eq!(
        location_header(&headers),
        expected_bad_login,
        "invalid client while logged out must redirect to login, never 400"
    );
    assert_eq!(
        fetcher.calls().len() - before,
        0,
        "invalid client while logged out must not fetch"
    );

    // Ordering: untrusted redirect_uri while logged out is the login
    // redirect too (no validation, no fetch, never a 400 or error redirect).
    let bad_redirect = AuthorizeParams::default().redirect_uri("https://evil.example/callback");
    let bad_redirect_query = bad_redirect.to_query();
    let expected_bad_redirect_login = format!(
        "/login?return={}",
        percent_encode_component(&format!("/api/oauth/authorize?{bad_redirect_query}"))
    );
    let before = fetcher.calls().len();
    let (status, headers, _bytes) = send(&router, get_authorize(None, &bad_redirect_query)).await;
    assert_eq!(
        status,
        StatusCode::FOUND,
        "invalid redirect_uri while logged out"
    );
    assert_eq!(
        location_header(&headers),
        expected_bad_redirect_login,
        "invalid redirect_uri while logged out must redirect to login"
    );
    assert_eq!(
        fetcher.calls().len() - before,
        0,
        "invalid redirect_uri while logged out must not fetch"
    );

    // Ordering pin (flipped): a trusted redirect_uri with an inner error
    // (bad response_type) while logged out now gets the login redirect (no
    // error redirect to the client, no fetch) — session precedes validation.
    let inner_bad = AuthorizeParams::default().response_type("token");
    let inner_bad_query = inner_bad.to_query();
    let expected_inner_login = format!(
        "/login?return={}",
        percent_encode_component(&format!("/api/oauth/authorize?{inner_bad_query}"))
    );
    let before = fetcher.calls().len();
    let (status, headers, _bytes) = send(&router, get_authorize(None, &inner_bad_query)).await;
    assert_eq!(
        status,
        StatusCode::FOUND,
        "trusted-but-invalid while logged out"
    );
    assert_eq!(
        location_header(&headers),
        expected_inner_login,
        "logged-out inner error must get the login redirect, not an error redirect"
    );
    assert_eq!(
        fetcher.calls().len() - before,
        0,
        "logged-out inner error must not fetch"
    );

    // Logged-in counterpart: the same inner error reaches validation and
    // returns the 302 error redirect to the trusted redirect_uri (1 fetch).
    let before = fetcher.calls().len();
    let (status, headers, _bytes) =
        send(&router, get_authorize(Some(&user), &inner_bad_query)).await;
    assert_eq!(status, StatusCode::FOUND, "logged-in inner error");
    let location = location_header(&headers);
    assert_redirect_error(
        &location,
        OAUTH_REDIRECT_URI,
        "unsupported_response_type",
        Some(OAUTH_STATE),
    );
    assert_eq!(
        fetcher.calls().len() - before,
        1,
        "logged-in inner error fetches exactly once"
    );

    assert_code_count(&pool, 0, "unauthenticated authorize").await;
}

#[sqlx::test]
async fn logged_in_invalid_client_is_html_400_but_logged_out_redirects_to_login(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let bad_client = AuthorizeParams::default()
        .client_id("https://opencode.ai.evil.com/oauth/opencode/client.json");
    let bad_query = bad_client.to_query();
    let expected_login = format!(
        "/login?return={}",
        percent_encode_component(&format!("/api/oauth/authorize?{bad_query}"))
    );

    // Logged out: login redirect, no validation, no fetch.
    let before = fetcher.calls().len();
    let (status, headers, _bytes) = send(&router, get_authorize(None, &bad_query)).await;
    assert_eq!(status, StatusCode::FOUND, "logged-out invalid client");
    assert_eq!(location_header(&headers), expected_login);
    assert_eq!(
        fetcher.calls().len() - before,
        0,
        "logged-out invalid client must not fetch"
    );

    // Logged in: HTML 400 (allowlist gate rejects before any fetch).
    let before = fetcher.calls().len();
    let (status, headers, bytes) = send(&router, get_authorize(Some(&user), &bad_query)).await;
    assert_html_error_with_text(
        status,
        &headers,
        &bytes,
        StatusCode::BAD_REQUEST,
        INVALID_REQUEST_TEXT,
        "logged-in invalid client",
    );
    assert_eq!(
        fetcher.calls().len() - before,
        0,
        "logged-in invalid client must not fetch"
    );
    assert_code_count(&pool, 0, "logged-in vs logged-out invalid client").await;
}

// ─── O6 (consent half): consent page exactness ─────────────────────────────

#[sqlx::test]
async fn consent_page_has_exact_headers_hidden_fields_and_grant_text(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    // Default scope (absent => read_write grant text).
    let params = AuthorizeParams::default();
    let (status, headers, bytes) =
        send(&router, get_authorize(Some(&user), &params.to_query())).await;
    assert_status(status, StatusCode::OK, &bytes);
    assert_consent_security_headers(&headers, "consent page (default scope)");
    // The html_error helper's no-Location rule does not apply here; a consent
    // page must not redirect either.
    assert!(
        headers.get(header::LOCATION).is_none(),
        "consent page must not redirect"
    );

    let html = String::from_utf8(bytes.to_vec()).expect("consent page is UTF-8");
    assert!(html.contains("OpenCode"), "client name missing: {html}");
    assert!(
        html.contains("<h1>Authorize opencode.ai</h1>"),
        "heading must derive from the client_id host: {html}"
    );
    assert!(
        html.contains("<strong>\"OpenCode\"</strong> (opencode.ai)"),
        "quoted client name + client_id host missing: {html}"
    );
    assert!(
        html.contains("<code>https://opencode.ai/oauth/opencode/client.json</code>"),
        "full client_id in <code> missing: {html}"
    );
    assert!(
        html.contains("<code>http://127.0.0.1:19876/callback</code>"),
        "full redirect_uri in <code> missing: {html}"
    );
    assert!(
        html.contains(
            "Only approve if you just started this connection from that application on your own computer."
        ),
        "warning sentence missing: {html}"
    );
    assert!(
        html.contains("You are signed in as tester."),
        "signed-in username missing: {html}"
    );
    assert!(
        html.contains("read and write access to your CalCo data"),
        "default grant text missing: {html}"
    );
    assert!(
        html.contains("redirected to 127.0.0.1:19876"),
        "redirect target host missing: {html}"
    );
    assert!(
        html.contains("<form method=\"post\" action=\"/api/oauth/authorize\">"),
        "consent form tag missing: {html}"
    );
    assert!(
        html.contains(
            "<button type=\"submit\" name=\"decision\" value=\"approve\">Approve</button>"
        ),
        "approve button missing: {html}"
    );
    assert!(
        html.contains("<button type=\"submit\" name=\"decision\" value=\"deny\">Deny</button>"),
        "deny button missing: {html}"
    );
    assert_eq!(
        hidden_fields(&html),
        default_hidden_map(),
        "hidden fields (default scope)"
    );
    let controls = consent_form_fields(&html);
    assert_eq!(
        controls.len(),
        9,
        "7 hidden fields + 2 buttons: {controls:?}"
    );

    // Explicit scope=read: read-only grant text, scope carried as a field.
    let read_params = AuthorizeParams::default().scope("read");
    let (status, headers, bytes) =
        send(&router, get_authorize(Some(&user), &read_params.to_query())).await;
    assert_status(status, StatusCode::OK, &bytes);
    assert_consent_security_headers(&headers, "consent page (scope=read)");
    let html = String::from_utf8(bytes.to_vec()).expect("consent page is UTF-8");
    assert!(
        html.contains("read-only access"),
        "read grant text missing: {html}"
    );
    assert!(
        !html.contains("read and write access"),
        "read consent must not claim write access: {html}"
    );
    assert!(
        html.contains("<code>https://opencode.ai/oauth/opencode/client.json</code>"),
        "full client_id in <code> missing (scope=read): {html}"
    );
    assert!(
        html.contains(
            "Only approve if you just started this connection from that application on your own computer."
        ),
        "warning sentence missing (scope=read): {html}"
    );
    let mut expected_read = default_hidden_map();
    expected_read.insert("scope".to_string(), "read".to_string());
    assert_eq!(
        hidden_fields(&html),
        expected_read,
        "hidden fields (scope=read)"
    );

    // Validated documents are cached by client_id: the first GET fetches,
    // the second (scope=read) is a cache hit with no refetch.
    assert_eq!(
        fetcher.calls(),
        vec![OAUTH_CLIENT_ID.to_string()],
        "first consent GET fetches once; second hits the validated-doc cache"
    );
    assert_code_count(&pool, 0, "consent GETs must mint no codes").await;
}

// ─── O6 (XSS half) ─────────────────────────────────────────────────────────

#[sqlx::test]
async fn consent_page_escapes_hostile_client_name_and_redirect_values(pool: PgPool) {
    let payload = "<script>alert(1)</script>\"'&";
    // The hostile payload rides in the *path* of an https redirect listed in
    // the document and requested verbatim (https exact-match branch). A
    // literally hostile host cannot pass validation: any quote/@/% in the
    // authority makes redirect_uri_allowed reject it (pinned by the
    // never-redirect table), so attribute-context escaping of the full
    // redirect_uri is the enforceable surface here.
    let hostile_redirect = "https://opencode.ai/\"><script>alert(1)</script>";
    let hostile_state = "x\"><script>alert(2)</script>";

    let fetcher = Arc::new(FakeClientMetadataFetcher::new().with_valid_doc(
        OAUTH_CLIENT_ID,
        payload,
        &[hostile_redirect, OAUTH_LISTED_LOOPBACK_127],
    ));
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let params = AuthorizeParams::default()
        .redirect_uri(hostile_redirect)
        .state(hostile_state);
    let (status, headers, bytes) =
        send(&router, get_authorize(Some(&user), &params.to_query())).await;
    assert_status(status, StatusCode::OK, &bytes);
    assert_consent_security_headers(&headers, "XSS consent page");

    let html = String::from_utf8(bytes.to_vec()).expect("consent page is UTF-8");
    // Raw payloads absent in text and attribute contexts.
    assert!(
        !html.contains(payload),
        "raw client_name payload leaked: {html}"
    );
    assert!(
        !html.contains("<script"),
        "unescaped script tag leaked: {html}"
    );
    assert!(
        !html.contains(hostile_redirect),
        "raw hostile redirect_uri leaked: {html}"
    );
    assert!(
        !html.contains(hostile_state),
        "raw hostile state leaked: {html}"
    );
    // Escaped forms present (escape_html: ' -> &#x27;).
    assert!(
        html.contains("&lt;script&gt;alert(1)&lt;/script&gt;&quot;&#x27;&amp;"),
        "escaped client_name missing: {html}"
    );
    assert!(
        html.contains("https://opencode.ai/&quot;&gt;&lt;script&gt;alert(1)&lt;/script&gt;"),
        "escaped redirect_uri attribute missing: {html}"
    );
    assert!(
        html.contains("x&quot;&gt;&lt;script&gt;alert(2)&lt;/script&gt;"),
        "escaped state attribute missing: {html}"
    );
    // The redirect *host* display still shows the parsed host.
    assert!(
        html.contains("redirected to opencode.ai."),
        "redirect host display missing: {html}"
    );
    // Heading derives from the client_id host, never the doc-controlled
    // name (here a `<script>` payload).
    assert!(
        html.contains("<h1>Authorize opencode.ai</h1>"),
        "heading must be the client_id host: {html}"
    );
    assert!(
        !html.contains("<h1>Authorize &lt;script&gt;"),
        "heading must not use the doc-controlled client_name: {html}"
    );
    // Full client_id and redirect_uri in <code>, escaped (the hostile
    // redirect path must be escaped inside the new <code> element too).
    assert!(
        html.contains("<code>https://opencode.ai/oauth/opencode/client.json</code>"),
        "full client_id in <code> missing: {html}"
    );
    assert!(
        html.contains(
            "<code>https://opencode.ai/&quot;&gt;&lt;script&gt;alert(1)&lt;/script&gt;</code>"
        ),
        "escaped full redirect_uri in <code> missing: {html}"
    );
    assert!(
        html.contains(
            "Only approve if you just started this connection from that application on your own computer."
        ),
        "warning sentence missing: {html}"
    );
    // HTML-unescaping the hidden fields round-trips the exact originals.
    let hidden = hidden_fields(&html);
    assert_eq!(
        hidden.get("redirect_uri").map(String::as_str),
        Some(hostile_redirect)
    );
    assert_eq!(hidden.get("state").map(String::as_str), Some(hostile_state));

    // Heading spoof #2: a doc-controlled name that looks like the host plus
    // a trust claim must still not become the heading (host-derived), while
    // the quoted name and the full URLs remain visible for scrutiny. A
    // distinct client_id is used so the validated-doc cache (keyed by
    // client_id) cannot return the first phase's document.
    let spoofed_client_id = "https://opencode.ai/oauth/spoofed/client.json";
    fetcher.register_valid_doc(
        spoofed_client_id,
        "opencode.ai — Official",
        &[OAUTH_LISTED_LOOPBACK_127],
    );
    let spoofed_params = AuthorizeParams::default().client_id(spoofed_client_id);
    let html2 = get_consent_html(
        &router,
        &user,
        &spoofed_params.to_query(),
        "spoofed-name consent",
    )
    .await;
    assert!(
        html2.contains("<h1>Authorize opencode.ai</h1>"),
        "heading must derive from the client_id host, not the spoofed name: {html2}"
    );
    assert!(
        !html2.contains("<h1>Authorize opencode.ai — Official</h1>"),
        "heading must not use the spoofed client_name: {html2}"
    );
    assert!(
        html2.contains("\"opencode.ai — Official\""),
        "spoofed name must appear only quoted: {html2}"
    );
    assert!(
        html2.contains("<code>https://opencode.ai/oauth/spoofed/client.json</code>"),
        "full client_id in <code> missing (spoofed name): {html2}"
    );
    assert!(
        html2.contains("<code>http://127.0.0.1:19876/callback</code>"),
        "full redirect_uri in <code> missing (spoofed name): {html2}"
    );

    assert_code_count(&pool, 0, "XSS consent GET").await;
}

// ─── O7: never-redirect table ──────────────────────────────────────────────

#[sqlx::test]
async fn authorize_invalid_client_or_redirect_never_redirects(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    // Every row runs with the logged-in user cookie: with session-first GET,
    // logged-out rows would short-circuit to /login before validation.
    // (label, params, expected status, expected fetcher-call delta)
    // Pin: uppercase host/scheme variants pass validate_client_id_url (the
    // url crate lowercases host+scheme for the fetch URL) but then fail the
    // exact document client_id comparison against the original string, so
    // they still end at HTML 400 with exactly one fetch. Every other
    // client_id row is rejected before any fetch (delta 0).
    let client_rows: Vec<(&str, AuthorizeParams, StatusCode, usize)> = vec![
        (
            "client_id http (not https)",
            AuthorizeParams::default().client_id("http://opencode.ai/oauth/opencode/client.json"),
            StatusCode::BAD_REQUEST,
            0,
        ),
        (
            "client_id suffix host opencode.ai.evil.com",
            AuthorizeParams::default().client_id("https://opencode.ai.evil.com/oauth/client.json"),
            StatusCode::BAD_REQUEST,
            0,
        ),
        (
            "client_id prefix host evilopencode.ai",
            AuthorizeParams::default().client_id("https://evilopencode.ai/oauth/client.json"),
            StatusCode::BAD_REQUEST,
            0,
        ),
        (
            "client_id subdomain not on allowlist",
            AuthorizeParams::default().client_id("https://sub.opencode.ai/oauth/client.json"),
            StatusCode::BAD_REQUEST,
            0,
        ),
        (
            "client_id port 8443",
            AuthorizeParams::default()
                .client_id("https://opencode.ai:8443/oauth/opencode/client.json"),
            StatusCode::BAD_REQUEST,
            0,
        ),
        (
            "client_id userinfo with evil host",
            AuthorizeParams::default()
                .client_id("https://opencode.ai@evil.com/oauth/opencode/client.json"),
            StatusCode::BAD_REQUEST,
            0,
        ),
        (
            "client_id userinfo on allowed host",
            AuthorizeParams::default()
                .client_id("https://user@opencode.ai/oauth/opencode/client.json"),
            StatusCode::BAD_REQUEST,
            0,
        ),
        (
            "client_id with fragment",
            AuthorizeParams::default()
                .client_id("https://opencode.ai/oauth/opencode/client.json#frag"),
            StatusCode::BAD_REQUEST,
            0,
        ),
        (
            "client_id root path (no slash)",
            AuthorizeParams::default().client_id("https://opencode.ai"),
            StatusCode::BAD_REQUEST,
            0,
        ),
        (
            "client_id root path (slash)",
            AuthorizeParams::default().client_id("https://opencode.ai/"),
            StatusCode::BAD_REQUEST,
            0,
        ),
        (
            "client_id missing",
            AuthorizeParams::default().without("client_id"),
            StatusCode::BAD_REQUEST,
            0,
        ),
        (
            "client_id empty",
            AuthorizeParams::default().client_id(""),
            StatusCode::BAD_REQUEST,
            0,
        ),
        (
            "client_id uppercase host (fetch normalization pin)",
            AuthorizeParams::default().client_id("https://OPENCODE.AI/oauth/opencode/client.json"),
            StatusCode::BAD_REQUEST,
            1,
        ),
        (
            "client_id uppercase scheme (fetch normalization pin)",
            AuthorizeParams::default().client_id("HTTPS://opencode.ai/oauth/opencode/client.json"),
            StatusCode::BAD_REQUEST,
            1,
        ),
        (
            "client metadata document missing (unregistered allowlisted id)",
            AuthorizeParams::default().client_id("https://opencode.ai/oauth/missing/client.json"),
            StatusCode::BAD_GATEWAY,
            1,
        ),
    ];

    for (label, params, expected_status, expected_delta) in &client_rows {
        let before = fetcher.calls().len();
        let (status, headers, bytes) =
            send(&router, get_authorize(Some(&user), &params.to_query())).await;
        let text = if *expected_status == StatusCode::BAD_GATEWAY {
            VERIFY_APPLICATION_TEXT
        } else {
            INVALID_REQUEST_TEXT
        };
        assert_html_error_with_text(status, &headers, &bytes, *expected_status, text, label);
        assert_eq!(
            fetcher.calls().len() - before,
            *expected_delta,
            "{label}: fetcher call delta"
        );
        assert_code_count(&pool, 0, label).await;
    }

    let redirect_rows: Vec<(&str, AuthorizeParams)> = vec![
        (
            "redirect_uri https evil.example",
            AuthorizeParams::default().redirect_uri("https://evil.example/callback"),
        ),
        (
            "redirect_uri https non-listed on allowed host",
            AuthorizeParams::default().redirect_uri("https://opencode.ai/oauth/redirect"),
        ),
        (
            "redirect_uri loopback suffix host",
            AuthorizeParams::default().redirect_uri("http://127.0.0.1.evil.com/callback"),
        ),
        (
            "redirect_uri wrong loopback path",
            AuthorizeParams::default().redirect_uri("http://127.0.0.1:19876/other-path"),
        ),
        (
            "redirect_uri loopback with extra query",
            AuthorizeParams::default().redirect_uri("http://127.0.0.1:19876/callback?extra=1"),
        ),
        (
            "redirect_uri userinfo on loopback",
            AuthorizeParams::default().redirect_uri("http://user@127.0.0.1:19876/callback"),
        ),
        (
            "redirect_uri userinfo trick (localhost@evil.com)",
            AuthorizeParams::default().redirect_uri("http://localhost@evil.com/callback"),
        ),
        (
            "redirect_uri javascript scheme",
            AuthorizeParams::default().redirect_uri("javascript:alert(1)"),
        ),
        (
            "redirect_uri data scheme",
            AuthorizeParams::default()
                .redirect_uri("data:text/html;base64,PHNjcmlwdD5hbGVydCgxKTwvc2NyaXB0Pg=="),
        ),
        (
            "redirect_uri https on 127.0.0.1 (loopback rule is http-only)",
            AuthorizeParams::default().redirect_uri("https://127.0.0.1:19876/callback"),
        ),
        (
            "redirect_uri loopback with fragment",
            AuthorizeParams::default().redirect_uri("http://127.0.0.1:19876/callback#frag"),
        ),
        (
            "redirect_uri missing",
            AuthorizeParams::default().without("redirect_uri"),
        ),
    ];

    // Cache note: the document parses successfully, so it is cached by
    // client_id on the first redirect row (delta 1); later rows reuse the
    // cached document (delta 0) while the redirect check still runs per row.
    for (index, (label, params)) in redirect_rows.iter().enumerate() {
        let before = fetcher.calls().len();
        let (status, headers, bytes) =
            send(&router, get_authorize(Some(&user), &params.to_query())).await;
        assert_html_error_with_text(
            status,
            &headers,
            &bytes,
            StatusCode::BAD_REQUEST,
            INVALID_REQUEST_TEXT,
            label,
        );
        assert_eq!(
            fetcher.calls().len() - before,
            if index == 0 { 1 } else { 0 },
            "{label}: fetcher call delta"
        );
        assert_code_count(&pool, 0, label).await;
    }

    // Positive control paired with the table: the canonical request still
    // reaches the consent page.
    let html = get_consent_html(
        &router,
        &user,
        &AuthorizeParams::default().to_query(),
        "positive control",
    )
    .await;
    assert!(
        html.contains("OpenCode"),
        "positive control consent: {html}"
    );
}

// ─── DG5: loopback host-kind matching ──────────────────────────────────────

#[sqlx::test]
async fn loopback_redirect_matching_requires_same_host_kind(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::new());
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    // Each phase registers a document with a single listed loopback kind
    // (DG5 ruling: kinds must match exactly, port ignored) under its own
    // distinct client_id, since validated documents are cached by
    // client_id. Requested port differs from the listed port on purpose.
    type PhaseRow = (&'static str, &'static str, bool);
    let phases: Vec<(&str, &str, &str, &[PhaseRow])> = vec![
        (
            "listed 127.0.0.1",
            "https://opencode.ai/oauth/loopback-127/client.json",
            OAUTH_LISTED_LOOPBACK_127,
            &[
                (
                    "requested 127.0.0.1 with port matches",
                    "http://127.0.0.1:19876/callback",
                    true,
                ),
                (
                    "requested localhost must not match listed 127.0.0.1",
                    "http://localhost:19876/callback",
                    false,
                ),
                (
                    "requested [::1] must not match listed 127.0.0.1",
                    "http://[::1]:19876/callback",
                    false,
                ),
            ],
        ),
        (
            "listed localhost",
            "https://opencode.ai/oauth/loopback-localhost/client.json",
            OAUTH_LISTED_LOOPBACK_LOCALHOST,
            &[
                (
                    "requested localhost with port matches",
                    "http://localhost:19876/callback",
                    true,
                ),
                (
                    "requested 127.0.0.1 must not match listed localhost",
                    "http://127.0.0.1:19876/callback",
                    false,
                ),
            ],
        ),
        (
            "listed [::1]",
            "https://opencode.ai/oauth/loopback-ipv6/client.json",
            "http://[::1]/callback",
            &[
                (
                    "requested [::1] with port matches",
                    "http://[::1]:19876/callback",
                    true,
                ),
                (
                    "requested localhost must not match listed [::1]",
                    "http://localhost:19876/callback",
                    false,
                ),
            ],
        ),
    ];

    for (phase_label, phase_client_id, listed, rows) in &phases {
        fetcher.register_valid_doc(phase_client_id, OAUTH_CLIENT_NAME, &[*listed]);
        for (label, requested, should_match) in *rows {
            let params = AuthorizeParams::default()
                .client_id(*phase_client_id)
                .redirect_uri(*requested);
            let (status, headers, bytes) =
                send(&router, get_authorize(Some(&user), &params.to_query())).await;
            if *should_match {
                assert_status(status, StatusCode::OK, &bytes);
                assert!(
                    headers.get(header::LOCATION).is_none(),
                    "{phase_label}/{label}"
                );
                let html = String::from_utf8(bytes.to_vec()).expect("consent UTF-8");
                assert_eq!(
                    hidden_fields(&html).get("redirect_uri").map(String::as_str),
                    Some(*requested),
                    "{phase_label}/{label}"
                );
            } else {
                assert_html_error_with_text(
                    status,
                    &headers,
                    &bytes,
                    StatusCode::BAD_REQUEST,
                    INVALID_REQUEST_TEXT,
                    &format!("{phase_label}/{label}"),
                );
            }
            assert_code_count(&pool, 0, &format!("{phase_label}/{label}")).await;
        }
    }
}

// ─── O8: trusted redirect errors (GET 302 / POST 303) ──────────────────────

#[sqlx::test]
async fn authorize_trusted_redirect_errors_use_error_redirects_on_get_and_post(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let long_state = "s".repeat(513);
    let rows: Vec<(&str, AuthorizeParams, &str)> = vec![
        (
            "response_type=token",
            AuthorizeParams::default().response_type("token"),
            "unsupported_response_type",
        ),
        (
            "response_type missing",
            AuthorizeParams::default().without("response_type"),
            "unsupported_response_type",
        ),
        (
            "code_challenge_method=plain",
            AuthorizeParams::default().code_challenge_method("plain"),
            "invalid_request",
        ),
        (
            "code_challenge_method missing",
            AuthorizeParams::default().without("code_challenge_method"),
            "invalid_request",
        ),
        (
            "code_challenge missing",
            AuthorizeParams::default().without("code_challenge"),
            "invalid_request",
        ),
        (
            "code_challenge 42 chars (too short)",
            AuthorizeParams::default().code_challenge("a".repeat(42)),
            "invalid_request",
        ),
        (
            "code_challenge with illegal '+' char",
            AuthorizeParams::default().code_challenge(format!("+{}", "a".repeat(42))),
            "invalid_request",
        ),
        (
            "scope=bogus",
            AuthorizeParams::default().scope("bogus"),
            "invalid_scope",
        ),
        (
            "scope empty string (DG4 strict)",
            AuthorizeParams::default().scope(""),
            "invalid_scope",
        ),
        (
            "scope uppercase READ (DG4 strict)",
            AuthorizeParams::default().scope("READ"),
            "invalid_scope",
        ),
        (
            "resource mismatch (evil host)",
            AuthorizeParams::default().resource("https://evil.example/api/mcp"),
            "invalid_target",
        ),
        (
            "resource mismatch (trailing slash)",
            AuthorizeParams::default().resource("http://localhost/api/mcp/"),
            "invalid_target",
        ),
        (
            "state longer than 512 chars",
            AuthorizeParams::default().state(long_state.clone()),
            "invalid_request",
        ),
    ];

    for (label, params, expected_error) in &rows {
        let (status, headers, _bytes) =
            send(&router, get_authorize(Some(&user), &params.to_query())).await;
        assert_eq!(status, StatusCode::FOUND, "{label}: GET must 302");
        assert_no_store(&headers);
        let location = location_header(&headers);
        assert_redirect_error(
            &location,
            OAUTH_REDIRECT_URI,
            expected_error,
            params.state.as_deref(),
        );
        assert_code_count(&pool, 0, label).await;
    }

    // POST subset: same inner errors surface as 303 (decision is not reached).
    let post_labels: &[&str] = &[
        "response_type=token",
        "code_challenge_method=plain",
        "scope=bogus",
        "resource mismatch (evil host)",
        "state longer than 512 chars",
    ];
    for (label, params, expected_error) in &rows {
        if !post_labels.contains(label) {
            continue;
        }
        let mut fields = params.to_pairs();
        fields.push(("decision".to_string(), "approve".to_string()));
        let (status, headers, _bytes) = approve(&router, &user, &borrowed(&fields)).await;
        assert_eq!(status, StatusCode::SEE_OTHER, "{label}: POST must 303");
        let location = location_header(&headers);
        assert_redirect_error(
            &location,
            OAUTH_REDIRECT_URI,
            expected_error,
            params.state.as_deref(),
        );
        assert_code_count(&pool, 0, label).await;
    }

    // Positive controls: state of exactly 512 chars and an exact resource
    // match both reach the consent page.
    let boundary = AuthorizeParams::default().state("s".repeat(512));
    let html = get_consent_html(&router, &user, &boundary.to_query(), "state exactly 512").await;
    assert_eq!(
        hidden_fields(&html).get("state"),
        Some(&"s".repeat(512)),
        "512-char state must be carried into the consent form"
    );
    assert_code_count(&pool, 0, "redirect-error table").await;
}

// ─── DG4 amended: space-delimited scope list (real OpenCode form) ──────────

#[sqlx::test]
async fn authorize_space_delimited_scope_list_matches_real_client_form(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    // scope=read+read_write: the real OpenCode form ('+' for the space in
    // the space-delimited list built from scopes_supported).
    let rw_query = AuthorizeParams::default()
        .scope("read read_write")
        .to_query()
        .replace("scope=read%20read_write", "scope=read+read_write");
    assert!(
        rw_query.contains("scope=read+read_write"),
        "query must use the '+' form: {rw_query}"
    );
    let (status, headers, bytes) = send(&router, get_authorize(Some(&user), &rw_query)).await;
    assert_status(status, StatusCode::OK, &bytes);
    assert_consent_security_headers(&headers, "consent page (scope=read+read_write)");
    let html = String::from_utf8(bytes.to_vec()).expect("consent page is UTF-8");
    assert!(
        html.contains("read and write access"),
        "combined list containing read_write must say read-and-write: {html}"
    );
    assert_eq!(
        hidden_fields(&html).get("scope").map(String::as_str),
        Some("read read_write"),
        "hidden scope must round-trip the original value: {html}"
    );

    // POST approve with that original value: 303 with a code, row read_write.
    let fields = hidden_pairs(&html, "approve");
    let (status, headers, bytes) = approve(&router, &user, &borrowed(&fields)).await;
    assert_status(status, StatusCode::SEE_OTHER, &bytes);
    assert_no_store(&headers);
    let location = location_header(&headers);
    let (base, pairs) = parse_query_pairs(&location);
    assert_eq!(base, OAUTH_REDIRECT_URI, "location: {location}");
    let code = pairs.get("code").expect("code in approve location").clone();
    assert_oauth_code_shape(&code, "scope=read+read_write approve");
    let mut expected_pairs = BTreeMap::new();
    expected_pairs.insert("code".to_string(), code.clone());
    expected_pairs.insert("state".to_string(), OAUTH_STATE.to_string());
    expected_pairs.insert("iss".to_string(), OAUTH_BASE.to_string());
    assert_eq!(pairs, expected_pairs, "location: {location}");
    let rows = oauth_code_rows(&pool).await;
    let rw_row = rows
        .iter()
        .find(|row| row.code_hash == sha256_hex(&code))
        .expect("read+read_write code row");
    assert_eq!(rw_row.scope, "read_write", "code row scope");
    assert_code_count(&pool, 1, "after scope=read+read_write approve").await;

    // scope=read+read: only read tokens, so read-only consent and row.
    let read_query = AuthorizeParams::default()
        .scope("read read")
        .to_query()
        .replace("scope=read%20read", "scope=read+read");
    assert!(
        read_query.contains("scope=read+read"),
        "query must use the '+' form: {read_query}"
    );
    let (status, _headers, bytes) = send(&router, get_authorize(Some(&user), &read_query)).await;
    assert_status(status, StatusCode::OK, &bytes);
    let html = String::from_utf8(bytes.to_vec()).expect("consent page is UTF-8");
    assert!(
        html.contains("read-only access"),
        "read-only list must say read-only: {html}"
    );
    assert!(
        !html.contains("read and write access"),
        "read-only list must not claim write access: {html}"
    );
    assert_eq!(
        hidden_fields(&html).get("scope").map(String::as_str),
        Some("read read"),
        "hidden scope must round-trip the original value: {html}"
    );
    let read_fields = hidden_pairs(&html, "approve");
    let (status, headers, bytes) = approve(&router, &user, &borrowed(&read_fields)).await;
    assert_status(status, StatusCode::SEE_OTHER, &bytes);
    let location = location_header(&headers);
    let (base, pairs) = parse_query_pairs(&location);
    assert_eq!(base, OAUTH_REDIRECT_URI, "location: {location}");
    let read_code = pairs.get("code").expect("code in approve location").clone();
    assert_oauth_code_shape(&read_code, "scope=read+read approve");
    assert_eq!(pairs.get("state").map(String::as_str), Some(OAUTH_STATE));
    assert_eq!(pairs.get("iss").map(String::as_str), Some(OAUTH_BASE));
    let rows = oauth_code_rows(&pool).await;
    let read_row = rows
        .iter()
        .find(|row| row.code_hash == sha256_hex(&read_code))
        .expect("read+read code row");
    assert_eq!(read_row.scope, "read", "code row scope");
    assert_code_count(&pool, 2, "after scope=read+read approve").await;

    // scope=read+bogus: unknown token still redirects invalid_scope,
    // with state and iss present (assert_redirect_error pins both exactly).
    let bogus_query = AuthorizeParams::default()
        .scope("read bogus")
        .to_query()
        .replace("scope=read%20bogus", "scope=read+bogus");
    assert!(
        bogus_query.contains("scope=read+bogus"),
        "query must use the '+' form: {bogus_query}"
    );
    let (status, headers, _bytes) = send(&router, get_authorize(Some(&user), &bogus_query)).await;
    assert_eq!(status, StatusCode::FOUND, "GET scope=read+bogus must 302");
    assert_no_store(&headers);
    let location = location_header(&headers);
    assert_redirect_error(
        &location,
        OAUTH_REDIRECT_URI,
        "invalid_scope",
        Some(OAUTH_STATE),
    );
    assert_code_count(&pool, 2, "scope=read+bogus must mint no code").await;
}

// ─── O9: deny ──────────────────────────────────────────────────────────────

#[sqlx::test]
async fn deny_redirects_303_access_denied_without_creating_code(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let query = AuthorizeParams::default().to_query();
    let location = consent_then_deny(&router, &user, &query).await;
    assert_redirect_error(
        &location,
        OAUTH_REDIRECT_URI,
        "access_denied",
        Some(OAUTH_STATE),
    );
    assert_eq!(
        location,
        "http://127.0.0.1:19876/callback?error=access_denied&state=state-123&iss=http%3A%2F%2Flocalhost"
    );
    assert_code_count(&pool, 0, "deny").await;
    assert_eq!(
        api_key_items(&router, &user).await,
        Vec::<Value>::new(),
        "deny must mint no API key"
    );
}

// ─── O11 (code-row half) + scope mapping: approve ──────────────────────────

#[sqlx::test]
async fn approve_issues_hashed_code_with_ttl_and_scope(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let identity_id = identity_id_for_username(&pool, "tester").await;

    // Default scope: full roundtrip with exact Location pin.
    let params = AuthorizeParams::default();
    let html = get_consent_html(&router, &user, &params.to_query(), "approve default").await;
    let fields = hidden_pairs(&html, "approve");
    let (status, headers, bytes) = approve(&router, &user, &borrowed(&fields)).await;
    assert_status(status, StatusCode::SEE_OTHER, &bytes);
    assert_no_store(&headers);
    let location = location_header(&headers);
    let (base, pairs) = parse_query_pairs(&location);
    assert_eq!(base, OAUTH_REDIRECT_URI, "location: {location}");
    let code = pairs.get("code").expect("code in approve location").clone();
    assert_oauth_code_shape(&code, "approve default");
    let mut expected_pairs = BTreeMap::new();
    expected_pairs.insert("code".to_string(), code.clone());
    expected_pairs.insert("state".to_string(), OAUTH_STATE.to_string());
    expected_pairs.insert("iss".to_string(), OAUTH_BASE.to_string());
    assert_eq!(pairs, expected_pairs, "location: {location}");
    assert_eq!(
        location,
        format!(
            "http://127.0.0.1:19876/callback?code={code}&state=state-123&iss=http%3A%2F%2Flocalhost"
        )
    );

    assert_code_count(&pool, 1, "after default approve").await;
    let rows = oauth_code_rows(&pool).await;
    assert_eq!(rows.len(), 1);
    let row = &rows[0];
    // Hash computed independently in the test crate (sha2), never via prod code.
    assert_eq!(
        row.code_hash,
        sha256_hex(&code),
        "stored hash must equal sha256(raw code)"
    );
    assert_eq!(row.code_hash.len(), 64);
    assert_ne!(
        row.code_hash, code,
        "raw code must never be stored as the hash"
    );
    for (field_name, stored) in [
        ("client_id", row.client_id.as_str()),
        ("client_name", row.client_name.as_str()),
        ("redirect_uri", row.redirect_uri.as_str()),
        ("code_challenge", row.code_challenge.as_str()),
        ("scope", row.scope.as_str()),
    ] {
        assert_ne!(stored, code, "raw code leaked into row field {field_name}");
    }
    assert_eq!(row.identity_id, identity_id);
    assert_eq!(row.client_id, OAUTH_CLIENT_ID);
    assert_eq!(row.client_name, "OpenCode");
    assert_eq!(row.redirect_uri, OAUTH_REDIRECT_URI);
    assert_eq!(row.code_challenge, OAUTH_CHALLENGE);
    assert_eq!(
        row.scope, "read_write",
        "absent scope defaults to read_write"
    );
    assert_eq!(row.resource.as_deref(), Some(OAUTH_RESOURCE));
    assert_eq!(row.consumed_at, None);
    assert_eq!(row.api_key_id, None);
    assert_eq!(
        (row.expires_at - row.created_at).num_seconds(),
        120,
        "authorization code TTL must be exactly 120s"
    );

    // scope=read: the stored row carries scope "read".
    let read_params = AuthorizeParams::default().scope("read");
    let code_read = approve_flow(&router, &user, &read_params).await;
    assert_oauth_code_shape(&code_read, "approve scope=read");
    assert_ne!(code_read, code);
    assert_code_count(&pool, 2, "after scope=read approve").await;
    let rows = oauth_code_rows(&pool).await;
    assert_eq!(rows.len(), 2);
    let read_row = rows
        .iter()
        .find(|row| row.code_hash == sha256_hex(&code_read))
        .expect("read-scope code row");
    assert_eq!(read_row.scope, "read");
    assert_eq!(read_row.client_id, OAUTH_CLIENT_ID);
    assert_eq!(read_row.consumed_at, None);
}

// ─── O10: approve preserves pre-existing redirect query ────────────────────

#[sqlx::test]
async fn approve_redirect_preserves_existing_redirect_query(pool: PgPool) {
    let https_redirect = "https://opencode.ai/oauth/redirect?next=home";
    let fetcher = Arc::new(FakeClientMetadataFetcher::new().with_valid_doc(
        OAUTH_CLIENT_ID,
        OAUTH_CLIENT_NAME,
        &[https_redirect],
    ));
    let router = app_with_oauth(pool.clone(), fetcher).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let params = AuthorizeParams::default().redirect_uri(https_redirect);
    let html = get_consent_html(&router, &user, &params.to_query(), "https redirect consent").await;
    let fields = hidden_pairs(&html, "approve");
    let (status, headers, bytes) = approve(&router, &user, &borrowed(&fields)).await;
    assert_status(status, StatusCode::SEE_OTHER, &bytes);
    let location = location_header(&headers);
    let (base, pairs) = parse_query_pairs(&location);
    assert_eq!(
        base, "https://opencode.ai/oauth/redirect",
        "location: {location}"
    );
    let code = pairs.get("code").expect("code in location").clone();
    assert_oauth_code_shape(&code, "https approve");
    let mut expected = BTreeMap::new();
    expected.insert("next".to_string(), "home".to_string());
    expected.insert("state".to_string(), OAUTH_STATE.to_string());
    expected.insert("iss".to_string(), OAUTH_BASE.to_string());
    let mut without_code = pairs.clone();
    without_code.remove("code");
    assert_eq!(without_code, expected, "location: {location}");
    assert_code_count(&pool, 1, "https approve").await;
    let rows = oauth_code_rows(&pool).await;
    assert_eq!(rows[0].redirect_uri, https_redirect);
    assert_eq!(rows[0].code_hash, sha256_hex(&code));
}

// ─── DG8: admin session ────────────────────────────────────────────────────

#[sqlx::test]
async fn admin_session_is_forbidden_on_authorize_get_and_post(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (admin, user) = bootstrap_and_user(&router).await;
    let query = AuthorizeParams::default().to_query();

    // GET with an admin cookie: 403 HTML, no consent page, no Location,
    // and (session before validation) no CIMD fetch.
    let before = fetcher.calls().len();
    let (status, headers, bytes) = send(&router, get_authorize(Some(&admin), &query)).await;
    assert_html_error_with_text(
        status,
        &headers,
        &bytes,
        StatusCode::FORBIDDEN,
        INVALID_REQUEST_TEXT,
        "admin GET authorize",
    );
    assert_eq!(
        fetcher.calls().len() - before,
        0,
        "admin GET must not trigger any fetch"
    );
    assert!(
        !String::from_utf8_lossy(&bytes).contains("Authorize"),
        "admin must never see the consent page"
    );

    // POST with an admin cookie (valid form + browser CSRF headers): 403.
    let html = get_consent_html(&router, &user, &query, "user consent for admin POST").await;
    let fields = hidden_pairs(&html, "approve");
    let before = fetcher.calls().len();
    let (status, headers, bytes) = send(
        &router,
        post_authorize_form(
            Some(&admin),
            &borrowed(&fields),
            &[("Origin", OAUTH_BASE), ("Sec-Fetch-Site", "same-origin")],
        ),
    )
    .await;
    assert_html_error_with_text(
        status,
        &headers,
        &bytes,
        StatusCode::FORBIDDEN,
        INVALID_REQUEST_TEXT,
        "admin POST authorize",
    );
    assert_eq!(
        fetcher.calls().len(),
        before,
        "POST session resolution runs before any CIMD fetch"
    );
    assert_code_count(&pool, 0, "admin authorize attempts").await;
}

// ─── POST without a session ────────────────────────────────────────────────

#[sqlx::test]
async fn post_authorize_without_session_is_401(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let query = AuthorizeParams::default().to_query();
    let html = get_consent_html(&router, &user, &query, "consent for POST 401").await;
    let fields = hidden_pairs(&html, "approve");
    let browser_headers: &[(&str, &str)] =
        &[("Origin", OAUTH_BASE), ("Sec-Fetch-Site", "same-origin")];

    for (label, cookie) in [
        ("no cookie", None),
        ("garbage cookie", Some("calco_session=garbage")),
    ] {
        let before = fetcher.calls().len();
        let (status, headers, bytes) = send(
            &router,
            post_authorize_form(cookie, &borrowed(&fields), browser_headers),
        )
        .await;
        assert_html_error_with_text(
            status,
            &headers,
            &bytes,
            StatusCode::UNAUTHORIZED,
            INVALID_REQUEST_TEXT,
            label,
        );
        // POST resolves the session before CSRF/validation (as GET now
        // does), so a session-less POST never reaches the CIMD fetcher.
        assert_eq!(
            fetcher.calls().len(),
            before,
            "{label}: fetcher must not be called"
        );
        assert_code_count(&pool, 0, label).await;
    }

    // Positive control: the same submission with the user cookie mints a code.
    let before = fetcher.calls().len();
    let (status, headers, bytes) = approve(&router, &user, &borrowed(&fields)).await;
    assert_status(status, StatusCode::SEE_OTHER, &bytes);
    let (_base, pairs) = parse_query_pairs(&location_header(&headers));
    assert_oauth_code_shape(
        pairs.get("code").expect("code").as_str(),
        "POST 401 control",
    );
    assert_eq!(
        fetcher.calls().len() - before,
        0,
        "valid POST hits the validated-doc cache from the consent GET (no refetch)"
    );
    assert_code_count(&pool, 1, "POST 401 positive control").await;
}

// ─── O20: CSRF table ───────────────────────────────────────────────────────

#[sqlx::test]
async fn post_authorize_csrf_table_rejects_cross_site_and_accepts_browser_shapes(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let query = AuthorizeParams::default().to_query();
    let html = get_consent_html(&router, &user, &query, "consent for CSRF table").await;
    let fields = hidden_pairs(&html, "approve");

    let rejected: Vec<(&str, Vec<(&str, &str)>)> = vec![
        ("foreign Origin", vec![("Origin", "https://evil.example")]),
        ("Origin null", vec![("Origin", "null")]),
        (
            "Origin suffix host",
            vec![("Origin", "http://localhost.evil.example")],
        ),
        (
            "Origin with wrong port",
            vec![("Origin", "http://localhost:9999")],
        ),
        (
            "duplicate Origin headers (both correct)",
            vec![("Origin", OAUTH_BASE), ("Origin", OAUTH_BASE)],
        ),
        (
            "Sec-Fetch-Site cross-site with correct Origin",
            vec![("Origin", OAUTH_BASE), ("Sec-Fetch-Site", "cross-site")],
        ),
        (
            "Sec-Fetch-Site same-site without Origin",
            vec![("Sec-Fetch-Site", "same-site")],
        ),
        (
            "Sec-Fetch-Site none without Origin",
            vec![("Sec-Fetch-Site", "none")],
        ),
        (
            "duplicate Sec-Fetch-Site headers",
            vec![
                ("Origin", OAUTH_BASE),
                ("Sec-Fetch-Site", "same-origin"),
                ("Sec-Fetch-Site", "same-origin"),
            ],
        ),
    ];

    for (label, extra) in &rejected {
        let before = fetcher.calls().len();
        let (status, headers, bytes) = send(
            &router,
            post_authorize_form(Some(&user), &borrowed(&fields), extra),
        )
        .await;
        assert_html_error_with_text(
            status,
            &headers,
            &bytes,
            StatusCode::FORBIDDEN,
            INVALID_REQUEST_TEXT,
            label,
        );
        assert_eq!(
            fetcher.calls().len(),
            before,
            "{label}: CSRF runs before CIMD validation"
        );
        assert_code_count(&pool, 0, label).await;
    }

    // Accepted browser shapes (each mints exactly one code).
    let accepted: Vec<(&str, Vec<(&str, &str)>)> = vec![
        ("correct Origin only", vec![("Origin", OAUTH_BASE)]),
        (
            "Sec-Fetch-Site same-origin only",
            vec![("Sec-Fetch-Site", "same-origin")],
        ),
        ("neither header", vec![]),
        (
            "correct Origin and Sec-Fetch-Site same-origin",
            vec![("Origin", OAUTH_BASE), ("Sec-Fetch-Site", "same-origin")],
        ),
    ];
    for (index, (label, extra)) in accepted.iter().enumerate() {
        let (status, headers, bytes) = send(
            &router,
            post_authorize_form(Some(&user), &borrowed(&fields), extra),
        )
        .await;
        assert_status(status, StatusCode::SEE_OTHER, &bytes);
        let location = location_header(&headers);
        let (base, pairs) = parse_query_pairs(&location);
        assert_eq!(base, OAUTH_REDIRECT_URI, "{label}: {location}");
        let code = pairs.get("code").expect("code").clone();
        assert_oauth_code_shape(&code, label);
        let mut expected = BTreeMap::new();
        expected.insert("code".to_string(), code);
        expected.insert("state".to_string(), OAUTH_STATE.to_string());
        expected.insert("iss".to_string(), OAUTH_BASE.to_string());
        assert_eq!(pairs, expected, "{label}: {location}");
        assert_code_count(&pool, index as i64 + 1, label).await;
    }
}

// ─── O21: POST revalidation of tampered hidden fields ──────────────────────

#[sqlx::test]
async fn post_authorize_revalidates_tampered_hidden_fields(pool: PgPool) {
    let other_client = "https://opencode.ai/oauth/other/client.json";
    let unregistered_client = "https://opencode.ai/oauth/unregistered/client.json";
    // A second registered document: tampering client_id to it while keeping
    // the first client's redirect_uri must still fail the redirect check.
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode().with_valid_doc(
        other_client,
        "OtherApp",
        &["http://127.0.0.1/other-callback"],
    ));
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let query = AuthorizeParams::default().to_query();
    let html = get_consent_html(&router, &user, &query, "consent for tamper table").await;
    let base_fields = hidden_pairs(&html, "approve");

    fn tamper(
        fields: &[(String, String)],
        key: &str,
        value: Option<&str>,
    ) -> Vec<(String, String)> {
        let mut out: Vec<(String, String)> =
            fields.iter().filter(|(k, _)| k != key).cloned().collect();
        if let Some(value) = value {
            out.push((key.to_string(), value.to_string()));
        }
        out
    }

    // Outer-error tampers: HTML error, never a redirect anywhere. The
    // default client document is already cached by the consent GET above,
    // so same-client tampers are cache hits (delta 0); a first-seen
    // client_id fetches once (delta 1); an allowlist rejection fetches 0.
    let outer_rows = vec![
        (
            "redirect_uri swapped to evil.example",
            tamper(
                &base_fields,
                "redirect_uri",
                Some("https://evil.example/cb"),
            ),
            StatusCode::BAD_REQUEST,
            INVALID_REQUEST_TEXT,
            0,
        ),
        (
            "redirect_uri swapped to wrong loopback path",
            tamper(
                &base_fields,
                "redirect_uri",
                Some("http://127.0.0.1:19876/other"),
            ),
            StatusCode::BAD_REQUEST,
            INVALID_REQUEST_TEXT,
            0,
        ),
        (
            "client_id swapped to suffix-evil host",
            tamper(
                &base_fields,
                "client_id",
                Some("https://opencode.ai.evil.com/oauth/client.json"),
            ),
            StatusCode::BAD_REQUEST,
            INVALID_REQUEST_TEXT,
            0,
        ),
        (
            "client_id swapped to another registered doc that does not list this redirect",
            tamper(&base_fields, "client_id", Some(other_client)),
            StatusCode::BAD_REQUEST,
            INVALID_REQUEST_TEXT,
            1,
        ),
        (
            "client_id swapped to allowlisted but unregistered doc",
            tamper(&base_fields, "client_id", Some(unregistered_client)),
            StatusCode::BAD_GATEWAY,
            VERIFY_APPLICATION_TEXT,
            1,
        ),
    ];
    for (label, fields, expected_status, text, expected_delta) in &outer_rows {
        let before = fetcher.calls().len();
        let (status, headers, bytes) = approve(&router, &user, &borrowed(fields)).await;
        assert_html_error_with_text(status, &headers, &bytes, *expected_status, text, label);
        assert_eq!(
            fetcher.calls().len() - before,
            *expected_delta,
            "{label}: fetch delta"
        );
        assert_code_count(&pool, 0, label).await;
    }
    assert!(
        fetcher.calls().contains(&unregistered_client.to_string()),
        "unregistered client fetch must be logged: {:?}",
        fetcher.calls()
    );

    // Inner-error tampers: 303 to the *original* trusted redirect_uri with
    // the error, never to a tampered target, and no code row.
    // Note on code_challenge: swapping in a different *valid-format*
    // challenge is indistinguishable from a legitimate submission (hidden
    // fields are unsigned by design) and would mint a code bound to the
    // swapped challenge at the original redirect_uri — a client holding the
    // original verifier simply fails at exchange. The enforceable tamper is
    // an invalid-format challenge, pinned here.
    let inner_rows = vec![
        (
            "code_challenge_method dropped",
            tamper(&base_fields, "code_challenge_method", None),
            "invalid_request",
        ),
        (
            "code_challenge_method downgraded to plain",
            tamper(&base_fields, "code_challenge_method", Some("plain")),
            "invalid_request",
        ),
        (
            "code_challenge replaced with invalid-format value",
            tamper(&base_fields, "code_challenge", Some("tampered")),
            "invalid_request",
        ),
        (
            "scope tampered to bogus",
            tamper(&base_fields, "scope", Some("bogus")),
            "invalid_scope",
        ),
        (
            "resource tampered to evil",
            tamper(
                &base_fields,
                "resource",
                Some("https://evil.example/api/mcp"),
            ),
            "invalid_target",
        ),
    ];
    for (label, fields, expected_error) in &inner_rows {
        let (status, headers, bytes) = approve(&router, &user, &borrowed(fields)).await;
        assert_status(status, StatusCode::SEE_OTHER, &bytes);
        let location = location_header(&headers);
        assert_redirect_error(
            &location,
            OAUTH_REDIRECT_URI,
            expected_error,
            Some(OAUTH_STATE),
        );
        assert_code_count(&pool, 0, label).await;
    }

    // Positive control: the untampered submission still approves.
    let (status, headers, bytes) = approve(&router, &user, &borrowed(&base_fields)).await;
    assert_status(status, StatusCode::SEE_OTHER, &bytes);
    let (_base, pairs) = parse_query_pairs(&location_header(&headers));
    assert_oauth_code_shape(pairs.get("code").expect("code").as_str(), "tamper control");
    assert_code_count(&pool, 1, "tamper positive control").await;
}

// ─── O24 (authorize half): decision + content-type edges ───────────────────

#[sqlx::test]
async fn post_authorize_decision_and_content_type_edges(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let query = AuthorizeParams::default().to_query();
    let html = get_consent_html(&router, &user, &query, "consent for decision edges").await;
    let base_fields = hidden_pairs(&html, "approve");

    // Decision tampers (validation passes, decision check rejects).
    let decision_rows: Vec<(&str, Vec<(String, String)>)> = vec![
        (
            "decision missing",
            base_fields
                .iter()
                .filter(|(k, _)| k != "decision")
                .cloned()
                .collect(),
        ),
        (
            "decision=maybe",
            base_fields
                .iter()
                .map(|(k, v)| {
                    if k == "decision" {
                        (k.clone(), "maybe".to_string())
                    } else {
                        (k.clone(), v.clone())
                    }
                })
                .collect(),
        ),
        (
            "decision empty",
            base_fields
                .iter()
                .map(|(k, v)| {
                    if k == "decision" {
                        (k.clone(), String::new())
                    } else {
                        (k.clone(), v.clone())
                    }
                })
                .collect(),
        ),
        (
            "decision=Approve (case-sensitive)",
            base_fields
                .iter()
                .map(|(k, v)| {
                    if k == "decision" {
                        (k.clone(), "Approve".to_string())
                    } else {
                        (k.clone(), v.clone())
                    }
                })
                .collect(),
        ),
    ];
    for (label, fields) in &decision_rows {
        let (status, headers, bytes) = approve(&router, &user, &borrowed(fields)).await;
        assert_html_error_with_text(
            status,
            &headers,
            &bytes,
            StatusCode::BAD_REQUEST,
            INVALID_REQUEST_TEXT,
            label,
        );
        assert_code_count(&pool, 0, label).await;
    }

    // Wrong / missing Content-Type: rejected before session and validation.
    let form_body = form_encode_pairs(&borrowed(&base_fields));
    let ct_rows: Vec<(&str, Option<&str>, String)> = vec![
        (
            "Content-Type application/json",
            Some("application/json"),
            "{\"decision\":\"approve\"}".to_string(),
        ),
        (
            "Content-Type text/plain with form body",
            Some("text/plain"),
            form_body.clone(),
        ),
        ("Content-Type missing", None, form_body),
    ];
    for (label, content_type, body) in &ct_rows {
        let before = fetcher.calls().len();
        let mut builder = Request::builder()
            .method(Method::POST)
            .uri("/api/oauth/authorize")
            .header(header::COOKIE, &user)
            .header("Origin", OAUTH_BASE);
        if let Some(content_type) = content_type {
            builder = builder.header(header::CONTENT_TYPE, *content_type);
        }
        let request = builder
            .body(Body::from(body.clone()))
            .expect("build raw POST");
        let (status, headers, bytes) = send(&router, request).await;
        assert_html_error_with_text(
            status,
            &headers,
            &bytes,
            StatusCode::BAD_REQUEST,
            INVALID_REQUEST_TEXT,
            label,
        );
        assert_eq!(fetcher.calls().len(), before, "{label}: no CIMD fetch");
        assert_code_count(&pool, 0, label).await;
    }

    // Positive control: correct form encoding approves.
    let (status, headers, bytes) = approve(&router, &user, &borrowed(&base_fields)).await;
    assert_status(status, StatusCode::SEE_OTHER, &bytes);
    let (_base, pairs) = parse_query_pairs(&location_header(&headers));
    assert_oauth_code_shape(
        pairs.get("code").expect("code").as_str(),
        "content-type control",
    );
    assert_code_count(&pool, 1, "content-type positive control").await;
}

// ─── O22: CIMD fetch/document failures ─────────────────────────────────────

#[sqlx::test]
async fn cimd_fetch_and_document_failures_render_html_errors_without_leaks(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let query = AuthorizeParams::default().to_query();

    async fn expect_get_error(
        router: &Router,
        fetcher: &FakeClientMetadataFetcher,
        pool: &PgPool,
        user: &str,
        query: &str,
        expected: (StatusCode, &str),
        label: &str,
    ) {
        let (expected_status, text) = expected;
        let before = fetcher.calls().len();
        let (status, headers, bytes) = send(router, get_authorize(Some(user), query)).await;
        assert_html_error_with_text(status, &headers, &bytes, expected_status, text, label);
        assert_eq!(
            fetcher.calls().len() - before,
            1,
            "{label}: exactly one fetch, no retries"
        );
        assert_code_count(pool, 0, label).await;
    }

    // Fetcher transport failures -> 502 (DG3), generic body, no marker leak,
    // exactly one fetch (no retries). Oversize/bad-content-type/non-200 are
    // *fetcher* failures in the landed trait (raw bytes), so they are
    // expressed as the real fetcher's error variants; the 16 KiB cap itself
    // is pinned by the lib tests in auth/infra/client_metadata.rs. (Plan O22
    // rows 3-5 expected padded *bytes* through the fake to be rejected at
    // the HTTP layer and oversize to be 400; under DG3/DG2 oversize surfaces
    // as a fetcher error, which the HTTP layer maps to 502 like any other
    // fetch failure.)
    fetcher.register_error(
        OAUTH_CLIENT_ID,
        ClientMetadataFetchError::Transport(FETCH_MARKER.to_string()),
    );
    expect_get_error(
        &router,
        &fetcher,
        &pool,
        &user,
        &query,
        (StatusCode::BAD_GATEWAY, VERIFY_APPLICATION_TEXT),
        "transport error",
    )
    .await;

    fetcher.register_error(OAUTH_CLIENT_ID, ClientMetadataFetchError::BodyTooLarge);
    expect_get_error(
        &router,
        &fetcher,
        &pool,
        &user,
        &query,
        (StatusCode::BAD_GATEWAY, VERIFY_APPLICATION_TEXT),
        "oversized document (fetcher BodyTooLarge)",
    )
    .await;

    fetcher.register_error(
        OAUTH_CLIENT_ID,
        ClientMetadataFetchError::InvalidContentType,
    );
    expect_get_error(
        &router,
        &fetcher,
        &pool,
        &user,
        &query,
        (StatusCode::BAD_GATEWAY, VERIFY_APPLICATION_TEXT),
        "non-JSON content type (fetcher InvalidContentType)",
    )
    .await;

    fetcher.register_error(
        OAUTH_CLIENT_ID,
        ClientMetadataFetchError::UnexpectedStatus(503),
    );
    expect_get_error(
        &router,
        &fetcher,
        &pool,
        &user,
        &query,
        (StatusCode::BAD_GATEWAY, VERIFY_APPLICATION_TEXT),
        "upstream non-200 (fetcher UnexpectedStatus)",
    )
    .await;

    // Document validation failures -> 400 (DG3).
    let doc_rows: Vec<(&str, Vec<u8>)> = vec![
        ("invalid JSON bytes", b"{not json".to_vec()),
        ("top-level JSON array", b"[]".to_vec()),
        (
            "wrong inner client_id",
            serde_json::to_vec(&json!({
                "client_id": "https://opencode.ai/other",
                "client_name": "OpenCode",
                "redirect_uris": [OAUTH_LISTED_LOOPBACK_127],
            }))
            .expect("serialize doc"),
        ),
        (
            "inner client_id missing",
            serde_json::to_vec(&json!({
                "client_name": "OpenCode",
                "redirect_uris": [OAUTH_LISTED_LOOPBACK_127],
            }))
            .expect("serialize doc"),
        ),
        (
            "redirect_uris empty",
            serde_json::to_vec(&json!({
                "client_id": OAUTH_CLIENT_ID,
                "client_name": "OpenCode",
                "redirect_uris": [],
            }))
            .expect("serialize doc"),
        ),
        (
            "redirect_uris with 11 entries",
            serde_json::to_vec(&json!({
                "client_id": OAUTH_CLIENT_ID,
                "client_name": "OpenCode",
                "redirect_uris": (0..11).map(|i| format!("http://127.0.0.1/cb{i}")).collect::<Vec<_>>(),
            }))
            .expect("serialize doc"),
        ),
        (
            "redirect_uris containing a number",
            serde_json::to_vec(&json!({
                "client_id": OAUTH_CLIENT_ID,
                "client_name": "OpenCode",
                "redirect_uris": [42],
            }))
            .expect("serialize doc"),
        ),
        (
            "token_endpoint_auth_method not none",
            serde_json::to_vec(&json!({
                "client_id": OAUTH_CLIENT_ID,
                "client_name": "OpenCode",
                "redirect_uris": [OAUTH_LISTED_LOOPBACK_127],
                "token_endpoint_auth_method": "client_secret_basic",
            }))
            .expect("serialize doc"),
        ),
        (
            "grant_types without authorization_code",
            serde_json::to_vec(&json!({
                "client_id": OAUTH_CLIENT_ID,
                "client_name": "OpenCode",
                "redirect_uris": [OAUTH_LISTED_LOOPBACK_127],
                "grant_types": ["client_credentials"],
            }))
            .expect("serialize doc"),
        ),
        (
            "response_types without code",
            serde_json::to_vec(&json!({
                "client_id": OAUTH_CLIENT_ID,
                "client_name": "OpenCode",
                "redirect_uris": [OAUTH_LISTED_LOOPBACK_127],
                "response_types": ["token"],
            }))
            .expect("serialize doc"),
        ),
    ];
    for (label, body) in &doc_rows {
        fetcher.register_document_bytes(OAUTH_CLIENT_ID, body.clone());
        expect_get_error(
            &router,
            &fetcher,
            &pool,
            &user,
            &query,
            (StatusCode::BAD_REQUEST, INVALID_REQUEST_TEXT),
            label,
        )
        .await;
    }

    // Unusable client_name values fall back to the client_id host (200, not
    // an error). Pin: a *numeric* client_name also falls back in the landed
    // parser (any non-string value takes the fallback branch, contrary to
    // plan A1.5-M11 which expected Err) — harmless, since the host name is
    // always safe to display and to mint from. Each row uses a distinct
    // client_id so the validated-doc cache cannot mask a later row's parse.
    let fallback_control_id = "https://opencode.ai/oauth/fallback-control/client.json";
    let fallback_numeric_id = "https://opencode.ai/oauth/fallback-numeric/client.json";
    let fallback_missing_id = "https://opencode.ai/oauth/fallback-missing/client.json";
    let fallback_rows: Vec<(&str, &str, Value)> = vec![
        (
            "client_name with control char",
            fallback_control_id,
            json!({
                "client_id": fallback_control_id,
                "client_name": "Bad\u{1}Name",
                "redirect_uris": [OAUTH_LISTED_LOOPBACK_127, OAUTH_LISTED_LOOPBACK_LOCALHOST],
            }),
        ),
        (
            "client_name numeric (fallback pin)",
            fallback_numeric_id,
            json!({
                "client_id": fallback_numeric_id,
                "client_name": 123,
                "redirect_uris": [OAUTH_LISTED_LOOPBACK_127, OAUTH_LISTED_LOOPBACK_LOCALHOST],
            }),
        ),
        (
            "client_name missing",
            fallback_missing_id,
            json!({
                "client_id": fallback_missing_id,
                "redirect_uris": [OAUTH_LISTED_LOOPBACK_127, OAUTH_LISTED_LOOPBACK_LOCALHOST],
            }),
        ),
    ];
    for (label, fallback_client_id, doc) in &fallback_rows {
        fetcher.register_document_value(fallback_client_id, doc.clone());
        let fallback_params = AuthorizeParams::default().client_id(*fallback_client_id);
        let html = get_consent_html(&router, &user, &fallback_params.to_query(), label).await;
        assert!(
            html.contains("<h1>Authorize opencode.ai</h1>"),
            "{label}: expected host fallback as client name: {html}"
        );
        assert!(
            !html.contains("Bad"),
            "{label}: control-char name leaked: {html}"
        );
        assert_code_count(&pool, 0, label).await;
    }
}

// ─── O23: two clients never cross-wire ─────────────────────────────────────

#[sqlx::test]
async fn two_client_ids_never_crosswire_documents_or_redirects(pool: PgPool) {
    let client_a = "https://opencode.ai/oauth/a/client.json";
    let client_b = "https://opencode.ai/oauth/b/client.json";
    let fetcher = Arc::new(
        FakeClientMetadataFetcher::new()
            .with_valid_doc(client_a, "Client A", &["http://127.0.0.1/a"])
            .with_valid_doc(client_b, "Client B", &["http://127.0.0.1/b"]),
    );
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let params_a = AuthorizeParams::default()
        .client_id(client_a)
        .redirect_uri("http://127.0.0.1:1111/a");
    let params_b = AuthorizeParams::default()
        .client_id(client_b)
        .redirect_uri("http://127.0.0.1:2222/b");

    // A with its own redirect: consent for A. The heading is the shared
    // client_id host for both clients; the quoted name distinguishes them.
    let html = get_consent_html(&router, &user, &params_a.to_query(), "client A consent").await;
    assert!(
        html.contains("<h1>Authorize opencode.ai</h1>"),
        "A consent heading must be the client_id host: {html}"
    );
    assert!(
        html.contains("<strong>\"Client A\"</strong>"),
        "A consent must name A quoted: {html}"
    );
    assert!(
        html.contains("<code>https://opencode.ai/oauth/a/client.json</code>"),
        "A consent full client_id in <code>: {html}"
    );
    assert!(
        !html.contains("Client B"),
        "A consent must not name B: {html}"
    );

    // B with A's redirect: B's document does not list it -> HTML 400.
    let cross_ba = AuthorizeParams::default()
        .client_id(client_b)
        .redirect_uri("http://127.0.0.1:1111/a");
    let (status, headers, bytes) =
        send(&router, get_authorize(Some(&user), &cross_ba.to_query())).await;
    assert_html_error_with_text(
        status,
        &headers,
        &bytes,
        StatusCode::BAD_REQUEST,
        INVALID_REQUEST_TEXT,
        "client B with client A's redirect",
    );

    // B with its own redirect: consent for B.
    let html = get_consent_html(&router, &user, &params_b.to_query(), "client B consent").await;
    assert!(
        html.contains("<h1>Authorize opencode.ai</h1>"),
        "B consent heading must be the client_id host: {html}"
    );
    assert!(
        html.contains("<strong>\"Client B\"</strong>"),
        "B consent must name B quoted: {html}"
    );
    assert!(
        html.contains("<code>https://opencode.ai/oauth/b/client.json</code>"),
        "B consent full client_id in <code>: {html}"
    );
    assert!(
        !html.contains("Client A"),
        "B consent must not name A: {html}"
    );

    // A with B's redirect: HTML 400.
    let cross_ab = AuthorizeParams::default()
        .client_id(client_a)
        .redirect_uri("http://127.0.0.1:2222/b");
    let (status, headers, bytes) =
        send(&router, get_authorize(Some(&user), &cross_ab.to_query())).await;
    assert_html_error_with_text(
        status,
        &headers,
        &bytes,
        StatusCode::BAD_REQUEST,
        INVALID_REQUEST_TEXT,
        "client A with client B's redirect",
    );

    // Approving B mints a code bound to B's document only.
    let code_b = approve_flow(&router, &user, &params_b).await;
    assert_oauth_code_shape(&code_b, "client B approve");
    assert_code_count(&pool, 1, "client B approve").await;
    let rows = oauth_code_rows(&pool).await;
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].code_hash, sha256_hex(&code_b));
    assert_eq!(rows[0].client_id, client_b);
    assert_eq!(rows[0].client_name, "Client B");
    assert_eq!(rows[0].redirect_uri, "http://127.0.0.1:2222/b");

    // Exact fetch sequence with the validated-doc cache (keyed by
    // client_id): A consent fetches A, B cross fetches B; B consent, A
    // cross, and B approve GET+POST are cache hits (no cross-talk, no
    // refetch within TTL).
    assert_eq!(
        fetcher.calls(),
        vec![client_a.to_string(), client_b.to_string()],
        "fetcher call sequence must stay per-client_id (cache hits do not refetch)"
    );
}

// ─── Duplicate / malformed query & form params ─────────────────────────────

#[sqlx::test]
async fn authorize_duplicate_and_malformed_params_are_html_400(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let router = app_with_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let valid_query = AuthorizeParams::default().to_query();
    let encoded_redirect = percent_encode_component(OAUTH_REDIRECT_URI);
    let encoded_client = percent_encode_component(OAUTH_CLIENT_ID);
    let no_state_query = AuthorizeParams::default().without("state").to_query();

    let get_rows: Vec<(&str, String)> = vec![
        (
            "duplicate redirect_uri",
            format!("{valid_query}&redirect_uri={encoded_redirect}"),
        ),
        (
            "duplicate client_id",
            format!("{valid_query}&client_id={encoded_client}"),
        ),
        ("duplicate state", format!("{valid_query}&state=second")),
        (
            "malformed percent-encoding (%zz) in state",
            format!("{no_state_query}&state=%zz"),
        ),
        (
            "truncated percent-encoding (%2) in state",
            format!("{no_state_query}&state=%2"),
        ),
        (
            "invalid UTF-8 from percent-decoding (%FF%FE) in state",
            format!("{no_state_query}&state=%FF%FE"),
        ),
    ];
    for (label, query) in &get_rows {
        let before = fetcher.calls().len();
        let (status, headers, bytes) = send(&router, get_authorize(Some(&user), query)).await;
        assert_html_error_with_text(
            status,
            &headers,
            &bytes,
            StatusCode::BAD_REQUEST,
            INVALID_REQUEST_TEXT,
            label,
        );
        assert_eq!(
            fetcher.calls().len(),
            before,
            "{label}: parse fails before any fetch"
        );
        assert_code_count(&pool, 0, label).await;
    }

    // Duplicate field in the POST body is rejected the same way.
    let html = get_consent_html(
        &router,
        &user,
        &AuthorizeParams::default().to_query(),
        "consent for POST duplicate",
    )
    .await;
    let mut fields = hidden_pairs(&html, "approve");
    fields.push(("redirect_uri".to_string(), OAUTH_REDIRECT_URI.to_string()));
    let before = fetcher.calls().len();
    let (status, headers, bytes) = approve(&router, &user, &borrowed(&fields)).await;
    assert_html_error_with_text(
        status,
        &headers,
        &bytes,
        StatusCode::BAD_REQUEST,
        INVALID_REQUEST_TEXT,
        "duplicate redirect_uri in POST body",
    );
    assert_eq!(
        fetcher.calls().len(),
        before,
        "POST duplicate: parse fails before fetch"
    );
    assert_code_count(&pool, 0, "duplicate redirect_uri in POST body").await;
}
