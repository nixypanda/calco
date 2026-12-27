//! `POST /ai/chat`: one chat turn with the whole chat's photos, ending in text or a card of proposed changes.

use std::time::{Duration, Instant};

use axum::Json;
use axum::extract::multipart::MultipartRejection;
use axum::extract::{Multipart, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use chrono::{DateTime, NaiveDate, NaiveTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use uuid::Uuid;

use super::http::{
    AssistantHttpResult, ConversationTurnRequest, FoodDraftDto, admit, assistant_failure,
    conversation_turns, failure, rejected, trace_outcome,
};
use super::lookup::{CountryDto, WebSourceDto};
use super::upload::{Upload, read_upload};
use crate::assistant::app::chat::{
    ChatFailure, ChatRequest, FoodSource, MAX_ASSUMPTION_CHARS, MAX_ASSUMPTIONS, MAX_CARD_FOODS,
    MAX_CARD_LOGS, PendingCard, PortionNutrient, ProposedFood, ProposedItem, ProposedLog,
    SavedFoodEdit,
};
use crate::assistant::composition::AssistantComponents;
use crate::assistant::domain::MAX_DRAFT_NAME_CHARS;
use crate::auth::api::http::SessionUser;
use crate::catalog::domain::ProductId;
use crate::journal::food_log::domain::{FoodLogItemRef, MealSlot};
use crate::journal::meal::domain::MealId;
use crate::shared::amount::Amount;

const MAX_REQUEST_FIELD_BYTES: usize = 512 * 1024;
const MAX_CARD_TEXT_CHARS: usize = MAX_DRAFT_NAME_CHARS;
/// A stalled upload would otherwise hold one of the few request slots for good.
const UPLOAD_TIMEOUT: Duration = Duration::from_secs(60);
const MAX_CHANGED_CODES: usize = 100;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct ChatTurnRequest {
    conversation_id: Uuid,
    turns: Vec<ConversationTurnRequest>,
    /// The user's local date.
    today: NaiveDate,
    /// The user's local time as `HH:MM`.
    local_time: Option<String>,
    country: Option<CountryDto>,
    /// The unsaved card on screen, with the user's edits.
    card: Option<CardDto<Value>>,
}

#[derive(Serialize)]
struct ChatTurnResponse {
    message: String,
    /// Null leaves the card on screen as it is; otherwise it is replaced.
    card: Option<CardDto<FoodSourceDto>>,
    /// The exact texts sent to the search provider.
    web_searches: Vec<String>,
}

#[derive(Deserialize, Serialize)]
struct CardDto<Source> {
    foods: Vec<CardFoodDto<Source>>,
    logs: Vec<CardLogDto>,
}

#[derive(Deserialize, Serialize)]
struct CardFoodDto<Source> {
    id: String,
    draft: FoodDraftDto,
    source: Source,
    /// Nutrients that no longer match `source`.
    changed_codes: Vec<String>,
    assumptions: Vec<String>,
    /// Set when saving changes this food instead of adding one.
    edits: Option<FoodEditDto>,
}

#[derive(Deserialize, Serialize)]
struct FoodEditDto {
    food_id: Uuid,
    /// Send as `expected_updated_at` when saving.
    updated_at: DateTime<Utc>,
    before: FoodDraftDto,
}

#[derive(Serialize)]
#[serde(untagged)]
enum FoodSourceDto {
    New(NewSourceDto),
    Unchanged(Value),
}

#[derive(Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum NewSourceDto {
    Web(WebSourceDto),
    User,
    Photo,
    Estimate,
    Saved { source_url: Option<String> },
    Copy { source_url: Option<String> },
}

#[derive(Deserialize, Serialize)]
struct CardLogDto {
    id: String,
    log_date: NaiveDate,
    meal_slot: Option<String>,
    item: CardItemDto,
    name: String,
    brand: Option<String>,
    quantity: CardQuantityDto,
    /// Totals for the portion.
    nutrients: Vec<CardNutrientDto>,
    assumptions: Vec<String>,
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum CardItemDto {
    Product { id: Uuid },
    Meal { id: Uuid },
    NewFood { food_id: String },
    OneOff,
}

#[derive(Deserialize, Serialize)]
struct CardQuantityDto {
    amount: Amount,
    unit: String,
}

#[derive(Deserialize, Serialize)]
struct CardNutrientDto {
    code: String,
    amount: Amount,
    unit: String,
}

pub(super) async fn chat_handler(
    user: SessionUser,
    State(components): State<AssistantComponents>,
    multipart: Result<Multipart, MultipartRejection>,
) -> Response {
    let started = Instant::now();
    let result = chat(components, user.profile.id, multipart).await;
    trace_outcome("chat", user.profile.id, started, &result);
    result.response
}

async fn chat(
    components: AssistantComponents,
    user_id: Uuid,
    multipart: Result<Multipart, MultipartRejection>,
) -> AssistantHttpResult {
    let Some(service) = components.chat_service() else {
        return failure(
            StatusCode::SERVICE_UNAVAILABLE,
            "assistant_disabled",
            "assistant is unavailable",
        );
    };
    let _permit = match admit(&components, user_id) {
        Ok(permit) => permit,
        Err(result) => return *result,
    };
    let upload = read_upload(
        multipart,
        "request",
        MAX_REQUEST_FIELD_BYTES,
        service.images(),
    );
    let upload = match tokio::time::timeout(UPLOAD_TIMEOUT, upload).await {
        Ok(Ok(upload)) => upload,
        Ok(Err(result)) => return *result,
        Err(_) => {
            return failure(
                StatusCode::GATEWAY_TIMEOUT,
                "chat_timed_out",
                "sending the message took too long",
            );
        }
    };
    let Some(request) = upload_to_chat(user_id, upload) else {
        return rejected(
            StatusCode::BAD_REQUEST,
            "invalid_chat",
            "the chat request is invalid",
            "chat request failed validation",
        );
    };
    match service.reply(request).await {
        Ok(reply) => AssistantHttpResult {
            response: Json(ChatTurnResponse {
                message: reply.message,
                card: reply.card.map(card_to_dto),
                web_searches: reply.web_searches,
            })
            .into_response(),
            outcome: "success",
            usage: Some(reply.usage),
            rejection_reason: None,
        },
        Err(ChatFailure::TimedOut) => failure(
            StatusCode::GATEWAY_TIMEOUT,
            "chat_timed_out",
            "the assistant took too long",
        ),
        Err(ChatFailure::TooManySteps) => failure(
            StatusCode::BAD_GATEWAY,
            "chat_incomplete",
            "the assistant could not finish; try a shorter request",
        ),
        Err(ChatFailure::Assistant(error)) => assistant_failure(error),
    }
}

fn upload_to_chat(user_id: Uuid, upload: Upload) -> Option<ChatRequest> {
    let request: ChatTurnRequest = serde_json::from_slice(&upload.json).ok()?;
    let new_photos = request.turns.last()?.photos;
    if new_photos > upload.photos.len() {
        return None;
    }
    if let Some(time) = &request.local_time {
        NaiveTime::parse_from_str(time, "%H:%M").ok()?;
    }
    Some(ChatRequest {
        user_id,
        conversation_id: request.conversation_id,
        conversation: conversation_turns(request.turns).ok()?,
        today: request.today,
        local_time: request.local_time,
        country: request.country.map(Into::into),
        card: match request.card {
            None => None,
            Some(card) => Some(dto_to_card(card)?),
        },
        photos: upload.photos,
        new_photos,
    })
}

fn dto_to_card(card: CardDto<Value>) -> Option<PendingCard> {
    if card.foods.len() > MAX_CARD_FOODS || card.logs.len() > MAX_CARD_LOGS {
        return None;
    }
    let short = |value: &str| value.chars().count() <= MAX_CARD_TEXT_CHARS;
    let assumptions = |values: Vec<String>| {
        let fits = values.len() <= MAX_ASSUMPTIONS
            && values
                .iter()
                .all(|value| value.chars().count() <= MAX_ASSUMPTION_CHARS);
        fits.then_some(values)
    };
    let foods = card
        .foods
        .into_iter()
        .map(|food| {
            Some(ProposedFood {
                id: Some(food.id).filter(|id| short(id))?,
                draft: food.draft.try_into().ok()?,
                source: FoodSource::Unchanged(food.source),
                changed_codes: Some(food.changed_codes).filter(|codes| {
                    codes.len() <= MAX_CHANGED_CODES && codes.iter().all(|code| short(code))
                })?,
                assumptions: assumptions(food.assumptions)?,
                edits: match food.edits {
                    None => None,
                    Some(edit) => Some(SavedFoodEdit {
                        food_id: edit.food_id,
                        updated_at: edit.updated_at,
                        before: edit.before.try_into().ok()?,
                    }),
                },
            })
        })
        .collect::<Option<Vec<_>>>()?;
    let logs = card
        .logs
        .into_iter()
        .map(|log| {
            let texts = [
                Some(&log.name),
                log.brand.as_ref(),
                Some(&log.quantity.unit),
            ];
            if !texts.into_iter().flatten().all(|text| short(text)) {
                return None;
            }
            Some(ProposedLog {
                id: Some(log.id).filter(|id| short(id))?,
                log_date: log.log_date,
                meal_slot: match log.meal_slot {
                    None => None,
                    Some(slot) => Some(slot.parse::<MealSlot>().ok()?),
                },
                item: match log.item {
                    CardItemDto::Product { id } => {
                        ProposedItem::Existing(FoodLogItemRef::Product(ProductId(id)))
                    }
                    CardItemDto::Meal { id } => {
                        ProposedItem::Existing(FoodLogItemRef::Meal(MealId(id)))
                    }
                    CardItemDto::NewFood { food_id } => {
                        ProposedItem::NewFood(Some(food_id).filter(|id| short(id))?)
                    }
                    CardItemDto::OneOff => ProposedItem::OneOff,
                },
                name: log.name,
                brand: log.brand,
                quantity: log.quantity.amount,
                unit: log.quantity.unit,
                nutrients: log
                    .nutrients
                    .into_iter()
                    .map(|value| PortionNutrient {
                        code: value.code,
                        amount: value.amount,
                        unit: value.unit,
                    })
                    .collect(),
                assumptions: assumptions(log.assumptions)?,
            })
        })
        .collect::<Option<Vec<_>>>()?;
    Some(PendingCard { foods, logs })
}

fn card_to_dto(card: PendingCard) -> CardDto<FoodSourceDto> {
    CardDto {
        foods: card
            .foods
            .into_iter()
            .map(|food| CardFoodDto {
                id: food.id,
                draft: food.draft.into(),
                source: match food.source {
                    FoodSource::Web(evidence) => {
                        FoodSourceDto::New(NewSourceDto::Web((*evidence).into()))
                    }
                    FoodSource::User => FoodSourceDto::New(NewSourceDto::User),
                    FoodSource::Photo => FoodSourceDto::New(NewSourceDto::Photo),
                    FoodSource::Estimate => FoodSourceDto::New(NewSourceDto::Estimate),
                    FoodSource::Saved { source_url } => {
                        FoodSourceDto::New(NewSourceDto::Saved { source_url })
                    }
                    FoodSource::Copy { source_url } => {
                        FoodSourceDto::New(NewSourceDto::Copy { source_url })
                    }
                    FoodSource::Unchanged(value) => FoodSourceDto::Unchanged(value),
                },
                changed_codes: food.changed_codes,
                assumptions: food.assumptions,
                edits: food.edits.map(|edit| FoodEditDto {
                    food_id: edit.food_id,
                    updated_at: edit.updated_at,
                    before: edit.before.into(),
                }),
            })
            .collect(),
        logs: card
            .logs
            .into_iter()
            .map(|log| CardLogDto {
                id: log.id,
                assumptions: log.assumptions,
                log_date: log.log_date,
                meal_slot: log.meal_slot.map(|slot| slot.as_str().to_owned()),
                item: match log.item {
                    ProposedItem::Existing(FoodLogItemRef::Product(id)) => {
                        CardItemDto::Product { id: id.0 }
                    }
                    ProposedItem::Existing(FoodLogItemRef::Meal(id)) => {
                        CardItemDto::Meal { id: id.0 }
                    }
                    ProposedItem::NewFood(food_id) => CardItemDto::NewFood { food_id },
                    ProposedItem::OneOff => CardItemDto::OneOff,
                },
                name: log.name,
                brand: log.brand,
                quantity: CardQuantityDto {
                    amount: log.quantity,
                    unit: log.unit,
                },
                nutrients: log
                    .nutrients
                    .into_iter()
                    .map(|value| CardNutrientDto {
                        code: value.code,
                        amount: value.amount,
                        unit: value.unit,
                    })
                    .collect(),
            })
            .collect(),
    }
}
