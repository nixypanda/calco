//! The assistant's card: foods and logs it proposes, which the user edits before saving.
use crate::{
    amount,
    date::LocalDate,
    model::{
        FoodNutrientWrite, FoodWrite, MealId, MealSlot, ProductId, Serving, ServingWrite,
        known_slot, source_page,
    },
    nutrition::{Nutrient, Quantity},
};
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const MAX_MESSAGE: usize = 4000;
pub const MAX_TURNS: usize = 20;
const COUNTRIES: [&str; 15] = [
    "AE", "AU", "CA", "DE", "FR", "GB", "IE", "IN", "JP", "LK", "NP", "NZ", "PK", "SG", "US",
];

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct ChatStatus {
    pub enabled: bool,
    pub supports_images: bool,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct ChatReply {
    pub message: String,
    pub card: Option<Card>,
    pub web_searches: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct ChatRequest {
    pub conversation_id: String,
    pub turns: Vec<Turn>,
    pub today: String,
    pub local_time: String,
    pub country: Option<String>,
    pub card: Option<Card>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Turn {
    pub role: &'static str,
    pub text: String,
    pub photos: usize,
    pub barcode: Option<String>,
}

pub fn known_country(country: Option<String>) -> Option<String> {
    country.filter(|c| COUNTRIES.contains(&c.as_str()))
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Card {
    pub foods: Vec<CardFood>,
    pub logs: Vec<CardLog>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct CardFood {
    pub id: String,
    pub draft: Draft,
    /// Sent back as it came, since the server reads fields this version may not know.
    pub source: Value,
    pub changed_codes: Vec<String>,
    pub assumptions: Vec<String>,
    pub edits: Option<FoodEdit>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct FoodEdit {
    pub food_id: ProductId,
    pub updated_at: String,
    pub before: Draft,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Draft {
    pub name: String,
    pub brand: Option<String>,
    pub categories: Vec<String>,
    pub default_quantity: Option<String>,
    pub default_unit: Option<String>,
    pub barcode: Option<String>,
    pub nutrients: Vec<DraftNutrient>,
    pub servings: Vec<Serving>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct DraftNutrient {
    pub code: String,
    pub amount_per_100g: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct CardLog {
    pub id: String,
    pub log_date: LocalDate,
    #[serde(deserialize_with = "known_slot")]
    pub meal_slot: Option<MealSlot>,
    pub item: CardItem,
    pub name: String,
    pub brand: Option<String>,
    pub quantity: Quantity,
    pub nutrients: Vec<Nutrient>,
    pub assumptions: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum CardItem {
    Product { id: ProductId },
    Meal { id: MealId },
    NewFood { food_id: String },
    OneOff,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Origin {
    Online { url: String, host: String },
    User,
    Photo,
    Library,
    Copy,
    Estimate,
}

pub fn unit_of(code: &str) -> String {
    code.rsplit('_').next().unwrap_or_default().to_lowercase()
}

pub fn shown(raw: &str) -> String {
    amount::parse(raw).map_or_else(|| raw.to_owned(), |v| amount::trimmed(v, 2))
}

impl Draft {
    pub fn portion(&self) -> Option<String> {
        Some(format!(
            "{} {}",
            shown(self.default_quantity.as_ref()?),
            self.default_unit.as_ref()?
        ))
    }

    fn per_100g(&self) -> Vec<Nutrient> {
        let read = |n: &DraftNutrient| {
            Some(Nutrient {
                code: n.code.clone(),
                amount: amount::canonical(amount::parse(&n.amount_per_100g)?),
                unit: unit_of(&n.code),
            })
        };
        self.nutrients.iter().filter_map(read).collect()
    }
}

impl CardFood {
    pub fn origin(&self) -> Origin {
        match self.source["kind"].as_str() {
            Some("web") => match self.source_url().as_deref().and_then(source_page) {
                Some((url, host)) => Origin::Online { url, host },
                None => Origin::Estimate,
            },
            Some("user") => Origin::User,
            Some("photo") => Origin::Photo,
            Some("saved") => Origin::Library,
            Some("copy") => Origin::Copy,
            _ => Origin::Estimate,
        }
    }

    pub fn source_url(&self) -> Option<String> {
        self.source["source_url"].as_str().map(str::to_owned)
    }

    pub fn warnings(&self) -> Vec<&'static str> {
        let known = |raw: &Value| {
            Some(match raw.as_str()? {
                "name_differs" => "ChatWarningNameDiffers",
                "ambiguous_column" => "ChatWarningAmbiguousColumn",
                "energy_mismatch" => "ChatWarningEnergyMismatch",
                "converted_from_serving" => "ChatWarningConvertedFromServing",
                "basis_assumed" => "ChatWarningBasisAssumed",
                "sources_disagree" => "ChatWarningSourcesDisagree",
                "found_by_barcode" => "ChatWarningFoundByBarcode",
                _ => return None,
            })
        };
        self.source["warnings"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(known)
            .collect()
    }

    /// `None` when a number the assistant wrote can't be read.
    pub fn write(&self) -> Option<FoodWrite> {
        let draft = &self.draft;
        let nutrients = draft.nutrients.iter().map(|n| {
            Some(FoodNutrientWrite {
                code: n.code.clone(),
                amount_per_100g: amount::parse(&n.amount_per_100g)?,
            })
        });
        let servings = draft.servings.iter().map(|s| {
            Some(ServingWrite {
                unit: s.unit.clone(),
                grams_per_unit: amount::parse(&s.grams_per_unit)?,
            })
        });
        Some(FoodWrite {
            name: draft.name.clone(),
            brand: draft.brand.clone(),
            categories: draft.categories.clone(),
            default_quantity: draft.default_quantity.clone(),
            default_unit: draft.default_unit.clone(),
            nutrients: nutrients.collect::<Option<_>>()?,
            servings: servings.collect::<Option<_>>()?,
            source_url: self.source_url(),
            barcode: draft.barcode.clone(),
            expected_updated_at: self.edits.as_ref().map(|e| e.updated_at.clone()),
        })
    }

    pub fn changes(&self) -> Vec<Change> {
        self.edits
            .as_ref()
            .map(|edit| changes(&edit.before, &self.draft))
            .unwrap_or_default()
    }
}

impl CardLog {
    fn is_of(&self, food: &CardFood) -> bool {
        matches!(&self.item, CardItem::NewFood { food_id } if *food_id == food.id)
    }

    /// Keeps a log of an unsaved food in step with that food's edited values.
    pub fn follow(&mut self, food: &CardFood) {
        if self.is_of(food) {
            self.follow_draft(&food.draft);
        }
    }

    fn follow_draft(&mut self, draft: &Draft) {
        (self.name, self.brand) = (draft.name.clone(), draft.brand.clone());
        let serving = || {
            draft
                .servings
                .iter()
                .find(|s| s.unit == self.quantity.unit)
                .and_then(|s| amount::parse(&s.grams_per_unit))
        };
        let grams_per_unit = match self.quantity.unit.as_str() {
            "g" => Some(Decimal::ONE),
            "kg" => Some(Decimal::ONE_THOUSAND),
            "mg" => Some(Decimal::new(1, 3)),
            "ug" => Some(Decimal::new(1, 6)),
            _ => serving(),
        };
        let grams = grams_per_unit
            .zip(amount::parse(&self.quantity.amount))
            .and_then(|(g, a)| g.checked_mul(a));
        if let Some(grams) = grams {
            self.nutrients =
                crate::nutrition::scale(&draft.per_100g(), grams / Decimal::ONE_HUNDRED);
        }
    }

    /// The food was taken off the card: log the saved food it edited, or a one-off.
    pub fn revert(&mut self, food: &CardFood) {
        if !self.is_of(food) {
            return;
        }
        match &food.edits {
            Some(edit) => {
                self.follow_draft(&edit.before);
                self.item = CardItem::Product {
                    id: edit.food_id.clone(),
                };
            }
            None => self.item = CardItem::OneOff,
        }
    }

    pub fn food_saved(&mut self, card_id: &str, product_id: &ProductId) {
        if matches!(&self.item, CardItem::NewFood { food_id } if food_id == card_id) {
            self.item = CardItem::Product {
                id: product_id.clone(),
            };
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum ChangeLabel {
    Key(&'static str),
    Nutrient(String),
    Serving(String),
}

#[derive(Clone, Debug, PartialEq)]
pub struct Change {
    pub label: ChangeLabel,
    pub before: Option<String>,
    pub after: Option<String>,
}

fn changes(before: &Draft, after: &Draft) -> Vec<Change> {
    let field = |key, read: fn(&Draft) -> Option<String>| Change {
        label: ChangeLabel::Key(key),
        before: read(before),
        after: read(after),
    };
    let fields = [
        field("FoodEditorName", |d| Some(d.name.clone())),
        field("FoodEditorBrand", |d| d.brand.clone()),
        field("FoodEditorCategories", |d| {
            Some(d.categories.join(", ")).filter(|c| !c.is_empty())
        }),
        field("ChatBarcode", |d| d.barcode.clone()),
        field("FoodEditorDefaultPortion", Draft::portion),
    ];
    let nutrients = |d: &Draft| {
        d.nutrients
            .iter()
            .map(|n| (n.code.clone(), n.amount_per_100g.clone()))
            .collect::<Vec<_>>()
    };
    let servings = |d: &Draft| {
        d.servings
            .iter()
            .map(|s| (s.unit.clone(), s.grams_per_unit.clone()))
            .collect::<Vec<_>>()
    };
    let mut all = Vec::from(fields);
    all.extend(rows(
        &nutrients(before),
        &nutrients(after),
        ChangeLabel::Nutrient,
        unit_of,
    ));
    all.extend(rows(
        &servings(before),
        &servings(after),
        ChangeLabel::Serving,
        |_| "g".into(),
    ));
    all.retain(|c| c.before != c.after);
    all
}

type Pairs = [(String, String)];

fn rows(
    before: &Pairs,
    after: &Pairs,
    label: fn(String) -> ChangeLabel,
    unit: fn(&str) -> String,
) -> Vec<Change> {
    let value =
        |pairs: &Pairs, key: &str| pairs.iter().find(|(k, _)| k == key).map(|(_, v)| v.clone());
    let added = after.iter().filter(|(k, _)| value(before, k).is_none());
    before
        .iter()
        .chain(added)
        .map(|(key, _)| {
            let (old, new) = (value(before, key), value(after, key));
            let same =
                old.as_deref().and_then(amount::parse) == new.as_deref().and_then(amount::parse);
            let text = |v: &Option<String>, format: fn(&str) -> String| {
                v.as_deref().map(|v| format!("{} {}", format(v), unit(key)))
            };
            let rounded = (text(&old, shown), text(&new, shown));
            // A change too small for two decimals shows in full.
            let (before, after) = if !same && rounded.0 == rounded.1 {
                (text(&old, str::to_owned), text(&new, str::to_owned))
            } else {
                rounded
            };
            Change {
                label: label(key.clone()),
                before,
                after,
            }
        })
        .collect()
}
