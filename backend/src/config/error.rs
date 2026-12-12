/// Startup-configuration failures contain field names, never operator values
/// or configuration-file paths.
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum ConfigError {
    #[error("DATABASE_URL must be set")]
    DatabaseUrlMissing,
    #[error("APP_HOST must be a valid IP address")]
    InvalidAppHost,
    #[error("APP_PORT must be a valid port number")]
    InvalidAppPort,
    #[error("SESSION_COOKIE_SECURE must be either true or false")]
    InvalidSessionCookieSecure,
    #[error("SESSION_TTL_SECONDS must be a positive integer")]
    InvalidSessionTtl,
    #[error("CORS_ALLOWED_ORIGINS contains an invalid header value")]
    InvalidCorsAllowedOrigins,
    #[error(
        "MCP_ALLOWED_HOSTS must contain unique host or host:port authorities and must not be empty or use wildcards"
    )]
    InvalidMcpAllowedHosts,
    #[error(
        "PUBLIC_BASE_URL must be a valid https base URL (http is allowed only for loopback hosts) with no userinfo, path, query, or fragment"
    )]
    InvalidPublicBaseUrl,
    #[error(
        "OAUTH_CLIENT_METADATA_HOSTS must contain unique hostnames without scheme, port, or wildcards"
    )]
    InvalidOauthClientMetadataHosts,
    #[error("CALCO_CONFIG_FILE could not be read")]
    ConfigFileUnreadable,
    #[error("CALCO_CONFIG_FILE contains invalid TOML")]
    InvalidToml,
}
