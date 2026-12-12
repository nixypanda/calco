//! OAuth HTTP surface: discovery documents, `GET`/`POST /oauth/authorize`,
//! and `POST /oauth/token`.
//!
//! `GET /authorize` resolves the session before any client-metadata fetch
//! or validation (parse-only first): absent/invalid sessions redirect to
//! `/login?return=…` with no outbound fetch, and admin/no-profile sessions
//! get 403. Only a valid user session reaches `validate_authorization`.
//! `POST /authorize` keeps parse → session → CSRF → validate.

use axum::{
    Router,
    body::Bytes,
    extract::{DefaultBodyLimit, OriginalUri, State},
    http::{HeaderMap, HeaderName, HeaderValue, StatusCode, header},
    response::{IntoResponse, Json, Response},
    routing::{get, post},
};
use chrono::Utc;

use super::http::SessionUser;
use crate::AppState;
use crate::auth::app::{RawAuthorizeParams, TokenRequest};
use crate::auth::domain::{
    ApiKeyScope, AuthError, IdentityRole, OAuthAuthorizeError, OAuthRedirectError, OAuthTokenError,
    ValidatedAuthorization,
};

const INVALID_REQUEST_MESSAGE: &str = "This sign-in request is invalid";
const VERIFY_APPLICATION_MESSAGE: &str = "Could not verify the application";
const CONTENT_SECURITY_POLICY: &str =
    "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'";

pub fn oauth_routes(state: AppState) -> Router {
    Router::new()
        .route("/oauth/authorize", get(authorize_get).post(authorize_post))
        .route("/oauth/token", post(token_post))
        .layer(DefaultBodyLimit::max(16 * 1024))
        .with_state(state)
}

pub fn well_known_routes(state: AppState) -> Router {
    Router::new()
        .route(
            "/.well-known/oauth-protected-resource",
            get(protected_resource_metadata),
        )
        .route(
            "/.well-known/oauth-protected-resource/api/mcp",
            get(protected_resource_metadata),
        )
        .route(
            "/.well-known/oauth-authorization-server",
            get(authorization_server_metadata),
        )
        .with_state(state)
}

// ─── Discovery ────────────────────────────────────────────────

async fn protected_resource_metadata(State(state): State<AppState>) -> Response {
    if !state.auth.oauth.enabled() {
        return plain_not_found();
    }
    let Some(resource) = state.auth.oauth.resource() else {
        return plain_not_found();
    };
    let Some(issuer) = state.auth.oauth.issuer() else {
        return plain_not_found();
    };
    oauth_json_response(
        StatusCode::OK,
        serde_json::json!({
            "resource": resource,
            "authorization_servers": [issuer],
            "bearer_methods_supported": ["header"],
            "scopes_supported": ["read", "read_write"],
        }),
    )
}

async fn authorization_server_metadata(State(state): State<AppState>) -> Response {
    if !state.auth.oauth.enabled() {
        return plain_not_found();
    }
    let Some(issuer) = state.auth.oauth.issuer() else {
        return plain_not_found();
    };
    let Some(authorization_endpoint) = state.auth.oauth.authorization_endpoint() else {
        return plain_not_found();
    };
    let Some(token_endpoint) = state.auth.oauth.token_endpoint() else {
        return plain_not_found();
    };
    oauth_json_response(
        StatusCode::OK,
        serde_json::json!({
            "issuer": issuer,
            "authorization_endpoint": authorization_endpoint,
            "token_endpoint": token_endpoint,
            "response_types_supported": ["code"],
            "grant_types_supported": ["authorization_code"],
            "code_challenge_methods_supported": ["S256"],
            "token_endpoint_auth_methods_supported": ["none"],
            "scopes_supported": ["read", "read_write"],
            "client_id_metadata_document_supported": true,
            "authorization_response_iss_parameter_supported": true,
        }),
    )
}

// ─── Authorize (GET) ──────────────────────────────────────────

async fn authorize_get(
    State(state): State<AppState>,
    OriginalUri(uri): OriginalUri,
    headers: HeaderMap,
) -> Response {
    if !state.auth.oauth.enabled() {
        return plain_not_found();
    }

    let raw = match parse_authorize_query(uri.query()) {
        Ok(raw) => raw,
        Err(()) => {
            return html_error_response(StatusCode::BAD_REQUEST, INVALID_REQUEST_MESSAGE);
        }
    };

    // Session first (M1): unauthenticated requests must not trigger any
    // CIMD fetch or validation. Only a valid user session proceeds below.
    let session = match resolve_oauth_session(&state, &headers).await {
        OauthSession::Valid(session) => session,
        OauthSession::AbsentOrInvalid => {
            let original = uri
                .path_and_query()
                .map(|path_and_query| path_and_query.as_str().to_string())
                .unwrap_or_else(|| uri.path().to_string());
            return login_redirect_response(&original);
        }
        OauthSession::Forbidden => {
            return html_error_response(StatusCode::FORBIDDEN, INVALID_REQUEST_MESSAGE);
        }
    };

    let validated = match state.auth.oauth.validate_authorization(&raw).await {
        Err(error) => return authorize_outer_error_response(error),
        Ok(Err(redirect_error)) => {
            let Some(redirect_uri) = raw.redirect_uri.as_deref() else {
                return html_error_response(StatusCode::BAD_REQUEST, INVALID_REQUEST_MESSAGE);
            };
            let issuer = state.auth.oauth.issuer().unwrap_or_default();
            return redirect_error_response(
                StatusCode::FOUND,
                redirect_uri,
                oauth_redirect_error_code(&redirect_error),
                raw.state.as_deref(),
                issuer,
            )
            .unwrap_or_else(|| {
                html_error_response(StatusCode::BAD_REQUEST, INVALID_REQUEST_MESSAGE)
            });
        }
        Ok(Ok(validated)) => validated,
    };

    let page = consent_page_html(&validated, &raw, session.identity.username.as_str());
    html_response(StatusCode::OK, page)
}

