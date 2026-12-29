use crate::shared::amount::{Amount, InvalidAmount};
use async_trait::async_trait;
use chrono::{DateTime, NaiveDate, Utc};

use crate::shared::clock::stored_now;
use std::ops::Bound;
use std::str::FromStr;
use uuid::Uuid;

use crate::catalog::domain::calculation::{CalculatedNutrition, NutritionError, Quantity};
use crate::catalog::domain::limits::{check_entered_nutrient, check_entered_quantity};
use crate::catalog::domain::nutrient_codes::REQUIRED_MACROS;
use crate::catalog::domain::units::UnitConverter;
use crate::catalog::domain::{NutrientCatalog, NutrientCode, Product, ProductId, UnitCode};
use crate::journal::meal::domain::{Meal, MealId};

mod history;
pub use history::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct FoodLogId(pub Uuid);

impl Default for FoodLogId {
    fn default() -> Self {
        Self::new()
    }
}

impl FoodLogId {
    pub fn new() -> Self {
        Self(Uuid::new_v4())
    }
}

impl From<Uuid> for FoodLogId {
    fn from(id: Uuid) -> Self {
        Self(id)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IdempotencyKey(String);

impl IdempotencyKey {
    pub const MAX_LEN: usize = 128;

    pub fn new(raw: impl Into<String>) -> Result<Self, JournalError> {
        let value = raw.into();
        if value.trim().is_empty() {
            return Err(JournalError::Validation(
                "idempotency_key must not be blank".into(),
            ));
        }
        if value.chars().count() > Self::MAX_LEN {
            return Err(JournalError::Validation(format!(
                "idempotency_key must be at most {} characters",
                Self::MAX_LEN
            )));
        }
        if value.chars().any(char::is_control) {
            return Err(JournalError::Validation(
                "idempotency_key must not contain control characters".into(),
            ));
        }
        Ok(Self(value))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum MealSlot {
    Breakfast,
    Lunch,
    Dinner,
    Snack,
    LateNightSnack,
}

impl MealSlot {
    pub const ALL: [Self; 5] = [
        Self::Breakfast,
        Self::Lunch,
        Self::Dinner,
        Self::Snack,
        Self::LateNightSnack,
    ];

    pub fn as_str(&self) -> &'static str {
        match self {
            MealSlot::Breakfast => "breakfast",
            MealSlot::Lunch => "lunch",
            MealSlot::Dinner => "dinner",
            MealSlot::Snack => "snack",
            MealSlot::LateNightSnack => "late_night_snack",
        }
    }
}

impl FromStr for MealSlot {
    type Err = String;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "breakfast" => Ok(MealSlot::Breakfast),
            "lunch" => Ok(MealSlot::Lunch),
            "dinner" => Ok(MealSlot::Dinner),
            "snack" => Ok(MealSlot::Snack),
            "late_night_snack" => Ok(MealSlot::LateNightSnack),
            _ => Err(format!("invalid meal slot: {s}")),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum FoodLogItemRef {
    Product(ProductId),
    Meal(MealId),
}

/// How recently a user logged a meal: the latest log day and creation time.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MealLogRecency {
    pub meal_id: MealId,
    pub last_log_date: NaiveDate,
    pub last_logged_at: DateTime<Utc>,
}

/// How recently a user logged a product: the latest log day and creation time.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProductLogRecency {
    pub product_id: ProductId,
    pub last_log_date: NaiveDate,
    pub last_logged_at: DateTime<Utc>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FoodLogItemSnapshot {
    Product {
        id: ProductId,
        name: String,
        brand: Option<String>,
    },
    Meal {
        id: MealId,
        name: String,
    },
    AdHoc {
        name: String,
        brand: Option<String>,
    },
}

impl FoodLogItemSnapshot {
    pub fn from_product(product: &Product) -> Self {
        Self::Product {
            id: product.id,
            name: product.name.as_str().to_string(),
            brand: product.brand.as_ref().map(|brand| brand.0.clone()),
        }
    }

    pub fn from_meal(meal: &Meal) -> Self {
        Self::Meal {
            id: meal.id,
            name: meal.name.as_str().to_string(),
        }
    }

    pub fn ad_hoc(name: String, brand: Option<String>) -> Result<Self, JournalError> {
        let name = name.trim().to_string();
        if name.is_empty() {
            return Err(JournalError::Validation(
                "ad-hoc food name must not be blank".into(),
            ));
        }

        Ok(Self::AdHoc {
            name,
            brand: brand.and_then(|value| {
                let trimmed = value.trim().to_string();
                (!trimmed.is_empty()).then_some(trimmed)
            }),
        })
    }

    pub fn as_ref(&self) -> Option<FoodLogItemRef> {
        match self {
            Self::Product { id, .. } => Some(FoodLogItemRef::Product(*id)),
            Self::Meal { id, .. } => Some(FoodLogItemRef::Meal(*id)),
            Self::AdHoc { .. } => None,
        }
    }
}

#[derive(Debug, Clone)]
pub struct FoodLogNutrientSnapshot {
    pub nutrient_code: NutrientCode,
    pub amount: Amount,
    pub unit: UnitCode,
}

#[derive(Debug, Clone)]
pub struct FoodLog {
    id: FoodLogId,
    user_id: Uuid,
    log_date: NaiveDate,
    meal_slot: Option<MealSlot>,
    device_timezone: Option<String>,
    item: FoodLogItemSnapshot,
    quantity_amount: Amount,
    quantity_unit: UnitCode,
    nutrient_snapshots: Vec<FoodLogNutrientSnapshot>,
    notes: Option<String>,
    idempotency_key: Option<String>,
    request_fingerprint: Option<String>,
    created_at: DateTime<Utc>,
    updated_at: DateTime<Utc>,
}

#[derive(Debug)]
pub struct FoodLogBuilder {
    user_id: Uuid,
    log_date: NaiveDate,
    item: FoodLogItemSnapshot,
    quantity: Quantity,
    nutrition: CalculatedNutrition,
    meal_slot: Option<MealSlot>,
    device_timezone: Option<String>,
    notes: Option<String>,
    idempotency_key: Option<String>,
    request_fingerprint: Option<String>,
}

impl FoodLogBuilder {
    pub fn new(
        user_id: Uuid,
        log_date: NaiveDate,
        item: FoodLogItemSnapshot,
        quantity: Quantity,
        nutrition: CalculatedNutrition,
    ) -> Self {
        Self {
            user_id,
            log_date,
            item,
            quantity,
            nutrition,
            meal_slot: None,
            device_timezone: None,
            notes: None,
            idempotency_key: None,
            request_fingerprint: None,
        }
    }

    pub fn new_ad_hoc(
        user_id: Uuid,
        log_date: NaiveDate,
        name: String,
        brand: Option<String>,
        quantity: Quantity,
        nutrient_snapshots: Vec<FoodLogNutrientSnapshot>,
        nutrient_catalog: &NutrientCatalog,
    ) -> Result<Self, JournalError> {
        for snapshot in &nutrient_snapshots {
            let nutrient = nutrient_catalog
                .get(&snapshot.nutrient_code.0)
                .ok_or_else(|| {
                    JournalError::Validation(format!(
                        "unknown ad-hoc nutrient code: {}",
                        snapshot.nutrient_code.0
                    ))
                })?;
            if snapshot.unit != nutrient.unit {
                return Err(JournalError::Validation(format!(
                    "{} must use unit {}",
                    snapshot.nutrient_code.0, nutrient.unit.0
                )));
            }
        }
        if quantity.unit().0.trim().is_empty() {
            return Err(JournalError::Validation(
                "ad-hoc quantity unit must not be blank".into(),
            ));
        }
        validate_ad_hoc_nutrients(&nutrient_snapshots)?;
        check_entered_quantity("quantity", quantity.amount())?;
        for snapshot in &nutrient_snapshots {
            check_entered_nutrient(&snapshot.nutrient_code.0, snapshot.amount)?;
        }
        Ok(Self {
            user_id,
            log_date,
            item: FoodLogItemSnapshot::ad_hoc(name, brand)?,
            quantity,
            nutrition: CalculatedNutrition {
                amounts: nutrient_snapshots
                    .into_iter()
                    .map(
                        |snapshot| crate::catalog::domain::calculation::NutrientAmount {
                            nutrient_code: snapshot.nutrient_code,
                            amount: snapshot.amount,
                            unit: snapshot.unit,
                        },
                    )
                    .collect(),
            },
            meal_slot: None,
            device_timezone: None,
            notes: None,
            idempotency_key: None,
            request_fingerprint: None,
        })
    }

    pub fn meal_slot(mut self, meal_slot: Option<MealSlot>) -> Self {
        self.meal_slot = meal_slot;
        self
    }

    pub fn device_timezone(mut self, device_timezone: Option<String>) -> Self {
        self.device_timezone = device_timezone;
        self
    }

    pub fn notes(mut self, notes: Option<String>) -> Self {
        self.notes = notes;
        self
    }

    pub fn idempotency(mut self, key: IdempotencyKey, request_fingerprint: String) -> Self {
        self.idempotency_key = Some(key.as_str().to_owned());
        self.request_fingerprint = Some(request_fingerprint);
        self
    }

    pub fn build(self) -> FoodLog {
        let now = stored_now();
        let (quantity_amount, quantity_unit) = self.quantity.into_parts();

        FoodLog {
            id: FoodLogId::new(),
            user_id: self.user_id,
            log_date: self.log_date,
            meal_slot: self.meal_slot,
            device_timezone: self.device_timezone,
            item: self.item,
            quantity_amount,
            quantity_unit,
            nutrient_snapshots: snapshots_from_calculated(self.nutrition),
            notes: self.notes,
            idempotency_key: self.idempotency_key,
            request_fingerprint: self.request_fingerprint,
            created_at: now,
            updated_at: now,
        }
    }
}

#[derive(Debug, Clone)]
pub struct RecentFoodLogItem {
    pub item: FoodLogItemSnapshot,
    pub log_date: NaiveDate,
    pub meal_slot: Option<MealSlot>,
    pub quantity_amount: Amount,
    pub quantity_unit: UnitCode,
    pub nutrient_snapshots: Vec<FoodLogNutrientSnapshot>,
    pub top_quantities: Vec<QuantityUsage>,
    /// Time-decayed usage weight, summed over every log of this item in the
    /// requested range. Ranking input only; it is never serialized.
    pub score: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QuantityUsage {
    pub amount: Amount,
    pub unit: UnitCode,
    pub log_count: u32,
    pub score: u32,
}

#[derive(Debug, Clone)]
pub struct DateRange {
    pub start: Bound<NaiveDate>,
    pub end: Bound<NaiveDate>,
}

impl DateRange {
    pub fn inclusive(start: NaiveDate, end: NaiveDate) -> Result<Self, JournalError> {
        if start > end {
            return Err(JournalError::Validation(
                "from_date must be on or before to_date".into(),
            ));
        }

        Ok(Self {
            start: Bound::Included(start),
            end: Bound::Included(end),
        })
    }

    pub fn inclusive_to_exclusive(start: NaiveDate, end: NaiveDate) -> Result<Self, JournalError> {
        if start >= end {
            return Err(JournalError::Validation(
                "start_date must be before end_date".into(),
            ));
        }

        Ok(Self {
            start: Bound::Included(start),
            end: Bound::Excluded(end),
        })
    }
}

#[derive(Debug, Clone)]
pub struct FoodLogListFilter {
    pub user_id: Uuid,
    pub date_range: DateRange,
    pub meal_slot: Option<MealSlot>,
    pub items: Vec<FoodLogItemRef>,
}

impl FoodLog {
    pub fn id(&self) -> FoodLogId {
        self.id
    }

    pub fn user_id(&self) -> Uuid {
        self.user_id
    }

    pub fn log_date(&self) -> NaiveDate {
        self.log_date
    }

    pub fn meal_slot(&self) -> Option<MealSlot> {
        self.meal_slot
    }

    pub fn device_timezone(&self) -> Option<&str> {
        self.device_timezone.as_deref()
    }

    pub fn item(&self) -> &FoodLogItemSnapshot {
        &self.item
    }

    pub fn quantity_amount(&self) -> Amount {
        self.quantity_amount
    }

    pub fn quantity_unit(&self) -> &UnitCode {
        &self.quantity_unit
    }

    pub fn nutrient_snapshots(&self) -> &[FoodLogNutrientSnapshot] {
        &self.nutrient_snapshots
    }

    pub fn notes(&self) -> Option<&str> {
        self.notes.as_deref()
    }

    pub fn idempotency_key(&self) -> Option<&str> {
        self.idempotency_key.as_deref()
    }

    pub fn request_fingerprint(&self) -> Option<&str> {
        self.request_fingerprint.as_deref()
    }

    pub fn created_at(&self) -> DateTime<Utc> {
        self.created_at
    }

    pub fn updated_at(&self) -> DateTime<Utc> {
        self.updated_at
    }

    /// Keeps the logged nutrition: a food edited or deleted since must not change
    /// what was eaten.
    pub fn update_details(
        &self,
        log_date: NaiveDate,
        meal_slot: Option<MealSlot>,
        device_timezone: Option<String>,
        notes: Option<String>,
    ) -> Self {
        Self {
            log_date,
            meal_slot,
            device_timezone,
            notes,
            updated_at: stored_now(),
            ..self.clone()
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_product_log(
        &self,
        log_date: NaiveDate,
        meal_slot: Option<MealSlot>,
        device_timezone: Option<String>,
        product: &Product,
        quantity: Quantity,
        unit_converter: &UnitConverter,
        notes: Option<String>,
    ) -> Result<Self, JournalError> {
        let nutrition = product.nutrition_for(&quantity, unit_converter)?;
        Ok(self.update(
            log_date,
            meal_slot,
            device_timezone,
            FoodLogItemSnapshot::from_product(product),
            quantity,
            nutrition,
            notes,
        ))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_meal_log(
        &self,
        log_date: NaiveDate,
        meal_slot: Option<MealSlot>,
        device_timezone: Option<String>,
        meal: &Meal,
        quantity: Quantity,
        products: &[(ProductId, Product)],
        unit_converter: &UnitConverter,
        notes: Option<String>,
    ) -> Result<Self, JournalError> {
        let nutrition = meal.nutrition_for(&quantity, products, unit_converter)?;
        Ok(self.update(
            log_date,
            meal_slot,
            device_timezone,
            FoodLogItemSnapshot::from_meal(meal),
            quantity,
            nutrition,
            notes,
        ))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_ad_hoc_log(
        &self,
        log_date: NaiveDate,
        meal_slot: Option<MealSlot>,
        device_timezone: Option<String>,
        quantity: Quantity,
        notes: Option<String>,
    ) -> Result<Self, JournalError> {
        if !matches!(self.item, FoodLogItemSnapshot::AdHoc { .. }) {
            return Err(JournalError::Validation(
                "food log is not an ad-hoc log".into(),
            ));
        }
        if quantity.unit() != &self.quantity_unit {
            return Err(JournalError::Validation(
                "the unit of an ad-hoc food log cannot be changed".into(),
            ));
        }

        let nutrient_snapshots = self
            .nutrient_snapshots
            .iter()
            .cloned()
            .map(|mut snapshot| {
                let scale = quantity.amount().checked_div(self.quantity_amount)?;
                snapshot.amount = snapshot.amount.checked_mul(scale)?;
                Ok(snapshot)
            })
            .collect::<Result<_, InvalidAmount>>()
            .map_err(NutritionError::from)?;
        let (quantity_amount, quantity_unit) = quantity.into_parts();
        Ok(Self {
            id: self.id,
            user_id: self.user_id,
            log_date,
            meal_slot,
            device_timezone,
            item: self.item.clone(),
            quantity_amount,
            quantity_unit,
            nutrient_snapshots,
            notes,
            idempotency_key: self.idempotency_key.clone(),
            request_fingerprint: self.request_fingerprint.clone(),
            created_at: self.created_at,
            updated_at: stored_now(),
        })
    }

    pub fn is_owned_by(&self, user_id: Uuid) -> bool {
        self.user_id == user_id
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn restore(
        id: FoodLogId,
        user_id: Uuid,
        log_date: NaiveDate,
        meal_slot: Option<MealSlot>,
        device_timezone: Option<String>,
        item: FoodLogItemSnapshot,
        quantity_amount: Amount,
        quantity_unit: UnitCode,
        nutrient_snapshots: Vec<FoodLogNutrientSnapshot>,
        notes: Option<String>,
        idempotency_key: Option<String>,
        request_fingerprint: Option<String>,
        created_at: DateTime<Utc>,
        updated_at: DateTime<Utc>,
    ) -> Self {
        Self {
            id,
            user_id,
            log_date,
            meal_slot,
            device_timezone,
            item,
            quantity_amount,
            quantity_unit,
            nutrient_snapshots,
            notes,
            idempotency_key,
            request_fingerprint,
            created_at,
            updated_at,
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn update(
        &self,
        log_date: NaiveDate,
        meal_slot: Option<MealSlot>,
        device_timezone: Option<String>,
        item: FoodLogItemSnapshot,
        quantity: Quantity,
        nutrition: CalculatedNutrition,
        notes: Option<String>,
    ) -> Self {
        let (quantity_amount, quantity_unit) = quantity.into_parts();
        Self {
            id: self.id,
            user_id: self.user_id,
            log_date,
            meal_slot,
            device_timezone,
            item,
            quantity_amount,
            quantity_unit,
            nutrient_snapshots: snapshots_from_calculated(nutrition),
            notes,
            idempotency_key: self.idempotency_key.clone(),
            request_fingerprint: self.request_fingerprint.clone(),
            created_at: self.created_at,
            updated_at: stored_now(),
        }
    }
}

fn snapshots_from_calculated(nutrition: CalculatedNutrition) -> Vec<FoodLogNutrientSnapshot> {
    nutrition
        .amounts
        .into_iter()
        .map(|amount| FoodLogNutrientSnapshot {
            nutrient_code: amount.nutrient_code,
            amount: amount.amount,
            unit: amount.unit,
        })
        .collect()
}

fn validate_ad_hoc_nutrients(snapshots: &[FoodLogNutrientSnapshot]) -> Result<(), JournalError> {
    for (index, snapshot) in snapshots.iter().enumerate() {
        if snapshot.nutrient_code.0.trim().is_empty() {
            return Err(JournalError::Validation(
                "ad-hoc nutrient code must not be blank".into(),
            ));
        }
        if snapshot.unit.0.trim().is_empty() {
            return Err(JournalError::Validation(format!(
                "{} unit must not be blank",
                snapshot.nutrient_code.0
            )));
        }
        if snapshots[..index]
            .iter()
            .any(|other| other.nutrient_code == snapshot.nutrient_code)
        {
            return Err(JournalError::Validation(format!(
                "duplicate ad-hoc nutrient: {}",
                snapshot.nutrient_code.0
            )));
        }
        if let Some((_, expected_unit)) = REQUIRED_MACROS
            .iter()
            .find(|(code, _)| *code == snapshot.nutrient_code.0)
            && snapshot.unit.0 != *expected_unit
        {
            return Err(JournalError::Validation(format!(
                "{} must use unit {}",
                snapshot.nutrient_code.0, expected_unit
            )));
        }
        if snapshot.amount < Amount::ZERO {
            return Err(JournalError::Validation(format!(
                "{} amount must not be negative",
                snapshot.nutrient_code.0
            )));
        }
    }

    for (code, _) in REQUIRED_MACROS {
        let count = snapshots
            .iter()
            .filter(|snapshot| snapshot.nutrient_code.0 == code)
            .count();
        match count {
            0 => {
                return Err(JournalError::Validation(format!(
                    "missing required ad-hoc nutrient: {code}"
                )));
            }
            1 => {}
            _ => unreachable!("duplicates are rejected above"),
        }
    }

    Ok(())
}

/// Build a nutrient catalog for tests from `(code, unit)` pairs.
#[cfg(test)]
fn test_nutrient_catalog(entries: &[(&str, &str)]) -> NutrientCatalog {
    entries
        .iter()
        .map(|(code, unit)| crate::catalog::domain::Nutrient {
            code: NutrientCode((*code).into()),
            name: (*code).into(),
            unit: UnitCode((*unit).into()),
            category: "test".into(),
        })
        .collect()
}

/// Catalog containing the four required macros with their canonical units.
#[cfg(test)]
fn required_macro_catalog() -> NutrientCatalog {
    test_nutrient_catalog(&REQUIRED_MACROS)
}

pub use crate::journal::error::JournalError;

#[async_trait]
pub trait FoodLogRepo: Send + Sync {
    async fn create(&self, log: &FoodLog) -> Result<(), JournalError>;
    async fn create_many(&self, logs: &[FoodLog]) -> Result<(), JournalError>;
    async fn find_by_id(&self, id: FoodLogId) -> Result<Option<FoodLog>, JournalError>;
    async fn find_by_user_and_key(
        &self,
        user_id: Uuid,
        idempotency_key: &IdempotencyKey,
    ) -> Result<Option<FoodLog>, JournalError>;
    async fn list_by_user_and_date(
        &self,
        user_id: Uuid,
        log_date: NaiveDate,
    ) -> Result<Vec<FoodLog>, JournalError>;
    async fn list_by_filter(&self, filter: FoodLogListFilter)
    -> Result<Vec<FoodLog>, JournalError>;
    /// Most recent log date and creation time per meal the user has logged.
    /// MAX(log_date) and MAX(created_at) are computed independently (a backdated
    /// log can pair an old date with a new timestamp). Meals that no longer exist
    /// are omitted.
    async fn list_meal_recency_by_user(
        &self,
        user_id: Uuid,
    ) -> Result<Vec<MealLogRecency>, JournalError>;
    /// Most recent log date and creation time per product the user has logged.
    /// MAX(log_date) and MAX(created_at) are computed independently (a backdated
    /// log can pair an old date with a new timestamp). Deleted products are kept;
    /// the catalog layer drops them.
    async fn list_product_recency_by_user(
        &self,
        user_id: Uuid,
    ) -> Result<Vec<ProductLogRecency>, JournalError>;
    /// The single latest log (greatest (log_date, created_at)) for each of the given
    /// items, for this user. Items never logged are omitted.
    async fn list_latest_by_user_and_items(
        &self,
        user_id: Uuid,
        items: &[FoodLogItemRef],
    ) -> Result<Vec<FoodLog>, JournalError>;
    /// Fails with `Conflict` and writes nothing if the stored log is no longer the
    /// version `replacing` was read from.
    async fn update(&self, log: &FoodLog, replacing: &FoodLog) -> Result<(), JournalError>;
    async fn delete(&self, id: FoodLogId) -> Result<(), JournalError>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct FoodLogPolicy;

impl FoodLogPolicy {
    pub fn authorize_access(&self, actor_id: Uuid, log: &FoodLog) -> Result<(), JournalError> {
        if log.is_owned_by(actor_id) {
            Ok(())
        } else {
            Err(JournalError::NotFound("food log not found".into()))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    use rstest::rstest;

    #[rstest]
    #[case::blank("   ", "idempotency_key must not be blank")]
    #[case::too_long(&"k".repeat(IdempotencyKey::MAX_LEN + 1), "idempotency_key must be at most 128 characters")]
    #[case::control("key\n1", "idempotency_key must not contain control characters")]
    fn idempotency_key_rejects_invalid_values(#[case] raw: &str, #[case] expected: &str) {
        assert!(matches!(
            IdempotencyKey::new(raw),
            Err(JournalError::Validation(message)) if message == expected
        ));
    }

    #[test]
    fn test_meal_slot_from_str_invalid() {
        assert!("brunch".parse::<MealSlot>().is_err());
        assert!("".parse::<MealSlot>().is_err());
        assert!("LUNCH".parse::<MealSlot>().is_err());
    }

    fn ad_hoc_date() -> NaiveDate {
        NaiveDate::from_ymd_opt(2026, 9, 14).unwrap()
    }

    fn serving_quantity(amount: Amount) -> Quantity {
        Quantity::new(amount, UnitCode("serving".into())).unwrap()
    }

    fn snapshot(code: &str, amount: Amount, unit: &str) -> FoodLogNutrientSnapshot {
        FoodLogNutrientSnapshot {
            nutrient_code: NutrientCode(code.into()),
            amount,
            unit: UnitCode(unit.into()),
        }
    }

    fn required_snapshots() -> Vec<FoodLogNutrientSnapshot> {
        vec![
            snapshot("ENERGY_KCAL", Amount::from_scaled(520, 0), "kcal"),
            snapshot("PROTEIN_G", Amount::from_scaled(24, 0), "g"),
            snapshot("CARBS_G", Amount::from_scaled(48, 0), "g"),
            snapshot("FAT_G", Amount::from_scaled(25, 0), "g"),
        ]
    }

    fn build_ad_hoc_log() -> FoodLog {
        FoodLogBuilder::new_ad_hoc(
            Uuid::nil(),
            ad_hoc_date(),
            "Paneer tikka wrap".into(),
            None,
            serving_quantity(Amount::ONE),
            required_snapshots(),
            &required_macro_catalog(),
        )
        .unwrap()
        .build()
    }

    #[derive(Debug, Clone, Copy)]
    enum AdHocMutation {
        BlankName,
        MissingRequiredNutrient,
        DuplicateRequiredNutrient,
        WrongUnitForRequiredNutrient,
        NegativeNutrientAmount,
    }

    fn required_snapshot_mut<'a>(
        nutrients: &'a mut [FoodLogNutrientSnapshot],
        code: &str,
    ) -> &'a mut FoodLogNutrientSnapshot {
        nutrients
            .iter_mut()
            .find(|snapshot| snapshot.nutrient_code.0 == code)
            .expect("required snapshot should be present")
    }

    impl AdHocMutation {
        fn apply(self, name: &mut String, nutrients: &mut Vec<FoodLogNutrientSnapshot>) {
            match self {
                Self::BlankName => *name = "   ".into(),
                Self::MissingRequiredNutrient => {
                    nutrients.retain(|snapshot| snapshot.nutrient_code.0 != "FAT_G");
                }
                Self::DuplicateRequiredNutrient => {
                    nutrients.push(snapshot("ENERGY_KCAL", Amount::from_scaled(10, 0), "kcal"));
                }
                Self::WrongUnitForRequiredNutrient => {
                    required_snapshot_mut(nutrients, "ENERGY_KCAL").unit = UnitCode("g".into());
                }
                Self::NegativeNutrientAmount => {
                    required_snapshot_mut(nutrients, "PROTEIN_G").amount =
                        Amount::from_scaled(-1, 0);
                }
            }
        }
    }

    #[rstest]
    #[case::blank_name(AdHocMutation::BlankName, "ad-hoc food name must not be blank")]
    #[case::missing_required_nutrient(
        AdHocMutation::MissingRequiredNutrient,
        "missing required ad-hoc nutrient: FAT_G"
    )]
    #[case::duplicate_required_nutrient(
        AdHocMutation::DuplicateRequiredNutrient,
        "duplicate ad-hoc nutrient: ENERGY_KCAL"
    )]
    #[case::wrong_unit_for_required_nutrient(
        AdHocMutation::WrongUnitForRequiredNutrient,
        "ENERGY_KCAL must use unit kcal"
    )]
    #[case::negative_nutrient_amount(
        AdHocMutation::NegativeNutrientAmount,
        "PROTEIN_G amount must not be negative"
    )]
    fn new_ad_hoc_rejects_invalid_input(
        #[case] mutation: AdHocMutation,
        #[case] expected_message: &str,
    ) {
        let mut name = "Paneer tikka wrap".to_string();
        let mut nutrients = required_snapshots();
        mutation.apply(&mut name, &mut nutrients);

        let result = FoodLogBuilder::new_ad_hoc(
            Uuid::nil(),
            ad_hoc_date(),
            name,
            None,
            serving_quantity(Amount::ONE),
            nutrients,
            &required_macro_catalog(),
        );

        match result {
            Err(JournalError::Validation(message)) => {
                assert!(
                    message.contains(expected_message),
                    "unexpected message: {message}"
                );
            }
            other => panic!("expected validation error, got {other:?}"),
        }
    }

    #[test]
    fn missing_required_ad_hoc_nutrient_reports_canonical_first() {
        let nutrients = required_snapshots()
            .into_iter()
            .filter(|nutrient| {
                !matches!(
                    nutrient.nutrient_code.0.as_str(),
                    "ENERGY_KCAL" | "PROTEIN_G"
                )
            })
            .collect();

        let result = FoodLogBuilder::new_ad_hoc(
            Uuid::nil(),
            ad_hoc_date(),
            "Paneer tikka wrap".into(),
            None,
            serving_quantity(Amount::ONE),
            nutrients,
            &required_macro_catalog(),
        );

        match result {
            Err(JournalError::Validation(message)) => {
                assert_eq!(message, "missing required ad-hoc nutrient: ENERGY_KCAL");
            }
            other => panic!("expected validation error, got {other:?}"),
        }
    }

    #[test]
    fn new_ad_hoc_accepts_zero_required_amounts_and_optional_nutrient() {
        let mut nutrients = required_snapshots();
        for nutrient in &mut nutrients {
            nutrient.amount = Amount::ZERO;
        }
        nutrients.push(snapshot("FIBER_G", Amount::from_scaled(7, 0), "g"));

        let log = FoodLogBuilder::new_ad_hoc(
            Uuid::nil(),
            ad_hoc_date(),
            "Paneer tikka wrap".into(),
            None,
            serving_quantity(Amount::ONE),
            nutrients,
            &test_nutrient_catalog(&[
                ("ENERGY_KCAL", "kcal"),
                ("PROTEIN_G", "g"),
                ("CARBS_G", "g"),
                ("FAT_G", "g"),
                ("FIBER_G", "g"),
            ]),
        )
        .unwrap()
        .build();

        assert_eq!(log.nutrient_snapshots().len(), 5);
    }

    #[test]
    fn new_ad_hoc_catalog_unknown_code_precedes_all_other_validation() {
        // Blank quantity unit and missing macros are both invalid, but the
        // catalog loop runs first and reports the unknown code.
        let result = FoodLogBuilder::new_ad_hoc(
            Uuid::nil(),
            ad_hoc_date(),
            "Paneer tikka wrap".into(),
            None,
            Quantity::new(Amount::ONE, UnitCode("  ".into())).unwrap(),
            vec![snapshot("NOT_A_NUTRIENT", Amount::ONE, "g")],
            &required_macro_catalog(),
        );

        match result {
            Err(JournalError::Validation(message)) => {
                assert_eq!(message, "unknown ad-hoc nutrient code: NOT_A_NUTRIENT");
            }
            other => panic!("expected validation error, got {other:?}"),
        }
    }

    #[test]
    fn new_ad_hoc_catalog_unit_mismatch_uses_catalog_unit() {
        // FIBER_G is not a required macro, so only the catalog check can
        // produce this message; it must name the catalog's unit, not the
        // snapshot's.
        let result = FoodLogBuilder::new_ad_hoc(
            Uuid::nil(),
            ad_hoc_date(),
            "Paneer tikka wrap".into(),
            None,
            serving_quantity(Amount::ONE),
            vec![snapshot("FIBER_G", Amount::ONE, "kcal")],
            &test_nutrient_catalog(&[("FIBER_G", "g")]),
        );

        match result {
            Err(JournalError::Validation(message)) => {
                assert_eq!(message, "FIBER_G must use unit g");
            }
            other => panic!("expected validation error, got {other:?}"),
        }
    }

    #[test]
    fn new_ad_hoc_catalog_check_precedes_missing_required_macro() {
        let result = FoodLogBuilder::new_ad_hoc(
            Uuid::nil(),
            ad_hoc_date(),
            "Paneer tikka wrap".into(),
            None,
            serving_quantity(Amount::ONE),
            vec![
                snapshot("ENERGY_KCAL", Amount::ONE, "kcal"),
                snapshot("NOT_A_NUTRIENT", Amount::ONE, "g"),
            ],
            &test_nutrient_catalog(&[("ENERGY_KCAL", "kcal")]),
        );

        match result {
            Err(JournalError::Validation(message)) => {
                assert_eq!(message, "unknown ad-hoc nutrient code: NOT_A_NUTRIENT");
            }
            other => panic!("expected validation error, got {other:?}"),
        }
    }

    #[test]
    fn new_ad_hoc_enforces_required_macro_canonical_unit_despite_catalog() {
        // The catalog agrees with the snapshot (kJ), so the catalog loop
        // passes and the REQUIRED_MACROS branch of validate_ad_hoc_nutrients
        // must still reject the non-canonical unit.
        let result = FoodLogBuilder::new_ad_hoc(
            Uuid::nil(),
            ad_hoc_date(),
            "Paneer tikka wrap".into(),
            None,
            serving_quantity(Amount::ONE),
            vec![
                snapshot("ENERGY_KCAL", Amount::ONE, "kJ"),
                snapshot("PROTEIN_G", Amount::ONE, "g"),
                snapshot("CARBS_G", Amount::ONE, "g"),
                snapshot("FAT_G", Amount::ONE, "g"),
            ],
            &test_nutrient_catalog(&[
                ("ENERGY_KCAL", "kJ"),
                ("PROTEIN_G", "g"),
                ("CARBS_G", "g"),
                ("FAT_G", "g"),
            ]),
        );

        match result {
            Err(JournalError::Validation(message)) => {
                assert_eq!(message, "ENERGY_KCAL must use unit kcal");
            }
            other => panic!("expected validation error, got {other:?}"),
        }
    }

    #[test]
    fn new_ad_hoc_catalog_checks_snapshots_in_order() {
        let catalog = test_nutrient_catalog(&[
            ("ENERGY_KCAL", "kcal"),
            ("PROTEIN_G", "g"),
            ("CARBS_G", "g"),
            ("FAT_G", "g"),
            ("FIBER_G", "g"),
        ]);
        let build = |nutrients| {
            FoodLogBuilder::new_ad_hoc(
                Uuid::nil(),
                ad_hoc_date(),
                "Paneer tikka wrap".into(),
                None,
                serving_quantity(Amount::ONE),
                nutrients,
                &catalog,
            )
        };

        // Unknown code first: the unknown check wins over the later mismatch.
        match build(vec![
            snapshot("NOT_A_NUTRIENT", Amount::ONE, "g"),
            snapshot("FIBER_G", Amount::ONE, "kcal"),
        ]) {
            Err(JournalError::Validation(message)) => {
                assert_eq!(message, "unknown ad-hoc nutrient code: NOT_A_NUTRIENT");
            }
            other => panic!("expected validation error, got {other:?}"),
        }

        // Mismatch first: the same pair reversed reports the mismatch.
        match build(vec![
            snapshot("FIBER_G", Amount::ONE, "kcal"),
            snapshot("NOT_A_NUTRIENT", Amount::ONE, "g"),
        ]) {
            Err(JournalError::Validation(message)) => {
                assert_eq!(message, "FIBER_G must use unit g");
            }
            other => panic!("expected validation error, got {other:?}"),
        }
    }

    #[test]
    fn update_ad_hoc_log_rejects_changing_unit() {
        let log = build_ad_hoc_log();
        let grams = Quantity::new(Amount::from_scaled(2, 0), UnitCode("g".into())).unwrap();

        let result = log.update_ad_hoc_log(ad_hoc_date(), None, None, grams, None);

        assert!(matches!(result, Err(JournalError::Validation(_))));
    }

    const REQUIRED_NUTRIENTS: [(&str, &str); 4] = [
        ("ENERGY_KCAL", "kcal"),
        ("PROTEIN_G", "g"),
        ("CARBS_G", "g"),
        ("FAT_G", "g"),
    ];

    fn valid_ad_hoc_name() -> impl Strategy<Value = String> {
        "[A-Za-z][A-Za-z0-9 ]{0,24}"
    }

    type GeneratedNutrient = (NutrientCode, Amount, UnitCode);

    /// Positive quantities in `0.000001..=10_000`, including real fractional values.
    fn positive_quantity_amount() -> impl Strategy<Value = Amount> {
        prop_oneof![
            Just(Amount::from_scaled(1, 6)),
            Just(Amount::from_scaled(25, 1)),
            (1i64..=10_000i64, 0u32..=2)
                .prop_map(|(mantissa, scale)| Amount::from_scaled(mantissa, scale)),
        ]
    }

    /// Non-negative required-nutrient amounts in `0..=1_000_000`, including fractions.
    fn bounded_required_amount() -> impl Strategy<Value = Amount> {
        prop_oneof![
            Just(Amount::ZERO),
            Just(Amount::from_scaled(1, 6)),
            Just(Amount::from_scaled(25, 1)),
            (0i64..=1_000_000i64, 0u32..=6)
                .prop_map(|(mantissa, scale)| Amount::from_scaled(mantissa, scale)),
        ]
    }

    fn required_nutrients_strategy() -> impl Strategy<Value = Vec<GeneratedNutrient>> {
        (
            bounded_required_amount(),
            bounded_required_amount(),
            bounded_required_amount(),
            bounded_required_amount(),
        )
            .prop_map(|(energy, protein, carbs, fat)| {
                vec![
                    (
                        NutrientCode("ENERGY_KCAL".into()),
                        energy,
                        UnitCode("kcal".into()),
                    ),
                    (
                        NutrientCode("PROTEIN_G".into()),
                        protein,
                        UnitCode("g".into()),
                    ),
                    (NutrientCode("CARBS_G".into()), carbs, UnitCode("g".into())),
                    (NutrientCode("FAT_G".into()), fat, UnitCode("g".into())),
                ]
            })
    }

    fn shuffled_required_nutrients_strategy() -> impl Strategy<Value = Vec<GeneratedNutrient>> {
        (
            required_nutrients_strategy(),
            proptest::array::uniform4(any::<u8>()),
        )
            .prop_map(|(nutrients, keys)| {
                let mut order: Vec<usize> = (0..nutrients.len()).collect();
                order.sort_by_key(|&index| (keys[index], index));
                order
                    .into_iter()
                    .map(|index| nutrients[index].clone())
                    .collect()
            })
    }

    fn snapshots_from_generated(nutrients: &[GeneratedNutrient]) -> Vec<FoodLogNutrientSnapshot> {
        nutrients
            .iter()
            .map(|(code, amount, unit)| FoodLogNutrientSnapshot {
                nutrient_code: code.clone(),
                amount: *amount,
                unit: unit.clone(),
            })
            .collect()
    }

    fn build_log_with_quantity(
        name: String,
        quantity_amount: Amount,
        nutrients: &[GeneratedNutrient],
    ) -> FoodLog {
        FoodLogBuilder::new_ad_hoc(
            Uuid::nil(),
            ad_hoc_date(),
            name,
            None,
            serving_quantity(quantity_amount),
            snapshots_from_generated(nutrients),
            &required_macro_catalog(),
        )
        .expect("valid ad-hoc input must be accepted")
        .build()
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(128))]

        // Property: Valid ad-hoc entries retain their positive serving quantity and nutrient
        // snapshots, trim the name, and contain each required nutrient exactly once.
        // Why: Creating a one-off food must not lose or alter nutrition supplied for the log.
        #[test]
        fn new_ad_hoc_accepts_valid_required_nutrients(
            name in valid_ad_hoc_name(),
            quantity_amount in positive_quantity_amount(),
            nutrients in required_nutrients_strategy(),
        ) {
            let expected_name = name.trim().to_string();
            let log = build_log_with_quantity(name, quantity_amount, &nutrients);

            prop_assert_eq!(log.quantity_amount(), quantity_amount);
            prop_assert_eq!(log.quantity_unit(), &UnitCode("serving".into()));
            prop_assert_eq!(
                log.item(),
                &FoodLogItemSnapshot::AdHoc {
                    name: expected_name,
                    brand: None,
                }
            );
            prop_assert_eq!(log.nutrient_snapshots().len(), nutrients.len());
            for (snapshot, (code, amount, unit)) in
                log.nutrient_snapshots().iter().zip(nutrients.iter())
            {
                prop_assert_eq!(&snapshot.nutrient_code, code);
                prop_assert_eq!(snapshot.amount, *amount);
                prop_assert_eq!(&snapshot.unit, unit);
            }
            for (code, _) in REQUIRED_NUTRIENTS {
                let count = log
                    .nutrient_snapshots()
                    .iter()
                    .filter(|snapshot| snapshot.nutrient_code.0 == code)
                    .count();
                prop_assert_eq!(count, 1, "expected exactly one {}", code);
            }
            for snapshot in log.nutrient_snapshots() {
                prop_assert!(snapshot.amount >= Amount::ZERO);
            }
        }

        // Property: Required nutrients are accepted in any generated order, with their
        // ordering, amounts, and units preserved and each required code present exactly once.
        // Why: Valid ad-hoc nutrition must not depend on the caller's nutrient ordering.
        #[test]
        fn new_ad_hoc_accepts_required_nutrients_in_shuffled_order(
            name in valid_ad_hoc_name(),
            quantity_amount in positive_quantity_amount(),
            nutrients in shuffled_required_nutrients_strategy(),
        ) {
            let log = build_log_with_quantity(name, quantity_amount, &nutrients);

            prop_assert_eq!(log.nutrient_snapshots().len(), nutrients.len());
            for (snapshot, (code, amount, unit)) in
                log.nutrient_snapshots().iter().zip(nutrients.iter())
            {
                prop_assert_eq!(&snapshot.nutrient_code, code);
                prop_assert_eq!(snapshot.amount, *amount);
                prop_assert_eq!(&snapshot.unit, unit);
            }
            for (code, _) in REQUIRED_NUTRIENTS {
                let count = log
                    .nutrient_snapshots()
                    .iter()
                    .filter(|snapshot| snapshot.nutrient_code.0 == code)
                    .count();
                prop_assert_eq!(count, 1, "expected exactly one {}", code);
            }
        }

        // Property: A positive same-unit quantity update retains the item and nutrient
        // codes/units while scaling snapshot amounts by the new-to-old quantity ratio.
        // Why: Editing portion size must adjust logged nutrition without replacing its history.
        #[test]
        fn update_ad_hoc_log_preserves_snapshots_and_scales_by_quantity_ratio(
            name in valid_ad_hoc_name(),
            old_amount in positive_quantity_amount(),
            new_amount in positive_quantity_amount(),
            nutrients in required_nutrients_strategy(),
        ) {
            let log = build_log_with_quantity(name, old_amount, &nutrients);
            let original_item = log.item().clone();
            let original_unit = log.quantity_unit().clone();
            let original_snapshots = log.nutrient_snapshots().to_vec();

            let updated = log
                .update_ad_hoc_log(
                    ad_hoc_date(),
                    None,
                    None,
                    serving_quantity(new_amount),
                    None,
                )
                .expect("positive same-unit update must succeed");

            prop_assert_eq!(updated.item(), &original_item);
            prop_assert_eq!(updated.quantity_amount(), new_amount);
            prop_assert_eq!(updated.quantity_unit(), &original_unit);
            prop_assert_eq!(updated.nutrient_snapshots().len(), original_snapshots.len());

            let scale = new_amount / old_amount;
            for (snapshot, original) in updated
                .nutrient_snapshots()
                .iter()
                .zip(original_snapshots.iter())
            {
                prop_assert_eq!(&snapshot.nutrient_code, &original.nutrient_code);
                prop_assert_eq!(&snapshot.unit, &original.unit);
                prop_assert_eq!(snapshot.amount, original.amount * scale);
            }
        }
    }
}
