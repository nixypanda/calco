use std::collections::HashSet;

use sea_query::{
    Alias, DeleteStatement, Expr, ExprTrait, Func, Iden, InsertStatement, JoinType, OnConflict,
    Order, Query, SelectStatement, UpdateStatement,
};
use uuid::Uuid;

use crate::db::DbTimestamp;

use crate::catalog::domain::nutrient_codes::SUMMARY_NUTRIENT_CODES;
use crate::catalog::domain::{
    Barcode, CatalogSearchScope, Category, Product, ProductOrigin, SourceUrl,
};

use super::super::iden::Nutrients;

#[derive(Iden)]
enum Products {
    Table,
    Id,
    Source,
    SourceId,
    UserId,
    Visibility,
    Barcode,
    Name,
    Brand,
    DefaultQuantity,
    DefaultUnit,
    SourceUrl,
    CustomBarcode,
    DeletedAt,
    CreatedAt,
    UpdatedAt,
}

#[derive(Iden)]
enum ProductCategories {
    Table,
    ProductId,
    Category,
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
}

#[derive(Iden)]
enum ProductServings {
    Table,
    ProductId,
    Unit,
    GramsPerUnit,
    Position,
}

// Ranking lives in `domain/search_ranking.rs`. These candidate queries only
// apply storage filters; they intentionally contain no text matching, ranking,
// ordering, or pre-ranking limit.
pub(super) fn product_search_catalog_candidates_statement(
    scope: CatalogSearchScope,
    include: &[String],
    exclude: &[String],
) -> SelectStatement {
    let mut statement = Query::select();
    statement
        .columns([
            Products::Id,
            Products::Name,
            Products::Brand,
            Products::Barcode,
        ])
        .from(Products::Table)
        .and_where(Expr::col(Products::DeletedAt).is_null());

    if scope == CatalogSearchScope::Custom {
        statement.and_where(Expr::col(Products::Source).eq("USER"));
    }

    apply_category_filters(&mut statement, include, exclude);
    statement.to_owned()
}

pub(super) fn product_search_candidates_by_ids_statement(
    ids: &[Uuid],
    include: &[String],
    exclude: &[String],
) -> SelectStatement {
    let mut statement = Query::select();
    statement
        .column((Products::Table, Products::Id))
        .column((Products::Table, Products::Name))
        .column((Products::Table, Products::Brand))
        .column((Products::Table, Products::Barcode))
        .from(Products::Table)
        .and_where(Expr::col(Products::Id).is_in(ids.iter().copied()))
        .and_where(Expr::col(Products::DeletedAt).is_null());

    apply_category_filters(&mut statement, include, exclude);
    statement.to_owned()
}

pub(super) fn product_category_counts_statement() -> SelectStatement {
    Query::select()
        .expr_as(
            Expr::col((ProductCategories::Table, ProductCategories::Category)),
            Alias::new("value"),
        )
        .expr_as(
            Func::count_distinct(Expr::col((
                ProductCategories::Table,
                ProductCategories::ProductId,
            ))),
            Alias::new("count"),
        )
        .from(ProductCategories::Table)
        .join(
            JoinType::InnerJoin,
            Products::Table,
            Expr::col((Products::Table, Products::Id))
                .equals((ProductCategories::Table, ProductCategories::ProductId)),
        )
        .and_where(Expr::col((Products::Table, Products::DeletedAt)).is_null())
        .and_where(
            Func::cust(Alias::new("trim"))
                .arg(Expr::col((Products::Table, Products::Name)))
                .ne(""),
        )
        .group_by_col((ProductCategories::Table, ProductCategories::Category))
        .to_owned()
}

/// Normalize search-filter categories (trim/lowercase, drop blanks,
/// dedupe) so the include-count comparison in `apply_category_filters`
/// is robust against duplicate or case-variant input.
fn normalize_filter_categories(input: &[String]) -> Vec<String> {
    let mut seen: HashSet<String> = HashSet::new();
    let mut out: Vec<String> = Vec::new();
    for value in input {
        if let Some(category) = Category::new(value)
            && seen.insert(category.0.clone())
        {
            out.push(category.0);
        }
    }
    out.sort_unstable();
    out
}

