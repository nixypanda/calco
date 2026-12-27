use crate::db::{DbPool, DbQueryBuilder, DbTimestamp, DbTransaction, QB};
pub(crate) mod children;
mod rows;
pub(crate) mod statements;
#[cfg(test)]
mod tests;

use async_trait::async_trait;
use sea_query_sqlx::SqlxBinder;
use sqlx::Row;
use std::collections::{BTreeSet, HashMap, HashSet};
use uuid::Uuid;

use crate::catalog::domain::search_ranking::{CategoryCount, ProductSearchFields};
use crate::catalog::domain::*;

use children::{
    insert_product_nutrients, insert_product_servings, normalized_sorted_categories,
    replace_product_categories, replace_product_nutrients, replace_product_servings,
};
use rows::{
    CategoryCountRow, ProductCategoryRow, ProductNutrientRow, ProductNutrientWithProductRow,
    ProductRow, ProductSearchCandidateRow, ProductServingRow, ProductServingWithProductRow,
    SearchNutrientRow, product_row_to_product, product_search_fields_from_row,
    stored_categories_to_domain,
};
use statements::{
    nutrient_ids_by_code_statement, product_categories_load_by_product_ids_statement,
    product_category_counts_statement, product_existing_ids_statement,
    product_find_by_barcode_statement, product_find_by_id_statement,
    product_find_search_summaries_by_product_ids_statement, product_insert_external_statement,
    product_insert_statement, product_list_by_ids_statement, product_list_custom_statement,
    product_nutrient_delete_by_product_id_statement, product_nutrient_load_by_product_id_statement,
    product_nutrient_load_by_product_ids_statement, product_resolve_external_ids_statement,
    product_search_candidates_by_ids_statement, product_search_catalog_candidates_statement,
    product_search_summary_nutrients_statement, product_serving_delete_by_product_id_statement,
    product_serving_load_by_product_id_statement, product_serving_load_by_product_ids_statement,
    product_soft_delete_statement, product_update_statement,
    product_update_updated_at_by_ids_statement,
};

// ─── Product Repo ────────────────────────────────────────

/// Products per upsert chunk. Bind-parameter budget (modern bundled SQLite
/// limit 32,766): the scalar bulk upsert binds
/// 10 values per product, the external insert 12, and the resolve queries
/// bind 2 per product; category writes use their own smaller batches (see
/// below). `db::sqlite_tests::upsert_bind_budget_fits_sqlite_variable_limit`
/// asserts every batch fits the SQLite runtime limit.
///
/// The scalar bulk upsert uses the CTE form
/// `WITH incoming(...) AS (VALUES ...) UPDATE ... FROM incoming`. `RETURNING` needs SQLite >= 3.35 and scalar
/// `IS DISTINCT FROM` >= 3.39.
pub(crate) const PRODUCT_UPSERT_CHUNK_SIZE: usize = 1_000;

/// Max product ids per `IN (...)` batch-load statement. `is_in` binds one
/// parameter per id, so batching keeps every statement well inside the
/// SQLite bind limit.
pub(crate) const PRODUCT_LOAD_BATCH_SIZE: usize = 500;

fn unique_product_ids(product_ids: &[Uuid]) -> Vec<Uuid> {
    let mut seen = HashSet::new();
    product_ids
        .iter()
        .copied()
        .filter(|id| seen.insert(*id))
        .collect()
}

#[derive(Clone)]
pub struct SqliteProductRepo {
    pool: DbPool,
}

impl SqliteProductRepo {
    pub fn new(pool: DbPool) -> Self {
        Self { pool }
    }

    async fn load_nutrients(&self, product_id: Uuid) -> Result<Vec<ProductNutrient>, CatalogError> {
        let (sql, values) =
            product_nutrient_load_by_product_id_statement(product_id).build_sqlx(QB);
        let rows = sqlx::query_as_with::<_, ProductNutrientRow, _>(
            sqlx::AssertSqlSafe(sql.as_str()),
            values,
        )
        .fetch_all(&self.pool)
        .await?;

        let mut nutrients: Vec<ProductNutrient> = rows
            .into_iter()
            .map(|r| {
                Ok(ProductNutrient {
                    nutrient_code: NutrientCode(r.code),
                    amount_per_100g: AmountPer100g::new(r.amount_per_100g)?,
                    unit: UnitCode(r.unit),
                    source: r.source,
                    confidence: r.confidence.and_then(|c| c.parse().ok()),
                })
            })
            .collect::<Result<Vec<_>, CatalogError>>()?;
        nutrients.sort_by(|left, right| {
            compare_nutrient_codes(&left.nutrient_code.0, &right.nutrient_code.0)
        });
        Ok(nutrients)
    }

