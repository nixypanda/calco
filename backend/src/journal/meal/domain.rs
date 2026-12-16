use crate::shared::amount::Amount;
use async_trait::async_trait;
use chrono::{DateTime, Utc};
use uuid::Uuid;

use crate::catalog::domain::calculation::{CalculatedNutrition, NutrientAmount, Quantity};
use crate::catalog::domain::units::UnitConverter;
use crate::catalog::domain::{NutrientCode, Product, ProductId, UnitCode, compare_nutrient_codes};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct MealId(pub Uuid);

impl Default for MealId {
    fn default() -> Self {
        Self::new()
    }
}

impl MealId {
    pub fn new() -> Self {
        Self(Uuid::new_v4())
    }
}

impl From<Uuid> for MealId {
    fn from(id: Uuid) -> Self {
        Self(id)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MealName(String);

impl MealName {
    pub fn new(value: &str) -> Result<Self, JournalError> {
        let trimmed = value.trim();
        if trimmed.is_empty() {
            return Err(JournalError::Validation("meal name is required".into()));
        }
        Ok(Self(trimmed.to_string()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub fn into_inner(self) -> String {
        self.0
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MealNotes(pub String);

#[derive(Debug, Clone)]
pub enum MealComponentItem {
    Product(ProductId),
}

#[derive(Debug, Clone)]
pub struct MealComponent {
    pub id: Uuid,
    pub item: MealComponentItem,
    pub quantity_amount: Amount,
    pub quantity_unit: UnitCode,
}

impl MealComponent {
    pub fn new(item: MealComponentItem, quantity: Quantity) -> Self {
        let (quantity_amount, quantity_unit) = quantity.into_parts();
        Self {
            id: Uuid::new_v4(),
            item,
            quantity_amount,
            quantity_unit,
        }
    }
}

#[derive(Debug, Clone)]
pub struct Meal {
    pub id: MealId,
    pub user_id: Uuid,
    pub name: MealName,
    pub notes: Option<MealNotes>,
    pub total_quantity_amount: Option<Amount>,
    pub total_quantity_unit: Option<UnitCode>,
    pub components: Vec<MealComponent>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

impl Meal {
    pub fn create(
        user_id: Uuid,
        name: String,
        notes: Option<String>,
        total_quantity_amount: Option<Amount>,
        total_quantity_unit: Option<UnitCode>,
        components: Vec<MealComponent>,
        now: DateTime<Utc>,
    ) -> Result<Self, JournalError> {
        let name = MealName::new(&name)?;
        validate_meal_components(&components)?;

        Ok(Self {
            id: MealId::new(),
            user_id,
            name,
            notes: notes.map(MealNotes),
            total_quantity_amount,
            total_quantity_unit,
            components,
            created_at: now,
            updated_at: now,
        })
    }

    pub fn update(
        &self,
        name: Option<String>,
        notes: Option<Option<String>>,
        total_quantity_amount: Option<Option<Amount>>,
        total_quantity_unit: Option<Option<UnitCode>>,
        components: Option<Vec<MealComponent>>,
        now: DateTime<Utc>,
    ) -> Result<Self, JournalError> {
        let name = match name {
            Some(name) => MealName::new(&name)?,
            None => self.name.clone(),
        };
        let components = match components {
            Some(components) => {
                validate_meal_components(&components)?;
                components
            }
            None => self.components.clone(),
        };
        Ok(Self {
            id: self.id,
            user_id: self.user_id,
            name,
            notes: notes
                .map(|n| n.map(MealNotes))
                .unwrap_or(self.notes.clone()),
            total_quantity_amount: total_quantity_amount.unwrap_or(self.total_quantity_amount),
            total_quantity_unit: total_quantity_unit.unwrap_or(self.total_quantity_unit.clone()),
            components,
            created_at: self.created_at,
            updated_at: now,
        })
    }

    pub fn is_owned_by(&self, user_id: Uuid) -> bool {
        self.user_id == user_id
    }

    pub fn quantity_to_grams(
        &self,
        quantity: &Quantity,
        unit_converter: &UnitConverter,
    ) -> Result<Amount, String> {
        let amount = quantity.amount();
        let unit = quantity.unit();
        if let Some(grams) = unit_converter.mass_to_grams(amount, unit) {
            return Ok(grams);
        }
        match (&self.total_quantity_amount, &self.total_quantity_unit) {
            (Some(total_amount), Some(total_unit))
                if total_unit.0 == unit.0 && *total_amount > Amount::ZERO =>
            {
                Ok(amount / *total_amount * self.declared_grams(unit_converter)?)
            }
            _ => Err(format!(
                "cannot convert {} {} to grams for meal logging",
                amount, unit.0
            )),
        }
    }

    fn declared_grams(&self, unit_converter: &UnitConverter) -> Result<Amount, String> {
        match (&self.total_quantity_amount, &self.total_quantity_unit) {
            (Some(amount), Some(unit)) if *amount > Amount::ZERO => {
                unit_converter.mass_to_grams(*amount, unit).ok_or_else(|| {
                    "meal total quantity must be defined in a mass unit for non-mass logging".into()
                })
            }
            _ => Err(
                "meal total quantity must be defined in a mass unit for non-mass logging".into(),
            ),
        }
    }

    pub fn nutrition_for(
        &self,
        scale_quantity: &Quantity,
        products: &[(ProductId, Product)],
        unit_converter: &UnitConverter,
    ) -> Result<CalculatedNutrition, String> {
        let scale_grams = self.quantity_to_grams(scale_quantity, unit_converter)?;

        let mut total_nutrients: Vec<(NutrientCode, Amount, UnitCode)> = Vec::new();
        let mut total_component_grams = Amount::ZERO;

        for component in &self.components {
            match &component.item {
                MealComponentItem::Product(product_id) => {
                    let product = products
                        .iter()
                        .find(|(id, _)| id == product_id)
                        .map(|(_, product)| product)
                        .ok_or_else(|| {
                            format!("product {} in meal {} not found", product_id.0, self.id.0)
                        })?;

                    let component_qty =
                        Quantity::new(component.quantity_amount, component.quantity_unit.clone())
                            .map_err(|e| e.to_string())?;
                    let component_grams =
                        product.quantity_to_grams(&component_qty, unit_converter)?;
                    total_component_grams += component_grams;

                    let contribution_ratio = component_grams / Amount::from_scaled(100, 0);
                    for pn in &product.nutrients {
                        let contributed_amount = pn.amount_per_100g.value() * contribution_ratio;
                        match total_nutrients
                            .iter_mut()
                            .find(|(code, _, _)| code == &pn.nutrient_code)
                        {
                            Some((_, existing_amount, _)) => *existing_amount += contributed_amount,
                            None => total_nutrients.push((
                                pn.nutrient_code.clone(),
                                contributed_amount,
                                pn.unit.clone(),
                            )),
                        }
                    }
                }
            }
        }

        if total_component_grams <= Amount::ZERO {
            return Err("meal total quantity must be positive".into());
        }

        total_nutrients.sort_by(|left, right| compare_nutrient_codes(&left.0.0, &right.0.0));

        let scale_factor = scale_grams / total_component_grams;
        Ok(CalculatedNutrition {
            amounts: total_nutrients
                .into_iter()
                .map(|(code, amount, unit)| NutrientAmount {
                    nutrient_code: code,
                    amount: amount * scale_factor,
                    unit,
                })
                .collect(),
        })
    }
}

fn validate_meal_components(components: &[MealComponent]) -> Result<(), JournalError> {
    if components.is_empty() {
        return Err(JournalError::Validation(
            "meal must have at least one component".into(),
        ));
    }
    Ok(())
}

pub use crate::journal::error::JournalError;

#[async_trait]
pub trait MealRepo: Send + Sync {
    async fn create(&self, meal: &Meal) -> Result<(), JournalError>;
    async fn find_by_id(&self, id: MealId) -> Result<Option<Meal>, JournalError>;
    async fn list_all(&self) -> Result<Vec<Meal>, JournalError>;
    async fn update(&self, meal: &Meal) -> Result<(), JournalError>;
    async fn delete(&self, id: MealId) -> Result<(), JournalError>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct MealPolicy;

impl MealPolicy {
    pub fn authorize_view(&self, _actor_id: Uuid, _meal: &Meal) -> Result<(), JournalError> {
        Ok(())
    }

    pub fn authorize_mutation(&self, actor_id: Uuid, meal: &Meal) -> Result<(), JournalError> {
        if meal.is_owned_by(actor_id) {
            Ok(())
        } else {
            Err(JournalError::Forbidden(
                "only the creator may modify this meal".into(),
            ))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    use uuid::Uuid;

    fn sample_component() -> MealComponent {
        MealComponent::new(
            MealComponentItem::Product(ProductId(Uuid::nil())),
            Quantity::new(Amount::ONE, UnitCode("g".into())).unwrap(),
        )
    }

    fn make_meal(total_amount: Option<Amount>, total_unit: Option<UnitCode>) -> Meal {
        Meal::create(
            Uuid::nil(),
            "Meal".into(),
            None,
            total_amount,
            total_unit,
            vec![sample_component()],
            Utc::now(),
        )
        .expect("meal should be valid")
    }

    fn mass_converter() -> UnitConverter {
        UnitConverter::from_entries([
            ("g".to_string(), Amount::ONE),
            ("kg".to_string(), Amount::from_scaled(1000, 0)),
        ])
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(128))]

        // Property: Serving quantities fail gram conversion even when the meal declares
        // a matching positive serving total, because that total supplies no mass conversion.
        // Why: A serving count alone must not be mistaken for a known weight in grams.
        #[test]
        fn meal_quantity_to_grams_non_mass_matching_total_errors(
            amount in 1i64..=1_000_000i64,
            total_amount in 1i64..=1_000_000i64,
        ) {
            let amount = Amount::from_scaled(amount, 0);
            let total_amount = Amount::from_scaled(total_amount, 0);
            let meal = make_meal(Some(total_amount), Some(UnitCode("serving".into())));
            let uc = mass_converter();
            let quantity = Quantity::new(amount, UnitCode("serving".into())).unwrap();
            prop_assert!(meal.quantity_to_grams(&quantity, &uc).is_err());
        }

        // Property: Declared grams rejects missing totals, zero-gram totals, and positive
        // totals expressed in servings.
        // Why: Weight-dependent calculations require a known, positive mass total.
        #[test]
        fn meal_declared_grams_rejects_non_mass_or_missing_total(
            total_amount in 0i64..=1_000_000i64,
        ) {
            let uc = mass_converter();
            let meal = make_meal(None, None);
            prop_assert!(meal.declared_grams(&uc).is_err());

            let meal = make_meal(Some(Amount::ZERO), Some(UnitCode("g".into())));
            prop_assert!(meal.declared_grams(&uc).is_err());

            let meal = make_meal(
                Some(Amount::from_scaled(total_amount.max(1), 0)),
                Some(UnitCode("serving".into())),
            );
            prop_assert!(meal.declared_grams(&uc).is_err());
        }
    }
}
