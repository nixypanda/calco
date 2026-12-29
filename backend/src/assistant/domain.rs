pub mod food_lookup;

use std::collections::HashSet;

use crate::catalog::domain::Barcode;
use crate::shared::amount::{Amount, InvalidAmount};

pub const MAX_CONVERSATION_TURNS: usize = 20;
pub const MAX_CONVERSATION_MESSAGE_CHARS: usize = 4_000;
pub const MAX_DRAFT_NAME_CHARS: usize = 500;
pub const MAX_DRAFT_CODE_CHARS: usize = 100;
pub const MAX_DRAFT_UNIT_CHARS: usize = 100;
pub const MAX_DRAFT_CATEGORIES: usize = 50;
pub const MAX_DRAFT_CATEGORY_CHARS: usize = 200;
pub const MAX_DRAFT_NUTRIENTS: usize = 100;
pub const MAX_DRAFT_SERVINGS: usize = 50;

const MAX_NUTRIENT_G: Amount = Amount::from_i64(100);
const MAX_NUTRIENT_MG: Amount = Amount::from_i64(100_000);
const MAX_NUTRIENT_UG: Amount = Amount::from_i64(100_000_000);
const MAX_NUTRIENT_KCAL: Amount = Amount::from_i64(1_000);
const MAX_NUTRIENT_OTHER: Amount = Amount::from_i64(100_000);
const MAX_SERVING_VALUE: Amount = Amount::from_i64(100_000);

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("assistant draft is invalid")]
pub struct DraftValidationError;

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum ConversationValidationError {
    #[error("conversation must contain a turn")]
    Empty,
    #[error("conversation has too many turns")]
    TooManyTurns,
    #[error("conversation message must not be empty")]
    EmptyMessage,
    #[error("conversation message is too long")]
    MessageTooLong,
    #[error("conversation barcode is invalid")]
    InvalidBarcode,
}

#[derive(Clone, PartialEq, Eq)]
pub struct Conversation {
    turns: Vec<ConversationTurn>,
}

impl Conversation {
    pub fn new(turns: Vec<ConversationTurn>) -> Result<Self, ConversationValidationError> {
        if turns.is_empty() {
            return Err(ConversationValidationError::Empty);
        }
        if turns.len() > MAX_CONVERSATION_TURNS {
            return Err(ConversationValidationError::TooManyTurns);
        }
        Ok(Self { turns })
    }

