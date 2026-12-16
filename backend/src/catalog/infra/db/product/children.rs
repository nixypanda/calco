use crate::db::{DbTimestamp, DbTransaction, QB};
use std::collections::{BTreeSet, HashMap};

use sea_query::{DeleteStatement, Expr, ExprTrait, Iden, InsertStatement, Query};
use sea_query_sqlx::SqlxBinder;
use uuid::Uuid;

use crate::catalog::domain::{CatalogError, Category, Product, ProductNutrient, ProductServing};
use crate::catalog::infra::db as nutrient_batch;
use crate::shared::amount::Amount;

use super::statements::{
    product_categories_delete_by_product_id_statement, product_categories_insert_statement,
};

/// Canonical write form for a product's categories: normalized
/// (trimmed/lowercased, blanks dropped), deduped and sorted in Rust byte
/// order. Child rows carry exactly this set; reads re-sort in Rust so
/// ordering never depends on the database collation.
pub(super) fn normalized_sorted_categories(categories: &[Category]) -> Vec<String> {
    let mut set = BTreeSet::new();
    for category in categories {
        if let Some(normalized) = Category::new(&category.0) {
            set.insert(normalized.0);
        }
    }
    set.into_iter().collect()
}

/// Insert child category rows for a product (no-op for an empty set).
/// Chunked so an absurd category list cannot breach bind limits.
pub(super) async fn insert_product_categories(
    tx: &mut DbTransaction<'_>,
    product_id: Uuid,
    categories: &[String],
) -> Result<(), CatalogError> {
    for batch in categories.chunks(super::CATEGORY_INSERT_BATCH) {
        let (sql, values) = product_categories_insert_statement(product_id, batch).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut **tx)
            .await?;
    }
    Ok(())
}

/// Replace a product's child category rows in the caller's transaction.
/// `updated_at` is left to the caller's scalar update (single-product
/// create/update paths).
pub(super) async fn replace_product_categories(
    tx: &mut DbTransaction<'_>,
    product_id: Uuid,
    categories: &[String],
) -> Result<(), CatalogError> {
    let (sql, values) =
        product_categories_delete_by_product_id_statement(product_id).build_sqlx(QB);
    sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
        .execute(&mut **tx)
        .await?;

    insert_product_categories(tx, product_id, categories).await?;
    Ok(())
}
#[derive(Iden)]
enum ProductNutrients {
    Table,
    ProductId,
    NutrientId,
    #[iden = "amount_per_100g"]
    AmountPer100g,
    Source,
    Confidence,
    CreatedAt,
    UpdatedAt,
}

#[derive(Iden)]
enum ProductServings {
    Table,
    Id,
    ProductId,
    Unit,
    GramsPerUnit,
    Position,
    CreatedAt,
}

#[derive(Debug, Clone)]
pub(crate) struct ProductNutrientInsertRow {
    pub(crate) product_id: Uuid,
    pub(crate) nutrient_id: Uuid,
    pub(crate) amount: Amount,
    pub(crate) source: Option<String>,
    pub(crate) confidence: Option<String>,
    pub(crate) created_at: DbTimestamp,
    pub(crate) updated_at: DbTimestamp,
}

#[derive(Debug, Clone)]
pub(crate) struct ProductServingInsertRow {
    pub(crate) id: Uuid,
    pub(crate) product_id: Uuid,
    pub(crate) unit: String,
    pub(crate) grams_per_unit: Amount,
    pub(crate) position: i32,
    pub(crate) created_at: DbTimestamp,
}

pub(crate) fn product_nutrient_delete_by_product_ids_statement(
    product_ids: &[Uuid],
) -> DeleteStatement {
    Query::delete()
        .from_table(ProductNutrients::Table)
        .and_where(Expr::col(ProductNutrients::ProductId).is_in(product_ids.to_vec()))
        .to_owned()
}

pub(crate) fn product_serving_delete_by_product_ids_statement(
    product_ids: &[Uuid],
) -> DeleteStatement {
    Query::delete()
        .from_table(ProductServings::Table)
        .and_where(Expr::col(ProductServings::ProductId).is_in(product_ids.to_vec()))
        .to_owned()
}

