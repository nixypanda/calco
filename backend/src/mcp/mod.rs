// This module is only the transport; tools live in <context>/api/mcp.rs.
pub mod auth;
pub mod http;
pub mod tool;

use axum::http::request::Parts;
use rmcp::{
    RoleServer, ServerHandler,
    handler::server::router::tool::ToolRouter,
    model::{CacheScope, ListToolsResult, PaginatedRequestParams, ProtocolVersion, Tool},
    service::RequestContext,
    tool_handler,
};

use crate::auth::domain::ApiKeyScope;
use crate::config::ServerConfig;
use crate::mcp::auth::mcp_user_from_parts;

/// HTTP-facing MCP settings, narrowed from the general server config.
#[derive(Debug, Clone)]
pub struct McpConfig {
    pub(crate) allowed_hosts: Vec<String>,
    pub(crate) allowed_origins: Vec<String>,
}

impl McpConfig {
    pub fn from_server(server: &ServerConfig) -> Self {
        let allowed_origins = server
            .cors_allowed_origins
            .iter()
            .filter_map(|origin| origin.to_str().ok())
            .map(str::to_owned)
            .collect();

        Self {
            allowed_hosts: server.effective_mcp_allowed_hosts(),
            allowed_origins,
        }
    }
}

#[derive(Clone)]
pub struct McpServer {
    pub(crate) state: crate::AppState,
    tool_router: ToolRouter<Self>,
}

impl McpServer {
    pub fn new(state: crate::AppState) -> Self {
        Self {
            tool_router: Self::catalog_tools() + Self::food_log_tools(),
            state,
        }
    }
}

#[tool_handler(name = "calco", router = self.tool_router)]
impl ServerHandler for McpServer {
    async fn list_tools(
        &self,
        _request: Option<PaginatedRequestParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<ListToolsResult, rmcp::ErrorData> {
        let scope = scope_from_parts(context.extensions.get::<Parts>())?;
        let tools = visible_tools(self.tool_router.list_all(), scope);

        let supports_cache_hints = context
            .protocol_version()
            .is_some_and(|version| version >= ProtocolVersion::V_2026_07_28);
        let mut result = ListToolsResult::with_all_items(tools);
        if supports_cache_hints {
            result.ttl_ms = Some(0);
            result.cache_scope = Some(CacheScope::Private);
        }

        Ok(result)
    }
}

fn scope_from_parts(parts: Option<&Parts>) -> Result<ApiKeyScope, rmcp::ErrorData> {
    mcp_user_from_parts(parts)
        .map(|user| user.scope)
        .map_err(|_| rmcp::ErrorData::internal_error("missing MCP authentication context", None))
}

/// Tools without a `read_only_hint` of `true` are write tools and are hidden
/// from `read` keys, which may only call read tools.
fn visible_tools(tools: Vec<Tool>, scope: ApiKeyScope) -> Vec<Tool> {
    if scope == ApiKeyScope::ReadWrite {
        return tools;
    }

    tools
        .into_iter()
        .filter(|tool| tool.annotations.as_ref().and_then(|a| a.read_only_hint) == Some(true))
        .collect()
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;
    use std::sync::Arc;

    use super::*;

    #[test]
    fn read_scope_only_sees_tools_marked_read_only() {
        let bare_tool = Tool::new("bare_tool", "No annotations", Arc::new(Default::default()));
        let mut tools = (McpServer::catalog_tools() + McpServer::food_log_tools()).list_all();
        tools.push(bare_tool);

        let visible: BTreeSet<String> = visible_tools(tools, ApiKeyScope::Read)
            .into_iter()
            .map(|tool| tool.name.to_string())
            .collect();

        assert_eq!(
            visible,
            BTreeSet::from(
                [
                    "get_daily_summary",
                    "get_food",
                    "get_last_used_items",
                    "get_latest_slots",
                    "get_log",
                    "list_custom_foods",
                    "list_logs",
                    "list_recent_items",
                    "search_foods",
                ]
                .map(String::from)
            )
        );
    }
}