fn apply_category_filters(statement: &mut SelectStatement, include: &[String], exclude: &[String]) {
    // Empty (after normalization) filters add no predicates at all.
    let include = normalize_filter_categories(include);
    if !include.is_empty() {
        let expected = include.len() as i64;
        let mut matching = Query::select();
        matching
            .column(ProductCategories::ProductId)
            .from(ProductCategories::Table)
            .and_where(Expr::col(ProductCategories::Category).is_in(include))
            .group_by_col(ProductCategories::ProductId)
            .and_having(Func::count_distinct(Expr::col(ProductCategories::Category)).eq(expected));
        statement
            .and_where(Expr::col((Products::Table, Products::Id)).in_subquery(matching.to_owned()));
    }

    let exclude = normalize_filter_categories(exclude);
    if !exclude.is_empty() {
        let mut excluded = Query::select();
        excluded
            .expr(Expr::val(1))
            .from(ProductCategories::Table)
            .and_where(
                Expr::col((ProductCategories::Table, ProductCategories::ProductId))
                    .equals((Products::Table, Products::Id)),
            )
            .and_where(Expr::col(ProductCategories::Category).is_in(exclude));
        statement.and_where(Expr::exists(excluded.to_owned()).not());
    }
}

fn product_columns() -> [Products; 14] {
    [
        Products::Id,
        Products::Source,
        Products::SourceId,
        Products::UserId,
        Products::Visibility,
        Products::Barcode,
        Products::Name,
        Products::Brand,
        Products::DefaultQuantity,
        Products::DefaultUnit,
        Products::SourceUrl,
        Products::CustomBarcode,
        Products::CreatedAt,
        Products::UpdatedAt,
    ]
}

fn insert_product_columns() -> [Products; 12] {
    [
        Products::Id,
        Products::Source,
        Products::SourceId,
        Products::UserId,
        Products::Visibility,
        Products::Barcode,
        Products::Name,
        Products::Brand,
        Products::DefaultQuantity,
        Products::DefaultUnit,
        Products::CreatedAt,
        Products::UpdatedAt,
    ]
}

pub(super) fn product_nutrient_load_by_product_id_statement(product_id: Uuid) -> SelectStatement {
    Query::select()
        .column((ProductNutrients::Table, ProductNutrients::AmountPer100g))
        .column((ProductNutrients::Table, ProductNutrients::Source))
        .column((ProductNutrients::Table, ProductNutrients::Confidence))
        .column((Nutrients::Table, Nutrients::Code))
        .column((Nutrients::Table, Nutrients::Unit))
        .from(ProductNutrients::Table)
        .join(
            JoinType::InnerJoin,
            Nutrients::Table,
            Expr::col((Nutrients::Table, Nutrients::Id))
                .equals((ProductNutrients::Table, ProductNutrients::NutrientId)),
        )
        .and_where(Expr::col((ProductNutrients::Table, ProductNutrients::ProductId)).eq(product_id))
        .order_by(Nutrients::Code, Order::Asc)
        .to_owned()
}

pub(super) fn product_serving_load_by_product_id_statement(product_id: Uuid) -> SelectStatement {
    Query::select()
        .columns([ProductServings::Unit, ProductServings::GramsPerUnit])
        .from(ProductServings::Table)
        .and_where(Expr::col(ProductServings::ProductId).eq(product_id))
        .order_by(ProductServings::Position, Order::Asc)
        .to_owned()
}

pub(super) fn product_nutrient_load_by_product_ids_statement(
    product_ids: &[Uuid],
) -> SelectStatement {
    Query::select()
        .column((ProductNutrients::Table, ProductNutrients::ProductId))
        .column((ProductNutrients::Table, ProductNutrients::AmountPer100g))
        .column((ProductNutrients::Table, ProductNutrients::Source))
        .column((ProductNutrients::Table, ProductNutrients::Confidence))
        .column((Nutrients::Table, Nutrients::Code))
        .column((Nutrients::Table, Nutrients::Unit))
        .from(ProductNutrients::Table)
        .join(
            JoinType::InnerJoin,
            Nutrients::Table,
            Expr::col((Nutrients::Table, Nutrients::Id))
                .equals((ProductNutrients::Table, ProductNutrients::NutrientId)),
        )
        .and_where(
            Expr::col((ProductNutrients::Table, ProductNutrients::ProductId))
                .is_in(product_ids.to_vec()),
        )
        .order_by(ProductNutrients::ProductId, Order::Asc)
        .order_by(Nutrients::Code, Order::Asc)
        .to_owned()
}

