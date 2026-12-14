use axum::http::request::Parts;
use rmcp::{RoleServer, model::CallToolResult, service::RequestContext};
use uuid::Uuid;

use crate::auth::domain::ApiKeyScope;
use crate::mcp::tool::tool_error;

const READ_WRITE_SCOPE_REQUIRED: &str = "read_write API key scope required";

/// Authentication facts made available to MCP tool handlers.
///
/// Read tools accept either key scope. Write tools require `read_write` and
/// enforce that at dispatch time, because the transport only authenticates.
#[derive(Debug, Clone, Copy)]
pub struct McpUser {
    pub profile_id: Uuid,
    pub scope: ApiKeyScope,
}

pub(crate) fn mcp_user_from_parts(parts: Option<&Parts>) -> Result<&McpUser, CallToolResult> {
    let parts = parts.ok_or_else(|| tool_error("missing MCP request context"))?;
    parts
        .extensions
        .get::<McpUser>()
        .ok_or_else(|| tool_error("missing MCP authentication context"))
}

pub(crate) fn read_user(context: &RequestContext<RoleServer>) -> Result<&McpUser, CallToolResult> {
    mcp_user_from_parts(context.extensions.get::<Parts>())
}

pub(crate) fn write_user(context: &RequestContext<RoleServer>) -> Result<&McpUser, CallToolResult> {
    let user = read_user(context)?;
    require_write(user)?;
    Ok(user)
}

fn require_write(user: &McpUser) -> Result<(), CallToolResult> {
    if user.scope == ApiKeyScope::ReadWrite {
        Ok(())
    } else {
        Err(tool_error(READ_WRITE_SCOPE_REQUIRED))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_read_write_scope_satisfies_write_tools() {
        let user = |scope| McpUser {
            profile_id: Uuid::nil(),
            scope,
        };

        assert!(require_write(&user(ApiKeyScope::ReadWrite)).is_ok());
        let error = require_write(&user(ApiKeyScope::Read)).expect_err("read scope must fail");
        assert_eq!(
            error.content[0].as_text().map(|text| text.text.as_str()),
            Some(READ_WRITE_SCOPE_REQUIRED)
        );
    }
}
