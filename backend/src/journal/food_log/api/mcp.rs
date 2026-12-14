use std::borrow::Cow;

use axum::extract::FromRef;
use chrono::NaiveDate;
use rmcp::{
    Json, RoleServer, handler::server::wrapper::Parameters, model::CallToolResult,
    service::RequestContext, tool, tool_router,
};
use rust_decimal::Decimal;
use schemars::{JsonSchema, Schema, SchemaGenerator};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::catalog::domain::calculation::Quantity;
use crate::catalog::domain::{NutrientCode, ProductId, UnitCode};
use crate::journal::food_log::api::dto::{
    BatchLogResponse, LatestSlotsResponse, LogListResponse, LogResponse, LogSummaryResponse,
    RecentItemsResponse, food_log_day_summaries_to_response, food_log_to_response,
    food_logs_to_list_response, latest_slot_to_response, normalize_device_timezone,
    recent_item_to_response,
};
use crate::journal::food_log::app::{LogAdHocFoodInput, LogFoodInput, UpdateFoodInput};
use crate::journal::food_log::domain::{
    FoodLogId, FoodLogItemRef, FoodLogNutrientSnapshot, IdempotencyKey, MealSlot,
};
use crate::journal::meal::domain::MealId;
use crate::journal::module::FoodLogModule;
use crate::mcp::McpServer;
use crate::mcp::auth::{read_user, write_user};
use crate::mcp::tool::{
    catalog_error_to_tool_error, journal_error_to_tool_error, parse_strict_date, tool_error,
};

const DEFAULT_LATEST_SLOTS_LOOKBACK_DAYS: i64 = 30;
const MAX_BATCH_LOGS: usize = 50;

#[derive(Debug, Deserialize, JsonSchema)]
pub struct GetDailySummaryParams {
    /// First day in the summary range, formatted as strict `YYYY-MM-DD`.
    pub from_date: String,
    /// Last day in the summary range, formatted as strict `YYYY-MM-DD`.
    pub to_date: String,
}

#[derive(Debug, Clone, Copy, Deserialize, JsonSchema, PartialEq, Eq)]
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

#[derive(Debug, Deserialize, JsonSchema)]
pub struct GetLogParams {
    /// Food log UUID to read.
    pub log_id: Uuid,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct CreateAdHocLogParams {
    /// Day to log the food on, formatted as strict `YYYY-MM-DD`.
    pub log_date: String,
    /// Optional meal slot for the log.
    pub meal_slot: Option<MealSlotParam>,
    /// Optional IANA-style device timezone label, for example `Asia/Kolkata`.
    pub device_timezone: Option<String>,
    /// Name of the ad-hoc food.
    pub name: String,
    /// Optional brand of the ad-hoc food.
    pub brand: Option<String>,
    /// Logged quantity and its unit.
    pub quantity: LogQuantityParam,
    /// Nutrient snapshot for the logged quantity. The domain requires `ENERGY_KCAL`, `PROTEIN_G`, `CARBS_G`, and `FAT_G`, each in its configured unit.
    pub nutrients: Vec<NutrientSnapshotParam>,
    /// Optional free-form notes.
    pub notes: Option<String>,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct NutrientSnapshotParam {
    /// Nutrient code, for example `ENERGY_KCAL`.
    pub code: String,
    /// Nutrient amount for the logged quantity.
    pub amount: Decimal,
    /// Nutrient unit code, for example `kcal` or `g`.
    pub unit: String,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct CreateLogsBatchParams {
    /// Logs to create. The batch must contain between 1 and 50 entries.
    #[schemars(length(min = 1, max = 50))]
    pub items: Vec<BatchLogItemParam>,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct BatchLogItemParam {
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
    /// Batch creation does not support idempotency keys; any value here is rejected.
    #[serde(default, rename = "idempotency_key")]
    #[schemars(skip)]
    pub idempotency_key: Option<serde_json::Value>,
}

/// Patch semantics for an optional field.
///
/// An omitted field is [`Patch::Unchanged`], JSON `null` is [`Patch::Clear`],
/// and any other value is [`Patch::Set`]. Plain `Option<Option<T>>` cannot tell
/// an omitted field from an explicit `null`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Patch<T> {
    #[default]
    Unchanged,
    Clear,
    Set(T),
}

impl<'de, T: Deserialize<'de>> Deserialize<'de> for Patch<T> {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        Option::<T>::deserialize(deserializer).map(|value| match value {
            Some(value) => Patch::Set(value),
            None => Patch::Clear,
        })
    }
}

