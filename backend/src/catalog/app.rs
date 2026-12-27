use std::collections::HashMap;
use std::sync::Arc;

#[cfg(test)]
use crate::shared::amount::Amount;
use async_trait::async_trait;
use chrono::{DateTime, Utc};
use uuid::Uuid;

#[cfg(test)]
use crate::catalog::domain::search_ranking::{CategoryCount, ProductSearchFields};
use crate::catalog::domain::search_ranking::{
    HistorySearchCandidate, PRODUCT_SEARCH_LIMIT, SearchRank, SearchRecency,
    order_by_normalized_name, rank_catalog_candidates, rank_catalog_scored,
    rank_category_suggestions, rank_history_candidates, rank_history_scored,
};
use crate::catalog::domain::units::UnitConverter;
use crate::catalog::domain::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BarcodeLookupOrigin {
    Local,
    OpenFoodFacts,
}

#[derive(Debug, Clone)]
pub struct BarcodeLookupResult {
    pub product: Product,
    pub origin: BarcodeLookupOrigin,
}

/// Narrow application-level access to products for downstream nutrition use cases.
///
/// Callers receive only products that the authenticated actor may view; persistence
/// details remain entirely inside the catalog application service.
#[async_trait]
pub trait CatalogReadPort: Send + Sync {
    async fn resolve_products(
        &self,
        actor_id: Uuid,
        ids: &[ProductId],
    ) -> Result<Vec<(ProductId, Product)>, CatalogError>;
}

/// App-level search access for other bounded contexts (journal item search).
/// Callers never see ProductRepo.
#[async_trait]
pub trait CatalogSearchPort: Send + Sync {
    async fn rank_products(
        &self,
        actor_id: Uuid,
        spec: &ProductSearchSpec,
        scope: CatalogSearchScope,
    ) -> Result<Vec<(ProductId, SearchRank)>, CatalogError>;
    async fn rank_history(
        &self,
        actor_id: Uuid,
        spec: &ProductSearchSpec,
    ) -> Result<Vec<(ProductId, SearchRank, SearchRecency)>, CatalogError>;
    /// Custom foods ordered by (normalized name, id). Used for empty-text browse.
    async fn list_custom_ids_by_name(&self, actor_id: Uuid)
    -> Result<Vec<ProductId>, CatalogError>;
    /// Search-summary hydration, returned in the order of `ids`; missing ids are dropped with warn!.
    async fn find_search_summaries(
        &self,
        actor_id: Uuid,
        ids: &[ProductId],
    ) -> Result<Vec<Product>, CatalogError>;
    /// Lenient full read: the visible subset of `ids` (missing/deleted omitted).
    async fn list_visible_products(
        &self,
        actor_id: Uuid,
        ids: &[ProductId],
    ) -> Result<Vec<(ProductId, Product)>, CatalogError>;
}

/// Application-level write access for replacing external catalog aggregates.
///
/// This boundary owns the invariants that must hold before persistence receives
/// a batch, allowing callers outside the catalog context to avoid depending on a
/// repository directly.
#[async_trait]
pub trait ExternalProductWritePort: Send + Sync {
    async fn upsert_external_many(
        &self,
        products: Vec<Product>,
    ) -> Result<ProductUpsertResult, CatalogError>;
}

/// Application-level access to the nutrient definitions used to construct
/// validated product aggregates outside the catalog context.
#[async_trait]
pub trait NutrientCatalogReadPort: Send + Sync {
    async fn nutrient_catalog(&self) -> Result<NutrientCatalog, CatalogError>;
}

#[derive(Clone)]
pub struct CatalogService {
    product_repo: Arc<dyn ProductRepo>,
    nutrient_repo: Arc<dyn NutrientRepo>,
    unit_repo: Arc<dyn UnitRepo>,
    unit_converter: Arc<UnitConverter>,
    external_catalog: Arc<dyn ExternalProductCatalog>,
    product_history: Arc<dyn ProductLogHistory>,
    policy: CatalogPolicy,
}

