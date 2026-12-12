use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::str::FromStr;

use axum::http::HeaderValue;
use url::{Host, Url};

use super::super::{
    ConfigError, ServerConfig, SessionConfig, default_mcp_allowed_hosts,
    default_oauth_client_metadata_hosts,
};

const DATABASE_URL: &str = "DATABASE_URL";
const APP_HOST: &str = "APP_HOST";
const APP_PORT: &str = "APP_PORT";
const SESSION_COOKIE_NAME: &str = "SESSION_COOKIE_NAME";
const SESSION_COOKIE_SECURE: &str = "SESSION_COOKIE_SECURE";
const SESSION_TTL_SECONDS: &str = "SESSION_TTL_SECONDS";
const CORS_ALLOWED_ORIGINS: &str = "CORS_ALLOWED_ORIGINS";
const MCP_ALLOWED_HOSTS: &str = "MCP_ALLOWED_HOSTS";
const PUBLIC_BASE_URL: &str = "PUBLIC_BASE_URL";
const OAUTH_CLIENT_METADATA_HOSTS: &str = "OAUTH_CLIENT_METADATA_HOSTS";

const DEFAULT_APP_HOST: &str = "0.0.0.0";
const DEFAULT_APP_PORT: &str = "3001";
const DEFAULT_SESSION_COOKIE_NAME: &str = "calco_session";
const DEFAULT_SESSION_TTL_SECONDS: &str = "604800";

const TRUE: &str = "true";
const FALSE: &str = "false";

pub(in crate::config) struct EnvSourceConfig {
    pub database_url: String,
    pub server: ServerConfig,
    pub session: SessionConfig,
}

pub(in crate::config) fn load(
    lookup: impl Fn(&str) -> Option<String>,
) -> Result<EnvSourceConfig, ConfigError> {
    let database_url = lookup(DATABASE_URL).ok_or(ConfigError::DatabaseUrlMissing)?;
    let host = lookup(APP_HOST).unwrap_or_else(|| DEFAULT_APP_HOST.into());
    let host = IpAddr::from_str(&host).map_err(|_| ConfigError::InvalidAppHost)?;
    let port = lookup(APP_PORT)
        .unwrap_or_else(|| DEFAULT_APP_PORT.into())
        .parse()
        .map_err(|_| ConfigError::InvalidAppPort)?;
    let cookie_secure = match lookup(SESSION_COOKIE_SECURE).as_deref() {
        None => false,
        Some(TRUE) => true,
        Some(FALSE) => false,
        Some(_) => return Err(ConfigError::InvalidSessionCookieSecure),
    };
    let ttl_seconds: i64 = lookup(SESSION_TTL_SECONDS)
        .unwrap_or_else(|| DEFAULT_SESSION_TTL_SECONDS.into())
        .parse()
        .map_err(|_| ConfigError::InvalidSessionTtl)?;
    if ttl_seconds <= 0 {
        return Err(ConfigError::InvalidSessionTtl);
    }
    let cors_allowed_origins = lookup(CORS_ALLOWED_ORIGINS)
        .map(|origins| {
            origins
                .split(',')
                .map(str::trim)
                .filter(|origin| !origin.is_empty())
                .map(HeaderValue::from_str)
                .collect::<Result<Vec<_>, _>>()
        })
        .transpose()
        .map_err(|_| ConfigError::InvalidCorsAllowedOrigins)?
        .unwrap_or_default();
    let mcp_allowed_hosts = match lookup(MCP_ALLOWED_HOSTS) {
        Some(hosts) => parse_mcp_allowed_hosts(&hosts)?,
        None => default_mcp_allowed_hosts(),
    };
    let public_base_url = match lookup(PUBLIC_BASE_URL) {
        Some(value) => parse_public_base_url(&value)?,
        None => None,
    };
    let oauth_client_metadata_hosts = match lookup(OAUTH_CLIENT_METADATA_HOSTS) {
        Some(hosts) if !hosts.trim().is_empty() => parse_oauth_client_metadata_hosts(&hosts)?,
        _ => default_oauth_client_metadata_hosts(),
    };

    Ok(EnvSourceConfig {
        database_url,
        server: ServerConfig {
            bind_addr: SocketAddr::new(host, port),
            cors_allowed_origins,
            mcp_allowed_hosts,
            public_base_url,
            oauth_client_metadata_hosts,
        },
        session: SessionConfig {
            cookie_name: lookup(SESSION_COOKIE_NAME)
                .unwrap_or_else(|| DEFAULT_SESSION_COOKIE_NAME.into()),
            cookie_secure,
            ttl_seconds,
        },
    })
}

