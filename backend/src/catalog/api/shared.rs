use crate::shared::amount::Amount;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Json, Response};
use schemars::JsonSchema;
use serde::Serialize;

use crate::catalog::error::CatalogError;

pub const SUMMARY_NUTRIENT_CODES: [&str; 5] =
    ["ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G", "FIBER_G"];

#[derive(Serialize, Clone, Default, JsonSchema)]
pub struct NutrientSummaryDto {
    pub energy_kcal: Option<Amount>,
    pub protein_g: Option<Amount>,
    pub carbs_g: Option<Amount>,
    pub fat_g: Option<Amount>,
    pub fiber_g: Option<Amount>,
}

pub fn is_summary_nutrient_code(code: &str) -> bool {
    SUMMARY_NUTRIENT_CODES.contains(&code)
}

pub fn nutrient_summary_from_entries<I>(entries: I) -> NutrientSummaryDto
where
    I: IntoIterator<Item = (String, Amount)>,
{
    let mut summary = NutrientSummaryDto::default();
    for (code, amount) in entries {
        match code.as_str() {
            "ENERGY_KCAL" => summary.energy_kcal = Some(amount),
            "PROTEIN_G" => summary.protein_g = Some(amount),
            "CARBS_G" => summary.carbs_g = Some(amount),
            "FAT_G" => summary.fat_g = Some(amount),
            "FIBER_G" => summary.fiber_g = Some(amount),
            _ => {}
        }
    }
    summary
}

#[derive(Serialize)]
pub struct ErrorResponse {
    pub error: ErrorBody,
}

#[derive(Serialize)]
pub struct ErrorBody {
    pub code: String,
    pub message: String,
}

pub fn error_response(code: &str, message: String) -> (StatusCode, Json<ErrorResponse>) {
    (
        match code {
            "not_found" => StatusCode::NOT_FOUND,
            "missing_components" => StatusCode::NOT_FOUND,
            "forbidden" => StatusCode::FORBIDDEN,
            "validation" => StatusCode::BAD_REQUEST,
            _ => StatusCode::INTERNAL_SERVER_ERROR,
        },
        Json(ErrorResponse {
            error: ErrorBody {
                code: code.to_string(),
                message,
            },
        }),
    )
}

pub fn internal_error<E: std::fmt::Display>(e: E) -> (StatusCode, Json<ErrorResponse>) {
    tracing::error!(error = %e, "request failed");
    error_response("internal", "internal server error".into())
}

impl IntoResponse for CatalogError {
    fn into_response(self) -> Response {
        match self {
            CatalogError::NotFound(msg) => error_response("not_found", msg).into_response(),
            CatalogError::Forbidden(msg) => error_response("forbidden", msg).into_response(),
            CatalogError::Validation(msg) => error_response("validation", msg).into_response(),
            CatalogError::ExternalUnavailable => (
                StatusCode::SERVICE_UNAVAILABLE,
                Json(ErrorResponse {
                    error: ErrorBody {
                        code: "external_unavailable".into(),
                        message: "external food catalog is temporarily unavailable".into(),
                    },
                }),
            )
                .into_response(),
            CatalogError::ExternalInvalidResponse => (
                StatusCode::BAD_GATEWAY,
                Json(ErrorResponse {
                    error: ErrorBody {
                        code: "external_invalid_response".into(),
                        message: "external food catalog returned unusable product data".into(),
                    },
                }),
            )
                .into_response(),
            CatalogError::Database(_) | CatalogError::Internal(_) => {
                internal_error(self).into_response()
            }
        }
    }
}
