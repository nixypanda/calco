#![allow(dead_code)]

//! Shared OAuth integration-test harness (plan §B0, adapted to the landed impl).
//!
//! Canonical constants follow the H-task brief, which overrides plan §0.3 in
//! two places: `OAUTH_CLIENT_ID` is `https://opencode.ai/oauth/opencode/client.json`
//! (plan: `.../oauth/client-metadata`) and `OAUTH_REDIRECT_URI` uses port
//! 19876 (plan: 8765). The standard fake document lists both loopback host
//! kinds (`127.0.0.1` and `localhost`, DG5 same-kind matching).
//!
//! Naming: both the prompt names (`approve_flow`, `consent_form_fields`,
//! `AuthorizeParams`, `count_oauth_codes`, ...) and the plan §B0 names
//! (`consent_then_approve`, `hidden_fields`, `exchange_full`, ...) are
//! provided, one delegating to the other.

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use axum::Router;
use axum::body::{Body, Bytes};
use axum::http::{HeaderMap, Method, Request, StatusCode, header};
use base64::Engine;
use calco_backend::auth::domain::{ClientMetadataFetchError, ClientMetadataFetcher};
use chrono::{DateTime, Utc};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use sqlx::{PgPool, Row};
use uuid::Uuid;

use super::{assert_status, empty_request, send};

pub const OAUTH_BASE: &str = "http://localhost";
pub const OAUTH_RESOURCE: &str = "http://localhost/api/mcp";
pub const OAUTH_CLIENT_ID: &str = "https://opencode.ai/oauth/opencode/client.json";
pub const OAUTH_CLIENT_NAME: &str = "OpenCode";
pub const OAUTH_REDIRECT_URI: &str = "http://127.0.0.1:19876/callback";
pub const OAUTH_LISTED_LOOPBACK_127: &str = "http://127.0.0.1/callback";
pub const OAUTH_LISTED_LOOPBACK_LOCALHOST: &str = "http://localhost/callback";
pub const OAUTH_VERIFIER: &str = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
pub const OAUTH_CHALLENGE: &str = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM";
pub const OAUTH_WRONG_VERIFIER: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
pub const OAUTH_STATE: &str = "state-123";
pub const OAUTH_HOSTS: [&str; 1] = ["opencode.ai"];

// ─── PKCE / hashing (computed independently in the test crate) ─────────────

/// `base64url_no_pad(SHA256(verifier))`, computed here with `sha2`/`base64`
/// rather than via any production helper.
pub fn pkce_challenge(verifier: &str) -> String {
    let digest = Sha256::digest(verifier.as_bytes());
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(digest)
}

/// Alias for [`pkce_challenge`].
pub fn compute_pkce_challenge(verifier: &str) -> String {
    pkce_challenge(verifier)
}

/// Lowercase hex `SHA256(text)` — the shape stored in
/// `oauth_authorization_codes.code_hash` (for a raw code) and `api_keys.token_hash`.
pub fn sha256_hex(text: &str) -> String {
    hex::encode(Sha256::digest(text.as_bytes()))
}

/// Hex SHA-256 of a raw authorization code, as stored in the DB.
pub fn code_hash_hex(raw_code: &str) -> String {
    sha256_hex(raw_code)
}

// ─── Percent / form encoding ───────────────────────────────────────────────

/// Percent-encode every byte outside the RFC 3986 unreserved set
/// (`A-Z a-z 0-9 - . _ ~`) as uppercase `%XX` (space becomes `%20`).
pub fn percent_encode_component(value: &str) -> String {
    let mut encoded = String::with_capacity(value.len());
    for byte in value.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                encoded.push(byte as char);
            }
            _ => encoded.push_str(&format!("%{byte:02X}")),
        }
    }
    encoded
}

/// Percent-decode one component; `+` becomes space iff `plus_as_space`.
pub fn percent_decode_component(value: &str, plus_as_space: bool) -> String {
    let bytes = value.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b'+' if plus_as_space => {
                decoded.push(b' ');
                index += 1;
            }
            b'%' if index + 2 < bytes.len() + 1 && index + 2 <= bytes.len().saturating_sub(1) => {
                let hex = std::str::from_utf8(&bytes[index + 1..index + 3]).unwrap_or("");
                match u8::from_str_radix(hex, 16) {
                    Ok(byte) => {
                        decoded.push(byte);
                        index += 3;
                    }
                    Err(_) => {
                        decoded.push(b'%');
                        index += 1;
                    }
                }
            }
            byte => {
                decoded.push(byte);
                index += 1;
            }
        }
    }
    String::from_utf8_lossy(&decoded).into_owned()
}

/// `application/x-www-form-urlencoded` body/query for `fields`, in order.
pub fn form_encode_pairs(fields: &[(&str, &str)]) -> String {
    fields
        .iter()
        .map(|(key, value)| {
            format!(
                "{}={}",
                percent_encode_component(key),
                percent_encode_component(value)
            )
        })
        .collect::<Vec<_>>()
        .join("&")
}

/// Plan §B0: percent-encoded query from `(name, Option<value>)` pairs
/// (`None` entries are skipped), in the given order.
pub fn authorize_query(params: &[(&str, Option<&str>)]) -> String {
    let present: Vec<(&str, &str)> = params
        .iter()
        .filter_map(|(key, value)| value.map(|value| (*key, value)))
        .collect();
    form_encode_pairs(&present)
}

// ─── AuthorizeParams builder ───────────────────────────────────────────────

/// Builder for `GET /api/oauth/authorize` parameters. All fields are public,
/// so per-field override/removal is either assignment
/// (`params.scope = Some("read".into())`, `params.state = None`) or the
/// builder methods below.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AuthorizeParams {
    pub response_type: Option<String>,
    pub client_id: Option<String>,
    pub redirect_uri: Option<String>,
    pub code_challenge: Option<String>,
    pub code_challenge_method: Option<String>,
    pub state: Option<String>,
    pub scope: Option<String>,
    pub resource: Option<String>,
}

