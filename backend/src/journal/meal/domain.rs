use crate::shared::amount::{Amount, InvalidAmount};
use async_trait::async_trait;
use chrono::{DateTime, Utc};
use uuid::Uuid;

use crate::catalog::domain::calculation::{
    CalculatedNutrition, NutrientAmount, NutritionError, Quantity,
};
use crate::catalog::domain::limits::{check_entered_quantity, is_resent_amount};
use crate::catalog::domain::units::UnitConverter;
use crate::catalog::domain::{NutrientCode, Product, ProductId, UnitCode, compare_nutrient_codes};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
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

#[derive(Debug, Clone, PartialEq, Eq)]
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
        check_component_amounts(&components, &[])?;
        if let Some(amount) = total_quantity_amount {
            check_entered_quantity("total quantity", amount)?;
        }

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
                check_component_amounts(&components, &self.components)?;
                components
            }
            None => self.components.clone(),
        };
        let mut total_quantity_amount = total_quantity_amount;
        if let Some(Some(amount)) = total_quantity_amount {
            let is_resent = self
                .total_quantity_amount
                .is_some_and(|stored| is_resent_amount(amount, stored))
                && total_quantity_unit
                    .as_ref()
                    .is_none_or(|unit| *unit == self.total_quantity_unit);
            if is_resent {
                total_quantity_amount = None;
            } else {
                check_entered_quantity("total quantity", amount)?;
            }
        }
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

    pub fn has_same_total(&self, other: &Self) -> bool {
        self.total_quantity_unit == other.total_quantity_unit
            && match (self.total_quantity_amount, other.total_quantity_amount) {
                (Some(amount), Some(other)) => is_resent_amount(amount, other),
                (amount, other) => amount == other,
            }
    }

    pub fn is_owned_by(&self, user_id: Uuid) -> bool {
        self.user_id == user_id
    }

    pub fn quantity_to_grams(
        &self,
        quantity: &Quantity,
        unit_converter: &UnitConverter,
    ) -> Result<Amount, NutritionError> {
        let amount = quantity.amount();
        let unit = quantity.unit();
        if let Some(grams) = unit_converter.mass_to_grams(amount, unit) {
            return Ok(grams?);
        }
        match (&self.total_quantity_amount, &self.total_quantity_unit) {
            (Some(total_amount), Some(total_unit))
                if total_unit.0 == unit.0 && *total_amount > Amount::ZERO =>
            {
                Ok(amount
                    .checked_div(*total_amount)?
                    .checked_mul(self.declared_grams(unit_converter)?)?)
            }
            _ => Err(NutritionError::Unavailable(format!(
                "cannot convert {} {} to grams for meal logging",
                amount, unit.0
            ))),
        }
    }

    fn declared_grams(&self, unit_converter: &UnitConverter) -> Result<Amount, NutritionError> {
        match (&self.total_quantity_amount, &self.total_quantity_unit) {
            (Some(amount), Some(unit)) if *amount > Amount::ZERO => {
                match unit_converter.mass_to_grams(*amount, unit) {
                    Some(grams) => Ok(grams?),
                    None => Err(non_mass_total()),
                }
            }
            _ => Err(non_mass_total()),
        }
    }

    pub fn nutrition_for(
        &self,
        scale_quantity: &Quantity,
        products: &[(ProductId, Product)],
        unit_converter: &UnitConverter,
    ) -> Result<CalculatedNutrition, NutritionError> {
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
                            NutritionError::Unavailable(format!(
                                "product {} in meal {} not found",
                                product_id.0, self.id.0
                            ))
                        })?;

                    let component_qty =
                        Quantity::new(component.quantity_amount, component.quantity_unit.clone())
                            .map_err(|e| NutritionError::Unavailable(e.to_string()))?;
                    let component_grams =
                        product.quantity_to_grams(&component_qty, unit_converter)?;
                    total_component_grams = total_component_grams.checked_add(component_grams)?;

                    let contribution_ratio =
                        component_grams.checked_div(Amount::from_scaled(100, 0))?;
                    for pn in &product.nutrients {
                        let contributed_amount =
                            pn.amount_per_100g.value().checked_mul(contribution_ratio)?;
                        match total_nutrients
                            .iter_mut()
                            .find(|(code, _, _)| code == &pn.nutrient_code)
                        {
                            Some((_, existing_amount, _)) => {
                                *existing_amount =
                                    existing_amount.checked_add(contributed_amount)?;
                            }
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
            return Err(NutritionError::Unavailable(
                "meal total quantity must be positive".into(),
            ));
        }

        total_nutrients.sort_by(|left, right| compare_nutrient_codes(&left.0.0, &right.0.0));

        let scale_factor = scale_grams.checked_div(total_component_grams)?;
        Ok(CalculatedNutrition {
            amounts: total_nutrients
                .into_iter()
                .map(|(code, amount, unit)| {
                    Ok(NutrientAmount {
                        nutrient_code: code,
                        amount: amount.checked_mul(scale_factor)?,
                        unit,
                    })
                })
                .collect::<Result<_, InvalidAmount>>()?,
        })
    }

    /// Nutrition for the meal's declared total quantity. None when the meal has no
    /// total quantity, or when any component product is missing from `products`.
    pub fn declared_nutrition(
        &self,
        products: &[(ProductId, Product)],
        unit_converter: &UnitConverter,
    ) -> Option<CalculatedNutrition> {
        self.try_declared_nutrition(products, unit_converter)?.ok()
    }

    /// Whether the declared nutrition can't be shown because the amounts overflow,
    /// not merely because a unit doesn't convert.
    pub fn is_out_of_range(
        &self,
        products: &[(ProductId, Product)],
        unit_converter: &UnitConverter,
    ) -> bool {
        matches!(
            self.try_declared_nutrition(products, unit_converter),
            Some(Err(NutritionError::OutOfRange))
        )
    }

    fn try_declared_nutrition(
        &self,
        products: &[(ProductId, Product)],
        unit_converter: &UnitConverter,
    ) -> Option<Result<CalculatedNutrition, NutritionError>> {
        let amount = self.total_quantity_amount?;
        let unit = self.total_quantity_unit.clone()?;
        let quantity = Quantity::new(amount, unit).ok()?;
        Some(self.nutrition_for(&quantity, products, unit_converter))
    }
}

