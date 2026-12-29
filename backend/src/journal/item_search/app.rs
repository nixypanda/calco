use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use chrono::{DateTime, NaiveDate, Utc};
use uuid::Uuid;

use crate::catalog::app::CatalogSearchPort;
use crate::catalog::domain::UnitCode;
use crate::catalog::domain::calculation::CalculatedNutrition;
use crate::catalog::domain::search_ranking::rank_names;
use crate::catalog::domain::units::UnitConverter;
use crate::catalog::domain::{CatalogSearchScope, Product, ProductId, ProductSearchSpec};
use crate::journal::error::JournalError;
use crate::journal::food_log::app::FoodLogHistoryService;
use crate::journal::food_log::domain::{FoodLog, FoodLogItemRef};
use crate::journal::meal::app::MealService;
use crate::journal::meal::domain::{Meal, MealComponentItem, MealId};
use crate::shared::amount::Amount;

use super::domain::{
    ItemSearchScope, SearchHit, is_browse, is_empty_text_page, meals_included, merge_history,
    merge_ranked, page,
};

pub struct ItemSearchService {
    catalog: Arc<dyn CatalogSearchPort>,
    meals: Arc<MealService>,
    food_log_history: Arc<FoodLogHistoryService>,
    unit_converter: Arc<UnitConverter>,
}

pub struct ItemSearchPage {
    pub items: Vec<ItemSearchEntry>,
    pub next_offset: Option<usize>,
}

pub struct ItemSearchEntry {
    pub item: ItemSearchItem,
    pub last_used: Option<LastUsed>,
}