pub(super) fn product_serving_load_by_product_ids_statement(
    product_ids: &[Uuid],
) -> SelectStatement {
    Query::select()
        .columns([
            ProductServings::ProductId,
            ProductServings::Unit,
            ProductServings::GramsPerUnit,
        ])
        .from(ProductServings::Table)
        .and_where(Expr::col(ProductServings::ProductId).is_in(product_ids.to_vec()))
        .order_by(ProductServings::ProductId, Order::Asc)
        .order_by(ProductServings::Position, Order::Asc)
        .to_owned()
}

pub(super) fn product_search_summary_nutrients_statement(product_ids: &[Uuid]) -> SelectStatement {
    let nutrient_codes = SUMMARY_NUTRIENT_CODES
        .iter()
        .map(|code| (*code).to_owned())
        .collect::<Vec<_>>();

    Query::select()
        .column((ProductNutrients::Table, ProductNutrients::ProductId))
        .column((ProductNutrients::Table, ProductNutrients::AmountPer100g))
        .column((ProductNutrients::Table, ProductNutrients::Source))
        .column((ProductNutrients::Table, ProductNutrients::Confidence))
        .column((Nutrients::Table, Nutrients::Code))
        .column((Nutrients::Table, Nutrients::Unit))
        .from(ProductNutrients::Table)
        .join(
            JoinType::InnerJoin,
            Nutrients::Table,
            Expr::col((Nutrients::Table, Nutrients::Id))
                .equals((ProductNutrients::Table, ProductNutrients::NutrientId)),
        )
        .and_where(
            Expr::col((ProductNutrients::Table, ProductNutrients::ProductId))
                .is_in(product_ids.to_vec()),
        )
        .and_where(Expr::col((Nutrients::Table, Nutrients::Code)).is_in(nutrient_codes))
        .order_by(ProductNutrients::ProductId, Order::Asc)
        .order_by(Nutrients::Code, Order::Asc)
        .to_owned()
}

pub(super) fn product_find_by_id_statement(id: Uuid) -> SelectStatement {
    Query::select()
        .columns(product_columns())
        .from(Products::Table)
        .and_where(Expr::col(Products::Id).eq(id))
        .and_where(Expr::col(Products::DeletedAt).is_null())
        .to_owned()
}

pub(super) fn product_find_search_summaries_by_product_ids_statement(
    product_ids: Vec<Uuid>,
) -> SelectStatement {
    Query::select()
        .columns(product_columns())
        .from(Products::Table)
        .and_where(Expr::col(Products::Id).is_in(product_ids))
        .and_where(Expr::col(Products::DeletedAt).is_null())
        .to_owned()
}

pub(super) fn product_find_by_barcode_statement(
    barcode: &str,
    user_id: Option<Uuid>,
) -> SelectStatement {
    let codes = Barcode::equivalent_codes(barcode);
    let matches = match user_id {
        Some(user_id) => Expr::col(Products::Barcode)
            .is_in(codes.clone())
            .or(Expr::col(Products::CustomBarcode)
                .is_in(codes)
                .and(Expr::col(Products::UserId).eq(user_id))),
        None => Expr::col(Products::Barcode).is_in(codes),
    };
    Query::select()
        .columns(product_columns())
        .from(Products::Table)
        .and_where(matches)
        .and_where(Expr::col(Products::DeletedAt).is_null())
        .order_by_expr(Expr::col(Products::UserId).is_not_null(), Order::Desc)
        .order_by(Products::UpdatedAt, Order::Desc)
        .order_by(Products::Id, Order::Asc)
        .limit(1)
        .to_owned()
}

pub(super) fn product_list_custom_statement() -> SelectStatement {
    Query::select()
        .columns(product_columns())
        .from(Products::Table)
        .and_where(Expr::col(Products::Source).eq("USER"))
        .and_where(Expr::col(Products::DeletedAt).is_null())
        .order_by(Products::CreatedAt, Order::Desc)
        .order_by(Products::Id, Order::Desc)
        .to_owned()
}

pub(super) fn product_list_by_ids_statement(chunk: &[Uuid]) -> SelectStatement {
    Query::select()
        .columns(product_columns())
        .from(Products::Table)
        .and_where(Expr::col(Products::Id).is_in(chunk.to_vec()))
        .and_where(Expr::col(Products::DeletedAt).is_null())
        .to_owned()
}

