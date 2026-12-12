//! Temporary smoke suite proving the shared OAuth helpers in
//! `tests/common/oauth.rs` end to end. The real suites (`oauth_lifecycle`)
//! replace this file's coverage later; this file only proves the harness.

use std::collections::BTreeMap;
use std::sync::Arc;

use axum::http::{Method, StatusCode, header};
use serde_json::{Value, json};
use sqlx::PgPool;

use crate::common::mcp::*;
use crate::common::oauth::*;
use crate::common::*;

#[test]
fn oauth_pkce_rfc7636_appendix_b_vector() {
    // RFC 7636 Appendix B, computed independently in common::oauth with
    // sha2/base64 (not via any production PKCE helper).
    assert_eq!(
        pkce_challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
        "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
    );
    assert_eq!(pkce_challenge(OAUTH_VERIFIER), OAUTH_CHALLENGE);
    // Second known vector: "a" x 43 (verified by computation).
    assert_eq!(
        pkce_challenge(&"a".repeat(43)),
        "ZtNPunH49FD35FWYhT5Tv8I7vRKQJ8uxMaL0_9eHjNA"
    );
    assert_eq!(OAUTH_WRONG_VERIFIER.len(), 43);
    assert_ne!(pkce_challenge(OAUTH_WRONG_VERIFIER), OAUTH_CHALLENGE);
}