impl Default for AuthorizeParams {
    fn default() -> Self {
        Self {
            response_type: Some("code".to_string()),
            client_id: Some(OAUTH_CLIENT_ID.to_string()),
            redirect_uri: Some(OAUTH_REDIRECT_URI.to_string()),
            code_challenge: Some(OAUTH_CHALLENGE.to_string()),
            code_challenge_method: Some("S256".to_string()),
            state: Some(OAUTH_STATE.to_string()),
            scope: None,
            resource: Some(OAUTH_RESOURCE.to_string()),
        }
    }
}

impl AuthorizeParams {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn response_type(mut self, value: impl Into<String>) -> Self {
        self.response_type = Some(value.into());
        self
    }

    pub fn client_id(mut self, value: impl Into<String>) -> Self {
        self.client_id = Some(value.into());
        self
    }

    pub fn redirect_uri(mut self, value: impl Into<String>) -> Self {
        self.redirect_uri = Some(value.into());
        self
    }

    pub fn code_challenge(mut self, value: impl Into<String>) -> Self {
        self.code_challenge = Some(value.into());
        self
    }

    pub fn code_challenge_method(mut self, value: impl Into<String>) -> Self {
        self.code_challenge_method = Some(value.into());
        self
    }

    pub fn state(mut self, value: impl Into<String>) -> Self {
        self.state = Some(value.into());
        self
    }

    pub fn scope(mut self, value: impl Into<String>) -> Self {
        self.scope = Some(value.into());
        self
    }

    pub fn resource(mut self, value: impl Into<String>) -> Self {
        self.resource = Some(value.into());
        self
    }

    /// Set (or, with `None`, remove) one field by its query name.
    pub fn set_field(mut self, field: &str, value: Option<&str>) -> Self {
        let value = value.map(str::to_string);
        match field {
            "response_type" => self.response_type = value,
            "client_id" => self.client_id = value,
            "redirect_uri" => self.redirect_uri = value,
            "code_challenge" => self.code_challenge = value,
            "code_challenge_method" => self.code_challenge_method = value,
            "state" => self.state = value,
            "scope" => self.scope = value,
            "resource" => self.resource = value,
            other => panic!("unknown authorize field {other:?}"),
        }
        self
    }

    /// Remove one field by its query name.
    pub fn without(self, field: &str) -> Self {
        self.set_field(field, None)
    }

    /// Alias for [`AuthorizeParams::without`].
    pub fn clear(self, field: &str) -> Self {
        self.without(field)
    }

    pub fn get(&self, field: &str) -> Option<&str> {
        match field {
            "response_type" => self.response_type.as_deref(),
            "client_id" => self.client_id.as_deref(),
            "redirect_uri" => self.redirect_uri.as_deref(),
            "code_challenge" => self.code_challenge.as_deref(),
            "code_challenge_method" => self.code_challenge_method.as_deref(),
            "state" => self.state.as_deref(),
            "scope" => self.scope.as_deref(),
            "resource" => self.resource.as_deref(),
            other => panic!("unknown authorize field {other:?}"),
        }
    }

    /// Present fields as owned pairs, in query order.
    pub fn to_pairs(&self) -> Vec<(String, String)> {
        [
            ("response_type", &self.response_type),
            ("client_id", &self.client_id),
            ("redirect_uri", &self.redirect_uri),
            ("code_challenge", &self.code_challenge),
            ("code_challenge_method", &self.code_challenge_method),
            ("state", &self.state),
            ("scope", &self.scope),
            ("resource", &self.resource),
        ]
        .into_iter()
        .filter_map(|(key, value)| value.as_ref().map(|value| (key.to_string(), value.clone())))
        .collect()
    }

    /// Alias for [`AuthorizeParams::to_pairs`].
    pub fn pairs(&self) -> Vec<(String, String)> {
        self.to_pairs()
    }

    /// Percent-encoded query string for `GET /api/oauth/authorize`.
    pub fn to_query(&self) -> String {
        let pairs = self.to_pairs();
        let borrowed: Vec<(&str, &str)> = pairs
            .iter()
            .map(|(key, value)| (key.as_str(), value.as_str()))
            .collect();
        form_encode_pairs(&borrowed)
    }

    /// Alias for [`AuthorizeParams::to_query`].
    pub fn query(&self) -> String {
        self.to_query()
    }
}

impl From<AuthorizeParams> for Vec<(String, String)> {
    fn from(params: AuthorizeParams) -> Self {
        params.to_pairs()
    }
}

/// Plan §B0: the happy-path parameter set as `(&'static str, Option<&str>)`
/// pairs in fixed order. Equivalent to [`AuthorizeParams::default`].
pub fn authorize_params() -> Vec<(&'static str, Option<&'static str>)> {
    vec![
        ("response_type", Some("code")),
        ("client_id", Some(OAUTH_CLIENT_ID)),
        ("redirect_uri", Some(OAUTH_REDIRECT_URI)),
        ("code_challenge", Some(OAUTH_CHALLENGE)),
        ("code_challenge_method", Some("S256")),
        ("state", Some(OAUTH_STATE)),
        ("scope", None),
        ("resource", Some(OAUTH_RESOURCE)),
    ]
}

// ─── TokenParams builder ───────────────────────────────────────────────────

/// Builder for `POST /api/oauth/token` form fields. Public fields allow
/// direct override/removal (`params.code_verifier = None`, ...).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TokenParams {
    pub grant_type: Option<String>,
    pub code: Option<String>,
    pub redirect_uri: Option<String>,
    pub client_id: Option<String>,
    pub code_verifier: Option<String>,
    pub resource: Option<String>,
}

