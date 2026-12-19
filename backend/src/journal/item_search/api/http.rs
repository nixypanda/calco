use axum::{
    Router,
    extract::{Query, State},
    response::{IntoResponse, Json},
    routing::get,
};
use chrono::NaiveDate;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::AppState;
use crate::auth::api::http::ReadUser;
use crate::catalog::api::dto::{ProductSearchItemDto, product_to_search_item_dto};
use crate::journal::api::http::{NutrientSummaryDto, nutrient_summary_from_entries};
use crate::journal::item_search::app::{ItemSearchEntry, ItemSearchItem, ItemSearchPage, LastUsed};
use crate::journal::item_search::domain::{ItemSearchPaging, ItemSearchScope};
use crate::journal::meal::api::http::{QuantityDto, meal_total_quantity_to_dto};
use crate::journal::module::ItemSearchModule;

pub fn item_search_routes(state: AppState) -> Router {
    Router::new()
        .route("/log-items/search", get(search_log_items_handler))
        .with_state(state)
}

#[derive(Deserialize)]
pub struct ItemSearchQuery {
    #[serde(default)]
    pub q: String,
    pub scope: Option<String>,
    pub limit: Option<String>,
    pub offset: Option<String>,
}

#[derive(Serialize)]
pub struct ItemSearchResponse {
    pub items: Vec<ItemSearchEntryDto>,
    pub next_offset: Option<usize>,
}

#[derive(Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ItemSearchEntryDto {
    Product {
        product: ProductSearchItemDto,
        last_used: Option<LastUsedDto>,
    },
    Meal {
        meal: MealSearchItemDto,
        last_used: Option<LastUsedDto>,
    },
}

#[derive(Serialize)]
pub struct MealSearchItemDto {
    pub id: Uuid,
    pub name: String,
    pub component_count: usize,
    pub total_quantity: Option<QuantityDto>,
    pub nutrition_summary: Option<NutrientSummaryDto>,
}

#[derive(Serialize)]
pub struct LastUsedDto {
    pub log_date: NaiveDate,
    pub quantity: QuantityDto,
}

async fn search_log_items_handler(
    auth: ReadUser,
    State(state): State<ItemSearchModule>,
    Query(query): Query<ItemSearchQuery>,
) -> impl IntoResponse {
    let scope = match ItemSearchScope::parse(query.scope.as_deref()) {
        Ok(scope) => scope,
        Err(error) => return error.into_response(),
    };
    let paging = match ItemSearchPaging::parse(query.limit.as_deref(), query.offset.as_deref()) {
        Ok(paging) => paging,
        Err(error) => return error.into_response(),
    };

    match state
        .item_search_services
        .search(auth.0.id, &query.q, scope, paging.offset, paging.limit)
        .await
    {
        Ok(page) => Json(item_search_page_to_response(page)).into_response(),
        Err(error) => error.into_response(),
    }
}

fn item_search_page_to_response(page: ItemSearchPage) -> ItemSearchResponse {
    ItemSearchResponse {
        items: page
            .items
            .into_iter()
            .map(item_search_entry_to_dto)
            .collect(),
        next_offset: page.next_offset,
    }
}

fn item_search_entry_to_dto(entry: ItemSearchEntry) -> ItemSearchEntryDto {
    let last_used = entry.last_used.map(last_used_to_dto);
    match entry.item {
        ItemSearchItem::Product(product) => ItemSearchEntryDto::Product {
            // Deliberate API-layer cross-context reuse so clients share one product decoder.
            product: product_to_search_item_dto(product),
            last_used,
        },
        ItemSearchItem::Meal { meal, nutrition } => ItemSearchEntryDto::Meal {
            meal: MealSearchItemDto {
                id: meal.id.0,
                name: meal.name.as_str().to_string(),
                component_count: meal.components.len(),
                total_quantity: meal_total_quantity_to_dto(&meal),
                nutrition_summary: nutrition.map(|nutrition| {
                    nutrient_summary_from_entries(
                        nutrition
                            .amounts
                            .into_iter()
                            .map(|amount| (amount.nutrient_code.0, amount.amount)),
                    )
                }),
            },
            last_used,
        },
    }
}

fn last_used_to_dto(last_used: LastUsed) -> LastUsedDto {
    LastUsedDto {
        log_date: last_used.log_date,
        quantity: QuantityDto {
            amount: last_used.quantity_amount,
            unit: last_used.quantity_unit.0,
        },
    }
}
