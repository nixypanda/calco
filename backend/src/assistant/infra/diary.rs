//! Read-only view of the catalog and journal for the chat tools.

use std::sync::Arc;

use async_trait::async_trait;
use chrono::{Days, NaiveDate};
use uuid::Uuid;

use crate::assistant::app::chat::{
    DiaryEntry, DiaryError, DiaryReader, FoundItem, PortionLine, PortionNutrient, PortionPreview,
    SavedFood,
};
use crate::assistant::domain::{DraftNutrient, DraftServing, FoodDraftBuilder};
use crate::catalog::app::CatalogService;
use crate::catalog::domain::calculation::Quantity;
use crate::catalog::domain::nutrient_codes::{ENERGY_KCAL, SUMMARY_NUTRIENT_CODES};
use crate::catalog::domain::{Barcode, NutrientCode, Product, ProductId, ProductOrigin, UnitCode};
use crate::catalog::error::CatalogError;
use crate::journal::error::JournalError;
use crate::journal::food_log::app::{
    FoodLogHistoryService, FoodLogService, LogAdHocFoodInput, LogFoodInput,
};
use crate::journal::food_log::domain::{
    FoodLog, FoodLogItemRef, FoodLogItemSnapshot, FoodLogNutrientSnapshot, MealSlot,
};
use crate::journal::item_search::app::{ItemSearchItem, ItemSearchService};
use crate::journal::item_search::domain::ItemSearchScope;
use crate::journal::module::JournalModule;
use crate::shared::amount::Amount;

const MAX_SEARCH_RESULTS: usize = 10;
const MAX_RECENT_ITEMS: usize = 25;
const RECENT_DAYS: Days = Days::new(30);

pub struct JournalDiaryReader {
    catalog: Arc<CatalogService>,
    search: Arc<ItemSearchService>,
    logs: Arc<FoodLogService>,
    history: Arc<FoodLogHistoryService>,
}

impl JournalDiaryReader {
    pub fn new(journal: &JournalModule) -> Self {
        Self {
            catalog: journal.catalog.services.clone(),
            search: journal.item_search.item_search_services.clone(),
            logs: journal.food_log.food_log_services.clone(),
            history: journal.food_log.food_log_history_services.clone(),
        }
    }
}

#[async_trait]
impl DiaryReader for JournalDiaryReader {
    async fn search(&self, user_id: Uuid, query: &str) -> Result<Vec<FoundItem>, DiaryError> {
        let page = self
            .search
            .search(user_id, query, ItemSearchScope::All, 0, MAX_SEARCH_RESULTS)
            .await
            .map_err(journal_error)?;
        Ok(page
            .items
            .into_iter()
            .map(|entry| {
                let last_used = entry.last_used.map(|used| {
                    format!(
                        "{} {} on {}",
                        used.quantity_amount.to_shortest_string(),
                        used.quantity_unit.0,
                        used.log_date
                    )
                });
                match entry.item {
                    ItemSearchItem::Product(product) => FoundItem {
                        kind: "food",
                        id: product.id.0,
                        name: product.name.as_str().to_owned(),
                        brand: product.brand.map(|brand| brand.0),
                        kcal_per_100g: product
                            .nutrients
                            .iter()
                            .find(|value| value.nutrient_code.0 == ENERGY_KCAL)
                            .map(|value| value.amount_per_100g.value()),
                        last_used,
                    },
                    ItemSearchItem::Meal { meal, .. } => FoundItem {
                        kind: "meal",
                        id: meal.id.0,
                        name: meal.name.as_str().to_owned(),
                        brand: None,
                        kcal_per_100g: None,
                        last_used,
                    },
                }
            })
            .collect())
    }

