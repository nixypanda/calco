use crate::db::batch::NutrientIdError;

#[derive(Debug, thiserror::Error)]
pub enum CatalogError {
    #[error("not_found: {0}")]
    NotFound(String),
    #[error("forbidden: {0}")]
    Forbidden(String),
    #[error("conflict: {0}")]
    Conflict(String),
    #[error("validation: {0}")]
    Validation(String),
    #[error("database: {0}")]
    Database(#[from] sqlx::Error),
    #[error("external food catalog unavailable")]
    ExternalUnavailable,
    #[error("external food catalog returned invalid product data")]
    ExternalInvalidResponse,
    #[error("internal: {0}")]
    Internal(String),
}

impl From<NutrientIdError> for CatalogError {
    fn from(err: NutrientIdError) -> Self {
        match err {
            NutrientIdError::UnknownCode(message) => CatalogError::Validation(message),
            NutrientIdError::Database(error) => CatalogError::Database(error),
        }
    }
}