impl<T: JsonSchema> JsonSchema for Patch<T> {
    fn schema_name() -> Cow<'static, str> {
        <Option<T>>::schema_name()
    }

    fn schema_id() -> Cow<'static, str> {
        <Option<T>>::schema_id()
    }

    fn inline_schema() -> bool {
        <Option<T>>::inline_schema()
    }

    fn json_schema(generator: &mut SchemaGenerator) -> Schema {
        <Option<T>>::json_schema(generator)
    }
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct UpdateLogParams {
    /// Food log UUID to update.
    pub log_id: Uuid,
    /// New day for the log, formatted as strict `YYYY-MM-DD`. Omit or send `null` to keep the current date; it cannot be cleared.
    pub log_date: Option<String>,
    /// Meal slot. Omit to keep the current slot; send `null` to clear it.
    #[serde(default)]
    pub meal_slot: Patch<MealSlotParam>,
    /// Device timezone label, for example `Asia/Kolkata`. Omit to keep the current value; send `null` to clear it.
    #[serde(default)]
    pub device_timezone: Patch<String>,
    /// Catalog item to log. Omit or send `null` to keep the current item; it cannot be cleared, and ad-hoc logs cannot change their item.
    pub item: Option<LogItemParam>,
    /// Logged quantity and its unit. Omit or send `null` to keep the current quantity; it cannot be cleared.
    pub quantity: Option<LogQuantityParam>,
    /// Free-form notes. Omit to keep the current notes; send `null` to clear them.
    #[serde(default)]
    pub notes: Patch<String>,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct ListRecentItemsParams {
    /// First day in the range, formatted as strict `YYYY-MM-DD`.
    pub from_date: String,
    /// Last day in the range, formatted as strict `YYYY-MM-DD`.
    pub to_date: String,
    /// Optional meal slot filter.
    pub meal_slot: Option<MealSlotParam>,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct GetLatestSlotsParams {
    /// Day to look back from, formatted as strict `YYYY-MM-DD`. Logs on this day are not included.
    pub before: String,
    /// Number of days before `before` to search. Must be between 1 and 90; defaults to 30.
    pub lookback_days: Option<i64>,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct GetLastUsedItemsParams {
    /// First day in the range, formatted as strict `YYYY-MM-DD`.
    pub from_date: String,
    /// Last day in the range, formatted as strict `YYYY-MM-DD`.
    pub to_date: String,
    /// Optional meal slot filter.
    pub meal_slot: Option<MealSlotParam>,
    /// Catalog items to look up. An empty list returns an empty result.
    pub items: Vec<LogItemParam>,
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

    #[tool(
        description = "Read one of the caller's food logs by UUID, including the snapshotted nutrients and item details.",
        annotations(read_only_hint = true)
    )]
    async fn get_log(
        &self,
        Parameters(params): Parameters<GetLogParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<LogResponse>, CallToolResult> {
        let user = read_user(&context)?;
        let module = FoodLogModule::from_ref(&self.state);
        let log = module
            .food_log_services
            .get_food_log(FoodLogId(params.log_id), user.profile_id)
            .await
            .map_err(journal_error_to_tool_error)?;

        Ok(Json(food_log_to_response(&log)))
    }

    #[tool(
        description = "Create one ad-hoc food log for a food that is not in the catalog. nutrients is a snapshot for the logged quantity and must include ENERGY_KCAL, PROTEIN_G, CARBS_G, and FAT_G, each in its configured unit.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    async fn create_ad_hoc_log(
        &self,
        Parameters(params): Parameters<CreateAdHocLogParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<LogResponse>, CallToolResult> {
        let user = write_user(&context)?;
        let module = FoodLogModule::from_ref(&self.state);
        let input = ad_hoc_log_params_to_input(params)?;
        let log = module
            .food_log_services
            .log_ad_hoc_food(user.profile_id, input)
            .await
            .map_err(journal_error_to_tool_error)?;

        Ok(Json(food_log_to_response(&log)))
    }

    #[tool(
        description = "Create between 1 and 50 food logs in one request. Each item logs a catalog product or meal; batch creation does not accept idempotency keys.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    async fn create_logs_batch(
        &self,
        Parameters(params): Parameters<CreateLogsBatchParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<BatchLogResponse>, CallToolResult> {
        let user = write_user(&context)?;
        let module = FoodLogModule::from_ref(&self.state);
        validate_batch_len(params.items.len())?;
        let inputs = params
            .items
            .into_iter()
            .map(batch_item_params_to_input)
            .collect::<Result<Vec<_>, _>>()?;
        let created = module
            .food_log_services
            .log_items(user.profile_id, inputs)
            .await
            .map_err(journal_error_to_tool_error)?;

        Ok(Json(BatchLogResponse {
            items: created.iter().map(food_log_to_response).collect(),
        }))
    }

    #[tool(
        description = "Update one of the caller's food logs. Omitted fields stay unchanged; meal_slot, device_timezone, and notes can be set to null to clear them. log_date, item, and quantity can only be set, not cleared.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    async fn update_log(
        &self,
        Parameters(params): Parameters<UpdateLogParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<LogResponse>, CallToolResult> {
        let user = write_user(&context)?;
        let module = FoodLogModule::from_ref(&self.state);
        let log_id = FoodLogId(params.log_id);
        let input = update_log_params_to_input(params)?;
        let log = module
            .food_log_services
            .update_food_log(log_id, user.profile_id, input)
            .await
            .map_err(journal_error_to_tool_error)?;

        Ok(Json(food_log_to_response(&log)))
    }

    #[tool(
        description = "List recently logged catalog products and meals for quick reuse, ranked by recency-weighted usage inside the inclusive date range. Ad-hoc logs are excluded.",
        annotations(read_only_hint = true)
    )]
    async fn list_recent_items(
        &self,
        Parameters(params): Parameters<ListRecentItemsParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<RecentItemsResponse>, CallToolResult> {
        let user = read_user(&context)?;
        let module = FoodLogModule::from_ref(&self.state);
        let (from_date, to_date, meal_slot) =
            recent_item_scope(&params.from_date, &params.to_date, params.meal_slot)?;
        let items = module
            .food_log_history_services
            .list_recent_items(user.profile_id, from_date, to_date, meal_slot)
            .await
            .map_err(journal_error_to_tool_error)?;

        Ok(Json(RecentItemsResponse {
            items: items.iter().map(recent_item_to_response).collect(),
        }))
    }

    #[tool(
        description = "For every meal slot at once, find the most recent prior day with food logs and return those logs. Logs on `before` are excluded, and slots with no logs inside the lookback window are absent from the result.",
        annotations(read_only_hint = true)
    )]
    async fn get_latest_slots(
        &self,
        Parameters(params): Parameters<GetLatestSlotsParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<LatestSlotsResponse>, CallToolResult> {
        let user = read_user(&context)?;
        let module = FoodLogModule::from_ref(&self.state);
        let before = parse_strict_date("before", &params.before)?;
        let lookback_days = params
            .lookback_days
            .unwrap_or(DEFAULT_LATEST_SLOTS_LOOKBACK_DAYS);
        let slots = module
            .food_log_history_services
            .latest_slots_before(user.profile_id, before, lookback_days)
            .await
            .map_err(journal_error_to_tool_error)?;

        Ok(Json(LatestSlotsResponse {
            slots: slots.iter().map(latest_slot_to_response).collect(),
        }))
    }

    #[tool(
        description = "Return prefill data for specific catalog products or meals: the latest log per item inside the inclusive date range, plus the most-used quantities. An empty items list returns an empty result.",
        annotations(read_only_hint = true)
    )]
    async fn get_last_used_items(
        &self,
        Parameters(params): Parameters<GetLastUsedItemsParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<RecentItemsResponse>, CallToolResult> {
        let user = read_user(&context)?;
        let module = FoodLogModule::from_ref(&self.state);
        let (from_date, to_date, meal_slot) =
            recent_item_scope(&params.from_date, &params.to_date, params.meal_slot)?;
        let item_refs = params
            .items
            .into_iter()
            .map(log_item_param_to_ref)
            .collect::<Vec<_>>();
        let items = module
            .food_log_history_services
            .find_last_used_items(user.profile_id, from_date, to_date, meal_slot, &item_refs)
            .await
            .map_err(journal_error_to_tool_error)?;

        Ok(Json(RecentItemsResponse {
            items: items.iter().map(recent_item_to_response).collect(),
        }))
    }
}

