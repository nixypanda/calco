//! How a search result looks, shared by search and the meal editor.
use crate::{
    amount,
    ctx::Ctx,
    model::*,
    nutrition::{Macro, Summary, Totals},
    text::{dot_separated, non_blank},
};
use facet::Facet;
use serde::{Deserialize, Serialize};

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ResultView {
    pub id: String,
    pub is_meal: bool,
    pub name: String,
    pub detail: String,
    pub brand: Option<String>,
    pub categories: Option<String>,
    pub tags: Vec<String>,
    pub barcode: Option<String>,
    pub ingredients: Option<String>,
    pub last_quantity: Option<String>,
    pub kcal: Option<String>,
    pub dominant: Option<Macro>,
}

pub fn result_view(ctx: &Ctx, item: &SearchItem) -> ResultView {
    let per_100g = |s: &Summary| {
        s.energy_kcal
            .as_deref()
            .map(|k| ctx.tf("SearchKcalPer100g", &[&amount::trimmed_text(k, 0)]))
    };
    let used = |last: &Option<LastUsed>| last.as_ref().map(|l| l.quantity.display());
    match item {
        SearchItem::Product { product, last_used } => ResultView {
            id: product.id.to_string(),
            is_meal: false,
            name: product.name.clone(),
            detail: dot_separated([
                product.brand.clone(),
                non_blank(&product.categories.join(", ")),
                used(last_used),
            ]),
            brand: product.brand.as_deref().and_then(non_blank),
            categories: non_blank(&product.categories.join(", ")),
            tags: product.categories.clone(),
            barcode: product.barcode.clone(),
            ingredients: None,
            last_quantity: used(last_used),
            kcal: per_100g(&product.nutrition_summary.per_100g),
            dominant: Totals::of_summary(&product.nutrition_summary.per_100g).dominant(),
        },
        SearchItem::Meal { meal, last_used } => ResultView {
            id: meal.id.to_string(),
            is_meal: true,
            name: meal.name.clone(),
            detail: dot_separated([
                Some(ctx.tf("MealComponentsCount", &[&meal.component_count.to_string()])),
                used(last_used),
            ]),
            brand: None,
            categories: None,
            tags: Vec::new(),
            barcode: None,
            ingredients: Some(ctx.tf("MealComponentsCount", &[&meal.component_count.to_string()])),
            last_quantity: used(last_used),
            kcal: meal
                .nutrition_summary
                .as_ref()
                .and_then(|s| s.energy_kcal.as_deref())
                .map(|k| ctx.tf("DiaryKcal", &[&amount::trimmed_text(k, 0)])),
            dominant: meal
                .nutrition_summary
                .as_ref()
                .and_then(|s| Totals::of_summary(s).dominant()),
        },
    }
}
