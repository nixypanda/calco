use axum::extract::FromRef;
use rmcp::{
    Json, RoleServer, handler::server::wrapper::Parameters, model::CallToolResult,
    service::RequestContext, tool, tool_router,
};
use rust_decimal::Decimal;
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::catalog::domain::calculation::Quantity;
use crate::catalog::domain::{ProductId, UnitCode};
use crate::journal::food_log::api::dto::{
    LogListResponse, LogResponse, LogSummaryResponse, food_log_day_summaries_to_response,
    food_log_to_response, food_logs_to_list_response, normalize_device_timezone,
};
use crate::journal::food_log::app::LogFoodInput;
use crate::journal::food_log::domain::{FoodLogId, FoodLogItemRef, IdempotencyKey, MealSlot};
use crate::journal::meal::domain::MealId;
use crate::journal::module::FoodLogModule;
use crate::mcp::McpServer;
use crate::mcp::auth::{read_user, write_user};
use crate::mcp::tool::{
    catalog_error_to_tool_error, journal_error_to_tool_error, parse_strict_date,
};

#[derive(Debug, Deserialize, JsonSchema)]
pub struct GetDailySummaryParams {
    /// First day in the summary range, formatted as strict `YYYY-MM-DD`.
    pub from_date: String,
    /// Last day in the summary range, formatted as strict `YYYY-MM-DD`.
    pub to_date: String,
}

#[derive(Debug, Clone, Copy, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum MealSlotParam {
    Breakfast,
    Lunch,
    Dinner,
    Snack,
    LateNightSnack,
}

