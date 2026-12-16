use crate::shared::amount::Amount;
use chrono::{DateTime, NaiveDate, Utc};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::catalog::api::shared::{
    NutrientSummaryDto, is_summary_nutrient_code, nutrient_summary_from_entries,
};
use crate::catalog::domain::compare_nutrient_codes;
use crate::journal::error::JournalError;
use crate::journal::food_log::app::{FoodLogDaySummary, LatestSlotLogs};
use crate::journal::food_log::domain::{
    FoodLog, FoodLogItemSnapshot, FoodLogNutrientSnapshot, MealSlot, QuantityUsage,
    RecentFoodLogItem,
};

#[derive(Serialize, JsonSchema)]
pub struct LogResponse {
    pub id: Uuid,
    pub log_date: NaiveDate,
    pub meal_slot: Option<MealSlotDto>,
    pub device_timezone: Option<String>,
    pub item: ItemDto,
    pub quantity: QuantityDto,
    pub nutrients: Vec<NutrientSnapshotDto>,
    pub notes: Option<String>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

#[derive(Serialize, JsonSchema)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ItemDto {
    Product {
        id: Uuid,
        name: String,
        brand: Option<String>,
    },
    Meal {
        id: Uuid,
        name: String,
    },
    AdHoc {
        name: String,
        brand: Option<String>,
    },
}

#[derive(Deserialize, Serialize, JsonSchema)]
pub struct QuantityDto {
    pub amount: Amount,
    pub unit: String,
}

#[derive(Serialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum MealSlotDto {
    Breakfast,
    Lunch,
    Dinner,
    Snack,
    LateNightSnack,
}

impl From<MealSlot> for MealSlotDto {
    fn from(slot: MealSlot) -> Self {
        match slot {
            MealSlot::Breakfast => MealSlotDto::Breakfast,
            MealSlot::Lunch => MealSlotDto::Lunch,
            MealSlot::Dinner => MealSlotDto::Dinner,
            MealSlot::Snack => MealSlotDto::Snack,
            MealSlot::LateNightSnack => MealSlotDto::LateNightSnack,
        }
    }
}

#[derive(Serialize, JsonSchema)]
pub struct NutrientSnapshotDto {
    pub code: String,
    pub amount: Amount,
    pub unit: String,
}

#[derive(Serialize, JsonSchema)]
pub struct LogListResponse {
    pub log_date: NaiveDate,
    pub items: Vec<LogResponse>,
}

#[derive(Serialize, JsonSchema)]
pub struct LatestSlotResponse {
    pub source_date: NaiveDate,
    pub meal_slot: MealSlotDto,
    pub items: Vec<LogResponse>,
}

#[derive(Serialize, JsonSchema)]
pub struct LatestSlotsResponse {
    pub slots: Vec<LatestSlotResponse>,
}

#[derive(Serialize, JsonSchema)]
pub struct RecentItemsResponse {
    pub items: Vec<RecentItemResponse>,
}

#[derive(Serialize, JsonSchema)]
pub struct LogSummaryResponse {
    pub days: Vec<LogDaySummaryResponse>,
}

#[derive(Serialize, JsonSchema)]
pub struct LogDaySummaryResponse {
    pub date: NaiveDate,
    pub energy_kcal: Amount,
    pub protein_g: Amount,
    pub carbs_g: Amount,
    pub fat_g: Amount,
}

#[derive(Serialize, JsonSchema)]
pub struct RecentItemResponse {
    pub item: ItemDto,
    pub last_used_date: NaiveDate,
    pub meal_slot: Option<MealSlotDto>,
    pub quantity: QuantityDto,
    pub nutrition_summary: NutrientSummaryDto,
    pub top_quantities: Vec<QuantityUsageDto>,
}

#[derive(Serialize, JsonSchema)]
pub struct QuantityUsageDto {
    pub quantity: QuantityDto,
    pub log_count: u32,
}

#[derive(Serialize, JsonSchema)]
pub struct BatchLogResponse {
    pub items: Vec<LogResponse>,
}

pub(crate) fn food_log_day_summaries_to_response(
    summaries: Vec<FoodLogDaySummary>,
) -> LogSummaryResponse {
    LogSummaryResponse {
        days: summaries
            .into_iter()
            .map(food_log_day_summary_to_dto)
            .collect(),
    }
}

pub(crate) fn food_logs_to_list_response(
    log_date: NaiveDate,
    logs: Vec<FoodLog>,
) -> LogListResponse {
    LogListResponse {
        log_date,
        items: logs.iter().map(food_log_to_response).collect(),
    }
}