impl CatalogService {
    pub fn new(
        product_repo: Arc<dyn ProductRepo>,
        nutrient_repo: Arc<dyn NutrientRepo>,
        unit_repo: Arc<dyn UnitRepo>,
        unit_converter: Arc<UnitConverter>,
        external_catalog: Arc<dyn ExternalProductCatalog>,
        product_history: Arc<dyn ProductLogHistory>,
    ) -> Self {
        Self {
            product_repo,
            nutrient_repo,
            unit_repo,
            unit_converter,
            external_catalog,
            product_history,
            policy: CatalogPolicy,
        }
    }

    /// History candidates: products the user logged (recency from the journal
    /// port), filtered by the spec's category filters and non-deleted.
    async fn history_candidates(
        &self,
        spec: &ProductSearchSpec,
        actor_id: Uuid,
    ) -> Result<Vec<HistorySearchCandidate>, CatalogError> {
        let recency = self.product_history.list_product_recency(actor_id).await?;
        if recency.is_empty() {
            return Ok(Vec::new());
        }
        let ids: Vec<ProductId> = recency.iter().map(|(id, _)| *id).collect();
        let recency_by_id: HashMap<ProductId, SearchRecency> = recency.into_iter().collect();
        let rows = self
            .product_repo
            .list_search_candidates_by_ids(spec, &ids)
            .await?;
        Ok(rows
            .into_iter()
            .filter_map(|(fields, categories)| {
                let recency = recency_by_id.get(&fields.id()).copied()?;
                Some(HistorySearchCandidate::new(fields, categories, recency))
            })
            .collect())
    }

    pub async fn search(
        &self,
        actor_id: Uuid,
        spec: ProductSearchSpec,
        scope: ProductSearchScope,
    ) -> Result<Vec<Product>, CatalogError> {
        let ids = match scope.catalog_scope() {
            Some(catalog_scope) => {
                let candidates = self
                    .product_repo
                    .search_catalog_candidates(&spec, catalog_scope)
                    .await?;
                rank_catalog_candidates(&spec.text, candidates, PRODUCT_SEARCH_LIMIT)
            }
            None => {
                let candidates = self.history_candidates(&spec, actor_id).await?;
                rank_history_candidates(&spec.text, candidates, PRODUCT_SEARCH_LIMIT)
            }
        };
        self.load_search_summaries_ordered(&ids).await
    }