fn parse_mcp_allowed_hosts(raw: &str) -> Result<Vec<String>, ConfigError> {
    let mut hosts = Vec::new();

    for entry in raw.split(',') {
        let normalized =
            normalize_mcp_allowed_host(entry.trim()).ok_or(ConfigError::InvalidMcpAllowedHosts)?;
        if hosts.iter().any(|host| host == &normalized) {
            return Err(ConfigError::InvalidMcpAllowedHosts);
        }
        hosts.push(normalized);
    }

    if hosts.is_empty() {
        return Err(ConfigError::InvalidMcpAllowedHosts);
    }

    Ok(hosts)
}

fn normalize_mcp_allowed_host(entry: &str) -> Option<String> {
    if entry.is_empty() || entry.contains('*') {
        return None;
    }

    let (host, port) = if let Some(rest) = entry.strip_prefix('[') {
        let (host, suffix) = rest.split_once(']')?;
        if host.parse::<Ipv6Addr>().is_err() {
            return None;
        }
        let port = if suffix.is_empty() {
            None
        } else {
            Some(suffix.strip_prefix(':')?)
        };
        (host, port)
    } else {
        let (host, port) = match entry.split_once(':') {
            Some((host, port)) => {
                if host.contains(':') || port.contains(':') {
                    return None;
                }
                (host, Some(port))
            }
            None => (entry, None),
        };
        (host, port)
    };

    let host = if let Ok(address) = host.parse::<Ipv6Addr>() {
        format!("[{address}]")
    } else if let Ok(address) = host.parse::<Ipv4Addr>() {
        address.to_string()
    } else if is_valid_mcp_hostname(host) {
        host.to_ascii_lowercase()
    } else {
        return None;
    };

    match port {
        Some(port) => {
            let port: u16 = port.parse().ok()?;
            if port == 0 {
                return None;
            }
            Some(format!("{host}:{port}"))
        }
        None => Some(host),
    }
}

fn parse_public_base_url(raw: &str) -> Result<Option<String>, ConfigError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }

    let url = Url::parse(trimmed).map_err(|_| ConfigError::InvalidPublicBaseUrl)?;

    let has_userinfo = !url.username().is_empty()
        || url.password().is_some()
        || url.as_str().split("://").nth(1).is_some_and(|rest| {
            let authority = rest.split(['/', '?', '#']).next().unwrap_or(rest);
            authority.contains('@')
        });
    if has_userinfo
        || url.query().is_some()
        || url.fragment().is_some()
        || !(url.path().is_empty() || url.path() == "/")
        || url.port() == Some(0)
    {
        return Err(ConfigError::InvalidPublicBaseUrl);
    }

    let host = url.host().ok_or(ConfigError::InvalidPublicBaseUrl)?;
    if url.host_str().is_none_or(|host| host.is_empty()) {
        return Err(ConfigError::InvalidPublicBaseUrl);
    }

    match url.scheme() {
        "https" => {}
        "http" => {
            let is_loopback = match host {
                Host::Domain(domain) => domain.eq_ignore_ascii_case("localhost"),
                Host::Ipv4(address) => address == Ipv4Addr::LOCALHOST,
                Host::Ipv6(address) => address == Ipv6Addr::LOCALHOST,
            };
            if !is_loopback {
                return Err(ConfigError::InvalidPublicBaseUrl);
            }
        }
        _ => return Err(ConfigError::InvalidPublicBaseUrl),
    }

    let mut normalized = url.as_str().to_owned();
    if normalized.ends_with('/') {
        normalized.pop();
    }
    Ok(Some(normalized))
}