pub(crate) fn food_log_to_response(log: &FoodLog) -> LogResponse {
    let mut nutrients: Vec<NutrientSnapshotDto> = log
        .nutrient_snapshots()
        .iter()
        .filter(|snapshot| is_summary_nutrient_code(&snapshot.nutrient_code.0))
        .map(nutrient_snapshot_to_dto)
        .collect();
    nutrients.sort_by(|left, right| compare_nutrient_codes(&left.code, &right.code));
    LogResponse {
        id: log.id().0,
        log_date: log.log_date(),
        meal_slot: log.meal_slot().map(Into::into),
        device_timezone: log.device_timezone().map(str::to_owned),
        item: item_to_dto(log.item()),
        quantity: quantity_to_dto(log.quantity_amount(), log.quantity_unit().0.clone()),
        nutrients,
        notes: log.notes().map(str::to_owned),
        created_at: log.created_at(),
        updated_at: log.updated_at(),
    }
}

pub(crate) fn latest_slot_to_response(slot: &LatestSlotLogs) -> LatestSlotResponse {
    LatestSlotResponse {
        source_date: slot.source_date,
        meal_slot: slot.meal_slot.into(),
        items: slot.logs.iter().map(food_log_to_response).collect(),
    }
}

pub(crate) fn recent_item_to_response(item: &RecentFoodLogItem) -> RecentItemResponse {
    RecentItemResponse {
        item: item_to_dto(&item.item),
        last_used_date: item.log_date,
        meal_slot: item.meal_slot.map(Into::into),
        quantity: quantity_to_dto(item.quantity_amount, item.quantity_unit.0.clone()),
        nutrition_summary: nutrient_summary_from_entries(
            item.nutrient_snapshots
                .iter()
                .map(|snapshot| (snapshot.nutrient_code.0.clone(), snapshot.amount)),
        ),
        top_quantities: item
            .top_quantities
            .iter()
            .map(quantity_usage_to_dto)
            .collect(),
    }
}

fn quantity_usage_to_dto(usage: &QuantityUsage) -> QuantityUsageDto {
    QuantityUsageDto {
        quantity: quantity_to_dto(usage.amount, usage.unit.0.clone()),
        log_count: usage.log_count,
    }
}

fn item_to_dto(item: &FoodLogItemSnapshot) -> ItemDto {
    match item {
        FoodLogItemSnapshot::Product { id, name, brand } => ItemDto::Product {
            id: id.0,
            name: name.clone(),
            brand: brand.clone(),
        },
        FoodLogItemSnapshot::Meal { id, name } => ItemDto::Meal {
            id: id.0,
            name: name.clone(),
        },
        FoodLogItemSnapshot::AdHoc { name, brand } => ItemDto::AdHoc {
            name: name.clone(),
            brand: brand.clone(),
        },
    }
}

fn quantity_to_dto(amount: Amount, unit: String) -> QuantityDto {
    QuantityDto { amount, unit }
}

fn nutrient_snapshot_to_dto(snapshot: &FoodLogNutrientSnapshot) -> NutrientSnapshotDto {
    NutrientSnapshotDto {
        code: snapshot.nutrient_code.0.clone(),
        amount: snapshot.amount,
        unit: snapshot.unit.0.clone(),
    }
}

fn food_log_day_summary_to_dto(summary: FoodLogDaySummary) -> LogDaySummaryResponse {
    LogDaySummaryResponse {
        date: summary.log_date,
        energy_kcal: summary.energy_kcal,
        protein_g: summary.protein_g,
        carbs_g: summary.carbs_g,
        fat_g: summary.fat_g,
    }
}

pub(crate) fn normalize_device_timezone(
    tz: Option<String>,
) -> Result<Option<String>, JournalError> {
    match tz {
        Some(value) => {
            let trimmed = value.trim();
            if trimmed.is_empty() {
                return Ok(None);
            }
            if trimmed.len() > 64
                || !trimmed
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '/' | '_' | '-' | '.' | '+'))
            {
                return Err(JournalError::Validation("invalid device_timezone".into()));
            }
            Ok(Some(trimmed.to_string()))
        }
        None => Ok(None),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn device_timezone_is_trimmed_cleared_or_rejected() {
        assert_eq!(
            normalize_device_timezone(Some(" Asia/Kolkata ".into())).ok(),
            Some(Some("Asia/Kolkata".to_string()))
        );
        assert_eq!(
            normalize_device_timezone(Some("  ".into())).ok(),
            Some(None)
        );
        for invalid in ["Bad Timezone!".to_string(), "A".repeat(65)] {
            assert!(matches!(
                normalize_device_timezone(Some(invalid)),
                Err(JournalError::Validation(message)) if message == "invalid device_timezone"
            ));
        }
    }
}
