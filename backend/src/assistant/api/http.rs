//! Authenticated HTTP multipart transport for transient food drafts.

use std::time::Instant;

use crate::shared::amount::Amount;
use axum::extract::multipart::{Field, MultipartRejection};
use axum::extract::{DefaultBodyLimit, Multipart, State};
use axum::http::{HeaderValue, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};

use super::chat::chat_handler;
use super::lookup::food_lookup_handler;
use crate::AppState;
use crate::assistant::app::{
    AssistantError, FoodDraftRequest, FoodDraftService, FoodImageLimits, ImageError, ModelUsage,
};
use crate::assistant::composition::AssistantComponents;
use crate::assistant::domain::{
    Conversation, ConversationRole, ConversationTurn, ConversationValidationError, DraftNutrient,
    DraftServing, DraftValidationError, FoodDraft, FoodDraftBuilder, FoodDraftPurpose,
    FoodDraftTurn, SuggestedLog,
};
use crate::assistant::infra::AdmissionRejection;
use crate::auth::api::http::SessionUser;

const MAX_CHAT_REQUEST_BYTES: usize = 512 * 1024;
const MAX_LOOKUP_REQUEST_BYTES: usize = 4 * 1024;
const MAX_REQUEST_BYTES: usize = 41 * 1024 * 1024;
const MAX_CONVERSATION_FIELD_BYTES: usize = 92 * 1024;
const MAX_MULTIPART_FIELDS: usize = 5;

pub fn assistant_routes(state: AppState) -> Router {
    Router::new()
        .route("/ai/food-assistant/status", get(status_handler))
        .route("/ai/custom-food/draft", post(draft_handler))
        .route(
            "/ai/food-lookup",
            post(food_lookup_handler).layer(DefaultBodyLimit::max(MAX_LOOKUP_REQUEST_BYTES)),
        )
        .route(
            "/ai/chat",
            post(chat_handler).layer(DefaultBodyLimit::max(MAX_CHAT_REQUEST_BYTES)),
        )
        .layer(DefaultBodyLimit::max(MAX_REQUEST_BYTES))
        .with_state(state)
}

#[derive(Serialize)]
struct AssistantStatusResponse {
    enabled: bool,
    supports_images: bool,
    supports_lookup: bool,
    supports_chat: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ConversationRequest {
    #[serde(default)]
    purpose: FoodDraftPurposeRequest,
    turns: Vec<ConversationTurnRequest>,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "snake_case")]