pub(super) fn product_existing_ids_statement(ids: Vec<Uuid>) -> SelectStatement {
    Query::select()
        .column(Products::Id)
        .from(Products::Table)
        .and_where(Expr::col(Products::Id).is_in(ids))
        .and_where(Expr::col(Products::DeletedAt).is_null())
        .to_owned()
}

pub(super) fn product_insert_statement(product: &Product) -> InsertStatement {
    Query::insert()
        .into_table(Products::Table)
        .columns(
            insert_product_columns()
                .into_iter()
                .chain([Products::SourceUrl, Products::CustomBarcode]),
        )
        .values_panic([
            product.id.0.into(),
            product.origin.source_code().into(),
            product.origin.source_id().into(),
            product.origin.owner_id().into(),
            product.visibility.as_str().into(),
            external_barcode(product).into(),
            product.name.as_str().into(),
            product.brand.as_ref().map(|brand| brand.0.as_str()).into(),
            product.default_quantity.into(),
            product
                .default_unit
                .as_ref()
                .map(|unit| unit.0.as_str())
                .into(),
            DbTimestamp::from_datetime(product.created_at).into(),
            DbTimestamp::from_datetime(product.updated_at).into(),
            product.source_url.as_ref().map(SourceUrl::as_str).into(),
            custom_barcode(product).into(),
        ])
        .to_owned()
}

pub(crate) fn product_insert_external_statement(chunk: &[&Product]) -> InsertStatement {
    let mut statement = Query::insert();
    statement
        .into_table(Products::Table)
        .columns(insert_product_columns());

    for product in chunk {
        statement.values_panic([
            product.id.0.into(),
            product.origin.source_code().into(),
            product.origin.source_id().unwrap_or_default().into(),
            product.origin.owner_id().into(),
            product.visibility.as_str().into(),
            external_barcode(product).into(),
            product.name.as_str().into(),
            product.brand.as_ref().map(|brand| brand.0.as_str()).into(),
            product.default_quantity.into(),
            product
                .default_unit
                .as_ref()
                .map(|unit| unit.0.as_str())
                .into(),
            DbTimestamp::from_datetime(product.created_at).into(),
            DbTimestamp::from_datetime(product.updated_at).into(),
        ]);
    }

    statement.on_conflict(
        OnConflict::columns([Products::Source, Products::SourceId])
            .do_nothing()
            .to_owned(),
    );

    statement.to_owned()
}

pub(super) fn nutrient_ids_by_code_statement(nutrient_codes: &[String]) -> SelectStatement {
    let mut statement = Query::select();
    statement
        .columns([Nutrients::Code, Nutrients::Id])
        .from(Nutrients::Table);
    if nutrient_codes.is_empty() {
        statement.and_where(Expr::value(1).eq(2));
    } else {
        statement.and_where(Expr::col(Nutrients::Code).is_in(nutrient_codes.to_vec()));
    }
    statement.to_owned()
}

pub(crate) fn product_resolve_external_ids_statement(chunk: &[&Product]) -> SelectStatement {
    let identities = chunk.iter().map(|product| {
        (
            product.origin.source_code().to_owned(),
            product.origin.source_id().unwrap_or_default().to_owned(),
        )
    });

    Query::select()
        .columns([Products::Id, Products::Source, Products::SourceId])
        .from(Products::Table)
        .and_where(
            Expr::tuple([Expr::col(Products::Source), Expr::col(Products::SourceId)])
                .in_tuples(identities),
        )
        .order_by(Products::Source, Order::Asc)
        .order_by(Products::SourceId, Order::Asc)
        .to_owned()
}

fn external_barcode(product: &Product) -> Option<&str> {
    match &product.origin {
        ProductOrigin::External { barcode, .. } => barcode.as_ref().map(|value| value.0.as_str()),
        ProductOrigin::Custom { .. } => None,
    }
}

fn custom_barcode(product: &Product) -> Option<&str> {
    match &product.origin {
        ProductOrigin::Custom { barcode, .. } => barcode.as_ref().map(|value| value.0.as_str()),
        ProductOrigin::External { .. } => None,
    }
}

