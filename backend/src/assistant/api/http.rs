//! Routes, limits and shared JSON types for the assistant.

use std::time::Instant;

use crate::shared::amount::Amount;
use axum::extract::{DefaultBodyLimit, State};
use axum::http::{HeaderValue, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};

use super::chat::chat_handler;
use super::lookup::food_lookup_handler;
use crate::AppState;
use crate::assistant::app::{AssistantError, ModelUsage};
use crate::assistant::composition::AssistantComponents;
use crate::assistant::domain::{
    Conversation, ConversationRole, ConversationTurn, ConversationValidationError, DraftNutrient,
    DraftServing, DraftValidationError, FoodDraft, FoodDraftBuilder,
};
use crate::assistant::infra::AdmissionRejection;
use crate::auth::api::http::SessionUser;
use crate::catalog::domain::Barcode;

const MAX_LOOKUP_REQUEST_BYTES: usize = 4 * 1024;
const MAX_REQUEST_BYTES: usize = 42 * 1024 * 1024;

pub fn assistant_routes(state: AppState) -> Router {
    Router::new()
        .route("/ai/status", get(status_handler))
        .route(
            "/ai/food-lookup",
            post(food_lookup_handler).layer(DefaultBodyLimit::max(MAX_LOOKUP_REQUEST_BYTES)),
        )
        .route("/ai/chat", post(chat_handler))
        .layer(DefaultBodyLimit::max(MAX_REQUEST_BYTES))
        .with_state(state)
}