    async fn load_servings(&self, product_id: Uuid) -> Result<Vec<ProductServing>, CatalogError> {
        let (sql, values) = product_serving_load_by_product_id_statement(product_id).build_sqlx(QB);
        let rows = sqlx::query_as_with::<_, ProductServingRow, _>(
            sqlx::AssertSqlSafe(sql.as_str()),
            values,
        )
        .fetch_all(&self.pool)
        .await?;

        Ok(rows
            .into_iter()
            .map(|r| ProductServing {
                unit: UnitCode(r.unit),
                grams_per_unit: r.grams_per_unit,
            })
            .collect())
    }

    async fn load_nutrients_for_products(
        &self,
        product_ids: &[Uuid],
    ) -> Result<HashMap<Uuid, Vec<ProductNutrient>>, CatalogError> {
        if product_ids.is_empty() {
            return Ok(HashMap::new());
        }
        let product_ids = unique_product_ids(product_ids);
        let mut rows = Vec::new();
        for chunk in product_ids.chunks(PRODUCT_LOAD_BATCH_SIZE) {
            let (sql, values) =
                product_nutrient_load_by_product_ids_statement(chunk).build_sqlx(QB);
            let chunk_rows = sqlx::query_as_with::<_, ProductNutrientWithProductRow, _>(
                sqlx::AssertSqlSafe(sql.as_str()),
                values,
            )
            .fetch_all(&self.pool)
            .await?;
            rows.extend(chunk_rows);
        }

        let mut by_product: HashMap<Uuid, Vec<ProductNutrient>> = HashMap::new();
        for r in rows {
            by_product
                .entry(r.product_id)
                .or_default()
                .push(ProductNutrient {
                    nutrient_code: NutrientCode(r.code),
                    amount_per_100g: AmountPer100g::new(r.amount_per_100g)?,
                    unit: UnitCode(r.unit),
                    source: r.source,
                    confidence: r.confidence.and_then(|c| c.parse().ok()),
                });
        }
        for nutrients in by_product.values_mut() {
            nutrients.sort_by(|left, right| {
                compare_nutrient_codes(&left.nutrient_code.0, &right.nutrient_code.0)
            });
        }
        Ok(by_product)
    }

    async fn load_servings_for_products(
        &self,
        product_ids: &[Uuid],
    ) -> Result<HashMap<Uuid, Vec<ProductServing>>, CatalogError> {
        if product_ids.is_empty() {
            return Ok(HashMap::new());
        }
        let product_ids = unique_product_ids(product_ids);
        let mut rows = Vec::new();
        for chunk in product_ids.chunks(PRODUCT_LOAD_BATCH_SIZE) {
            let (sql, values) = product_serving_load_by_product_ids_statement(chunk).build_sqlx(QB);
            let chunk_rows = sqlx::query_as_with::<_, ProductServingWithProductRow, _>(
                sqlx::AssertSqlSafe(sql.as_str()),
                values,
            )
            .fetch_all(&self.pool)
            .await?;
            rows.extend(chunk_rows);
        }
        // Each product's rows come from exactly one chunk, so its `position ASC` order holds.
        let mut by_product: HashMap<Uuid, Vec<ProductServing>> = HashMap::new();
        for r in rows {
            by_product
                .entry(r.product_id)
                .or_default()
                .push(ProductServing {
                    unit: UnitCode(r.unit),
                    grams_per_unit: r.grams_per_unit,
                });
        }
        Ok(by_product)
    }

    async fn load_summary_nutrients(
        &self,
        product_ids: &[Uuid],
    ) -> Result<HashMap<Uuid, Vec<ProductNutrient>>, CatalogError> {
        if product_ids.is_empty() {
            return Ok(HashMap::new());
        }
        let (sql, values) = product_search_summary_nutrients_statement(product_ids).build_sqlx(QB);
        let summary_rows = sqlx::query_as_with::<_, SearchNutrientRow, _>(
            sqlx::AssertSqlSafe(sql.as_str()),
            values,
        )
        .fetch_all(&self.pool)
        .await?;

        let mut by_product: HashMap<Uuid, Vec<ProductNutrient>> = HashMap::new();
        for r in summary_rows {
            by_product
                .entry(r.product_id)
                .or_default()
                .push(ProductNutrient {
                    nutrient_code: NutrientCode(r.code),
                    amount_per_100g: AmountPer100g::new(r.amount_per_100g)?,
                    unit: UnitCode(r.unit),
                    source: r.source,
                    confidence: r.confidence.and_then(|c| c.parse().ok()),
                });
        }
        for nutrients in by_product.values_mut() {
            nutrients.sort_by(|left, right| {
                compare_nutrient_codes(&left.nutrient_code.0, &right.nutrient_code.0)
            });
        }
        Ok(by_product)
    }

