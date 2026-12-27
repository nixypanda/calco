//! `POST /ai/chat`: one chat turn, ending in text or a card of proposed changes.

use std::time::Instant;

use axum::Json;
use axum::extract::State;
use axum::extract::rejection::JsonRejection;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use chrono::{NaiveDate, NaiveTime};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use uuid::Uuid;

use super::http::{
    ConversationTurnRequest, DraftHttpResult, FoodDraftDto, admit, assistant_failure,
    conversation_turns, failure, rejected, trace_outcome,
};
use super::lookup::{CountryDto, WebSourceDto};
use crate::assistant::app::chat::{
    ChatFailure, ChatRequest, FoodSource, MAX_CARD_FOODS, MAX_CARD_LOGS, PendingCard,
    PortionNutrient, ProposedFood, ProposedItem, ProposedLog,
};
use crate::assistant::composition::AssistantComponents;
use crate::auth::api::http::SessionUser;
use crate::catalog::domain::ProductId;
use crate::journal::food_log::domain::{FoodLogItemRef, MealSlot};
use crate::journal::meal::domain::MealId;
use crate::shared::amount::Amount;

const MAX_CARD_TEXT_CHARS: usize = 200;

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
    Estimate,
}

#[derive(Deserialize, Serialize)]
struct CardLogDto {
    log_date: NaiveDate,
    meal_slot: Option<String>,
    item: CardItemDto,
    name: String,
    brand: Option<String>,
    quantity: CardQuantityDto,
    /// Totals for the portion.
    nutrients: Vec<CardNutrientDto>,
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
    request: Result<Json<ChatTurnRequest>, JsonRejection>,
) -> Response {
    let started = Instant::now();
    let result = chat(components, user.profile.id, request).await;
    trace_outcome("chat", user.profile.id, started, &result);
    result.response
}

async fn chat(
    components: AssistantComponents,
    user_id: Uuid,
    request: Result<Json<ChatTurnRequest>, JsonRejection>,
) -> DraftHttpResult {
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
    let Some(request) = request
        .ok()
        .and_then(|Json(request)| request_to_chat(user_id, request))
    else {
        return rejected(
            StatusCode::BAD_REQUEST,
            "invalid_chat",
            "the chat request is invalid",
            "chat request failed validation",
        );
    };
    match service.reply(request).await {
        Ok(reply) => DraftHttpResult {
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

fn request_to_chat(user_id: Uuid, request: ChatTurnRequest) -> Option<ChatRequest> {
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
    })
}

fn dto_to_card(card: CardDto<Value>) -> Option<PendingCard> {
    if card.foods.len() > MAX_CARD_FOODS || card.logs.len() > MAX_CARD_LOGS {
        return None;
    }
    let short = |value: &str| value.chars().count() <= MAX_CARD_TEXT_CHARS;
    let foods = card
        .foods
        .into_iter()
        .map(|food| {
            Some(ProposedFood {
                id: Some(food.id).filter(|id| short(id))?,
                draft: food.draft.try_into().ok()?,
                source: FoodSource::Unchanged(food.source),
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
                    FoodSource::Estimate => FoodSourceDto::New(NewSourceDto::Estimate),
                    FoodSource::Unchanged(value) => FoodSourceDto::Unchanged(value),
                },
            })
            .collect(),
        logs: card
            .logs
            .into_iter()
            .map(|log| CardLogDto {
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
