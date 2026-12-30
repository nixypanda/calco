//! How nutrients and their totals look in a page's view.
use crate::{
    amount,
    ctx::Ctx,
    nutrition::{self, Macro, Nutrient, Summary, Totals},
};
use facet::Facet;
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize};

/// Nutrients the server works out for a saved recipe, per 100 g or a chosen portion.
#[derive(Debug, Default)]
pub(crate) enum Preview {
    #[default]
    None,
    Loading,
    Failed(String),
    Ready(Vec<Nutrient>),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct NutritionView {
    pub kcal: String,
    pub dominant: Option<Macro>,
    pub macro_shares: Vec<f64>,
    pub rows: Vec<NutrientView>,
    /// Formatted composition for the shared macro breakdown.
    pub composition: NutritionCompositionView,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct NutritionMacroView {
    /// Grams rounded to one decimal, without the unit, or None when unknown.
    pub grams: Option<String>,
    /// Whole percent of macro calories, or None when there are none.
    pub percent: Option<u8>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct NutritionCompositionView {
    /// False when no nutrient rows are known.
    pub known: bool,
    /// Whole kcal without the unit, or None when the energy row is unknown.
    pub energy: Option<String>,
    pub protein: NutritionMacroView,
    pub carbs: NutritionMacroView,
    pub fat: NutritionMacroView,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct NutrientAmountView {
    pub code: String,
    pub label: String,
    pub amount: String,
    /// The amount without its unit, unrounded.
    pub value: String,
    /// Fixed to two decimals for the web table, or the raw text if unreadable.
    pub display_value: String,
    pub unit: String,
}
pub type NutrientView = NutrientAmountView;

/// For a food or recipe known only by its summary.
pub fn summary_view(ctx: &Ctx, summary: &Summary) -> NutritionView {
    let known = [
        ("ENERGY_KCAL", "kcal", &summary.energy_kcal),
        ("PROTEIN_G", "g", &summary.protein_g),
        ("CARBS_G", "g", &summary.carbs_g),
        ("FAT_G", "g", &summary.fat_g),
    ];
    let nutrients: Vec<Nutrient> = known
        .into_iter()
        .filter_map(|(code, unit, amount)| {
            Some(Nutrient {
                code: code.into(),
                unit: unit.into(),
                amount: amount.clone()?,
            })
        })
        .collect();
    nutrition_view(ctx, &nutrients)
}

fn display_decimal(raw: &str) -> Option<Decimal> {
    let raw = raw.trim();
    raw.parse::<Decimal>()
        .or_else(|_| Decimal::from_scientific(raw))
        .ok()
}

fn display_value(nutrients: &[Nutrient], code: &str) -> Option<Decimal> {
    nutrients
        .iter()
        .find(|n| n.code == code)
        .and_then(|n| display_decimal(&n.amount))
}

pub(crate) fn fixed_display(raw: &str) -> String {
    display_decimal(raw).map_or_else(|| raw.to_owned(), |v| amount::fixed(v, 2))
}

fn display_nutrient(
    nutrients: &[Nutrient],
    code: &str,
    digits: u32,
    percent: Option<u8>,
) -> NutritionMacroView {
    NutritionMacroView {
        grams: display_value(nutrients, code).map(|v| amount::trimmed(v, digits)),
        percent,
    }
}

pub fn nutrition_view(ctx: &Ctx, nutrients: &[Nutrient]) -> NutritionView {
    let totals = Totals::of([nutrients]);
    let percents = nutrition::macro_percents(totals.protein, totals.carbs, totals.fat);
    let percent = |value: u8| (percents != nutrition::MacroPercents::default()).then_some(value);
    let mut sorted: Vec<&Nutrient> = nutrients.iter().collect();
    sorted.sort_by_key(|n| nutrition::rank(&n.code));
    NutritionView {
        kcal: ctx.tf("DiaryKcal", &[&amount::whole(totals.kcal)]),
        dominant: totals.dominant(),
        macro_shares: totals
            .percents()
            .map(|p| amount::fraction(p, rust_decimal::Decimal::ONE_HUNDRED))
            .into(),
        rows: sorted
            .into_iter()
            .map(|n| NutrientView {
                code: n.code.clone(),
                label: nutrition::label(ctx.lang, &n.code),
                amount: format!("{} {}", amount::trimmed_text(&n.amount, 2), n.unit),
                value: n.amount.clone(),
                display_value: fixed_display(&n.amount),
                unit: n.unit.clone(),
            })
            .collect(),
        composition: NutritionCompositionView {
            known: !nutrients.is_empty(),
            energy: display_value(nutrients, nutrition::ENERGY).map(|v| amount::trimmed(v, 0)),
            protein: display_nutrient(
                nutrients,
                nutrition::PROTEIN,
                1,
                percent(percents.protein()),
            ),
            carbs: display_nutrient(nutrients, nutrition::CARBS, 1, percent(percents.carbs())),
            fat: display_nutrient(nutrients, nutrition::FAT, 1, percent(percents.fat())),
        },
    }
}