    /// Batch-load child-table categories for a set of products in batches
    /// of `PRODUCT_LOAD_BATCH_SIZE`, grouped by product. Each group is
    /// deduped and sorted in Rust byte order by `stored_categories_to_domain`;
    /// SQL order is not relied on for ordering.
    async fn load_categories(
        &self,
        product_ids: &[Uuid],
    ) -> Result<HashMap<Uuid, Vec<Category>>, CatalogError> {
        if product_ids.is_empty() {
            return Ok(HashMap::new());
        }
        let product_ids = unique_product_ids(product_ids);
        let mut rows = Vec::new();
        for chunk in product_ids.chunks(PRODUCT_LOAD_BATCH_SIZE) {
            let (sql, values) =
                product_categories_load_by_product_ids_statement(chunk).build_sqlx(QB);
            let chunk_rows = sqlx::query_as_with::<_, ProductCategoryRow, _>(
                sqlx::AssertSqlSafe(sql.as_str()),
                values,
            )
            .fetch_all(&self.pool)
            .await?;
            rows.extend(chunk_rows);
        }
        // Grouping is independent of SQL row order; `stored_categories_to_domain`
        // sorts each product's categories in Rust byte order.
        let mut grouped: HashMap<Uuid, Vec<String>> = HashMap::new();
        for row in rows {
            grouped
                .entry(row.product_id)
                .or_default()
                .push(row.category);
        }
        Ok(grouped
            .into_iter()
            .map(|(product_id, stored)| {
                (product_id, stored_categories_to_domain(product_id, stored))
            })
            .collect())
    }
}

#[async_trait]
impl ProductRepo for SqliteProductRepo {
    async fn search_catalog_candidates(
        &self,
        spec: &ProductSearchSpec,
        scope: CatalogSearchScope,
    ) -> Result<Vec<ProductSearchFields>, CatalogError> {
        let include: Vec<String> = spec
            .include_categories
            .iter()
            .map(|category| category.0.clone())
            .collect();
        let exclude: Vec<String> = spec
            .exclude_categories
            .iter()
            .map(|category| category.0.clone())
            .collect();
        let (sql, values) =
            product_search_catalog_candidates_statement(scope, &include, &exclude).build_sqlx(QB);
        let rows = sqlx::query_as_with::<_, ProductSearchCandidateRow, _>(
            sqlx::AssertSqlSafe(sql.as_str()),
            values,
        )
        .fetch_all(&self.pool)
        .await?;

        Ok(rows
            .into_iter()
            .filter_map(product_search_fields_from_row)
            .collect())
    }

    async fn list_search_candidates_by_ids(
        &self,
        spec: &ProductSearchSpec,
        ids: &[ProductId],
    ) -> Result<Vec<(ProductSearchFields, Vec<Category>)>, CatalogError> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        let include: Vec<String> = spec
            .include_categories
            .iter()
            .map(|category| category.0.clone())
            .collect();
        let exclude: Vec<String> = spec
            .exclude_categories
            .iter()
            .map(|category| category.0.clone())
            .collect();
        let raw: Vec<Uuid> = ids.iter().map(|product| product.0).collect();
        let raw = unique_product_ids(&raw);
        let mut rows = Vec::new();
        for chunk in raw.chunks(PRODUCT_LOAD_BATCH_SIZE) {
            let (sql, values) =
                product_search_candidates_by_ids_statement(chunk, &include, &exclude)
                    .build_sqlx(QB);
            let chunk_rows = sqlx::query_as_with::<_, ProductSearchCandidateRow, _>(
                sqlx::AssertSqlSafe(sql.as_str()),
                values,
            )
            .fetch_all(&self.pool)
            .await?;
            rows.extend(chunk_rows);
        }

        let fields: Vec<ProductSearchFields> = rows
            .into_iter()
            .filter_map(product_search_fields_from_row)
            .collect();
        let product_ids: Vec<Uuid> = fields.iter().map(|fields| fields.id().0).collect();
        let categories_by_product = self.load_categories(&product_ids).await?;

