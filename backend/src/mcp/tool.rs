use chrono::NaiveDate;
use rmcp::model::{CallToolResult, ContentBlock};

use crate::catalog::error::CatalogError;
use crate::journal::error::JournalError;

pub(crate) fn tool_error(message: impl Into<String>) -> CallToolResult {
    CallToolResult::error(vec![ContentBlock::text(message)])
}

pub(crate) fn parse_strict_date(field: &str, value: &str) -> Result<NaiveDate, CallToolResult> {
    if !has_strict_iso_date_shape(value) {
        return Err(tool_error(format!("{field} must be a YYYY-MM-DD date")));
    }

    NaiveDate::parse_from_str(value, "%Y-%m-%d")
        .map_err(|_| tool_error(format!("{field} must be a YYYY-MM-DD date")))
}

fn has_strict_iso_date_shape(value: &str) -> bool {
    let bytes = value.as_bytes();

    bytes.len() == 10
        && bytes[0..4].iter().all(|byte| byte.is_ascii_digit())
        && bytes[4] == b'-'
        && bytes[5..7].iter().all(|byte| byte.is_ascii_digit())
        && bytes[7] == b'-'
        && bytes[8..10].iter().all(|byte| byte.is_ascii_digit())
}

pub(crate) fn catalog_error_to_tool_error(error: CatalogError) -> CallToolResult {
    match error {
        CatalogError::Validation(message) => tool_error(message),
        CatalogError::NotFound(_) | CatalogError::Forbidden(_) => tool_error("food not found"),
        error => {
            tracing::error!(error = %error, "MCP catalog request failed");
            tool_error("internal service error")
        }
    }
}

pub(crate) fn journal_error_to_tool_error(error: JournalError) -> CallToolResult {
    match error {
        JournalError::Conflict(message) => tool_error(message),
        JournalError::MissingComponents(message) => tool_error(message),
        JournalError::DuplicateIdempotencyKey => tool_error("idempotency_key conflict; retry"),
        JournalError::Validation(message) => tool_error(message),
        JournalError::NotFound(_) | JournalError::Forbidden(_) => tool_error("resource not found"),
        error => {
            tracing::error!(error = %error, "MCP journal request failed");
            tool_error("internal service error")
        }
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
    fn conflict_message_passes_through() {
        let result = journal_error_to_tool_error(JournalError::Conflict(
            "idempotency_key was already used with a different request".to_string(),
        ));

        assert_eq!(
            error_text(&result),
            "idempotency_key was already used with a different request"
        );
    }

    #[test]
    fn missing_components_message_passes_through() {
        let result = journal_error_to_tool_error(JournalError::MissingComponents(
            "meal is missing components".to_string(),
        ));

        assert_eq!(error_text(&result), "meal is missing components");
    }

    #[test]
    fn duplicate_idempotency_key_maps_to_retry_message() {
        let result = journal_error_to_tool_error(JournalError::DuplicateIdempotencyKey);

        assert_eq!(error_text(&result), "idempotency_key conflict; retry");
    }

    #[test]
    fn database_error_maps_to_internal_service_error_without_leaking() {
        let db_error = sqlx::Error::RowNotFound;
        let original_message = db_error.to_string();
        let result = journal_error_to_tool_error(JournalError::Database(db_error));
        let text = error_text(&result);

        assert_eq!(text, "internal service error");
        assert!(!text.contains(&original_message));
    }

    #[test]
    fn parse_strict_date_accepts_well_formed_date() {
        let parsed = parse_strict_date("log_date", "2026-01-02")
            .expect("well-formed strict date should parse");

        assert_eq!(parsed, NaiveDate::from_ymd_opt(2026, 1, 2).unwrap());
    }

    #[test]
    fn parse_strict_date_rejects_malformed_dates() {
        for value in [
            "2026-1-2",
            "2026-01-02T00:00",
            "20260102",
            " 2026-01-02",
            "2026-13-40",
        ] {
            let result = parse_strict_date("log_date", value)
                .expect_err("malformed date should be rejected");

            assert_eq!(
                error_text(&result),
                "log_date must be a YYYY-MM-DD date",
                "value: {value:?}"
            );
        }
    }
}