impl TokenParams {
    /// Defaults for exchanging `code` with the RFC 7636 verifier.
    pub fn new(code: &str) -> Self {
        Self {
            grant_type: Some("authorization_code".to_string()),
            code: Some(code.to_string()),
            redirect_uri: Some(OAUTH_REDIRECT_URI.to_string()),
            client_id: Some(OAUTH_CLIENT_ID.to_string()),
            code_verifier: Some(OAUTH_VERIFIER.to_string()),
            resource: Some(OAUTH_RESOURCE.to_string()),
        }
    }

    pub fn verifier(mut self, value: impl Into<String>) -> Self {
        self.code_verifier = Some(value.into());
        self
    }

    pub fn redirect_uri(mut self, value: impl Into<String>) -> Self {
        self.redirect_uri = Some(value.into());
        self
    }

    pub fn client_id(mut self, value: impl Into<String>) -> Self {
        self.client_id = Some(value.into());
        self
    }

    pub fn grant_type(mut self, value: impl Into<String>) -> Self {
        self.grant_type = Some(value.into());
        self
    }

    pub fn resource(mut self, value: impl Into<String>) -> Self {
        self.resource = Some(value.into());
        self
    }

    /// Remove one field by its form name.
    pub fn without(mut self, field: &str) -> Self {
        let slot = match field {
            "grant_type" => &mut self.grant_type,
            "code" => &mut self.code,
            "redirect_uri" => &mut self.redirect_uri,
            "client_id" => &mut self.client_id,
            "code_verifier" => &mut self.code_verifier,
            "resource" => &mut self.resource,
            other => panic!("unknown token field {other:?}"),
        };
        *slot = None;
        self
    }

    pub fn to_pairs(&self) -> Vec<(String, String)> {
        [
            ("grant_type", &self.grant_type),
            ("code", &self.code),
            ("redirect_uri", &self.redirect_uri),
            ("client_id", &self.client_id),
            ("code_verifier", &self.code_verifier),
            ("resource", &self.resource),
        ]
        .into_iter()
        .filter_map(|(key, value)| value.as_ref().map(|value| (key.to_string(), value.clone())))
        .collect()
    }
}

/// Insert, replace, or (with `None`) remove one owned form pair.
pub fn set_pair(pairs: &mut Vec<(String, String)>, key: &str, value: Option<&str>) {
    pairs.retain(|(existing, _)| existing != key);
    if let Some(value) = value {
        pairs.push((key.to_string(), value.to_string()));
    }
}

/// Remove one owned form pair by key.
pub fn remove_pair(pairs: &mut Vec<(String, String)>, key: &str) {
    set_pair(pairs, key, None);
}

// ─── Fake CIMD fetcher ─────────────────────────────────────────────────────

/// The standard OpenCode-like client metadata document as JSON.
pub fn opencode_document(client_id: &str, client_name: &str, redirect_uris: &[&str]) -> Value {
    json!({
        "client_id": client_id,
        "client_name": client_name,
        "redirect_uris": redirect_uris,
        "token_endpoint_auth_method": "none",
        "grant_types": ["authorization_code"],
        "response_types": ["code"],
    })
}

/// [`opencode_document`] for the canonical constants.
pub fn standard_opencode_document() -> Value {
    opencode_document(
        OAUTH_CLIENT_ID,
        OAUTH_CLIENT_NAME,
        &[OAUTH_LISTED_LOOPBACK_127, OAUTH_LISTED_LOOPBACK_LOCALHOST],
    )
}

/// Programmable `ClientMetadataFetcher`: per-URL raw document bytes or a
/// fetch error, plus a call log. Unregistered URLs fail with a transport
/// error carrying the marker `upstream-secret-marker-7f3a` (leak tests assert
/// that string never reaches an HTTP body).
#[derive(Default)]
pub struct FakeClientMetadataFetcher {
    responses: Mutex<HashMap<String, Result<Vec<u8>, ClientMetadataFetchError>>>,
    calls: Mutex<Vec<String>>,
}

impl FakeClientMetadataFetcher {
    pub fn new() -> Self {
        Self::default()
    }

    /// Canonical OpenCode document for [`OAUTH_CLIENT_ID`]: name `OpenCode`,
    /// redirect URIs `http://127.0.0.1/callback` and `http://localhost/callback`.
    pub fn valid_opencode() -> Self {
        Self::new().with_document_value(OAUTH_CLIENT_ID, standard_opencode_document())
    }

    fn insert(&self, client_id: &str, result: Result<Vec<u8>, ClientMetadataFetchError>) {
        self.responses
            .lock()
            .expect("fetcher responses mutex poisoned")
            .insert(client_id.to_string(), result);
    }

    // Builder-style registration (consumes and returns `Self`, plan §B0).

    pub fn with_valid_doc(
        self,
        client_id: &str,
        client_name: &str,
        redirect_uris: &[&str],
    ) -> Self {
        self.insert(
            client_id,
            Ok(
                serde_json::to_vec(&opencode_document(client_id, client_name, redirect_uris))
                    .expect("serialize fake CIMD document"),
            ),
        );
        self
    }

    pub fn with_document_value(self, client_id: &str, doc: Value) -> Self {
        self.insert(
            client_id,
            Ok(serde_json::to_vec(&doc).expect("serialize fake CIMD document")),
        );
        self
    }

    /// Register a raw document body (bytes) for `client_id`.
    pub fn with_document_bytes(self, client_id: &str, body: impl Into<Vec<u8>>) -> Self {
        self.insert(client_id, Ok(body.into()));
        self
    }

    /// Register a transport-style fetch error for `client_id`.
    pub fn with_error(self, client_id: &str) -> Self {
        self.with_fetch_error(
            client_id,
            ClientMetadataFetchError::Transport("upstream-secret-marker-7f3a".to_string()),
        )
    }

    pub fn with_fetch_error(self, client_id: &str, error: ClientMetadataFetchError) -> Self {
        self.insert(client_id, Err(error));
        self
    }

    // `&self` registration, for reconfiguring behind an `Arc` after wrapping.