        Ok(fields
            .into_iter()
            .map(|fields| {
                let categories = categories_by_product
                    .get(&fields.id().0)
                    .cloned()
                    .unwrap_or_default();
                (fields, categories)
            })
            .collect())
    }

    async fn category_counts(&self) -> Result<Vec<CategoryCount>, CatalogError> {
        // Ranking lives in `domain/search_ranking.rs`; only storage aggregation
        // remains here.
        let (sql, values) = product_category_counts_statement().build_sqlx(QB);
        let rows = sqlx::query_as_with::<_, CategoryCountRow, _>(
            sqlx::AssertSqlSafe(sql.as_str()),
            values,
        )
        .fetch_all(&self.pool)
        .await?;

        Ok(rows
            .into_iter()
            .filter_map(|row| {
                let Some(value) = Category::new(&row.value) else {
                    tracing::warn!(
                        category = %row.value,
                        "skipping blank stored category count"
                    );
                    return None;
                };
                let Some(count) = CategoryCount::new(value, row.count) else {
                    tracing::warn!(
                        category = %row.value,
                        count = row.count,
                        "skipping category count with a negative count"
                    );
                    return None;
                };
                Some(count)
            })
            .collect())
    }

    async fn find_search_summaries(&self, ids: &[ProductId]) -> Result<Vec<Product>, CatalogError> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }

        let product_ids: Vec<Uuid> = ids.iter().map(|id| id.0).collect();
        let (sql, values) =
            product_find_search_summaries_by_product_ids_statement(product_ids.clone())
                .build_sqlx(QB);
        let rows =
            sqlx::query_as_with::<_, ProductRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_all(&self.pool)
                .await?;

        let summary_nutrients_by_product = self.load_summary_nutrients(&product_ids).await?;
        let categories_by_product = self.load_categories(&product_ids).await?;

        rows.into_iter()
            .map(|row| {
                let nutrients = summary_nutrients_by_product
                    .get(&row.id)
                    .cloned()
                    .unwrap_or_default();
                let categories = categories_by_product
                    .get(&row.id)
                    .cloned()
                    .unwrap_or_default();
                product_row_to_product(row, categories, nutrients, vec![])
            })
            .collect()
    }

    async fn find_by_id(&self, id: ProductId) -> Result<Option<Product>, CatalogError> {
        let (sql, values) = product_find_by_id_statement(id.0).build_sqlx(QB);
        let row =
            sqlx::query_as_with::<_, ProductRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_optional(&self.pool)
                .await?;

        match row {
            Some(r) => {
                let product_id = r.id;
                let categories_by_product = self.load_categories(&[product_id]).await?;
                let categories = categories_by_product
                    .get(&product_id)
                    .cloned()
                    .unwrap_or_default();
                let nutrients = self.load_nutrients(product_id).await?;
                let servings = self.load_servings(product_id).await?;
                Ok(Some(product_row_to_product(
                    r, categories, nutrients, servings,
                )?))
            }
            None => Ok(None),
        }
    }

    async fn existing_ids(&self, ids: &[ProductId]) -> Result<HashSet<ProductId>, CatalogError> {
        if ids.is_empty() {
            return Ok(HashSet::new());
        }
        let raw: Vec<Uuid> = ids.iter().map(|p| p.0).collect();
        let raw = unique_product_ids(&raw);
        let mut existing = HashSet::new();
        for chunk in raw.chunks(PRODUCT_LOAD_BATCH_SIZE) {
            let (sql, values) = product_existing_ids_statement(chunk.to_vec()).build_sqlx(QB);
            let rows: Vec<(Uuid,)> =
                sqlx::query_as_with::<_, (Uuid,), _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                    .fetch_all(&self.pool)
                    .await?;
            existing.extend(rows.into_iter().map(|(id,)| ProductId(id)));
        }
        Ok(existing)
    }

    async fn find_by_barcode(
        &self,
        barcode: &str,
        user_id: Option<Uuid>,
    ) -> Result<Option<Product>, CatalogError> {
        let (sql, values) = product_find_by_barcode_statement(barcode, user_id).build_sqlx(QB);
        let row =
            sqlx::query_as_with::<_, ProductRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_optional(&self.pool)
                .await?;

        match row {
            Some(r) => {
                let product_id = r.id;
                let categories_by_product = self.load_categories(&[product_id]).await?;
                let categories = categories_by_product
                    .get(&product_id)
                    .cloned()
                    .unwrap_or_default();
                let nutrients = self.load_nutrients(product_id).await?;
                let servings = self.load_servings(product_id).await?;
                Ok(Some(product_row_to_product(
                    r, categories, nutrients, servings,
                )?))
            }
            None => Ok(None),
        }
    }

    async fn list_custom_foods(&self) -> Result<Vec<Product>, CatalogError> {
        let (sql, values) = product_list_custom_statement().build_sqlx(QB);
        let rows =
            sqlx::query_as_with::<_, ProductRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_all(&self.pool)
                .await?;

        if rows.is_empty() {
            return Ok(Vec::new());
        }

        let product_ids: Vec<Uuid> = rows.iter().map(|r| r.id).collect();
        let nutrients_by_product = self.load_nutrients_for_products(&product_ids).await?;
        let servings_by_product = self.load_servings_for_products(&product_ids).await?;
        let categories_by_product = self.load_categories(&product_ids).await?;

        rows.into_iter()
            .map(|r| {
                let nutrients = nutrients_by_product.get(&r.id).cloned().unwrap_or_default();
                let servings = servings_by_product.get(&r.id).cloned().unwrap_or_default();
                let categories = categories_by_product
                    .get(&r.id)
                    .cloned()
                    .unwrap_or_default();
                product_row_to_product(r, categories, nutrients, servings)
            })
            .collect()
    }

    async fn list_by_ids(&self, ids: &[ProductId]) -> Result<Vec<Product>, CatalogError> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        let raw: Vec<Uuid> = ids.iter().map(|id| id.0).collect();
        let raw = unique_product_ids(&raw);
        let mut rows = Vec::new();
        for chunk in raw.chunks(PRODUCT_LOAD_BATCH_SIZE) {
            let (sql, values) = product_list_by_ids_statement(chunk).build_sqlx(QB);
            let chunk_rows =
                sqlx::query_as_with::<_, ProductRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                    .fetch_all(&self.pool)
                    .await?;
            rows.extend(chunk_rows);
        }

        if rows.is_empty() {
            return Ok(Vec::new());
        }

        let product_ids: Vec<Uuid> = rows.iter().map(|r| r.id).collect();
        let nutrients_by_product = self.load_nutrients_for_products(&product_ids).await?;
        let servings_by_product = self.load_servings_for_products(&product_ids).await?;
        let categories_by_product = self.load_categories(&product_ids).await?;

        rows.into_iter()
            .map(|r| {
                let nutrients = nutrients_by_product.get(&r.id).cloned().unwrap_or_default();
                let servings = servings_by_product.get(&r.id).cloned().unwrap_or_default();
                let categories = categories_by_product
                    .get(&r.id)
                    .cloned()
                    .unwrap_or_default();
                product_row_to_product(r, categories, nutrients, servings)
            })
            .collect()
    }

    async fn create(&self, product: &Product) -> Result<(), CatalogError> {
        let mut tx = crate::db::begin_write(&self.pool).await?;

        let (sql, values) = product_insert_statement(product).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut *tx)
            .await?;

        insert_product_nutrients(
            &mut tx,
            product.id.0,
            &product.nutrients,
            DbTimestamp::from_datetime(product.created_at),
        )
        .await?;
        insert_product_servings(
            &mut tx,
            product.id.0,
            &product.servings,
            DbTimestamp::from_datetime(product.created_at),
        )
        .await?;

        let categories = normalized_sorted_categories(&product.categories);
        replace_product_categories(&mut tx, product.id.0, &categories).await?;

        tx.commit().await?;
        Ok(())
    }

    async fn upsert_external_many(
        &self,
        batch: &ExternalProductBatch,
    ) -> Result<ProductUpsertResult, CatalogError> {
        let products = batch.products();
        if products.is_empty() {
            return Ok(ProductUpsertResult::default());
        }

        let mut tx = crate::db::begin_write(&self.pool).await?;
        // `begin_write` holds the single-writer lock via BEGIN IMMEDIATE, so
        // no table lock is needed. The column-wise scalar bulk upsert below
        // stays raw SQL in its proven form (CTE shape plus `IS DISTINCT FROM`
        // comparisons).

        let mut products: Vec<&Product> = products.iter().collect();
        products.sort_by_key(|product| {
            (
                product.origin.source_code(),
                product.origin.source_id().unwrap_or_default(),
            )
        });

        let requested_nutrient_codes: HashSet<String> = products
            .iter()
            .flat_map(|product| &product.nutrients)
            .map(|nutrient| nutrient.nutrient_code.0.clone())
            .collect();
        let requested_nutrient_codes: Vec<String> = requested_nutrient_codes.into_iter().collect();
        let nutrient_rows = if requested_nutrient_codes.is_empty() {
            Vec::new()
        } else {
            let (sql, values) =
                nutrient_ids_by_code_statement(&requested_nutrient_codes).build_sqlx(QB);
            sqlx::query_as_with::<_, (String, Uuid), _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_all(&mut *tx)
                .await?
        };
        let nutrient_ids: HashMap<String, Uuid> = nutrient_rows.into_iter().collect();
        let mut unknown_codes: Vec<&str> = requested_nutrient_codes
            .iter()
            .filter(|code| !nutrient_ids.contains_key(code.as_str()))
            .map(String::as_str)
            .collect();
        if !unknown_codes.is_empty() {
            unknown_codes.sort_unstable();
            return Err(CatalogError::Validation(format!(
                "unknown nutrient code(s): {}",
                unknown_codes.join(", ")
            )));
        }

        // One timestamp for the whole transaction, matching the old SQL
        // clock's transaction-constant semantics: every chunk update and
        // every replaced child row below is stamped with this value, so a
        // parent's `updated_at` and its children's timestamps cohere.
        // Brand-new parent rows instead keep their domain
        // created_at/updated_at from the insert above; unchanged existing
        // rows keep their stored `updated_at` (the update only fires for
        // rows the comparison deems changed).
        let transaction_timestamp = DbTimestamp::now();
        let mut result = ProductUpsertResult::default();
        for chunk in products.chunks(PRODUCT_UPSERT_CHUNK_SIZE) {
            // Stored ids are authoritative: resolve identities before the
            // insert so pre-existing products (whose category sets are
            // diffed below) can be told apart from rows this chunk
            // creates. Incoming replacement UUIDs never key category rows.
            let existing_ids = resolve_external_ids_in_tx(&mut tx, chunk).await?;
            let existing_id_set: HashSet<Uuid> = existing_ids.values().copied().collect();
            let existing_product_ids: Vec<Uuid> = existing_ids.values().copied().collect();

            let (sql, values) = product_insert_external_statement(chunk).build_sqlx(QB);
            result.created += sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .execute(&mut *tx)
                .await?
                .rows_affected() as i64;

            let existing_categories =
                load_category_strings_in_tx(&mut tx, &existing_product_ids).await?;

            // Intentionally raw SQL.
            // `WITH incoming(...) AS (VALUES ...)` + `UPDATE ... FROM incoming`
            // (SQLite rejects a column-alias list on a FROM subquery alias). Scalar columns only
            // (categories are synced from child rows below), compared
            // column-wise with IS DISTINCT FROM; RETURNING captures exactly the
            // rows that changed, so a no-op replay neither counts nor bumps
            // updated_at. Uses the hoisted transaction timestamp.
            let mut query = DbQueryBuilder::new(
                r#"WITH incoming(source, source_id, user_id, visibility, barcode, name, brand,
                                 default_quantity, default_unit, updated_at)
                   AS ("#,
            );
            query.push_values(chunk.iter().copied(), |mut row, product| {
                row.push_bind(product.origin.source_code())
                    .push_bind(product.origin.source_id().unwrap_or_default())
                    .push_bind(product.origin.owner_id())
                    .push_bind(product.visibility.as_str())
                    .push_bind(product.origin.barcode().map(|barcode| barcode.0.as_str()))
                    .push_bind(product.name.as_str())
                    .push_bind(product.brand.as_ref().map(|brand| brand.0.as_str()))
                    .push_bind(product.default_quantity)
                    .push_bind(product.default_unit.as_ref().map(|unit| unit.0.as_str()))
                    .push_bind(transaction_timestamp);
            });
            query.push(
                r#")
                   UPDATE products AS product SET
                       user_id = incoming.user_id,
                       visibility = incoming.visibility,
                       barcode = incoming.barcode,
                       name = incoming.name,
                       brand = incoming.brand,
                       default_quantity = incoming.default_quantity,
                       default_unit = incoming.default_unit,
                       deleted_at = NULL,
                       updated_at = incoming.updated_at
                   FROM incoming
                   WHERE product.source = incoming.source
                     AND product.source_id = incoming.source_id
                     AND (product.user_id IS DISTINCT FROM incoming.user_id
                       OR product.visibility IS DISTINCT FROM incoming.visibility
                       OR product.barcode IS DISTINCT FROM incoming.barcode
                       OR product.name IS DISTINCT FROM incoming.name
                       OR product.brand IS DISTINCT FROM incoming.brand
                       OR product.default_quantity IS DISTINCT FROM incoming.default_quantity
                       OR product.default_unit IS DISTINCT FROM incoming.default_unit
                       OR product.deleted_at IS NOT NULL)
                   RETURNING id"#,
            );
            let scalar_rows = query.build().fetch_all(&mut *tx).await?;
            let mut updated_ids: HashSet<Uuid> = HashSet::new();
            for row in scalar_rows {
                updated_ids.insert(row.try_get::<Uuid, _>("id")?);
            }
            // Newly inserted rows compare equal to themselves by
            // construction; keep the count strictly to pre-existing rows.
            updated_ids.retain(|id| existing_id_set.contains(id));

            let stored_ids = resolve_external_ids_in_tx(&mut tx, chunk).await?;

            // Diff each product's incoming category set against its stored
            // child rows (sorted sets, exact strings).
            let mut added_pairs: Vec<(Uuid, String)> = Vec::new();
            let mut removed_pairs: Vec<(Uuid, String)> = Vec::new();
            let mut category_changed_ids: Vec<Uuid> = Vec::new();

            for product in chunk {
                let identity = (
                    product.origin.source_code().to_owned(),
                    product.origin.source_id().unwrap_or_default().to_owned(),
                );
                let stored_id = stored_ids.get(&identity).copied().ok_or_else(|| {
                    CatalogError::Internal("external product identity missing after upsert".into())
                })?;
                let incoming = normalized_sorted_categories(&product.categories);

                if existing_id_set.contains(&stored_id) {
                    let existing: BTreeSet<String> = existing_categories
                        .get(&stored_id)
                        .cloned()
                        .unwrap_or_default()
                        .into_iter()
                        .collect();
                    let incoming_set: BTreeSet<String> = incoming.iter().cloned().collect();
                    if existing != incoming_set {
                        updated_ids.insert(stored_id);
                        for category in existing.difference(&incoming_set) {
                            removed_pairs.push((stored_id, category.clone()));
                        }
                        for category in incoming_set.difference(&existing) {
                            added_pairs.push((stored_id, category.clone()));
                        }
                        category_changed_ids.push(stored_id);
                    }
                } else {
                    for category in &incoming {
                        added_pairs.push((stored_id, category.clone()));
                    }
                }
            }

            delete_category_pairs(&mut tx, &removed_pairs).await?;
            insert_category_pairs(&mut tx, &added_pairs).await?;
            update_product_updated_at_for_ids(
                &mut tx,
                &category_changed_ids,
                transaction_timestamp,
            )
            .await?;

            result.updated += updated_ids.len() as i64;
        }

        let mut product_ids_by_source: HashMap<(String, String), Uuid> = HashMap::new();
        for chunk in products.chunks(PRODUCT_UPSERT_CHUNK_SIZE) {
            let (sql, values) = product_resolve_external_ids_statement(chunk).build_sqlx(QB);
            let rows = sqlx::query_as_with::<_, (Uuid, String, String), _>(
                sqlx::AssertSqlSafe(sql.as_str()),
                values,
            )
            .fetch_all(&mut *tx)
            .await?;
            for (id, source, source_id) in rows {
                product_ids_by_source.insert((source, source_id), id);
            }
        }

        if product_ids_by_source.len() != products.len() {
            return Err(CatalogError::Internal(
                "not every external product could be resolved after upsert".into(),
            ));
        }

        let product_ids: Vec<Uuid> = products
            .iter()
            .map(|product| {
                product_ids_by_source
                    .get(&(
                        product.origin.source_code().to_owned(),
                        product.origin.source_id().unwrap_or_default().to_owned(),
                    ))
                    .copied()
                    .ok_or_else(|| {
                        CatalogError::Internal(
                            "external product identity missing after upsert".into(),
                        )
                    })
            })
            .collect::<Result<_, _>>()?;

        result.nutrients_written = replace_product_nutrients(
            &mut tx,
            &products,
            &product_ids,
            &nutrient_ids,
            transaction_timestamp,
        )
        .await?;
        result.servings_written =
            replace_product_servings(&mut tx, &products, &product_ids, transaction_timestamp)
                .await?;

        tx.commit().await?;
        Ok(result)
    }

    async fn update(
        &self,
        product: &Product,
        replacing: Option<&Product>,
    ) -> Result<(), CatalogError> {
        let mut tx = crate::db::begin_write(&self.pool).await?;

        let (sql, values) = product_update_statement(product, replacing).build_sqlx(QB);
        let updated = sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut *tx)
            .await?
            .rows_affected();
        if updated == 0 && replacing.is_some() {
            return Err(CatalogError::Conflict(
                "this food has changed since it was read".into(),
            ));
        }

        let (sql, values) =
            product_nutrient_delete_by_product_id_statement(product.id.0).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut *tx)
            .await?;

        let (sql, values) =
            product_serving_delete_by_product_id_statement(product.id.0).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut *tx)
            .await?;

        insert_product_nutrients(
            &mut tx,
            product.id.0,
            &product.nutrients,
            DbTimestamp::from_datetime(product.updated_at),
        )
        .await?;
        insert_product_servings(
            &mut tx,
            product.id.0,
            &product.servings,
            DbTimestamp::from_datetime(product.updated_at),
        )
        .await?;

        let categories = normalized_sorted_categories(&product.categories);
        replace_product_categories(&mut tx, product.id.0, &categories).await?;

        tx.commit().await?;
        Ok(())
    }

    async fn delete(&self, id: ProductId) -> Result<(), CatalogError> {
        let (sql, values) = product_soft_delete_statement(id.0, DbTimestamp::now()).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&self.pool)
            .await?;
        Ok(())
    }
}