fn create_log_params_to_input(
    params: CreateLogParams,
) -> Result<(LogFoodInput, Option<IdempotencyKey>), CallToolResult> {
    let input = log_food_input_from_parts(
        &params.log_date,
        params.meal_slot,
        params.device_timezone,
        params.item,
        params.quantity,
        params.notes,
    )?;
    let idempotency_key = params
        .idempotency_key
        .map(IdempotencyKey::new)
        .transpose()
        .map_err(journal_error_to_tool_error)?;

    Ok((input, idempotency_key))
}

fn batch_item_params_to_input(params: BatchLogItemParam) -> Result<LogFoodInput, CallToolResult> {
    if params.idempotency_key.is_some() {
        return Err(tool_error(
            "idempotency_key is not supported for batch log creation",
        ));
    }
    log_food_input_from_parts(
        &params.log_date,
        params.meal_slot,
        params.device_timezone,
        params.item,
        params.quantity,
        params.notes,
    )
}

fn log_food_input_from_parts(
    log_date: &str,
    meal_slot: Option<MealSlotParam>,
    device_timezone: Option<String>,
    item: LogItemParam,
    quantity: LogQuantityParam,
    notes: Option<String>,
) -> Result<LogFoodInput, CallToolResult> {
    Ok(LogFoodInput {
        log_date: parse_strict_date("log_date", log_date)?,
        meal_slot: meal_slot.map(Into::into),
        device_timezone: normalize_device_timezone(device_timezone)
            .map_err(journal_error_to_tool_error)?,
        item: log_item_param_to_ref(item),
        quantity: log_quantity_param_to_quantity(quantity)?,
        notes,
    })
}