impl From<MealSlotParam> for MealSlot {
    fn from(slot: MealSlotParam) -> Self {
        match slot {
            MealSlotParam::Breakfast => MealSlot::Breakfast,
            MealSlotParam::Lunch => MealSlot::Lunch,
            MealSlotParam::Dinner => MealSlot::Dinner,
            MealSlotParam::Snack => MealSlot::Snack,
            MealSlotParam::LateNightSnack => MealSlot::LateNightSnack,
        }
    }
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum LogItemParam {
    Product { id: Uuid },
    Meal { id: Uuid },
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct LogQuantityParam {
    /// Positive decimal amount.
    pub amount: Decimal,
    /// Unit code accepted by the logged item, for example `g`, `kg`, or a configured serving unit.
    pub unit: String,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct CreateLogParams {
    /// Day to log the food on, formatted as strict `YYYY-MM-DD`.
    pub log_date: String,
    /// Optional meal slot for the log.
    pub meal_slot: Option<MealSlotParam>,
    /// Optional IANA-style device timezone label, for example `Asia/Kolkata`.
    pub device_timezone: Option<String>,
    /// Catalog item to log.
    pub item: LogItemParam,
    /// Logged quantity and its unit.
    pub quantity: LogQuantityParam,
    /// Optional free-form notes.
    pub notes: Option<String>,
    /// Optional idempotency key. Repeating the same key with the same request returns the existing log; reusing a key with a different request is an error.
    #[schemars(length(max = IdempotencyKey::MAX_LEN))]
    pub idempotency_key: Option<String>,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct ListLogsParams {
    /// Day to list, formatted as strict `YYYY-MM-DD`.
    pub log_date: String,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct DeleteLogParams {
    /// Food log UUID to delete.
    pub log_id: Uuid,
}

#[derive(Serialize, JsonSchema)]
pub struct DeleteLogResponse {
    pub deleted: bool,
}

#[tool_router(router = food_log_tools, vis = "pub(crate)")]
impl McpServer {
    #[tool(
        description = "Read the caller's daily calorie and macro totals for an inclusive date range. The range is limited to a 366-day difference (up to 367 inclusive days), and only days with food logs are returned.",
        annotations(read_only_hint = true)
    )]
    async fn get_daily_summary(
        &self,
        Parameters(params): Parameters<GetDailySummaryParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<LogSummaryResponse>, CallToolResult> {
        let user = read_user(&context)?;
        let module = FoodLogModule::from_ref(&self.state);
        let from_date = parse_strict_date("from_date", &params.from_date)?;
        let to_date = parse_strict_date("to_date", &params.to_date)?;
        let days = module
            .food_log_history_services
            .summarize_by_date(user.profile_id, from_date, to_date)
            .await
            .map_err(journal_error_to_tool_error)?;

        Ok(Json(food_log_day_summaries_to_response(days)))
    }

    #[tool(
        description = "List the caller's food logs for one day, ordered like GET /api/logs. Both read and read_write API keys may call this tool.",
        annotations(read_only_hint = true)
    )]
    async fn list_logs(
        &self,
        Parameters(params): Parameters<ListLogsParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<LogListResponse>, CallToolResult> {
        let user = read_user(&context)?;
        let module = FoodLogModule::from_ref(&self.state);
        let log_date = parse_strict_date("log_date", &params.log_date)?;
        let logs = module
            .food_log_services
            .list_food_logs(user.profile_id, log_date)
            .await
            .map_err(journal_error_to_tool_error)?;

        Ok(Json(food_logs_to_list_response(log_date, logs)))
    }

    #[tool(
        description = "Create one food log for the authenticated profile from a catalog product or meal. Provide idempotency_key to make retries safe: repeating the same key with the same request returns the existing log; reusing a key with a different request is an error.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    async fn create_log(
        &self,
        Parameters(params): Parameters<CreateLogParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<LogResponse>, CallToolResult> {
        let user = write_user(&context)?;
        let module = FoodLogModule::from_ref(&self.state);
        let (input, key) = create_log_params_to_input(params)?;
        let outcome = module
            .food_log_services
            .log_item_idempotent(user.profile_id, input, key)
            .await
            .map_err(journal_error_to_tool_error)?;

        Ok(Json(food_log_to_response(&outcome.log)))
    }

    #[tool(
        description = "Delete one of the caller's food logs. This is destructive and cannot be undone.",
        annotations(read_only_hint = false, destructive_hint = true)
    )]
    async fn delete_log(
        &self,
        Parameters(params): Parameters<DeleteLogParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<DeleteLogResponse>, CallToolResult> {
        let user = write_user(&context)?;
        let module = FoodLogModule::from_ref(&self.state);
        module
            .food_log_services
            .delete_food_log(FoodLogId(params.log_id), user.profile_id)
            .await
            .map_err(journal_error_to_tool_error)?;

        Ok(Json(DeleteLogResponse { deleted: true }))
    }
}

fn create_log_params_to_input(
    params: CreateLogParams,
) -> Result<(LogFoodInput, Option<IdempotencyKey>), CallToolResult> {
    let log_date = parse_strict_date("log_date", &params.log_date)?;
    let item = match params.item {
        LogItemParam::Product { id } => FoodLogItemRef::Product(ProductId(id)),
        LogItemParam::Meal { id } => FoodLogItemRef::Meal(MealId(id)),
    };
    let quantity = Quantity::new(params.quantity.amount, UnitCode(params.quantity.unit))
        .map_err(catalog_error_to_tool_error)?;
    let device_timezone =
        normalize_device_timezone(params.device_timezone).map_err(journal_error_to_tool_error)?;
    let idempotency_key = params
        .idempotency_key
        .map(IdempotencyKey::new)
        .transpose()
        .map_err(journal_error_to_tool_error)?;

    Ok((
        LogFoodInput {
            log_date,
            meal_slot: params.meal_slot.map(Into::into),
            device_timezone,
            item,
            quantity,
            notes: params.notes,
        },
        idempotency_key,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::NaiveDate;

    fn error_text(result: &CallToolResult) -> String {
        assert_eq!(result.is_error, Some(true));
        result
            .content
            .first()
            .and_then(|content| content.as_text())
            .map(|text| text.text.clone())
            .expect("tool error should contain a text content block")
    }

    fn sample_product_id() -> Uuid {
        Uuid::from_u128(1111)
    }

    fn valid_params() -> CreateLogParams {
        CreateLogParams {
            log_date: "2026-01-02".to_string(),
            meal_slot: Some(MealSlotParam::Lunch),
            device_timezone: Some("Asia/Kolkata".to_string()),
            item: LogItemParam::Product {
                id: sample_product_id(),
            },
            quantity: LogQuantityParam {
                amount: Decimal::new(100, 0),
                unit: "g".to_string(),
            },
            notes: Some("note".to_string()),
            idempotency_key: Some("key-1".to_string()),
        }
    }

    #[test]
    fn meal_slot_param_converts_to_meal_slot_for_all_variants() {
        assert_eq!(
            MealSlot::from(MealSlotParam::Breakfast),
            MealSlot::Breakfast
        );
        assert_eq!(MealSlot::from(MealSlotParam::Lunch), MealSlot::Lunch);
        assert_eq!(MealSlot::from(MealSlotParam::Dinner), MealSlot::Dinner);
        assert_eq!(MealSlot::from(MealSlotParam::Snack), MealSlot::Snack);
        assert_eq!(
            MealSlot::from(MealSlotParam::LateNightSnack),
            MealSlot::LateNightSnack
        );
    }

    #[test]
    fn create_log_params_to_input_converts_valid_params() {
        let (input, key) =
            create_log_params_to_input(valid_params()).expect("valid params should convert");

        assert_eq!(input.log_date, NaiveDate::from_ymd_opt(2026, 1, 2).unwrap());
        assert_eq!(input.meal_slot, Some(MealSlot::Lunch));
        assert_eq!(input.device_timezone.as_deref(), Some("Asia/Kolkata"));
        assert!(
            matches!(input.item, FoodLogItemRef::Product(ProductId(id)) if id == sample_product_id())
        );
        assert_eq!(input.quantity.amount(), Decimal::new(100, 0));
        assert_eq!(input.quantity.unit(), &UnitCode("g".to_string()));
        assert_eq!(input.notes.as_deref(), Some("note"));
        assert_eq!(key, Some(IdempotencyKey::new("key-1").unwrap()));
    }

    #[test]
    fn create_log_params_to_input_rejects_zero_and_negative_amounts() {
        for amount in [Decimal::ZERO, Decimal::new(-1, 0)] {
            let mut params = valid_params();
            params.quantity.amount = amount;

            let result = create_log_params_to_input(params)
                .err()
                .expect("non-positive amount should be rejected");

            assert_eq!(error_text(&result), "quantity amount must be positive");
        }
    }

    #[test]
    fn create_log_params_to_input_rejects_bad_date() {
        let mut params = valid_params();
        params.log_date = "2026-1-2".to_string();

        let result = create_log_params_to_input(params)
            .err()
            .expect("malformed date should be rejected");

        assert_eq!(error_text(&result), "log_date must be a YYYY-MM-DD date");
    }

    #[test]
    fn create_log_params_to_input_rejects_overlong_idempotency_key() {
        let mut params = valid_params();
        params.idempotency_key = Some("x".repeat(IdempotencyKey::MAX_LEN + 1));

        let result = create_log_params_to_input(params)
            .err()
            .expect("overlong idempotency key should be rejected");

        assert_eq!(
            error_text(&result),
            format!(
                "idempotency_key must be at most {} characters",
                IdempotencyKey::MAX_LEN
            )
        );
    }

    #[test]
    fn create_log_params_to_input_rejects_bad_device_timezone() {
        let mut params = valid_params();
        params.device_timezone = Some("Bad Timezone!".to_string());

        let result = create_log_params_to_input(params)
            .err()
            .expect("invalid device_timezone should be rejected");

        assert_eq!(error_text(&result), "invalid device_timezone");
    }

    #[test]
    fn create_log_params_deserializes_product_item() {
        let id = "22222222-2222-2222-2222-222222222222";
        let json = format!(
            r#"{{"log_date":"2026-01-02","meal_slot":"lunch","item":{{"type":"product","id":"{id}"}},"quantity":{{"amount":100,"unit":"g"}}}}"#
        );

        let params: CreateLogParams =
            serde_json::from_str(&json).expect("product params should deserialize");

        assert!(
            matches!(params.item, LogItemParam::Product { id } if id == Uuid::parse_str("22222222-2222-2222-2222-222222222222").unwrap())
        );
        assert!(matches!(params.meal_slot, Some(MealSlotParam::Lunch)));
        assert_eq!(params.quantity.amount, Decimal::new(100, 0));
        assert_eq!(params.quantity.unit, "g");
    }

    #[test]
    fn create_log_params_deserializes_meal_item() {
        let id = "33333333-3333-3333-3333-333333333333";
        let json = format!(
            r#"{{"log_date":"2026-01-02","item":{{"type":"meal","id":"{id}"}},"quantity":{{"amount":2,"unit":"serving"}}}}"#
        );

        let params: CreateLogParams =
            serde_json::from_str(&json).expect("meal params should deserialize");

        assert!(
            matches!(params.item, LogItemParam::Meal { id } if id == Uuid::parse_str("33333333-3333-3333-3333-333333333333").unwrap())
        );

        let (input, key) = create_log_params_to_input(params).expect("meal params should convert");
        assert!(
            matches!(input.item, FoodLogItemRef::Meal(meal_id) if meal_id == MealId(Uuid::parse_str("33333333-3333-3333-3333-333333333333").unwrap()))
        );
        assert_eq!(input.meal_slot, None);
        assert_eq!(key, None);
    }
}
