use chrono::NaiveDate;

use crate::db::DbTimestamp;
use crate::shared::amount::Amount;
use uuid::Uuid;

use crate::catalog::domain::search_ranking::{
    HistorySearchCandidate, ProductSearchFields, SearchRecency,
};
use crate::catalog::domain::*;

// ─── Row Types ─────────────────────────────────────────────────

#[derive(sqlx::FromRow)]
pub(super) struct ProductRow {
    pub(super) id: Uuid,
    pub(super) source: String,
    pub(super) source_id: Option<String>,
    pub(super) user_id: Option<Uuid>,
    pub(super) visibility: String,
    pub(super) barcode: Option<String>,
    pub(super) name: String,
    pub(super) brand: Option<String>,
    pub(super) default_quantity: Option<Amount>,
    pub(super) default_unit: Option<String>,
    pub(super) created_at: DbTimestamp,
    pub(super) updated_at: DbTimestamp,
}

#[derive(sqlx::FromRow)]
pub(super) struct ProductCategoryRow {
    pub(super) product_id: Uuid,
    pub(super) category: String,
}

#[derive(sqlx::FromRow)]
pub(super) struct ProductNutrientRow {
    pub(super) amount_per_100g: Amount,
    pub(super) source: Option<String>,
    pub(super) confidence: Option<String>,
    pub(super) code: String,
    pub(super) unit: String,
}

#[derive(sqlx::FromRow)]
pub(super) struct ProductNutrientWithProductRow {
    pub(super) product_id: Uuid,
    pub(super) amount_per_100g: Amount,
    pub(super) source: Option<String>,
    pub(super) confidence: Option<String>,
    pub(super) code: String,
    pub(super) unit: String,
}

#[derive(sqlx::FromRow)]
pub(super) struct SearchNutrientRow {
    pub(super) product_id: Uuid,
    pub(super) amount_per_100g: Amount,
    pub(super) source: Option<String>,
    pub(super) confidence: Option<String>,
    pub(super) code: String,
    pub(super) unit: String,
}

#[derive(sqlx::FromRow)]
pub(super) struct ProductServingRow {
    pub(super) unit: String,
    pub(super) grams_per_unit: Amount,
}

#[derive(sqlx::FromRow)]
pub(super) struct ProductServingWithProductRow {
    pub(super) product_id: Uuid,
    pub(super) unit: String,
    pub(super) grams_per_unit: Amount,
}

#[derive(sqlx::FromRow)]
pub(super) struct ProductSearchCandidateRow {
    id: Uuid,
    name: String,
    brand: Option<String>,
    barcode: Option<String>,
}

#[derive(sqlx::FromRow)]
pub(super) struct HistorySearchCandidateRow {
    pub(super) id: Uuid,
    pub(super) name: String,
    pub(super) brand: Option<String>,
    pub(super) barcode: Option<String>,
    pub(super) last_log_date: NaiveDate,
    pub(super) last_logged_at: DbTimestamp,
}

#[derive(sqlx::FromRow)]
pub(super) struct CategoryCountRow {
    pub(super) value: String,
    pub(super) count: i64,
}

pub(super) fn product_search_fields_from_row(
    row: ProductSearchCandidateRow,
) -> Option<ProductSearchFields> {
    let id = ProductId(row.id);
    let name = match ProductName::new(&row.name) {
        Ok(name) => name,
        Err(error) => {
            tracing::warn!(
                product_id = %id.0,
                error = %error,
                "skipping search candidate with an invalid stored name"
            );
            return None;
        }
    };

    Some(ProductSearchFields::new(id, name, row.brand, row.barcode))
}

pub(super) fn history_search_candidate_from_row(
    row: HistorySearchCandidateRow,
    stored_categories: Vec<String>,
) -> Option<HistorySearchCandidate> {
    let HistorySearchCandidateRow {
        id,
        name,
        brand,
        barcode,
        last_log_date,
        last_logged_at,
    } = row;
    let fields = product_search_fields_from_row(ProductSearchCandidateRow {
        id,
        name,
        brand,
        barcode,
    })?;
    let product_id = fields.id().0;
    let categories = stored_categories_to_domain(product_id, stored_categories);

    Some(HistorySearchCandidate::new(
        fields,
        categories,
        SearchRecency::new(last_log_date, last_logged_at.into()),
    ))
}

/// Convert stored child-table category strings to domain categories.
///
/// Exact stored values are preserved (only blank-after-trim entries are
/// skipped with a warning), matching the pre-switch product-row decode.
/// The result is deduped and sorted in Rust byte order here, so callers'
/// `ORDER BY category` (database collation) is not relied on for order.
pub(super) fn stored_categories_to_domain(product_id: Uuid, stored: Vec<String>) -> Vec<Category> {
    let mut categories: Vec<Category> = stored
        .into_iter()
        .filter_map(|value| {
            if value.trim().is_empty() {
                tracing::warn!(
                    product_id = %product_id,
                    "skipping blank stored category on product"
                );
                None
            } else {
                Some(Category(value))
            }
        })
        .collect();
    categories.sort_unstable();
    categories.dedup();
    categories
}

pub(super) fn product_row_to_product(
    row: ProductRow,
    categories: Vec<Category>,
    nutrients: Vec<ProductNutrient>,
    servings: Vec<ProductServing>,
) -> Result<Product, CatalogError> {
    let origin = match row.source.as_str() {
        "USER" => {
            let user_id = row.user_id.ok_or_else(|| {
                CatalogError::Internal("custom product row is missing user_id".into())
            })?;
            if row.source_id.is_some() || row.barcode.is_some() {
                return Err(CatalogError::Internal(
                    "custom product row contains external identity fields".into(),
                ));
            }
            ProductOrigin::Custom { user_id }
        }
        _ => {
            let source = row
                .source
                .parse::<ExternalSource>()
                .map_err(CatalogError::Internal)?;
            if row.user_id.is_some() {
                return Err(CatalogError::Internal(
                    "external product row contains user_id".into(),
                ));
            }
            let source_id = ExternalProductId::new(row.source_id.ok_or_else(|| {
                CatalogError::Internal("external product row is missing source_id".into())
            })?)
            .map_err(|_| {
                CatalogError::Internal("external product row has a blank source_id".into())
            })?;
            ProductOrigin::External {
                source,
                source_id,
                barcode: row.barcode.map(Barcode),
            }
        }
    };

    Ok(Product {
        id: ProductId(row.id),
        origin,
        visibility: row
            .visibility
            .parse::<ProductVisibility>()
            .map_err(CatalogError::Internal)?,
        name: ProductName::new(&row.name)?,
        brand: row.brand.map(Brand),
        categories,
        default_quantity: row.default_quantity,
        default_unit: row.default_unit.map(UnitCode),
        nutrients,
        servings,
        created_at: row.created_at.into(),
        updated_at: row.updated_at.into(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stored_categories_to_domain_sorts_byte_order_and_skips_blanks() {
        let categories = stored_categories_to_domain(
            Uuid::nil(),
            vec![
                "whole-grain".into(),
                "whole milks".into(),
                "  ".into(),
                "beta".into(),
            ],
        );

        assert_eq!(
            categories,
            vec![
                Category("beta".into()),
                Category("whole milks".into()),
                Category("whole-grain".into()),
            ]
        );

        assert_eq!(
            stored_categories_to_domain(Uuid::nil(), vec!["beta".into(), "beta".into()]),
            vec![Category("beta".into())]
        );
    }
}
