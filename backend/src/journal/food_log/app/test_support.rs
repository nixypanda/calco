use super::*;
use crate::catalog::app::{CatalogReadPort, NutrientCatalogReadPort};
use crate::catalog::domain::units::UnitConverter;
use crate::catalog::domain::*;
use crate::catalog::error::CatalogError;
use crate::journal::food_log::domain::*;
use crate::journal::meal::app::{MealReadPort, ResolvedMeal};
use crate::journal::meal::domain::*;
use crate::shared::amount::Amount;
use async_trait::async_trait;
use chrono::{NaiveDate, Utc};
use std::ops::Bound;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use uuid::Uuid;

pub(super) struct MockFoodLogRepo {
    logs: Mutex<Vec<FoodLog>>,
    latest_by_user_and_items_calls: AtomicUsize,
}

impl MockFoodLogRepo {
    pub(super) fn new() -> Self {
        Self {
            logs: Mutex::new(vec![]),
            latest_by_user_and_items_calls: AtomicUsize::new(0),
        }
    }

    pub(super) fn latest_by_user_and_items_calls(&self) -> usize {
        self.latest_by_user_and_items_calls.load(Ordering::Relaxed)
    }
}

#[async_trait]
impl FoodLogRepo for MockFoodLogRepo {
    async fn create(&self, log: &FoodLog) -> Result<(), JournalError> {
        self.logs.lock().unwrap().push(log.clone());
        Ok(())
    }

    async fn create_many(&self, logs: &[FoodLog]) -> Result<(), JournalError> {
        self.logs.lock().unwrap().extend_from_slice(logs);
        Ok(())
    }

    async fn find_by_id(&self, id: FoodLogId) -> Result<Option<FoodLog>, JournalError> {
        let logs = self.logs.lock().unwrap();
        Ok(logs.iter().find(|l| l.id() == id).cloned())
    }

    async fn find_by_user_and_key(
        &self,
        user_id: Uuid,
        idempotency_key: &IdempotencyKey,
    ) -> Result<Option<FoodLog>, JournalError> {
        let logs = self.logs.lock().unwrap();
        Ok(logs
            .iter()
            .find(|log| {
                log.user_id() == user_id && log.idempotency_key() == Some(idempotency_key.as_str())
            })
            .cloned())
    }

    async fn list_by_user_and_date(
        &self,
        user_id: Uuid,
        log_date: NaiveDate,
    ) -> Result<Vec<FoodLog>, JournalError> {
        let logs = self.logs.lock().unwrap();
        Ok(logs
            .iter()
            .filter(|l| l.user_id() == user_id && l.log_date() == log_date)
            .cloned()
            .collect())
    }

    async fn list_by_filter(
        &self,
        filter: FoodLogListFilter,
    ) -> Result<Vec<FoodLog>, JournalError> {
        let logs = self.logs.lock().unwrap();
        Ok(logs
            .iter()
            .filter(|log| {
                log.user_id() == filter.user_id
                    && matches_date_range(log.log_date(), &filter.date_range)
                    && filter
                        .meal_slot
                        .is_none_or(|slot| log.meal_slot() == Some(slot))
                    && (filter.items.is_empty()
                        || filter
                            .items
                            .iter()
                            .any(|item| log_item_matches(log.item(), item)))
            })
            .cloned()
            .collect())
    }

    async fn list_meal_recency_by_user(
        &self,
        user_id: Uuid,
    ) -> Result<Vec<MealLogRecency>, JournalError> {
        let logs = self.logs.lock().unwrap();
        let mut by_meal: std::collections::HashMap<MealId, MealLogRecency> =
            std::collections::HashMap::new();
        for log in logs.iter().filter(|log| log.user_id() == user_id) {
            let FoodLogItemSnapshot::Meal { id, .. } = log.item() else {
                continue;
            };
            by_meal
                .entry(*id)
                .and_modify(|recency| {
                    if log.log_date() > recency.last_log_date {
                        recency.last_log_date = log.log_date();
                    }
                    if log.created_at() > recency.last_logged_at {
                        recency.last_logged_at = log.created_at();
                    }
                })
                .or_insert(MealLogRecency {
                    meal_id: *id,
                    last_log_date: log.log_date(),
                    last_logged_at: log.created_at(),
                });
        }
        Ok(by_meal.into_values().collect())
    }

    async fn list_product_recency_by_user(
        &self,
        user_id: Uuid,
    ) -> Result<Vec<ProductLogRecency>, JournalError> {
        let logs = self.logs.lock().unwrap();
        let mut by_product: std::collections::HashMap<ProductId, ProductLogRecency> =
            std::collections::HashMap::new();
        for log in logs.iter().filter(|log| log.user_id() == user_id) {
            let FoodLogItemSnapshot::Product { id, .. } = log.item() else {
                continue;
            };
            by_product
                .entry(*id)
                .and_modify(|recency| {
                    if log.log_date() > recency.last_log_date {
                        recency.last_log_date = log.log_date();
                    }
                    if log.created_at() > recency.last_logged_at {
                        recency.last_logged_at = log.created_at();
                    }
                })
                .or_insert(ProductLogRecency {
                    product_id: *id,
                    last_log_date: log.log_date(),
                    last_logged_at: log.created_at(),
                });
        }
        Ok(by_product.into_values().collect())
    }