    pub fn register_valid_doc(&self, client_id: &str, client_name: &str, redirect_uris: &[&str]) {
        self.insert(
            client_id,
            Ok(
                serde_json::to_vec(&opencode_document(client_id, client_name, redirect_uris))
                    .expect("serialize fake CIMD document"),
            ),
        );
    }

    pub fn register_document_value(&self, client_id: &str, doc: Value) {
        self.insert(
            client_id,
            Ok(serde_json::to_vec(&doc).expect("serialize fake CIMD document")),
        );
    }

    pub fn register_document_bytes(&self, client_id: &str, body: impl Into<Vec<u8>>) {
        self.insert(client_id, Ok(body.into()));
    }

    pub fn register_error(&self, client_id: &str, error: ClientMetadataFetchError) {
        self.insert(client_id, Err(error));
    }

    /// Cloned log of fetched URLs, in call order.
    pub fn calls(&self) -> Vec<String> {
        self.calls
            .lock()
            .expect("fetcher calls mutex poisoned")
            .clone()
    }

    pub fn call_count(&self) -> usize {
        self.calls
            .lock()
            .expect("fetcher calls mutex poisoned")
            .len()
    }
}

#[async_trait]
impl ClientMetadataFetcher for FakeClientMetadataFetcher {
    async fn fetch(&self, url: &url::Url) -> Result<Vec<u8>, ClientMetadataFetchError> {
        self.calls
            .lock()
            .expect("fetcher calls mutex poisoned")
            .push(url.as_str().to_string());
        let responses = self
            .responses
            .lock()
            .expect("fetcher responses mutex poisoned");
        match responses.get(url.as_str()) {
            Some(result) => result.clone(),
            None => Err(ClientMetadataFetchError::Transport(
                "upstream-secret-marker-7f3a".to_string(),
            )),
        }
    }
}

// ─── App construction with OAuth enabled ───────────────────────────────────

/// `test_config()` with OAuth enabled at [`OAUTH_BASE`] for `opencode.ai`.
pub fn oauth_test_config() -> calco_backend::config::AppConfig {
    super::test_config_with_oauth(OAUTH_BASE, &OAUTH_HOSTS)
}

/// Plan §B0: OAuth-enabled router with `fetcher` injected. Builds state via
/// `build_app_state(pool, config)`, swaps `state.auth.oauth` for
/// `oauth.clone().with_client_metadata_fetcher(fetcher)`, then
/// `build_router_from_state(state)`. Note: unlike `build_router` this omits
/// the CORS layer — do not assert CORS headers on this router.
pub async fn app_with_oauth(pool: PgPool, fetcher: Arc<dyn ClientMetadataFetcher>) -> Router {
    super::init_tracing();
    let config = oauth_test_config();
    let mut state = calco_backend::build_app_state(pool, config)
        .await
        .expect("build_app_state failed in oauth test harness");
    state.auth.oauth = state
        .auth
        .oauth
        .clone()
        .with_client_metadata_fetcher(fetcher);
    calco_backend::build_router_from_state(state)
}

/// Plan §B0: like [`app_with_oauth`] but with a caller-chosen
/// `public_base_url` (`None` disables OAuth; hosts stay `["opencode.ai"]`).
pub async fn app_with_oauth_config(
    pool: PgPool,
    fetcher: Arc<dyn ClientMetadataFetcher>,
    public_base_url: Option<&str>,
) -> Router {
    super::init_tracing();
    let mut config = oauth_test_config();
    config.server.public_base_url = public_base_url.map(str::to_string);
    let mut state = calco_backend::build_app_state(pool, config)
        .await
        .expect("build_app_state failed in oauth test harness");
    state.auth.oauth = state
        .auth
        .oauth
        .clone()
        .with_client_metadata_fetcher(fetcher);
    calco_backend::build_router_from_state(state)
}

/// Convenience returning both the router and the fake-fetcher handle, so a
/// test can assert `fetcher.calls()` after building the router.
pub async fn app_with_fake_oauth(
    pool: PgPool,
    fetcher: Arc<FakeClientMetadataFetcher>,
) -> (Router, Arc<FakeClientMetadataFetcher>) {
    let dyn_fetcher: Arc<dyn ClientMetadataFetcher> = fetcher.clone();
    let router = app_with_oauth(pool, dyn_fetcher).await;
    (router, fetcher)
}

// ─── Request builders ──────────────────────────────────────────────────────

/// `GET /api/oauth/authorize?<query>` with an optional session cookie.
/// A leading `?` in `query` is tolerated; an empty query yields no `?`.
pub fn get_authorize(cookie: Option<&str>, query: &str) -> Request<Body> {
    get_authorize_with_headers(cookie, query, &[])
}

/// [`get_authorize`] plus extra headers (e.g. `Origin`, `Sec-Fetch-Site`).
pub fn get_authorize_with_headers(
    cookie: Option<&str>,
    query: &str,
    extra_headers: &[(&str, &str)],
) -> Request<Body> {
    let query = query.strip_prefix('?').unwrap_or(query);
    let uri = if query.is_empty() {
        "/api/oauth/authorize".to_string()
    } else {
        format!("/api/oauth/authorize?{query}")
    };
    let mut builder = Request::builder().method(Method::GET).uri(uri);
    if let Some(cookie) = cookie {
        builder = builder.header(header::COOKIE, cookie);
    }
    for (name, value) in extra_headers {
        builder = builder.header(*name, *value);
    }
    builder
        .body(Body::empty())
        .expect("build GET authorize request")
}

/// Plan §B0: `POST /api/oauth/authorize` with a form-url-encoded body,
/// optional cookie, and caller-supplied extra headers (use this to set
/// `Origin` / `Sec-Fetch-Site` variants).
pub fn post_authorize_form(
    cookie: Option<&str>,
    fields: &[(&str, &str)],
    extra_headers: &[(&str, &str)],
) -> Request<Body> {
    let mut builder = Request::builder()
        .method(Method::POST)
        .uri("/api/oauth/authorize")
        .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded");
    if let Some(cookie) = cookie {
        builder = builder.header(header::COOKIE, cookie);
    }
    for (name, value) in extra_headers {
        builder = builder.header(*name, *value);
    }
    builder
        .body(Body::from(form_encode_pairs(fields)))
        .expect("build POST authorize request")
}

