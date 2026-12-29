use crate::catalog::domain::calculation::NutritionError;
use crate::catalog::error::CatalogError;
use crate::db::batch::NutrientIdError;

#[derive(Debug, thiserror::Error)]
pub enum JournalError {
    #[error("not_found: {0}")]
    NotFound(String),
    #[error("missing_components: {0}")]
    MissingComponents(String),
    #[error("forbidden: {0}")]
    Forbidden(String),
    #[error("validation: {0}")]
    Validation(String),
    #[error("conflict: {0}")]
    Conflict(String),
    #[error("idempotency key already exists")]
    DuplicateIdempotencyKey,
    #[error("database: {0}")]
    Database(#[from] sqlx::Error),
    #[error("external food catalog unavailable")]
    ExternalUnavailable,
    #[error("external food catalog returned invalid product data")]
    ExternalInvalidResponse,
    #[error("internal: {0}")]
    Internal(String),
}

impl JournalError {
    pub fn changed(what: &str) -> Self {
        Self::Conflict(format!("this {what} has changed since it was read"))
    }
}

impl From<CatalogError> for JournalError {
    fn from(err: CatalogError) -> Self {
        match err {
            CatalogError::NotFound(msg) => JournalError::NotFound(msg),
            CatalogError::Forbidden(msg) => JournalError::Forbidden(msg),
            CatalogError::Conflict(msg) => JournalError::Conflict(msg),
            CatalogError::Validation(msg) => JournalError::Validation(msg),
            CatalogError::Database(e) => JournalError::Database(e),
            CatalogError::ExternalUnavailable => JournalError::ExternalUnavailable,
            CatalogError::ExternalInvalidResponse => JournalError::ExternalInvalidResponse,
            CatalogError::Internal(msg) => JournalError::Internal(msg),
        }
    }
}

impl From<NutritionError> for JournalError {
    fn from(err: NutritionError) -> Self {
        JournalError::Validation(err.to_string())
    }
}

impl From<NutrientIdError> for JournalError {
    fn from(err: NutrientIdError) -> Self {
        match err {
            NutrientIdError::UnknownCode(message) => JournalError::Validation(message),
            NutrientIdError::Database(error) => JournalError::Database(error),
        }
    }
}