// ─── Upsert category-sync helpers ──────────────────────────────

/// Max (product_id, category) pairs per INSERT statement, well inside
/// the SQLite bind-parameter limit (2 binds per pair).
pub(crate) const CATEGORY_PAIR_BATCH: usize = 500;

/// Max category rows per per-product child-table INSERT statement (2 binds
/// per row: repeated product id + category).
pub(crate) const CATEGORY_INSERT_BATCH: usize = 500;

/// Max nutrient rows per product child-table INSERT statement (7 binds per
/// row).
pub(crate) const PRODUCT_NUTRIENT_INSERT_BATCH_SIZE: usize = 100;

/// Max serving rows per product child-table INSERT statement (6 binds per
/// row).
pub(crate) const PRODUCT_SERVING_INSERT_BATCH_SIZE: usize = 100;

async fn resolve_external_ids_in_tx(
    tx: &mut DbTransaction<'_>,
    chunk: &[&Product],
) -> Result<HashMap<(String, String), Uuid>, CatalogError> {
    let (sql, values) = product_resolve_external_ids_statement(chunk).build_sqlx(QB);
    let rows = sqlx::query_as_with::<_, (Uuid, String, String), _>(
        sqlx::AssertSqlSafe(sql.as_str()),
        values,
    )
    .fetch_all(&mut **tx)
    .await?;
    Ok(rows
        .into_iter()
        .map(|(id, source, source_id)| ((source, source_id), id))
        .collect())
}