pub(super) fn product_update_statement(
    product: &Product,
    replacing: Option<&Product>,
) -> UpdateStatement {
    let mut statement = Query::update();
    statement
        .table(Products::Table)
        .value(Products::Name, product.name.as_str())
        .value(
            Products::Brand,
            product.brand.as_ref().map(|brand| brand.0.as_str()),
        )
        .value(Products::DefaultQuantity, product.default_quantity)
        .value(
            Products::DefaultUnit,
            product.default_unit.as_ref().map(|unit| unit.0.as_str()),
        )
        .value(
            Products::SourceUrl,
            product.source_url.as_ref().map(SourceUrl::as_str),
        )
        .value(Products::CustomBarcode, custom_barcode(product))
        .value(
            Products::UpdatedAt,
            DbTimestamp::from_datetime(product.updated_at),
        )
        .and_where(Expr::col(Products::Id).eq(product.id.0));
    if let Some(replaced) = replacing {
        statement
            .and_where(
                Expr::col(Products::UpdatedAt).eq(DbTimestamp::from_datetime(replaced.updated_at)),
            )
            .and_where(Expr::col(Products::DeletedAt).is_null());
    }
    statement
}

pub(super) fn product_nutrient_delete_by_product_id_statement(product_id: Uuid) -> DeleteStatement {
    Query::delete()
        .from_table(ProductNutrients::Table)
        .and_where(Expr::col(ProductNutrients::ProductId).eq(product_id))
        .to_owned()
}

pub(super) fn product_serving_delete_by_product_id_statement(product_id: Uuid) -> DeleteStatement {
    Query::delete()
        .from_table(ProductServings::Table)
        .and_where(Expr::col(ProductServings::ProductId).eq(product_id))
        .to_owned()
}

pub(super) fn product_soft_delete_statement(id: Uuid, deleted_at: DbTimestamp) -> UpdateStatement {
    Query::update()
        .table(Products::Table)
        .value(Products::DeletedAt, deleted_at)
        .and_where(Expr::col(Products::Id).eq(id))
        .to_owned()
}

/// Batch-load child-table categories for a set of products. The SQL
/// `ORDER BY` keeps row arrival deterministic, but callers must sort in
/// Rust byte order (via `stored_categories_to_domain`) rather than rely
/// on database collation. Callers short-circuit an empty slice to an
/// empty map instead of issuing a query.
pub(crate) fn product_categories_load_by_product_ids_statement(
    product_ids: &[Uuid],
) -> SelectStatement {
    Query::select()
        .columns([ProductCategories::ProductId, ProductCategories::Category])
        .from(ProductCategories::Table)
        .and_where(Expr::col(ProductCategories::ProductId).is_in(product_ids.to_vec()))
        .order_by(ProductCategories::ProductId, Order::Asc)
        .order_by(ProductCategories::Category, Order::Asc)
        .to_owned()
}

pub(super) fn product_categories_delete_by_product_id_statement(
    product_id: Uuid,
) -> DeleteStatement {
    Query::delete()
        .from_table(ProductCategories::Table)
        .and_where(Expr::col(ProductCategories::ProductId).eq(product_id))
        .to_owned()
}

/// Insert child rows for one product. `categories` must be non-empty,
/// normalized and deduped (see `normalized_sorted_categories` in
/// `children.rs`); the primary key rejects duplicates otherwise.
pub(crate) fn product_categories_insert_statement(
    product_id: Uuid,
    categories: &[String],
) -> InsertStatement {
    assert!(
        !categories.is_empty(),
        "category insert requires at least one category"
    );
    let mut statement = Query::insert();
    statement
        .into_table(ProductCategories::Table)
        .columns([ProductCategories::ProductId, ProductCategories::Category]);
    for category in categories {
        statement.values_panic([product_id.into(), category.clone().into()]);
    }
    statement.to_owned()
}

/// Stamp `updated_at` on products whose category set changed during an
/// external upsert (category-only changes on existing products). Rows
/// created by the same upsert are excluded by the caller and keep their
/// INSERT timestamps.
pub(crate) fn product_update_updated_at_by_ids_statement(
    ids: Vec<Uuid>,
    updated_at: DbTimestamp,
) -> UpdateStatement {
    Query::update()
        .table(Products::Table)
        .value(Products::UpdatedAt, updated_at)
        .and_where(Expr::col(Products::Id).is_in(ids))
        .to_owned()
}
