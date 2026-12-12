//! Platform configuration loaded during process startup.
//!
//! Environment variables own server, database, session, CORS, MCP host, and
//! OAuth settings. `CALCO_CONFIG_FILE` optionally configures the assistant
//! provider.

mod app;
mod error;
mod source;

pub use app::{
    AppConfig, AssistantAuth, AssistantConfig, AssistantModel, AssistantProviderConfig,
    ServerConfig, SessionConfig,
};
pub(crate) use app::{default_mcp_allowed_hosts, default_oauth_client_metadata_hosts};
pub use error::ConfigError;
