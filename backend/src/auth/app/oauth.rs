use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use chrono::{DateTime, Duration, Utc};

use super::ApiKeyService;
use crate::auth::domain::*;

#[derive(Debug, Clone, Default)]
pub struct OAuthSettings {
    pub public_base_url: Option<String>,
    pub client_metadata_hosts: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RawAuthorizeParams {
    pub response_type: Option<String>,
    pub client_id: Option<String>,
    pub redirect_uri: Option<String>,
    pub code_challenge: Option<String>,
    pub code_challenge_method: Option<String>,
    pub state: Option<String>,
    pub scope: Option<String>,
    pub resource: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TokenRequest {
    pub grant_type: Option<String>,
    pub code: Option<String>,
    pub redirect_uri: Option<String>,
    pub client_id: Option<String>,
    pub code_verifier: Option<String>,
    pub resource: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TokenResponse {
    pub access_token: String,
    pub scope: ApiKeyScope,
}

const CLIENT_METADATA_CACHE_MAX_ENTRIES: usize = 64;
const CLIENT_METADATA_CACHE_TTL: std::time::Duration = std::time::Duration::from_secs(300);
const IDEMPOTENT_RETRY_ATTEMPTS: u32 = 3;
const IDEMPOTENT_RETRY_BACKOFF_BASE: std::time::Duration = std::time::Duration::from_millis(20);

struct CachedClientMetadata {
    metadata: ClientMetadata,
    inserted_at: Instant,
    seq: u64,
}

#[derive(Default)]
struct ClientMetadataCacheState {
    entries: HashMap<String, CachedClientMetadata>,
    next_seq: u64,
}

#[derive(Clone)]
pub struct OAuthService {
    settings: OAuthSettings,
    code_repo: Arc<dyn OAuthCodeRepo>,
    client_metadata_fetcher: Arc<dyn ClientMetadataFetcher>,
    api_keys: ApiKeyService,
    identity_repo: Arc<dyn IdentityRepo>,
    metadata_cache: Arc<Mutex<ClientMetadataCacheState>>,
    metadata_cache_ttl: std::time::Duration,
    retry_backoff_base: std::time::Duration,
}

impl OAuthService {
    pub fn new(
        settings: OAuthSettings,
        code_repo: Arc<dyn OAuthCodeRepo>,
        client_metadata_fetcher: Arc<dyn ClientMetadataFetcher>,
        api_keys: ApiKeyService,
        identity_repo: Arc<dyn IdentityRepo>,
    ) -> Self {
        Self {
            settings,
            code_repo,
            client_metadata_fetcher,
            api_keys,
            identity_repo,
            metadata_cache: Arc::new(Mutex::new(ClientMetadataCacheState::default())),
            metadata_cache_ttl: CLIENT_METADATA_CACHE_TTL,
            retry_backoff_base: IDEMPOTENT_RETRY_BACKOFF_BASE,
        }
    }

    pub fn with_client_metadata_fetcher(
        mut self,
        client_metadata_fetcher: Arc<dyn ClientMetadataFetcher>,
    ) -> Self {
        self.client_metadata_fetcher = client_metadata_fetcher;
        self
    }

    pub fn with_cache_ttl(mut self, ttl: std::time::Duration) -> Self {
        self.metadata_cache_ttl = ttl;
        self
    }

    pub fn with_retry_backoff_base(mut self, backoff_base: std::time::Duration) -> Self {
        self.retry_backoff_base = backoff_base;
        self
    }

    /// Retries an idempotent operation up to `IDEMPOTENT_RETRY_ATTEMPTS`
    /// times in total, sleeping `retry_backoff_base * attempt` between
    /// attempts. Unit tests construct the service with a zero backoff.
    async fn retry_idempotent<T, E, F, Fut>(&self, mut operation: F) -> Result<T, E>
    where
        F: FnMut() -> Fut,
        Fut: std::future::Future<Output = Result<T, E>>,
    {
        let mut attempt = 1u32;
        loop {
            match operation().await {
                Ok(value) => return Ok(value),
                Err(error) if attempt >= IDEMPOTENT_RETRY_ATTEMPTS => return Err(error),
                Err(_) => {
                    let backoff = self.retry_backoff_base * attempt;
                    if !backoff.is_zero() {
                        tokio::time::sleep(backoff).await;
                    }
                    attempt += 1;
                }
            }
        }
    }

    fn cached_client_metadata(&self, client_id: &str) -> Option<ClientMetadata> {
        let mut state = self.metadata_cache.lock().ok()?;
        let entry = state.entries.get(client_id)?;
        if entry.inserted_at.elapsed() < self.metadata_cache_ttl {
            Some(entry.metadata.clone())
        } else {
            state.entries.remove(client_id);
            None
        }
    }

    fn cache_client_metadata(&self, metadata: ClientMetadata) {
        let Ok(mut state) = self.metadata_cache.lock() else {
            return;
        };
        if !state.entries.contains_key(&metadata.client_id)
            && state.entries.len() >= CLIENT_METADATA_CACHE_MAX_ENTRIES
            && let Some(oldest) = state
                .entries
                .iter()
                .min_by_key(|(_, entry)| entry.seq)
                .map(|(client_id, _)| client_id.clone())
        {
            state.entries.remove(&oldest);
        }
        let seq = state.next_seq;
        state.next_seq = state.next_seq.wrapping_add(1);
        state.entries.insert(
            metadata.client_id.clone(),
            CachedClientMetadata {
                metadata,
                inserted_at: Instant::now(),
                seq,
            },
        );
    }

    pub fn enabled(&self) -> bool {
        self.settings.public_base_url.is_some()
    }

    pub fn issuer(&self) -> Option<&str> {
        self.settings.public_base_url.as_deref()
    }

    pub fn resource(&self) -> Option<String> {
        self.issuer().map(|base| format!("{base}/api/mcp"))
    }

    pub fn protected_resource_metadata_url(&self) -> Option<String> {
        self.issuer()
            .map(|base| format!("{base}/.well-known/oauth-protected-resource/api/mcp"))
    }

    pub fn authorization_endpoint(&self) -> Option<String> {
        self.issuer()
            .map(|base| format!("{base}/api/oauth/authorize"))
    }

    pub fn token_endpoint(&self) -> Option<String> {
        self.issuer().map(|base| format!("{base}/api/oauth/token"))
    }

    pub async fn validate_authorization(
        &self,
        raw: &RawAuthorizeParams,
    ) -> Result<Result<ValidatedAuthorization, OAuthRedirectError>, OAuthAuthorizeError> {
        if !self.enabled() {
            return Err(OAuthAuthorizeError::Disabled);
        }

        let Some(client_id) = raw.client_id.as_deref() else {
            return Err(OAuthAuthorizeError::InvalidClient);
        };
        let client_url = validate_client_id_url(client_id, &self.settings.client_metadata_hosts)
            .map_err(|_| OAuthAuthorizeError::InvalidClient)?;

        // Validated documents are cached by client_id (TTL, bounded): a
        // POST after the GET therefore sees the same client_name, and repeat
        // validations do not refetch. Only successful parses are cached;
        // the redirect_uri check below still runs on every request against
        // the cached document.
        let metadata = match self.cached_client_metadata(client_id) {
            Some(metadata) => metadata,
            None => {
                let body = self
                    .client_metadata_fetcher
                    .fetch(&client_url)
                    .await
                    .map_err(|_| OAuthAuthorizeError::ClientMetadataUnavailable)?;

                let metadata = parse_client_metadata(client_id, &body)
                    .map_err(|_| OAuthAuthorizeError::InvalidClient)?;
                self.cache_client_metadata(metadata.clone());
                metadata
            }
        };

        let Some(redirect_uri) = raw.redirect_uri.as_deref() else {
            return Err(OAuthAuthorizeError::InvalidRedirectUri);
        };
        if !redirect_uri_allowed(redirect_uri, &metadata.redirect_uris) {
            return Err(OAuthAuthorizeError::InvalidRedirectUri);
        }

        if raw.response_type.as_deref() != Some("code") {
            return Ok(Err(OAuthRedirectError::UnsupportedResponseType));
        }

        if raw.code_challenge_method.as_deref() != Some("S256") {
            return Ok(Err(OAuthRedirectError::InvalidRequest));
        }

        let Some(code_challenge) = raw.code_challenge.as_deref() else {
            return Ok(Err(OAuthRedirectError::InvalidRequest));
        };
        if !is_valid_code_challenge(code_challenge) {
            return Ok(Err(OAuthRedirectError::InvalidRequest));
        }

        if let Some(state) = raw.state.as_deref()
            && state.chars().count() > 512
        {
            return Ok(Err(OAuthRedirectError::InvalidRequest));
        }

        // DG4 (amended): absent defaults to read_write. A present scope is
        // a space-delimited list (RFC 6749 §3.3): split on a single ASCII
        // space, every token must be non-empty and exactly "read" or
        // "read_write"; any "read_write" token grants read_write, otherwise
        // read-only. Empty tokens (empty string, leading/trailing/double
        // space) and unknown tokens are invalid_scope.
        let scope = match raw.scope.as_deref() {
            None => ApiKeyScope::ReadWrite,
            Some(scope) => {
                let mut granted = ApiKeyScope::Read;
                for token in scope.split(' ') {
                    match token {
                        "read" => {}
                        "read_write" => granted = ApiKeyScope::ReadWrite,
                        _ => return Ok(Err(OAuthRedirectError::InvalidScope)),
                    }
                }
                granted
            }
        };

        if let Some(resource) = raw.resource.as_deref()
            && self.resource().as_deref() != Some(resource)
        {
            return Ok(Err(OAuthRedirectError::InvalidTarget));
        }

        let resource = if raw.resource.is_some() {
            self.resource()
        } else {
            None
        };

        Ok(Ok(ValidatedAuthorization {
            client_id: client_id.to_string(),
            client_name: metadata.client_name,
            redirect_uri: redirect_uri.to_string(),
            code_challenge: code_challenge.to_string(),
            scope,
            resource,
        }))
    }

    pub async fn issue_code(
        &self,
        identity: &Identity,
        validated: &ValidatedAuthorization,
        now: DateTime<Utc>,
    ) -> Result<String, AuthError> {
        if identity.role != IdentityRole::User || !identity.is_active() {
            return Err(AuthError::Unauthorized);
        }

        let raw_code = generate_authorization_code();
        let code = OAuthAuthorizationCode {
            code_hash: OAuthCodeHash::of(&raw_code),
            identity_id: identity.id,
            client_id: validated.client_id.clone(),
            client_name: validated.client_name.clone(),
            redirect_uri: validated.redirect_uri.clone(),
            code_challenge: validated.code_challenge.clone(),
            scope: validated.scope,
            resource: validated.resource.clone(),
            created_at: now,
            expires_at: now + Duration::seconds(120),
            consumed_at: None,
            replayed_at: None,
            api_key_id: None,
        };
        self.code_repo.create(&code).await?;

        if let Err(error) = self
            .code_repo
            .delete_expired_before(now - Duration::days(1))
            .await
        {
            tracing::warn!(error = %error, "failed to clean up expired oauth authorization codes");
        }

        Ok(raw_code)
    }

    async fn revoke_replayed_key(&self, identity_id: IdentityId, key_id: ApiKeyId) {
        let identity = match self
            .retry_idempotent(|| async { self.identity_repo.find_by_id(identity_id).await })
            .await
        {
            Ok(Some(identity)) => identity,
            Ok(None) => {
                tracing::warn!("oauth code replay referenced a missing identity");
                return;
            }
            Err(error) => {
                tracing::warn!(
                    error = %error,
                    "failed to load identity on oauth code replay"
                );
                return;
            }
        };
        if let Err(error) = self
            .retry_idempotent(|| async { self.api_keys.revoke(&identity, key_id).await })
            .await
        {
            tracing::warn!(
                error = %error,
                "failed to revoke api key on oauth code replay"
            );
        }
    }

    pub async fn exchange_code(
        &self,
        req: &TokenRequest,
        now: DateTime<Utc>,
    ) -> Result<TokenResponse, OAuthTokenError> {
        if !self.enabled() {
            return Err(OAuthTokenError::TemporarilyUnavailable);
        }

        if req.grant_type.as_deref() != Some("authorization_code") {
            return Err(OAuthTokenError::UnsupportedGrantType);
        }

        let (Some(code), Some(redirect_uri), Some(client_id), Some(code_verifier)) = (
            req.code.as_deref(),
            req.redirect_uri.as_deref(),
            req.client_id.as_deref(),
            req.code_verifier.as_deref(),
        ) else {
            return Err(OAuthTokenError::InvalidRequest);
        };

        if !is_valid_pkce_verifier(code_verifier) {
            return Err(OAuthTokenError::InvalidRequest);
        }

        let hash = OAuthCodeHash::of(code);
        let consumption = match self.code_repo.consume(&hash, now).await {
            Ok(consumption) => consumption,
            Err(error) => {
                tracing::error!(error = %error, "failed to consume oauth authorization code");
                return Err(OAuthTokenError::ServerError);
            }
        };

        let row = match consumption {
            AuthorizationCodeConsumption::NotFoundOrExpired => {
                return Err(OAuthTokenError::InvalidGrant);
            }
            AuthorizationCodeConsumption::AlreadyConsumed(row) => {
                // Flag the replay atomically first: if the winner already
                // attached its key, mark_replayed returns it and we revoke
                // it now; if it has not attached yet, the flag makes the
                // winner's attach report the replay (below) and the winner
                // revokes its just-minted key instead. Invariant: for every
                // interleaving of the requests; revoke and flag writes are
                // retried, but if the database keeps failing the
                // corresponding key may stay active until it is revoked in
                // Settings.
                let replayed_key_id = match self
                    .retry_idempotent(|| async { self.code_repo.mark_replayed(&hash, now).await })
                    .await
                {
                    Ok(key_id) => key_id,
                    Err(error) => {
                        tracing::warn!(
                            error = %error,
                            "failed to flag oauth authorization code as replayed"
                        );
                        None
                    }
                };
                if let Some(key_id) = replayed_key_id {
                    self.revoke_replayed_key(row.identity_id, key_id).await;
                }
                return Err(OAuthTokenError::InvalidGrant);
            }
            AuthorizationCodeConsumption::Consumed(row) => row,
        };

        if client_id != row.client_id || redirect_uri != row.redirect_uri {
            return Err(OAuthTokenError::InvalidGrant);
        }

        if !pkce_challenge_matches(code_verifier, &row.code_challenge) {
            return Err(OAuthTokenError::InvalidGrant);
        }

        if let Some(resource) = req.resource.as_deref() {
            let expected_resource = row
                .resource
                .clone()
                .unwrap_or_else(|| self.resource().unwrap_or_default());
            if resource != expected_resource {
                return Err(OAuthTokenError::InvalidTarget);
            }
        }

        let identity = match self.identity_repo.find_by_id(row.identity_id).await {
            Ok(Some(identity)) => identity,
            Ok(None) => return Err(OAuthTokenError::InvalidGrant),
            Err(error) => {
                tracing::error!(error = %error, "failed to load oauth identity");
                return Err(OAuthTokenError::ServerError);
            }
        };

        if !identity.is_active() || identity.role != IdentityRole::User {
            return Err(OAuthTokenError::InvalidGrant);
        }

        let name = oauth_api_key_name(&row.client_name, &row.client_id)?;

        let keys = match self.api_keys.list(&identity).await {
            Ok(keys) => keys,
            Err(error) => {
                tracing::error!(error = %error, "failed to list api keys for oauth exchange");
                return Err(OAuthTokenError::ServerError);
            }
        };

        for key in keys
            .iter()
            .filter(|key| key.name.as_str() == name && key.is_usable_for(&identity, now))
        {
            let key_id = key.id;
            if let Err(error) = self
                .retry_idempotent(|| async { self.api_keys.revoke(&identity, key_id).await })
                .await
            {
                tracing::warn!(error = %error, "failed to revoke previous oauth api key");
                return Err(OAuthTokenError::ServerError);
            }
        }

        let created = match self
            .api_keys
            .create(&identity, &name, row.scope, None, now)
            .await
        {
            Ok(created) => created,
            Err(AuthError::ApiKeyLimitReached) => {
                return Err(OAuthTokenError::TemporarilyUnavailable);
            }
            Err(error) => {
                tracing::error!(error = %error, "failed to create oauth api key");
                return Err(OAuthTokenError::ServerError);
            }
        };

        let already_replayed = match self
            .code_repo
            .attach_api_key(&hash, created.api_key.id)
            .await
        {
            Ok(already_replayed) => already_replayed,
            Err(error) => {
                tracing::error!(error = %error, "failed to attach api key to oauth authorization code");
                let key_id = created.api_key.id;
                if let Err(revoke_error) = self
                    .retry_idempotent(|| async { self.api_keys.revoke(&identity, key_id).await })
                    .await
                {
                    tracing::warn!(error = %revoke_error, "failed to revoke oauth api key after attach failure");
                }
                return Err(OAuthTokenError::ServerError);
            }
        };

        if already_replayed {
            // A replay flagged this code while we were minting: revoke the
            // just-minted key and fail the exchange instead of returning a
            // live token (see the replay invariant above).
            let key_id = created.api_key.id;
            if let Err(revoke_error) = self
                .retry_idempotent(|| async { self.api_keys.revoke(&identity, key_id).await })
                .await
            {
                tracing::warn!(error = %revoke_error, "failed to revoke oauth api key after replay during mint");
            }
            return Err(OAuthTokenError::InvalidGrant);
        }

        Ok(TokenResponse {
            access_token: created.token.0,
            scope: row.scope,
        })
    }
}

fn truncate_oauth_api_key_name(raw: &str) -> String {
    raw.chars().take(64).collect()
}

fn oauth_api_key_name(client_name: &str, client_id: &str) -> Result<String, OAuthTokenError> {
    let candidate = truncate_oauth_api_key_name(&format!("OAuth: {client_name}"));
    if let Ok(name) = ApiKeyName::new(&candidate) {
        return Ok(name.into_inner());
    }

    let host = url::Url::parse(client_id)
        .ok()
        .and_then(|url| url.host_str().map(|host| host.to_ascii_lowercase()))
        .filter(|host| !host.is_empty());
    let Some(host) = host else {
        tracing::error!("oauth client_id has no host for fallback api key name");
        return Err(OAuthTokenError::ServerError);
    };

    let fallback = truncate_oauth_api_key_name(&format!("OAuth: {host}"));
    match ApiKeyName::new(&fallback) {
        Ok(name) => Ok(name.into_inner()),
        Err(error) => {
            tracing::error!(error = %error, "failed to build fallback oauth api key name");
            Err(OAuthTokenError::ServerError)
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use async_trait::async_trait;
    use rstest::rstest;
    use uuid::Uuid;

    use super::*;

    const CLIENT_ID: &str = "https://opencode.ai/client.json";
    const REDIRECT_URI: &str = "http://127.0.0.1:1234/callback";
    const LISTED_REDIRECT_URI: &str = "http://127.0.0.1/callback";
    const VERIFIER: &str = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    const CHALLENGE: &str = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM";
    const BASE: &str = "https://calco.example.com";
    const RESOURCE: &str = "https://calco.example.com/api/mcp";

    fn fixed_now() -> DateTime<Utc> {
        DateTime::from_timestamp(1_780_000_000, 0).unwrap()
    }

    fn metadata_body() -> Vec<u8> {
        format!(
            r#"{{"client_id":"{CLIENT_ID}","client_name":"OpenCode","redirect_uris":["{LISTED_REDIRECT_URI}"],"token_endpoint_auth_method":"none","grant_types":["authorization_code"],"response_types":["code"]}}"#
        )
        .into_bytes()
    }

    fn enabled_settings() -> OAuthSettings {
        OAuthSettings {
            public_base_url: Some(BASE.to_string()),
            client_metadata_hosts: vec!["opencode.ai".to_string()],
        }
    }

    fn valid_raw() -> RawAuthorizeParams {
        RawAuthorizeParams {
            response_type: Some("code".to_string()),
            client_id: Some(CLIENT_ID.to_string()),
            redirect_uri: Some(REDIRECT_URI.to_string()),
            code_challenge: Some(CHALLENGE.to_string()),
            code_challenge_method: Some("S256".to_string()),
            state: Some("xyz".to_string()),
            scope: None,
            resource: None,
        }
    }

    fn validated() -> ValidatedAuthorization {
        ValidatedAuthorization {
            client_id: CLIENT_ID.to_string(),
            client_name: "OpenCode".to_string(),
            redirect_uri: REDIRECT_URI.to_string(),
            code_challenge: CHALLENGE.to_string(),
            scope: ApiKeyScope::ReadWrite,
            resource: None,
        }
    }

    fn token_request(code: &str) -> TokenRequest {
        TokenRequest {
            grant_type: Some("authorization_code".to_string()),
            code: Some(code.to_string()),
            redirect_uri: Some(REDIRECT_URI.to_string()),
            client_id: Some(CLIENT_ID.to_string()),
            code_verifier: Some(VERIFIER.to_string()),
            resource: None,
        }
    }

    #[derive(Default)]
    struct FakeOAuthCodeRepo {
        codes: Mutex<Vec<OAuthAuthorizationCode>>,
        fail_attach: Mutex<bool>,
        replay_on_attach: Mutex<bool>,
        fail_mark_replayed_times: Mutex<usize>,
    }

    impl FakeOAuthCodeRepo {
        fn stored(&self, hash: &OAuthCodeHash) -> OAuthAuthorizationCode {
            self.codes
                .lock()
                .unwrap()
                .iter()
                .find(|code| code.code_hash == *hash)
                .cloned()
                .expect("stored oauth code")
        }

        fn all(&self) -> Vec<OAuthAuthorizationCode> {
            self.codes.lock().unwrap().clone()
        }

        fn set_fail_attach(&self, fail: bool) {
            *self.fail_attach.lock().unwrap() = fail;
        }

        fn set_replay_on_attach(&self, replay: bool) {
            *self.replay_on_attach.lock().unwrap() = replay;
        }

        fn set_fail_mark_replayed_times(&self, times: usize) {
            *self.fail_mark_replayed_times.lock().unwrap() = times;
        }
    }

    #[async_trait]
    impl OAuthCodeRepo for FakeOAuthCodeRepo {
        async fn create(&self, code: &OAuthAuthorizationCode) -> Result<(), AuthError> {
            self.codes.lock().unwrap().push(code.clone());
            Ok(())
        }

        async fn consume(
            &self,
            hash: &OAuthCodeHash,
            now: DateTime<Utc>,
        ) -> Result<AuthorizationCodeConsumption, AuthError> {
            let mut codes = self.codes.lock().unwrap();
            let Some(code) = codes.iter_mut().find(|code| code.code_hash == *hash) else {
                return Ok(AuthorizationCodeConsumption::NotFoundOrExpired);
            };
            if code.consumed_at.is_some() {
                let consumed = code.clone();
                return Ok(AuthorizationCodeConsumption::AlreadyConsumed(consumed));
            }
            if code.is_expired(now) {
                return Ok(AuthorizationCodeConsumption::NotFoundOrExpired);
            }
            code.consumed_at = Some(now);
            let consumed = code.clone();
            Ok(AuthorizationCodeConsumption::Consumed(consumed))
        }

        async fn attach_api_key(
            &self,
            hash: &OAuthCodeHash,
            key_id: ApiKeyId,
        ) -> Result<bool, AuthError> {
            if *self.fail_attach.lock().unwrap() {
                return Err(AuthError::Internal("attach failed".to_string()));
            }
            let replay_on_attach = *self.replay_on_attach.lock().unwrap();
            let mut codes = self.codes.lock().unwrap();
            let Some(code) = codes.iter_mut().find(|code| code.code_hash == *hash) else {
                return Ok(false);
            };
            if replay_on_attach && code.replayed_at.is_none() {
                // Simulate a replay landing just before the attach statement.
                code.replayed_at = Some(code.consumed_at.unwrap_or_else(Utc::now));
            }
            code.api_key_id = Some(key_id);
            Ok(code.replayed_at.is_some())
        }

        async fn mark_replayed(
            &self,
            hash: &OAuthCodeHash,
            now: DateTime<Utc>,
        ) -> Result<Option<ApiKeyId>, AuthError> {
            {
                let mut remaining = self.fail_mark_replayed_times.lock().unwrap();
                if *remaining > 0 {
                    *remaining -= 1;
                    return Err(AuthError::Internal(
                        "injected mark_replayed failure".to_string(),
                    ));
                }
            }
            let mut codes = self.codes.lock().unwrap();
            let Some(code) = codes.iter_mut().find(|code| code.code_hash == *hash) else {
                return Ok(None);
            };
            if code.replayed_at.is_none() {
                code.replayed_at = Some(now);
            }
            Ok(code.api_key_id)
        }

        async fn delete_expired_before(&self, cutoff: DateTime<Utc>) -> Result<u64, AuthError> {
            let mut codes = self.codes.lock().unwrap();
            let before = codes.len();
            codes.retain(|code| code.expires_at >= cutoff);
            Ok((before - codes.len()) as u64)
        }
    }

    struct FakeFetcher {
        result: Mutex<Result<Vec<u8>, ClientMetadataFetchError>>,
    }

    impl FakeFetcher {
        fn ok() -> Self {
            Self {
                result: Mutex::new(Ok(metadata_body())),
            }
        }

        fn set(&self, result: Result<Vec<u8>, ClientMetadataFetchError>) {
            *self.result.lock().unwrap() = result;
        }
    }

    #[async_trait]
    impl ClientMetadataFetcher for FakeFetcher {
        async fn fetch(&self, _url: &url::Url) -> Result<Vec<u8>, ClientMetadataFetchError> {
            self.result.lock().unwrap().clone()
        }
    }

    fn metadata_body_for(client_id: &str, client_name: &str) -> Vec<u8> {
        serde_json::json!({
            "client_id": client_id,
            "client_name": client_name,
            "redirect_uris": [LISTED_REDIRECT_URI],
        })
        .to_string()
        .into_bytes()
    }

    fn metadata_body_with_redirects(
        client_id: &str,
        client_name: &str,
        redirect_uris: &[&str],
    ) -> Vec<u8> {
        serde_json::json!({
            "client_id": client_id,
            "client_name": client_name,
            "redirect_uris": redirect_uris,
        })
        .to_string()
        .into_bytes()
    }

    #[derive(Default)]
    struct CountingFetcher {
        calls: Mutex<usize>,
        docs: Mutex<std::collections::HashMap<String, Result<Vec<u8>, ClientMetadataFetchError>>>,
    }

    impl CountingFetcher {
        fn count(&self) -> usize {
            *self.calls.lock().unwrap()
        }

        fn set_doc(&self, client_id: &str, body: Vec<u8>) {
            self.docs
                .lock()
                .unwrap()
                .insert(client_id.to_string(), Ok(body));
        }

        fn set_error(&self, client_id: &str, error: ClientMetadataFetchError) {
            self.docs
                .lock()
                .unwrap()
                .insert(client_id.to_string(), Err(error));
        }
    }

    #[async_trait]
    impl ClientMetadataFetcher for CountingFetcher {
        async fn fetch(&self, url: &url::Url) -> Result<Vec<u8>, ClientMetadataFetchError> {
            *self.calls.lock().unwrap() += 1;
            if let Some(result) = self.docs.lock().unwrap().get(url.as_str()) {
                return result.clone();
            }
            Ok(metadata_body_for(url.as_str(), "OpenCode"))
        }
    }

    fn counting_service(
        harness: &Harness,
        fetcher: Arc<CountingFetcher>,
        ttl: std::time::Duration,
    ) -> OAuthService {
        harness
            .service
            .clone()
            .with_client_metadata_fetcher(fetcher)
            .with_cache_ttl(ttl)
    }

    fn raw_for(client_id: &str, redirect_uri: &str) -> RawAuthorizeParams {
        let mut raw = valid_raw();
        raw.client_id = Some(client_id.to_string());
        raw.redirect_uri = Some(redirect_uri.to_string());
        raw
    }

    #[derive(Default)]
    struct MockApiKeyRepo {
        keys: Mutex<Vec<ApiKey>>,
        fail_update_times: Mutex<usize>,
    }

    impl MockApiKeyRepo {
        fn set_fail_update_times(&self, times: usize) {
            *self.fail_update_times.lock().unwrap() = times;
        }
        fn stored(&self, id: ApiKeyId) -> ApiKey {
            self.keys
                .lock()
                .unwrap()
                .iter()
                .find(|key| key.id == id)
                .cloned()
                .expect("stored api key")
        }

        fn keys_for(&self, identity_id: IdentityId) -> Vec<ApiKey> {
            self.keys
                .lock()
                .unwrap()
                .iter()
                .filter(|key| key.identity_id == identity_id)
                .cloned()
                .collect()
        }
    }

    #[async_trait]
    impl ApiKeyRepo for MockApiKeyRepo {
        async fn create(&self, key: &ApiKey) -> Result<(), AuthError> {
            self.keys.lock().unwrap().push(key.clone());
            Ok(())
        }

        async fn find_by_token_hash(&self, token_hash: &str) -> Result<Option<ApiKey>, AuthError> {
            Ok(self
                .keys
                .lock()
                .unwrap()
                .iter()
                .find(|key| key.token_hash.0 == token_hash)
                .cloned())
        }

        async fn find_by_id(&self, id: ApiKeyId) -> Result<Option<ApiKey>, AuthError> {
            Ok(self
                .keys
                .lock()
                .unwrap()
                .iter()
                .find(|key| key.id == id)
                .cloned())
        }

        async fn find_by_id_and_identity_id(
            &self,
            id: ApiKeyId,
            identity_id: IdentityId,
        ) -> Result<Option<ApiKey>, AuthError> {
            Ok(self
                .keys
                .lock()
                .unwrap()
                .iter()
                .find(|key| key.id == id && key.identity_id == identity_id)
                .cloned())
        }

        async fn list_by_identity_id(
            &self,
            identity_id: IdentityId,
        ) -> Result<Vec<ApiKey>, AuthError> {
            Ok(self.keys_for(identity_id))
        }

        async fn update(&self, key: &ApiKey) -> Result<(), AuthError> {
            {
                let mut remaining = self.fail_update_times.lock().unwrap();
                if *remaining > 0 {
                    *remaining -= 1;
                    return Err(AuthError::Internal("injected update failure".to_string()));
                }
            }
            let mut keys = self.keys.lock().unwrap();
            if let Some(stored) = keys.iter_mut().find(|stored| stored.id == key.id) {
                *stored = key.clone();
            }
            Ok(())
        }
    }

    #[derive(Default)]
    struct MockIdentityRepo {
        identities: Mutex<Vec<Identity>>,
    }

    impl MockIdentityRepo {
        fn with_identities(identities: Vec<Identity>) -> Self {
            Self {
                identities: Mutex::new(identities),
            }
        }

        fn replace(&self, identity: Identity) {
            let mut identities = self.identities.lock().unwrap();
            identities.retain(|stored| stored.id != identity.id);
            identities.push(identity);
        }
    }

    #[async_trait]
    impl IdentityRepo for MockIdentityRepo {
        async fn find_by_username(&self, username: &str) -> Result<Option<Identity>, AuthError> {
            Ok(self
                .identities
                .lock()
                .unwrap()
                .iter()
                .find(|identity| identity.username.as_str() == username)
                .cloned())
        }

        async fn find_by_id(&self, id: IdentityId) -> Result<Option<Identity>, AuthError> {
            Ok(self
                .identities
                .lock()
                .unwrap()
                .iter()
                .find(|identity| identity.id == id)
                .cloned())
        }

        async fn find_by_ids(&self, ids: &[IdentityId]) -> Result<Vec<Identity>, AuthError> {
            Ok(self
                .identities
                .lock()
                .unwrap()
                .iter()
                .filter(|identity| ids.contains(&identity.id))
                .cloned()
                .collect())
        }

        async fn create(&self, identity: &Identity) -> Result<(), AuthError> {
            self.identities.lock().unwrap().push(identity.clone());
            Ok(())
        }

        async fn update(&self, identity: &Identity) -> Result<(), AuthError> {
            let mut identities = self.identities.lock().unwrap();
            if let Some(stored) = identities
                .iter_mut()
                .find(|stored| stored.id == identity.id)
            {
                *stored = identity.clone();
            }
            Ok(())
        }

        async fn exists_admin(&self) -> Result<bool, AuthError> {
            Ok(self
                .identities
                .lock()
                .unwrap()
                .iter()
                .any(|identity| identity.role == IdentityRole::Admin))
        }
    }

    #[derive(Default)]
    struct MockUserProfileRepo {
        profiles: Mutex<Vec<UserProfile>>,
    }

    #[async_trait]
    impl UserProfileRepo for MockUserProfileRepo {
        async fn find_by_identity_id(
            &self,
            identity_id: IdentityId,
        ) -> Result<Option<UserProfile>, AuthError> {
            Ok(self
                .profiles
                .lock()
                .unwrap()
                .iter()
                .find(|profile| profile.identity_id == identity_id)
                .cloned())
        }

        async fn find_by_id(&self, id: Uuid) -> Result<Option<UserProfile>, AuthError> {
            Ok(self
                .profiles
                .lock()
                .unwrap()
                .iter()
                .find(|profile| profile.id == id)
                .cloned())
        }

        async fn create(&self, profile: &UserProfile) -> Result<(), AuthError> {
            self.profiles.lock().unwrap().push(profile.clone());
            Ok(())
        }

        async fn list_all(&self) -> Result<Vec<UserProfile>, AuthError> {
            Ok(self.profiles.lock().unwrap().clone())
        }
    }

    struct Harness {
        service: OAuthService,
        code_repo: Arc<FakeOAuthCodeRepo>,
        api_key_repo: Arc<MockApiKeyRepo>,
        identity_repo: Arc<MockIdentityRepo>,
        fetcher: Arc<FakeFetcher>,
        identity: Identity,
    }

    fn harness_with_settings(settings: OAuthSettings) -> Harness {
        let now = fixed_now();
        let identity = Identity::new_user(
            Username::new("oauth-user").unwrap(),
            PasswordHash("hash".into()),
            now,
        );
        let identity_repo = Arc::new(MockIdentityRepo::with_identities(vec![identity.clone()]));
        let api_key_repo = Arc::new(MockApiKeyRepo::default());
        let profile_repo = Arc::new(MockUserProfileRepo::default());
        let api_keys = ApiKeyService::new(
            api_key_repo.clone(),
            identity_repo.clone(),
            profile_repo.clone(),
        );
        let code_repo = Arc::new(FakeOAuthCodeRepo::default());
        let fetcher = Arc::new(FakeFetcher::ok());
        let service = OAuthService::new(
            settings,
            code_repo.clone(),
            fetcher.clone(),
            api_keys,
            identity_repo.clone(),
        )
        .with_retry_backoff_base(std::time::Duration::ZERO);
        Harness {
            service,
            code_repo,
            api_key_repo,
            identity_repo,
            fetcher,
            identity,
        }
    }

    fn harness() -> Harness {
        harness_with_settings(enabled_settings())
    }

    async fn issue(harness: &Harness, validated: &ValidatedAuthorization) -> String {
        harness
            .service
            .issue_code(&harness.identity, validated, fixed_now())
            .await
            .unwrap()
    }

    #[test]
    fn endpoints_and_enabled_follow_public_base_url() {
        let harness = harness();
        assert!(harness.service.enabled());
        assert_eq!(harness.service.issuer(), Some(BASE));
        assert_eq!(harness.service.resource(), Some(RESOURCE.to_string()));
        assert_eq!(
            harness.service.protected_resource_metadata_url(),
            Some(format!(
                "{BASE}/.well-known/oauth-protected-resource/api/mcp"
            ))
        );
        assert_eq!(
            harness.service.authorization_endpoint(),
            Some(format!("{BASE}/api/oauth/authorize"))
        );
        assert_eq!(
            harness.service.token_endpoint(),
            Some(format!("{BASE}/api/oauth/token"))
        );

        let disabled = harness_with_settings(OAuthSettings::default());
        assert!(!disabled.service.enabled());
        assert_eq!(disabled.service.issuer(), None);
        assert_eq!(disabled.service.resource(), None);
        assert_eq!(disabled.service.protected_resource_metadata_url(), None);
        assert_eq!(disabled.service.authorization_endpoint(), None);
        assert_eq!(disabled.service.token_endpoint(), None);
    }

    #[tokio::test]
    async fn validate_authorization_disabled_is_outer_error() {
        let harness = harness_with_settings(OAuthSettings::default());
        match harness.service.validate_authorization(&valid_raw()).await {
            Err(OAuthAuthorizeError::Disabled) => {}
            other => panic!("expected Disabled, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn validate_authorization_missing_client_id_is_invalid_client() {
        let harness = harness();
        let mut raw = valid_raw();
        raw.client_id = None;
        match harness.service.validate_authorization(&raw).await {
            Err(OAuthAuthorizeError::InvalidClient) => {}
            other => panic!("expected InvalidClient, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn validate_authorization_invalid_client_never_falls_through_to_redirect_checks() {
        let harness = harness();
        let mut raw = valid_raw();
        raw.client_id = Some("http://opencode.ai/client.json".to_string());
        raw.redirect_uri = Some("https://evil.example.com/callback".to_string());
        raw.response_type = Some("token".to_string());
        match harness.service.validate_authorization(&raw).await {
            Err(OAuthAuthorizeError::InvalidClient) => {}
            other => panic!("expected InvalidClient, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn validate_authorization_fetch_error_is_client_metadata_unavailable() {
        let harness = harness();
        harness
            .fetcher
            .set(Err(ClientMetadataFetchError::Transport("down".to_string())));
        match harness.service.validate_authorization(&valid_raw()).await {
            Err(OAuthAuthorizeError::ClientMetadataUnavailable) => {}
            other => panic!("expected ClientMetadataUnavailable, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn validate_authorization_bad_metadata_document_is_invalid_client() {
        let harness = harness();
        harness.fetcher.set(Ok(b"not json".to_vec()));
        match harness.service.validate_authorization(&valid_raw()).await {
            Err(OAuthAuthorizeError::InvalidClient) => {}
            other => panic!("expected InvalidClient, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn validate_authorization_missing_redirect_uri_is_invalid_redirect_uri() {
        let harness = harness();
        let mut raw = valid_raw();
        raw.redirect_uri = None;
        match harness.service.validate_authorization(&raw).await {
            Err(OAuthAuthorizeError::InvalidRedirectUri) => {}
            other => panic!("expected InvalidRedirectUri, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn validate_authorization_evil_redirect_uri_is_invalid_redirect_uri() {
        let harness = harness();
        let mut raw = valid_raw();
        raw.redirect_uri = Some("https://evil.example.com/callback".to_string());
        raw.response_type = Some("token".to_string());
        match harness.service.validate_authorization(&raw).await {
            Err(OAuthAuthorizeError::InvalidRedirectUri) => {}
            other => panic!("expected InvalidRedirectUri, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn validate_authorization_unsupported_response_type_is_redirect_error() {
        let harness = harness();
        let mut raw = valid_raw();
        raw.response_type = Some("token".to_string());
        match harness.service.validate_authorization(&raw).await {
            Ok(Err(OAuthRedirectError::UnsupportedResponseType)) => {}
            other => panic!("expected UnsupportedResponseType, got {other:?}"),
        }
    }

    #[rstest]
    #[case::plain(Some("plain"))]
    #[case::missing(None)]
    #[case::other(Some("S512"))]
    #[tokio::test]
    async fn validate_authorization_non_s256_challenge_method_is_invalid_request(
        #[case] method: Option<&str>,
    ) {
        let harness = harness();
        let mut raw = valid_raw();
        raw.code_challenge_method = method.map(|value| value.to_string());
        match harness.service.validate_authorization(&raw).await {
            Ok(Err(OAuthRedirectError::InvalidRequest)) => {}
            other => panic!("expected InvalidRequest, got {other:?}"),
        }
    }

    #[rstest]
    #[case::missing(None)]
    #[case::too_short(Some("abc"))]
    #[case::invalid_char(Some("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa."))]
    #[tokio::test]
    async fn validate_authorization_missing_or_invalid_challenge_is_invalid_request(
        #[case] challenge: Option<&str>,
    ) {
        let harness = harness();
        let mut raw = valid_raw();
        raw.code_challenge = challenge.map(|value| value.to_string());
        match harness.service.validate_authorization(&raw).await {
            Ok(Err(OAuthRedirectError::InvalidRequest)) => {}
            other => panic!("expected InvalidRequest, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn validate_authorization_overlong_state_is_invalid_request() {
        let harness = harness();
        let mut raw = valid_raw();
        raw.state = Some("s".repeat(513));
        match harness.service.validate_authorization(&raw).await {
            Ok(Err(OAuthRedirectError::InvalidRequest)) => {}
            other => panic!("expected InvalidRequest, got {other:?}"),
        }

        let mut raw = valid_raw();
        raw.state = Some("s".repeat(512));
        assert!(matches!(
            harness.service.validate_authorization(&raw).await,
            Ok(Ok(_))
        ));
    }

    #[tokio::test]
    async fn validate_authorization_scope_read_and_default() {
        let harness = harness();

        let mut raw = valid_raw();
        raw.scope = Some("read".to_string());
        match harness.service.validate_authorization(&raw).await {
            Ok(Ok(validated)) => assert_eq!(validated.scope, ApiKeyScope::Read),
            other => panic!("expected read scope, got {other:?}"),
        }

        match harness.service.validate_authorization(&valid_raw()).await {
            Ok(Ok(validated)) => {
                assert_eq!(validated.scope, ApiKeyScope::ReadWrite);
                assert_eq!(validated.client_id, CLIENT_ID);
                assert_eq!(validated.client_name, "OpenCode");
                assert_eq!(validated.redirect_uri, REDIRECT_URI);
                assert_eq!(validated.code_challenge, CHALLENGE);
                assert_eq!(validated.resource, None);
            }
            other => panic!("expected default scope, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn validate_authorization_scope_read_write_explicit_is_read_write() {
        let harness = harness();
        let fetcher = Arc::new(CountingFetcher::default());
        let service = counting_service(
            &harness,
            fetcher.clone(),
            std::time::Duration::from_secs(300),
        );

        let mut raw = valid_raw();
        raw.scope = Some("read_write".to_string());
        match service.validate_authorization(&raw).await {
            Ok(Ok(validated)) => assert_eq!(validated.scope, ApiKeyScope::ReadWrite),
            other => panic!("expected explicit read_write scope, got {other:?}"),
        }
        assert_eq!(fetcher.count(), 1, "validation must fetch metadata once");
    }

    #[rstest]
    #[case::read_read_write("read read_write", ApiKeyScope::ReadWrite)]
    #[case::read_write_read("read_write read", ApiKeyScope::ReadWrite)]
    #[case::read_read("read read", ApiKeyScope::Read)]
    #[case::read_write_read_write("read_write read_write", ApiKeyScope::ReadWrite)]
    #[tokio::test]
    async fn validate_authorization_combined_scope_list(
        #[case] scope: &str,
        #[case] expected: ApiKeyScope,
    ) {
        let harness = harness();
        let mut raw = valid_raw();
        raw.scope = Some(scope.to_string());
        match harness.service.validate_authorization(&raw).await {
            Ok(Ok(validated)) => assert_eq!(validated.scope, expected, "scope {scope:?}"),
            other => panic!("expected scope {expected:?} for {scope:?}, got {other:?}"),
        }
    }

    #[rstest]
    #[case::bogus("bogus")]
    #[case::read_bogus("read bogus")]
    #[case::read_write_admin("read_write admin")]
    #[case::empty("")]
    #[case::leading_space(" read")]
    #[case::trailing_space("read ")]
    #[case::double_space("read  read_write")]
    #[case::uppercase("READ")]
    #[case::comma("read,read_write")]
    #[case::tab("read\tread_write")]
    #[tokio::test]
    async fn validate_authorization_scope_is_strict_per_dg4(#[case] scope: &str) {
        let harness = harness();
        let mut raw = valid_raw();
        raw.scope = Some(scope.to_string());
        match harness.service.validate_authorization(&raw).await {
            Ok(Err(OAuthRedirectError::InvalidScope)) => {}
            other => panic!("expected InvalidScope for {scope:?}, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn validate_authorization_bogus_scope_is_invalid_scope() {
        let harness = harness();
        let mut raw = valid_raw();
        raw.scope = Some("bogus".to_string());
        match harness.service.validate_authorization(&raw).await {
            Ok(Err(OAuthRedirectError::InvalidScope)) => {}
            other => panic!("expected InvalidScope, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn validate_authorization_resource_must_match_exactly() {
        let harness = harness();
        let mut raw = valid_raw();
        raw.resource = Some("https://calco.example.com/other".to_string());
        match harness.service.validate_authorization(&raw).await {
            Ok(Err(OAuthRedirectError::InvalidTarget)) => {}
            other => panic!("expected InvalidTarget, got {other:?}"),
        }

        let mut raw = valid_raw();
        raw.resource = Some(RESOURCE.to_string());
        match harness.service.validate_authorization(&raw).await {
            Ok(Ok(validated)) => {
                assert_eq!(validated.resource, Some(RESOURCE.to_string()));
            }
            other => panic!("expected matching resource, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn metadata_cache_second_call_within_ttl_does_not_refetch() {
        let harness = harness();
        let fetcher = Arc::new(CountingFetcher::default());
        let service = counting_service(
            &harness,
            fetcher.clone(),
            std::time::Duration::from_secs(300),
        );

        for _ in 0..2 {
            match service.validate_authorization(&valid_raw()).await {
                Ok(Ok(validated)) => assert_eq!(validated.client_name, "OpenCode"),
                other => panic!("expected validated authorization, got {other:?}"),
            }
        }
        assert_eq!(fetcher.count(), 1, "second call must hit the cache");

        // The redirect_uri check is still evaluated against the cached
        // document on every request (without refetching).
        let mut raw = valid_raw();
        raw.redirect_uri = Some("https://evil.example.com/callback".to_string());
        match service.validate_authorization(&raw).await {
            Err(OAuthAuthorizeError::InvalidRedirectUri) => {}
            other => panic!("expected InvalidRedirectUri, got {other:?}"),
        }
        assert_eq!(fetcher.count(), 1);
    }

    #[tokio::test]
    async fn metadata_cache_changed_document_is_not_seen_within_ttl() {
        let harness = harness();
        let fetcher = Arc::new(CountingFetcher::default());
        fetcher.set_doc(CLIENT_ID, metadata_body_for(CLIENT_ID, "First"));
        let service = counting_service(
            &harness,
            fetcher.clone(),
            std::time::Duration::from_secs(300),
        );

        match service.validate_authorization(&valid_raw()).await {
            Ok(Ok(validated)) => assert_eq!(validated.client_name, "First"),
            other => panic!("expected first document, got {other:?}"),
        }

        fetcher.set_doc(CLIENT_ID, metadata_body_for(CLIENT_ID, "Second"));
        match service.validate_authorization(&valid_raw()).await {
            Ok(Ok(validated)) => {
                assert_eq!(validated.client_name, "First");
            }
            other => panic!("expected cached first document, got {other:?}"),
        }
        assert_eq!(fetcher.count(), 1);
    }

    #[tokio::test]
    async fn metadata_cache_expired_entry_refetches() {
        let harness = harness();
        let fetcher = Arc::new(CountingFetcher::default());
        fetcher.set_doc(CLIENT_ID, metadata_body_for(CLIENT_ID, "First"));
        // TTL zero: every entry is immediately expired.
        let service = counting_service(&harness, fetcher.clone(), std::time::Duration::ZERO);

        match service.validate_authorization(&valid_raw()).await {
            Ok(Ok(validated)) => assert_eq!(validated.client_name, "First"),
            other => panic!("expected first document, got {other:?}"),
        }

        fetcher.set_doc(CLIENT_ID, metadata_body_for(CLIENT_ID, "Second"));
        match service.validate_authorization(&valid_raw()).await {
            Ok(Ok(validated)) => assert_eq!(validated.client_name, "Second"),
            other => panic!("expected refetched document, got {other:?}"),
        }
        assert_eq!(fetcher.count(), 2);
    }

    #[tokio::test]
    async fn metadata_cache_does_not_cache_errors() {
        let harness = harness();
        let fetcher = Arc::new(CountingFetcher::default());
        let service = counting_service(
            &harness,
            fetcher.clone(),
            std::time::Duration::from_secs(300),
        );

        // Transport errors are not cached: the next call fetches again.
        fetcher.set_error(
            CLIENT_ID,
            ClientMetadataFetchError::Transport("down".to_string()),
        );
        match service.validate_authorization(&valid_raw()).await {
            Err(OAuthAuthorizeError::ClientMetadataUnavailable) => {}
            other => panic!("expected ClientMetadataUnavailable, got {other:?}"),
        }
        fetcher.set_doc(CLIENT_ID, metadata_body_for(CLIENT_ID, "OpenCode"));
        assert!(matches!(
            service.validate_authorization(&valid_raw()).await,
            Ok(Ok(_))
        ));
        assert_eq!(fetcher.count(), 2);

        // Parse/validation errors are not cached either.
        let other_client = "https://opencode.ai/other.json";
        fetcher.set_doc(other_client, b"not json".to_vec());
        match service
            .validate_authorization(&raw_for(other_client, REDIRECT_URI))
            .await
        {
            Err(OAuthAuthorizeError::InvalidClient) => {}
            other => panic!("expected InvalidClient, got {other:?}"),
        }
        fetcher.set_doc(other_client, metadata_body_for(other_client, "Other"));
        match service
            .validate_authorization(&raw_for(other_client, REDIRECT_URI))
            .await
        {
            Ok(Ok(validated)) => assert_eq!(validated.client_name, "Other"),
            other => panic!("expected validated other client, got {other:?}"),
        }
        assert_eq!(fetcher.count(), 4);
    }

    #[tokio::test]
    async fn metadata_cache_is_bounded_and_evicts_oldest() {
        let harness = harness();
        let fetcher = Arc::new(CountingFetcher::default());
        let service = counting_service(
            &harness,
            fetcher.clone(),
            std::time::Duration::from_secs(300),
        );

        let mut client_ids = Vec::new();
        for index in 0..70 {
            let client_id = format!("https://opencode.ai/client-{index}.json");
            match service
                .validate_authorization(&raw_for(&client_id, REDIRECT_URI))
                .await
            {
                Ok(Ok(_)) => {}
                other => panic!("expected validated {client_id}, got {other:?}"),
            }
            client_ids.push(client_id);
        }
        assert_eq!(fetcher.count(), 70);

        let state = service.metadata_cache.lock().unwrap();
        assert!(
            state.entries.len() <= 64,
            "cache must be bounded at 64 entries, got {}",
            state.entries.len()
        );
        assert_eq!(state.entries.len(), 64);
        assert!(
            state.entries.contains_key(client_ids.last().unwrap()),
            "newest entry must be present"
        );
        assert!(
            !state.entries.contains_key(&client_ids[0]),
            "oldest entry must have been evicted"
        );
    }

    #[tokio::test]
    async fn metadata_cache_two_client_ids_never_cross_wire() {
        let harness = harness();
        let fetcher = Arc::new(CountingFetcher::default());
        let client_a = "https://opencode.ai/a.json";
        let client_b = "https://opencode.ai/b.json";
        fetcher.set_doc(
            client_a,
            metadata_body_with_redirects(client_a, "Alpha", &["http://localhost/callback"]),
        );
        fetcher.set_doc(
            client_b,
            metadata_body_with_redirects(client_b, "Beta", &[LISTED_REDIRECT_URI]),
        );
        let service = counting_service(
            &harness,
            fetcher.clone(),
            std::time::Duration::from_secs(300),
        );

        // Each client_id resolves to its own document.
        match service
            .validate_authorization(&raw_for(client_a, "http://localhost:8080/callback"))
            .await
        {
            Ok(Ok(validated)) => assert_eq!(validated.client_name, "Alpha"),
            other => panic!("expected Alpha, got {other:?}"),
        }
        match service
            .validate_authorization(&raw_for(client_b, REDIRECT_URI))
            .await
        {
            Ok(Ok(validated)) => assert_eq!(validated.client_name, "Beta"),
            other => panic!("expected Beta, got {other:?}"),
        }

        // B asked with A's redirect: must fail against B's cached document.
        match service
            .validate_authorization(&raw_for(client_b, "http://localhost:8080/callback"))
            .await
        {
            Err(OAuthAuthorizeError::InvalidRedirectUri) => {}
            other => panic!("expected InvalidRedirectUri for B, got {other:?}"),
        }

        // Repeat lookups still return each client's own name.
        match service
            .validate_authorization(&raw_for(client_a, "http://localhost:8080/callback"))
            .await
        {
            Ok(Ok(validated)) => assert_eq!(validated.client_name, "Alpha"),
            other => panic!("expected cached Alpha, got {other:?}"),
        }
        assert_eq!(fetcher.count(), 2, "one fetch per client_id");
    }

    #[tokio::test]
    async fn issue_code_stores_hash_with_ttl_and_returns_raw_code() {
        let harness = harness();
        let now = fixed_now();
        let raw_code = harness
            .service
            .issue_code(&harness.identity, &validated(), now)
            .await
            .unwrap();

        assert_eq!(raw_code.len(), 43);
        let stored = harness.code_repo.all();
        assert_eq!(stored.len(), 1);
        let stored = &stored[0];
        assert_eq!(stored.code_hash, OAuthCodeHash::of(&raw_code));
        assert_ne!(stored.code_hash.0, raw_code);
        assert_ne!(stored.client_id, raw_code);
        assert_ne!(stored.client_name, raw_code);
        assert_ne!(stored.redirect_uri, raw_code);
        assert_ne!(stored.code_challenge, raw_code);
        assert_eq!(stored.created_at, now);
        assert_eq!(stored.expires_at, now + Duration::seconds(120));
        assert_eq!(stored.identity_id, harness.identity.id);
        assert_eq!(stored.consumed_at, None);
        assert_eq!(stored.replayed_at, None);
        assert_eq!(stored.api_key_id, None);
    }

    #[tokio::test]
    async fn issue_code_rejects_inactive_and_admin_identities() {
        let harness = harness();
        let now = fixed_now();
        let inactive = harness.identity.clone().disable(now);
        match harness
            .service
            .issue_code(&inactive, &validated(), now)
            .await
        {
            Err(AuthError::Unauthorized) => {}
            other => panic!("expected Unauthorized for inactive, got {other:?}"),
        }

        let mut admin = harness.identity.clone();
        admin.role = IdentityRole::Admin;
        match harness.service.issue_code(&admin, &validated(), now).await {
            Err(AuthError::Unauthorized) => {}
            other => panic!("expected Unauthorized for admin, got {other:?}"),
        }
        assert!(harness.code_repo.all().is_empty());
    }

    #[tokio::test]
    async fn exchange_code_success_mints_api_key_and_attaches_it() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;

        let response = harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
            .unwrap();

        assert!(response.access_token.starts_with("calco_pat_"));
        assert_eq!(response.scope, ApiKeyScope::ReadWrite);

        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 1);
        assert_eq!(keys[0].name.as_str(), "OAuth: OpenCode");
        assert!(keys[0].revoked_at.is_none());

        let stored = harness.code_repo.stored(&OAuthCodeHash::of(&raw_code));
        assert_eq!(stored.api_key_id, Some(keys[0].id));
        assert_eq!(stored.consumed_at, Some(fixed_now()));
    }

    #[tokio::test]
    async fn exchange_code_read_scope_is_preserved() {
        let harness = harness();
        let mut validated = validated();
        validated.scope = ApiKeyScope::Read;
        let raw_code = issue(&harness, &validated).await;

        let response = harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
            .unwrap();

        assert_eq!(response.scope, ApiKeyScope::Read);
        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys[0].scope, ApiKeyScope::Read);
    }

    #[tokio::test]
    async fn exchange_code_disabled_is_temporarily_unavailable() {
        let harness = harness_with_settings(OAuthSettings::default());
        match harness
            .service
            .exchange_code(&token_request("whatever"), fixed_now())
            .await
        {
            Err(OAuthTokenError::TemporarilyUnavailable) => {}
            other => panic!("expected TemporarilyUnavailable, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn exchange_code_wrong_grant_type_is_unsupported_and_missing_fields_invalid() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;

        let mut req = token_request(&raw_code);
        req.grant_type = Some("refresh_token".to_string());
        match harness.service.exchange_code(&req, fixed_now()).await {
            Err(OAuthTokenError::UnsupportedGrantType) => {}
            other => panic!("expected UnsupportedGrantType, got {other:?}"),
        }

        let mut req = token_request(&raw_code);
        req.code_verifier = None;
        match harness.service.exchange_code(&req, fixed_now()).await {
            Err(OAuthTokenError::InvalidRequest) => {}
            other => panic!("expected InvalidRequest, got {other:?}"),
        }

        // Neither pre-lookup failure consumed the code.
        let response = harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
            .unwrap();
        assert!(response.access_token.starts_with("calco_pat_"));
    }

    #[tokio::test]
    async fn exchange_code_invalid_verifier_shape_does_not_consume_code() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;

        let mut req = token_request(&raw_code);
        req.code_verifier = Some("short".to_string());
        match harness.service.exchange_code(&req, fixed_now()).await {
            Err(OAuthTokenError::InvalidRequest) => {}
            other => panic!("expected InvalidRequest, got {other:?}"),
        }

        let response = harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
            .unwrap();
        assert!(response.access_token.starts_with("calco_pat_"));
    }

    #[tokio::test]
    async fn exchange_code_wrong_verifier_fails_and_code_is_dead() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;

        let mut req = token_request(&raw_code);
        req.code_verifier = Some("a".repeat(43));
        match harness.service.exchange_code(&req, fixed_now()).await {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant, got {other:?}"),
        }
        assert!(
            harness
                .api_key_repo
                .keys_for(harness.identity.id)
                .is_empty()
        );

        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant on retry, got {other:?}"),
        }
        assert!(
            harness
                .api_key_repo
                .keys_for(harness.identity.id)
                .is_empty()
        );
    }

    #[tokio::test]
    async fn exchange_code_wrong_client_id_is_invalid_grant() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;

        let mut req = token_request(&raw_code);
        req.client_id = Some("https://opencode.ai/other".to_string());
        match harness.service.exchange_code(&req, fixed_now()).await {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant, got {other:?}"),
        }
        assert!(
            harness
                .api_key_repo
                .keys_for(harness.identity.id)
                .is_empty()
        );
    }

    #[tokio::test]
    async fn exchange_code_wrong_redirect_uri_is_invalid_grant() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;

        let mut req = token_request(&raw_code);
        req.redirect_uri = Some("http://127.0.0.1:1234/other".to_string());
        match harness.service.exchange_code(&req, fixed_now()).await {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant, got {other:?}"),
        }
        assert!(
            harness
                .api_key_repo
                .keys_for(harness.identity.id)
                .is_empty()
        );
    }

    #[tokio::test]
    async fn exchange_code_expired_code_is_invalid_grant() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;

        match harness
            .service
            .exchange_code(
                &token_request(&raw_code),
                fixed_now() + Duration::seconds(121),
            )
            .await
        {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant for expired, got {other:?}"),
        }
        assert!(
            harness
                .api_key_repo
                .keys_for(harness.identity.id)
                .is_empty()
        );
    }

    #[tokio::test]
    async fn exchange_code_unknown_code_is_invalid_grant() {
        let harness = harness();
        match harness
            .service
            .exchange_code(&token_request("unknown-code-value"), fixed_now())
            .await
        {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn exchange_code_replay_revokes_minted_key() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;

        harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
            .unwrap();
        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 1);
        let minted_id = keys[0].id;
        assert!(keys[0].revoked_at.is_none());

        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant on replay, got {other:?}"),
        }

        let revoked = harness.api_key_repo.stored(minted_id);
        assert!(revoked.revoked_at.is_some());

        let stored = harness.code_repo.stored(&OAuthCodeHash::of(&raw_code));
        assert_eq!(stored.replayed_at, Some(fixed_now()));
        assert_eq!(stored.api_key_id, Some(minted_id));
    }

    #[tokio::test]
    async fn exchange_code_replay_before_attach_revokes_minted_key_and_is_invalid_grant() {
        // Interleaving (2): a replay flags the code between the winner's
        // consume and attach (simulated by the fake flagging the row just
        // before attach executes). The winner's attach must report the
        // replay, so the just-minted key is revoked and the exchange
        // returns invalid_grant instead of a live token.
        let harness = harness();
        harness.code_repo.set_replay_on_attach(true);
        let raw_code = issue(&harness, &validated()).await;

        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant when replayed before attach, got {other:?}"),
        }

        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 1);
        assert!(
            keys[0].revoked_at.is_some(),
            "key minted by a replayed-before-attach exchange must be revoked"
        );

        let stored = harness.code_repo.stored(&OAuthCodeHash::of(&raw_code));
        assert_eq!(stored.api_key_id, Some(keys[0].id));
        assert!(stored.replayed_at.is_some());
    }

    #[tokio::test]
    async fn exchange_code_replay_revoke_fails_once_then_succeeds_key_revoked() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;
        harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
            .unwrap();
        let minted_id = harness.api_key_repo.keys_for(harness.identity.id)[0].id;

        harness.api_key_repo.set_fail_update_times(1);
        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant on replay, got {other:?}"),
        }

        assert!(harness.api_key_repo.stored(minted_id).revoked_at.is_some());
        let stored = harness.code_repo.stored(&OAuthCodeHash::of(&raw_code));
        assert_eq!(stored.replayed_at, Some(fixed_now()));
    }

    #[tokio::test]
    async fn exchange_code_replay_revoke_fails_three_times_key_stays_active_and_result_unchanged() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;
        harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
            .unwrap();
        let minted_id = harness.api_key_repo.keys_for(harness.identity.id)[0].id;

        harness.api_key_repo.set_fail_update_times(3);
        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant on replay, got {other:?}"),
        }

        // Retries exhausted: the disclosed key may stay active until revoked
        // in Settings; the replay flag itself landed.
        assert!(harness.api_key_repo.stored(minted_id).revoked_at.is_none());
        let stored = harness.code_repo.stored(&OAuthCodeHash::of(&raw_code));
        assert_eq!(stored.replayed_at, Some(fixed_now()));
    }

    #[tokio::test]
    async fn exchange_code_replay_mark_replayed_fails_once_then_succeeds_replay_detected() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;
        harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
            .unwrap();
        let minted_id = harness.api_key_repo.keys_for(harness.identity.id)[0].id;

        harness.code_repo.set_fail_mark_replayed_times(1);
        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant on replay, got {other:?}"),
        }

        assert!(harness.api_key_repo.stored(minted_id).revoked_at.is_some());
        let stored = harness.code_repo.stored(&OAuthCodeHash::of(&raw_code));
        assert_eq!(stored.replayed_at, Some(fixed_now()));
        assert_eq!(stored.api_key_id, Some(minted_id));
    }

    #[tokio::test]
    async fn exchange_code_replay_mark_replayed_fails_three_times_key_stays_active() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;
        harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
            .unwrap();
        let minted_id = harness.api_key_repo.keys_for(harness.identity.id)[0].id;

        harness.code_repo.set_fail_mark_replayed_times(3);
        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant on replay, got {other:?}"),
        }

        assert!(harness.api_key_repo.stored(minted_id).revoked_at.is_none());
        let stored = harness.code_repo.stored(&OAuthCodeHash::of(&raw_code));
        assert_eq!(stored.replayed_at, None);
    }

    #[tokio::test]
    async fn exchange_code_replay_before_attach_revoke_fails_once_then_succeeds() {
        let harness = harness();
        harness.code_repo.set_replay_on_attach(true);
        harness.api_key_repo.set_fail_update_times(1);
        let raw_code = issue(&harness, &validated()).await;

        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant when replayed before attach, got {other:?}"),
        }

        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 1);
        assert!(keys[0].revoked_at.is_some());
    }

    #[tokio::test]
    async fn exchange_code_replay_before_attach_revoke_fails_three_times_key_stays_active() {
        let harness = harness();
        harness.code_repo.set_replay_on_attach(true);
        harness.api_key_repo.set_fail_update_times(3);
        let raw_code = issue(&harness, &validated()).await;

        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant when replayed before attach, got {other:?}"),
        }

        // Token was not disclosed (error result); the orphan key stays active.
        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 1);
        assert!(keys[0].revoked_at.is_none());
    }

    #[tokio::test]
    async fn exchange_code_attach_failure_revoke_fails_once_then_succeeds() {
        let harness = harness();
        harness.code_repo.set_fail_attach(true);
        harness.api_key_repo.set_fail_update_times(1);
        let raw_code = issue(&harness, &validated()).await;

        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::ServerError) => {}
            other => panic!("expected ServerError, got {other:?}"),
        }

        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 1);
        assert!(keys[0].revoked_at.is_some());
    }

    #[tokio::test]
    async fn exchange_code_attach_failure_revoke_fails_three_times_key_stays_active() {
        let harness = harness();
        harness.code_repo.set_fail_attach(true);
        harness.api_key_repo.set_fail_update_times(3);
        let raw_code = issue(&harness, &validated()).await;

        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::ServerError) => {}
            other => panic!("expected ServerError, got {other:?}"),
        }

        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 1);
        assert!(keys[0].revoked_at.is_none());
    }

    #[tokio::test]
    async fn exchange_code_same_name_revoke_fails_once_then_succeeds_and_replacement_minted() {
        let harness = harness();
        let first_code = issue(&harness, &validated()).await;
        harness
            .service
            .exchange_code(&token_request(&first_code), fixed_now())
            .await
            .unwrap();
        let first_id = harness.api_key_repo.keys_for(harness.identity.id)[0].id;

        harness.api_key_repo.set_fail_update_times(1);
        let second_code = issue(&harness, &validated()).await;
        let response = harness
            .service
            .exchange_code(&token_request(&second_code), fixed_now())
            .await
            .unwrap();
        assert!(response.access_token.starts_with("calco_pat_"));

        assert!(harness.api_key_repo.stored(first_id).revoked_at.is_some());
        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 2);
        let active_oauth: Vec<&ApiKey> = keys
            .iter()
            .filter(|key| {
                key.name.as_str() == "OAuth: OpenCode"
                    && key.is_usable_for(&harness.identity, fixed_now())
            })
            .collect();
        assert_eq!(active_oauth.len(), 1);
    }