#[sqlx::test]
async fn oauth_smoke_full_happy_path(pool: PgPool) {
    let fetcher = Arc::new(FakeClientMetadataFetcher::valid_opencode());
    let (router, _fetcher_handle) = app_with_fake_oauth(pool.clone(), fetcher.clone()).await;
    let (_admin, user) = bootstrap_and_user(&router).await;

    let params = AuthorizeParams::default();
    assert_eq!(params.response_type.as_deref(), Some("code"));
    assert_eq!(params.client_id.as_deref(), Some(OAUTH_CLIENT_ID));
    assert_eq!(params.redirect_uri.as_deref(), Some(OAUTH_REDIRECT_URI));
    assert_eq!(params.code_challenge.as_deref(), Some(OAUTH_CHALLENGE));
    assert_eq!(params.code_challenge_method.as_deref(), Some("S256"));
    assert_eq!(params.state.as_deref(), Some(OAUTH_STATE));
    let query = params.to_query();

    // Unauthenticated GET: the session is resolved FIRST, before any
    // client-metadata fetch or validation, so this redirects to /login
    // with the percent-encoded return path and the fetcher has ZERO calls.
    // (Fetching unauthenticated would let anyone trigger an outbound CIMD
    // fetch per request; the internal /login redirect needs no trusted
    // redirect_uri, and validation still runs after login.)
    let (status, headers, bytes) = send(&router, get_authorize(None, &query)).await;
    assert_eq!(
        status,
        StatusCode::FOUND,
        "body: {}",
        String::from_utf8_lossy(&bytes)
    );
    let location = location_header(&headers);
    assert!(
        location.starts_with("/login?return=%2Fapi%2Foauth%2Fauthorize"),
        "location: {location}"
    );
    assert_eq!(
        fetcher.calls(),
        Vec::<String>::new(),
        "unauthenticated GET must not fetch client metadata"
    );

    // Authenticated GET: 200 consent HTML with escaped client name + buttons.
    // This is the first request allowed past the session check, so it
    // performs the one CIMD fetch and caches the validated document.
    let (status, headers, bytes) = send(&router, get_authorize(Some(&user), &query)).await;
    assert_status(status, StatusCode::OK, &bytes);
    assert_eq!(
        header_str(&headers, header::CONTENT_TYPE.as_str()),
        "text/html; charset=utf-8"
    );
    assert_eq!(
        header_str(&headers, "content-security-policy"),
        "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'"
    );
    assert_no_store(&headers);
    let html = String::from_utf8(bytes.to_vec()).expect("consent page is UTF-8");
    assert!(html.contains("OpenCode"), "consent page: {html}");
    assert!(
        html.contains("read and write access"),
        "consent page: {html}"
    );
    let fields = consent_form_fields(&html);
    assert!(
        fields
            .iter()
            .any(|pair| pair == &("decision".to_string(), "approve".to_string())),
        "approve button missing: {fields:?}"
    );
    assert!(
        fields
            .iter()
            .any(|pair| pair == &("decision".to_string(), "deny".to_string())),
        "deny button missing: {fields:?}"
    );
    let hidden = hidden_fields(&html);
    assert_eq!(
        hidden.get("client_id").map(String::as_str),
        Some(OAUTH_CLIENT_ID)
    );
    assert_eq!(
        hidden.get("redirect_uri").map(String::as_str),
        Some(OAUTH_REDIRECT_URI)
    );
    assert_eq!(hidden.get("state").map(String::as_str), Some(OAUTH_STATE));
    assert_eq!(
        fetcher.calls(),
        vec![OAUTH_CLIENT_ID.to_string()],
        "authenticated GET fetches the CIMD document exactly once"
    );

    // POST approve with browser CSRF headers preset by the helper: 303 to the
    // loopback callback with code, state, and iss (exact Location).
    // The POST re-validates, but the service caches validated documents for
    // 5 minutes keyed by client_id (app/oauth.rs validate_authorization),
    // so it is served from that cache with no second fetch -- which also
    // pins the GET-consented name to the POST-approved name.
    let mut post_fields: Vec<(String, String)> = hidden.into_iter().collect();
    post_fields.push(("decision".to_string(), "approve".to_string()));
    let borrowed: Vec<(&str, &str)> = post_fields
        .iter()
        .map(|(key, value)| (key.as_str(), value.as_str()))
        .collect();
    let (status, headers, bytes) = approve(&router, &user, &borrowed).await;
    assert_status(status, StatusCode::SEE_OTHER, &bytes);
    let location = location_header(&headers);
    let (base, pairs) = parse_query_pairs(&location);
    assert_eq!(base, OAUTH_REDIRECT_URI, "location: {location}");
    let code = pairs
        .get("code")
        .unwrap_or_else(|| panic!("no code in location: {location}"))
        .clone();
    assert_eq!(code.len(), 43, "code: {code}");
    assert!(
        code.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')),
        "code: {code}"
    );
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
    assert_eq!(count_oauth_codes(&pool).await, 1);
    assert_eq!(
        fetcher.calls(),
        vec![OAUTH_CLIENT_ID.to_string()],
        "POST approve must hit the 5-minute metadata cache, not refetch"
    );

    // Code row is stored hashed, unconsumed, with a 120-second TTL.
    let rows = oauth_code_rows(&pool).await;
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].code_hash, code_hash_hex(&code));
    assert_ne!(rows[0].code_hash, code);
    assert_eq!(rows[0].client_id, OAUTH_CLIENT_ID);
    assert_eq!(rows[0].client_name, "OpenCode");
    assert_eq!(rows[0].redirect_uri, OAUTH_REDIRECT_URI);
    assert_eq!(rows[0].scope, "read_write");
    assert_eq!(rows[0].consumed_at, None);
    assert_eq!(rows[0].api_key_id, None);
    assert_eq!((rows[0].expires_at - rows[0].created_at).num_seconds(), 120);

    // Token exchange: exact body key set, no refresh_token / expires_in.
    let (status, headers, body) = exchange_full(&router, &token_fields(&code)).await;
    assert_eq!(status, StatusCode::OK, "body: {body}");
    assert_token_cache_headers(&headers);
    let mut keys: Vec<&str> = body
        .as_object()
        .expect("token body is an object")
        .keys()
        .map(String::as_str)
        .collect();
    keys.sort_unstable();
    assert_eq!(keys, ["access_token", "scope", "token_type"]);
    assert!(body.get("refresh_token").is_none(), "body: {body}");
    assert!(body.get("expires_in").is_none(), "body: {body}");
    assert_eq!(body["token_type"], "Bearer");
    assert_eq!(body["scope"], "read_write");
    let token = body["access_token"]
        .as_str()
        .expect("access_token is a string")
        .to_string();
    assert!(token.starts_with("calco_pat_"), "token: {token}");
    assert_eq!(token.len(), 53);
    assert_ne!(token, code);

    // MCP 401 on the OAuth-enabled app carries resource_metadata exactly...
    let (status, headers, bytes) = send_mcp(&router, McpRequest::post(tools_list_body(1))).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert_www_authenticate_oauth(&headers, OAUTH_BASE);
    let err_body: Value = serde_json::from_slice(&bytes).expect("401 body is JSON");
    assert_eq!(err_body["error"]["code"], "invalid_api_key");

    // ...and the minted token works as a bearer on tools/list.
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

    // The key is listed in Settings > API keys as `OAuth: OpenCode`.
    let items = list_api_keys_via_rest(&router, &user).await;
    assert_eq!(items.len(), 1, "items: {items:?}");
    assert_eq!(items[0]["name"], "OAuth: OpenCode");
    assert_eq!(items[0]["scope"], "read_write");
    assert_eq!(items[0]["token_hint"], &token[..18]);
    assert_eq!(items[0]["expires_at"], Value::Null);
    assert_eq!(
        active_oauth_key_names_for_username(&pool, "tester").await,
        vec!["OAuth: OpenCode".to_string()]
    );

    // approve_flow helper: a second full roundtrip mints a working token and
    // replaces (not duplicates) the OAuth key.
    let code2 = approve_flow(&router, &user, &params).await;
    assert_eq!(code2.len(), 43);
    let (status, _headers, body2) = exchange(&router, &code2, OAUTH_VERIFIER).await;
    assert_eq!(status, StatusCode::OK, "body: {body2}");
    let token2 = body2["access_token"]
        .as_str()
        .expect("access_token")
        .to_string();
    assert_ne!(token2, token);
    let tools2 = list_tools(&router, &token2, 3).await;
    assert_eq!(sorted_tool_names(&tools2).len(), 6);
    let items = api_key_items(&router, &user).await;
    assert_eq!(items.len(), 1, "items: {items:?}");
    assert_eq!(items[0]["name"], "OAuth: OpenCode");
    assert_eq!(count_oauth_codes(&pool).await, 2);
    // The whole flow above (second GET consent + POST approve included)
    // still caused exactly one fetch: everything after the authenticated
    // GET is served from the validated-document cache within its TTL.
    assert_eq!(
        fetcher.calls(),
        vec![OAUTH_CLIENT_ID.to_string()],
        "later authorize rounds must be cache hits"
    );
}