/// `POST /api/oauth/authorize` from owned pairs (same wire format as
/// [`post_authorize_form`]).
pub fn post_authorize_owned(
    cookie: Option<&str>,
    fields: &[(String, String)],
    extra_headers: &[(&str, &str)],
) -> Request<Body> {
    let borrowed: Vec<(&str, &str)> = fields
        .iter()
        .map(|(key, value)| (key.as_str(), value.as_str()))
        .collect();
    post_authorize_form(cookie, &borrowed, extra_headers)
}

/// Plan §B0: `POST /api/oauth/token`, form-urlencoded, never any
/// `Authorization` header or cookie (public client).
pub fn token_form(fields: &[(&str, &str)]) -> Request<Body> {
    token_form_with_headers(fields, &[], None)
}

/// [`token_form`] plus extra headers and an optional content-type override
/// (for content-type edge cases downstream).
pub fn token_form_with_headers(
    fields: &[(&str, &str)],
    extra_headers: &[(&str, &str)],
    content_type: Option<&str>,
) -> Request<Body> {
    let mut builder = Request::builder()
        .method(Method::POST)
        .uri("/api/oauth/token")
        .header(
            header::CONTENT_TYPE,
            content_type.unwrap_or("application/x-www-form-urlencoded"),
        );
    for (name, value) in extra_headers {
        builder = builder.header(*name, *value);
    }
    builder
        .body(Body::from(form_encode_pairs(fields)))
        .expect("build POST token request")
}

/// Plan §B0 token fields for `code` with the default verifier. (The plan's
/// sketched `Vec<(&'static str, &'static str)>` cannot hold a borrowed
/// `code`; the lifetime parameter is the minimal adaptation.)
pub fn token_fields(code: &str) -> Vec<(&'static str, &str)> {
    vec![
        ("grant_type", "authorization_code"),
        ("code", code),
        ("redirect_uri", OAUTH_REDIRECT_URI),
        ("client_id", OAUTH_CLIENT_ID),
        ("code_verifier", OAUTH_VERIFIER),
        ("resource", OAUTH_RESOURCE),
    ]
}

/// Owned token fields for `code`/`verifier` with canonical defaults,
/// suitable for mutation via [`set_pair`]/[`remove_pair`].
pub fn token_fields_owned(code: &str, verifier: &str) -> Vec<(String, String)> {
    vec![
        ("grant_type".to_string(), "authorization_code".to_string()),
        ("code".to_string(), code.to_string()),
        ("redirect_uri".to_string(), OAUTH_REDIRECT_URI.to_string()),
        ("client_id".to_string(), OAUTH_CLIENT_ID.to_string()),
        ("code_verifier".to_string(), verifier.to_string()),
        ("resource".to_string(), OAUTH_RESOURCE.to_string()),
    ]
}

// ─── Location parsing ──────────────────────────────────────────────────────

/// Split a `Location` (or any URL) into its base (before `?`, fragment
/// stripped) and its percent-decoded query pairs (`+` decodes to space).
pub fn parse_query_pairs(location: &str) -> (String, BTreeMap<String, String>) {
    let without_fragment = location.split('#').next().unwrap_or(location);
    let (base, query) = match without_fragment.split_once('?') {
        Some((base, query)) => (base.to_string(), query),
        None => (without_fragment.to_string(), ""),
    };
    let mut pairs = BTreeMap::new();
    if !query.is_empty() {
        for segment in query.split('&') {
            if segment.is_empty() {
                continue;
            }
            let (key, value) = match segment.split_once('=') {
                Some((key, value)) => (key, value),
                None => (segment, ""),
            };
            pairs.insert(
                percent_decode_component(key, true),
                percent_decode_component(value, true),
            );
        }
    }
    (base, pairs)
}

/// Alias for [`parse_query_pairs`] returning only the query pairs.
pub fn location_query_pairs(location: &str) -> BTreeMap<String, String> {
    parse_query_pairs(location).1
}

/// Extract the `Location` header, panicking with the headers on absence.
pub fn location_header(headers: &HeaderMap) -> String {
    headers
        .get(header::LOCATION)
        .unwrap_or_else(|| panic!("missing Location header: {headers:?}"))
        .to_str()
        .expect("Location header is not valid visible ASCII")
        .to_string()
}

// ─── Consent-page parsing ──────────────────────────────────────────────────

fn html_unescape(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(start) = rest.find('&') {
        out.push_str(&rest[..start]);
        let after = &rest[start + 1..];
        let Some(end_offset) = after.find(';') else {
            out.push('&');
            rest = after;
            continue;
        };
        let entity = &after[..end_offset];
        let decoded: Option<char> = match entity {
            "amp" => Some('&'),
            "lt" => Some('<'),
            "gt" => Some('>'),
            "quot" => Some('"'),
            "apos" => Some('\''),
            _ => {
                if let Some(hex) = entity
                    .strip_prefix("#x")
                    .or_else(|| entity.strip_prefix("#X"))
                {
                    u32::from_str_radix(hex, 16).ok().and_then(char::from_u32)
                } else if let Some(dec) = entity.strip_prefix('#') {
                    dec.parse::<u32>().ok().and_then(char::from_u32)
                } else {
                    None
                }
            }
        };
        match decoded {
            Some(ch) => {
                out.push(ch);
                rest = &after[end_offset + 1..];
            }
            None => {
                out.push('&');
                rest = after;
            }
        }
    }
    out.push_str(rest);
    out
}