enum FoodDraftPurposeRequest {
    #[default]
    CustomFood,
    AdHocLog,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct ConversationTurnRequest {
    role: ConversationRoleRequest,
    text: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum ConversationRoleRequest {
    User,
    Assistant,
}

#[derive(Serialize)]
struct AssistantDraftResponse {
    assistant_message: String,
    status: DraftStatusResponse,
    draft: Option<FoodDraftDto>,
    #[serde(skip_serializing_if = "Option::is_none")]
    suggested_log: Option<SuggestedLogResponse>,
    warnings: Vec<String>,
}

#[derive(Serialize)]
struct SuggestedLogResponse {
    amount: Amount,
    unit: String,
    total_weight_grams: Amount,
}

impl From<SuggestedLog> for SuggestedLogResponse {
    fn from(value: SuggestedLog) -> Self {
        Self {
            amount: value.amount(),
            unit: value.unit().to_owned(),
            total_weight_grams: value.total_weight_grams(),
        }
    }
}

#[derive(Deserialize, Serialize)]
pub(super) struct FoodDraftDto {
    name: String,
    brand: Option<String>,
    categories: Vec<String>,
    default_quantity: Option<Amount>,
    default_unit: Option<String>,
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
#[serde(rename_all = "snake_case")]
enum DraftStatusResponse {
    NeedsClarification,
    DraftReady,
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
        supports_chat: components.chat_service().is_some(),
    })
}

async fn draft_handler(
    user: SessionUser,
    State(components): State<AssistantComponents>,
    multipart: Result<Multipart, MultipartRejection>,
) -> Response {
    let started = Instant::now();
    let result = draft(components, user.profile.id, multipart).await;
    trace_outcome("draft", user.profile.id, started, &result);
    result.response
}

pub(super) struct DraftHttpResult {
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
    result: &DraftHttpResult,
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
) -> Result<tokio::sync::OwnedSemaphorePermit, Box<DraftHttpResult>> {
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

async fn draft(
    components: AssistantComponents,
    user_id: uuid::Uuid,
    multipart: Result<Multipart, MultipartRejection>,
) -> DraftHttpResult {
    let Some(service) = components.food_draft_service() else {
        return failure(
            StatusCode::SERVICE_UNAVAILABLE,
            "assistant_disabled",
            "assistant is unavailable",
        );
    };

    // Admit immediately after authentication and the enabled check, before
    // buffering attacker-controlled multipart fields.
    let _permit = match admit(&components, user_id) {
        Ok(permit) => permit,
        Err(result) => return *result,
    };

    let multipart = match multipart {
        Ok(value) => value,
        Err(error) if error.status() == StatusCode::PAYLOAD_TOO_LARGE => {
            return payload_too_large();
        }
        Err(_) => {
            return rejected(
                StatusCode::BAD_REQUEST,
                "invalid_multipart",
                "request must use multipart/form-data",
                "multipart/form-data extractor rejected request",
            );
        }
    };
    let request = match parse_multipart(multipart, &service).await {
        Ok(value) => value,
        Err(error) => return error,
    };

    match service.draft(request).await {
        Ok(result) => DraftHttpResult {
            response: Json(turn_to_response(result.turn)).into_response(),
            outcome: "success",
            usage: result.usage,
            rejection_reason: None,
        },
        Err(error) => assistant_failure(error),
    }
}

async fn parse_multipart(
    mut multipart: Multipart,
    service: &FoodDraftService,
) -> Result<FoodDraftRequest, DraftHttpResult> {
    let mut fields = 0;
    let mut conversation = None;
    let mut photos = Vec::new();
    let mut raw_photo_bytes = 0;
    let mut sanitized_photo_bytes = 0;
    let image_limits = service.image_limits();

    loop {
        let field = match multipart.next_field().await {
            Ok(Some(field)) => field,
            Ok(None) => break,
            Err(error) if error.status() == StatusCode::PAYLOAD_TOO_LARGE => {
                return Err(payload_too_large());
            }
            Err(_) => return Err(invalid_multipart("could not read multipart field")),
        };
        fields += 1;
        if fields > MAX_MULTIPART_FIELDS {
            if field.name() == Some("photos") {
                return Err(rejected(
                    StatusCode::BAD_REQUEST,
                    "too_many_photos",
                    "only four photos can be attached",
                    "photo count exceeded limit",
                ));
            }
            return Err(rejected(
                StatusCode::BAD_REQUEST,
                "too_many_fields",
                "request contains too many multipart fields",
                "multipart field count exceeded limit",
            ));
        }
        match field.name() {
            Some("conversation") if field.file_name().is_none() && conversation.is_none() => {
                conversation = Some(read_conversation(field).await?);
            }
            Some("photos") => {
                let Some(limits) = image_limits else {
                    return Err(rejected(
                        StatusCode::BAD_REQUEST,
                        "photos_not_supported",
                        "this assistant does not support photos",
                        "photo supplied to text-only assistant",
                    ));
                };
                if field.file_name().is_none() {
                    return Err(rejected(
                        StatusCode::BAD_REQUEST,
                        "photo_file_required",
                        "each photo must be uploaded as a file",
                        "photo part has no filename",
                    ));
                }
                if photos.len() >= limits.max_images {
                    return Err(rejected(
                        StatusCode::BAD_REQUEST,
                        "too_many_photos",
                        "only four photos can be attached",
                        "photo count exceeded limit",
                    ));
                }
                let mime_type = field.content_type().map(str::to_owned).ok_or_else(|| {
                    rejected(
                        StatusCode::BAD_REQUEST,
                        "photo_type_required",
                        "each photo must include a file type",
                        "photo content type is missing",
                    )
                })?;
                let bytes = read_photo(field, &mut raw_photo_bytes, limits).await?;
                let photo = service
                    .sanitize_photo(&mime_type, bytes)
                    .await
                    .map_err(image_failure)?;
                if photo.bytes.len() > limits.max_total_bytes.saturating_sub(sanitized_photo_bytes)
                {
                    return Err(rejected(
                        StatusCode::PAYLOAD_TOO_LARGE,
                        "photos_too_large",
                        "photos together are too large after processing",
                        "sanitized photo total exceeded byte limit",
                    ));
                }
                sanitized_photo_bytes += photo.bytes.len();
                photos.push(photo);
            }
            Some("conversation") => {
                return Err(rejected(
                    StatusCode::BAD_REQUEST,
                    "invalid_conversation_field",
                    "the conversation must be supplied once as a text field",
                    "conversation field is duplicated or has a filename",
                ));
            }
            _ => {
                return Err(rejected(
                    StatusCode::BAD_REQUEST,
                    "unexpected_field",
                    "request contains an unexpected field",
                    "unexpected multipart field",
                ));
            }
        }
    }

    let bytes = conversation.ok_or_else(|| {
        rejected(
            StatusCode::BAD_REQUEST,
            "conversation_required",
            "a conversation is required",
            "conversation multipart field is missing",
        )
    })?;
    let wire: ConversationRequest = serde_json::from_slice(&bytes).map_err(|_| {
        rejected(
            StatusCode::BAD_REQUEST,
            "invalid_conversation",
            "conversation data is malformed",
            "conversation JSON did not match the request schema",
        )
    })?;
    let conversation = conversation_turns(wire.turns).map_err(conversation_failure)?;
    Ok(FoodDraftRequest {
        purpose: match wire.purpose {
            FoodDraftPurposeRequest::CustomFood => FoodDraftPurpose::CustomFood,
            FoodDraftPurposeRequest::AdHocLog => FoodDraftPurpose::AdHocLog,
        },
        conversation,
        photos,
    })
}

pub(super) fn conversation_turns(
    turns: Vec<ConversationTurnRequest>,
) -> Result<Conversation, ConversationValidationError> {
    let turns = turns
        .into_iter()
        .map(|turn| {
            let role = match turn.role {
                ConversationRoleRequest::User => ConversationRole::User,
                ConversationRoleRequest::Assistant => ConversationRole::Assistant,
            };
            ConversationTurn::new(role, turn.text)
        })
        .collect::<Result<Vec<_>, _>>()?;
    Conversation::new(turns)
}

async fn read_conversation(mut field: Field<'_>) -> Result<Vec<u8>, DraftHttpResult> {
    let mut bytes = Vec::new();
    loop {
        let chunk = match field.chunk().await {
            Ok(Some(chunk)) => chunk,
            Ok(None) => break,
            Err(error) if error.status() == StatusCode::PAYLOAD_TOO_LARGE => {
                return Err(payload_too_large());
            }
            Err(_) => return Err(invalid_multipart("could not read conversation field")),
        };
        if chunk.len() > MAX_CONVERSATION_FIELD_BYTES.saturating_sub(bytes.len()) {
            return Err(rejected(
                StatusCode::PAYLOAD_TOO_LARGE,
                "conversation_too_large",
                "conversation data is too large",
                "conversation field exceeded byte limit",
            ));
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

async fn read_photo(
    mut field: Field<'_>,
    raw_total: &mut usize,
    limits: FoodImageLimits,
) -> Result<Vec<u8>, DraftHttpResult> {
    let mut bytes = Vec::new();
    loop {
        let chunk = match field.chunk().await {
            Ok(Some(chunk)) => chunk,
            Ok(None) => break,
            Err(error) if error.status() == StatusCode::PAYLOAD_TOO_LARGE => {
                return Err(payload_too_large());
            }
            Err(_) => return Err(invalid_multipart("could not read photo field")),
        };
        if chunk.len() > limits.max_bytes_per_image.saturating_sub(bytes.len())
            || chunk.len() > limits.max_total_bytes.saturating_sub(*raw_total)
        {
            return Err(rejected(
                StatusCode::PAYLOAD_TOO_LARGE,
                "photo_too_large",
                "a photo or the combined photos are too large",
                "raw photo byte limit exceeded",
            ));
        }
        *raw_total += chunk.len();
        bytes.extend_from_slice(&chunk);
    }
    if bytes.is_empty() {
        return Err(rejected(
            StatusCode::BAD_REQUEST,
            "photo_empty",
            "photos cannot be empty",
            "photo field is empty",
        ));
    }
    Ok(bytes)
}

pub(super) fn assistant_failure(error: AssistantError) -> DraftHttpResult {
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

fn conversation_failure(error: ConversationValidationError) -> DraftHttpResult {
    match error {
        ConversationValidationError::Empty => rejected(
            StatusCode::BAD_REQUEST,
            "conversation_empty",
            "a conversation must contain a message",
            "conversation contains no turns",
        ),
        ConversationValidationError::TooManyTurns => rejected(
            StatusCode::BAD_REQUEST,
            "conversation_too_long",
            "the conversation is full; start a new assistant session",
            "conversation turn count exceeded limit",
        ),
        ConversationValidationError::EmptyMessage => rejected(
            StatusCode::BAD_REQUEST,
            "conversation_message_empty",
            "conversation messages cannot be empty",
            "conversation contains an empty message",
        ),
        ConversationValidationError::MessageTooLong => rejected(
            StatusCode::BAD_REQUEST,
            "conversation_message_too_long",
            "conversation messages must be 4,000 characters or fewer",
            "conversation message exceeded character limit",
        ),
    }
}

fn image_failure(error: ImageError) -> DraftHttpResult {
    match error {
        ImageError::NotSupported => rejected(
            StatusCode::BAD_REQUEST,
            "photos_not_supported",
            "this assistant does not support photos",
            "photo supplied to text-only assistant",
        ),
        ImageError::Empty => rejected(
            StatusCode::BAD_REQUEST,
            "photo_empty",
            "photos cannot be empty",
            "image sanitizer received an empty photo",
        ),
        ImageError::UnsupportedType => rejected(
            StatusCode::BAD_REQUEST,
            "photo_unsupported_type",
            "photos must be JPEG, PNG, or WebP",
            "photo declared an unsupported content type",
        ),
        ImageError::TypeMismatch => rejected(
            StatusCode::BAD_REQUEST,
            "photo_type_mismatch",
            "a photo's contents do not match its file type",
            "detected photo format did not match declared content type",
        ),
        ImageError::InvalidData => rejected(
            StatusCode::BAD_REQUEST,
            "photo_invalid",
            "a photo could not be read; choose a valid JPEG, PNG, or WebP image",
            "photo could not be decoded or normalized",
        ),
        ImageError::DimensionsTooLarge => rejected(
            StatusCode::BAD_REQUEST,
            "photo_dimensions_too_large",
            "a photo has too many pixels; use a photo at or below 50 megapixels",
            "photo dimensions exceeded pixel limit",
        ),
        ImageError::EncodedTooLarge => rejected(
            StatusCode::PAYLOAD_TOO_LARGE,
            "photo_too_large",
            "a photo is too large after processing",
            "processed photo exceeded byte limit",
        ),
        ImageError::Internal => failure(
            StatusCode::INTERNAL_SERVER_ERROR,
            "assistant_error",
            "assistant request failed",
        ),
    }
}

fn invalid_multipart(reason: &'static str) -> DraftHttpResult {
    rejected(
        StatusCode::BAD_REQUEST,
        "invalid_multipart",
        "request upload could not be read",
        reason,
    )
}

fn payload_too_large() -> DraftHttpResult {
    rejected(
        StatusCode::PAYLOAD_TOO_LARGE,
        "payload_too_large",
        "request is too large",
        "request exceeded the HTTP body limit",
    )
}

fn throttled(code: &'static str, message: &'static str, retry_after: u64) -> DraftHttpResult {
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
) -> DraftHttpResult {
    rejected(status, code, message, message)
}

pub(super) fn rejected(
    status: StatusCode,
    code: &'static str,
    message: &'static str,
    reason: &'static str,
) -> DraftHttpResult {
    DraftHttpResult {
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

fn turn_to_response(turn: FoodDraftTurn) -> AssistantDraftResponse {
    match turn {
        FoodDraftTurn::NeedsClarification { assistant_message } => AssistantDraftResponse {
            assistant_message,
            status: DraftStatusResponse::NeedsClarification,
            draft: None,
            suggested_log: None,
            warnings: Vec::new(),
        },
        FoodDraftTurn::DraftReady {
            assistant_message,
            draft,
            suggested_log,
            warnings,
        } => AssistantDraftResponse {
            assistant_message,
            status: DraftStatusResponse::DraftReady,
            draft: Some(draft.into()),
            suggested_log: suggested_log.map(Into::into),
            warnings,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::assistant::domain::FoodDraftBuilder;

    #[test]
    fn response_contract_maps_the_validated_draft_to_http_fields() {
        let draft = FoodDraftBuilder::new("Dal")
            .categories(["lentils"])
            .default_quantity(Amount::ONE, "bowl")
            .nutrients([crate::assistant::domain::DraftNutrient::new(
                "ENERGY_KCAL".into(),
                Amount::from_scaled(172_125, 3),
            )
            .unwrap()])
            .servings([crate::assistant::domain::DraftServing::new(
                "bowl".into(),
                Amount::from_scaled(35_050, 2),
            )
            .unwrap()])
            .build()
            .unwrap();
        let value = serde_json::to_value(turn_to_response(
            FoodDraftTurn::ready("Review this estimate.", draft, vec![]).unwrap(),
        ))
        .unwrap();

        assert_eq!(
            value,
            serde_json::json!({
                "assistant_message": "Review this estimate.",
                "status": "draft_ready",
                "draft": {
                    "name": "Dal",
                    "brand": null,
                    "categories": ["lentils"],
                    "default_quantity": "1",
                    "default_unit": "bowl",
                    "nutrients": [{
                        "code": "ENERGY_KCAL",
                        "amount_per_100g": "172.125"
                    }],
                    "servings": [{
                        "unit": "bowl",
                        "grams_per_unit": "350.5"
                    }]
                },
                "warnings": []
            })
        );
    }
}