    pub fn turns(&self) -> &[ConversationTurn] {
        &self.turns
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct ConversationTurn {
    role: ConversationRole,
    text: String,
}

impl ConversationTurn {
    pub fn new(
        role: ConversationRole,
        text: impl Into<String>,
    ) -> Result<Self, ConversationValidationError> {
        let text = text.into().trim().to_owned();
        if text.is_empty() {
            return Err(ConversationValidationError::EmptyMessage);
        }
        if text.chars().count() > MAX_CONVERSATION_MESSAGE_CHARS {
            return Err(ConversationValidationError::MessageTooLong);
        }
        Ok(Self { role, text })
    }

    /// A user's message may be nothing but photos or a scanned barcode. Notes
    /// about them stay in the text, so later turns still say what was sent when.
    pub fn with_attachments(
        text: &str,
        photos: usize,
        barcode: Option<&Barcode>,
    ) -> Result<Self, ConversationValidationError> {
        let text = text.trim();
        if text.chars().count() > MAX_CONVERSATION_MESSAGE_CHARS {
            return Err(ConversationValidationError::MessageTooLong);
        }
        let barcode = barcode.map(|code| format!("[scanned barcode {}]", code.0));
        let photos = (photos > 0).then(|| format!("[photos attached: {photos}]"));
        let text = [barcode, photos, Some(text.to_owned())]
            .into_iter()
            .flatten()
            .filter(|part| !part.is_empty())
            .collect::<Vec<_>>()
            .join(" ");
        if text.is_empty() {
            return Err(ConversationValidationError::EmptyMessage);
        }
        Ok(Self {
            role: ConversationRole::User,
            text,
        })
    }

    pub fn role(&self) -> ConversationRole {
        self.role
    }

    pub fn text(&self) -> &str {
        &self.text
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConversationRole {
    User,
    Assistant,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FoodDraft {
    name: String,
    brand: Option<String>,
    categories: Vec<String>,
    default_quantity: Option<Amount>,
    default_unit: Option<String>,
    barcode: Option<String>,
    nutrients: Vec<DraftNutrient>,
    servings: Vec<DraftServing>,
}

pub struct FoodDraftBuilder {
    name: String,
    brand: Option<String>,
    categories: Vec<String>,
    default_quantity: Option<Amount>,
    default_unit: Option<String>,
    barcode: Option<String>,
    nutrients: Vec<DraftNutrient>,
    servings: Vec<DraftServing>,
}

impl From<FoodDraft> for FoodDraftBuilder {
    fn from(draft: FoodDraft) -> Self {
        Self {
            name: draft.name,
            brand: draft.brand,
            categories: draft.categories,
            default_quantity: draft.default_quantity,
            default_unit: draft.default_unit,
            barcode: draft.barcode,
            nutrients: draft.nutrients,
            servings: draft.servings,
        }
    }
}

impl FoodDraftBuilder {
    pub(crate) fn name(mut self, name: String) -> Self {
        self.name = name;
        self
    }

    pub fn new(name: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            brand: None,
            categories: Vec::new(),
            default_quantity: None,
            default_unit: None,
            barcode: None,
            nutrients: Vec::new(),
            servings: Vec::new(),
        }
    }

    pub fn brand(mut self, brand: impl Into<String>) -> Self {
        self.brand = Some(brand.into());
        self
    }

    pub(crate) fn optional_brand(mut self, brand: Option<String>) -> Self {
        self.brand = brand;
        self
    }

    pub fn categories<I, S>(mut self, categories: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        self.categories = categories.into_iter().map(Into::into).collect();
        self
    }

    pub fn default_quantity(mut self, quantity: Amount, unit: impl Into<String>) -> Self {
        self.default_quantity = Some(quantity);
        self.default_unit = Some(unit.into());
        self
    }

    pub(crate) fn optional_default_quantity(
        mut self,
        quantity: Option<Amount>,
        unit: Option<String>,
    ) -> Self {
        self.default_quantity = quantity;
        self.default_unit = unit;
        self
    }

    pub(crate) fn barcode(mut self, barcode: Option<String>) -> Self {
        self.barcode = barcode;
        self
    }

    pub fn nutrients(mut self, nutrients: impl IntoIterator<Item = DraftNutrient>) -> Self {
        self.nutrients = nutrients.into_iter().collect();
        self
    }

    pub fn servings(mut self, servings: impl IntoIterator<Item = DraftServing>) -> Self {
        self.servings = servings.into_iter().collect();
        self
    }

    pub fn build(self) -> Result<FoodDraft, DraftValidationError> {
        let Self {
            name,
            brand,
            categories,
            default_quantity,
            default_unit,
            barcode,
            nutrients,
            servings,
        } = self;
        if categories.len() > MAX_DRAFT_CATEGORIES
            || nutrients.len() > MAX_DRAFT_NUTRIENTS
            || servings.len() > MAX_DRAFT_SERVINGS
            || categories
                .iter()
                .any(|value| value.chars().count() > MAX_DRAFT_CATEGORY_CHARS)
        {
            return Err(DraftValidationError);
        }
        let name = bounded_text(name, MAX_DRAFT_NAME_CHARS)?;
        let brand = optional_bounded_text(brand, MAX_DRAFT_NAME_CHARS)?;
        let default_unit = optional_bounded_text(default_unit, MAX_DRAFT_UNIT_CHARS)?;
        let barcode = barcode
            .map(|value| Barcode::new(&value).map(|code| code.0))
            .transpose()
            .map_err(|_| DraftValidationError)?;
        if default_quantity.is_some_and(|value| value <= Amount::ZERO)
            || default_quantity.is_some() != default_unit.is_some()
        {
            return Err(DraftValidationError);
        }
        if let Some(unit) = default_unit.as_deref()
            && unit != "g"
            && !servings.iter().any(|serving| serving.unit == unit)
        {
            return Err(DraftValidationError);
        }
        let mut normalized_categories = Vec::new();
        for category in categories {
            let category = category.trim().to_lowercase();
            if !category.is_empty() && !normalized_categories.contains(&category) {
                normalized_categories.push(category);
            }
        }
        let mut codes = HashSet::new();
        if nutrients
            .iter()
            .any(|value| !codes.insert(value.code.clone()))
        {
            return Err(DraftValidationError);
        }
        let mut serving_units = HashSet::new();
        if servings
            .iter()
            .any(|value| !serving_units.insert(value.unit.clone()))
        {
            return Err(DraftValidationError);
        }
        Ok(FoodDraft {
            name,
            brand,
            categories: normalized_categories,
            default_quantity,
            default_unit,
            barcode,
            nutrients,
            servings,
        })
    }
}

impl FoodDraft {
    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn brand(&self) -> Option<&str> {
        self.brand.as_deref()
    }

    pub fn categories(&self) -> &[String] {
        &self.categories
    }

    pub fn default_quantity(&self) -> Option<Amount> {
        self.default_quantity
    }

    pub fn default_unit(&self) -> Option<&str> {
        self.default_unit.as_deref()
    }

    pub fn barcode(&self) -> Option<&str> {
        self.barcode.as_deref()
    }

    /// Starts from this food, so a change keeps everything it doesn't mention.
    pub fn to_builder(&self) -> FoodDraftBuilder {
        FoodDraftBuilder::from(self.clone())
    }

    /// Moves the changes made since `before` onto `current`, a newer version of
    /// the same food.
    pub fn rebased(&self, before: &Self, current: &Self) -> Self {
        fn field<T: Clone + PartialEq>(mine: &T, before: &T, current: &T) -> T {
            if mine == before { current } else { mine }.clone()
        }
        fn rows<T: Clone + PartialEq>(
            mine: &[T],
            before: &[T],
            current: &[T],
            same: fn(&T, &T) -> bool,
        ) -> Vec<T> {
            let find = |rows: &[T], row: &T| rows.iter().find(|other| same(other, row)).cloned();
            let untouched = |row: &T| find(mine, row) == find(before, row);
            let mut merged: Vec<T> = current
                .iter()
                .filter_map(|row| {
                    if untouched(row) {
                        Some(row.clone())
                    } else {
                        find(mine, row)
                    }
                })
                .collect();
            for row in mine {
                if !untouched(row) && find(&merged, row).is_none() {
                    merged.push(row.clone());
                }
            }
            merged
        }

        let servings = rows(
            &self.servings,
            &before.servings,
            &current.servings,
            |left, right| left.unit == right.unit,
        );
        let portion = |draft: &Self| (draft.default_quantity, draft.default_unit.clone());
        let (default_quantity, default_unit) =
            Some(field(&portion(self), &portion(before), &portion(current)))
                .filter(|(_, unit)| {
                    unit.as_deref().is_some_and(|unit| {
                        unit == "g" || servings.iter().any(|serving| serving.unit == unit)
                    })
                })
                .unwrap_or_default();
        Self {
            name: field(&self.name, &before.name, &current.name),
            brand: field(&self.brand, &before.brand, &current.brand),
            categories: field(&self.categories, &before.categories, &current.categories),
            default_quantity,
            default_unit,
            barcode: field(&self.barcode, &before.barcode, &current.barcode),
            nutrients: rows(
                &self.nutrients,
                &before.nutrients,
                &current.nutrients,
                |left, right| left.code == right.code,
            ),
            servings,
        }
    }

    /// `None` for a unit this food has no weight for.
    pub fn grams(&self, quantity: Amount, unit: &str) -> Option<Result<Amount, InvalidAmount>> {
        let grams_per_unit = match unit {
            "g" => Amount::from_i64(1),
            "kg" => Amount::from_i64(1_000),
            "mg" => Amount::from_scaled(1, 3),
            "ug" => Amount::from_scaled(1, 6),
            _ => {
                self.servings
                    .iter()
                    .find(|serving| serving.unit == unit)?
                    .grams_per_unit
            }
        };
        Some(quantity.checked_mul(grams_per_unit))
    }

    pub fn nutrients(&self) -> &[DraftNutrient] {
        &self.nutrients
    }

    pub fn servings(&self) -> &[DraftServing] {
        &self.servings
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DraftNutrient {
    code: String,
    amount_per_100g: Amount,
}

impl DraftNutrient {
    pub fn new(code: String, amount_per_100g: Amount) -> Result<Self, DraftValidationError> {
        let code = bounded_text(code, MAX_DRAFT_CODE_CHARS)?;
        if amount_per_100g < Amount::ZERO {
            return Err(DraftValidationError);
        }
        Ok(Self {
            code,
            amount_per_100g: amount_per_100g.round_dp(6),
        })
    }

    pub fn code(&self) -> &str {
        &self.code
    }

    pub fn amount_per_100g(&self) -> Amount {
        self.amount_per_100g
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DraftServing {
    unit: String,
    grams_per_unit: Amount,
}

impl DraftServing {
    pub fn new(unit: String, grams_per_unit: Amount) -> Result<Self, DraftValidationError> {
        let unit = bounded_text(unit, MAX_DRAFT_UNIT_CHARS)?;
        if grams_per_unit <= Amount::ZERO || grams_per_unit > MAX_SERVING_VALUE {
            return Err(DraftValidationError);
        }
        Ok(Self {
            unit,
            grams_per_unit: grams_per_unit.round_dp(6),
        })
    }

    pub fn unit(&self) -> &str {
        &self.unit
    }

    pub fn grams_per_unit(&self) -> Amount {
        self.grams_per_unit
    }
}

pub(crate) fn maximum_nutrient(unit: &str) -> Amount {
    match unit.to_ascii_lowercase().as_str() {
        "g" => MAX_NUTRIENT_G,
        "mg" => MAX_NUTRIENT_MG,
        "ug" | "µg" => MAX_NUTRIENT_UG,
        "kcal" => MAX_NUTRIENT_KCAL,
        _ => MAX_NUTRIENT_OTHER,
    }
}

fn bounded_text(value: String, maximum: usize) -> Result<String, DraftValidationError> {
    let value = value.trim().to_owned();
    if value.is_empty() || value.chars().count() > maximum {
        return Err(DraftValidationError);
    }
    Ok(value)
}

fn optional_bounded_text(
    value: Option<String>,
    maximum: usize,
) -> Result<Option<String>, DraftValidationError> {
    value.map(|value| bounded_text(value, maximum)).transpose()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn conversation_is_non_empty_and_bounded() {
        assert!(matches!(
            Conversation::new(vec![]),
            Err(ConversationValidationError::Empty)
        ));
        let long = "x".repeat(MAX_CONVERSATION_MESSAGE_CHARS + 1);
        assert!(matches!(
            ConversationTurn::new(ConversationRole::User, long),
            Err(ConversationValidationError::MessageTooLong)
        ));
    }

    #[test]
    fn draft_builder_enforces_default_quantity_and_duplicate_code_invariants() {
        assert!(matches!(
            FoodDraftBuilder::new("Dal")
                .optional_default_quantity(Some(Amount::ONE), None)
                .build(),
            Err(DraftValidationError)
        ));

        let nutrient = DraftNutrient::new("PROTEIN_G".into(), Amount::ONE).unwrap();
        assert!(matches!(
            FoodDraftBuilder::new("Dal")
                .nutrients([nutrient.clone(), nutrient])
                .build(),
            Err(DraftValidationError)
        ));
    }
}