fn ad_hoc_log_params_to_input(
    params: CreateAdHocLogParams,
) -> Result<LogAdHocFoodInput, CallToolResult> {
    Ok(LogAdHocFoodInput {
        log_date: parse_strict_date("log_date", &params.log_date)?,
        meal_slot: params.meal_slot.map(Into::into),
        device_timezone: normalize_device_timezone(params.device_timezone)
            .map_err(journal_error_to_tool_error)?,
        name: params.name,
        brand: params.brand,
        quantity: log_quantity_param_to_quantity(params.quantity)?,
        nutrients: params
            .nutrients
            .into_iter()
            .map(|nutrient| FoodLogNutrientSnapshot {
                nutrient_code: NutrientCode(nutrient.code),
                amount: nutrient.amount,
                unit: UnitCode(nutrient.unit),
            })
            .collect(),
        notes: params.notes,
    })
}

fn update_log_params_to_input(params: UpdateLogParams) -> Result<UpdateFoodInput, CallToolResult> {
    let log_date = params
        .log_date
        .as_deref()
        .map(|value| parse_strict_date("log_date", value))
        .transpose()?;
    let meal_slot = match params.meal_slot {
        Patch::Unchanged => None,
        Patch::Clear => Some(None),
        Patch::Set(slot) => Some(Some(slot.into())),
    };
    let device_timezone = match params.device_timezone {
        Patch::Unchanged => None,
        Patch::Clear => Some(None),
        Patch::Set(value) => {
            Some(normalize_device_timezone(Some(value)).map_err(journal_error_to_tool_error)?)
        }
    };
    let notes = match params.notes {
        Patch::Unchanged => None,
        Patch::Clear => Some(None),
        Patch::Set(value) => Some(Some(value)),
    };
    let item = params.item.map(log_item_param_to_ref);
    let quantity = params
        .quantity
        .map(log_quantity_param_to_quantity)
        .transpose()?;

    Ok(UpdateFoodInput {
        log_date,
        meal_slot,
        device_timezone,
        item,
        quantity,
        notes,
    })
}