    async fn list_latest_by_user_and_items(
        &self,
        user_id: Uuid,
        items: &[FoodLogItemRef],
    ) -> Result<Vec<FoodLog>, JournalError> {
        self.latest_by_user_and_items_calls
            .fetch_add(1, Ordering::Relaxed);
        if items.is_empty() {
            return Ok(Vec::new());
        }
        let logs = self.logs.lock().unwrap();
        let mut matching: Vec<FoodLog> = logs
            .iter()
            .filter(|log| {
                log.user_id() == user_id
                    && log
                        .item()
                        .as_ref()
                        .is_some_and(|item| items.contains(&item))
            })
            .cloned()
            .collect();
        matching.sort_by(|left, right| {
            right
                .log_date()
                .cmp(&left.log_date())
                .then_with(|| right.created_at().cmp(&left.created_at()))
        });
        let mut seen = std::collections::HashSet::new();
        Ok(matching
            .into_iter()
            .filter(|log| log.item().as_ref().is_some_and(|item| seen.insert(item)))
            .collect())
    }

    async fn update(&self, log: &FoodLog, _replacing: &FoodLog) -> Result<(), JournalError> {
        let mut logs = self.logs.lock().unwrap();
        if let Some(existing) = logs.iter_mut().find(|l| l.id() == log.id()) {
            *existing = log.clone();
            Ok(())
        } else {
            Err(JournalError::NotFound("not found".into()))
        }
    }

    async fn delete(&self, id: FoodLogId) -> Result<(), JournalError> {
        let mut logs = self.logs.lock().unwrap();
        let idx = logs
            .iter()
            .position(|l| l.id() == id)
            .ok_or_else(|| JournalError::NotFound("not found".into()))?;
        logs.remove(idx);
        Ok(())
    }
}

fn matches_date_range(date: NaiveDate, range: &DateRange) -> bool {
    matches_lower_bound(date, &range.start) && matches_upper_bound(date, &range.end)
}

fn matches_lower_bound(date: NaiveDate, bound: &Bound<NaiveDate>) -> bool {
    match bound {
        Bound::Included(start) => date >= *start,
        Bound::Excluded(start) => date > *start,
        Bound::Unbounded => true,
    }
}

fn matches_upper_bound(date: NaiveDate, bound: &Bound<NaiveDate>) -> bool {
    match bound {
        Bound::Included(end) => date <= *end,
        Bound::Excluded(end) => date < *end,
        Bound::Unbounded => true,
    }
}

fn log_item_matches(snapshot: &FoodLogItemSnapshot, item: &FoodLogItemRef) -> bool {
    match (snapshot, item) {
        (FoodLogItemSnapshot::Product { id: left_id, .. }, FoodLogItemRef::Product(right_id)) => {
            left_id == right_id
        }
        (FoodLogItemSnapshot::Meal { id: left_id, .. }, FoodLogItemRef::Meal(right_id)) => {
            left_id == right_id
        }
        _ => false,
    }
}

struct MockCatalogReadPort {
    product: Option<Product>,
}

impl MockCatalogReadPort {
    fn with_product(product: Product) -> Self {
        Self {
            product: Some(product),
        }
    }

    fn empty() -> Self {
        Self { product: None }
    }
}

#[async_trait]
impl CatalogReadPort for MockCatalogReadPort {
    async fn resolve_products(
        &self,
        _actor_id: Uuid,
        ids: &[ProductId],
    ) -> Result<Vec<(ProductId, Product)>, CatalogError> {
        Ok(self
            .product
            .clone()
            .filter(|product| ids.contains(&product.id))
            .map(|product| vec![(product.id, product)])
            .unwrap_or_default())
    }

    async fn is_known_unit(&self, _unit: &UnitCode) -> Result<bool, CatalogError> {
        Ok(true)
    }
}

struct MockMealReadPort {
    meal_id: MealId,
    meal: Option<Meal>,
}

struct MockNutrientCatalogReadPort;

#[async_trait]
impl NutrientCatalogReadPort for MockNutrientCatalogReadPort {
    async fn nutrient_catalog(&self) -> Result<NutrientCatalog, CatalogError> {
        Ok([
            ("ENERGY_KCAL", "kcal"),
            ("PROTEIN_G", "g"),
            ("CARBS_G", "g"),
            ("FAT_G", "g"),
            ("FIBER_G", "g"),
        ]
        .into_iter()
        .map(|(code, unit)| Nutrient {
            code: NutrientCode(code.into()),
            name: code.into(),
            unit: UnitCode(unit.into()),
            category: "test".into(),
        })
        .collect())
    }
}