    async fn load_search_summaries_ordered(
        &self,
        ids: &[ProductId],
    ) -> Result<Vec<Product>, CatalogError> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        let products = self.product_repo.find_search_summaries(ids).await?;
        if products.len() != ids.len() {
            tracing::warn!(
                requested = ids.len(),
                found = products.len(),
                "search summary hydration returned a partial result"
            );
        }
        Ok(order_products_by_ids(products, ids))
    }

    pub async fn list_categories(
        &self,
        _actor_id: Uuid,
        query: &str,
        limit: i64,
    ) -> Result<Vec<CategorySuggestion>, CatalogError> {
        let counts = self.product_repo.category_counts().await?;
        Ok(rank_category_suggestions(
            query,
            counts,
            category_limit(limit),
        ))
    }

    pub async fn list_custom_foods(&self, actor_id: Uuid) -> Result<Vec<Product>, CatalogError> {
        let products = self.product_repo.list_custom_foods().await?;
        for product in &products {
            self.policy.authorize_view(actor_id, product)?;
        }
        Ok(products)
    }

    pub async fn find_by_barcode(
        &self,
        actor_id: Uuid,
        barcode: &str,
    ) -> Result<Option<BarcodeLookupResult>, CatalogError> {
        let barcode = barcode.trim();
        if let Some(product) = self
            .product_repo
            .find_by_barcode(barcode, Some(actor_id))
            .await?
        {
            return Ok(Some(BarcodeLookupResult {
                product,
                origin: BarcodeLookupOrigin::Local,
            }));
        }

        Barcode::new(barcode)?;
        tracing::info!(
            barcode,
            "barcode not found locally; querying Open Food Facts"
        );
        let external_result = self.external_catalog.find_by_barcode(barcode).await;
        let Some(input) = (match external_result {
            Ok(input) => input,
            Err(error) => {
                tracing::warn!(
                    barcode,
                    result = "error",
                    error = %error,
                    "Open Food Facts lookup completed"
                );
                return Err(error);
            }
        }) else {
            tracing::info!(
                barcode,
                result = "not_found",
                "Open Food Facts lookup completed"
            );
            return Ok(None);
        };
        let nutrient_catalog = self.load_nutrient_catalog().await?;
        let product = Product::new_external(ExternalSource::Off, input, &nutrient_catalog)
            .map_err(|_| CatalogError::ExternalInvalidResponse)?;

        // CalCo is a small homelab deployment, so a plain create is intentional.
        // Concurrent first scans could race on (source, source_id); if that becomes
        // realistic, replace this with an atomic create-or-load repository operation.
        self.product_repo.create(&product).await?;
        tracing::info!(
            barcode,
            product_id = %product.id.0,
            result = "imported",
            "Open Food Facts lookup completed"
        );
        Ok(Some(BarcodeLookupResult {
            product,
            origin: BarcodeLookupOrigin::OpenFoodFacts,
        }))
    }

    pub async fn get_product(
        &self,
        actor_id: Uuid,
        id: ProductId,
    ) -> Result<Product, CatalogError> {
        let product = self
            .product_repo
            .find_by_id(id)
            .await?
            .ok_or_else(|| CatalogError::NotFound(format!("product {} not found", id.0)))?;
        self.policy.authorize_view(actor_id, &product)?;
        Ok(product)
    }

    pub async fn create_custom_food(
        &self,
        actor_id: Uuid,
        input: CustomProductBuilder,
    ) -> Result<Product, CatalogError> {
        let nutrient_catalog = self.load_nutrient_catalog().await?;
        let product = Product::new_custom(actor_id, input, &nutrient_catalog)?;
        self.product_repo.create(&product).await?;
        Ok(product)
    }

    pub async fn validate_custom_food_draft(
        &self,
        input: CustomProductBuilder,
    ) -> Result<(), CatalogError> {
        let nutrient_catalog = self.load_nutrient_catalog().await?;
        Product::validate_custom_draft(input, &nutrient_catalog)
    }

    pub async fn update_custom_food(
        &self,
        actor_id: Uuid,
        id: ProductId,
        input: CustomProductBuilder,
        expected_updated_at: Option<DateTime<Utc>>,
    ) -> Result<Product, CatalogError> {
        let existing = self.get_product(actor_id, id).await?;
        self.policy.authorize_mutation(actor_id, &existing)?;
        if expected_updated_at.is_some_and(|expected| expected != existing.updated_at) {
            return Err(CatalogError::Conflict(
                "this food has changed since it was read".into(),
            ));
        }
        let nutrient_catalog = self.load_nutrient_catalog().await?;
        let updated = existing.update_custom(input, &nutrient_catalog)?;
        self.product_repo
            .update(&updated, expected_updated_at.map(|_| &existing))
            .await?;
        Ok(updated)
    }

    pub async fn delete_custom_food(
        &self,
        actor_id: Uuid,
        id: ProductId,
    ) -> Result<(), CatalogError> {
        let product = self.get_product(actor_id, id).await?;
        self.policy.authorize_mutation(actor_id, &product)?;
        self.product_repo.delete(id).await
    }

    pub async fn list_nutrients(&self) -> Result<Vec<Nutrient>, CatalogError> {
        self.nutrient_repo.list_all().await
    }

    pub async fn get_nutrient(&self, code: &str) -> Result<Option<Nutrient>, CatalogError> {
        self.nutrient_repo.find_by_code(code).await
    }

    pub async fn list_units(&self) -> Result<Vec<(UnitCode, String, String)>, CatalogError> {
        self.unit_repo.list_all().await
    }

    pub fn required_custom_food_nutrient_codes(&self) -> Vec<String> {
        REQUIRED_CUSTOM_FOOD_NUTRIENT_CODES
            .iter()
            .map(|code| (*code).to_owned())
            .collect()
    }

    pub async fn allowed_units(
        &self,
        product: &Product,
    ) -> Result<Vec<(UnitCode, String, String)>, CatalogError> {
        let all_units = self.unit_repo.list_all().await?;
        let allowed = product.allowed_unit_codes(&self.unit_converter);
        Ok(all_units
            .into_iter()
            .filter(|(code, _, _)| allowed.contains(&code.0))
            .collect())
    }

    pub fn filter_allowed_units(
        &self,
        product: &Product,
        all_units: &[(UnitCode, String, String)],
    ) -> Vec<(UnitCode, String, String)> {
        let allowed = product.allowed_unit_codes(&self.unit_converter);
        all_units
            .iter()
            .filter(|(code, _, _)| allowed.contains(&code.0))
            .cloned()
            .collect()
    }

    async fn load_nutrient_catalog(&self) -> Result<NutrientCatalog, CatalogError> {
        Ok(self.nutrient_repo.list_all().await?.into_iter().collect())
    }
}