// ─── Authorize (POST) ─────────────────────────────────────────

async fn authorize_post(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    if !state.auth.oauth.enabled() {
        return plain_not_found();
    }

    if !is_form_urlencoded(&headers) {
        return html_error_response(StatusCode::BAD_REQUEST, INVALID_REQUEST_MESSAGE);
    }
    let (raw, decision) = match parse_authorize_post_body(&body) {
        Ok(parsed) => parsed,
        Err(()) => {
            return html_error_response(StatusCode::BAD_REQUEST, INVALID_REQUEST_MESSAGE);
        }
    };

    let session = match resolve_oauth_session(&state, &headers).await {
        OauthSession::Valid(session) => session,
        OauthSession::AbsentOrInvalid => {
            return html_error_response(StatusCode::UNAUTHORIZED, INVALID_REQUEST_MESSAGE);
        }
        OauthSession::Forbidden => {
            return html_error_response(StatusCode::FORBIDDEN, INVALID_REQUEST_MESSAGE);
        }
    };

    let issuer = match state.auth.oauth.issuer() {
        Some(issuer) => issuer.to_string(),
        None => return plain_not_found(),
    };
    if !csrf_headers_allowed(&headers, &issuer) {
        return html_error_response(StatusCode::FORBIDDEN, INVALID_REQUEST_MESSAGE);
    }

    let validated = match state.auth.oauth.validate_authorization(&raw).await {
        Err(error) => return authorize_outer_error_response(error),
        Ok(Err(redirect_error)) => {
            let Some(redirect_uri) = raw.redirect_uri.as_deref() else {
                return html_error_response(StatusCode::BAD_REQUEST, INVALID_REQUEST_MESSAGE);
            };
            return redirect_error_response(
                StatusCode::SEE_OTHER,
                redirect_uri,
                oauth_redirect_error_code(&redirect_error),
                raw.state.as_deref(),
                &issuer,
            )
            .unwrap_or_else(|| {
                html_error_response(StatusCode::BAD_REQUEST, INVALID_REQUEST_MESSAGE)
            });
        }
        Ok(Ok(validated)) => validated,
    };

    match decision.as_deref() {
        Some("deny") => redirect_error_response(
            StatusCode::SEE_OTHER,
            &validated.redirect_uri,
            "access_denied",
            raw.state.as_deref(),
            &issuer,
        )
        .unwrap_or_else(|| html_error_response(StatusCode::BAD_REQUEST, INVALID_REQUEST_MESSAGE)),
        Some("approve") => {
            match state
                .auth
                .oauth
                .issue_code(&session.identity, &validated, Utc::now())
                .await
            {
                Ok(code) => {
                    let mut pairs = vec![("code".to_string(), code)];
                    if let Some(state_value) = raw.state.as_deref() {
                        pairs.push(("state".to_string(), state_value.to_string()));
                    }
                    pairs.push(("iss".to_string(), issuer.clone()));
                    build_redirect_response(StatusCode::SEE_OTHER, &validated.redirect_uri, &pairs)
                        .unwrap_or_else(|| {
                            html_error_response(StatusCode::BAD_REQUEST, INVALID_REQUEST_MESSAGE)
                        })
                }
                Err(error) => {
                    tracing::error!(
                        error_variant = %auth_error_variant(&error),
                        "oauth authorize issue_code failed"
                    );
                    html_error_response(StatusCode::INTERNAL_SERVER_ERROR, "Something went wrong")
                }
            }
        }
        _ => html_error_response(StatusCode::BAD_REQUEST, INVALID_REQUEST_MESSAGE),
    }
}

// ─── Token ────────────────────────────────────────────────────

async fn token_post(State(state): State<AppState>, headers: HeaderMap, body: Bytes) -> Response {
    if !state.auth.oauth.enabled() {
        return plain_not_found();
    }

    if !is_form_urlencoded(&headers) {
        return token_error_response(&OAuthTokenError::InvalidRequest);
    }
    let request = match parse_token_request_body(&body) {
        Ok(request) => request,
        Err(()) => return token_error_response(&OAuthTokenError::InvalidRequest),
    };

    match state.auth.oauth.exchange_code(&request, Utc::now()).await {
        Ok(response) => token_json_response(
            StatusCode::OK,
            serde_json::json!({
                "access_token": response.access_token,
                "token_type": "Bearer",
                "scope": response.scope.as_str(),
            }),
        ),
        Err(error) => token_error_response(&error),
    }
}

fn token_error_parts(error: &OAuthTokenError) -> (StatusCode, &'static str, &'static str) {
    match error {
        OAuthTokenError::InvalidRequest => (
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "The request is invalid",
        ),
        OAuthTokenError::InvalidGrant => (
            StatusCode::BAD_REQUEST,
            "invalid_grant",
            "The authorization grant is invalid or expired",
        ),
        OAuthTokenError::UnsupportedGrantType => (
            StatusCode::BAD_REQUEST,
            "unsupported_grant_type",
            "The grant type is not supported",
        ),
        OAuthTokenError::InvalidTarget => (
            StatusCode::BAD_REQUEST,
            "invalid_target",
            "The requested resource is invalid",
        ),
        OAuthTokenError::TemporarilyUnavailable => (
            StatusCode::SERVICE_UNAVAILABLE,
            "temporarily_unavailable",
            "Revoke an unused API key in CalCo Settings and try again",
        ),
        OAuthTokenError::ServerError => (
            StatusCode::INTERNAL_SERVER_ERROR,
            "server_error",
            "The server encountered an error",
        ),
    }
}