fn html_attr(tag: &str, attr: &str) -> Option<String> {
    let tag_lower = tag.to_ascii_lowercase();
    let needle = format!("{attr}=");
    let mut search_from = 0;
    while let Some(rel) = tag_lower[search_from..].find(&needle) {
        let idx = search_from + rel;
        let boundary_ok = idx == 0 || tag_lower.as_bytes()[idx - 1].is_ascii_whitespace();
        if boundary_ok {
            let value_start = idx + needle.len();
            let bytes = tag.as_bytes();
            if value_start < bytes.len()
                && (bytes[value_start] == b'"' || bytes[value_start] == b'\'')
            {
                let quote = bytes[value_start];
                let content_start = value_start + 1;
                if let Some(end_rel) = tag[content_start..].find(quote as char) {
                    return Some(html_unescape(&tag[content_start..content_start + end_rel]));
                }
                return None;
            }
            let end = tag[value_start..]
                .find(|c: char| c.is_whitespace() || c == '>')
                .map(|offset| value_start + offset)
                .unwrap_or(tag.len());
            return Some(html_unescape(&tag[value_start..end]));
        }
        search_from = idx + needle.len();
    }
    None
}

struct FormControl {
    tag: String,
    input_type: Option<String>,
    name: String,
    value: String,
}

fn parse_form_controls(html: &str) -> Vec<FormControl> {
    let mut controls = Vec::new();
    let mut rest = html;
    while let Some(start) = rest.find('<') {
        let after_lt = &rest[start + 1..];
        let tag_name: String = after_lt
            .chars()
            .take_while(|c| c.is_ascii_alphabetic())
            .collect();
        let tag_lower = tag_name.to_ascii_lowercase();
        if tag_lower != "input" && tag_lower != "button" {
            rest = after_lt;
            continue;
        }
        let Some(end_rel) = after_lt.find('>') else {
            break;
        };
        let tag_text = &rest[start..=start + 1 + end_rel];
        if let Some(name) = html_attr(tag_text, "name") {
            controls.push(FormControl {
                tag: tag_lower,
                input_type: html_attr(tag_text, "type"),
                name,
                value: html_attr(tag_text, "value").unwrap_or_default(),
            });
        }
        rest = &after_lt[end_rel + 1..];
    }
    controls
}

/// Hidden inputs and buttons of the consent form as `(name, value)` pairs in
/// document order, duplicates preserved (both `decision` buttons appear),
/// HTML entities unescaped.
pub fn consent_form_fields(html: &str) -> Vec<(String, String)> {
    parse_form_controls(html)
        .into_iter()
        .map(|control| (control.name, control.value))
        .collect()
}

/// Alias for [`consent_form_fields`].
pub fn form_fields(html: &str) -> Vec<(String, String)> {
    consent_form_fields(html)
}

/// Plan §B0: hidden `<input type="hidden">` fields of the consent page as a
/// map (buttons excluded; use [`consent_form_fields`] for everything).
pub fn hidden_fields(html: &str) -> BTreeMap<String, String> {
    parse_form_controls(html)
        .into_iter()
        .filter(|control| {
            control.tag == "input"
                && control
                    .input_type
                    .as_deref()
                    .is_some_and(|ty| ty.eq_ignore_ascii_case("hidden"))
        })
        .map(|control| (control.name, control.value))
        .collect()
}

// ─── Flow helpers ──────────────────────────────────────────────────────────

async fn send_token_pairs(
    router: &Router,
    fields: &[(String, String)],
) -> (StatusCode, HeaderMap, Value) {
    let borrowed: Vec<(&str, &str)> = fields
        .iter()
        .map(|(key, value)| (key.as_str(), value.as_str()))
        .collect();
    let (status, headers, bytes) = send(router, token_form(&borrowed)).await;
    let value = if bytes.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&bytes).unwrap_or_else(|error| {
            panic!(
                "failed to parse token response JSON: {error}\nbody: {}",
                String::from_utf8_lossy(&bytes)
            )
        })
    };
    (status, headers, value)
}

/// Plan §B0: POST a token request from borrowed fields.
pub async fn exchange_full(
    router: &Router,
    fields: &[(&str, &str)],
) -> (StatusCode, HeaderMap, Value) {
    let owned: Vec<(String, String)> = fields
        .iter()
        .map(|(key, value)| ((*key).to_string(), (*value).to_string()))
        .collect();
    send_token_pairs(router, &owned).await
}

/// Plan §B0: exchange `code` with `verifier` and canonical defaults.
pub async fn exchange(
    router: &Router,
    code: &str,
    verifier: &str,
) -> (StatusCode, HeaderMap, Value) {
    send_token_pairs(router, &token_fields_owned(code, verifier)).await
}

/// Exchange using a [`TokenParams`] builder.
pub async fn exchange_token_params(
    router: &Router,
    params: &TokenParams,
) -> (StatusCode, HeaderMap, Value) {
    send_token_pairs(router, &params.to_pairs()).await
}

/// Exchange `code`/`verifier` taking `redirect_uri`, `client_id`, and
/// `resource` from an [`AuthorizeParams`] (the prompt's "params-ish").
pub async fn exchange_for_authorize_params(
    router: &Router,
    params: &AuthorizeParams,
    code: &str,
    verifier: &str,
) -> (StatusCode, HeaderMap, Value) {
    let mut fields = token_fields_owned(code, verifier);
    set_pair(&mut fields, "redirect_uri", params.redirect_uri.as_deref());
    set_pair(&mut fields, "client_id", params.client_id.as_deref());
    set_pair(&mut fields, "resource", params.resource.as_deref());
    send_token_pairs(router, &fields).await
}

/// Plan §B0: POST an authorize decision with the browser CSRF headers
/// preset (`Origin: OAUTH_BASE`, `Sec-Fetch-Site: same-origin`); returns the
/// raw response for asserting.
pub async fn approve(
    router: &Router,
    cookie: &str,
    fields: &[(&str, &str)],
) -> (StatusCode, HeaderMap, Bytes) {
    let request = post_authorize_form(
        Some(cookie),
        fields,
        &[("Origin", OAUTH_BASE), ("Sec-Fetch-Site", "same-origin")],
    );
    send(router, request).await
}