fn order_products_by_ids(products: Vec<Product>, ids: &[ProductId]) -> Vec<Product> {
    let mut products_by_id: HashMap<ProductId, Product> = products
        .into_iter()
        .map(|product| (product.id, product))
        .collect();
    ids.iter()
        .filter_map(|id| products_by_id.remove(id))
        .collect()
}

/// Category suggestions are capped at 50. The HTTP handler separately clamps
/// to `1..=50`; the service allows `0` so non-HTTP callers can request none.
fn category_limit(limit: i64) -> usize {
    usize::try_from(limit.clamp(0, 50)).unwrap_or_default()
}

#[async_trait]
impl ExternalProductWritePort for CatalogService {
    async fn upsert_external_many(
        &self,
        products: Vec<Product>,
    ) -> Result<ProductUpsertResult, CatalogError> {
        let batch = ExternalProductBatch::new(products)?;
        self.product_repo.upsert_external_many(&batch).await
    }
}

#[async_trait]
impl NutrientCatalogReadPort for CatalogService {
    async fn nutrient_catalog(&self) -> Result<NutrientCatalog, CatalogError> {
        self.load_nutrient_catalog().await
    }
}

#[async_trait]
impl CatalogReadPort for CatalogService {
    async fn resolve_products(
        &self,
        actor_id: Uuid,
        ids: &[ProductId],
    ) -> Result<Vec<(ProductId, Product)>, CatalogError> {
        let mut products = Vec::with_capacity(ids.len());
        for id in ids {
            products.push((*id, self.get_product(actor_id, *id).await?));
        }
        Ok(products)
    }
}

#[async_trait]
impl CatalogSearchPort for CatalogService {
    async fn rank_products(
        &self,
        _actor_id: Uuid,
        spec: &ProductSearchSpec,
        scope: CatalogSearchScope,
    ) -> Result<Vec<(ProductId, SearchRank)>, CatalogError> {
        let candidates = self
            .product_repo
            .search_catalog_candidates(spec, scope)
            .await?;
        Ok(rank_catalog_scored(&spec.text, candidates))
    }

    async fn rank_history(
        &self,
        actor_id: Uuid,
        spec: &ProductSearchSpec,
    ) -> Result<Vec<(ProductId, SearchRank, SearchRecency)>, CatalogError> {
        let candidates = self.history_candidates(spec, actor_id).await?;
        Ok(rank_history_scored(&spec.text, candidates))
    }

    async fn list_custom_ids_by_name(
        &self,
        _actor_id: Uuid,
    ) -> Result<Vec<ProductId>, CatalogError> {
        let spec = ProductSearchSpec::parse("");
        let candidates = self
            .product_repo
            .search_catalog_candidates(&spec, CatalogSearchScope::Custom)
            .await?;
        Ok(order_by_normalized_name(candidates))
    }

    async fn find_search_summaries(
        &self,
        _actor_id: Uuid,
        ids: &[ProductId],
    ) -> Result<Vec<Product>, CatalogError> {
        self.load_search_summaries_ordered(ids).await
    }

    async fn list_visible_products(
        &self,
        actor_id: Uuid,
        ids: &[ProductId],
    ) -> Result<Vec<(ProductId, Product)>, CatalogError> {
        let products = self.product_repo.list_by_ids(ids).await?;
        Ok(products
            .into_iter()
            .filter(|product| self.policy.authorize_view(actor_id, product).is_ok())
            .map(|product| (product.id, product))
            .collect())
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashSet;
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicUsize, Ordering};