fn non_mass_total() -> NutritionError {
    NutritionError::Unavailable(
        "meal total quantity must be defined in a mass unit for non-mass logging".into(),
    )
}

fn validate_meal_components(components: &[MealComponent]) -> Result<(), JournalError> {
    if components.is_empty() {
        return Err(JournalError::Validation(
            "meal must have at least one component".into(),
        ));
    }
    Ok(())
}

fn check_component_amounts(
    components: &[MealComponent],
    stored: &[MealComponent],
) -> Result<(), JournalError> {
    for component in components {
        let MealComponentItem::Product(product_id) = &component.item;
        let is_resent = stored.iter().any(|stored| {
            let MealComponentItem::Product(stored_id) = &stored.item;
            product_id == stored_id
                && component.quantity_unit == stored.quantity_unit
                && is_resent_amount(component.quantity_amount, stored.quantity_amount)
        });
        if !is_resent {
            check_entered_quantity("component quantity", component.quantity_amount)?;
        }
    }
    Ok(())
}

pub use crate::journal::error::JournalError;

/// Search-facing summary of a meal: its id and name, without components.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MealSearchFields {
    pub id: MealId,
    pub name: MealName,
}

#[async_trait]
pub trait MealRepo: Send + Sync {
    async fn create(&self, meal: &Meal) -> Result<(), JournalError>;
    async fn find_by_id(&self, id: MealId) -> Result<Option<Meal>, JournalError>;
    async fn list_all(&self) -> Result<Vec<Meal>, JournalError>;
    /// Id and name of every meal, without components.
    async fn list_all_names(&self) -> Result<Vec<MealSearchFields>, JournalError>;
    /// Full meals (with components) for the given ids. Missing ids are omitted;
    /// order is unspecified.
    async fn list_by_ids(&self, ids: &[MealId]) -> Result<Vec<Meal>, JournalError>;
    /// Fails with `Conflict` and writes nothing if the stored meal is no longer the
    /// version `replacing` was read from.
    async fn update(&self, meal: &Meal, replacing: &Meal) -> Result<(), JournalError>;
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
    use crate::catalog::domain::{
        AmountPer100g, ProductName, ProductNutrient, ProductOrigin, ProductVisibility,
    };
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