fn token_error_response(error: &OAuthTokenError) -> Response {
    let (status, code, description) = token_error_parts(error);
    tracing::warn!(error_variant = %code, "oauth token request failed");
    token_json_response(
        status,
        serde_json::json!({
            "error": code,
            "error_description": description,
        }),
    )
}

// ─── Session resolution ───────────────────────────────────────

enum OauthSession {
    Valid(SessionUser),
    AbsentOrInvalid,
    Forbidden,
}

async fn resolve_oauth_session(state: &AppState, headers: &HeaderMap) -> OauthSession {
    let Some(token) =
        extract_session_token_from_headers(headers, &state.auth.cookie_config.cookie_name)
    else {
        return OauthSession::AbsentOrInvalid;
    };
    match state.auth.sessions.get_session(&token).await {
        Ok(result) => {
            if result.identity.role != IdentityRole::User {
                return OauthSession::Forbidden;
            }
            let Some(profile) = result.profile else {
                return OauthSession::Forbidden;
            };
            OauthSession::Valid(SessionUser {
                identity: result.identity,
                profile,
            })
        }
        Err(error) => {
            tracing::debug!(
                error_variant = %auth_error_variant(&error),
                "oauth session resolution failed"
            );
            OauthSession::AbsentOrInvalid
        }
    }
}

fn extract_session_token_from_headers(headers: &HeaderMap, cookie_name: &str) -> Option<String> {
    let cookie_header = headers
        .get(header::COOKIE)
        .and_then(|value| value.to_str().ok())?;
    for pair in cookie_header.split(';') {
        let pair = pair.trim();
        if let Some(value) = pair.strip_prefix(&format!("{cookie_name}=")) {
            return Some(value.to_string());
        }
    }
    None
}

// ─── CSRF / content type ──────────────────────────────────────

fn csrf_headers_allowed(headers: &HeaderMap, issuer: &str) -> bool {
    let mut origins = headers.get_all(header::ORIGIN).iter();
    if let Some(origin) = origins.next() {
        if origins.next().is_some() {
            return false;
        }
        match origin.to_str() {
            Ok(value) if value == issuer => {}
            _ => return false,
        }
    }

    let mut fetch_site = headers.get_all("sec-fetch-site").iter();
    if let Some(value) = fetch_site.next() {
        if fetch_site.next().is_some() {
            return false;
        }
        match value.to_str() {
            Ok("same-origin") => {}
            _ => return false,
        }
    }

    true
}

fn is_form_urlencoded(headers: &HeaderMap) -> bool {
    let mut values = headers.get_all(header::CONTENT_TYPE).iter();
    let Some(value) = values.next() else {
        return false;
    };
    if values.next().is_some() {
        return false;
    }
    let Ok(value) = value.to_str() else {
        return false;
    };
    let media_type = value.split(';').next().unwrap_or_default().trim();
    media_type.eq_ignore_ascii_case("application/x-www-form-urlencoded")
}

// ─── Form / query parsing ─────────────────────────────────────

#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct AuthorizeQueryParams {
    response_type: Option<String>,
    client_id: Option<String>,
    redirect_uri: Option<String>,
    code_challenge: Option<String>,
    code_challenge_method: Option<String>,
    state: Option<String>,
    scope: Option<String>,
    resource: Option<String>,
}

fn parse_authorize_query(query: Option<&str>) -> Result<RawAuthorizeParams, ()> {
    let pairs = parse_urlencoded_pairs(query.unwrap_or_default())?;
    extract_raw_authorize(&pairs)
}

fn parse_authorize_post_body(body: &[u8]) -> Result<(RawAuthorizeParams, Option<String>), ()> {
    let text = std::str::from_utf8(body).map_err(|_| ())?;
    let pairs = parse_urlencoded_pairs(text)?;
    let raw = extract_raw_authorize(&pairs)?;
    let decision = get_field(&pairs, "decision")?;
    Ok((raw, decision))
}

fn parse_token_request_body(body: &[u8]) -> Result<TokenRequest, ()> {
    let text = std::str::from_utf8(body).map_err(|_| ())?;
    let pairs = parse_urlencoded_pairs(text)?;
    extract_token_request(&pairs)
}

fn extract_raw_authorize(pairs: &[(String, String)]) -> Result<RawAuthorizeParams, ()> {
    let params = AuthorizeQueryParams {
        response_type: get_field(pairs, "response_type")?,
        client_id: get_field(pairs, "client_id")?,
        redirect_uri: get_field(pairs, "redirect_uri")?,
        code_challenge: get_field(pairs, "code_challenge")?,
        code_challenge_method: get_field(pairs, "code_challenge_method")?,
        state: get_field(pairs, "state")?,
        scope: get_field(pairs, "scope")?,
        resource: get_field(pairs, "resource")?,
    };
    Ok(RawAuthorizeParams {
        response_type: params.response_type,
        client_id: params.client_id,
        redirect_uri: params.redirect_uri,
        code_challenge: params.code_challenge,
        code_challenge_method: params.code_challenge_method,
        state: params.state,
        scope: params.scope,
        resource: params.resource,
    })
}

fn extract_token_request(pairs: &[(String, String)]) -> Result<TokenRequest, ()> {
    Ok(TokenRequest {
        grant_type: get_field(pairs, "grant_type")?,
        code: get_field(pairs, "code")?,
        redirect_uri: get_field(pairs, "redirect_uri")?,
        client_id: get_field(pairs, "client_id")?,
        code_verifier: get_field(pairs, "code_verifier")?,
        resource: get_field(pairs, "resource")?,
    })
}