pub enum ItemSearchItem {
    Product(Product),
    Meal {
        meal: Meal,
        nutrition: Option<CalculatedNutrition>,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub struct LastUsed {
    pub log_date: NaiveDate,
    pub quantity_amount: Amount,
    pub quantity_unit: UnitCode,
}

impl ItemSearchService {
    pub fn new(
        catalog: Arc<dyn CatalogSearchPort>,
        meals: Arc<MealService>,
        food_log_history: Arc<FoodLogHistoryService>,
        unit_converter: Arc<UnitConverter>,
    ) -> Self {
        Self {
            catalog,
            meals,
            food_log_history,
            unit_converter,
        }
    }

    pub async fn search(
        &self,
        actor_id: Uuid,
        q: &str,
        scope: ItemSearchScope,
        offset: usize,
        limit: usize,
    ) -> Result<ItemSearchPage, JournalError> {
        let spec = ProductSearchSpec::parse(q);

        if is_empty_text_page(&spec, scope) {
            return Ok(empty_page());
        }

        let hits = match scope {
            ItemSearchScope::All => {
                let products = self
                    .catalog
                    .rank_products(actor_id, &spec, CatalogSearchScope::All)
                    .await?;
                let meals = if meals_included(&spec, scope) {
                    rank_names(&spec.text, self.meal_names(actor_id).await?)
                } else {
                    Vec::new()
                };
                merge_ranked(products, meals)
            }
            ItemSearchScope::History => {
                let products = self.catalog.rank_history(actor_id, &spec).await?;
                let meals = if meals_included(&spec, scope) {
                    let recency: HashMap<MealId, (NaiveDate, DateTime<Utc>)> = self
                        .food_log_history
                        .meal_recency(actor_id)
                        .await?
                        .into_iter()
                        .map(|row| (row.meal_id, (row.last_log_date, row.last_logged_at)))
                        .collect();
                    // No recency means no meal can survive the filter below, so
                    // skip the full meal-name scan entirely.
                    let candidates: Vec<(MealId, String)> = if recency.is_empty() {
                        Vec::new()
                    } else {
                        self.meal_names(actor_id)
                            .await?
                            .into_iter()
                            .filter(|(id, _)| recency.contains_key(id))
                            .collect()
                    };
                    rank_names(&spec.text, candidates)
                        .into_iter()
                        .filter_map(|(id, rank)| {
                            let (log_date, logged_at) = recency.get(&id).copied()?;
                            Some((id, rank, log_date, logged_at))
                        })
                        .collect()
                } else {
                    Vec::new()
                };
                merge_history(products, meals)
            }
            ItemSearchScope::MyFoods => {
                if is_browse(&spec, scope) {
                    self.catalog
                        .list_custom_ids_by_name(actor_id)
                        .await?
                        .into_iter()
                        .map(SearchHit::Product)
                        .collect()
                } else {
                    self.catalog
                        .rank_products(actor_id, &spec, CatalogSearchScope::Custom)
                        .await?
                        .into_iter()
                        .map(|(id, _)| SearchHit::Product(id))
                        .collect()
                }
            }
            ItemSearchScope::MyMeals => {
                if !meals_included(&spec, scope) {
                    return Ok(empty_page());
                }
                rank_names(&spec.text, self.meal_names(actor_id).await?)
                    .into_iter()
                    .map(|(id, _)| SearchHit::Meal(id))
                    .collect()
            }
        };

        self.hydrate_page(actor_id, scope, hits, offset, limit)
            .await
    }

    async fn meal_names(&self, actor_id: Uuid) -> Result<Vec<(MealId, String)>, JournalError> {
        Ok(self
            .meals
            .list_meal_names(actor_id)
            .await?
            .into_iter()
            .map(|fields| (fields.id, fields.name.as_str().to_owned()))
            .collect())
    }

    async fn hydrate_page(
        &self,
        actor_id: Uuid,
        scope: ItemSearchScope,
        hits: Vec<SearchHit>,
        offset: usize,
        limit: usize,
    ) -> Result<ItemSearchPage, JournalError> {
        let (page_hits, next_offset) = page(hits, offset, limit);
        if page_hits.is_empty() {
            return Ok(ItemSearchPage {
                items: Vec::new(),
                next_offset,
            });
        }

        let product_ids: Vec<ProductId> = page_hits
            .iter()
            .filter_map(|hit| match hit {
                SearchHit::Product(id) => Some(*id),
                SearchHit::Meal(_) => None,
            })
            .collect();
        let meal_ids: Vec<MealId> = page_hits
            .iter()
            .filter_map(|hit| match hit {
                SearchHit::Product(_) => None,
                SearchHit::Meal(id) => Some(*id),
            })
            .collect();

        let mut products_by_id: HashMap<ProductId, Product> = if product_ids.is_empty() {
            HashMap::new()
        } else {
            self.catalog
                .find_search_summaries(actor_id, &product_ids)
                .await?
                .into_iter()
                .map(|product| (product.id, product))
                .collect()
        };

        let mut meals_by_id: HashMap<MealId, (Meal, Option<CalculatedNutrition>)> =
            if meal_ids.is_empty() {
                HashMap::new()
            } else {
                let loaded = self.meals.list_meals_by_ids(actor_id, &meal_ids).await?;
                let component_ids = union_component_product_ids(&loaded);
                // One lenient catalog read covers every component on the page;
                // each meal then computes its own nutrition from its own subset.
                let visible = if component_ids.is_empty() {
                    Vec::new()
                } else {
                    self.catalog
                        .list_visible_products(actor_id, &component_ids)
                        .await?
                };
                loaded
                    .into_iter()
                    .map(|meal| {
                        let nutrition = meal.declared_nutrition(&visible, &self.unit_converter);
                        (meal.id, (meal, nutrition))
                    })
                    .collect()
            };

        let last_used: HashMap<FoodLogItemRef, LastUsed> = if scope == ItemSearchScope::History {
            let refs: Vec<FoodLogItemRef> = page_hits
                .iter()
                .map(|hit| match hit {
                    SearchHit::Product(id) => FoodLogItemRef::Product(*id),
                    SearchHit::Meal(id) => FoodLogItemRef::Meal(*id),
                })
                .collect();
            let logs = if refs.is_empty() {
                Vec::new()
            } else {
                self.food_log_history
                    .latest_logs_for_items(actor_id, &refs)
                    .await?
            };
            logs.iter().filter_map(last_used_from_log).collect()
        } else {
            HashMap::new()
        };

        let mut items = Vec::with_capacity(page_hits.len());
        for hit in page_hits {
            let entry = match hit {
                SearchHit::Product(id) => {
                    products_by_id.remove(&id).map(|product| ItemSearchEntry {
                        item: ItemSearchItem::Product(product),
                        last_used: last_used.get(&FoodLogItemRef::Product(id)).cloned(),
                    })
                }
                SearchHit::Meal(id) => {
                    meals_by_id
                        .remove(&id)
                        .map(|(meal, nutrition)| ItemSearchEntry {
                            item: ItemSearchItem::Meal { meal, nutrition },
                            last_used: last_used.get(&FoodLogItemRef::Meal(id)).cloned(),
                        })
                }
            };
            if let Some(entry) = entry {
                items.push(entry);
            }
        }

        Ok(ItemSearchPage { items, next_offset })
    }
}

fn empty_page() -> ItemSearchPage {
    ItemSearchPage {
        items: Vec::new(),
        next_offset: None,
    }
}

fn union_component_product_ids(meals: &[Meal]) -> Vec<ProductId> {
    let mut seen = HashSet::new();
    let mut ids = Vec::new();
    for meal in meals {
        for component in &meal.components {
            let MealComponentItem::Product(id) = &component.item;
            if seen.insert(*id) {
                ids.push(*id);
            }
        }
    }
    ids
}

fn last_used_from_log(log: &FoodLog) -> Option<(FoodLogItemRef, LastUsed)> {
    let item = log.item().as_ref()?;
    Some((
        item,
        LastUsed {
            log_date: log.log_date(),
            quantity_amount: log.quantity_amount(),
            quantity_unit: log.quantity_unit().clone(),
        },
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicUsize, Ordering};

    use async_trait::async_trait;

    use crate::catalog::app::CatalogSearchPort;
    use crate::catalog::domain::search_ranking::{
        SearchRank, SearchRecency, Similarity, TextMatcher,
    };
    use crate::catalog::domain::{
        CatalogSearchScope, NutrientCode, ProductName, ProductNutrient, ProductOrigin,
        ProductVisibility,
    };
    use crate::catalog::error::CatalogError;
    use crate::journal::food_log::domain::{
        FoodLog, FoodLogId, FoodLogItemRef, FoodLogItemSnapshot, FoodLogListFilter, FoodLogRepo,
        IdempotencyKey, MealLogRecency, MealSlot, ProductLogRecency,
    };
    use crate::journal::meal::domain::{
        Meal, MealComponent, MealComponentItem, MealId, MealName, MealRepo, MealSearchFields,
    };

    fn uuid(id: u128) -> Uuid {
        Uuid::from_u128(id)
    }

    fn product_id(id: u128) -> ProductId {
        ProductId(uuid(id))
    }

    fn meal_id(id: u128) -> MealId {
        MealId(uuid(id))
    }

    fn rank(tier: crate::catalog::domain::search_ranking::ProductTier, name: &str) -> SearchRank {
        SearchRank {
            tier,
            similarity: Similarity::new(0.5),
            normalized_name: TextMatcher::default().normalize(name),
        }
    }

    use crate::catalog::domain::search_ranking::ProductTier;

    fn product_rank(id: u128, name: &str) -> (ProductId, SearchRank) {
        (product_id(id), rank(ProductTier::NamePrefix, name))
    }

    fn history_product_rank(
        id: u128,
        name: &str,
        date: NaiveDate,
    ) -> (ProductId, SearchRank, SearchRecency) {
        (
            product_id(id),
            rank(ProductTier::NamePrefix, name),
            SearchRecency::new(date, date.and_hms_opt(8, 0, 0).unwrap().and_utc()),
        )
    }

    fn date(year: i32, month: u32, day: u32) -> NaiveDate {
        NaiveDate::from_ymd_opt(year, month, day).unwrap()
    }

    fn product_with_kcal(id: u128, energy_kcal: i64) -> Product {
        Product {
            id: product_id(id),
            origin: ProductOrigin::Custom {
                user_id: Uuid::nil(),
                barcode: None,
            },
            visibility: ProductVisibility::Global,
            name: ProductName::new(&format!("Product {id}")).unwrap(),
            brand: None,
            categories: vec![],
            default_quantity: Some(Amount::from(100)),
            default_unit: Some(UnitCode("g".into())),
            nutrients: vec![ProductNutrient {
                nutrient_code: NutrientCode("ENERGY_KCAL".into()),
                amount_per_100g: crate::catalog::domain::AmountPer100g::new(Amount::from(
                    energy_kcal,
                ))
                .unwrap(),
                unit: UnitCode("kcal".into()),
                source: None,
                confidence: None,
            }],
            servings: vec![],
            source_url: None,
            created_at: Utc::now(),
            updated_at: Utc::now(),
        }
    }

    fn meal_with_components(
        id: u128,
        user_id: Uuid,
        name: &str,
        total_amount: Option<i64>,
        component_ids: &[u128],
    ) -> Meal {
        Meal {
            id: meal_id(id),
            user_id,
            name: MealName::new(name).unwrap(),
            notes: None,
            total_quantity_amount: total_amount.map(Amount::from),
            total_quantity_unit: total_amount.map(|_| UnitCode("g".into())),
            components: component_ids
                .iter()
                .map(|component| MealComponent {
                    id: Uuid::new_v4(),
                    item: MealComponentItem::Product(product_id(*component)),
                    quantity_amount: Amount::from(100),
                    quantity_unit: UnitCode("g".into()),
                })
                .collect(),
            created_at: Utc::now(),
            updated_at: Utc::now(),
        }
    }

    fn log_for_item(
        user_id: Uuid,
        item: FoodLogItemRef,
        log_date: NaiveDate,
        amount: i64,
    ) -> FoodLog {
        let snapshot = match item {
            FoodLogItemRef::Product(id) => FoodLogItemSnapshot::Product {
                id,
                name: "Product".into(),
                brand: None,
            },
            FoodLogItemRef::Meal(id) => FoodLogItemSnapshot::Meal {
                id,
                name: "Meal".into(),
            },
        };
        FoodLog::restore(
            FoodLogId::new(),
            user_id,
            log_date,
            Some(MealSlot::Breakfast),
            None,
            snapshot,
            Amount::from(amount),
            UnitCode("g".into()),
            Vec::new(),
            None,
            None,
            None,
            Utc::now(),
            Utc::now(),
        )
    }

    #[derive(Debug, Clone, PartialEq, Eq)]
    enum CatalogCall {
        RankProducts {
            text: String,
            scope: CatalogSearchScope,
        },
        RankHistory {
            text: String,
        },
        ListCustomIds,
        FindSummaries(Vec<ProductId>),
        ListVisible(Vec<ProductId>),
    }

    #[derive(Default)]
    struct MockCatalogSearchPort {
        ranked_products: Mutex<Vec<(ProductId, SearchRank)>>,
        ranked_history: Mutex<Vec<(ProductId, SearchRank, SearchRecency)>>,
        custom_ids: Mutex<Vec<ProductId>>,
        summaries: Mutex<Vec<Product>>,
        visible_products: Mutex<Vec<(ProductId, Product)>>,
        calls: Mutex<Vec<CatalogCall>>,
    }

    impl MockCatalogSearchPort {
        fn calls(&self) -> Vec<CatalogCall> {
            self.calls.lock().unwrap().clone()
        }
    }

    #[async_trait]
    impl CatalogSearchPort for MockCatalogSearchPort {
        async fn rank_products(
            &self,
            _actor_id: Uuid,
            spec: &ProductSearchSpec,
            scope: CatalogSearchScope,
        ) -> Result<Vec<(ProductId, SearchRank)>, CatalogError> {
            self.calls.lock().unwrap().push(CatalogCall::RankProducts {
                text: spec.text.clone(),
                scope,
            });
            Ok(self.ranked_products.lock().unwrap().clone())
        }

        async fn rank_history(
            &self,
            _actor_id: Uuid,
            spec: &ProductSearchSpec,
        ) -> Result<Vec<(ProductId, SearchRank, SearchRecency)>, CatalogError> {
            self.calls.lock().unwrap().push(CatalogCall::RankHistory {
                text: spec.text.clone(),
            });
            Ok(self.ranked_history.lock().unwrap().clone())
        }

        async fn list_custom_ids_by_name(
            &self,
            _actor_id: Uuid,
        ) -> Result<Vec<ProductId>, CatalogError> {
            self.calls.lock().unwrap().push(CatalogCall::ListCustomIds);
            Ok(self.custom_ids.lock().unwrap().clone())
        }

        async fn find_search_summaries(
            &self,
            _actor_id: Uuid,
            ids: &[ProductId],
        ) -> Result<Vec<Product>, CatalogError> {
            self.calls
                .lock()
                .unwrap()
                .push(CatalogCall::FindSummaries(ids.to_vec()));
            let summaries = self.summaries.lock().unwrap();
            Ok(ids
                .iter()
                .filter_map(|id| summaries.iter().find(|product| product.id == *id).cloned())
                .collect())
        }

        async fn list_visible_products(
            &self,
            _actor_id: Uuid,
            ids: &[ProductId],
        ) -> Result<Vec<(ProductId, Product)>, CatalogError> {
            self.calls
                .lock()
                .unwrap()
                .push(CatalogCall::ListVisible(ids.to_vec()));
            let visible = self.visible_products.lock().unwrap();
            Ok(ids
                .iter()
                .filter_map(|id| visible.iter().find(|(pid, _)| pid == id).cloned())
                .collect())
        }
    }

    struct StubCatalogReadPort;

    #[async_trait]
    impl crate::catalog::app::CatalogReadPort for StubCatalogReadPort {
        async fn resolve_products(
            &self,
            _actor_id: Uuid,
            _ids: &[ProductId],
        ) -> Result<Vec<(ProductId, Product)>, CatalogError> {
            Ok(Vec::new())
        }

        async fn is_known_unit(&self, _unit: &UnitCode) -> Result<bool, CatalogError> {
            Ok(true)
        }
    }

    #[derive(Default)]
    struct StubMealRepo {
        meals: Mutex<Vec<Meal>>,
        names: Mutex<Vec<MealSearchFields>>,
        requested_ids: Mutex<Vec<Vec<MealId>>>,
        names_calls: AtomicUsize,
    }

    #[async_trait]
    impl MealRepo for StubMealRepo {
        async fn create(&self, meal: &Meal) -> Result<(), JournalError> {
            self.meals.lock().unwrap().push(meal.clone());
            Ok(())
        }

        async fn find_by_id(&self, id: MealId) -> Result<Option<Meal>, JournalError> {
            Ok(self
                .meals
                .lock()
                .unwrap()
                .iter()
                .find(|meal| meal.id == id)
                .cloned())
        }

        async fn list_all(&self) -> Result<Vec<Meal>, JournalError> {
            Ok(Vec::new())
        }

        async fn list_all_names(&self) -> Result<Vec<MealSearchFields>, JournalError> {
            self.names_calls.fetch_add(1, Ordering::SeqCst);
            Ok(self.names.lock().unwrap().clone())
        }

        async fn list_by_ids(&self, ids: &[MealId]) -> Result<Vec<Meal>, JournalError> {
            self.requested_ids.lock().unwrap().push(ids.to_vec());
            let meals = self.meals.lock().unwrap();
            Ok(ids
                .iter()
                .filter_map(|id| meals.iter().find(|meal| meal.id == *id).cloned())
                .collect())
        }

        async fn update(&self, _meal: &Meal, _replacing: &Meal) -> Result<(), JournalError> {
            Ok(())
        }

        async fn delete(&self, _id: MealId) -> Result<(), JournalError> {
            Ok(())
        }
    }

    #[derive(Default)]
    struct StubFoodLogRepo {
        meal_recency: Mutex<Vec<MealLogRecency>>,
        latest_logs: Mutex<Vec<FoodLog>>,
        latest_items: Mutex<Vec<Vec<FoodLogItemRef>>>,
        recency_calls: AtomicUsize,
    }

    #[async_trait]
    impl FoodLogRepo for StubFoodLogRepo {
        async fn create(&self, _log: &FoodLog) -> Result<(), JournalError> {
            Ok(())
        }

        async fn create_many(&self, _logs: &[FoodLog]) -> Result<(), JournalError> {
            Ok(())
        }

        async fn find_by_id(&self, _id: FoodLogId) -> Result<Option<FoodLog>, JournalError> {
            Ok(None)
        }

        async fn find_by_user_and_key(
            &self,
            _user_id: Uuid,
            _idempotency_key: &IdempotencyKey,
        ) -> Result<Option<FoodLog>, JournalError> {
            Ok(None)
        }

        async fn list_by_user_and_date(
            &self,
            _user_id: Uuid,
            _log_date: NaiveDate,
        ) -> Result<Vec<FoodLog>, JournalError> {
            Ok(Vec::new())
        }

        async fn list_by_filter(
            &self,
            _filter: FoodLogListFilter,
        ) -> Result<Vec<FoodLog>, JournalError> {
            Ok(Vec::new())
        }

        async fn list_meal_recency_by_user(
            &self,
            _user_id: Uuid,
        ) -> Result<Vec<MealLogRecency>, JournalError> {
            self.recency_calls.fetch_add(1, Ordering::SeqCst);
            Ok(self.meal_recency.lock().unwrap().clone())
        }

        async fn list_product_recency_by_user(
            &self,
            _user_id: Uuid,
        ) -> Result<Vec<ProductLogRecency>, JournalError> {
            Ok(Vec::new())
        }

        async fn list_latest_by_user_and_items(
            &self,
            _user_id: Uuid,
            items: &[FoodLogItemRef],
        ) -> Result<Vec<FoodLog>, JournalError> {
            self.latest_items.lock().unwrap().push(items.to_vec());
            Ok(self.latest_logs.lock().unwrap().clone())
        }

        async fn update(&self, _log: &FoodLog, _replacing: &FoodLog) -> Result<(), JournalError> {
            Ok(())
        }

        async fn delete(&self, _id: FoodLogId) -> Result<(), JournalError> {
            Ok(())
        }
    }

    struct Fixture {
        service: ItemSearchService,
        catalog: Arc<MockCatalogSearchPort>,
        meal_repo: Arc<StubMealRepo>,
        food_log_repo: Arc<StubFoodLogRepo>,
    }

    fn fixture() -> Fixture {
        let catalog = Arc::new(MockCatalogSearchPort::default());
        let meal_repo = Arc::new(StubMealRepo::default());
        let food_log_repo = Arc::new(StubFoodLogRepo::default());
        let unit_converter = Arc::new(UnitConverter::from_entries([(
            "g".to_string(),
            Amount::from(1),
        )]));
        let meals = Arc::new(MealService::new(
            meal_repo.clone(),
            Arc::new(StubCatalogReadPort),
            unit_converter.clone(),
        ));
        let history = Arc::new(FoodLogHistoryService::new(food_log_repo.clone()));
        let service = ItemSearchService::new(catalog.clone(), meals, history, unit_converter);
        Fixture {
            service,
            catalog,
            meal_repo,
            food_log_repo,
        }
    }

    fn product_entry_id(entry: &ItemSearchEntry) -> Option<Uuid> {
        match &entry.item {
            ItemSearchItem::Product(product) => Some(product.id.0),
            ItemSearchItem::Meal { .. } => None,
        }
    }

    fn meal_entry(page: &ItemSearchPage, id: u128) -> &ItemSearchEntry {
        page.items
            .iter()
            .find(|entry| {
                matches!(&entry.item, ItemSearchItem::Meal { meal, .. }
                    if meal.id == meal_id(id))
            })
            .expect("meal entry missing")
    }

    fn meal_kcal(entry: &ItemSearchEntry) -> Option<Amount> {
        match &entry.item {
            ItemSearchItem::Meal { nutrition, .. } => nutrition.as_ref().and_then(|nutrition| {
                nutrition
                    .amounts
                    .iter()
                    .find(|amount| amount.nutrient_code.0 == "ENERGY_KCAL")
                    .map(|amount| amount.amount)
            }),
            ItemSearchItem::Product(_) => None,
        }
    }

    #[tokio::test]
    async fn search_all_hydrates_only_the_page_slice_with_product_summaries_and_meals() {
        let fixture = fixture();
        let actor = Uuid::new_v4();
        {
            let mut products = fixture.catalog.ranked_products.lock().unwrap();
            *products = vec![
                product_rank(4, "Milk D"),
                product_rank(1, "Milk A"),
                product_rank(3, "Milk C"),
                product_rank(2, "Milk B"),
            ];
        }
        {
            let mut meals = fixture.meal_repo.meals.lock().unwrap();
            meals.push(meal_with_components(
                10,
                actor,
                "Chocolate Milk",
                Some(100),
                &[100],
            ));
            meals.push(meal_with_components(
                11,
                actor,
                "Vanilla Milk",
                Some(100),
                &[100],
            ));
        }
        {
            let mut names = fixture.meal_repo.names.lock().unwrap();
            names.push(MealSearchFields {
                id: meal_id(10),
                name: MealName::new("Chocolate Milk").unwrap(),
            });
            names.push(MealSearchFields {
                id: meal_id(11),
                name: MealName::new("Vanilla Milk").unwrap(),
            });
        }
        {
            let mut summaries = fixture.catalog.summaries.lock().unwrap();
            for id in 1..=4 {
                summaries.push(product_with_kcal(id, 100));
            }
        }
        {
            let mut visible = fixture.catalog.visible_products.lock().unwrap();
            visible.push((product_id(100), product_with_kcal(100, 100)));
        }

        let result = fixture
            .service
            .search(actor, "milk", ItemSearchScope::All, 3, 2)
            .await
            .unwrap();

        // Merged order is p1..p4 then meals by name; the page is [p4, m10].
        assert_eq!(result.next_offset, Some(5));
        assert_eq!(result.items.len(), 2);
        assert_eq!(product_entry_id(&result.items[0]), Some(uuid(4)));
        let meal = meal_entry(&result, 10);
        assert_eq!(meal_kcal(meal), Some(Amount::from(100)));
        assert!(meal.last_used.is_none());

        let calls = fixture.catalog.calls();
        assert_eq!(
            calls
                .iter()
                .filter(|call| matches!(call, CatalogCall::FindSummaries(_)))
                .cloned()
                .collect::<Vec<_>>(),
            vec![CatalogCall::FindSummaries(vec![product_id(4)])]
        );
        assert_eq!(
            fixture.meal_repo.requested_ids.lock().unwrap().clone(),
            vec![vec![meal_id(10)]]
        );
    }

    #[tokio::test]
    async fn search_calls_list_visible_products_once_with_union_of_meal_component_ids() {
        let fixture = fixture();
        let actor = Uuid::new_v4();
        {
            let mut meals = fixture.meal_repo.meals.lock().unwrap();
            meals.push(meal_with_components(
                1,
                actor,
                "Meal One",
                Some(200),
                &[100, 101],
            ));
            meals.push(meal_with_components(
                2,
                actor,
                "Meal Two",
                Some(200),
                &[100, 102],
            ));
        }
        {
            let mut names = fixture.meal_repo.names.lock().unwrap();
            names.push(MealSearchFields {
                id: meal_id(1),
                name: MealName::new("Meal One").unwrap(),
            });
            names.push(MealSearchFields {
                id: meal_id(2),
                name: MealName::new("Meal Two").unwrap(),
            });
        }
        {
            let mut visible = fixture.catalog.visible_products.lock().unwrap();
            visible.push((product_id(100), product_with_kcal(100, 100)));
            visible.push((product_id(101), product_with_kcal(101, 200)));
            visible.push((product_id(102), product_with_kcal(102, 300)));
        }

        let result = fixture
            .service
            .search(actor, "meal", ItemSearchScope::All, 0, 10)
            .await
            .unwrap();

        assert_eq!(result.items.len(), 2);
        assert_eq!(meal_kcal(meal_entry(&result, 1)), Some(Amount::from(300)));
        assert_eq!(meal_kcal(meal_entry(&result, 2)), Some(Amount::from(400)));

        let visible_calls: Vec<_> = fixture
            .catalog
            .calls()
            .into_iter()
            .filter(|call| matches!(call, CatalogCall::ListVisible(_)))
            .collect();
        assert_eq!(
            visible_calls,
            vec![CatalogCall::ListVisible(vec![
                product_id(100),
                product_id(101),
                product_id(102),
            ])]
        );
    }

    #[tokio::test]
    async fn search_degrades_only_the_meal_with_a_missing_component_product() {
        let fixture = fixture();
        let actor = Uuid::new_v4();
        {
            let mut meals = fixture.meal_repo.meals.lock().unwrap();
            meals.push(meal_with_components(
                1,
                actor,
                "Porridge Alpha",
                Some(100),
                &[100],
            ));
            meals.push(meal_with_components(
                2,
                actor,
                "Porridge Beta",
                Some(100),
                &[101],
            ));
            meals.push(meal_with_components(
                3,
                actor,
                "Porridge Gamma",
                Some(100),
                &[102],
            ));
        }
        {
            let mut names = fixture.meal_repo.names.lock().unwrap();
            for (id, name) in [
                (1, "Porridge Alpha"),
                (2, "Porridge Beta"),
                (3, "Porridge Gamma"),
            ] {
                names.push(MealSearchFields {
                    id: meal_id(id),
                    name: MealName::new(name).unwrap(),
                });
            }
        }
        {
            let mut visible = fixture.catalog.visible_products.lock().unwrap();
            visible.push((product_id(100), product_with_kcal(100, 100)));
            visible.push((product_id(102), product_with_kcal(102, 300)));
        }

        let result = fixture
            .service
            .search(actor, "porridge", ItemSearchScope::All, 0, 10)
            .await
            .unwrap();

        assert_eq!(result.items.len(), 3);
        assert_eq!(meal_kcal(meal_entry(&result, 1)), Some(Amount::from(100)));
        assert_eq!(meal_kcal(meal_entry(&result, 2)), None);
        assert_eq!(meal_kcal(meal_entry(&result, 3)), Some(Amount::from(300)));
        for id in [1, 2, 3] {
            match &meal_entry(&result, id).item {
                ItemSearchItem::Meal { meal, .. } => assert_eq!(meal.components.len(), 1),
                ItemSearchItem::Product(_) => panic!("expected meal"),
            }
        }
        let visible_calls: Vec<_> = fixture
            .catalog
            .calls()
            .into_iter()
            .filter(|call| matches!(call, CatalogCall::ListVisible(_)))
            .collect();
        assert_eq!(visible_calls.len(), 1);
        let CatalogCall::ListVisible(ids) = &visible_calls[0] else {
            unreachable!()
        };
        let mut sorted = ids.clone();
        sorted.sort_by_key(|id| id.0);
        assert_eq!(
            sorted,
            vec![product_id(100), product_id(101), product_id(102)]
        );
    }

    #[tokio::test]
    async fn search_history_calls_list_last_used_by_user_once_for_page_items() {
        let fixture = fixture();
        let actor = Uuid::new_v4();
        {
            let mut history = fixture.catalog.ranked_history.lock().unwrap();
            history.push(history_product_rank(1, "Chicken Product", date(2026, 6, 1)));
        }
        {
            let mut recency = fixture.food_log_repo.meal_recency.lock().unwrap();
            recency.push(MealLogRecency {
                meal_id: meal_id(2),
                last_log_date: date(2026, 6, 2),
                last_logged_at: date(2026, 6, 2).and_hms_opt(8, 0, 0).unwrap().and_utc(),
            });
        }
        {
            let mut names = fixture.meal_repo.names.lock().unwrap();
            names.push(MealSearchFields {
                id: meal_id(2),
                name: MealName::new("Chicken Meal").unwrap(),
            });
        }
        {
            let mut meals = fixture.meal_repo.meals.lock().unwrap();
            meals.push(meal_with_components(
                2,
                actor,
                "Chicken Meal",
                Some(100),
                &[100],
            ));
        }
        {
            let mut logs = fixture.food_log_repo.latest_logs.lock().unwrap();
            logs.push(log_for_item(
                actor,
                FoodLogItemRef::Product(product_id(1)),
                date(2026, 6, 1),
                100,
            ));
        }
        fixture
            .catalog
            .summaries
            .lock()
            .unwrap()
            .push(product_with_kcal(1, 100));

        let result = fixture
            .service
            .search(actor, "chicken", ItemSearchScope::History, 0, 10)
            .await
            .unwrap();

        assert_eq!(result.items.len(), 2);
        let product = result
            .items
            .iter()
            .find(|entry| product_entry_id(entry) == Some(uuid(1)))
            .expect("product entry missing");
        let last_used = product.last_used.as_ref().expect("last_used missing");
        assert_eq!(last_used.log_date, date(2026, 6, 1));
        assert_eq!(last_used.quantity_amount, Amount::from(100));
        assert_eq!(last_used.quantity_unit, UnitCode("g".into()));
        let meal = meal_entry(&result, 2);
        assert!(meal.last_used.is_none());

        assert_eq!(
            fixture.food_log_repo.latest_items.lock().unwrap().clone(),
            vec![vec![
                FoodLogItemRef::Meal(meal_id(2)),
                FoodLogItemRef::Product(product_id(1)),
            ]]
        );

        // Non-history scopes never ask for last-used data.
        let latest_calls = fixture.food_log_repo.latest_items.lock().unwrap().len();
        let all_result = fixture
            .service
            .search(actor, "chicken", ItemSearchScope::All, 0, 10)
            .await
            .unwrap();
        assert!(
            all_result
                .items
                .iter()
                .all(|entry| entry.last_used.is_none())
        );
        assert_eq!(
            fixture.food_log_repo.latest_items.lock().unwrap().len(),
            latest_calls
        );
    }

    #[tokio::test]
    async fn search_history_joins_meal_recency_with_names_and_drops_non_matches() {
        let fixture = fixture();
        let actor = Uuid::new_v4();
        {
            let mut names = fixture.meal_repo.names.lock().unwrap();
            names.push(MealSearchFields {
                id: meal_id(1),
                name: MealName::new("Chicken Rice Bowl").unwrap(),
            });
            names.push(MealSearchFields {
                id: meal_id(2),
                name: MealName::new("Banana Bread").unwrap(),
            });
        }
        {
            let mut meals = fixture.meal_repo.meals.lock().unwrap();
            meals.push(meal_with_components(
                1,
                actor,
                "Chicken Rice Bowl",
                Some(100),
                &[100],
            ));
            meals.push(meal_with_components(
                2,
                actor,
                "Banana Bread",
                Some(100),
                &[100],
            ));
        }
        {
            let mut recency = fixture.food_log_repo.meal_recency.lock().unwrap();
            for id in [1, 2] {
                recency.push(MealLogRecency {
                    meal_id: meal_id(id),
                    last_log_date: date(2026, 6, id as u32),
                    last_logged_at: date(2026, 6, id as u32)
                        .and_hms_opt(8, 0, 0)
                        .unwrap()
                        .and_utc(),
                });
            }
        }
        fixture
            .food_log_repo
            .latest_logs
            .lock()
            .unwrap()
            .push(log_for_item(
                actor,
                FoodLogItemRef::Meal(meal_id(1)),
                date(2026, 6, 1),
                100,
            ));

        let result = fixture
            .service
            .search(actor, "chicken", ItemSearchScope::History, 0, 10)
            .await
            .unwrap();
        assert_eq!(result.items.len(), 1);
        assert_eq!(
            meal_entry(&result, 1).last_used.as_ref().unwrap().log_date,
            date(2026, 6, 1)
        );

        // Include filter drops meals entirely, even in History.
        fixture
            .catalog
            .ranked_history
            .lock()
            .unwrap()
            .push(history_product_rank(9, "Dairy Product", date(2026, 6, 5)));
        fixture
            .catalog
            .summaries
            .lock()
            .unwrap()
            .push(product_with_kcal(9, 100));
        let recency_calls = fixture.food_log_repo.recency_calls.load(Ordering::SeqCst);
        let filtered = fixture
            .service
            .search(actor, "category:dairy", ItemSearchScope::History, 0, 10)
            .await
            .unwrap();
        assert!(
            filtered
                .items
                .iter()
                .all(|entry| product_entry_id(entry).is_some())
        );
        assert_eq!(
            fixture.food_log_repo.recency_calls.load(Ordering::SeqCst),
            recency_calls
        );
    }

    #[tokio::test]
    async fn search_history_skips_meal_names_when_there_is_no_meal_recency() {
        let fixture = fixture();
        let actor = Uuid::new_v4();
        fixture
            .catalog
            .ranked_history
            .lock()
            .unwrap()
            .push(history_product_rank(1, "Milk", date(2026, 6, 1)));
        fixture
            .catalog
            .summaries
            .lock()
            .unwrap()
            .push(product_with_kcal(1, 100));

        let result = fixture
            .service
            .search(actor, "milk", ItemSearchScope::History, 0, 10)
            .await
            .unwrap();

        assert_eq!(result.items.len(), 1);
        assert_eq!(
            fixture.meal_repo.names_calls.load(Ordering::SeqCst),
            0,
            "no meal recency means meal names must not be loaded"
        );
    }

    #[tokio::test]
    async fn search_all_empty_text_with_include_filter_keeps_products_and_drops_meals() {
        let fixture = fixture();
        let actor = Uuid::new_v4();
        fixture
            .catalog
            .ranked_products
            .lock()
            .unwrap()
            .push(product_rank(1, "Milk"));
        fixture
            .catalog
            .summaries
            .lock()
            .unwrap()
            .push(product_with_kcal(1, 100));
        fixture
            .meal_repo
            .names
            .lock()
            .unwrap()
            .push(MealSearchFields {
                id: meal_id(1),
                name: MealName::new("Milk Meal").unwrap(),
            });

        let result = fixture
            .service
            .search(actor, "category:dairy", ItemSearchScope::All, 0, 10)
            .await
            .unwrap();

        assert_eq!(result.items.len(), 1);
        assert_eq!(product_entry_id(&result.items[0]), Some(uuid(1)));
        assert_eq!(fixture.meal_repo.names_calls.load(Ordering::SeqCst), 0);
    }

    #[tokio::test]
    async fn search_history_with_include_filter_drops_meals_keeps_products() {
        let fixture = fixture();
        let actor = Uuid::new_v4();
        fixture
            .catalog
            .ranked_history
            .lock()
            .unwrap()
            .push(history_product_rank(1, "Milk", date(2026, 6, 1)));
        fixture
            .catalog
            .summaries
            .lock()
            .unwrap()
            .push(product_with_kcal(1, 100));
        fixture
            .food_log_repo
            .meal_recency
            .lock()
            .unwrap()
            .push(MealLogRecency {
                meal_id: meal_id(1),
                last_log_date: date(2026, 6, 2),
                last_logged_at: date(2026, 6, 2).and_hms_opt(8, 0, 0).unwrap().and_utc(),
            });
        fixture
            .food_log_repo
            .latest_logs
            .lock()
            .unwrap()
            .push(log_for_item(
                actor,
                FoodLogItemRef::Product(product_id(1)),
                date(2026, 6, 1),
                100,
            ));

        let result = fixture
            .service
            .search(actor, "category:dairy", ItemSearchScope::History, 0, 10)
            .await
            .unwrap();

        assert_eq!(result.items.len(), 1);
        assert_eq!(product_entry_id(&result.items[0]), Some(uuid(1)));
        assert!(result.items[0].last_used.is_some());
        assert_eq!(
            fixture.food_log_repo.recency_calls.load(Ordering::SeqCst),
            0
        );
        assert_eq!(fixture.food_log_repo.latest_items.lock().unwrap().len(), 1);
    }

    #[tokio::test]
    async fn search_my_foods_browse_uses_custom_ids_and_otherwise_ranks_custom() {
        let fixture = fixture();
        let actor = Uuid::new_v4();
        fixture
            .catalog
            .custom_ids
            .lock()
            .unwrap()
            .extend([product_id(2), product_id(1)]);
        fixture
            .catalog
            .summaries
            .lock()
            .unwrap()
            .extend([product_with_kcal(1, 100), product_with_kcal(2, 200)]);

        let browse = fixture
            .service
            .search(actor, "", ItemSearchScope::MyFoods, 0, 10)
            .await
            .unwrap();
        assert_eq!(
            browse
                .items
                .iter()
                .filter_map(product_entry_id)
                .collect::<Vec<_>>(),
            vec![uuid(2), uuid(1)]
        );
        assert_eq!(
            fixture
                .catalog
                .calls()
                .iter()
                .filter(|call| matches!(call, CatalogCall::ListCustomIds))
                .count(),
            1
        );
        assert_eq!(
            fixture
                .catalog
                .calls()
                .iter()
                .filter(|call| matches!(call, CatalogCall::RankProducts { .. }))
                .count(),
            0
        );

        fixture
            .catalog
            .ranked_products
            .lock()
            .unwrap()
            .push(product_rank(3, "Apple"));
        fixture
            .catalog
            .summaries
            .lock()
            .unwrap()
            .push(product_with_kcal(3, 300));

        let searched = fixture
            .service
            .search(actor, "apple", ItemSearchScope::MyFoods, 0, 10)
            .await
            .unwrap();
        assert_eq!(
            searched
                .items
                .iter()
                .filter_map(product_entry_id)
                .collect::<Vec<_>>(),
            vec![uuid(3)]
        );
        let calls = fixture.catalog.calls();
        assert_eq!(
            calls
                .iter()
                .filter(|call| matches!(call, CatalogCall::ListCustomIds))
                .count(),
            1
        );
        assert_eq!(
            calls
                .iter()
                .filter(|call| matches!(
                    call,
                    CatalogCall::RankProducts {
                        scope: CatalogSearchScope::Custom,
                        ..
                    }
                ))
                .count(),
            1
        );
        assert_eq!(fixture.meal_repo.names_calls.load(Ordering::SeqCst), 0);
        assert_eq!(fixture.food_log_repo.latest_items.lock().unwrap().len(), 0);
    }

    #[tokio::test]
    async fn search_my_meals_uses_rank_names_and_include_category_returns_empty_page() {
        let fixture = fixture();
        let actor = Uuid::new_v4();
        {
            let mut names = fixture.meal_repo.names.lock().unwrap();
            names.push(MealSearchFields {
                id: meal_id(3),
                name: MealName::new("Gamma Meal").unwrap(),
            });
            names.push(MealSearchFields {
                id: meal_id(1),
                name: MealName::new("Alpha Meal").unwrap(),
            });
            names.push(MealSearchFields {
                id: meal_id(2),
                name: MealName::new("Porridge Beta").unwrap(),
            });
        }
        {
            let mut meals = fixture.meal_repo.meals.lock().unwrap();
            for id in [1, 2, 3] {
                meals.push(meal_with_components(
                    id,
                    actor,
                    &format!("Meal {id}"),
                    Some(100),
                    &[100],
                ));
            }
        }

        let browse = fixture
            .service
            .search(actor, "", ItemSearchScope::MyMeals, 0, 10)
            .await
            .unwrap();
        assert_eq!(
            browse
                .items
                .iter()
                .map(|entry| match &entry.item {
                    ItemSearchItem::Meal { meal, .. } => meal.id,
                    ItemSearchItem::Product(_) => panic!("expected meal"),
                })
                .collect::<Vec<_>>(),
            vec![meal_id(1), meal_id(3), meal_id(2)]
        );

        let searched = fixture
            .service
            .search(actor, "porridge", ItemSearchScope::MyMeals, 0, 10)
            .await
            .unwrap();
        assert_eq!(searched.items.len(), 1);
        assert_eq!(meal_entry(&searched, 2).last_used, None);

        let calls_before = fixture.catalog.calls().len();
        let names_calls_before = fixture.meal_repo.names_calls.load(Ordering::SeqCst);
        let empty = fixture
            .service
            .search(actor, "category:dairy", ItemSearchScope::MyMeals, 0, 10)
            .await
            .unwrap();
        assert!(empty.items.is_empty());
        assert_eq!(empty.next_offset, None);
        assert_eq!(fixture.catalog.calls().len(), calls_before);
        assert_eq!(
            fixture.meal_repo.names_calls.load(Ordering::SeqCst),
            names_calls_before
        );
    }

    #[tokio::test]
    async fn search_all_empty_text_without_filters_returns_empty_page_without_calls() {
        let fixture = fixture();
        let actor = Uuid::new_v4();

        for scope in [ItemSearchScope::All, ItemSearchScope::History] {
            let result = fixture
                .service
                .search(actor, "", scope, 0, 25)
                .await
                .unwrap();
            assert!(result.items.is_empty());
            assert_eq!(result.next_offset, None);
        }

        assert!(fixture.catalog.calls().is_empty());
        assert_eq!(fixture.meal_repo.names_calls.load(Ordering::SeqCst), 0);
        assert_eq!(
            fixture.food_log_repo.recency_calls.load(Ordering::SeqCst),
            0
        );
        assert!(
            fixture
                .food_log_repo
                .latest_items
                .lock()
                .unwrap()
                .is_empty()
        );
    }

    #[tokio::test]
    async fn search_skips_hydration_when_page_slice_is_empty() {
        let fixture = fixture();
        let actor = Uuid::new_v4();
        fixture
            .catalog
            .ranked_products
            .lock()
            .unwrap()
            .push(product_rank(1, "Milk"));
        fixture
            .catalog
            .summaries
            .lock()
            .unwrap()
            .push(product_with_kcal(1, 100));

        let result = fixture
            .service
            .search(actor, "milk", ItemSearchScope::All, 200, 25)
            .await
            .unwrap();

        assert!(result.items.is_empty());
        assert_eq!(result.next_offset, None);
        let calls = fixture.catalog.calls();
        assert!(
            calls
                .iter()
                .all(|call| matches!(call, CatalogCall::RankProducts { .. }))
        );
        assert_eq!(fixture.meal_repo.requested_ids.lock().unwrap().len(), 0);
        assert!(
            fixture
                .food_log_repo
                .latest_items
                .lock()
                .unwrap()
                .is_empty()
        );
    }
}