/// Plan §B0: GET the consent page for `query` (asserts 200), POST its hidden
/// fields with `decision=approve` (asserts 303), and return the issued code.
pub async fn consent_then_approve(router: &Router, cookie: &str, query: &str) -> String {
    let (status, _headers, bytes) = send(router, get_authorize(Some(cookie), query)).await;
    assert_status(status, StatusCode::OK, &bytes);
    let html = String::from_utf8(bytes.to_vec()).expect("consent page is not UTF-8");
    let mut fields: Vec<(String, String)> = hidden_fields(&html).into_iter().collect();
    fields.push(("decision".to_string(), "approve".to_string()));
    let borrowed: Vec<(&str, &str)> = fields
        .iter()
        .map(|(key, value)| (key.as_str(), value.as_str()))
        .collect();
    let (status, headers, bytes) = approve(router, cookie, &borrowed).await;
    assert_status(status, StatusCode::SEE_OTHER, &bytes);
    let location = location_header(&headers);
    let (_base, pairs) = parse_query_pairs(&location);
    pairs
        .get("code")
        .unwrap_or_else(|| panic!("approve redirect carries no code: {location}"))
        .clone()
}

/// Prompt name: full approve roundtrip for [`AuthorizeParams`]; performs the
/// GET consent (asserts 200) plus POST `decision=approve` and returns the
/// code from the 303 `Location`.
pub async fn approve_flow(router: &Router, cookie: &str, params: &AuthorizeParams) -> String {
    consent_then_approve(router, cookie, &params.to_query()).await
}

/// GET consent (asserts 200), POST `decision=deny` (asserts 303), and return
/// the raw `Location` header.
pub async fn consent_then_deny(router: &Router, cookie: &str, query: &str) -> String {
    let (status, _headers, bytes) = send(router, get_authorize(Some(cookie), query)).await;
    assert_status(status, StatusCode::OK, &bytes);
    let html = String::from_utf8(bytes.to_vec()).expect("consent page is not UTF-8");
    let mut fields: Vec<(String, String)> = hidden_fields(&html).into_iter().collect();
    fields.push(("decision".to_string(), "deny".to_string()));
    let borrowed: Vec<(&str, &str)> = fields
        .iter()
        .map(|(key, value)| (key.as_str(), value.as_str()))
        .collect();
    let (status, headers, bytes) = approve(router, cookie, &borrowed).await;
    assert_status(status, StatusCode::SEE_OTHER, &bytes);
    location_header(&headers)
}

/// [`consent_then_deny`] for [`AuthorizeParams`].
pub async fn deny_flow(router: &Router, cookie: &str, params: &AuthorizeParams) -> String {
    consent_then_deny(router, cookie, &params.to_query()).await
}

// ─── Assertion helpers (plan §B0) ──────────────────────────────────────────

pub fn header_str<'a>(headers: &'a HeaderMap, name: &str) -> &'a str {
    headers
        .get(name)
        .unwrap_or_else(|| panic!("missing header {name}: {headers:?}"))
        .to_str()
        .unwrap_or_else(|_| panic!("header {name} is not valid visible ASCII: {headers:?}"))
}

/// `Cache-Control` is exactly `no-store`.
pub fn assert_no_store(headers: &HeaderMap) {
    assert_eq!(
        header_str(headers, header::CACHE_CONTROL.as_str()),
        "no-store"
    );
}

/// `Cache-Control: no-store` and `Pragma: no-cache`, exactly (token endpoint).
pub fn assert_token_cache_headers(headers: &HeaderMap) {
    assert_no_store(headers);
    assert_eq!(header_str(headers, "pragma"), "no-cache");
}

/// HTML error page: exact status, exact `text/html; charset=utf-8`
/// content type, no `Location`, `no-store`, and the exact error page for
/// `expected_message` (whole-body equality, which also proves no other
/// text — e.g. a leaked fetcher marker — is embedded anywhere in the page).
pub fn assert_html_error(
    status: StatusCode,
    headers: &HeaderMap,
    bytes: &Bytes,
    expected: StatusCode,
    expected_message: &str,
) {
    assert_status(status, expected, bytes);
    assert_eq!(
        header_str(headers, header::CONTENT_TYPE.as_str()),
        "text/html; charset=utf-8",
        "HTML error content-type: {}",
        String::from_utf8_lossy(bytes)
    );
    assert!(
        headers.get(header::LOCATION).is_none(),
        "HTML error must never redirect: {headers:?}"
    );
    assert_no_store(headers);
    let expected_body = format!(
        "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n\
         <title>Sign-in problem</title>\n\
         <style>body{{font-family:system-ui,sans-serif;margin:2rem auto;max-width:32rem;padding:0 1rem;line-height:1.5}}</style>\n\
         </head>\n<body>\n<h1>Sign-in problem</h1>\n<p>{expected_message}</p>\n</body>\n</html>\n"
    );
    assert_eq!(
        String::from_utf8_lossy(bytes),
        expected_body,
        "HTML error body must be exactly the page for {expected_message:?}"
    );
}

/// Error redirect after a trusted `redirect_uri`: base equals
/// `expected_base` and the query pairs are exactly
/// `{error, iss: OAUTH_BASE, state?}` (no `code`).
pub fn assert_redirect_error(
    location: &str,
    expected_base: &str,
    expected_error: &str,
    expected_state: Option<&str>,
) {
    let (base, pairs) = parse_query_pairs(location);
    assert_eq!(base, expected_base, "location: {location}");
    let mut expected = BTreeMap::new();
    expected.insert("error".to_string(), expected_error.to_string());
    expected.insert("iss".to_string(), OAUTH_BASE.to_string());
    if let Some(state) = expected_state {
        expected.insert("state".to_string(), state.to_string());
    }
    assert_eq!(pairs, expected, "location: {location}");
}