async fn load_category_strings_in_tx(
    tx: &mut DbTransaction<'_>,
    product_ids: &[Uuid],
) -> Result<HashMap<Uuid, Vec<String>>, CatalogError> {
    if product_ids.is_empty() {
        return Ok(HashMap::new());
    }
    let (sql, values) =
        product_categories_load_by_product_ids_statement(product_ids).build_sqlx(QB);
    let rows =
        sqlx::query_as_with::<_, ProductCategoryRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .fetch_all(&mut **tx)
            .await?;

    let mut grouped: HashMap<Uuid, Vec<String>> = HashMap::new();
    for row in rows {
        grouped
            .entry(row.product_id)
            .or_default()
            .push(row.category);
    }
    Ok(grouped)
}

async fn insert_category_pairs(
    tx: &mut DbTransaction<'_>,
    pairs: &[(Uuid, String)],
) -> Result<(), CatalogError> {
    for batch in pairs.chunks(CATEGORY_PAIR_BATCH) {
        let mut query =
            DbQueryBuilder::new("INSERT INTO product_categories (product_id, category) ");
        query.push_values(batch.iter(), |mut row, pair| {
            row.push_bind(pair.0).push_bind(pair.1.clone());
        });
        query.build().execute(&mut **tx).await?;
    }
    Ok(())
}