    use super::*;

    struct MockProductRepo {
        found: Option<Product>,
        created: Mutex<Vec<Product>>,
        upserted: Mutex<Vec<Product>>,
        products: Vec<Product>,
        catalog_candidates: Vec<ProductSearchFields>,
        search_candidates: Vec<(ProductSearchFields, Vec<Category>)>,
        search_candidate_calls: AtomicUsize,
    }

    #[async_trait]
    impl ProductRepo for MockProductRepo {
        async fn search_catalog_candidates(
            &self,
            _spec: &ProductSearchSpec,
            _scope: CatalogSearchScope,
        ) -> Result<Vec<ProductSearchFields>, CatalogError> {
            Ok(self.catalog_candidates.clone())
        }

        async fn list_search_candidates_by_ids(
            &self,
            _spec: &ProductSearchSpec,
            _ids: &[ProductId],
        ) -> Result<Vec<(ProductSearchFields, Vec<Category>)>, CatalogError> {
            self.search_candidate_calls.fetch_add(1, Ordering::Relaxed);
            Ok(self.search_candidates.clone())
        }

        async fn category_counts(&self) -> Result<Vec<CategoryCount>, CatalogError> {
            Ok(vec![])
        }

        async fn find_search_summaries(
            &self,
            ids: &[ProductId],
        ) -> Result<Vec<Product>, CatalogError> {
            Ok(self
                .products
                .iter()
                .filter(|product| ids.contains(&product.id))
                .cloned()
                .collect())
        }

        async fn find_by_id(&self, _id: ProductId) -> Result<Option<Product>, CatalogError> {
            Ok(None)
        }

        async fn existing_ids(
            &self,
            _ids: &[ProductId],
        ) -> Result<HashSet<ProductId>, CatalogError> {
            Ok(HashSet::new())
        }

        async fn find_by_barcode(
            &self,
            _barcode: &str,
            _user_id: Option<Uuid>,
        ) -> Result<Option<Product>, CatalogError> {
            Ok(self.found.clone())
        }

        async fn list_custom_foods(&self) -> Result<Vec<Product>, CatalogError> {
            Ok(vec![])
        }

        async fn list_by_ids(&self, ids: &[ProductId]) -> Result<Vec<Product>, CatalogError> {
            Ok(self
                .products
                .iter()
                .filter(|product| ids.contains(&product.id))
                .cloned()
                .collect())
        }

        async fn create(&self, product: &Product) -> Result<(), CatalogError> {
            self.created.lock().unwrap().push(product.clone());
            Ok(())
        }

        async fn upsert_external_many(
            &self,
            batch: &ExternalProductBatch,
        ) -> Result<ProductUpsertResult, CatalogError> {
            self.upserted
                .lock()
                .unwrap()
                .extend(batch.products().iter().cloned());
            Ok(ProductUpsertResult {
                created: batch.products().len() as i64,
                ..ProductUpsertResult::default()
            })
        }

        async fn update(
            &self,
            _product: &Product,
            _replacing: Option<&Product>,
        ) -> Result<(), CatalogError> {
            Ok(())
        }

        async fn delete(&self, _id: ProductId) -> Result<(), CatalogError> {
            Ok(())
        }
    }

    struct MockNutrientRepo;

    #[async_trait]
    impl NutrientRepo for MockNutrientRepo {
        async fn list_all(&self) -> Result<Vec<Nutrient>, CatalogError> {
            Ok(vec![Nutrient {
                code: NutrientCode("PROTEIN_G".into()),
                name: "Protein".into(),
                unit: UnitCode("g".into()),
                category: "macro".into(),
            }])
        }

        async fn find_by_code(&self, _code: &str) -> Result<Option<Nutrient>, CatalogError> {
            Ok(None)
        }
    }

    struct MockUnitRepo;

    #[async_trait]
    impl UnitRepo for MockUnitRepo {
        async fn list_all(&self) -> Result<Vec<(UnitCode, String, String)>, CatalogError> {
            Ok(vec![])
        }