    #[tokio::test]
    async fn exchange_code_same_name_revoke_fails_three_times_is_server_error_and_mints_no_new_key()
    {
        let harness = harness();
        let first_code = issue(&harness, &validated()).await;
        harness
            .service
            .exchange_code(&token_request(&first_code), fixed_now())
            .await
            .unwrap();
        let first_id = harness.api_key_repo.keys_for(harness.identity.id)[0].id;

        harness.api_key_repo.set_fail_update_times(3);
        let second_code = issue(&harness, &validated()).await;
        match harness
            .service
            .exchange_code(&token_request(&second_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::ServerError) => {}
            other => panic!("expected ServerError, got {other:?}"),
        }

        // Fail closed: no replacement was minted, the old key remains.
        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 1);
        assert_eq!(keys[0].id, first_id);
        assert!(harness.api_key_repo.stored(first_id).revoked_at.is_none());
    }

    #[tokio::test]
    async fn exchange_code_resource_mismatch_is_invalid_target() {
        let harness = harness();
        let mut validated = validated();
        validated.resource = Some(RESOURCE.to_string());
        let raw_code = issue(&harness, &validated).await;

        let mut req = token_request(&raw_code);
        req.resource = Some("https://calco.example.com/other".to_string());
        match harness.service.exchange_code(&req, fixed_now()).await {
            Err(OAuthTokenError::InvalidTarget) => {}
            other => panic!("expected InvalidTarget, got {other:?}"),
        }
        assert!(
            harness
                .api_key_repo
                .keys_for(harness.identity.id)
                .is_empty()
        );

        // Matching resource succeeds against a stored resource.
        let raw_code = issue(&harness, &validated).await;
        let mut req = token_request(&raw_code);
        req.resource = Some(RESOURCE.to_string());
        let response = harness
            .service
            .exchange_code(&req, fixed_now())
            .await
            .unwrap();
        assert!(response.access_token.starts_with("calco_pat_"));
    }

    #[tokio::test]
    async fn exchange_code_same_name_key_is_replaced() {
        let harness = harness();
        // A different OAuth-named active key must survive replacement (N23a):
        // only the exact same-name key is revoked.
        let (_, other_app_key) = create_api_key(
            &harness.identity,
            ApiKeyName::new("OAuth: OtherApp").unwrap(),
            ApiKeyScope::ReadWrite,
            None,
            fixed_now(),
        )
        .unwrap();
        let other_app_id = other_app_key.id;
        harness
            .api_key_repo
            .keys
            .lock()
            .unwrap()
            .push(other_app_key);

        let first_code = issue(&harness, &validated()).await;
        harness
            .service
            .exchange_code(&token_request(&first_code), fixed_now())
            .await
            .unwrap();

        let second_code = issue(&harness, &validated()).await;
        harness
            .service
            .exchange_code(&token_request(&second_code), fixed_now())
            .await
            .unwrap();

        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 3);
        let active_oauth: Vec<&ApiKey> = keys
            .iter()
            .filter(|key| {
                key.name.as_str() == "OAuth: OpenCode"
                    && key.is_usable_for(&harness.identity, fixed_now())
            })
            .collect();
        assert_eq!(active_oauth.len(), 1);

        let other_app = keys
            .iter()
            .find(|key| key.id == other_app_id)
            .expect("seeded OtherApp key must still exist");
        assert_eq!(
            other_app.revoked_at, None,
            "a different-name OAuth key must not be revoked by same-name replacement"
        );
        assert!(
            other_app.is_usable_for(&harness.identity, fixed_now()),
            "OAuth: OtherApp key must remain usable after OpenCode re-authorization"
        );
    }

    #[tokio::test]
    async fn exchange_code_capacity_full_is_temporarily_unavailable() {
        let harness = harness();
        for index in 0..10 {
            let (_, key) = create_api_key(
                &harness.identity,
                ApiKeyName::new(&format!("Other {index}")).unwrap(),
                ApiKeyScope::ReadWrite,
                None,
                fixed_now(),
            )
            .unwrap();
            harness.api_key_repo.keys.lock().unwrap().push(key);
        }

        let raw_code = issue(&harness, &validated()).await;
        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::TemporarilyUnavailable) => {}
            other => panic!("expected TemporarilyUnavailable, got {other:?}"),
        }

        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 10);
        assert!(
            keys.iter()
                .all(|key| key.name.as_str() != "OAuth: OpenCode")
        );
    }

    #[tokio::test]
    async fn exchange_code_attach_failure_revokes_created_key_and_is_server_error() {
        let harness = harness();
        harness.code_repo.set_fail_attach(true);
        let raw_code = issue(&harness, &validated()).await;

        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::ServerError) => {}
            other => panic!("expected ServerError, got {other:?}"),
        }

        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 1);
        assert_eq!(keys[0].name.as_str(), "OAuth: OpenCode");
        assert!(keys[0].revoked_at.is_some());
    }

    #[tokio::test]
    async fn exchange_code_inactive_identity_is_invalid_grant() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;
        harness
            .identity_repo
            .replace(harness.identity.clone().disable(fixed_now()));

        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant for inactive, got {other:?}"),
        }
        assert!(
            harness
                .api_key_repo
                .keys_for(harness.identity.id)
                .is_empty()
        );
    }

    #[tokio::test]
    async fn exchange_code_admin_identity_is_invalid_grant() {
        let harness = harness();
        let raw_code = issue(&harness, &validated()).await;
        let mut admin = harness.identity.clone();
        admin.role = IdentityRole::Admin;
        harness.identity_repo.replace(admin);

        match harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
        {
            Err(OAuthTokenError::InvalidGrant) => {}
            other => panic!("expected InvalidGrant for admin, got {other:?}"),
        }
        assert!(
            harness
                .api_key_repo
                .keys_for(harness.identity.id)
                .is_empty()
        );
    }

    #[rstest]
    #[case::zero_width_space("Bad\u{200B}Name")]
    #[case::right_to_left_override("Bad\u{202E}Name")]
    #[tokio::test]
    async fn exchange_code_unusable_client_name_falls_back_to_host_name(#[case] client_name: &str) {
        let harness = harness();
        let mut validated = validated();
        validated.client_name = client_name.to_string();
        let raw_code = issue(&harness, &validated).await;

        let response = harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
            .unwrap();

        assert!(response.access_token.starts_with("calco_pat_"));
        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 1);
        assert_eq!(keys[0].name.as_str(), "OAuth: opencode.ai");
    }

    #[tokio::test]
    async fn exchange_code_unusable_name_and_unusable_host_is_server_error() {
        let harness = harness();
        let mut validated = validated();
        validated.client_name = "Bad\u{200B}Name".to_string();
        validated.client_id = "not-a-url".to_string();
        let raw_code = issue(&harness, &validated).await;

        let mut req = token_request(&raw_code);
        req.client_id = Some("not-a-url".to_string());
        match harness.service.exchange_code(&req, fixed_now()).await {
            Err(OAuthTokenError::ServerError) => {}
            other => panic!("expected ServerError, got {other:?}"),
        }
        assert!(
            harness
                .api_key_repo
                .keys_for(harness.identity.id)
                .is_empty()
        );
    }

    #[rstest]
    #[case::multibyte_repeated("\u{e9}".repeat(70))]
    #[case::multibyte_at_byte_boundary(format!("{}\u{e9}{}", "a".repeat(56), "\u{e9}".repeat(9)))]
    #[tokio::test]
    async fn exchange_code_multibyte_client_name_truncates_on_char_boundary(
        #[case] client_name: String,
    ) {
        let harness = harness();
        let mut validated = validated();
        validated.client_name = client_name.clone();
        let raw_code = issue(&harness, &validated).await;

        let response = harness
            .service
            .exchange_code(&token_request(&raw_code), fixed_now())
            .await
            .unwrap();

        assert!(response.access_token.starts_with("calco_pat_"));
        let keys = harness.api_key_repo.keys_for(harness.identity.id);
        assert_eq!(keys.len(), 1);
        let expected: String = format!("OAuth: {client_name}").chars().take(64).collect();
        assert_eq!(keys[0].name.as_str(), expected);
        assert_eq!(keys[0].name.as_str().chars().count(), 64);
    }
}
