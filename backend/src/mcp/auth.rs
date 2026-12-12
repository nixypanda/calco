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

    fn error_text(result: &CallToolResult) -> String {
        assert_eq!(result.is_error, Some(true));
        result
            .content
            .first()
            .and_then(|content| content.as_text())
            .map(|text| text.text.clone())
            .expect("tool error should contain a text content block")
    }

    #[test]
    fn require_write_rejects_read_scope() {
        let user = McpUser {
            profile_id: Uuid::nil(),
            scope: ApiKeyScope::Read,
        };

        let result = require_write(&user).expect_err("read scope must not satisfy write tools");

        assert_eq!(error_text(&result), "read_write API key scope required");
    }

    #[test]
    fn require_write_accepts_read_write_scope() {
        let user = McpUser {
            profile_id: Uuid::nil(),
            scope: ApiKeyScope::ReadWrite,
        };

        require_write(&user).expect("read_write scope must satisfy write tools");
    }

    fn parts_without_user() -> Parts {
        axum::http::Request::builder()
            .body(())
            .unwrap()
            .into_parts()
            .0
    }

    fn parts_with_user(user: McpUser) -> Parts {
        let mut parts = parts_without_user();
        parts.extensions.insert(user);
        parts
    }

    fn profile_id() -> Uuid {
        Uuid::parse_str("123e4567-e89b-12d3-a456-426614174000").unwrap()
    }

    #[test]
    fn mcp_user_from_parts_none_parts_is_missing_request_context() {
        let result = mcp_user_from_parts(None)
            .expect_err("missing request parts must not resolve to a user");

        assert_eq!(result.is_error, Some(true));
        assert_eq!(error_text(&result), "missing MCP request context");
    }

    #[test]
    fn mcp_user_from_parts_without_user_is_missing_authentication_context() {
        let parts = parts_without_user();

        let result = mcp_user_from_parts(Some(&parts))
            .expect_err("parts without a McpUser must not resolve to a user");

        assert_eq!(result.is_error, Some(true));
        assert_eq!(error_text(&result), "missing MCP authentication context");
    }

    #[test]
    fn mcp_user_from_parts_returns_read_user() {
        let expected_profile_id = profile_id();
        let parts = parts_with_user(McpUser {
            profile_id: expected_profile_id,
            scope: ApiKeyScope::Read,
        });

        let user = mcp_user_from_parts(Some(&parts)).expect("inserted user must resolve");

        assert_eq!(user.profile_id, expected_profile_id);
        assert_ne!(user.profile_id, Uuid::nil());
        assert_eq!(user.scope, ApiKeyScope::Read);
    }

    #[test]
    fn mcp_user_from_parts_returns_read_write_user() {
        let expected_profile_id = profile_id();
        let parts = parts_with_user(McpUser {
            profile_id: expected_profile_id,
            scope: ApiKeyScope::ReadWrite,
        });

        let user = mcp_user_from_parts(Some(&parts)).expect("inserted user must resolve");

        assert_eq!(user.profile_id, expected_profile_id);
        assert_ne!(user.profile_id, Uuid::nil());
        assert_eq!(user.scope, ApiKeyScope::ReadWrite);
    }

    #[test]
    fn read_scope_user_from_parts_is_rejected_by_require_write() {
        let parts = parts_with_user(McpUser {
            profile_id: profile_id(),
            scope: ApiKeyScope::Read,
        });
        let user = mcp_user_from_parts(Some(&parts)).expect("inserted user must resolve");

        let result = require_write(user).expect_err("read scope must not satisfy write tools");

        assert_eq!(error_text(&result), "read_write API key scope required");
    }

    fn write_user_from_parts(parts: Option<&Parts>) -> Result<&McpUser, CallToolResult> {
        // Mirrors write_user: resolve the user first, then enforce the scope.
        let user = mcp_user_from_parts(parts)?;
        require_write(user)?;
        Ok(user)
    }

    #[test]
    fn missing_user_is_rejected_before_any_scope_question() {
        let result = write_user_from_parts(None).expect_err("missing parts must be rejected");
        assert_eq!(error_text(&result), "missing MCP request context");

        let parts = parts_without_user();
        let result =
            write_user_from_parts(Some(&parts)).expect_err("missing user must be rejected");
        assert_eq!(error_text(&result), "missing MCP authentication context");
    }
}