#[derive(Serialize)]
struct AssistantStatusResponse {
    enabled: bool,
    supports_images: bool,
    supports_lookup: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct ConversationTurnRequest {
    role: ConversationRoleRequest,
    text: String,
    /// How many photos were sent with this message.
    #[serde(default)]
    pub(super) photos: usize,
    barcode: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum ConversationRoleRequest {
    User,
    Assistant,
}

#[derive(Deserialize, Serialize)]
pub(super) struct FoodDraftDto {
    name: String,
    brand: Option<String>,
    categories: Vec<String>,
    default_quantity: Option<Amount>,
    default_unit: Option<String>,
    barcode: Option<String>,
    nutrients: Vec<DraftNutrientDto>,
    servings: Vec<DraftServingDto>,
}

#[derive(Deserialize, Serialize)]
struct DraftNutrientDto {
    code: String,
    amount_per_100g: Amount,
}

#[derive(Deserialize, Serialize)]
struct DraftServingDto {
    unit: String,
    grams_per_unit: Amount,
}

impl TryFrom<FoodDraftDto> for FoodDraft {
    type Error = DraftValidationError;

    fn try_from(draft: FoodDraftDto) -> Result<Self, Self::Error> {
        FoodDraftBuilder::new(draft.name)
            .optional_brand(draft.brand)
            .categories(draft.categories)
            .optional_default_quantity(draft.default_quantity, draft.default_unit)
            .barcode(draft.barcode)
            .nutrients(
                draft
                    .nutrients
                    .into_iter()
                    .map(|value| DraftNutrient::new(value.code, value.amount_per_100g))
                    .collect::<Result<Vec<_>, _>>()?,
            )
            .servings(
                draft
                    .servings
                    .into_iter()
                    .map(|value| DraftServing::new(value.unit, value.grams_per_unit))
                    .collect::<Result<Vec<_>, _>>()?,
            )
            .build()
    }
}

impl From<FoodDraft> for FoodDraftDto {
    fn from(draft: FoodDraft) -> Self {
        Self {
            name: draft.name().to_owned(),
            brand: draft.brand().map(str::to_owned),
            categories: draft.categories().to_vec(),
            default_quantity: draft.default_quantity(),
            default_unit: draft.default_unit().map(str::to_owned),
            barcode: draft.barcode().map(str::to_owned),
            nutrients: draft
                .nutrients()
                .iter()
                .map(|nutrient| DraftNutrientDto {
                    code: nutrient.code().to_owned(),
                    amount_per_100g: nutrient.amount_per_100g(),
                })
                .collect(),
            servings: draft
                .servings()
                .iter()
                .map(|serving| DraftServingDto {
                    unit: serving.unit().to_owned(),
                    grams_per_unit: serving.grams_per_unit(),
                })
                .collect(),
        }
    }
}

#[derive(Serialize)]
struct ErrorResponse {
    error: ErrorBody,
}

#[derive(Serialize)]
struct ErrorBody {
    code: &'static str,
    message: &'static str,
}

async fn status_handler(
    _user: SessionUser,
    State(components): State<AssistantComponents>,
) -> Json<AssistantStatusResponse> {
    Json(AssistantStatusResponse {
        enabled: components.is_enabled(),
        supports_images: components.supports_images(),
        supports_lookup: components.food_lookup_service().is_some(),
    })
}

pub(super) struct AssistantHttpResult {
    pub(super) response: Response,
    pub(super) outcome: &'static str,
    pub(super) usage: Option<ModelUsage>,
    pub(super) rejection_reason: Option<&'static str>,
}

/// Records what happened, never what was said.
pub(super) fn trace_outcome(
    operation: &'static str,
    user_id: uuid::Uuid,
    started: Instant,
    result: &AssistantHttpResult,
) {
    let latency_ms = started.elapsed().as_millis() as u64;
    if let Some(reason) = result.rejection_reason {
        tracing::warn!(
            %user_id,
            operation,
            latency_ms,
            outcome = result.outcome,
            reason,
            "assistant request rejected"
        );
    } else {
        tracing::info!(
            %user_id,
            operation,
            latency_ms,
            outcome = result.outcome,
            input_tokens = result.usage.and_then(|value| value.input_tokens),
            output_tokens = result.usage.and_then(|value| value.output_tokens),
            "assistant request completed"
        );
    }
}

pub(super) fn admit(
    components: &AssistantComponents,
    user_id: uuid::Uuid,
) -> Result<tokio::sync::OwnedSemaphorePermit, Box<AssistantHttpResult>> {
    components
        .request_admission
        .try_acquire(user_id)
        .map_err(|rejection| {
            Box::new(match rejection {
                AdmissionRejection::RateLimitExceeded {
                    retry_after_seconds,
                } => throttled("rate_limited", "too many requests", retry_after_seconds),
                AdmissionRejection::AtCapacity => {
                    throttled("assistant_busy", "assistant is busy", 1)
                }
                AdmissionRejection::StateUnavailable => assistant_failure(AssistantError::Internal),
            })
        })
}

pub(super) fn conversation_turns(
    turns: Vec<ConversationTurnRequest>,
) -> Result<Conversation, ConversationValidationError> {
    let turns = turns
        .into_iter()
        .map(|turn| match turn.role {
            ConversationRoleRequest::User => {
                let barcode = turn
                    .barcode
                    .map(|code| Barcode::new(&code))
                    .transpose()
                    .map_err(|_| ConversationValidationError::InvalidBarcode)?;
                ConversationTurn::with_attachments(&turn.text, turn.photos, barcode.as_ref())
            }
            ConversationRoleRequest::Assistant => {
                ConversationTurn::new(ConversationRole::Assistant, turn.text)
            }
        })
        .collect::<Result<Vec<_>, _>>()?;
    Conversation::new(turns)
}

pub(super) fn assistant_failure(error: AssistantError) -> AssistantHttpResult {
    match error {
        AssistantError::InvalidInput => rejected(
            StatusCode::BAD_REQUEST,
            "invalid_conversation",
            "conversation data is invalid",
            "assistant input validation failed",
        ),
        AssistantError::ModelUnavailable => failure(
            StatusCode::BAD_GATEWAY,
            "provider_unavailable",
            "assistant provider is unavailable",
        ),
        AssistantError::InvalidModelResponse => failure(
            StatusCode::BAD_GATEWAY,
            "invalid_provider_response",
            "assistant provider returned an invalid response",
        ),
        AssistantError::Internal => failure(
            StatusCode::INTERNAL_SERVER_ERROR,
            "assistant_error",
            "assistant request failed",
        ),
    }
}

fn throttled(code: &'static str, message: &'static str, retry_after: u64) -> AssistantHttpResult {
    let mut result = failure(StatusCode::TOO_MANY_REQUESTS, code, message);
    result.response.headers_mut().insert(
        header::RETRY_AFTER,
        HeaderValue::from_str(&retry_after.to_string())
            .unwrap_or_else(|_| HeaderValue::from_static("1")),
    );
    result
}

pub(super) fn failure(
    status: StatusCode,
    code: &'static str,
    message: &'static str,
) -> AssistantHttpResult {
    rejected(status, code, message, message)
}

pub(super) fn rejected(
    status: StatusCode,
    code: &'static str,
    message: &'static str,
    reason: &'static str,
) -> AssistantHttpResult {
    AssistantHttpResult {
        response: (
            status,
            Json(ErrorResponse {
                error: ErrorBody { code, message },
            }),
        )
            .into_response(),
        outcome: code,
        usage: None,
        rejection_reason: Some(reason),
    }
}