        async fn list_mass_factors(&self) -> Result<Vec<(String, Amount)>, CatalogError> {
            Ok(vec![])
        }
    }

    struct MockExternalCatalog {
        product: Option<ExternalProductBuilder>,
        calls: AtomicUsize,
    }

    #[async_trait]
    impl ExternalProductCatalog for MockExternalCatalog {
        async fn find_by_barcode(
            &self,
            _barcode: &str,
        ) -> Result<Option<ExternalProductBuilder>, CatalogError> {
            self.calls.fetch_add(1, Ordering::Relaxed);
            Ok(self.product.clone())
        }
    }

    #[derive(Default)]
    struct MockProductLogHistory {
        recency: Vec<(ProductId, SearchRecency)>,
        calls: AtomicUsize,
    }

    #[async_trait]
    impl ProductLogHistory for MockProductLogHistory {
        async fn list_product_recency(
            &self,
            _user_id: Uuid,
        ) -> Result<Vec<(ProductId, SearchRecency)>, CatalogError> {
            self.calls.fetch_add(1, Ordering::Relaxed);
            Ok(self.recency.clone())
        }
    }

    fn local_product(barcode: &str) -> Product {
        Product::new_external(
            ExternalSource::Off,
            ExternalProductBuilder::new(barcode, "Stored food").barcode(Some(barcode.into())),
            &NutrientCatalog::default(),
        )
        .unwrap()
    }

    fn external_input(barcode: &str) -> ExternalProductBuilder {
        ExternalProductBuilder::new(barcode, "Fetched food")
            .barcode(Some(barcode.into()))
            .brand(Some("Brand".into()))
            .categories(vec!["snacks".into()])
            .nutrients(vec![ProductNutrientInput {
                code: "PROTEIN_G".into(),
                amount_per_100g: Amount::from(7),
                source: Some("open_food_facts".into()),
                confidence: Some("unknown".into()),
            }])
    }

    fn service(
        product_repo: Arc<MockProductRepo>,
        external: Arc<MockExternalCatalog>,
    ) -> CatalogService {
        service_with_history(
            product_repo,
            external,
            Arc::new(MockProductLogHistory::default()),
        )
    }

    fn service_with_history(
        product_repo: Arc<MockProductRepo>,
        external: Arc<MockExternalCatalog>,
        product_history: Arc<MockProductLogHistory>,
    ) -> CatalogService {
        CatalogService::new(
            product_repo,
            Arc::new(MockNutrientRepo),
            Arc::new(MockUnitRepo),
            Arc::new(UnitConverter::from_entries([])),
            external,
            product_history,
        )
    }