fn parse_oauth_client_metadata_hosts(raw: &str) -> Result<Vec<String>, ConfigError> {
    let mut hosts = Vec::new();

    for entry in raw.split(',') {
        let normalized = normalize_oauth_client_metadata_host(entry.trim())
            .ok_or(ConfigError::InvalidOauthClientMetadataHosts)?;
        if hosts.iter().any(|host| host == &normalized) {
            return Err(ConfigError::InvalidOauthClientMetadataHosts);
        }
        hosts.push(normalized);
    }

    if hosts.is_empty() {
        return Err(ConfigError::InvalidOauthClientMetadataHosts);
    }

    Ok(hosts)
}

fn normalize_oauth_client_metadata_host(entry: &str) -> Option<String> {
    if entry.is_empty()
        || entry.contains('*')
        || entry.contains('/')
        || entry.contains(':')
        || entry.contains('@')
        || entry.bytes().any(|byte| byte.is_ascii_whitespace())
        || !is_valid_mcp_hostname(entry)
    {
        return None;
    }

    Some(entry.to_ascii_lowercase())
}

fn is_valid_mcp_hostname(host: &str) -> bool {
    if host.is_empty() || host.len() > 253 {
        return false;
    }

    host.split('.').all(|label| {
        !label.is_empty()
            && label.len() <= 63
            && label
                .as_bytes()
                .first()
                .is_some_and(|byte| byte.is_ascii_alphanumeric())
            && label
                .as_bytes()
                .last()
                .is_some_and(|byte| byte.is_ascii_alphanumeric())
            && label
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
    })
}

#[cfg(test)]
mod tests {
    use rstest::rstest;

    use super::super::super::ConfigError;
    use super::{
        APP_HOST, APP_PORT, CORS_ALLOWED_ORIGINS, DATABASE_URL, MCP_ALLOWED_HOSTS,
        OAUTH_CLIENT_METADATA_HOSTS, PUBLIC_BASE_URL, SESSION_COOKIE_SECURE, SESSION_TTL_SECONDS,
        load,
    };

    #[test]
    fn database_url_is_required() {
        assert_eq!(
            load(|_| None).err().unwrap(),
            ConfigError::DatabaseUrlMissing
        );
    }

    #[rstest]
    #[case::invalid_host(APP_HOST, "not-an-ip", ConfigError::InvalidAppHost)]
    #[case::invalid_port(APP_PORT, "not-a-port", ConfigError::InvalidAppPort)]
    fn invalid_host_and_port_are_rejected(
        #[case] variable: &str,
        #[case] value: &str,
        #[case] expected: ConfigError,
    ) {
        assert_eq!(
            load(|name| match name {
                DATABASE_URL => Some("database".into()),
                name if name == variable => Some(value.into()),
                _ => None,
            })
            .err()
            .unwrap(),
            expected
        );
    }

    #[rstest]
    #[case::uppercase_true(SESSION_COOKIE_SECURE, "TRUE", ConfigError::InvalidSessionCookieSecure)]
    #[case::numeric_one(SESSION_COOKIE_SECURE, "1", ConfigError::InvalidSessionCookieSecure)]
    #[case::yes(SESSION_COOKIE_SECURE, "yes", ConfigError::InvalidSessionCookieSecure)]
    #[case::zero_ttl(SESSION_TTL_SECONDS, "0", ConfigError::InvalidSessionTtl)]
    #[case::negative_ttl(SESSION_TTL_SECONDS, "-1", ConfigError::InvalidSessionTtl)]
    #[case::non_numeric_ttl(SESSION_TTL_SECONDS, "not-a-number", ConfigError::InvalidSessionTtl)]
    fn invalid_booleans_and_non_positive_ttls_are_rejected(
        #[case] variable: &str,
        #[case] value: &str,
        #[case] expected: ConfigError,
    ) {
        assert_eq!(
            load(|name| match name {
                DATABASE_URL => Some("database".into()),
                name if name == variable => Some(value.into()),
                _ => None,
            })
            .err()
            .unwrap(),
            expected
        );
    }