/// Exact OAuth-enabled MCP 401 challenge for `base`.
pub fn assert_www_authenticate_oauth(headers: &HeaderMap, base: &str) {
    assert_eq!(
        header_str(headers, header::WWW_AUTHENTICATE.as_str()),
        format!("Bearer resource_metadata=\"{base}/.well-known/oauth-protected-resource/api/mcp\""),
    );
}

/// [`assert_www_authenticate_oauth`] for [`OAUTH_BASE`].
pub fn assert_www_authenticate_oauth_enabled(headers: &HeaderMap) {
    assert_www_authenticate_oauth(headers, OAUTH_BASE);
}

// ─── DB probes ─────────────────────────────────────────────────────────────

/// One raw `oauth_authorization_codes` row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthCodeRow {
    pub code_hash: String,
    pub identity_id: Uuid,
    pub client_id: String,
    pub client_name: String,
    pub redirect_uri: String,
    pub code_challenge: String,
    pub scope: String,
    pub resource: Option<String>,
    pub created_at: DateTime<Utc>,
    pub expires_at: DateTime<Utc>,
    pub consumed_at: Option<DateTime<Utc>>,
    pub api_key_id: Option<Uuid>,
}

pub async fn count_oauth_codes(pool: &PgPool) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*) FROM oauth_authorization_codes")
        .fetch_one(pool)
        .await
        .expect("count oauth authorization codes")
}

/// Plan §B0 alias for [`count_oauth_codes`].
pub async fn code_row_count(pool: &PgPool) -> i64 {
    count_oauth_codes(pool).await
}

/// All code rows, ordered by `(created_at, code_hash)` for determinism.
pub async fn oauth_code_rows(pool: &PgPool) -> Vec<OAuthCodeRow> {
    let rows = sqlx::query(
        "SELECT code_hash, identity_id, client_id, client_name, redirect_uri, \
         code_challenge, scope, resource, created_at, expires_at, consumed_at, api_key_id \
         FROM oauth_authorization_codes ORDER BY created_at, code_hash",
    )
    .fetch_all(pool)
    .await
    .expect("read oauth authorization codes");
    rows.iter()
        .map(|row| OAuthCodeRow {
            code_hash: row.get("code_hash"),
            identity_id: row.get("identity_id"),
            client_id: row.get("client_id"),
            client_name: row.get("client_name"),
            redirect_uri: row.get("redirect_uri"),
            code_challenge: row.get("code_challenge"),
            scope: row.get("scope"),
            resource: row.get("resource"),
            created_at: row.get("created_at"),
            expires_at: row.get("expires_at"),
            consumed_at: row.get("consumed_at"),
            api_key_id: row.get("api_key_id"),
        })
        .collect()
}

/// Backdate `expires_at` to one second ago: for the row with `code_hash`
/// when `Some`, for every row when `None`. Returns rows affected.
pub async fn set_code_expired(pool: &PgPool, code_hash: Option<&str>) -> u64 {
    let result = match code_hash {
        Some(hash) => {
            sqlx::query(
                "UPDATE oauth_authorization_codes \
                 SET expires_at = now() - interval '1 second' WHERE code_hash = $1",
            )
            .bind(hash)
            .execute(pool)
            .await
        }
        None => {
            sqlx::query(
                "UPDATE oauth_authorization_codes \
                 SET expires_at = now() - interval '1 second'",
            )
            .execute(pool)
            .await
        }
    }
    .expect("expire oauth authorization codes");
    result.rows_affected()
}

/// [`set_code_expired`] for one hash.
pub async fn set_code_expired_by_hash(pool: &PgPool, code_hash: &str) -> u64 {
    set_code_expired(pool, Some(code_hash)).await
}

/// [`set_code_expired`] for all rows.
pub async fn set_all_codes_expired(pool: &PgPool) -> u64 {
    set_code_expired(pool, None).await
}

/// [`set_code_expired`] addressed by the raw code (hash computed here).
pub async fn set_code_expired_for_raw(pool: &PgPool, raw_code: &str) -> u64 {
    set_code_expired(pool, Some(&code_hash_hex(raw_code))).await
}

/// Names of the active (non-revoked) `OAuth: %` API keys owned by
/// `identity_id`, oldest first.
pub async fn active_oauth_key_names(pool: &PgPool, identity_id: Uuid) -> Vec<String> {
    sqlx::query_scalar(
        "SELECT name FROM api_keys \
         WHERE identity_id = $1 AND revoked_at IS NULL AND name LIKE 'OAuth: %' \
         ORDER BY created_at, id",
    )
    .bind(identity_id)
    .fetch_all(pool)
    .await
    .expect("list active OAuth API key names")
}

/// The `identities.id` for a username.
pub async fn identity_id_for_username(pool: &PgPool, username: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM identities WHERE username = $1")
        .bind(username)
        .fetch_one(pool)
        .await
        .expect("read identity id for username")
}

/// [`active_oauth_key_names`] addressed by username.
pub async fn active_oauth_key_names_for_username(pool: &PgPool, username: &str) -> Vec<String> {
    let identity_id = identity_id_for_username(pool, username).await;
    active_oauth_key_names(pool, identity_id).await
}

/// `GET /api/auth/api-keys` items for the session `cookie` (asserts 200).
pub async fn list_api_keys_via_rest(router: &Router, cookie: &str) -> Vec<Value> {
    let request = empty_request(Method::GET, "/api/auth/api-keys", Some(cookie));
    let (status, _headers, bytes) = send(router, request).await;
    assert_status(status, StatusCode::OK, &bytes);
    let body: Value = serde_json::from_slice(&bytes).expect("api-keys list is JSON");
    body["items"]
        .as_array()
        .unwrap_or_else(|| panic!("missing items array: {body}"))
        .clone()
}

/// Plan §B0 alias for [`list_api_keys_via_rest`].
pub async fn api_key_items(router: &Router, cookie: &str) -> Vec<Value> {
    list_api_keys_via_rest(router, cookie).await
}