fn get_field(pairs: &[(String, String)], name: &str) -> Result<Option<String>, ()> {
    let mut found: Option<String> = None;
    for (key, value) in pairs {
        if key == name {
            if found.is_some() {
                return Err(());
            }
            found = Some(value.clone());
        }
    }
    Ok(found)
}

fn parse_urlencoded_pairs(input: &str) -> Result<Vec<(String, String)>, ()> {
    if input.is_empty() {
        return Ok(Vec::new());
    }
    let mut pairs = Vec::new();
    for segment in input.split('&') {
        if segment.is_empty() {
            return Err(());
        }
        let (raw_key, raw_value) = match segment.split_once('=') {
            Some((key, value)) => (key, value),
            None => (segment, ""),
        };
        let key = decode_form_component(raw_key)?;
        let value = decode_form_component(raw_value)?;
        pairs.push((key, value));
    }
    Ok(pairs)
}

fn decode_form_component(input: &str) -> Result<String, ()> {
    let bytes = input.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b'+' => {
                decoded.push(b' ');
                index += 1;
            }
            b'%' => {
                if index + 2 >= bytes.len() {
                    return Err(());
                }
                let high = hex_value(bytes[index + 1])?;
                let low = hex_value(bytes[index + 2])?;
                decoded.push((high << 4) | low);
                index += 3;
            }
            byte => {
                decoded.push(byte);
                index += 1;
            }
        }
    }
    String::from_utf8(decoded).map_err(|_| ())
}

fn hex_value(byte: u8) -> Result<u8, ()> {
    match byte {
        b'0'..=b'9' => Ok(byte - b'0'),
        b'a'..=b'f' => Ok(byte - b'a' + 10),
        b'A'..=b'F' => Ok(byte - b'A' + 10),
        _ => Err(()),
    }
}

// ─── Redirects ────────────────────────────────────────────────

fn build_redirect_url(redirect_uri: &str, pairs: &[(String, String)]) -> Option<String> {
    let mut url = url::Url::parse(redirect_uri).ok()?;
    url.set_fragment(None);
    {
        let mut query_pairs = url.query_pairs_mut();
        for (key, value) in pairs {
            query_pairs.append_pair(key, value);
        }
    }
    Some(url.to_string())
}

fn build_redirect_response(
    status: StatusCode,
    redirect_uri: &str,
    pairs: &[(String, String)],
) -> Option<Response> {
    let location = build_redirect_url(redirect_uri, pairs)?;
    let location = HeaderValue::from_str(&location).ok()?;
    Response::builder()
        .status(status)
        .header(header::LOCATION, location)
        .header(header::CACHE_CONTROL, "no-store")
        .header(HeaderName::from_static("referrer-policy"), "no-referrer")
        .body(axum::body::Body::empty())
        .ok()
}

fn redirect_error_response(
    status: StatusCode,
    redirect_uri: &str,
    error: &str,
    state_value: Option<&str>,
    issuer: &str,
) -> Option<Response> {
    let mut pairs = vec![("error".to_string(), error.to_string())];
    if let Some(state_value) = state_value {
        pairs.push(("state".to_string(), state_value.to_string()));
    }
    pairs.push(("iss".to_string(), issuer.to_string()));
    build_redirect_response(status, redirect_uri, &pairs)
}

fn login_redirect_response(original_path_and_query: &str) -> Response {
    let location = build_login_return_location(original_path_and_query);
    Response::builder()
        .status(StatusCode::FOUND)
        .header(header::LOCATION, location)
        .header(header::CACHE_CONTROL, "no-store")
        .header(HeaderName::from_static("referrer-policy"), "no-referrer")
        .body(axum::body::Body::empty())
        .unwrap_or_else(|_| plain_not_found())
}

fn build_login_return_location(original_path_and_query: &str) -> String {
    format!(
        "/login?return={}",
        percent_encode_component(original_path_and_query)
    )
}

fn percent_encode_component(value: &str) -> String {
    let mut encoded = String::with_capacity(value.len());
    for byte in value.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                encoded.push(byte as char);
            }
            _ => {
                encoded.push_str(&format!("%{byte:02X}"));
            }
        }
    }
    encoded
}

// ─── HTML pages / headers ─────────────────────────────────────

fn escape_html(input: &str) -> String {
    let mut escaped = String::with_capacity(input.len());
    for ch in input.chars() {
        match ch {
            '&' => escaped.push_str("&amp;"),
            '<' => escaped.push_str("&lt;"),
            '>' => escaped.push_str("&gt;"),
            '"' => escaped.push_str("&quot;"),
            '\'' => escaped.push_str("&#x27;"),
            _ => escaped.push(ch),
        }
    }
    escaped
}

fn html_security_headers() -> [(HeaderName, HeaderValue); 5] {
    [
        (
            HeaderName::from_static("content-security-policy"),
            HeaderValue::from_static(CONTENT_SECURITY_POLICY),
        ),
        (
            HeaderName::from_static("x-frame-options"),
            HeaderValue::from_static("DENY"),
        ),
        // NOT `no-referrer`: browsers serialise the `Origin` of a form POST as
        // `null` when the document's referrer policy is `no-referrer`, which
        // makes the consent form's own CSRF check (Origin must equal the
        // issuer) reject a legitimate approval. `same-origin` keeps `Origin`
        // intact for the same-origin POST and still sends no referrer to the
        // client's loopback callback.
        (
            HeaderName::from_static("referrer-policy"),
            HeaderValue::from_static("same-origin"),
        ),
        (header::CACHE_CONTROL, HeaderValue::from_static("no-store")),
        (
            header::CONTENT_TYPE,
            HeaderValue::from_static("text/html; charset=utf-8"),
        ),
    ]
}