    fn energy_product(product_id: Uuid, kcal_per_100g: i64) -> Product {
        Product {
            id: ProductId(product_id),
            origin: ProductOrigin::Custom {
                user_id: Uuid::nil(),
                barcode: None,
            },
            visibility: ProductVisibility::Global,
            name: ProductName::new("Test Food").unwrap(),
            brand: None,
            categories: vec![],
            default_quantity: Some(Amount::from_scaled(100, 0)),
            default_unit: Some(UnitCode("g".into())),
            nutrients: vec![ProductNutrient {
                nutrient_code: NutrientCode("ENERGY_KCAL".into()),
                amount_per_100g: AmountPer100g::new(Amount::from(kcal_per_100g)).unwrap(),
                unit: UnitCode("kcal".into()),
                source: None,
                confidence: None,
            }],
            servings: vec![],
            source_url: None,
            created_at: Utc::now(),
            updated_at: Utc::now(),
        }
    }

    #[test]
    fn meal_declared_nutrition_uses_declared_total_quantity() {
        // One 1 g component of a 100 kcal / 100 g product, declared as a 2 g
        // total: the declared total scales the component's 1 kcal to 2 kcal.
        let meal = make_meal(Some(Amount::from(2)), Some(UnitCode("g".into())));
        let products = vec![(ProductId(Uuid::nil()), energy_product(Uuid::nil(), 100))];

        let nutrition = meal
            .declared_nutrition(&products, &mass_converter())
            .expect("all component products are present");
        assert_eq!(nutrition.amounts.len(), 1);
        assert_eq!(nutrition.amounts[0].nutrient_code.0, "ENERGY_KCAL");
        assert_eq!(nutrition.amounts[0].amount, Amount::from(2));
    }

    #[test]
    fn meal_declared_nutrition_is_none_when_a_component_product_is_missing() {
        let present_id = Uuid::new_v4();
        let missing_id = Uuid::new_v4();
        let meal = Meal::create(
            Uuid::nil(),
            "Meal".into(),
            None,
            Some(Amount::from(2)),
            Some(UnitCode("g".into())),
            vec![
                MealComponent::new(
                    MealComponentItem::Product(ProductId(present_id)),
                    Quantity::new(Amount::ONE, UnitCode("g".into())).unwrap(),
                ),
                MealComponent::new(
                    MealComponentItem::Product(ProductId(missing_id)),
                    Quantity::new(Amount::ONE, UnitCode("g".into())).unwrap(),
                ),
            ],
            Utc::now(),
        )
        .expect("meal should be valid");
        let products = vec![(ProductId(present_id), energy_product(present_id, 100))];

        assert!(
            meal.declared_nutrition(&products, &mass_converter())
                .is_none()
        );
    }

    #[test]
    fn meal_declared_nutrition_is_none_without_total_quantity() {
        let meal = make_meal(None, None);
        let products = vec![(ProductId(Uuid::nil()), energy_product(Uuid::nil(), 100))];

        assert!(
            meal.declared_nutrition(&products, &mass_converter())
                .is_none()
        );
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

            // Meals saved before totals had to be positive.
            let mut meal = make_meal(Some(Amount::ONE), Some(UnitCode("g".into())));
            meal.total_quantity_amount = Some(Amount::ZERO);
            prop_assert!(meal.declared_grams(&uc).is_err());

            let meal = make_meal(
                Some(Amount::from_scaled(total_amount.max(1), 0)),
                Some(UnitCode("serving".into())),
            );
            prop_assert!(meal.declared_grams(&uc).is_err());
        }
    }
}
