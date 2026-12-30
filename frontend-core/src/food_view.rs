//! How a food's servings look in a page's view.
use crate::model::Product;
use facet::Facet;
use serde::{Deserialize, Serialize};

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ServingView {
    pub unit: String,
    pub grams: String,
}

pub fn serving_views(food: Option<&Product>) -> Vec<ServingView> {
    food.iter()
        .flat_map(|f| &f.servings)
        .map(|s| ServingView {
            unit: s.unit.clone(),
            grams: s.grams_per_unit.to_string(),
        })
        .collect()
}