    async fn food(&self, user_id: Uuid, food_id: Uuid) -> Result<SavedFood, DiaryError> {
        let product = self
            .catalog
            .get_product(user_id, ProductId(food_id))
            .await
            .map_err(catalog_error)?;
        let allowed_units = self
            .catalog
            .allowed_units(&product)
            .await
            .map_err(catalog_error)?;
        saved_food(
            user_id,
            product,
            allowed_units.into_iter().map(|unit| unit.0.0).collect(),
        )
        .ok_or_else(|| {
            DiaryError::Rejected(
                "this food is too long to read here; tell the user to edit it in Library".into(),
            )
        })
    }

    async fn food_by_barcode(
        &self,
        user_id: Uuid,
        barcode: &Barcode,
    ) -> Result<Option<SavedFood>, DiaryError> {
        let found = match self.catalog.find_by_barcode(user_id, &barcode.0).await {
            Ok(Some(found)) => found.product,
            // An outage there shouldn't stop the web search that comes next.
            Ok(None)
            | Err(CatalogError::ExternalUnavailable | CatalogError::ExternalInvalidResponse) => {
                return Ok(None);
            }
            Err(error) => return Err(catalog_error(error)),
        };
        self.food(user_id, found.id.0).await.map(Some)
    }

    async fn logs(&self, user_id: Uuid, date: NaiveDate) -> Result<Vec<DiaryEntry>, DiaryError> {
        let logs = self
            .logs
            .list_food_logs(user_id, date)
            .await
            .map_err(journal_error)?;
        Ok(logs
            .iter()
            .map(|log| {
                diary_entry(
                    log.item(),
                    log.log_date(),
                    log.meal_slot(),
                    log.quantity_amount(),
                    log.quantity_unit(),
                    log.nutrient_snapshots(),
                )
            })
            .collect())
    }

    async fn recent(
        &self,
        user_id: Uuid,
        today: NaiveDate,
        meal_slot: Option<MealSlot>,
    ) -> Result<Vec<DiaryEntry>, DiaryError> {
        let from = today
            .checked_sub_days(RECENT_DAYS)
            .ok_or(DiaryError::Internal)?;
        let items = self
            .history
            .list_recent_items(user_id, from, today, meal_slot)
            .await
            .map_err(journal_error)?;
        Ok(items
            .iter()
            .take(MAX_RECENT_ITEMS)
            .map(|item| {
                diary_entry(
                    &item.item,
                    item.log_date,
                    item.meal_slot,
                    item.quantity_amount,
                    &item.quantity_unit,
                    &item.nutrient_snapshots,
                )
            })
            .collect())
    }

    async fn preview(
        &self,
        user_id: Uuid,
        date: NaiveDate,
        item: FoodLogItemRef,
        quantity: Quantity,
    ) -> Result<PortionPreview, DiaryError> {
        self.logs
            .preview_item(
                user_id,
                LogFoodInput {
                    log_date: date,
                    meal_slot: None,
                    device_timezone: None,
                    item,
                    quantity,
                    notes: None,
                },
            )
            .await
            .map(portion)
            .map_err(journal_error)
    }

    async fn preview_one_off(
        &self,
        user_id: Uuid,
        date: NaiveDate,
        wanted: PortionPreview,
        quantity: Quantity,
    ) -> Result<PortionPreview, DiaryError> {
        self.logs
            .preview_ad_hoc_food(
                user_id,
                LogAdHocFoodInput {
                    log_date: date,
                    meal_slot: None,
                    device_timezone: None,
                    name: wanted.name,
                    brand: wanted.brand,
                    quantity,
                    nutrients: wanted
                        .nutrients
                        .into_iter()
                        .map(|value| FoodLogNutrientSnapshot {
                            nutrient_code: NutrientCode(value.code),
                            amount: value.amount,
                            unit: UnitCode(value.unit),
                        })
                        .collect(),
                    notes: None,
                },
            )
            .await
            .map(portion)
            .map_err(journal_error)
    }
}

fn is_summary(code: &NutrientCode) -> bool {
    SUMMARY_NUTRIENT_CODES.contains(&code.0.as_str())
}