impl MockMealReadPort {
    fn with_meal(meal: Meal) -> Self {
        Self {
            meal_id: meal.id,
            meal: Some(meal),
        }
    }

    fn empty() -> Self {
        Self {
            meal_id: MealId::new(),
            meal: None,
        }
    }
}

#[async_trait]
impl MealReadPort for MockMealReadPort {
    async fn resolve_loggable_meal(
        &self,
        _actor_id: Uuid,
        id: MealId,
    ) -> Result<ResolvedMeal, JournalError> {
        if id == self.meal_id {
            let meal = self
                .meal
                .clone()
                .ok_or_else(|| JournalError::NotFound("meal not found".into()))?;
            Ok(ResolvedMeal {
                meal,
                products: vec![(ProductId(Uuid::nil()), sample_product())],
            })
        } else {
            Err(JournalError::NotFound("meal not found".into()))
        }
    }
}

pub(super) fn sample_product() -> Product {
    Product {
        id: ProductId(Uuid::nil()),
        origin: ProductOrigin::Custom {
            user_id: Uuid::nil(),
            barcode: None,
        },
        visibility: ProductVisibility::Global,
        name: ProductName::new("Test Food").unwrap(),
        brand: None,
        categories: vec![],
        default_quantity: Some(Amount::from_scaled(100, 0)),
        default_unit: Some(UnitCode("g".to_string())),
        nutrients: vec![ProductNutrient {
            nutrient_code: NutrientCode("ENERGY_KCAL".to_string()),
            amount_per_100g: AmountPer100g::new(Amount::from_scaled(100, 0)).unwrap(),
            unit: UnitCode("kcal".to_string()),
            source: None,
            confidence: None,
        }],
        servings: vec![],
        source_url: None,
        created_at: Utc::now(),
        updated_at: Utc::now(),
    }
}

pub(super) fn sample_product_with_serving() -> Product {
    let mut product = sample_product();
    product.servings = vec![ProductServing {
        unit: UnitCode("slice".to_string()),
        grams_per_unit: Amount::from_scaled(30, 0),
    }];
    product
}

pub(super) fn sample_meal() -> Meal {
    Meal {
        id: MealId(Uuid::nil()),
        user_id: Uuid::nil(),
        name: MealName::new("Test Meal").unwrap(),
        notes: None,
        total_quantity_amount: None,
        total_quantity_unit: None,
        components: vec![MealComponent {
            id: Uuid::new_v4(),
            item: MealComponentItem::Product(ProductId(Uuid::nil())),
            quantity_amount: Amount::from_scaled(100, 0),
            quantity_unit: UnitCode("g".to_string()),
        }],
        created_at: Utc::now(),
        updated_at: Utc::now(),
    }
}

fn sample_unit_converter() -> Arc<UnitConverter> {
    Arc::new(UnitConverter::from_entries([
        ("g".to_string(), Amount::from(1)),
        ("kg".to_string(), Amount::from(1000)),
        ("mg".to_string(), Amount::parse_str("0.001").unwrap()),
        ("ug".to_string(), Amount::parse_str("0.000001").unwrap()),
    ]))
}

pub(super) fn sample_log_date() -> NaiveDate {
    NaiveDate::from_ymd_opt(2026, 6, 1).unwrap()
}

pub(super) fn make_services(product: Option<Product>) -> FoodLogService {
    build_services_with_repo(product, None).0
}

pub(super) fn make_services_with_meal(product: Option<Product>, meal: Meal) -> FoodLogService {
    build_services_with_repo(product, Some(meal)).0
}

pub(super) fn make_services_and_history(
    product: Option<Product>,
) -> (FoodLogService, FoodLogHistoryService) {
    let (services, repo) = build_services_with_repo(product, None);
    (services, FoodLogHistoryService::new(repo))
}

pub(super) fn empty_history_services() -> FoodLogHistoryService {
    FoodLogHistoryService::new(Arc::new(MockFoodLogRepo::new()) as Arc<dyn FoodLogRepo>)
}

fn build_services_with_repo(
    product: Option<Product>,
    meal: Option<Meal>,
) -> (FoodLogService, Arc<dyn FoodLogRepo>) {
    let food_log_repo = Arc::new(MockFoodLogRepo::new()) as Arc<dyn FoodLogRepo>;
    let product_repo = match product {
        Some(p) => Arc::new(MockCatalogReadPort::with_product(p)) as Arc<dyn CatalogReadPort>,
        None => Arc::new(MockCatalogReadPort::empty()) as Arc<dyn CatalogReadPort>,
    };
    let meal_repo = match meal {
        Some(m) => Arc::new(MockMealReadPort::with_meal(m)) as Arc<dyn MealReadPort>,
        None => Arc::new(MockMealReadPort::empty()) as Arc<dyn MealReadPort>,
    };
    (
        FoodLogService::new(
            food_log_repo.clone(),
            product_repo,
            Arc::new(MockNutrientCatalogReadPort),
            sample_unit_converter(),
            meal_repo,
        ),
        food_log_repo,
    )
}
