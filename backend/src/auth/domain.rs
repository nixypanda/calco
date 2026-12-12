use async_trait::async_trait;
use chrono::{DateTime, Duration, Utc};
use std::str::FromStr;
use uuid::Uuid;
use zeroize::Zeroize;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IdentityId(pub uuid::Uuid);

impl Default for IdentityId {
    fn default() -> Self {
        Self::new()
    }
}

impl IdentityId {
    pub fn new() -> Self {
        Self(uuid::Uuid::new_v4())
    }
}

impl From<uuid::Uuid> for IdentityId {
    fn from(id: uuid::Uuid) -> Self {
        Self(id)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SessionSecurityStamp(pub uuid::Uuid);

impl Default for SessionSecurityStamp {
    fn default() -> Self {
        Self::new()
    }
}

impl SessionSecurityStamp {
    pub fn new() -> Self {
        Self(Uuid::new_v4())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Username(String);

impl Username {
    const MAX_LEN: usize = 64;

    pub fn new(raw: &str) -> Result<Self, AuthError> {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.len() > Self::MAX_LEN {
            return Err(AuthError::InvalidCredentials);
        }
        if trimmed.chars().any(|c| c.is_control() || c.is_whitespace()) {
            return Err(AuthError::InvalidCredentials);
        }
        Ok(Self(trimmed.to_string()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub fn into_inner(self) -> String {
        self.0
    }
}

pub struct Password(String);

impl Password {
    pub fn new(raw: impl Into<String>) -> Self {
        Self(raw.into())
    }

    pub(crate) fn as_bytes(&self) -> &[u8] {
        self.0.as_bytes()
    }
}

impl Drop for Password {
    fn drop(&mut self) {
        self.0.zeroize();
    }
}

pub struct NewPassword(Password);

impl NewPassword {
    const MIN_LEN: usize = 8;
    const MAX_LEN: usize = 256;

    pub fn new(raw: impl Into<String>) -> Result<Self, AuthError> {
        let password = raw.into();
        if password.len() < Self::MIN_LEN || password.len() > Self::MAX_LEN {
            return Err(AuthError::InvalidPassword);
        }

        Ok(Self(Password::new(password)))
    }

    pub(crate) fn password(&self) -> &Password {
        &self.0
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PasswordHash(pub String);

#[derive(Debug, Clone)]
pub struct SessionToken(pub String);

#[derive(Debug, Clone)]
pub struct SessionTokenHash(pub String);

#[derive(Debug, Clone, Copy)]
pub struct SessionPolicy {
    lifetime: Duration,
}

#[derive(Debug, thiserror::Error)]
#[error("session lifetime must be positive")]
pub struct InvalidSessionLifetime;

impl SessionPolicy {
    pub fn new(lifetime: Duration) -> Result<Self, InvalidSessionLifetime> {
        if lifetime <= Duration::zero() {
            return Err(InvalidSessionLifetime);
        }

        Ok(Self { lifetime })
    }

    pub fn lifetime(&self) -> Duration {
        self.lifetime
    }

    pub fn expires_at(&self, created_at: DateTime<Utc>) -> DateTime<Utc> {
        created_at + self.lifetime
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IdentityRole {
    User,
    Admin,
}

impl IdentityRole {
    pub fn as_str(&self) -> &'static str {
        match self {
            IdentityRole::User => "user",
            IdentityRole::Admin => "admin",
        }
    }
}

impl FromStr for IdentityRole {
    type Err = AuthError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "user" => Ok(IdentityRole::User),
            "admin" => Ok(IdentityRole::Admin),
            _ => Err(AuthError::Internal(format!("Invalid role: {s}"))),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IdentityStatus {
    Active,
    Disabled,
}

impl IdentityStatus {
    pub fn as_str(&self) -> &'static str {
        match self {
            IdentityStatus::Active => "active",
            IdentityStatus::Disabled => "disabled",
        }
    }
}

impl FromStr for IdentityStatus {
    type Err = AuthError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "active" => Ok(IdentityStatus::Active),
            "disabled" => Ok(IdentityStatus::Disabled),
            _ => Err(AuthError::Internal(format!("Invalid status: {s}"))),
        }
    }
}

#[derive(Debug, Clone)]
pub struct Identity {
    pub id: IdentityId,
    pub username: Username,
    pub password_hash: PasswordHash,
    pub role: IdentityRole,
    pub status: IdentityStatus,
    /// Opaque value copied into new sessions and rotated by security-sensitive
    /// identity changes. This makes invalidation a single-aggregate write and
    /// avoids an application-level unit of work spanning identities and sessions.
    pub session_security_stamp: SessionSecurityStamp,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

impl Identity {
    pub fn new_user(username: Username, password_hash: PasswordHash, now: DateTime<Utc>) -> Self {
        Self::new(username, password_hash, IdentityRole::User, now)
    }

    pub fn new_admin(username: Username, password_hash: PasswordHash, now: DateTime<Utc>) -> Self {
        Self::new(username, password_hash, IdentityRole::Admin, now)
    }

    fn new(
        username: Username,
        password_hash: PasswordHash,
        role: IdentityRole,
        now: DateTime<Utc>,
    ) -> Self {
        Self {
            id: IdentityId::new(),
            username,
            password_hash,
            role,
            status: IdentityStatus::Active,
            session_security_stamp: SessionSecurityStamp::new(),
            created_at: now,
            updated_at: now,
        }
    }

    pub fn is_active(&self) -> bool {
        self.status == IdentityStatus::Active
    }

    pub fn change_password(&self, password_hash: PasswordHash, now: DateTime<Utc>) -> Self {
        Self {
            password_hash,
            session_security_stamp: SessionSecurityStamp::new(),
            updated_at: now,
            ..self.clone()
        }
    }

    pub fn disable(&self, now: DateTime<Utc>) -> Self {
        Self {
            status: IdentityStatus::Disabled,
            session_security_stamp: SessionSecurityStamp::new(),
            updated_at: now,
            ..self.clone()
        }
    }

    pub fn enable(&self, now: DateTime<Utc>) -> Self {
        Self {
            status: IdentityStatus::Active,
            updated_at: now,
            ..self.clone()
        }
    }
}

#[derive(Debug, Clone)]
pub struct UserProfile {
    pub id: uuid::Uuid,
    pub identity_id: IdentityId,
    pub display_name: String,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

impl UserProfile {
    pub fn new(
        identity_id: IdentityId,
        display_name: impl Into<String>,
        now: DateTime<Utc>,
    ) -> Self {
        Self {
            id: Uuid::new_v4(),
            identity_id,
            display_name: display_name.into(),
            created_at: now,
            updated_at: now,
        }
    }
}

#[derive(Debug, Clone)]
pub struct Session {
    pub id: uuid::Uuid,
    pub identity_id: IdentityId,
    /// Snapshot of the identity's security stamp when this session was issued.
    pub identity_security_stamp: SessionSecurityStamp,
    pub session_token_hash: SessionTokenHash,
    pub created_at: DateTime<Utc>,
    pub last_seen_at: DateTime<Utc>,
    pub expires_at: DateTime<Utc>,
    pub revoked_at: Option<DateTime<Utc>>,
}

impl Session {
    pub fn is_revoked_for(&self, identity: &Identity) -> bool {
        self.revoked_at.is_some() || self.identity_security_stamp != identity.session_security_stamp
    }

    pub fn ensure_usable_for(
        &self,
        identity: &Identity,
        now: DateTime<Utc>,
    ) -> Result<(), AuthError> {
        if self.is_revoked_for(identity) {
            return Err(AuthError::SessionRevoked);
        }
        if self.expires_at < now {
            return Err(AuthError::SessionExpired);
        }
        Ok(())
    }

    pub fn should_refresh_last_seen(&self, now: DateTime<Utc>, threshold: Duration) -> bool {
        now - self.last_seen_at >= threshold
    }

    pub fn record_seen(&self, now: DateTime<Utc>) -> Self {
        Self {
            last_seen_at: now,
            ..self.clone()
        }
    }

    pub fn revoke(&self, now: DateTime<Utc>) -> Self {
        Self {
            revoked_at: Some(now),
            ..self.clone()
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ApiKeyId(pub Uuid);

impl ApiKeyId {
    pub fn new() -> Self {
        Self(Uuid::new_v4())
    }
}

impl Default for ApiKeyId {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApiKeyName(String);

impl ApiKeyName {
    const MAX_LEN: usize = 64;

    pub fn new(raw: &str) -> Result<Self, AuthError> {
        let trimmed = raw.trim();
        let len = trimmed.chars().count();
        if len == 0
            || len > Self::MAX_LEN
            || trimmed.chars().any(is_forbidden_api_key_name_char)
            || !trimmed.chars().any(is_visible_api_key_name_char)
        {
            return Err(AuthError::InvalidApiKeyName);
        }
        Ok(Self(trimmed.to_string()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub fn into_inner(self) -> String {
        self.0
    }
}

pub struct ApiKeyToken(pub String);

fn is_visible_api_key_name_char(c: char) -> bool {
    !c.is_whitespace() && !c.is_control() && !matches!(c, '\u{200C}' | '\u{200D}')
}

fn is_forbidden_api_key_name_char(c: char) -> bool {
    c.is_control()
        || matches!(
            c,
            '\u{00AD}'
                | '\u{061C}'
                | '\u{180E}'
                | '\u{200B}'
                | '\u{200E}'
                | '\u{200F}'
                | '\u{2028}'
                | '\u{2029}'
                | '\u{202A}'..='\u{202E}'
                | '\u{2060}'..='\u{206F}'
                | '\u{FEFF}'
                | '\u{FFF9}'..='\u{FFFB}'
        )
}

#[derive(Debug, Clone)]
pub struct ApiKeyTokenHash(pub String);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ApiKeyScope {
    Read,
    ReadWrite,
}

impl ApiKeyScope {
    pub fn as_str(&self) -> &'static str {
        match self {
            ApiKeyScope::Read => "read",
            ApiKeyScope::ReadWrite => "read_write",
        }
    }
}

impl FromStr for ApiKeyScope {
    type Err = AuthError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "read" => Ok(ApiKeyScope::Read),
            "read_write" => Ok(ApiKeyScope::ReadWrite),
            _ => Err(AuthError::InvalidApiKeyScope),
        }
    }
}

#[derive(Debug, Clone)]
pub struct ApiKey {
    pub id: ApiKeyId,
    pub identity_id: IdentityId,
    pub identity_security_stamp: SessionSecurityStamp,
    pub name: ApiKeyName,
    pub token_hash: ApiKeyTokenHash,
    pub token_hint: String,
    pub scope: ApiKeyScope,
    pub created_at: DateTime<Utc>,
    pub last_used_at: Option<DateTime<Utc>>,
    pub expires_at: Option<DateTime<Utc>>,
    pub revoked_at: Option<DateTime<Utc>>,
}

impl ApiKey {
    pub fn is_usable_for(&self, identity: &Identity, now: DateTime<Utc>) -> bool {
        self.revoked_at.is_none()
            && self.expires_at.is_none_or(|expires_at| now < expires_at)
            && self.identity_security_stamp == identity.session_security_stamp
    }

    pub fn ensure_usable_for(
        &self,
        identity: &Identity,
        now: DateTime<Utc>,
    ) -> Result<(), AuthError> {
        if self.revoked_at.is_some() {
            return Err(AuthError::ApiKeyRevoked);
        }
        if self.expires_at.is_some_and(|expires_at| now >= expires_at) {
            return Err(AuthError::ApiKeyExpired);
        }
        if self.identity_security_stamp != identity.session_security_stamp {
            return Err(AuthError::InvalidApiKey);
        }
        Ok(())
    }

    pub fn should_refresh_last_used(&self, now: DateTime<Utc>, threshold: Duration) -> bool {
        self.last_used_at
            .is_none_or(|last_used_at| now - last_used_at >= threshold)
    }

    pub fn record_used(&self, now: DateTime<Utc>) -> Self {
        Self {
            last_used_at: Some(now),
            ..self.clone()
        }
    }

    pub fn revoke(&self, now: DateTime<Utc>) -> Self {
        Self {
            revoked_at: Some(now),
            ..self.clone()
        }
    }
}

pub const MAX_ACTIVE_API_KEYS: usize = 10;

/// Best-effort pre-check for the active-key cap. Concurrent creates can race
/// past this check, so callers must treat it as a UX guard, not an invariant.
pub fn ensure_api_key_capacity(
    keys: &[ApiKey],
    identity: &Identity,
    now: DateTime<Utc>,
) -> Result<(), AuthError> {
    let active_count = keys
        .iter()
        .filter(|key| key.is_usable_for(identity, now))
        .count();

    if active_count >= MAX_ACTIVE_API_KEYS {
        return Err(AuthError::ApiKeyLimitReached);
    }

    Ok(())
}

pub const API_KEY_TOKEN_PREFIX: &str = "calco_pat_";

pub fn create_api_key(
    identity: &Identity,
    name: ApiKeyName,
    scope: ApiKeyScope,
    expires_at: Option<DateTime<Utc>>,
    now: DateTime<Utc>,
) -> Result<(ApiKeyToken, ApiKey), AuthError> {
    use rand::RngCore;

    if expires_at.is_some_and(|expires_at| expires_at <= now) {
        return Err(AuthError::InvalidApiKeyExpiry);
    }

    let mut bytes = [0u8; 32];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    let encoded = base64::Engine::encode(&base64::engine::general_purpose::URL_SAFE_NO_PAD, bytes);
    let raw_token = format!("{API_KEY_TOKEN_PREFIX}{encoded}");
    let token_hint = raw_token.chars().take(18).collect();
    let token_hash = ApiKeyTokenHash(hash_api_key_token(&raw_token));

    let api_key = ApiKey {
        id: ApiKeyId::new(),
        identity_id: identity.id,
        identity_security_stamp: identity.session_security_stamp,
        name,
        token_hash,
        token_hint,
        scope,
        created_at: now,
        last_used_at: None,
        expires_at,
        revoked_at: None,
    };

    Ok((ApiKeyToken(raw_token), api_key))
}

pub fn hash_api_key_token(token: &str) -> String {
    use sha2::{Digest, Sha256};

    let mut hasher = Sha256::new();
    hasher.update(token.as_bytes());
    hex::encode(hasher.finalize())
}

pub fn create_session(
    identity: &Identity,
    policy: &SessionPolicy,
    now: DateTime<Utc>,
) -> Result<(SessionToken, Session), AuthError> {
    use rand::RngCore;

    let mut bytes = [0u8; 32];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    let raw_token = SessionToken(base64::Engine::encode(
        &base64::engine::general_purpose::URL_SAFE_NO_PAD,
        bytes,
    ));
    let token_hash = SessionTokenHash(hash_session_token(&raw_token.0));

    let session = Session {
        id: Uuid::new_v4(),
        identity_id: identity.id,
        identity_security_stamp: identity.session_security_stamp,
        session_token_hash: token_hash,
        created_at: now,
        last_seen_at: now,
        expires_at: policy.expires_at(now),
        revoked_at: None,
    };

    Ok((raw_token, session))
}

pub fn hash_session_token(token: &str) -> String {
    use sha2::{Digest, Sha256};

    let mut hasher = Sha256::new();
    hasher.update(token.as_bytes());
    hex::encode(hasher.finalize())
}

#[derive(Debug, thiserror::Error)]
pub enum AuthError {
    #[error("invalid_credentials")]
    InvalidCredentials,
    #[error("invalid_password")]
    InvalidPassword,
    #[error("identity_disabled")]
    IdentityDisabled,
    #[error("identity_not_found")]
    IdentityNotFound,
    #[error("session_not_found")]
    SessionNotFound,
    #[error("session_expired")]
    SessionExpired,
    #[error("session_revoked")]
    SessionRevoked,
    #[error("admin_already_exists")]
    AdminAlreadyExists,
    #[error("username_taken")]
    UsernameTaken,
    #[error("unauthorized")]
    Unauthorized,
    #[error("invalid_api_key")]
    InvalidApiKey,
    #[error("api_key_expired")]
    ApiKeyExpired,
    #[error("api_key_revoked")]
    ApiKeyRevoked,
    #[error("api_key_not_found")]
    ApiKeyNotFound,
    #[error("api_key_limit_reached")]
    ApiKeyLimitReached,
    #[error("invalid_api_key_name")]
    InvalidApiKeyName,
    #[error("invalid_api_key_scope")]
    InvalidApiKeyScope,
    #[error("invalid_api_key_expiry")]
    InvalidApiKeyExpiry,
    #[error("insufficient_scope")]
    InsufficientScope,
    #[error("database: {0}")]
    Database(#[from] sqlx::Error),
    #[error("credential_processing_failed")]
    CredentialProcessingFailed,
    #[error("internal: {0}")]
    Internal(String),
}

pub struct UserWithProfile {
    pub identity: Identity,
    pub profile: UserProfile,
}

pub trait PasswordHasher: Send + Sync {
    fn hash(&self, password: &NewPassword) -> Result<PasswordHash, AuthError>;
}

pub trait CredentialVerifier: Send + Sync {
    fn verify(&self, password: &Password, expected_hash: &PasswordHash) -> Result<bool, AuthError>;
}

#[async_trait]
pub trait IdentityRepo: Send + Sync {
    async fn find_by_username(&self, username: &str) -> Result<Option<Identity>, AuthError>;
    async fn find_by_id(&self, id: IdentityId) -> Result<Option<Identity>, AuthError>;
    async fn find_by_ids(&self, ids: &[IdentityId]) -> Result<Vec<Identity>, AuthError>;
    async fn create(&self, identity: &Identity) -> Result<(), AuthError>;
    async fn update(&self, identity: &Identity) -> Result<(), AuthError>;
    async fn exists_admin(&self) -> Result<bool, AuthError>;
}

#[async_trait]
pub trait SessionRepo: Send + Sync {
    async fn create(&self, session: &Session) -> Result<(), AuthError>;
    async fn find_by_token_hash(&self, token_hash: &str) -> Result<Option<Session>, AuthError>;
    async fn update(&self, session: &Session) -> Result<(), AuthError>;
}

#[async_trait]
pub trait ApiKeyRepo: Send + Sync {
    async fn create(&self, key: &ApiKey) -> Result<(), AuthError>;
    async fn find_by_token_hash(&self, token_hash: &str) -> Result<Option<ApiKey>, AuthError>;
    async fn find_by_id(&self, id: ApiKeyId) -> Result<Option<ApiKey>, AuthError>;
    async fn find_by_id_and_identity_id(
        &self,
        id: ApiKeyId,
        identity_id: IdentityId,
    ) -> Result<Option<ApiKey>, AuthError>;
    async fn list_by_identity_id(&self, id: IdentityId) -> Result<Vec<ApiKey>, AuthError>;
    async fn update(&self, key: &ApiKey) -> Result<(), AuthError>;
}

#[async_trait]
pub trait UserProfileRepo: Send + Sync {
    async fn find_by_identity_id(
        &self,
        identity_id: IdentityId,
    ) -> Result<Option<UserProfile>, AuthError>;
    async fn find_by_id(&self, id: Uuid) -> Result<Option<UserProfile>, AuthError>;
    async fn create(&self, profile: &UserProfile) -> Result<(), AuthError>;
    async fn list_all(&self) -> Result<Vec<UserProfile>, AuthError>;
}

// ---- OAuth ----

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct OAuthCodeHash(pub String);

impl OAuthCodeHash {
    pub fn of(raw: &str) -> Self {
        use sha2::{Digest, Sha256};

        let mut hasher = Sha256::new();
        hasher.update(raw.as_bytes());
        Self(hex::encode(hasher.finalize()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

pub fn generate_authorization_code() -> String {
    use rand::RngCore;

    let mut bytes = [0u8; 32];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    base64::Engine::encode(&base64::engine::general_purpose::URL_SAFE_NO_PAD, bytes)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthAuthorizationCode {
    pub code_hash: OAuthCodeHash,
    pub identity_id: IdentityId,
    pub client_id: String,
    pub client_name: String,
    pub redirect_uri: String,
    pub code_challenge: String,
    pub scope: ApiKeyScope,
    pub resource: Option<String>,
    pub created_at: DateTime<Utc>,
    pub expires_at: DateTime<Utc>,
    pub consumed_at: Option<DateTime<Utc>>,
    pub replayed_at: Option<DateTime<Utc>>,
    pub api_key_id: Option<ApiKeyId>,
}

impl OAuthAuthorizationCode {
    pub fn is_expired(&self, now: DateTime<Utc>) -> bool {
        now >= self.expires_at
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AuthorizationCodeConsumption {
    Consumed(OAuthAuthorizationCode),
    AlreadyConsumed(OAuthAuthorizationCode),
    NotFoundOrExpired,
}

#[async_trait]
pub trait OAuthCodeRepo: Send + Sync {
    async fn create(&self, code: &OAuthAuthorizationCode) -> Result<(), AuthError>;
    async fn consume(
        &self,
        hash: &OAuthCodeHash,
        now: DateTime<Utc>,
    ) -> Result<AuthorizationCodeConsumption, AuthError>;
    /// Attaches the minted key to the code row in a single statement and
    /// returns whether the code had already been flagged as replayed at the
    /// moment of attaching.
    async fn attach_api_key(
        &self,
        hash: &OAuthCodeHash,
        key_id: ApiKeyId,
    ) -> Result<bool, AuthError>;
    /// Flags the code as replayed (idempotently) and returns the key id
    /// attached so far (`None` if the winner has not attached yet or the
    /// code is unknown).
    async fn mark_replayed(
        &self,
        hash: &OAuthCodeHash,
        now: DateTime<Utc>,
    ) -> Result<Option<ApiKeyId>, AuthError>;
    async fn delete_expired_before(&self, cutoff: DateTime<Utc>) -> Result<u64, AuthError>;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClientMetadata {
    pub client_id: String,
    pub client_name: String,
    pub redirect_uris: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ClientMetadataFetchError {
    #[error("client_metadata_fetch_failed")]
    Transport(String),
    #[error("client_metadata_unexpected_status")]
    UnexpectedStatus(u16),
    #[error("client_metadata_response_too_large")]
    BodyTooLarge,
    #[error("client_metadata_invalid_content_type")]
    InvalidContentType,
}

#[async_trait]
pub trait ClientMetadataFetcher: Send + Sync {
    async fn fetch(&self, url: &url::Url) -> Result<Vec<u8>, ClientMetadataFetchError>;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthAuthorizationRequest {
    pub client_id: String,
    pub redirect_uri: String,
    pub code_challenge: String,
    pub scope: ApiKeyScope,
    pub resource: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidatedAuthorization {
    pub client_id: String,
    pub client_name: String,
    pub redirect_uri: String,
    pub code_challenge: String,
    pub scope: ApiKeyScope,
    pub resource: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum OAuthAuthorizeError {
    #[error("invalid_client")]
    InvalidClient,
    #[error("invalid_redirect_uri")]
    InvalidRedirectUri,
    #[error("client_metadata_unavailable")]
    ClientMetadataUnavailable,
    #[error("oauth_disabled")]
    Disabled,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum OAuthRedirectError {
    #[error("invalid_request")]
    InvalidRequest,
    #[error("invalid_scope")]
    InvalidScope,
    #[error("invalid_target")]
    InvalidTarget,
    #[error("access_denied")]
    AccessDenied,
    #[error("unsupported_response_type")]
    UnsupportedResponseType,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum OAuthTokenError {
    #[error("invalid_request")]
    InvalidRequest,
    #[error("invalid_grant")]
    InvalidGrant,
    #[error("unsupported_grant_type")]
    UnsupportedGrantType,
    #[error("invalid_target")]
    InvalidTarget,
    #[error("temporarily_unavailable")]
    TemporarilyUnavailable,
    #[error("server_error")]
    ServerError,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ClientIdError {
    #[error("client_id_too_long")]
    TooLong,
    #[error("invalid_client_id")]
    InvalidUrl,
    #[error("client_id_must_be_https")]
    NotHttps,
    #[error("client_id_userinfo_not_allowed")]
    UserinfoNotAllowed,
    #[error("client_id_fragment_not_allowed")]
    FragmentNotAllowed,
    #[error("client_id_path_required")]
    RootPath,
    #[error("client_id_invalid_port")]
    InvalidPort,
    #[error("client_id_ip_literal_not_allowed")]
    IpLiteralHost,
    #[error("invalid_client_id_host")]
    InvalidHost,
    #[error("client_id_host_not_allowed")]
    HostNotAllowed,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ClientMetadataError {
    #[error("invalid_client_metadata")]
    InvalidJson,
    #[error("client_metadata_not_an_object")]
    NotAnObject,
    #[error("client_metadata_missing_client_id")]
    MissingClientId,
    #[error("client_metadata_client_id_mismatch")]
    ClientIdMismatch,
    #[error("invalid_redirect_uris")]
    InvalidRedirectUris,
    #[error("invalid_token_endpoint_auth_method")]
    InvalidTokenEndpointAuthMethod,
    #[error("invalid_grant_types")]
    InvalidGrantTypes,
    #[error("invalid_response_types")]
    InvalidResponseTypes,
}

pub fn is_valid_pkce_verifier(verifier: &str) -> bool {
    (43..=128).contains(&verifier.len())
        && verifier
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~'))
}

pub fn is_valid_code_challenge(challenge: &str) -> bool {
    challenge.len() == 43
        && challenge
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

fn oauth_constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

pub fn pkce_challenge_matches(verifier: &str, challenge: &str) -> bool {
    use sha2::{Digest, Sha256};

    let digest = Sha256::digest(verifier.as_bytes());
    let computed =
        base64::Engine::encode(&base64::engine::general_purpose::URL_SAFE_NO_PAD, digest);
    oauth_constant_time_eq(computed.as_bytes(), challenge.as_bytes())
}

fn oauth_raw_contains_forbidden_uri_chars(raw: &str) -> bool {
    raw.chars()
        .any(|c| c.is_control() || c.is_whitespace() || c == '\\')
}

fn oauth_raw_authority(raw: &str) -> Option<&str> {
    let (_, rest) = raw.split_once("://")?;
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    Some(&rest[..end])
}

fn oauth_raw_host(raw: &str) -> Option<String> {
    let authority = oauth_raw_authority(raw)?;
    let hostport = authority.rsplit('@').next()?;
    if let Some(rest) = hostport.strip_prefix('[') {
        let close = rest.find(']')?;
        Some(hostport[..close + 2].to_ascii_lowercase())
    } else {
        Some(hostport.split(':').next()?.to_ascii_lowercase())
    }
}

pub fn validate_client_id_url(
    client_id: &str,
    allowed_hosts: &[String],
) -> Result<url::Url, ClientIdError> {
    if client_id.len() > 512 {
        return Err(ClientIdError::TooLong);
    }
    if client_id.is_empty() || oauth_raw_contains_forbidden_uri_chars(client_id) {
        return Err(ClientIdError::InvalidUrl);
    }
    // No query, fragment, or userinfo in any form: `@`, `?` and `#` anywhere
    // in the raw string are rejected, which also rejects an empty userinfo
    // (`https://@opencode.ai/...`) that URL parsing would otherwise accept.
    if client_id.contains('@') || client_id.contains('?') || client_id.contains('#') {
        return Err(ClientIdError::InvalidUrl);
    }
    if oauth_raw_authority(client_id).is_none() {
        return Err(ClientIdError::InvalidUrl);
    }
    let parsed = url::Url::parse(client_id).map_err(|_| ClientIdError::InvalidUrl)?;
    if parsed.scheme() != "https" {
        return Err(ClientIdError::NotHttps);
    }
    if parsed.query().is_some() {
        return Err(ClientIdError::InvalidUrl);
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(ClientIdError::UserinfoNotAllowed);
    }
    if parsed.fragment().is_some() {
        return Err(ClientIdError::FragmentNotAllowed);
    }
    match parsed.port() {
        None | Some(443) => {}
        Some(_) => return Err(ClientIdError::InvalidPort),
    }
    let domain = match parsed.host() {
        Some(url::Host::Domain(domain)) => domain.to_string(),
        Some(url::Host::Ipv4(_)) | Some(url::Host::Ipv6(_)) => {
            return Err(ClientIdError::IpLiteralHost);
        }
        None => return Err(ClientIdError::InvalidHost),
    };
    if domain.is_empty()
        || domain.contains("..")
        || domain.starts_with('.')
        || domain.ends_with('.')
    {
        return Err(ClientIdError::InvalidHost);
    }
    let raw_host = oauth_raw_host(client_id).ok_or(ClientIdError::InvalidHost)?;
    if raw_host.contains('%') || raw_host.contains("..") {
        return Err(ClientIdError::InvalidHost);
    }
    if matches!(parsed.path(), "" | "/") {
        return Err(ClientIdError::RootPath);
    }
    let domain = domain.to_ascii_lowercase();
    if !allowed_hosts
        .iter()
        .any(|host| host.to_ascii_lowercase() == domain)
    {
        return Err(ClientIdError::HostNotAllowed);
    }
    Ok(parsed)
}

fn oauth_client_metadata_fallback_name(client_id: &str) -> String {
    url::Url::parse(client_id)
        .ok()
        .and_then(|url| url.host_str().map(|host| host.to_ascii_lowercase()))
        .unwrap_or_else(|| client_id.to_string())
}

fn oauth_client_metadata_name_char_is_forbidden(c: char) -> bool {
    c.is_control()
        || matches!(
            c,
            '\u{00A0}'
                | '\u{00AD}'
                | '\u{034F}'
                | '\u{061C}'
                | '\u{115F}'..='\u{1160}'
                | '\u{17B4}'..='\u{17B5}'
                | '\u{180E}'
                | '\u{2000}'..='\u{200F}'
                | '\u{2028}'..='\u{202E}'
                | '\u{2060}'..='\u{206F}'
                | '\u{2800}'
                | '\u{3000}'
                | '\u{3164}'
                | '\u{FE00}'..='\u{FE0F}'
                | '\u{FEFF}'
                | '\u{FFA0}'
                | '\u{FFF9}'..='\u{FFFB}'
                | '\u{E0000}'..='\u{E007F}'
        )
}

fn oauth_client_metadata_safe_name(value: Option<&serde_json::Value>, client_id: &str) -> String {
    match value {
        Some(serde_json::Value::String(raw)) => {
            let trimmed = raw.trim();
            if trimmed.is_empty()
                || trimmed.chars().count() > 64
                || trimmed
                    .chars()
                    .any(oauth_client_metadata_name_char_is_forbidden)
            {
                oauth_client_metadata_fallback_name(client_id)
            } else {
                trimmed.to_string()
            }
        }
        _ => oauth_client_metadata_fallback_name(client_id),
    }
}

pub fn parse_client_metadata(
    client_id: &str,
    body: &[u8],
) -> Result<ClientMetadata, ClientMetadataError> {
    let value: serde_json::Value =
        serde_json::from_slice(body).map_err(|_| ClientMetadataError::InvalidJson)?;
    let object = value.as_object().ok_or(ClientMetadataError::NotAnObject)?;

    let document_client_id = object
        .get("client_id")
        .ok_or(ClientMetadataError::MissingClientId)?
        .as_str()
        .ok_or(ClientMetadataError::ClientIdMismatch)?;
    if document_client_id != client_id {
        return Err(ClientMetadataError::ClientIdMismatch);
    }

    let redirect_value = object
        .get("redirect_uris")
        .ok_or(ClientMetadataError::InvalidRedirectUris)?;
    let redirect_array = redirect_value
        .as_array()
        .ok_or(ClientMetadataError::InvalidRedirectUris)?;
    if redirect_array.is_empty() || redirect_array.len() > 10 {
        return Err(ClientMetadataError::InvalidRedirectUris);
    }
    let mut redirect_uris = Vec::with_capacity(redirect_array.len());
    for entry in redirect_array {
        let uri = entry
            .as_str()
            .filter(|uri| !uri.trim().is_empty())
            .ok_or(ClientMetadataError::InvalidRedirectUris)?;
        redirect_uris.push(uri.to_string());
    }

    if let Some(method) = object.get("token_endpoint_auth_method")
        && method.as_str() != Some("none")
    {
        return Err(ClientMetadataError::InvalidTokenEndpointAuthMethod);
    }

    if let Some(grant_types) = object.get("grant_types") {
        let array = grant_types
            .as_array()
            .ok_or(ClientMetadataError::InvalidGrantTypes)?;
        if array.iter().any(|entry| !entry.is_string())
            || !array
                .iter()
                .any(|entry| entry.as_str() == Some("authorization_code"))
        {
            return Err(ClientMetadataError::InvalidGrantTypes);
        }
    }

    if let Some(response_types) = object.get("response_types") {
        let array = response_types
            .as_array()
            .ok_or(ClientMetadataError::InvalidResponseTypes)?;
        if array.iter().any(|entry| !entry.is_string())
            || !array.iter().any(|entry| entry.as_str() == Some("code"))
        {
            return Err(ClientMetadataError::InvalidResponseTypes);
        }
    }

    let client_name = oauth_client_metadata_safe_name(object.get("client_name"), client_id);

    Ok(ClientMetadata {
        client_id: client_id.to_string(),
        client_name,
        redirect_uris,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LoopbackHostKind {
    Ipv4,
    Localhost,
    Ipv6,
}

fn oauth_canonical_loopback_kind(raw: &str, parsed: &url::Url) -> Option<LoopbackHostKind> {
    if parsed.scheme() != "http" {
        return None;
    }
    let raw_host = oauth_raw_host(raw)?;
    let kind = match raw_host.as_str() {
        "127.0.0.1" => LoopbackHostKind::Ipv4,
        "localhost" => LoopbackHostKind::Localhost,
        "[::1]" => LoopbackHostKind::Ipv6,
        _ => return None,
    };
    let parsed_matches = match (kind, parsed.host()?) {
        (LoopbackHostKind::Ipv4, url::Host::Ipv4(ip)) => {
            ip == std::net::Ipv4Addr::new(127, 0, 0, 1)
        }
        (LoopbackHostKind::Localhost, url::Host::Domain(domain)) => {
            domain.eq_ignore_ascii_case("localhost")
        }
        (LoopbackHostKind::Ipv6, url::Host::Ipv6(ip)) => {
            ip == std::net::Ipv6Addr::from([0, 0, 0, 0, 0, 0, 0, 1])
        }
        _ => false,
    };
    parsed_matches.then_some(kind)
}

fn oauth_url_has_userinfo_or_fragment(parsed: &url::Url) -> bool {
    !parsed.username().is_empty() || parsed.password().is_some() || parsed.fragment().is_some()
}

fn oauth_query_is_empty(parsed: &url::Url) -> bool {
    parsed.query().is_none_or(|query| query.is_empty())
}

/// Raw path of a URI exactly as written: everything between the authority
/// and any `?`/`#`/end. A URI with no `/` after the authority has path `/`.
fn oauth_raw_path(raw: &str) -> &str {
    let Some((_, rest)) = raw.split_once("://") else {
        return "/";
    };
    let Some(first) = rest.find(['/', '?', '#']) else {
        return "/";
    };
    if rest.as_bytes()[first] != b'/' {
        return "/";
    }
    let end = rest[first..]
        .find(['?', '#'])
        .map(|offset| first + offset)
        .unwrap_or(rest.len());
    &rest[first..end]
}

fn oauth_raw_port_is_valid(raw: &str) -> bool {
    let Some(authority) = oauth_raw_authority(raw) else {
        return false;
    };
    let port: Option<&str> = if let Some(rest) = authority.strip_prefix('[') {
        let Some(close) = rest.find(']') else {
            return false;
        };
        match rest[close + 1..].strip_prefix(':') {
            Some(port) => Some(port),
            None if close + 1 == rest.len() => None,
            None => return false,
        }
    } else {
        authority.split_once(':').map(|(_, port)| port)
    };
    match port {
        None => true,
        Some(port) if port.is_empty() || !port.bytes().all(|b| b.is_ascii_digit()) => false,
        Some(port) => port
            .parse::<u32>()
            .is_ok_and(|value| (1..=65535).contains(&value)),
    }
}

fn oauth_single_redirect_uri_matches(requested: &str, listed: &str) -> bool {
    if requested.is_empty()
        || listed.is_empty()
        || oauth_raw_contains_forbidden_uri_chars(requested)
        || oauth_raw_contains_forbidden_uri_chars(listed)
    {
        return false;
    }
    let Some(requested_authority) = oauth_raw_authority(requested) else {
        return false;
    };
    let Some(listed_authority) = oauth_raw_authority(listed) else {
        return false;
    };
    if requested_authority.contains('@')
        || requested_authority.contains('%')
        || listed_authority.contains('@')
        || listed_authority.contains('%')
    {
        return false;
    }
    let Ok(requested_url) = url::Url::parse(requested) else {
        return false;
    };
    let Ok(listed_url) = url::Url::parse(listed) else {
        return false;
    };
    if oauth_url_has_userinfo_or_fragment(&requested_url)
        || oauth_url_has_userinfo_or_fragment(&listed_url)
    {
        return false;
    }

    let requested_loopback = oauth_canonical_loopback_kind(requested, &requested_url);
    let listed_loopback = oauth_canonical_loopback_kind(listed, &listed_url);
    if requested_loopback.is_some() || listed_loopback.is_some() {
        // Compare raw paths byte-for-byte (never the URL-normalised path):
        // `%2e`/`%2f` tricks, dot segments and `//` therefore cannot match
        // a clean listed path, and any `%` in the requested path is rejected
        // outright. The requested port, when present, must be numeric and
        // in 1..=65535.
        let requested_raw_path = oauth_raw_path(requested);
        return requested_loopback.is_some()
            && listed_loopback.is_some()
            && requested_loopback == listed_loopback
            && oauth_raw_port_is_valid(requested)
            && !requested_raw_path.contains('%')
            && !requested_raw_path.contains('\\')
            && requested_raw_path == oauth_raw_path(listed)
            && oauth_query_is_empty(&requested_url)
            && oauth_query_is_empty(&listed_url);
    }

    requested_url.scheme() == "https" && listed_url.scheme() == "https" && requested == listed
}

pub fn redirect_uri_allowed(requested: &str, listed: &[String]) -> bool {
    listed
        .iter()
        .any(|candidate| oauth_single_redirect_uri_matches(requested, candidate))
}

#[cfg(test)]
mod tests {
    use rstest::rstest;

    use super::*;

    #[test]
    fn password_change_and_disable_rotate_the_session_security_stamp() {
        let now = Utc::now();
        let identity = Identity::new_user(
            Username::new("tester").unwrap(),
            PasswordHash("old-hash".into()),
            now,
        );

        let password_changed =
            identity.change_password(PasswordHash("new-hash".into()), now + Duration::seconds(1));
        assert_ne!(
            password_changed.session_security_stamp,
            identity.session_security_stamp
        );

        let disabled = password_changed.disable(now + Duration::seconds(2));
        assert_ne!(
            disabled.session_security_stamp,
            password_changed.session_security_stamp
        );

        let enabled = disabled.enable(now + Duration::seconds(3));
        assert_eq!(
            enabled.session_security_stamp,
            disabled.session_security_stamp
        );
    }

    #[test]
    fn session_is_revoked_when_its_identity_rotates_the_security_stamp() {
        let now = Utc::now();
        let identity = Identity::new_user(
            Username::new("tester").unwrap(),
            PasswordHash("hash".into()),
            now,
        );
        let (_, session) = create_session(
            &identity,
            &SessionPolicy::new(Duration::hours(1)).unwrap(),
            now,
        )
        .unwrap();

        assert!(!session.is_revoked_for(&identity));
        assert!(session.revoke(now).is_revoked_for(&identity));

        let identity = identity.disable(now + Duration::seconds(1));

        assert!(session.is_revoked_for(&identity));
        assert!(matches!(
            session.ensure_usable_for(&identity, now),
            Err(AuthError::SessionRevoked)
        ));
    }

    #[rstest]
    #[case::below_minimum(7, false)]
    #[case::minimum(8, true)]
    #[case::maximum(256, true)]
    #[case::above_maximum(257, false)]
    fn new_password_enforces_length_boundaries(#[case] length: usize, #[case] accepted: bool) {
        match NewPassword::new("a".repeat(length)) {
            Ok(_) => assert!(
                accepted,
                "{length}-character password should have been rejected"
            ),
            Err(AuthError::InvalidPassword) => assert!(
                !accepted,
                "{length}-character password should have been accepted"
            ),
            Err(error) => panic!("{length}-character password returned {error:?}"),
        }
    }

    #[rstest]
    #[case::positive(Duration::seconds(1), true)]
    #[case::zero(Duration::zero(), false)]
    #[case::negative(Duration::seconds(-1), false)]
    fn session_policy_requires_a_positive_lifetime(
        #[case] lifetime: Duration,
        #[case] accepted: bool,
    ) {
        match SessionPolicy::new(lifetime) {
            Ok(_) => {
                assert!(accepted, "{lifetime:?} should have been rejected");
            }
            Err(InvalidSessionLifetime) => {
                assert!(!accepted, "{lifetime:?} should have been accepted");
            }
        }
    }

    fn api_key_fixture() -> (Identity, ApiKey) {
        let now = Utc::now();
        let identity = Identity::new_user(
            Username::new("api-key-user").unwrap(),
            PasswordHash("hash".into()),
            now,
        );
        let (_, api_key) = create_api_key(
            &identity,
            ApiKeyName::new("Script").unwrap(),
            ApiKeyScope::Read,
            None,
            now,
        )
        .unwrap();
        (identity, api_key)
    }

    #[test]
    fn api_key_token_has_prefix_length_hint_and_deterministic_hash() {
        let (identity, api_key) = api_key_fixture();
        let now = Utc::now();
        let (token, key) = create_api_key(
            &identity,
            ApiKeyName::new("Script").unwrap(),
            ApiKeyScope::ReadWrite,
            None,
            now,
        )
        .unwrap();

        assert!(token.0.starts_with(API_KEY_TOKEN_PREFIX));
        assert_eq!(token.0.len(), 53);
        assert_eq!(key.token_hint, token.0.chars().take(18).collect::<String>());
        assert_eq!(key.token_hash.0, hash_api_key_token(&token.0));
        assert_eq!(key.token_hash.0, hash_api_key_token(&token.0));
        assert_eq!(key.token_hash.0.len(), 64);
        assert_ne!(key.token_hash.0, token.0);
        assert_ne!(api_key.token_hash.0, key.token_hash.0);
    }

    #[rstest]
    #[case::trims_surrounding_whitespace("  Script  ", "Script")]
    #[case::unicode_text("Café 日本語 key", "Café 日本語 key")]
    #[case::family_emoji_with_joiners(
        "family 👨\u{200D}👩\u{200D}👧",
        "family 👨\u{200D}👩\u{200D}👧"
    )]
    #[case::hindi_with_zero_width_non_joiner("हिन्दी\u{200C}key", "हिन्दी\u{200C}key")]
    #[case::maximum_length(
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    )]
    fn api_key_name_accepts_and_normalizes_visible_names(
        #[case] raw: &str,
        #[case] expected: &str,
    ) {
        assert_eq!(ApiKeyName::new(raw).unwrap().as_str(), expected);
    }

    #[rstest]
    #[case::whitespace_only("   ")]
    #[case::above_maximum_length(
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    )]
    #[case::newline_control("bad\nname")]
    #[case::zero_width_space("zero\u{200B}width")]
    #[case::left_to_right_mark("left\u{200E}mark")]
    #[case::right_to_left_mark("right\u{200F}mark")]
    #[case::line_separator("line\u{2028}separator")]
    #[case::paragraph_separator("paragraph\u{2029}separator")]
    #[case::left_to_right_embedding("embed\u{202A}ding")]
    #[case::right_to_left_override("override\u{202E}ding")]
    #[case::word_joiner("word\u{2060}joiner")]
    #[case::byte_order_mark("bom\u{FEFF}mark")]
    #[case::soft_hyphen("soft\u{00AD}hyphen")]
    #[case::zero_width_non_joiner_only("\u{200C}")]
    #[case::zero_width_joiner_only("\u{200D}")]
    #[case::whitespace_wrapped_zero_width_non_joiner(" \u{200C} ")]
    fn api_key_name_rejects_empty_oversized_and_invisible_names(#[case] raw: &str) {
        assert!(
            matches!(ApiKeyName::new(raw), Err(AuthError::InvalidApiKeyName)),
            "expected {raw:?} to be rejected"
        );
    }

    #[rstest]
    #[case::future(Some(Duration::seconds(1)), true)]
    #[case::now(Some(Duration::zero()), false)]
    #[case::past(Some(Duration::seconds(-1)), false)]
    #[case::no_expiry(None, true)]
    fn api_key_expiry_must_be_in_the_future(
        #[case] offset: Option<Duration>,
        #[case] accepted: bool,
    ) {
        let now = Utc::now();
        let identity = Identity::new_user(
            Username::new("expiry-user").unwrap(),
            PasswordHash("hash".into()),
            now,
        );
        let expires_at = offset.map(|offset| now + offset);

        match create_api_key(
            &identity,
            ApiKeyName::new("Script").unwrap(),
            ApiKeyScope::Read,
            expires_at,
            now,
        ) {
            Ok((_, key)) => {
                assert!(accepted, "expiry {expires_at:?} should have been rejected");
                assert_eq!(key.expires_at, expires_at);
            }
            Err(AuthError::InvalidApiKeyExpiry) => {
                assert!(!accepted, "expiry {expires_at:?} should have been accepted");
            }
            Err(error) => panic!("expiry {expires_at:?} returned {error:?}"),
        }
    }

    #[derive(Clone, Copy, Debug)]
    enum ApiKeyUsabilityCase {
        Valid,
        Revoked,
        Expired,
        SecurityStampMismatch,
    }

    #[rstest]
    #[case::valid(ApiKeyUsabilityCase::Valid)]
    #[case::revoked(ApiKeyUsabilityCase::Revoked)]
    #[case::expired(ApiKeyUsabilityCase::Expired)]
    #[case::security_stamp_mismatch(ApiKeyUsabilityCase::SecurityStampMismatch)]
    fn api_key_usability_rejects_revoked_expired_and_stamp_mismatch(
        #[case] case: ApiKeyUsabilityCase,
    ) {
        let (identity, api_key) = api_key_fixture();
        let now = Utc::now();

        let (identity, api_key) = match case {
            ApiKeyUsabilityCase::Valid => (identity, api_key),
            ApiKeyUsabilityCase::Revoked => (identity, api_key.revoke(now)),
            ApiKeyUsabilityCase::Expired => (
                identity,
                ApiKey {
                    expires_at: Some(now - Duration::seconds(1)),
                    ..api_key
                },
            ),
            ApiKeyUsabilityCase::SecurityStampMismatch => (identity.disable(now), api_key),
        };

        match (case, api_key.ensure_usable_for(&identity, now)) {
            (ApiKeyUsabilityCase::Valid, Ok(())) => {
                assert!(api_key.is_usable_for(&identity, now));
            }
            (ApiKeyUsabilityCase::Revoked, Err(AuthError::ApiKeyRevoked)) => {
                assert!(!api_key.is_usable_for(&identity, now));
            }
            (ApiKeyUsabilityCase::Expired, Err(AuthError::ApiKeyExpired)) => {
                assert!(!api_key.is_usable_for(&identity, now));
            }
            (ApiKeyUsabilityCase::SecurityStampMismatch, Err(AuthError::InvalidApiKey)) => {
                assert!(!api_key.is_usable_for(&identity, now));
            }
            (case, result) => panic!("{case:?} key returned {result:?}"),
        }
    }

    #[test]
    fn api_key_last_used_refresh_respects_the_threshold() {
        let (_, api_key) = api_key_fixture();
        let now = Utc::now();
        let threshold = Duration::seconds(60);

        assert!(api_key.should_refresh_last_used(now, threshold));
        let recently_used = api_key.record_used(now);
        assert!(!recently_used.should_refresh_last_used(now + Duration::seconds(30), threshold));
        assert!(recently_used.should_refresh_last_used(now + Duration::seconds(60), threshold));
    }

    #[test]
    fn api_key_capacity_counts_only_usable_keys() {
        let now = Utc::now();
        let identity = Identity::new_user(
            Username::new("api-key-capacity").unwrap(),
            PasswordHash("hash".into()),
            now,
        );
        let name = || ApiKeyName::new("Capacity").unwrap();
        let create = || {
            create_api_key(&identity, name(), ApiKeyScope::Read, None, now)
                .unwrap()
                .1
        };

        let mut keys: Vec<ApiKey> = (0..MAX_ACTIVE_API_KEYS - 1).map(|_| create()).collect();

        keys.push(create().revoke(now));

        let mut expired = create();
        expired.expires_at = Some(now - Duration::seconds(1));
        keys.push(expired);

        let mut old_stamp = create();
        old_stamp.identity_security_stamp = SessionSecurityStamp::new();
        keys.push(old_stamp);

        assert!(ensure_api_key_capacity(&keys, &identity, now).is_ok());

        keys.push(create());

        assert!(matches!(
            ensure_api_key_capacity(&keys, &identity, now),
            Err(AuthError::ApiKeyLimitReached)
        ));
    }

    #[rstest]
    #[case::read("read", Ok(ApiKeyScope::Read))]
    #[case::read_write("read_write", Ok(ApiKeyScope::ReadWrite))]
    #[case::admin_rejected("admin", Err(AuthError::InvalidApiKeyScope))]
    fn api_key_scope_parses_known_values_only(
        #[case] raw: &str,
        #[case] expected: Result<ApiKeyScope, AuthError>,
    ) {
        match (raw.parse::<ApiKeyScope>(), expected) {
            (Ok(actual), Ok(expected)) => assert_eq!(actual, expected),
            (Err(AuthError::InvalidApiKeyScope), Err(AuthError::InvalidApiKeyScope)) => {}
            (actual, expected) => {
                panic!("parsing {raw:?} returned {actual:?}, expected {expected:?}")
            }
        }
    }
}

#[cfg(test)]
mod oauth_tests {
    use rstest::rstest;

    use super::*;

    fn oauth_code_fixture(expires_at: DateTime<Utc>) -> OAuthAuthorizationCode {
        let now = DateTime::from_timestamp(1_780_000_000, 0).unwrap();
        OAuthAuthorizationCode {
            code_hash: OAuthCodeHash::of("raw-code"),
            identity_id: IdentityId::from(Uuid::nil()),
            client_id: "https://opencode.ai/client".to_string(),
            client_name: "OpenCode".to_string(),
            redirect_uri: "http://127.0.0.1:1234/callback".to_string(),
            code_challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM".to_string(),
            scope: ApiKeyScope::ReadWrite,
            resource: None,
            created_at: now,
            expires_at,
            consumed_at: None,
            replayed_at: None,
            api_key_id: None,
        }
    }

    #[test]
    fn oauth_authorization_code_hash_is_hex_sha256_of_the_raw_code() {
        assert_eq!(
            OAuthCodeHash::of("").0,
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(OAuthCodeHash::of("raw-code"), OAuthCodeHash::of("raw-code"));
        assert_ne!(
            OAuthCodeHash::of("raw-code"),
            OAuthCodeHash::of("other-code")
        );
        assert_eq!(OAuthCodeHash::of("raw-code").0.len(), 64);
        assert!(
            OAuthCodeHash::of("raw-code")
                .0
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        );
    }

    #[test]
    fn generated_authorization_code_is_43_char_base64url_and_unique() {
        let first = generate_authorization_code();
        let second = generate_authorization_code();
        assert_eq!(first.len(), 43);
        assert_eq!(second.len(), 43);
        assert_ne!(first, second);
        assert!(
            first
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        );
        assert!(is_valid_code_challenge(&first));
    }

    #[rstest]
    #[case::expires_in_future(1, false)]
    #[case::expires_exactly_now(0, true)]
    #[case::expired_in_past(-1, true)]
    fn oauth_authorization_code_expiry_boundary(
        #[case] offset_seconds: i64,
        #[case] expired: bool,
    ) {
        let now = DateTime::from_timestamp(1_780_000_000, 0).unwrap();
        let code = oauth_code_fixture(now + Duration::seconds(offset_seconds));
        assert_eq!(code.is_expired(now), expired);
    }

    #[test]
    fn pkce_challenge_matches_rfc7636_appendix_b_vector() {
        assert!(pkce_challenge_matches(
            "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        ));
    }

    #[rstest]
    #[case::wrong_verifier(
        "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXj",
        "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
    )]
    #[case::wrong_challenge_last_char(
        "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
        "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cN"
    )]
    #[case::short_challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", "E9Melhoa2")]
    #[case::long_padded_challenge(
        "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
        "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM="
    )]
    #[case::empty_verifier("", "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")]
    #[case::empty_challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", "")]
    fn pkce_challenge_matches_rejects_mismatches(#[case] verifier: &str, #[case] challenge: &str) {
        assert!(!pkce_challenge_matches(verifier, challenge));
    }

    #[rstest]
    #[case::minimum_length("a".repeat(43), true)]
    #[case::maximum_length("a".repeat(128), true)]
    #[case::all_allowed_punctuation("-._~".repeat(20), true)]
    #[case::too_short("a".repeat(42), false)]
    #[case::too_long("a".repeat(129), false)]
    #[case::empty("", false)]
    #[case::space("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa a", false)]
    #[case::plus("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa+", false)]
    #[case::slash("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/", false)]
    #[case::equals("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa=", false)]
    #[case::newline("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n", false)]
    #[case::non_ascii("é".repeat(43), false)]
    fn pkce_verifier_validity(#[case] verifier: String, #[case] valid: bool) {
        assert_eq!(is_valid_pkce_verifier(&verifier), valid);
    }

    #[rstest]
    #[case::sha256_challenge("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM".to_string(), true)]
    #[case::base64url_alphabet(format!("{}-_", "a".repeat(41)), true)]
    #[case::too_short("a".repeat(42), false)]
    #[case::too_long("a".repeat(44), false)]
    #[case::empty("", false)]
    #[case::dot_not_base64url("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.", false)]
    #[case::tilde_not_base64url("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa~", false)]
    #[case::plus_not_base64url("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa+", false)]
    #[case::slash_not_base64url("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/", false)]
    #[case::padding_not_allowed("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa=", false)]
    #[case::space_not_allowed("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ", false)]
    fn pkce_code_challenge_validity(#[case] challenge: String, #[case] valid: bool) {
        assert_eq!(is_valid_code_challenge(&challenge), valid);
    }

    fn allowed_hosts() -> Vec<String> {
        vec!["opencode.ai".to_string()]
    }

    #[rstest]
    #[case::simple_path("https://opencode.ai/client.json", true)]
    #[case::nested_path("https://opencode.ai/oauth/client-123", true)]
    #[case::uppercase_scheme_and_host("HTTPS://OPENCODE.AI/client", true)]
    #[case::explicit_default_port("https://opencode.ai:443/client", true)]
    #[case::http_scheme("http://opencode.ai/client", false)]
    #[case::root_path("https://opencode.ai/", false)]
    #[case::no_path("https://opencode.ai", false)]
    #[case::userinfo("https://user@opencode.ai/client", false)]
    #[case::userinfo_password("https://user:secret@opencode.ai/client", false)]
    #[case::userinfo_host_trick("https://opencode.ai@evil.com/client", false)]
    #[case::fragment("https://opencode.ai/client#fragment", false)]
    #[case::empty_fragment("https://opencode.ai/client#", false)]
    #[case::non_default_port("https://opencode.ai:8443/client", false)]
    #[case::other_host("https://example.com/client", false)]
    #[case::suffix_subdomain_trick("https://opencode.ai.evil.com/client", false)]
    #[case::prefix_trick("https://evilopencode.ai/client", false)]
    #[case::real_subdomain_not_exact("https://sub.opencode.ai/client", false)]
    #[case::ipv4_literal("https://127.0.0.1/client", false)]
    #[case::ipv6_literal("https://[::1]/client", false)]
    #[case::trailing_dot_host("https://opencode.ai./client", false)]
    #[case::encoded_dot_in_host("https://opencode%2eai/client", false)]
    #[case::double_dot_in_host("https://opencode..ai/client", false)]
    #[case::missing_scheme_slashes("https:opencode.ai/client", false)]
    #[case::backslash_trick("https://opencode.ai\\@evil.com/client", false)]
    #[case::query_string("https://opencode.ai/client.json?x=1", false)]
    #[case::empty_query("https://opencode.ai/client.json?", false)]
    #[case::empty_userinfo("https://@opencode.ai/client.json", false)]
    #[case::at_in_path("https://opencode.ai/client@2.json", false)]
    fn client_id_url_validation(#[case] client_id: &str, #[case] accepted: bool) {
        match validate_client_id_url(client_id, &allowed_hosts()) {
            Ok(url) => {
                assert!(accepted, "{client_id:?} should have been rejected");
                assert_eq!(url.scheme(), "https");
                assert_eq!(url.host_str(), Some("opencode.ai"));
            }
            Err(_) => assert!(!accepted, "{client_id:?} should have been accepted"),
        }
    }

    #[test]
    fn client_id_url_rejects_overlong_and_ip_allowed_hosts() {
        let overlong = format!("https://opencode.ai/{}", "a".repeat(500));
        assert!(overlong.len() > 512);
        assert!(validate_client_id_url(&overlong, &allowed_hosts()).is_err());

        let ip_allowed = vec!["127.0.0.1".to_string()];
        assert!(validate_client_id_url("https://127.0.0.1/client", &ip_allowed).is_err());
    }

    #[test]
    fn client_id_url_allowed_host_matching_is_case_insensitive() {
        let allowed = vec!["OPENCODE.AI".to_string()];
        assert!(validate_client_id_url("https://opencode.ai/client", &allowed).is_ok());
        assert!(validate_client_id_url("https://example.com/client", &[]).is_err());
    }

    const CLIENT_ID: &str = "https://opencode.ai/client.json";

    fn metadata_body(redirect_uris: &str) -> String {
        format!(
            r#"{{"client_id":"{CLIENT_ID}","client_name":"OpenCode","redirect_uris":{redirect_uris}}}"#
        )
    }

    #[test]
    fn parse_client_metadata_accepts_valid_document_and_trims_name() {
        let body = br#"{"client_id":"https://opencode.ai/client.json","client_name":"  OpenCode  ","redirect_uris":["http://127.0.0.1/callback","https://example.com/cb"],"token_endpoint_auth_method":"none","grant_types":["authorization_code"],"response_types":["code"]}"#;
        let metadata = parse_client_metadata(CLIENT_ID, body).unwrap();
        assert_eq!(metadata.client_id, CLIENT_ID);
        assert_eq!(metadata.client_name, "OpenCode");
        assert_eq!(
            metadata.redirect_uris,
            vec![
                "http://127.0.0.1/callback".to_string(),
                "https://example.com/cb".to_string()
            ]
        );
    }

    #[rstest]
    #[case::absent(r#"{"client_id":"https://opencode.ai/client.json","redirect_uris":["http://127.0.0.1/callback"]}"#)]
    #[case::null(r#"{"client_id":"https://opencode.ai/client.json","client_name":null,"redirect_uris":["http://127.0.0.1/callback"]}"#)]
    #[case::empty_after_trim(r#"{"client_id":"https://opencode.ai/client.json","client_name":"   ","redirect_uris":["http://127.0.0.1/callback"]}"#)]
    #[case::control_char(r#"{"client_id":"https://opencode.ai/client.json","client_name":"bad\nname","redirect_uris":["http://127.0.0.1/callback"]}"#)]
    #[case::non_string(r#"{"client_id":"https://opencode.ai/client.json","client_name":42,"redirect_uris":["http://127.0.0.1/callback"]}"#)]
    fn parse_client_metadata_falls_back_to_host_for_unusable_name(#[case] body: &str) {
        let metadata = parse_client_metadata(CLIENT_ID, body.as_bytes()).unwrap();
        assert_eq!(metadata.client_name, "opencode.ai");
    }

    #[test]
    fn parse_client_metadata_falls_back_for_invisible_format_and_bidi_name_chars() {
        // Both boundaries (and singletons) of every forbidden range.
        let forbidden: &[char] = &[
            '\u{00A0}',
            '\u{00AD}',
            '\u{034F}',
            '\u{061C}',
            '\u{115F}',
            '\u{1160}',
            '\u{17B4}',
            '\u{17B5}',
            '\u{180E}',
            '\u{2000}',
            '\u{2007}',
            '\u{200A}',
            '\u{200B}',
            '\u{200C}',
            '\u{200D}',
            '\u{200E}',
            '\u{200F}',
            '\u{2028}',
            '\u{2029}',
            '\u{202A}',
            '\u{202E}',
            '\u{2060}',
            '\u{206F}',
            '\u{2800}',
            '\u{3000}',
            '\u{3164}',
            '\u{FE00}',
            '\u{FE0F}',
            '\u{FEFF}',
            '\u{FFA0}',
            '\u{FFF9}',
            '\u{FFFB}',
            '\u{E0000}',
            '\u{E007F}',
        ];
        for c in forbidden {
            let body = format!(
                r#"{{"client_id":"{CLIENT_ID}","client_name":"Open{c}Code","redirect_uris":["http://127.0.0.1/callback"]}}"#
            );
            let metadata = parse_client_metadata(CLIENT_ID, body.as_bytes()).unwrap();
            assert_eq!(
                metadata.client_name, "opencode.ai",
                "name containing U+{:04X} must fall back to the host",
                *c as u32
            );
        }

        // Just outside each range the character is ordinary name text.
        // (U+009F, just below U+00A0, is a control character rather than
        // accepted text, and U+200B..U+200F following U+2000..U+200A is
        // already forbidden above, so no accepted neighbours exist there.)
        let accepted: &[char] = &[
            '\u{00A1}',
            '\u{00AC}',
            '\u{00AE}',
            '\u{034E}',
            '\u{0350}',
            '\u{061B}',
            '\u{061D}',
            '\u{115E}',
            '\u{1161}',
            '\u{17B3}',
            '\u{17B6}',
            '\u{180D}',
            '\u{180F}',
            '\u{1FFF}',
            '\u{2010}',
            '\u{2027}',
            '\u{202F}',
            '\u{205F}',
            '\u{2070}',
            '\u{27FF}',
            '\u{2801}',
            '\u{2FFF}',
            '\u{3001}',
            '\u{3163}',
            '\u{3165}',
            '\u{FDFF}',
            '\u{FE10}',
            '\u{FEFE}',
            '\u{FF9F}',
            '\u{FFA1}',
            '\u{FFF8}',
            '\u{FFFC}',
            '\u{E0080}',
        ];
        for c in accepted {
            let body = format!(
                r#"{{"client_id":"{CLIENT_ID}","client_name":"Open{c}Code","redirect_uris":["http://127.0.0.1/callback"]}}"#
            );
            let metadata = parse_client_metadata(CLIENT_ID, body.as_bytes()).unwrap();
            assert_eq!(
                metadata.client_name,
                format!("Open{c}Code"),
                "name containing U+{:04X} must be kept",
                *c as u32
            );
        }

        // A name that is only whitespace (including invisible whitespace
        // characters such as U+00A0, U+3000 and U+2000..U+200A, which are
        // trimmed away only at the ends) is unusable.
        for name in [
            "\u{00A0}",
            "\u{3000}",
            "\u{2000}",
            "\u{2007}",
            "\u{200A}",
            " \t\u{2003} ",
            " \u{00A0}\u{3000}\u{2000} ",
        ] {
            let body = serde_json::json!({
                "client_id": CLIENT_ID,
                "client_name": name,
                "redirect_uris": ["http://127.0.0.1/callback"],
            })
            .to_string();
            let metadata = parse_client_metadata(CLIENT_ID, body.as_bytes()).unwrap();
            assert_eq!(metadata.client_name, "opencode.ai", "name {name:?}");
        }

        // Invisible fillers fall back anywhere in the name, not only in
        // the interior position exercised by the forbidden table above.
        for c in ['\u{3164}', '\u{115F}', '\u{2800}'] {
            for name in [format!("{c}OpenCode"), format!("OpenCode{c}")] {
                let body = serde_json::json!({
                    "client_id": CLIENT_ID,
                    "client_name": name,
                    "redirect_uris": ["http://127.0.0.1/callback"],
                })
                .to_string();
                let metadata = parse_client_metadata(CLIENT_ID, body.as_bytes()).unwrap();
                assert_eq!(
                    metadata.client_name, "opencode.ai",
                    "name {name:?} containing U+{:04X} anywhere must fall back",
                    c as u32
                );
            }
        }
    }

    #[test]
    fn parse_client_metadata_falls_back_to_host_for_overlong_name() {
        let long_name = "a".repeat(65);
        let body = format!(
            r#"{{"client_id":"{CLIENT_ID}","client_name":"{long_name}","redirect_uris":["http://127.0.0.1/callback"]}}"#
        );
        let metadata = parse_client_metadata(CLIENT_ID, body.as_bytes()).unwrap();
        assert_eq!(metadata.client_name, "opencode.ai");

        let exact_name = "a".repeat(64);
        let body = format!(
            r#"{{"client_id":"{CLIENT_ID}","client_name":"{exact_name}","redirect_uris":["http://127.0.0.1/callback"]}}"#
        );
        let metadata = parse_client_metadata(CLIENT_ID, body.as_bytes()).unwrap();
        assert_eq!(metadata.client_name, exact_name);
    }

    #[rstest]
    #[case::not_json("not json")]
    #[case::json_array("[]")]
    #[case::json_string("\"hello\"")]
    #[case::missing_client_id(r#"{"redirect_uris":["http://127.0.0.1/callback"]}"#)]
    #[case::client_id_mismatch(r#"{"client_id":"https://opencode.ai/other","redirect_uris":["http://127.0.0.1/callback"]}"#)]
    #[case::client_id_case_mismatch(r#"{"client_id":"https://OPENCODE.AI/client.json","redirect_uris":["http://127.0.0.1/callback"]}"#)]
    #[case::client_id_non_string(
        r#"{"client_id":42,"redirect_uris":["http://127.0.0.1/callback"]}"#
    )]
    #[case::missing_redirect_uris(r#"{"client_id":"https://opencode.ai/client.json"}"#)]
    #[case::empty_redirect_uris(
        r#"{"client_id":"https://opencode.ai/client.json","redirect_uris":[]}"#
    )]
    #[case::redirect_uris_not_array(r#"{"client_id":"https://opencode.ai/client.json","redirect_uris":"http://127.0.0.1/callback"}"#)]
    #[case::redirect_uri_non_string(
        r#"{"client_id":"https://opencode.ai/client.json","redirect_uris":[42]}"#
    )]
    #[case::redirect_uri_empty_string(
        r#"{"client_id":"https://opencode.ai/client.json","redirect_uris":[""]}"#
    )]
    #[case::auth_method_not_none(r#"{"client_id":"https://opencode.ai/client.json","redirect_uris":["http://127.0.0.1/callback"],"token_endpoint_auth_method":"client_secret_post"}"#)]
    #[case::grant_types_without_authorization_code(r#"{"client_id":"https://opencode.ai/client.json","redirect_uris":["http://127.0.0.1/callback"],"grant_types":["client_credentials"]}"#)]
    #[case::grant_types_not_array(r#"{"client_id":"https://opencode.ai/client.json","redirect_uris":["http://127.0.0.1/callback"],"grant_types":"authorization_code"}"#)]
    #[case::response_types_without_code(r#"{"client_id":"https://opencode.ai/client.json","redirect_uris":["http://127.0.0.1/callback"],"response_types":["token"]}"#)]
    #[case::response_types_not_array(r#"{"client_id":"https://opencode.ai/client.json","redirect_uris":["http://127.0.0.1/callback"],"response_types":"code"}"#)]
    fn parse_client_metadata_rejects_invalid_documents(#[case] body: &str) {
        assert!(parse_client_metadata(CLIENT_ID, body.as_bytes()).is_err());
    }

    #[test]
    fn parse_client_metadata_rejects_more_than_ten_redirect_uris() {
        let uris: Vec<String> = (0..11)
            .map(|index| format!("\"https://example.com/{index}\""))
            .collect();
        let body = metadata_body(&format!("[{}]", uris.join(",")));
        assert!(parse_client_metadata(CLIENT_ID, body.as_bytes()).is_err());

        let uris: Vec<String> = (0..10)
            .map(|index| format!("\"https://example.com/{index}\""))
            .collect();
        let body = metadata_body(&format!("[{}]", uris.join(",")));
        assert!(parse_client_metadata(CLIENT_ID, body.as_bytes()).is_ok());
    }

    #[rstest]
    #[case::loopback_ipv4_portless_listed(
        "http://127.0.0.1:54321/callback",
        "http://127.0.0.1/callback",
        true
    )]
    #[case::loopback_ipv4_listed_port_ignored(
        "http://127.0.0.1:1111/callback",
        "http://127.0.0.1:9999/callback",
        true
    )]
    #[case::loopback_localhost("http://localhost:8080/callback", "http://localhost/callback", true)]
    #[case::loopback_ipv6("http://[::1]:8080/callback", "http://[::1]/callback", true)]
    #[case::loopback_uppercase_scheme_and_host(
        "HTTP://LOCALHOST:8080/callback",
        "http://localhost/callback",
        true
    )]
    #[case::loopback_different_path(
        "http://127.0.0.1:8080/other",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_trailing_slash(
        "http://127.0.0.1:8080/callback/",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_requested_query(
        "http://127.0.0.1:8080/callback?x=1",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_listed_query(
        "http://127.0.0.1:8080/callback",
        "http://127.0.0.1/callback?x=1",
        false
    )]
    #[case::loopback_both_query(
        "http://127.0.0.1:8080/callback?x=1",
        "http://127.0.0.1/callback?x=1",
        false
    )]
    #[case::loopback_userinfo(
        "http://user@127.0.0.1:8080/callback",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_at_evil_host(
        "http://localhost@evil.com/callback",
        "http://localhost/callback",
        false
    )]
    #[case::ipv4_suffix_domain(
        "http://127.0.0.1.evil.com/callback",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_fragment(
        "http://127.0.0.1:8080/callback#frag",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_cross_host_names(
        "http://127.0.0.1:8080/callback",
        "http://localhost/callback",
        false
    )]
    #[case::ipv6_mapped_ipv4(
        "http://[::ffff:127.0.0.1]:8080/callback",
        "http://[::1]/callback",
        false
    )]
    #[case::localhost_trailing_dot(
        "http://localhost.:8080/callback",
        "http://localhost/callback",
        false
    )]
    #[case::https_loopback_exact("https://localhost/callback", "https://localhost/callback", true)]
    #[case::https_exact("https://example.com/callback", "https://example.com/callback", true)]
    #[case::https_exact_with_query(
        "https://example.com/callback?a=1&b=2",
        "https://example.com/callback?a=1&b=2",
        true
    )]
    #[case::https_different_path(
        "https://example.com/other",
        "https://example.com/callback",
        false
    )]
    #[case::https_uppercase_not_exact(
        "https://EXAMPLE.com/callback",
        "https://example.com/callback",
        false
    )]
    #[case::https_userinfo_exact_string(
        "https://user@example.com/callback",
        "https://user@example.com/callback",
        false
    )]
    #[case::https_fragment_exact_string(
        "https://example.com/callback#frag",
        "https://example.com/callback#frag",
        false
    )]
    #[case::http_non_loopback_exact(
        "http://example.com/callback",
        "http://example.com/callback",
        false
    )]
    #[case::javascript_scheme("javascript:alert(1)", "javascript:alert(1)", false)]
    #[case::data_scheme(
        "data:text/html,<script>1</script>",
        "data:text/html,<script>1</script>",
        false
    )]
    #[case::loopback_legit_ipv4_port(
        "http://127.0.0.1:19876/callback",
        "http://127.0.0.1/callback",
        true
    )]
    #[case::loopback_legit_localhost_port_one(
        "http://localhost:1/callback",
        "http://localhost/callback",
        true
    )]
    #[case::loopback_percent_dot_segment(
        "http://127.0.0.1:19876/%2e/callback",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_percent_dot_segment_uppercase(
        "http://127.0.0.1:19876/%2E/callback",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_dot_segment_suffix(
        "http://127.0.0.1:19876/callback/.",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_dotdot_segment(
        "http://127.0.0.1:19876/x/../callback",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_double_slash_path(
        "http://127.0.0.1:19876//callback",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_percent_slash_suffix(
        "http://127.0.0.1:19876/callback%2F",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_percent_encoded_path_char(
        "http://127.0.0.1:19876/%63allback",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_percent_in_listed_and_requested_path(
        "http://127.0.0.1:8080/%63allback",
        "http://127.0.0.1/%63allback",
        false
    )]
    #[case::loopback_percent_slash_in_listed_and_requested_path(
        "http://127.0.0.1:8080/callback%2f",
        "http://127.0.0.1/callback%2f",
        false
    )]
    #[case::loopback_backslash_path(
        "http://127.0.0.1:19876\\callback",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_dot_segment(
        "http://127.0.0.1:19876/./callback",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_port_zero("http://127.0.0.1:0/callback", "http://127.0.0.1/callback", false)]
    #[case::loopback_port_too_large(
        "http://127.0.0.1:99999/callback",
        "http://127.0.0.1/callback",
        false
    )]
    #[case::loopback_empty_port("http://127.0.0.1:/callback", "http://127.0.0.1/callback", false)]
    #[case::loopback_non_numeric_port(
        "http://127.0.0.1:abc/callback",
        "http://127.0.0.1/callback",
        false
    )]
    fn redirect_uri_allowed_cases(
        #[case] requested: &str,
        #[case] listed: &str,
        #[case] expected: bool,
    ) {
        assert_eq!(
            redirect_uri_allowed(requested, &[listed.to_string()]),
            expected,
            "requested={requested:?} listed={listed:?}"
        );
    }

    #[test]
    fn redirect_uri_allowed_checks_every_listed_uri_and_empty_list() {
        let listed = vec![
            "https://example.com/callback".to_string(),
            "http://127.0.0.1/callback".to_string(),
        ];
        assert!(redirect_uri_allowed(
            "http://127.0.0.1:9000/callback",
            &listed
        ));
        assert!(redirect_uri_allowed(
            "https://example.com/callback",
            &listed
        ));
        assert!(!redirect_uri_allowed("https://example.com/callback", &[]));
    }
}
