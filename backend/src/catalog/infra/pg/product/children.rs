use crate::db::{DbTimestamp, DbTransaction, QB};
use std::collections::{BTreeSet, HashMap};

use sea_query::{Expr, ExprTrait, Iden, Query};
use sea_query_sqlx::SqlxBinder;
use uuid::Uuid;

use crate::catalog::domain::{CatalogError, Category, Product, ProductNutrient, ProductServing};
use crate::catalog::infra::pg as nutrient_batch;

use super::statements::{
    product_categories_delete_by_product_id_statement, product_categories_dual_write_statement,
    product_categories_insert_statement,
};

/// Canonical write form for a product's categories: normalized
/// (trimmed/lowercased, blanks dropped), deduped and sorted. Child rows
/// and the dual-written legacy array always carry exactly this set, so
/// reads ordering by category and the legacy array agree after a write.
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
    for batch in categories.chunks(500) {
        let (sql, values) = product_categories_insert_statement(product_id, batch).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut **tx)
            .await?;
    }
    Ok(())
}

/// Replace a product's child category rows and dual-write the legacy
/// array in the same transaction. `updated_at` is left to the caller's
/// scalar update (single-product create/update paths).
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

    let (sql, values) =
        product_categories_dual_write_statement(product_id, categories, None).build_sqlx(QB);
    sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
        .execute(&mut **tx)
        .await?;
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

    let n = nutrients.len();
    let written = nutrient_batch::insert_chunked(tx, n, 100, |start, end| {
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
        for nutrient in &nutrients[start..end] {
            let nutrient_id = nutrient_ids
                .get(&nutrient.nutrient_code.0)
                .expect("validated nutrient identity missing during insert");
            statement.values_panic([
                product_id.into(),
                (*nutrient_id).into(),
                nutrient.amount_per_100g.value().into(),
                nutrient.source.clone().into(),
                nutrient
                    .confidence
                    .as_ref()
                    .map(|c| c.as_str().to_string())
                    .into(),
                timestamp.into(),
                timestamp.into(),
            ]);
        }
        statement
    })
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

    let mut statement = Query::insert();
    statement.into_table(ProductServings::Table).columns([
        ProductServings::Id,
        ProductServings::ProductId,
        ProductServings::Unit,
        ProductServings::GramsPerUnit,
        ProductServings::Position,
        ProductServings::CreatedAt,
    ]);
    for (position, serving) in servings.iter().enumerate() {
        let position = i32::try_from(position)
            .map_err(|_| CatalogError::Validation("too many servings for product".into()))?;
        statement.values_panic([
            Uuid::new_v4().into(),
            product_id.into(),
            serving.unit.0.clone().into(),
            serving.grams_per_unit.into(),
            position.into(),
            timestamp.into(),
        ]);
    }
    let (sql, values) = statement.build_sqlx(QB);
    sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
        .execute(&mut **tx)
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
    let mut incoming_product_ids = Vec::new();
    let mut incoming_nutrient_ids = Vec::new();
    let mut amounts = Vec::new();
    let mut sources = Vec::new();
    let mut confidences = Vec::new();

    for (product, product_id) in products.iter().zip(product_ids) {
        for nutrient in &product.nutrients {
            incoming_product_ids.push(*product_id);
            incoming_nutrient_ids.push(*nutrient_ids.get(&nutrient.nutrient_code.0).ok_or_else(
                || {
                    CatalogError::Internal(
                        "validated nutrient identity missing during upsert".into(),
                    )
                },
            )?);
            amounts.push(nutrient.amount_per_100g.value());
            sources.push(nutrient.source.clone());
            confidences.push(
                nutrient
                    .confidence
                    .as_ref()
                    .map(|confidence| confidence.as_str().to_owned()),
            );
        }
    }

    if !product_ids.is_empty() {
        let mut delete = Query::delete();
        delete
            .from_table(ProductNutrients::Table)
            .and_where(Expr::col(ProductNutrients::ProductId).is_in(product_ids.to_vec()));
        let (sql, values) = delete.build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut **tx)
            .await?;
    }

    if incoming_product_ids.is_empty() {
        return Ok(0);
    }

    let n = incoming_product_ids.len();
    let written_usize = nutrient_batch::insert_chunked(tx, n, 100, |start, end| {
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
        for i in start..end {
            statement.values_panic([
                incoming_product_ids[i].into(),
                incoming_nutrient_ids[i].into(),
                amounts[i].into(),
                sources[i].clone().into(),
                confidences[i].clone().into(),
                timestamp.into(),
                timestamp.into(),
            ]);
        }
        statement
    })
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
    let mut incoming_ids = Vec::new();
    let mut incoming_product_ids = Vec::new();
    let mut units = Vec::new();
    let mut grams_per_unit = Vec::new();
    let mut positions = Vec::new();

    for (product, product_id) in products.iter().zip(product_ids) {
        for (position, serving) in product.servings.iter().enumerate() {
            let position = i32::try_from(position).map_err(|_| {
                CatalogError::Validation("too many servings for external product".into())
            })?;
            incoming_ids.push(Uuid::new_v4());
            incoming_product_ids.push(*product_id);
            units.push(serving.unit.0.clone());
            grams_per_unit.push(serving.grams_per_unit);
            positions.push(position);
        }
    }

    if !product_ids.is_empty() {
        let mut delete = Query::delete();
        delete
            .from_table(ProductServings::Table)
            .and_where(Expr::col(ProductServings::ProductId).is_in(product_ids.to_vec()));
        let (sql, values) = delete.build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut **tx)
            .await?;
    }

    if incoming_product_ids.is_empty() {
        return Ok(0);
    }

    let n = incoming_product_ids.len();
    let written_usize = nutrient_batch::insert_chunked(tx, n, 100, |start, end| {
        let mut statement = Query::insert();
        statement.into_table(ProductServings::Table).columns([
            ProductServings::Id,
            ProductServings::ProductId,
            ProductServings::Unit,
            ProductServings::GramsPerUnit,
            ProductServings::Position,
            ProductServings::CreatedAt,
        ]);
        for i in start..end {
            statement.values_panic([
                incoming_ids[i].into(),
                incoming_product_ids[i].into(),
                units[i].clone().into(),
                grams_per_unit[i].into(),
                positions[i].into(),
                timestamp.into(),
            ]);
        }
        statement
    })
    .await?;
    let written = written_usize as i64;

    Ok(written)
}
