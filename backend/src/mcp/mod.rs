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

    use rmcp::model::{ErrorCode, Tool};
    use uuid::Uuid;

    use super::*;
    use crate::mcp::auth::McpUser;

    fn tool_names(tools: Vec<Tool>) -> BTreeSet<String> {
        tools
            .into_iter()
            .map(|tool| tool.name.to_string())
            .collect()
    }

    #[test]
    fn read_scope_sees_exactly_the_read_tools() {
        let tools = (McpServer::catalog_tools() + McpServer::food_log_tools()).list_all();
        let visible = visible_tools(tools, ApiKeyScope::Read);

        assert_eq!(
            tool_names(visible),
            BTreeSet::from([
                "get_daily_summary".to_string(),
                "get_food".to_string(),
                "get_last_used_items".to_string(),
                "get_latest_slots".to_string(),
                "get_log".to_string(),
                "list_custom_foods".to_string(),
                "list_logs".to_string(),
                "list_recent_items".to_string(),
                "search_foods".to_string(),
            ])
        );
    }

    #[test]
    fn read_write_scope_sees_all_tools() {
        let tools = (McpServer::catalog_tools() + McpServer::food_log_tools()).list_all();
        let visible = visible_tools(tools, ApiKeyScope::ReadWrite);

        assert_eq!(
            tool_names(visible),
            BTreeSet::from([
                "create_ad_hoc_log".to_string(),
                "create_custom_food".to_string(),
                "create_log".to_string(),
                "create_logs_batch".to_string(),
                "delete_custom_food".to_string(),
                "delete_log".to_string(),
                "get_daily_summary".to_string(),
                "get_food".to_string(),
                "get_last_used_items".to_string(),
                "get_latest_slots".to_string(),
                "get_log".to_string(),
                "list_custom_foods".to_string(),
                "list_logs".to_string(),
                "list_recent_items".to_string(),
                "search_foods".to_string(),
                "update_custom_food".to_string(),
                "update_log".to_string(),
            ])
        );
    }

    #[test]
    fn tool_without_annotations_is_hidden_from_read_keys() {
        let bare_tool = Tool::new(
            "bare_tool",
            "A tool with no annotations",
            Arc::new(serde_json::Map::new()),
        );

        let visible = visible_tools(vec![bare_tool], ApiKeyScope::Read);

        assert!(visible.is_empty());
    }

    fn parts_without_user() -> Parts {
        axum::http::Request::builder()
            .body(())
            .unwrap()
            .into_parts()
            .0
    }

    fn parts_with_user(scope: ApiKeyScope) -> Parts {
        let mut parts = parts_without_user();
        parts.extensions.insert(McpUser {
            profile_id: Uuid::parse_str("123e4567-e89b-12d3-a456-426614174000").unwrap(),
            scope,
        });
        parts
    }

    fn assert_missing_authentication_context(error: &rmcp::ErrorData) {
        assert_eq!(error.code, ErrorCode::INTERNAL_ERROR);
        assert_eq!(error.message, "missing MCP authentication context");
        assert!(error.message.contains("missing MCP authentication context"));
    }

    #[test]
    fn scope_from_parts_missing_parts_is_missing_authentication_context() {
        let error = scope_from_parts(None).expect_err("missing parts must not resolve a scope");

        assert_missing_authentication_context(&error);
    }

    #[test]
    fn scope_from_parts_without_user_is_missing_authentication_context() {
        let parts = parts_without_user();

        let error =
            scope_from_parts(Some(&parts)).expect_err("parts without a user must not resolve");

        assert_missing_authentication_context(&error);
    }

    #[test]
    fn scope_from_parts_returns_read_scope() {
        let parts = parts_with_user(ApiKeyScope::Read);

        assert_eq!(
            scope_from_parts(Some(&parts)).expect("inserted user must resolve"),
            ApiKeyScope::Read
        );
    }

    #[test]
    fn scope_from_parts_returns_read_write_scope() {
        let parts = parts_with_user(ApiKeyScope::ReadWrite);

        assert_eq!(
            scope_from_parts(Some(&parts)).expect("inserted user must resolve"),
            ApiKeyScope::ReadWrite
        );
    }
}