pub(crate) fn product_nutrients_insert_statement(
    rows: &[ProductNutrientInsertRow],
) -> InsertStatement {
    let mut statement = Query::insert();
    statement.into_table(ProductNutrients::Table).columns([
        ProductNutrients::ProductId,
        ProductNutrients::NutrientId,
        ProductNutrients::AmountPer100g,
        ProductNutrients::Source,
        ProductNutrients::Confidence,
        ProductNutrients::CreatedAt,
        ProductNutrients::UpdatedAt,
    ]);
    for row in rows {
        statement.values_panic([
            row.product_id.into(),
            row.nutrient_id.into(),
            row.amount.into(),
            row.source.clone().into(),
            row.confidence.clone().into(),
            row.created_at.into(),
            row.updated_at.into(),
        ]);
    }
    statement.to_owned()
}

pub(crate) fn product_servings_insert_statement(
    rows: &[ProductServingInsertRow],
) -> InsertStatement {
    let mut statement = Query::insert();
    statement.into_table(ProductServings::Table).columns([
        ProductServings::Id,
        ProductServings::ProductId,
        ProductServings::Unit,
        ProductServings::GramsPerUnit,
        ProductServings::Position,
        ProductServings::CreatedAt,
    ]);
    for row in rows {
        statement.values_panic([
            row.id.into(),
            row.product_id.into(),
            row.unit.clone().into(),
            row.grams_per_unit.into(),
            row.position.into(),
            row.created_at.into(),
        ]);
    }
    statement.to_owned()
}

fn product_nutrient_row(
    product_id: Uuid,
    nutrient_id: Uuid,
    nutrient: &ProductNutrient,
    timestamp: DbTimestamp,
) -> ProductNutrientInsertRow {
    ProductNutrientInsertRow {
        product_id,
        nutrient_id,
        amount: nutrient.amount_per_100g.value(),
        source: nutrient.source.clone(),
        confidence: nutrient
            .confidence
            .as_ref()
            .map(|confidence| confidence.as_str().to_owned()),
        created_at: timestamp,
        updated_at: timestamp,
    }
}

fn product_serving_row(
    product_id: Uuid,
    unit: String,
    grams_per_unit: Amount,
    position: i32,
    timestamp: DbTimestamp,
) -> ProductServingInsertRow {
    ProductServingInsertRow {
        id: Uuid::new_v4(),
        product_id,
        unit,
        grams_per_unit,
        position,
        created_at: timestamp,
    }
}

async fn delete_product_nutrients_by_product_ids(
    tx: &mut DbTransaction<'_>,
    product_ids: &[Uuid],
) -> Result<(), CatalogError> {
    for chunk in product_ids.chunks(super::PRODUCT_LOAD_BATCH_SIZE) {
        let (sql, values) = product_nutrient_delete_by_product_ids_statement(chunk).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut **tx)
            .await?;
    }
    Ok(())
}

async fn delete_product_servings_by_product_ids(
    tx: &mut DbTransaction<'_>,
    product_ids: &[Uuid],
) -> Result<(), CatalogError> {
    for chunk in product_ids.chunks(super::PRODUCT_LOAD_BATCH_SIZE) {
        let (sql, values) = product_serving_delete_by_product_ids_statement(chunk).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut **tx)
            .await?;
    }
    Ok(())
}

pub(super) async fn insert_product_nutrients(
    tx: &mut DbTransaction<'_>,
    product_id: Uuid,
    nutrients: &[ProductNutrient],
    timestamp: DbTimestamp,
) -> Result<(), CatalogError> {
    if nutrients.is_empty() {
        return Ok(());
    }

    // Resolve nutrient IDs in Rust instead of relying on a JOIN/UNNEST.
    let codes: Vec<String> = nutrients
        .iter()
        .map(|n| n.nutrient_code.0.clone())
        .collect();
    let nutrient_ids = nutrient_batch::resolve_nutrient_ids(tx, &codes, "product").await?;

    let rows: Vec<ProductNutrientInsertRow> = nutrients
        .iter()
        .map(|nutrient| {
            let nutrient_id = *nutrient_ids
                .get(&nutrient.nutrient_code.0)
                .expect("validated nutrient identity missing during insert");
            product_nutrient_row(product_id, nutrient_id, nutrient, timestamp)
        })
        .collect();

    let written = nutrient_batch::insert_chunked(
        tx,
        rows.len(),
        super::PRODUCT_NUTRIENT_INSERT_BATCH_SIZE,
        |start, end| product_nutrients_insert_statement(&rows[start..end]),
    )
    .await?;

    if written != nutrients.len() {
        return Err(CatalogError::Validation(format!(
            "unknown nutrient code in product (expected {} rows, inserted {})",
            nutrients.len(),
            written
        )));
    }
    Ok(())
}

