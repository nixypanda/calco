//! The assistant's card: foods and logs it proposes, which the user edits before saving.
use crate::{
    amount,
    date::LocalDate,
    model::{
        DefaultPortion, FoodNutrientWrite, FoodWrite, MealId, MealSlot, ProductId, Serving,
        ServingWrite, known_slot, source_page,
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

#[derive(Clone, Debug, PartialEq)]
pub enum ChatAvailability {
    Disabled,
    Enabled { supports_images: bool },
}

#[derive(Deserialize, Serialize)]
struct ChatStatusWire {
    enabled: bool,
    supports_images: bool,
}

impl<'de> Deserialize<'de> for ChatAvailability {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        let wire = ChatStatusWire::deserialize(deserializer)?;
        Ok(if wire.enabled {
            Self::Enabled {
                supports_images: wire.supports_images,
            }
        } else {
            Self::Disabled
        })
    }
}

impl Serialize for ChatAvailability {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: serde::Serializer,
    {
        ChatStatusWire {
            enabled: matches!(self, Self::Enabled { .. }),
            supports_images: matches!(
                self,
                Self::Enabled {
                    supports_images: true
                }
            ),
        }
        .serialize(serializer)
    }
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

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TurnRole {
    User,
    Assistant,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Turn {
    pub role: TurnRole,
    pub text: String,
    pub photos: usize,
    pub barcode: Option<String>,
}

pub fn known_country(country: Option<String>) -> Option<String> {
    country.filter(|c| COUNTRIES.contains(&c.as_str()))
}

macro_rules! card_id {
    ($name:ident) => {
        #[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
        #[serde(transparent)]
        pub struct $name(String);

        impl $name {
            pub fn as_str(&self) -> &str {
                &self.0
            }
        }

        impl std::fmt::Display for $name {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str(&self.0)
            }
        }

        impl From<String> for $name {
            fn from(raw: String) -> Self {
                Self(raw)
            }
        }

        impl From<&str> for $name {
            fn from(raw: &str) -> Self {
                Self(raw.to_owned())
            }
        }
    };
}

card_id!(CardFoodId);
card_id!(CardLogId);

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Card {
    pub foods: Vec<CardFood>,
    pub logs: Vec<CardLog>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct CardFood {
    pub id: CardFoodId,
    pub draft: Draft,
    /// Sent back as it came, since the server reads fields this version may not know.
    pub source: CardSource,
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
#[serde(from = "DraftWire", into = "DraftWire")]
pub struct Draft {
    pub name: String,
    pub brand: Option<String>,
    pub categories: Vec<String>,
    pub default_portion: Option<DefaultPortion>,
    pub barcode: Option<String>,
    pub nutrients: Vec<DraftNutrient>,
    pub servings: Vec<Serving>,
}

#[derive(Serialize, Deserialize)]
struct DraftWire {
    name: String,
    brand: Option<String>,
    categories: Vec<String>,
    #[serde(
        default,
        deserialize_with = "amount::wire::deserialize_option",
        serialize_with = "amount::wire::serialize_option"
    )]
    default_quantity: Option<Decimal>,
    #[serde(default)]
    default_unit: Option<String>,
    barcode: Option<String>,
    nutrients: Vec<DraftNutrient>,
    servings: Vec<Serving>,
}

impl From<DraftWire> for Draft {
    fn from(wire: DraftWire) -> Self {
        Self {
            name: wire.name,
            brand: wire.brand,
            categories: wire.categories,
            default_portion: wire
                .default_quantity
                .zip(wire.default_unit)
                .map(|(amount, unit)| DefaultPortion::new(amount, unit)),
            barcode: wire.barcode,
            nutrients: wire.nutrients,
            servings: wire.servings,
        }
    }
}

impl From<Draft> for DraftWire {
    fn from(draft: Draft) -> Self {
        let (default_quantity, default_unit) = match draft.default_portion {
            Some(portion) => (Some(portion.amount), Some(portion.unit)),
            None => (None, None),
        };
        Self {
            name: draft.name,
            brand: draft.brand,
            categories: draft.categories,
            default_quantity,
            default_unit,
            barcode: draft.barcode,
            nutrients: draft.nutrients,
            servings: draft.servings,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct DraftNutrient {
    pub code: String,
    #[serde(with = "amount::wire")]
    pub amount_per_100g: Decimal,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct CardLog {
    pub id: CardLogId,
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
    NewFood { food_id: CardFoodId },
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

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CardWarning {
    NameDiffers,
    AmbiguousColumn,
    EnergyMismatch,
    ConvertedFromServing,
    BasisAssumed,
    SourcesDisagree,
    FoundByBarcode,
}

impl CardWarning {
    fn parse(raw: &str) -> Option<Self> {
        Some(match raw {
            "name_differs" => Self::NameDiffers,
            "ambiguous_column" => Self::AmbiguousColumn,
            "energy_mismatch" => Self::EnergyMismatch,
            "converted_from_serving" => Self::ConvertedFromServing,
            "basis_assumed" => Self::BasisAssumed,
            "sources_disagree" => Self::SourcesDisagree,
            "found_by_barcode" => Self::FoundByBarcode,
            _ => return None,
        })
    }

    pub fn key(self) -> &'static str {
        match self {
            Self::NameDiffers => "ChatWarningNameDiffers",
            Self::AmbiguousColumn => "ChatWarningAmbiguousColumn",
            Self::EnergyMismatch => "ChatWarningEnergyMismatch",
            Self::ConvertedFromServing => "ChatWarningConvertedFromServing",
            Self::BasisAssumed => "ChatWarningBasisAssumed",
            Self::SourcesDisagree => "ChatWarningSourcesDisagree",
            Self::FoundByBarcode => "ChatWarningFoundByBarcode",
        }
    }
}

/// The server's raw source, kept whole for round-tripping, with what the card uses parsed once.
#[derive(Clone, Debug, PartialEq)]
pub struct CardSource {
    raw: Value,
    url: Option<String>,
    origin: Origin,
    warnings: Vec<CardWarning>,
}

impl CardSource {
    fn parse(raw: Value) -> Self {
        let url = raw["source_url"].as_str().map(str::to_owned);
        let origin = match raw["kind"].as_str() {
            Some("web") => match url.as_deref().and_then(source_page) {
                Some((url, host)) => Origin::Online { url, host },
                None => Origin::Estimate,
            },
            Some("user") => Origin::User,
            Some("photo") => Origin::Photo,
            Some("saved") => Origin::Library,
            Some("copy") => Origin::Copy,
            _ => Origin::Estimate,
        };
        let warnings = raw["warnings"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|warning| CardWarning::parse(warning.as_str()?))
            .collect();
        Self {
            raw,
            url,
            origin,
            warnings,
        }
    }
}

impl Serialize for CardSource {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: serde::Serializer,
    {
        self.raw.serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for CardSource {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        Value::deserialize(deserializer).map(Self::parse)
    }
}

pub fn unit_of(code: &str) -> String {
    code.rsplit('_').next().unwrap_or_default().to_lowercase()
}

pub fn shown(raw: &str) -> String {
    amount::parse(raw).map_or_else(|| raw.to_owned(), |v| amount::trimmed(v, 2))
}

/// Chat drafts arrive as stored decimals, so signs and scientific spellings are already folded
/// into the value. Loading keeps negative numbers so the card can fail locally on save instead
/// of rejecting the whole reply; saving and previews drop them, as typed `amount::parse` once
/// did. Zero stays valid, and a nonnegative scientific spelling is accepted as its decimal.
pub(crate) fn draft_amount(value: Decimal) -> Option<Decimal> {
    (!value.is_sign_negative()).then_some(value)
}

impl Draft {
    pub fn portion(&self) -> Option<String> {
        self.default_portion.as_ref().map(DefaultPortion::display)
    }

    fn per_100g(&self) -> Vec<Nutrient> {
        self.nutrients
            .iter()
            .filter_map(|n| {
                Some(Nutrient {
                    code: n.code.clone(),
                    amount: amount::canonical_decimal(draft_amount(n.amount_per_100g)?),
                    unit: unit_of(&n.code),
                })
            })
            .collect()
    }
}

impl CardFood {
    pub fn origin(&self) -> Origin {
        self.source.origin.clone()
    }

    pub fn source_url(&self) -> Option<String> {
        self.source.url.clone()
    }

    pub fn warnings(&self) -> &[CardWarning] {
        &self.source.warnings
    }

    /// `None` when a number the assistant wrote can't be used.
    pub fn write(&self) -> Option<FoodWrite> {
        let draft = &self.draft;
        let nutrients = draft.nutrients.iter().map(|n| {
            Some(FoodNutrientWrite {
                code: n.code.clone(),
                amount_per_100g: draft_amount(n.amount_per_100g)?,
            })
        });
        let servings = draft.servings.iter().map(|s| {
            Some(ServingWrite {
                unit: s.unit.clone(),
                grams_per_unit: draft_amount(s.grams_per_unit)?,
            })
        });
        Some(FoodWrite {
            name: draft.name.clone(),
            brand: draft.brand.clone(),
            categories: draft.categories.clone(),
            default_portion: draft.default_portion.clone(),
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
        matches!(&self.item, CardItem::NewFood { food_id } if food_id == &food.id)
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
                .and_then(|s| draft_amount(s.grams_per_unit))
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

    pub fn food_saved(&mut self, card_id: &CardFoodId, product_id: &ProductId) {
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
            .map(|n| (n.code.clone(), n.amount_per_100g.to_string()))
            .collect::<Vec<_>>()
    };
    let servings = |d: &Draft| {
        d.servings
            .iter()
            .map(|s| (s.unit.clone(), s.grams_per_unit.to_string()))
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