fn saved_food(user_id: Uuid, product: Product, allowed_units: Vec<String>) -> Option<SavedFood> {
    let (yours, barcode) = match product.origin {
        ProductOrigin::Custom {
            user_id: owner,
            barcode,
        } => (owner == user_id, barcode),
        ProductOrigin::External { barcode, .. } => (false, barcode),
    };
    let nutrients = product
        .nutrients
        .into_iter()
        .map(|value| DraftNutrient::new(value.nutrient_code.0, value.amount_per_100g.value()))
        .collect::<Result<Vec<_>, _>>()
        .ok()?;
    let servings = product
        .servings
        .into_iter()
        .map(|serving| DraftServing::new(serving.unit.0, serving.grams_per_unit))
        .collect::<Result<Vec<_>, _>>()
        .ok()?;
    let has_default = product
        .default_unit
        .as_ref()
        .is_some_and(|unit| unit.0 == "g" || servings.iter().any(|value| value.unit() == unit.0));
    let default_portion = product
        .default_quantity
        .zip(product.default_unit)
        .filter(|_| has_default);
    let (quantity, unit) = default_portion.unzip();
    let draft = FoodDraftBuilder::new(product.name.as_str())
        .optional_brand(
            product
                .brand
                .map(|brand| brand.0)
                .filter(|brand| !brand.trim().is_empty()),
        )
        .barcode(barcode.map(|code| code.0))
        .categories(product.categories.into_iter().map(|category| category.0))
        .optional_default_quantity(quantity, unit.map(|unit| unit.0))
        .nutrients(nutrients)
        .servings(servings)
        .build()
        .ok()?;
    Some(SavedFood {
        id: product.id.0,
        draft,
        source_url: product.source_url.map(|url| url.as_str().to_owned()),
        allowed_units,
        yours,
        updated_at: product.updated_at,
    })
}

fn item_fields(item: &FoodLogItemSnapshot) -> (&'static str, Option<Uuid>, String, Option<String>) {
    match item {
        FoodLogItemSnapshot::Product { id, name, brand } => {
            ("food", Some(id.0), name.clone(), brand.clone())
        }
        FoodLogItemSnapshot::Meal { id, name } => ("meal", Some(id.0), name.clone(), None),
        FoodLogItemSnapshot::AdHoc { name, brand } => {
            ("one_off", None, name.clone(), brand.clone())
        }
    }
}

fn diary_entry(
    item: &FoodLogItemSnapshot,
    date: NaiveDate,
    meal_slot: Option<MealSlot>,
    quantity: Amount,
    unit: &UnitCode,
    nutrients: &[FoodLogNutrientSnapshot],
) -> DiaryEntry {
    let (kind, id, name, brand) = item_fields(item);
    DiaryEntry {
        kind,
        id,
        name,
        brand,
        date,
        meal_slot: meal_slot.map(|slot| slot.as_str()),
        quantity,
        unit: unit.0.clone(),
        nutrition: nutrients
            .iter()
            .filter(|value| kind == "one_off" || is_summary(&value.nutrient_code))
            .map(|value| PortionLine {
                code: value.nutrient_code.0.clone(),
                amount: value.amount.round_dp(1),
            })
            .collect(),
    }
}

fn portion(log: FoodLog) -> PortionPreview {
    let (_, _, name, brand) = item_fields(log.item());
    PortionPreview {
        name,
        brand,
        nutrients: log
            .nutrient_snapshots()
            .iter()
            .map(|value| PortionNutrient {
                code: value.nutrient_code.0.clone(),
                amount: value.amount.round_dp(3),
                unit: value.unit.0.clone(),
            })
            .collect(),
    }
}

fn journal_error(error: JournalError) -> DiaryError {
    match error {
        JournalError::Validation(reason) | JournalError::NotFound(reason) => {
            DiaryError::Rejected(reason)
        }
        _ => DiaryError::Internal,
    }
}

fn catalog_error(error: CatalogError) -> DiaryError {
    match error {
        CatalogError::Validation(reason) | CatalogError::NotFound(reason) => {
            DiaryError::Rejected(reason)
        }
        _ => DiaryError::Internal,
    }
}