pub(super) async fn insert_product_servings(
    tx: &mut DbTransaction<'_>,
    product_id: Uuid,
    servings: &[ProductServing],
    timestamp: DbTimestamp,
) -> Result<(), CatalogError> {
    if servings.is_empty() {
        return Ok(());
    }

    let rows: Vec<ProductServingInsertRow> = servings
        .iter()
        .enumerate()
        .map(|(position, serving)| {
            let position = i32::try_from(position)
                .map_err(|_| CatalogError::Validation("too many servings for product".into()))?;
            Ok(product_serving_row(
                product_id,
                serving.unit.0.clone(),
                serving.grams_per_unit,
                position,
                timestamp,
            ))
        })
        .collect::<Result<_, CatalogError>>()?;

    let _written = nutrient_batch::insert_chunked(
        tx,
        rows.len(),
        super::PRODUCT_SERVING_INSERT_BATCH_SIZE,
        |start, end| product_servings_insert_statement(&rows[start..end]),
    )
    .await?;
    Ok(())
}

pub(super) async fn replace_product_nutrients(
    tx: &mut DbTransaction<'_>,
    products: &[&Product],
    product_ids: &[Uuid],
    nutrient_ids: &HashMap<String, Uuid>,
    timestamp: DbTimestamp,
) -> Result<i64, CatalogError> {
    let mut rows = Vec::new();

    for (product, product_id) in products.iter().zip(product_ids) {
        for nutrient in &product.nutrients {
            let nutrient_id = *nutrient_ids.get(&nutrient.nutrient_code.0).ok_or_else(|| {
                CatalogError::Internal("validated nutrient identity missing during upsert".into())
            })?;
            rows.push(product_nutrient_row(
                *product_id,
                nutrient_id,
                nutrient,
                timestamp,
            ));
        }
    }

    delete_product_nutrients_by_product_ids(tx, product_ids).await?;

    if rows.is_empty() {
        return Ok(0);
    }

    let written_usize = nutrient_batch::insert_chunked(
        tx,
        rows.len(),
        super::PRODUCT_NUTRIENT_INSERT_BATCH_SIZE,
        |start, end| product_nutrients_insert_statement(&rows[start..end]),
    )
    .await?;
    let written = written_usize as i64;

    Ok(written)
}

pub(super) async fn replace_product_servings(
    tx: &mut DbTransaction<'_>,
    products: &[&Product],
    product_ids: &[Uuid],
    timestamp: DbTimestamp,
) -> Result<i64, CatalogError> {
    let mut rows = Vec::new();

    for (product, product_id) in products.iter().zip(product_ids) {
        for (position, serving) in product.servings.iter().enumerate() {
            let position = i32::try_from(position).map_err(|_| {
                CatalogError::Validation("too many servings for external product".into())
            })?;
            rows.push(product_serving_row(
                *product_id,
                serving.unit.0.clone(),
                serving.grams_per_unit,
                position,
                timestamp,
            ));
        }
    }

    delete_product_servings_by_product_ids(tx, product_ids).await?;

    if rows.is_empty() {
        return Ok(0);
    }

    let written_usize = nutrient_batch::insert_chunked(
        tx,
        rows.len(),
        super::PRODUCT_SERVING_INSERT_BATCH_SIZE,
        |start, end| product_servings_insert_statement(&rows[start..end]),
    )
    .await?;
    let written = written_usize as i64;

    Ok(written)
}