fn html_response(status: StatusCode, html: String) -> Response {
    let mut response = (status, html).into_response();
    for (name, value) in html_security_headers() {
        response.headers_mut().insert(name, value);
    }
    response
}

fn html_error_response(status: StatusCode, message: &str) -> Response {
    html_response(status, html_error_page_html(message))
}

fn html_error_page_html(message: &str) -> String {
    let mut page = String::from(
        "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n\
         <title>Sign-in problem</title>\n\
         <style>body{font-family:system-ui,sans-serif;margin:2rem auto;max-width:32rem;padding:0 1rem;line-height:1.5}</style>\n\
         </head>\n<body>\n<h1>Sign-in problem</h1>\n",
    );
    page.push_str(&format!("<p>{}</p>\n", escape_html(message)));
    page.push_str("</body>\n</html>\n");
    page
}

fn consent_page_html(
    validated: &ValidatedAuthorization,
    raw: &RawAuthorizeParams,
    username: &str,
) -> String {
    let client_name = escape_html(&validated.client_name);
    let client_id = escape_html(&validated.client_id);
    let client_host = escape_html(&client_id_host(&validated.client_id));
    let redirect_uri = escape_html(&validated.redirect_uri);
    let redirect_host = escape_html(&redirect_target_host(&validated.redirect_uri));
    let username = escape_html(username);
    let grant_text = match validated.scope {
        ApiKeyScope::Read => "read-only access",
        ApiKeyScope::ReadWrite => "read and write access",
    };

    let fields: [(&str, &Option<String>); 8] = [
        ("response_type", &raw.response_type),
        ("client_id", &raw.client_id),
        ("redirect_uri", &raw.redirect_uri),
        ("code_challenge", &raw.code_challenge),
        ("code_challenge_method", &raw.code_challenge_method),
        ("state", &raw.state),
        ("scope", &raw.scope),
        ("resource", &raw.resource),
    ];
    let mut hidden_inputs = String::new();
    for (name, value) in fields {
        if let Some(value) = value {
            hidden_inputs.push_str(&format!(
                "<input type=\"hidden\" name=\"{}\" value=\"{}\">\n",
                escape_html(name),
                escape_html(value)
            ));
        }
    }

    let mut page = String::from(
        "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n\
         <title>Authorize sign-in</title>\n\
         <style>body{font-family:system-ui,sans-serif;margin:2rem auto;max-width:32rem;padding:0 1rem;line-height:1.5}button{margin-right:.5rem}</style>\n\
         </head>\n<body>\n",
    );
    page.push_str(&format!("<h1>Authorize {client_host}</h1>\n"));
    page.push_str(&format!(
        "<p><strong>\"{client_name}\"</strong> ({client_host}) is requesting access to CalCo.</p>\n"
    ));
    page.push_str(&format!("<p>Client ID: <code>{client_id}</code></p>\n"));
    page.push_str(&format!(
        "<p>Redirect URI: <code>{redirect_uri}</code></p>\n"
    ));
    page.push_str(&format!("<p>You are signed in as {username}.</p>\n"));
    page.push_str(&format!(
        "<p>This application will have {grant_text} to your CalCo data.</p>\n"
    ));
    page.push_str(&format!(
        "<p>After you reply, you will be redirected to {redirect_host}.</p>\n"
    ));
    page.push_str(
        "<p>Only approve if you just started this connection from that application on your own computer.</p>\n",
    );
    page.push_str("<form method=\"post\" action=\"/api/oauth/authorize\">\n");
    page.push_str(&hidden_inputs);
    page.push_str("<button type=\"submit\" name=\"decision\" value=\"approve\">Approve</button>\n");
    page.push_str("<button type=\"submit\" name=\"decision\" value=\"deny\">Deny</button>\n");
    page.push_str("</form>\n</body>\n</html>\n");
    page
}

fn client_id_host(client_id: &str) -> String {
    if let Ok(url) = url::Url::parse(client_id)
        && let Some(host) = url.host_str()
    {
        return host.to_string();
    }
    raw_authority(client_id)
}

fn redirect_target_host(redirect_uri: &str) -> String {
    if let Ok(url) = url::Url::parse(redirect_uri)
        && let Some(host) = url.host()
    {
        let host_part = match host {
            url::Host::Ipv6(ip) => format!("[{ip}]"),
            _ => url.host_str().unwrap_or_default().to_string(),
        };
        return match url.port() {
            Some(port) => format!("{host_part}:{port}"),
            None => host_part,
        };
    }
    raw_authority(redirect_uri)
}

fn raw_authority(uri: &str) -> String {
    let Some((_, rest)) = uri.split_once("://") else {
        return String::new();
    };
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    rest[..end].to_string()
}

// ─── Shared responses / variants ──────────────────────────────

fn plain_not_found() -> Response {
    StatusCode::NOT_FOUND.into_response()
}