    #[test]
    fn cors_origins_are_trimmed_and_empty_entries_are_ignored() {
        let config = load(|name| match name {
            DATABASE_URL => Some("database".into()),
            CORS_ALLOWED_ORIGINS => Some(" https://one.example, ,https://two.example ".into()),
            _ => None,
        })
        .unwrap();

        assert_eq!(
            config
                .server
                .cors_allowed_origins
                .iter()
                .map(|origin| origin.to_str().unwrap())
                .collect::<Vec<_>>(),
            ["https://one.example", "https://two.example"]
        );
    }

    #[rstest]
    #[case::invalid_header_value("https://valid.example,invalid\nvalue")]
    fn invalid_cors_header_values_are_rejected(#[case] origins: &str) {
        assert_eq!(
            load(|name| match name {
                DATABASE_URL => Some("database".into()),
                CORS_ALLOWED_ORIGINS => Some(origins.into()),
                _ => None,
            })
            .err()
            .unwrap(),
            ConfigError::InvalidCorsAllowedOrigins
        );
    }

    #[test]
    fn mcp_allowed_hosts_default_to_loopback_when_unset() {
        assert_eq!(
            loaded_mcp_allowed_hosts(None).unwrap(),
            ["localhost", "127.0.0.1", "[::1]"]
        );
    }

    #[test]
    fn mcp_allowed_hosts_are_parsed_and_normalized() {
        assert_eq!(
            loaded_mcp_allowed_hosts(Some(
                "mcp.example.test, MCP2.Example.Test:8443, 127.0.0.1:3001, [::1]:8443"
            ))
            .unwrap(),
            [
                "mcp.example.test",
                "mcp2.example.test:8443",
                "127.0.0.1:3001",
                "[::1]:8443"
            ]
        );
    }

    #[rstest]
    #[case::empty("")]
    #[case::wildcard("*")]
    #[case::url("https://evil.example")]
    #[case::space("bad host")]
    #[case::path("host/path")]
    #[case::duplicate("localhost,localhost")]
    #[case::duplicate_after_normalization("LOCALHOST,localhost")]
    #[case::port_zero("example.com:0")]
    #[case::empty_port("example.com:")]
    #[case::empty_entry("localhost,")]
    #[case::unbracketed_ipv6("::1")]
    fn invalid_mcp_allowed_hosts_are_rejected(#[case] hosts: &str) {
        assert_eq!(
            loaded_mcp_allowed_hosts(Some(hosts)).err().unwrap(),
            ConfigError::InvalidMcpAllowedHosts,
            "accepted unsafe MCP_ALLOWED_HOSTS={hosts:?}"
        );
    }

    #[test]
    fn oauth_public_base_url_is_none_when_unset_or_empty() {
        assert_eq!(loaded_public_base_url(None).unwrap(), None);
        assert_eq!(loaded_public_base_url(Some("")).unwrap(), None);
        assert_eq!(loaded_public_base_url(Some("   ")).unwrap(), None);
    }