#[sqlx::test]
async fn oauth_smoke_discovery_documents_are_exact_when_enabled(pool: PgPool) {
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
            "application/json"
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
    assert_no_store(&headers);
    let body: Value = serde_json::from_slice(&bytes).expect("authorization-server is JSON");
    assert_eq!(body, expected_as);

    // Discovery never fetches client metadata.
    assert_eq!(fetcher.calls(), Vec::<String>::new());
}

#[sqlx::test]
async fn oauth_smoke_disabled_app_answers_404_everywhere(pool: PgPool) {
    // Default app(): test_config() keeps OAuth disabled (DG1 ruling).
    let router = app(pool.clone()).await;
    let params = AuthorizeParams::default();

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
    }

    let authorize_uri = format!("/api/oauth/authorize?{}", params.to_query());
    let (status, headers, _bytes) =
        send(&router, empty_request(Method::GET, &authorize_uri, None)).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    assert!(headers.get(header::LOCATION).is_none());

    let (_admin, user) = bootstrap_and_user(&router).await;
    let (status, _headers, _bytes) = send(
        &router,
        empty_request(Method::GET, &authorize_uri, Some(&user)),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    let mut post_fields: Vec<(String, String)> = params.to_pairs();
    post_fields.push(("decision".to_string(), "approve".to_string()));
    let borrowed: Vec<(&str, &str)> = post_fields
        .iter()
        .map(|(key, value)| (key.as_str(), value.as_str()))
        .collect();
    let (status, _headers, _bytes) =
        send(&router, post_authorize_form(Some(&user), &borrowed, &[])).await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    let code = "a".repeat(43);
    let (status, _headers, _body) = exchange(&router, &code, OAUTH_VERIFIER).await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    assert_eq!(count_oauth_codes(&pool).await, 0);
}