fn log_item_param_to_ref(item: LogItemParam) -> FoodLogItemRef {
    match item {
        LogItemParam::Product { id } => FoodLogItemRef::Product(ProductId(id)),
        LogItemParam::Meal { id } => FoodLogItemRef::Meal(MealId(id)),
    }
}

fn log_quantity_param_to_quantity(quantity: LogQuantityParam) -> Result<Quantity, CallToolResult> {
    Quantity::new(quantity.amount, UnitCode(quantity.unit)).map_err(catalog_error_to_tool_error)
}

fn validate_batch_len(len: usize) -> Result<(), CallToolResult> {
    if len == 0 {
        return Err(tool_error("batch must contain at least one log"));
    }
    if len > MAX_BATCH_LOGS {
        return Err(tool_error(format!(
            "batch cannot contain more than {MAX_BATCH_LOGS} logs"
        )));
    }

    Ok(())
}

fn recent_item_scope(
    from_date: &str,
    to_date: &str,
    meal_slot: Option<MealSlotParam>,
) -> Result<(NaiveDate, NaiveDate, Option<MealSlot>), CallToolResult> {
    Ok((
        parse_strict_date("from_date", from_date)?,
        parse_strict_date("to_date", to_date)?,
        meal_slot.map(Into::into),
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

    fn update_params(json: &str) -> UpdateLogParams {
        serde_json::from_str(json).expect("update params should deserialize")
    }

    fn log_id_json() -> &'static str {
        "44444444-4444-4444-4444-444444444444"
    }

    #[test]
    fn update_log_params_distinguishes_omitted_null_and_set_patch_fields() {
        let omitted = update_params(&format!(r#"{{"log_id":"{}"}}"#, log_id_json()));
        assert_eq!(omitted.meal_slot, Patch::Unchanged);
        assert_eq!(omitted.device_timezone, Patch::Unchanged);
        assert_eq!(omitted.notes, Patch::Unchanged);
        assert!(omitted.log_date.is_none());
        assert!(omitted.item.is_none());
        assert!(omitted.quantity.is_none());

        let cleared = update_params(&format!(
            r#"{{"log_id":"{}","meal_slot":null,"device_timezone":null,"notes":null}}"#,
            log_id_json()
        ));
        assert_eq!(cleared.meal_slot, Patch::Clear);
        assert_eq!(cleared.device_timezone, Patch::Clear);
        assert_eq!(cleared.notes, Patch::Clear);

        let set = update_params(&format!(
            r#"{{"log_id":"{}","meal_slot":"late_night_snack","device_timezone":"Asia/Kolkata","notes":"updated"}}"#,
            log_id_json()
        ));
        assert_eq!(set.meal_slot, Patch::Set(MealSlotParam::LateNightSnack));
        assert_eq!(set.device_timezone, Patch::Set("Asia/Kolkata".to_string()));
        assert_eq!(set.notes, Patch::Set("updated".to_string()));
    }

    #[test]
    fn update_log_params_to_input_maps_patch_semantics() {
        let params = update_params(&format!(
            r#"{{"log_id":"{}","meal_slot":null,"device_timezone":"","notes":"updated"}}"#,
            log_id_json()
        ));

        let input = update_log_params_to_input(params).expect("patch params should convert");

        assert_eq!(input.log_date, None);
        assert_eq!(input.meal_slot, Some(None));
        // An empty timezone normalizes to "no timezone", exactly like REST.
        assert_eq!(input.device_timezone, Some(None));
        assert_eq!(input.notes, Some(Some("updated".to_string())));
        assert!(input.item.is_none());
        assert!(input.quantity.is_none());
    }

    #[test]
    fn update_log_params_to_input_sets_all_plain_fields() {
        let params = update_params(&format!(
            r#"{{"log_id":"{}","log_date":"2026-02-03","meal_slot":"breakfast","device_timezone":"Europe/Paris","notes":"note","item":{{"type":"meal","id":"55555555-5555-5555-5555-555555555555"}},"quantity":{{"amount":2,"unit":"serving"}}}}"#,
            log_id_json()
        ));

        let input = update_log_params_to_input(params).expect("patch params should convert");

        assert_eq!(input.log_date, NaiveDate::from_ymd_opt(2026, 2, 3));
        assert_eq!(input.meal_slot, Some(Some(MealSlot::Breakfast)));
        assert_eq!(
            input.device_timezone,
            Some(Some("Europe/Paris".to_string()))
        );
        assert_eq!(input.notes, Some(Some("note".to_string())));
        assert!(
            matches!(input.item, Some(FoodLogItemRef::Meal(meal_id)) if meal_id == MealId(Uuid::parse_str("55555555-5555-5555-5555-555555555555").unwrap()))
        );
        let quantity = input.quantity.expect("quantity should be set");
        assert_eq!(quantity.amount(), Decimal::new(2, 0));
        assert_eq!(quantity.unit(), &UnitCode("serving".to_string()));
    }

    #[test]
    fn update_log_params_to_input_rejects_bad_date() {
        let params = update_params(&format!(
            r#"{{"log_id":"{}","log_date":"2026-1-2"}}"#,
            log_id_json()
        ));

        let error = update_log_params_to_input(params)
            .err()
            .expect("malformed date should fail");

        assert_eq!(error_text(&error), "log_date must be a YYYY-MM-DD date");
    }

    #[test]
    fn update_log_params_to_input_rejects_bad_device_timezone() {
        let params = update_params(&format!(
            r#"{{"log_id":"{}","device_timezone":"Bad Timezone!"}}"#,
            log_id_json()
        ));

        let error = update_log_params_to_input(params)
            .err()
            .expect("invalid timezone should fail");

        assert_eq!(error_text(&error), "invalid device_timezone");
    }

    #[test]
    fn update_log_params_to_input_rejects_non_positive_quantity() {
        let params = update_params(&format!(
            r#"{{"log_id":"{}","quantity":{{"amount":0,"unit":"g"}}}}"#,
            log_id_json()
        ));

        let error = update_log_params_to_input(params)
            .err()
            .expect("zero quantity should fail");

        assert_eq!(error_text(&error), "quantity amount must be positive");
    }

    #[test]
    fn batch_validation_rejects_empty_and_over_limit_batches() {
        assert_eq!(
            error_text(&validate_batch_len(0).expect_err("empty batch should fail")),
            "batch must contain at least one log"
        );
        assert_eq!(
            error_text(&validate_batch_len(51).expect_err("oversized batch should fail")),
            "batch cannot contain more than 50 logs"
        );
        validate_batch_len(1).expect("one log should be allowed");
        validate_batch_len(50).expect("fifty logs should be allowed");
    }

    #[test]
    fn create_logs_batch_schema_bounds_items_to_one_through_fifty() {
        let schema = schemars::schema_for!(CreateLogsBatchParams).to_value();
        let items = &schema["properties"]["items"];

        assert_eq!(items["minItems"], serde_json::json!(1));
        assert_eq!(items["maxItems"], serde_json::json!(50));
        assert!(schema["required"].as_array().is_some_and(|required| {
            required.iter().any(|field| field.as_str() == Some("items"))
        }));
    }

    fn batch_item(json: &str) -> BatchLogItemParam {
        serde_json::from_str(json).expect("batch item should deserialize")
    }

    fn valid_batch_item_json(extra: &str) -> String {
        format!(
            r#"{{"log_date":"2026-01-02","item":{{"type":"product","id":"11111111-1111-1111-1111-111111111111"}},"quantity":{{"amount":100,"unit":"g"}}{extra}}}"#
        )
    }

    #[test]
    fn create_logs_batch_rejects_item_idempotency_key() {
        let item = batch_item(&valid_batch_item_json(r#","idempotency_key":"key-1""#));
        assert!(item.idempotency_key.is_some());

        let error = batch_item_params_to_input(item)
            .err()
            .expect("item idempotency key should be rejected");
        assert_eq!(
            error_text(&error),
            "idempotency_key is not supported for batch log creation"
        );

        assert!(
            batch_item_params_to_input(batch_item(&valid_batch_item_json(""))).is_ok(),
            "a batch item without an idempotency key should still convert"
        );
    }

    #[test]
    fn create_logs_batch_schema_omits_item_idempotency_key() {
        let schema = schemars::schema_for!(CreateLogsBatchParams).to_value();

        assert!(
            !schema.to_string().contains("idempotency_key"),
            "schema must not advertise item idempotency keys: {schema}"
        );
        let item_properties = &schema["$defs"]["BatchLogItemParam"]["properties"];
        assert!(item_properties.get("idempotency_key").is_none());
        assert!(
            !schema["$defs"]["BatchLogItemParam"]["required"]
                .as_array()
                .cloned()
                .unwrap_or_default()
                .iter()
                .any(|field| field.as_str() == Some("idempotency_key"))
        );
    }

    #[test]
    fn update_log_schema_makes_clearable_fields_nullable_and_optional() {
        let schema = schemars::schema_for!(UpdateLogParams).to_value();
        let properties = &schema["properties"];

        for field in ["meal_slot", "device_timezone", "notes"] {
            assert!(
                allows_null(&properties[field]),
                "{field} should allow null: {}",
                properties[field]
            );
        }
        // The nullable schema still has to show the underlying type.
        assert_eq!(
            properties["device_timezone"]["type"],
            serde_json::json!(["string", "null"])
        );
        assert_eq!(
            properties["notes"]["type"],
            serde_json::json!(["string", "null"])
        );
        assert!(
            schema["$defs"]["MealSlotParam"]["enum"]
                .as_array()
                .is_some_and(|values| values
                    .iter()
                    .any(|value| value.as_str() == Some("late_night_snack"))),
            "unexpected meal_slot schema: {}",
            properties["meal_slot"]
        );

        let required = schema["required"].as_array().cloned().unwrap_or_default();
        for field in ["meal_slot", "device_timezone", "notes", "log_date"] {
            assert!(
                !required.iter().any(|value| value.as_str() == Some(field)),
                "{field} must not be required: {required:?}"
            );
        }
        assert!(
            required
                .iter()
                .any(|value| value.as_str() == Some("log_id"))
        );
    }

    fn allows_null(schema: &serde_json::Value) -> bool {
        let Some(object) = schema.as_object() else {
            return false;
        };

        if object.get("type").is_some_and(|value| {
            value.as_str() == Some("null")
                || value
                    .as_array()
                    .is_some_and(|names| names.iter().any(|name| name.as_str() == Some("null")))
        }) {
            return true;
        }

        object
            .get("anyOf")
            .and_then(serde_json::Value::as_array)
            .is_some_and(|branches| branches.iter().any(allows_null))
    }

    #[test]
    fn recent_item_scope_converts_strict_dates_and_slot() {
        let (from_date, to_date, meal_slot) =
            recent_item_scope("2026-01-02", "2026-01-09", Some(MealSlotParam::Dinner))
                .expect("valid scope should convert");

        assert_eq!(from_date, NaiveDate::from_ymd_opt(2026, 1, 2).unwrap());
        assert_eq!(to_date, NaiveDate::from_ymd_opt(2026, 1, 9).unwrap());
        assert_eq!(meal_slot, Some(MealSlot::Dinner));

        let (_, _, meal_slot) =
            recent_item_scope("2026-01-02", "2026-01-09", None).expect("slot should be optional");
        assert_eq!(meal_slot, None);
    }

    #[test]
    fn recent_item_scope_rejects_malformed_dates() {
        let error = recent_item_scope("2026-1-2", "2026-01-09", None)
            .expect_err("malformed from_date should fail");
        assert_eq!(error_text(&error), "from_date must be a YYYY-MM-DD date");

        let error = recent_item_scope("2026-01-02", "2026-13-40", None)
            .expect_err("malformed to_date should fail");
        assert_eq!(error_text(&error), "to_date must be a YYYY-MM-DD date");
    }

    #[test]
    fn ad_hoc_log_params_to_input_snapshots_nutrients() {
        let params: CreateAdHocLogParams = serde_json::from_str(
            r#"{"log_date":"2026-03-04","meal_slot":"snack","device_timezone":" UTC ","name":"Mystery bar","brand":"Acme","quantity":{"amount":1,"unit":"serving"},"nutrients":[{"code":"ENERGY_KCAL","amount":200,"unit":"kcal"},{"code":"PROTEIN_G","amount":5,"unit":"g"}],"notes":"late"}"#,
        )
        .expect("ad-hoc params should deserialize");

        let input = ad_hoc_log_params_to_input(params).expect("ad-hoc params should convert");

        assert_eq!(input.log_date, NaiveDate::from_ymd_opt(2026, 3, 4).unwrap());
        assert_eq!(input.meal_slot, Some(MealSlot::Snack));
        assert_eq!(input.device_timezone.as_deref(), Some("UTC"));
        assert_eq!(input.name, "Mystery bar");
        assert_eq!(input.brand.as_deref(), Some("Acme"));
        assert_eq!(input.quantity.amount(), Decimal::ONE);
        assert_eq!(input.nutrients.len(), 2);
        assert_eq!(input.nutrients[0].nutrient_code.0, "ENERGY_KCAL");
        assert_eq!(input.nutrients[0].amount, Decimal::new(200, 0));
        assert_eq!(input.nutrients[0].unit.0, "kcal");
        assert_eq!(input.notes.as_deref(), Some("late"));
    }

    #[test]
    fn ad_hoc_log_params_to_input_rejects_bad_date_and_timezone() {
        let mut params: CreateAdHocLogParams = serde_json::from_str(
            r#"{"log_date":"2026-03-04","name":"Mystery bar","quantity":{"amount":1,"unit":"serving"},"nutrients":[]}"#,
        )
        .expect("ad-hoc params should deserialize");
        params.log_date = "2026-3-4".to_string();
        let error = ad_hoc_log_params_to_input(params)
            .err()
            .expect("malformed date should be rejected");
        assert_eq!(error_text(&error), "log_date must be a YYYY-MM-DD date");

        let mut params: CreateAdHocLogParams = serde_json::from_str(
            r#"{"log_date":"2026-03-04","name":"Mystery bar","quantity":{"amount":1,"unit":"serving"},"nutrients":[]}"#,
        )
        .expect("ad-hoc params should deserialize");
        params.device_timezone = Some("Bad Timezone!".to_string());
        let error = ad_hoc_log_params_to_input(params)
            .err()
            .expect("invalid timezone should be rejected");
        assert_eq!(error_text(&error), "invalid device_timezone");
    }
}
