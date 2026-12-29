use std::borrow::Cow;

use crate::shared::amount::Amount;
use crate::shared::patch::deserialize_present;
use axum::extract::FromRef;
use chrono::{DateTime, NaiveDate, Utc};
use rmcp::{
    Json, RoleServer, handler::server::wrapper::Parameters, model::CallToolResult,
    service::RequestContext, tool, tool_router,
};
use schemars::{JsonSchema, Schema, SchemaGenerator};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::catalog::domain::calculation::{Quantity, SentQuantity};
use crate::catalog::domain::{NutrientCode, ProductId, UnitCode};
use crate::journal::food_log::api::dto::{
    BatchLogResponse, LatestSlotsResponse, LogListResponse, LogResponse, LogSummaryResponse,
    RecentItemsResponse, food_log_day_summaries_to_response, food_log_to_response,
    food_logs_to_list_response, latest_slot_to_response, normalize_device_timezone,
    recent_item_to_response,
};
use crate::journal::food_log::app::{LogAdHocFoodInput, LogFoodInput, UpdateFoodInput};
use crate::journal::food_log::domain::{
    FoodLogId, FoodLogItemRef, FoodLogNutrientSnapshot, IdempotencyKey, MAX_LOG_BATCH_SIZE,
    MealSlot, validate_log_batch_len,
};
use crate::journal::meal::domain::MealId;
use crate::journal::module::FoodLogModule;
use crate::mcp::McpServer;
use crate::mcp::auth::{read_user, write_user};
use crate::mcp::tool::{
    catalog_error_to_tool_error, journal_error_to_tool_error, parse_strict_date, tool_error,
};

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
    pub amount: Amount,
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
    pub amount: Amount,
    /// Nutrient unit code, for example `kcal` or `g`.
    pub unit: String,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct CreateLogsBatchParams {
    /// Logs to create. The batch must contain between 1 and 50 entries.
    #[schemars(length(min = 1, max = MAX_LOG_BATCH_SIZE))]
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
    #[serde(
        default,
        rename = "idempotency_key",
        deserialize_with = "deserialize_present"
    )]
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
    /// The `updated_at` returned when the log was read. If the log has changed since, nothing is written and the call fails. Omit to skip the check.
    pub expected_updated_at: Option<DateTime<Utc>>,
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
        let slots = module
            .food_log_history_services
            .latest_slots_before(user.profile_id, before, params.lookback_days)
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
    let quantity = params.quantity.map(|quantity| SentQuantity {
        amount: quantity.amount,
        unit: UnitCode(quantity.unit),
    });

    Ok(UpdateFoodInput {
        log_date,
        meal_slot,
        device_timezone,
        item,
        quantity,
        notes,
        expected_updated_at: params.expected_updated_at,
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
    validate_log_batch_len(len).map_err(journal_error_to_tool_error)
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
    use serde_json::json;

    use super::*;

    fn error_text(result: &CallToolResult) -> String {
        assert_eq!(result.is_error, Some(true));
        result.content[0]
            .as_text()
            .map(|text| text.text.clone())
            .expect("tool error should contain a text content block")
    }

    fn update_input(json: serde_json::Value) -> UpdateFoodInput {
        let params: UpdateLogParams =
            serde_json::from_value(json).expect("update params should deserialize");
        update_log_params_to_input(params).expect("update params should convert")
    }

    #[test]
    fn update_log_distinguishes_omitted_null_and_set_fields() {
        let log_id = Uuid::nil();

        let omitted = update_input(json!({"log_id": log_id}));
        assert_eq!(omitted.meal_slot, None);
        assert_eq!(omitted.device_timezone, None);
        assert_eq!(omitted.notes, None);

        let cleared = update_input(json!({
            "log_id": log_id,
            "meal_slot": null,
            "device_timezone": null,
            "notes": null
        }));
        assert_eq!(cleared.meal_slot, Some(None));
        assert_eq!(cleared.device_timezone, Some(None));
        assert_eq!(cleared.notes, Some(None));

        let set = update_input(json!({
            "log_id": log_id,
            "meal_slot": "late_night_snack",
            "device_timezone": "Asia/Kolkata",
            "notes": "updated"
        }));
        assert_eq!(set.meal_slot, Some(Some(MealSlot::LateNightSnack)));
        assert_eq!(set.device_timezone, Some(Some("Asia/Kolkata".to_string())));
        assert_eq!(set.notes, Some(Some("updated".to_string())));
    }

    #[test]
    fn update_log_schema_keeps_clearable_fields_optional_and_nullable() {
        let schema = schemars::schema_for!(UpdateLogParams).to_value();

        assert_eq!(schema["required"], json!(["log_id"]));
        for field in ["device_timezone", "notes"] {
            assert_eq!(
                schema["properties"][field]["type"],
                json!(["string", "null"])
            );
        }
        assert!(
            schema["properties"]["meal_slot"]
                .to_string()
                .contains("null"),
            "meal_slot must accept null: {}",
            schema["properties"]["meal_slot"]
        );
    }

    #[test]
    fn batch_size_is_bounded() {
        assert_eq!(
            error_text(&validate_batch_len(0).expect_err("empty batch should fail")),
            "batch must contain at least one log"
        );
        assert_eq!(
            error_text(&validate_batch_len(51).expect_err("oversized batch should fail")),
            "batch cannot contain more than 50 logs"
        );
        assert!(validate_batch_len(1).is_ok());
        assert!(validate_batch_len(50).is_ok());
    }

    #[test]
    fn batch_items_reject_idempotency_keys_without_advertising_them() {
        for key in [json!("key-1"), json!(null)] {
            let item: BatchLogItemParam = serde_json::from_value(json!({
                "log_date": "2026-01-02",
                "item": {"type": "product", "id": Uuid::nil()},
                "quantity": {"amount": 100, "unit": "g"},
                "idempotency_key": key
            }))
            .expect("batch item should deserialize");

            let error = batch_item_params_to_input(item)
                .err()
                .expect("key should be rejected");

            assert_eq!(
                error_text(&error),
                "idempotency_key is not supported for batch log creation"
            );
        }
        let schema = schemars::schema_for!(CreateLogsBatchParams).to_value();
        assert!(!schema.to_string().contains("idempotency_key"));
        assert_eq!(schema["properties"]["items"]["minItems"], 1);
        assert_eq!(schema["properties"]["items"]["maxItems"], 50);
    }

    #[test]
    fn create_log_schema_bounds_the_idempotency_key() {
        let schema = schemars::schema_for!(CreateLogParams).to_value();

        assert_eq!(
            schema["properties"]["idempotency_key"]["maxLength"],
            IdempotencyKey::MAX_LEN
        );
    }
}