fn oauth_json_response(status: StatusCode, value: serde_json::Value) -> Response {
    let mut response = (status, Json(value)).into_response();
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

fn token_json_response(status: StatusCode, value: serde_json::Value) -> Response {
    let mut response = oauth_json_response(status, value);
    response.headers_mut().insert(
        HeaderName::from_static("pragma"),
        HeaderValue::from_static("no-cache"),
    );
    response
}

fn authorize_outer_error_response(error: OAuthAuthorizeError) -> Response {
    tracing::warn!(
        error_variant = %oauth_authorize_error_variant(&error),
        "oauth authorize validation failed"
    );
    match error {
        OAuthAuthorizeError::InvalidClient | OAuthAuthorizeError::InvalidRedirectUri => {
            html_error_response(StatusCode::BAD_REQUEST, INVALID_REQUEST_MESSAGE)
        }
        OAuthAuthorizeError::ClientMetadataUnavailable => {
            html_error_response(StatusCode::BAD_GATEWAY, VERIFY_APPLICATION_MESSAGE)
        }
        OAuthAuthorizeError::Disabled => plain_not_found(),
    }
}

fn oauth_authorize_error_variant(error: &OAuthAuthorizeError) -> &'static str {
    match error {
        OAuthAuthorizeError::InvalidClient => "invalid_client",
        OAuthAuthorizeError::InvalidRedirectUri => "invalid_redirect_uri",
        OAuthAuthorizeError::ClientMetadataUnavailable => "client_metadata_unavailable",
        OAuthAuthorizeError::Disabled => "oauth_disabled",
    }
}

fn oauth_redirect_error_code(error: &OAuthRedirectError) -> &'static str {
    match error {
        OAuthRedirectError::InvalidRequest => "invalid_request",
        OAuthRedirectError::InvalidScope => "invalid_scope",
        OAuthRedirectError::InvalidTarget => "invalid_target",
        OAuthRedirectError::AccessDenied => "access_denied",
        OAuthRedirectError::UnsupportedResponseType => "unsupported_response_type",
    }
}