    #[rstest]
    #[case::https("https://calco.example.com", "https://calco.example.com")]
    #[case::https_trailing_slash("https://calco.example.com/", "https://calco.example.com")]
    #[case::https_uppercase_host_with_port(
        "https://CALCO.example.com:9464",
        "https://calco.example.com:9464"
    )]
    #[case::http_localhost("http://localhost:3001", "http://localhost:3001")]
    #[case::http_ipv4_loopback("http://127.0.0.1:3001", "http://127.0.0.1:3001")]
    #[case::http_ipv6_loopback("http://[::1]:3001", "http://[::1]:3001")]
    fn oauth_public_base_urls_are_parsed_and_normalized(
        #[case] value: &str,
        #[case] expected: &str,
    ) {
        assert_eq!(
            loaded_public_base_url(Some(value)).unwrap(),
            Some(expected.to_owned()),
            "unexpected PUBLIC_BASE_URL normalization for {value:?}"
        );
    }

    #[rstest]
    #[case::http_non_loopback("http://calco.example.com")]
    #[case::unsupported_scheme("ftp://x")]
    #[case::missing_scheme("calco.example.com")]
    #[case::userinfo("https://user@calco.example.com")]
    #[case::path("https://calco.example.com/path")]
    #[case::query("https://calco.example.com?x=1")]
    #[case::fragment("https://calco.example.com#f")]
    #[case::missing_host("https://")]
    #[case::port_zero("https://calco.example.com:0")]
    fn oauth_invalid_public_base_urls_are_rejected(#[case] value: &str) {
        assert_eq!(
            loaded_public_base_url(Some(value)).err().unwrap(),
            ConfigError::InvalidPublicBaseUrl,
            "accepted unsafe PUBLIC_BASE_URL={value:?}"
        );
    }

    #[test]
    fn oauth_client_metadata_hosts_default_to_opencode_when_unset_or_empty() {
        assert_eq!(
            loaded_oauth_client_metadata_hosts(None).unwrap(),
            ["opencode.ai"]
        );
        assert_eq!(
            loaded_oauth_client_metadata_hosts(Some("")).unwrap(),
            ["opencode.ai"]
        );
        assert_eq!(
            loaded_oauth_client_metadata_hosts(Some("   ")).unwrap(),
            ["opencode.ai"]
        );
    }

    #[test]
    fn oauth_client_metadata_hosts_are_parsed_and_normalized() {
        assert_eq!(
            loaded_oauth_client_metadata_hosts(Some(" Example.COM,opencode.ai ")).unwrap(),
            ["example.com", "opencode.ai"]
        );
    }

    #[rstest]
    #[case::empty_entry_trailing("example.com,")]
    #[case::empty_entry_middle("example.com,,opencode.ai")]
    #[case::wildcard("*")]
    #[case::wildcard_subdomain("*.example.com")]
    #[case::url("https://evil.example")]
    #[case::host_with_port("example.com:8443")]
    #[case::duplicate("example.com,example.com")]
    #[case::duplicate_after_lowercasing("Example.com,example.com")]
    #[case::underscore("bad_host.example.com")]
    #[case::trailing_dot("example.com.")]
    #[case::space("bad host")]
    #[case::path("example.com/path")]
    #[case::at_sign("user@example.com")]
    fn invalid_oauth_client_metadata_hosts_are_rejected(#[case] hosts: &str) {
        assert_eq!(
            loaded_oauth_client_metadata_hosts(Some(hosts))
                .err()
                .unwrap(),
            ConfigError::InvalidOauthClientMetadataHosts,
            "accepted unsafe OAUTH_CLIENT_METADATA_HOSTS={hosts:?}"
        );
    }

    fn loaded_mcp_allowed_hosts(hosts: Option<&str>) -> Result<Vec<String>, ConfigError> {
        load(|name| match name {
            DATABASE_URL => Some("database".into()),
            MCP_ALLOWED_HOSTS => hosts.map(str::to_owned),
            _ => None,
        })
        .map(|config| config.server.mcp_allowed_hosts)
    }

    fn loaded_public_base_url(value: Option<&str>) -> Result<Option<String>, ConfigError> {
        load(|name| match name {
            DATABASE_URL => Some("database".into()),
            PUBLIC_BASE_URL => value.map(str::to_owned),
            _ => None,
        })
        .map(|config| config.server.public_base_url)
    }

    fn loaded_oauth_client_metadata_hosts(hosts: Option<&str>) -> Result<Vec<String>, ConfigError> {
        load(|name| match name {
            DATABASE_URL => Some("database".into()),
            OAUTH_CLIENT_METADATA_HOSTS => hosts.map(str::to_owned),
            _ => None,
        })
        .map(|config| config.server.oauth_client_metadata_hosts)
    }
}