/// Max categories per per-product DELETE statement (plus the product
/// id bind), well inside the SQLite bind-parameter limit.
pub(crate) const CATEGORY_DELETE_BATCH: usize = 400;

async fn delete_category_pairs(
    tx: &mut DbTransaction<'_>,
    pairs: &[(Uuid, String)],
) -> Result<(), CatalogError> {
    // No DELETE ... USING / tuple-IN: group by product, then
    // `WHERE product_id = $1 AND category IN (...)` in bounded batches.
    let mut by_product: HashMap<Uuid, Vec<String>> = HashMap::new();
    for (product_id, category) in pairs {
        by_product
            .entry(*product_id)
            .or_default()
            .push(category.clone());
    }

    for (product_id, categories) in by_product {
        for batch in categories.chunks(CATEGORY_DELETE_BATCH) {
            let mut query =
                DbQueryBuilder::new("DELETE FROM product_categories WHERE product_id = ");
            query.push_bind(product_id);
            query.push(" AND category IN (");
            for (index, category) in batch.iter().enumerate() {
                if index > 0 {
                    query.push(", ");
                }
                query.push_bind(category.clone());
            }
            query.push(")");
            query.build().execute(&mut **tx).await?;
        }
    }
    Ok(())
}

/// Max product ids per category-change `updated_at` UPDATE statement.
pub(crate) const CATEGORY_CHANGED_UPDATE_BATCH_SIZE: usize = 500;

/// Stamp `updated_at` on pre-existing products whose category set changed.
/// Rows created by the same upsert are never in `product_ids` and keep
/// their INSERT timestamps.
async fn update_product_updated_at_for_ids(
    tx: &mut DbTransaction<'_>,
    product_ids: &[Uuid],
    updated_at: DbTimestamp,
) -> Result<(), CatalogError> {
    let product_ids = unique_product_ids(product_ids);
    for batch in product_ids.chunks(CATEGORY_CHANGED_UPDATE_BATCH_SIZE) {
        let (sql, values) =
            product_update_updated_at_by_ids_statement(batch.to_vec(), updated_at).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut **tx)
            .await?;
    }
    Ok(())
}