fn auth_error_variant(error: &AuthError) -> &'static str {
    match error {
        AuthError::InvalidCredentials => "invalid_credentials",
        AuthError::InvalidPassword => "invalid_password",
        AuthError::IdentityDisabled => "identity_disabled",
        AuthError::IdentityNotFound => "identity_not_found",
        AuthError::SessionNotFound => "session_not_found",
        AuthError::SessionExpired => "session_expired",
        AuthError::SessionRevoked => "session_revoked",
        AuthError::AdminAlreadyExists => "admin_already_exists",
        AuthError::UsernameTaken => "username_taken",
        AuthError::Unauthorized => "unauthorized",
        AuthError::InvalidApiKey => "invalid_api_key",
        AuthError::ApiKeyExpired => "api_key_expired",
        AuthError::ApiKeyRevoked => "api_key_revoked",
        AuthError::ApiKeyNotFound => "api_key_not_found",
        AuthError::ApiKeyLimitReached => "api_key_limit_reached",
        AuthError::InvalidApiKeyName => "invalid_api_key_name",
        AuthError::InvalidApiKeyScope => "invalid_api_key_scope",
        AuthError::InvalidApiKeyExpiry => "invalid_api_key_expiry",
        AuthError::InsufficientScope => "insufficient_scope",
        AuthError::Database(_) => "database",
        AuthError::CredentialProcessingFailed => "credential_processing_failed",
        AuthError::Internal(_) => "internal",
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use super::*;

    #[test]
    fn escape_html_table() {
        let cases: &[(&str, &str)] = &[
            ("", ""),
            ("plain text", "plain text"),
            ("a & b", "a &amp; b"),
            ("a>b", "a&gt;b"),
            ("<tag>", "&lt;tag&gt;"),
            (
                "<script>alert(1)</script>\"'&",
                "&lt;script&gt;alert(1)&lt;/script&gt;&quot;&#x27;&amp;",
            ),
            (
                "'single' \"double\"",
                "&#x27;single&#x27; &quot;double&quot;",
            ),
        ];
        for (raw, expected) in cases {
            assert_eq!(escape_html(raw), *expected, "raw={raw:?}");
        }
    }

    #[test]
    fn percent_encode_component_table() {
        let cases: &[(&str, &str)] = &[
            ("", ""),
            ("ABCabc019-._~", "ABCabc019-._~"),
            ("a b", "a%20b"),
            ("?", "%3F"),
            ("&", "%26"),
            ("=", "%3D"),
            ("/", "%2F"),
            ("%", "%25"),
            ("?&=/% ", "%3F%26%3D%2F%25%20"),
            ("+", "%2B"),
            ("*", "%2A"),
            ("café", "caf%C3%A9"),
            ("日本", "%E6%97%A5%E6%9C%AC"),
        ];
        for (raw, expected) in cases {
            assert_eq!(percent_encode_component(raw), *expected, "raw={raw:?}");
        }
    }

    #[test]
    fn login_return_builder_percent_encodes_path_and_query() {
        assert_eq!(
            build_login_return_location("/api/oauth/authorize?response_type=code&state=a b"),
            "/login?return=%2Fapi%2Foauth%2Fauthorize%3Fresponse_type%3Dcode%26state%3Da%20b"
        );
        assert_eq!(
            build_login_return_location("/api/oauth/authorize"),
            "/login?return=%2Fapi%2Foauth%2Fauthorize"
        );
    }

    #[test]
    fn redirect_url_builder_preserves_query_encodes_state_and_iss_and_drops_fragment() {
        let pairs = vec![
            ("code".to_string(), "abc123".to_string()),
            ("state".to_string(), "a&b=c d%".to_string()),
            ("iss".to_string(), "https://calco.example.com".to_string()),
        ];
        let location = build_redirect_url(
            "http://127.0.0.1:19876/callback?existing=1&keep=a%20b#frag",
            &pairs,
        )
        .expect("redirect url");
        assert!(!location.contains('#'), "location={location}");
        assert!(location.contains("existing=1"), "location={location}");

        let parsed = url::Url::parse(&location).expect("parsed location");
        assert_eq!(parsed.fragment(), None);
        let query: HashMap<String, String> = parsed.query_pairs().into_owned().collect();
        assert_eq!(query.get("existing").map(String::as_str), Some("1"));
        assert_eq!(query.get("keep").map(String::as_str), Some("a b"));
        assert_eq!(query.get("code").map(String::as_str), Some("abc123"));
        assert_eq!(query.get("state").map(String::as_str), Some("a&b=c d%"));
        assert_eq!(
            query.get("iss").map(String::as_str),
            Some("https://calco.example.com")
        );
    }

    #[test]
    fn token_error_mapping_table() {
        let cases: &[(OAuthTokenError, StatusCode, &str)] = &[
            (
                OAuthTokenError::InvalidRequest,
                StatusCode::BAD_REQUEST,
                "invalid_request",
            ),
            (
                OAuthTokenError::InvalidGrant,
                StatusCode::BAD_REQUEST,
                "invalid_grant",
            ),
            (
                OAuthTokenError::UnsupportedGrantType,
                StatusCode::BAD_REQUEST,
                "unsupported_grant_type",
            ),
            (
                OAuthTokenError::InvalidTarget,
                StatusCode::BAD_REQUEST,
                "invalid_target",
            ),
            (
                OAuthTokenError::TemporarilyUnavailable,
                StatusCode::SERVICE_UNAVAILABLE,
                "temporarily_unavailable",
            ),
            (
                OAuthTokenError::ServerError,
                StatusCode::INTERNAL_SERVER_ERROR,
                "server_error",
            ),
        ];
        for (error, expected_status, expected_code) in cases {
            let (status, code, description) = token_error_parts(error);
            assert_eq!(status, *expected_status, "error={error:?}");
            assert_eq!(code, *expected_code, "error={error:?}");
            assert!(!description.is_empty(), "error={error:?}");
            if *error == OAuthTokenError::TemporarilyUnavailable {
                assert!(
                    description
                        .to_ascii_lowercase()
                        .contains("revoke an unused api key in calco settings"),
                    "description={description}"
                );
            }
        }
    }

    #[test]
    fn html_security_headers_helper_has_exact_values() {
        assert_eq!(
            CONTENT_SECURITY_POLICY,
            "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'"
        );
        let headers = html_security_headers();
        let get = |name: &str| {
            headers
                .iter()
                .find(|(header_name, _)| header_name.as_str() == name)
                .map(|(_, value)| value.to_str().expect("header value"))
                .unwrap_or_else(|| panic!("missing header {name}"))
        };
        assert_eq!(get("content-security-policy"), CONTENT_SECURITY_POLICY);
        assert_eq!(get("x-frame-options"), "DENY");
        assert_eq!(get("referrer-policy"), "same-origin");
        assert_eq!(get("cache-control"), "no-store");
        assert_eq!(get("content-type"), "text/html; charset=utf-8");

        let response = html_error_response(StatusCode::BAD_REQUEST, INVALID_REQUEST_MESSAGE);
        assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        assert_eq!(
            response
                .headers()
                .get("content-security-policy")
                .map(|value| value.to_str().expect("csp")),
            Some(CONTENT_SECURITY_POLICY)
        );
        assert_eq!(
            response
                .headers()
                .get("content-type")
                .map(|value| value.to_str().expect("content type")),
            Some("text/html; charset=utf-8")
        );
    }

    #[test]
    fn consent_page_escapes_malicious_client_name_and_redirect_host() {
        let validated = ValidatedAuthorization {
            client_id: "https://opencode.ai/client.json".to_string(),
            client_name: "<img src=x onerror=alert(1)>".to_string(),
            redirect_uri: "http://\"<script>alert(1)\"'&@evil.example/callback".to_string(),
            code_challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM".to_string(),
            scope: ApiKeyScope::ReadWrite,
            resource: None,
        };
        let raw = RawAuthorizeParams {
            response_type: Some("code".to_string()),
            client_id: Some(validated.client_id.clone()),
            redirect_uri: Some(validated.redirect_uri.clone()),
            code_challenge: Some(validated.code_challenge.clone()),
            code_challenge_method: Some("S256".to_string()),
            state: Some("a\"b".to_string()),
            scope: None,
            resource: None,
        };

        let page = consent_page_html(&validated, &raw, "user\"<script>");

        assert!(
            page.contains("&lt;img src=x onerror=alert(1)&gt;"),
            "page={page}"
        );
        assert!(
            page.contains("&quot;&lt;script&gt;alert(1)&quot;&#x27;&amp;@evil.example"),
            "page={page}"
        );
        assert!(page.contains("user&quot;&lt;script&gt;"), "page={page}");
        assert!(page.contains("value=\"a&quot;b\""), "page={page}");
        assert!(!page.contains("<img src=x"), "page={page}");
        assert!(!page.contains("<script>"), "page={page}");
        assert!(page.contains("read and write access"), "page={page}");
        assert!(page.contains("opencode.ai"), "page={page}");
        assert!(
            page.contains(
                "<button type=\"submit\" name=\"decision\" value=\"approve\">Approve</button>"
            ),
            "page={page}"
        );
        assert!(
            page.contains("<button type=\"submit\" name=\"decision\" value=\"deny\">Deny</button>"),
            "page={page}"
        );
        assert!(
            page.contains("<form method=\"post\" action=\"/api/oauth/authorize\">"),
            "page={page}"
        );
    }

    #[test]
    fn consent_page_read_scope_grant_text() {
        let validated = ValidatedAuthorization {
            client_id: "https://opencode.ai/client.json".to_string(),
            client_name: "OpenCode".to_string(),
            redirect_uri: "http://127.0.0.1:19876/callback".to_string(),
            code_challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM".to_string(),
            scope: ApiKeyScope::Read,
            resource: None,
        };
        let raw = RawAuthorizeParams {
            response_type: Some("code".to_string()),
            client_id: Some(validated.client_id.clone()),
            redirect_uri: Some(validated.redirect_uri.clone()),
            code_challenge: Some(validated.code_challenge.clone()),
            code_challenge_method: Some("S256".to_string()),
            state: None,
            scope: Some("read".to_string()),
            resource: None,
        };
        let page = consent_page_html(&validated, &raw, "alice");
        assert!(page.contains("read-only access"), "page={page}");
        assert!(page.contains("127.0.0.1:19876"), "page={page}");
        assert!(page.contains("alice"), "page={page}");
    }

    #[test]
    fn consent_page_heading_uses_client_id_host_and_shows_full_urls_in_code() {
        for spoofed_name in ["<script>alert(1)</script>", "opencode.ai — Official"] {
            let validated = ValidatedAuthorization {
                client_id: "https://opencode.ai/oauth/opencode/client.json".to_string(),
                client_name: spoofed_name.to_string(),
                redirect_uri: "http://127.0.0.1:19876/callback".to_string(),
                code_challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM".to_string(),
                scope: ApiKeyScope::ReadWrite,
                resource: None,
            };
            let raw = RawAuthorizeParams {
                response_type: Some("code".to_string()),
                client_id: Some(validated.client_id.clone()),
                redirect_uri: Some(validated.redirect_uri.clone()),
                code_challenge: Some(validated.code_challenge.clone()),
                code_challenge_method: Some("S256".to_string()),
                state: None,
                scope: None,
                resource: None,
            };
            let page = consent_page_html(&validated, &raw, "alice");
            // Heading is derived from the client_id host, never from the
            // document-controlled client_name.
            assert!(
                page.contains("<h1>Authorize opencode.ai</h1>"),
                "spoofed_name={spoofed_name:?} page={page}"
            );
            assert!(
                !page.contains(&format!("<h1>Authorize {spoofed_name}</h1>")),
                "heading must not use client_name: page={page}"
            );
            assert!(
                page.contains("<code>https://opencode.ai/oauth/opencode/client.json</code>"),
                "full client_id in <code> missing: page={page}"
            );
            assert!(
                page.contains("<code>http://127.0.0.1:19876/callback</code>"),
                "full redirect_uri in <code> missing: page={page}"
            );
            assert!(
                page.contains(
                    "Only approve if you just started this connection from that application on your own computer."
                ),
                "warning sentence missing: page={page}"
            );
        }
    }

    #[test]
    fn consent_page_escapes_full_redirect_uri_and_client_id_in_code() {
        let validated = ValidatedAuthorization {
            client_id: "https://opencode.ai/client.json".to_string(),
            client_name: "OpenCode".to_string(),
            redirect_uri: "https://opencode.ai/\"><script>alert(1)</script>".to_string(),
            code_challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM".to_string(),
            scope: ApiKeyScope::ReadWrite,
            resource: None,
        };
        let raw = RawAuthorizeParams {
            response_type: Some("code".to_string()),
            client_id: Some(validated.client_id.clone()),
            redirect_uri: Some(validated.redirect_uri.clone()),
            code_challenge: Some(validated.code_challenge.clone()),
            code_challenge_method: Some("S256".to_string()),
            state: None,
            scope: None,
            resource: None,
        };
        let page = consent_page_html(&validated, &raw, "alice");
        assert!(
            page.contains(
                "<code>https://opencode.ai/&quot;&gt;&lt;script&gt;alert(1)&lt;/script&gt;</code>"
            ),
            "escaped redirect_uri in <code> missing: page={page}"
        );
        assert!(
            !page.contains("<code>https://opencode.ai/\"><script>"),
            "raw hostile redirect_uri leaked into <code>: page={page}"
        );
        assert!(
            !page.contains("<script>"),
            "raw script tag leaked: page={page}"
        );
    }

    #[test]
    fn authorize_query_rejects_duplicates_and_bad_percent_encoding() {
        assert!(parse_authorize_query(Some("client_id=a&client_id=b")).is_err());
        assert!(parse_authorize_query(Some("client_id=%zz")).is_err());
        assert!(parse_authorize_query(Some("client_id=%2")).is_err());
        let parsed = parse_authorize_query(Some(
            "response_type=code&client_id=https%3A%2F%2Fopencode.ai%2Fclient.json&state=a+b",
        ))
        .expect("valid query");
        assert_eq!(parsed.response_type.as_deref(), Some("code"));
        assert_eq!(
            parsed.client_id.as_deref(),
            Some("https://opencode.ai/client.json")
        );
        assert_eq!(parsed.state.as_deref(), Some("a b"));
    }

    #[test]
    fn csrf_headers_allow_absent_or_matching_and_reject_cross_site() {
        let issuer = "http://localhost:3913";

        let absent = HeaderMap::new();
        assert!(csrf_headers_allowed(&absent, issuer));

        let mut matching = HeaderMap::new();
        matching.insert(
            header::ORIGIN,
            HeaderValue::from_static("http://localhost:3913"),
        );
        matching.insert(
            HeaderName::from_static("sec-fetch-site"),
            HeaderValue::from_static("same-origin"),
        );
        assert!(csrf_headers_allowed(&matching, issuer));

        let mut cross_origin = HeaderMap::new();
        cross_origin.insert(
            header::ORIGIN,
            HeaderValue::from_static("https://evil.example.com"),
        );
        assert!(!csrf_headers_allowed(&cross_origin, issuer));

        let mut cross_site = HeaderMap::new();
        cross_site.insert(
            HeaderName::from_static("sec-fetch-site"),
            HeaderValue::from_static("cross-site"),
        );
        assert!(!csrf_headers_allowed(&cross_site, issuer));
    }
}