    #[tokio::test]
    async fn barcode_lookup_returns_local_product_without_calling_off() {
        let repo = Arc::new(MockProductRepo {
            found: Some(local_product("3017620422003")),
            created: Mutex::new(vec![]),
            upserted: Mutex::new(vec![]),
            products: vec![],
            catalog_candidates: vec![],
            search_candidates: vec![],
            search_candidate_calls: AtomicUsize::new(0),
        });
        let external = Arc::new(MockExternalCatalog {
            product: Some(external_input("3017620422003")),
            calls: AtomicUsize::new(0),
        });

        let product = service(repo.clone(), external.clone())
            .find_by_barcode(Uuid::new_v4(), "3017620422003")
            .await
            .unwrap()
            .unwrap();

        assert_eq!(product.product.name.as_str(), "Stored food");
        assert_eq!(product.origin, BarcodeLookupOrigin::Local);
        assert_eq!(external.calls.load(Ordering::Relaxed), 0);
        assert!(repo.created.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn barcode_lookup_fetches_creates_and_returns_off_product_on_miss() {
        let repo = Arc::new(MockProductRepo {
            found: None,
            created: Mutex::new(vec![]),
            upserted: Mutex::new(vec![]),
            products: vec![],
            catalog_candidates: vec![],
            search_candidates: vec![],
            search_candidate_calls: AtomicUsize::new(0),
        });
        let external = Arc::new(MockExternalCatalog {
            product: Some(external_input("3017620422003")),
            calls: AtomicUsize::new(0),
        });

        let product = service(repo.clone(), external.clone())
            .find_by_barcode(Uuid::new_v4(), "3017620422003")
            .await
            .unwrap()
            .unwrap();

        assert!(matches!(
            product.product.origin,
            ProductOrigin::External {
                source: ExternalSource::Off,
                ..
            }
        ));
        assert_eq!(product.product.name.as_str(), "Fetched food");
        assert_eq!(product.origin, BarcodeLookupOrigin::OpenFoodFacts);
        assert_eq!(external.calls.load(Ordering::Relaxed), 1);
        assert_eq!(repo.created.lock().unwrap().len(), 1);
    }

    #[tokio::test]
    async fn barcode_lookup_returns_none_when_off_has_no_product() {
        let repo = Arc::new(MockProductRepo {
            found: None,
            created: Mutex::new(vec![]),
            upserted: Mutex::new(vec![]),
            products: vec![],
            catalog_candidates: vec![],
            search_candidates: vec![],
            search_candidate_calls: AtomicUsize::new(0),
        });
        let external = Arc::new(MockExternalCatalog {
            product: None,
            calls: AtomicUsize::new(0),
        });

        let product = service(repo.clone(), external.clone())
            .find_by_barcode(Uuid::new_v4(), "9999999999999")
            .await
            .unwrap();

        assert!(product.is_none());
        assert_eq!(external.calls.load(Ordering::Relaxed), 1);
        assert!(repo.created.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn invalid_uncached_barcode_does_not_call_off() {
        let repo = Arc::new(MockProductRepo {
            found: None,
            created: Mutex::new(vec![]),
            upserted: Mutex::new(vec![]),
            products: vec![],
            catalog_candidates: vec![],
            search_candidates: vec![],
            search_candidate_calls: AtomicUsize::new(0),
        });
        let external = Arc::new(MockExternalCatalog {
            product: None,
            calls: AtomicUsize::new(0),
        });

        let result = service(repo, external.clone())
            .find_by_barcode(Uuid::new_v4(), "not-a-barcode")
            .await;

        assert!(matches!(result, Err(CatalogError::Validation(_))));
        assert_eq!(external.calls.load(Ordering::Relaxed), 0);
    }

    #[tokio::test]
    async fn list_custom_ids_by_name_orders_a_to_z_even_for_barcoded_food() {
        let repo = Arc::new(MockProductRepo {
            found: None,
            created: Mutex::new(vec![]),
            upserted: Mutex::new(vec![]),
            products: vec![],
            catalog_candidates: vec![
                ProductSearchFields::new(
                    ProductId::new(),
                    ProductName::new("Zucchini Bar").unwrap(),
                    None,
                    Some("12345".into()),
                ),
                ProductSearchFields::new(
                    ProductId::new(),
                    ProductName::new("Apple Crumble").unwrap(),
                    None,
                    None,
                ),
            ],
            search_candidates: vec![],
            search_candidate_calls: AtomicUsize::new(0),
        });
        let zucchini = repo.catalog_candidates[0].id();
        let apple = repo.catalog_candidates[1].id();
        let external = Arc::new(MockExternalCatalog {
            product: None,
            calls: AtomicUsize::new(0),
        });

        let ids = service(repo, external)
            .list_custom_ids_by_name(Uuid::new_v4())
            .await
            .unwrap();

        assert_eq!(ids, vec![apple, zucchini]);
    }

    #[tokio::test]
    async fn list_visible_products_returns_subset_when_one_id_is_missing() {
        let first = local_product("1111");
        let second = local_product("2222");
        let missing = ProductId::new();
        let repo = Arc::new(MockProductRepo {
            found: None,
            created: Mutex::new(vec![]),
            upserted: Mutex::new(vec![]),
            products: vec![first.clone(), second.clone()],
            catalog_candidates: vec![],
            search_candidates: vec![],
            search_candidate_calls: AtomicUsize::new(0),
        });
        let external = Arc::new(MockExternalCatalog {
            product: None,
            calls: AtomicUsize::new(0),
        });

        let visible = service(repo, external)
            .list_visible_products(Uuid::new_v4(), &[second.id, missing, first.id])
            .await
            .unwrap();

        assert_eq!(visible.len(), 2);
        for (id, product) in &visible {
            assert_eq!(*id, product.id);
        }
        assert!(visible.iter().any(|(id, _)| *id == first.id));
        assert!(visible.iter().any(|(id, _)| *id == second.id));
        assert!(visible.iter().all(|(id, _)| *id != missing));
    }

    #[tokio::test]
    async fn find_search_summaries_keeps_input_order_and_drops_missing() {
        let first = local_product("1111");
        let second = local_product("2222");
        let missing = ProductId::new();
        let repo = Arc::new(MockProductRepo {
            found: None,
            created: Mutex::new(vec![]),
            upserted: Mutex::new(vec![]),
            products: vec![first.clone(), second.clone()],
            catalog_candidates: vec![],
            search_candidates: vec![],
            search_candidate_calls: AtomicUsize::new(0),
        });
        let external = Arc::new(MockExternalCatalog {
            product: None,
            calls: AtomicUsize::new(0),
        });

        let summaries = service(repo, external)
            .find_search_summaries(Uuid::new_v4(), &[second.id, missing, first.id])
            .await
            .unwrap();

        let ids: Vec<ProductId> = summaries.iter().map(|product| product.id).collect();
        assert_eq!(ids, vec![second.id, first.id]);
    }

    #[tokio::test]
    async fn history_search_with_empty_recency_does_not_query_product_repo() {
        let repo = Arc::new(MockProductRepo {
            found: None,
            created: Mutex::new(vec![]),
            upserted: Mutex::new(vec![]),
            products: vec![],
            catalog_candidates: vec![],
            search_candidates: vec![],
            search_candidate_calls: AtomicUsize::new(0),
        });
        let external = Arc::new(MockExternalCatalog {
            product: None,
            calls: AtomicUsize::new(0),
        });
        let history = Arc::new(MockProductLogHistory::default());

        let ranked = service_with_history(repo.clone(), external, history.clone())
            .rank_history(Uuid::new_v4(), &ProductSearchSpec::parse("anything"))
            .await
            .unwrap();

        assert!(ranked.is_empty());
        assert_eq!(
            repo.search_candidate_calls.load(Ordering::Relaxed),
            0,
            "empty recency must short-circuit before the product repo"
        );
        assert_eq!(history.calls.load(Ordering::Relaxed), 1);
    }

    #[tokio::test]
    async fn history_search_attaches_recency_and_drops_unjoined_products() {
        let a = ProductId::new();
        let b = ProductId::new();
        let c = ProductId::new();
        let date = chrono::NaiveDate::from_ymd_opt(2026, 1, 2).unwrap();
        let a_recency = SearchRecency::new(date, date.and_hms_opt(8, 0, 0).unwrap().and_utc());
        let b_recency = SearchRecency::new(date, date.and_hms_opt(9, 0, 0).unwrap().and_utc());

        let repo = Arc::new(MockProductRepo {
            found: None,
            created: Mutex::new(vec![]),
            upserted: Mutex::new(vec![]),
            products: vec![],
            catalog_candidates: vec![],
            search_candidates: vec![
                (
                    ProductSearchFields::new(a, ProductName::new("Apple").unwrap(), None, None),
                    vec![Category("fruit".into())],
                ),
                (
                    ProductSearchFields::new(c, ProductName::new("Cherry").unwrap(), None, None),
                    vec![],
                ),
            ],
            search_candidate_calls: AtomicUsize::new(0),
        });
        let external = Arc::new(MockExternalCatalog {
            product: None,
            calls: AtomicUsize::new(0),
        });
        let history = Arc::new(MockProductLogHistory {
            recency: vec![(a, a_recency), (b, b_recency)],
            calls: AtomicUsize::new(0),
        });

        let ranked = service_with_history(repo, external, history)
            .rank_history(Uuid::new_v4(), &ProductSearchSpec::parse(""))
            .await
            .unwrap();

        assert_eq!(ranked.len(), 1, "only products present in recency survive");
        assert_eq!(ranked[0].0, a);
        assert_eq!(ranked[0].2, a_recency);
    }
}
