use async_trait::async_trait;
use chrono::{DateTime, NaiveDate, Utc};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::sync::Arc;
use uuid::Uuid;

use crate::catalog::app::{CatalogReadPort, NutrientCatalogReadPort};
use crate::catalog::domain::calculation::{Quantity, SentQuantity};
use crate::catalog::domain::limits::check_entered_quantity;
use crate::catalog::domain::units::UnitConverter;
use crate::journal::food_log::domain::*;
use crate::journal::meal::app::MealReadPort;

pub struct LogFoodInput {
    pub log_date: NaiveDate,
    pub meal_slot: Option<MealSlot>,
    pub device_timezone: Option<String>,
    pub item: FoodLogItemRef,
    pub quantity: Quantity,
    pub notes: Option<String>,
}

pub struct LogAdHocFoodInput {
    pub log_date: NaiveDate,
    pub meal_slot: Option<MealSlot>,
    pub device_timezone: Option<String>,
    pub name: String,
    pub brand: Option<String>,
    pub quantity: Quantity,
    pub nutrients: Vec<FoodLogNutrientSnapshot>,
    pub notes: Option<String>,
}

pub struct UpdateFoodInput {
    pub log_date: Option<NaiveDate>,
    pub meal_slot: Option<Option<MealSlot>>,
    pub device_timezone: Option<Option<String>>,
    pub item: Option<FoodLogItemRef>,
    pub quantity: Option<SentQuantity>,
    pub notes: Option<Option<String>>,
    pub expected_updated_at: Option<DateTime<Utc>>,
}

pub struct FoodLogCreateOutcome {
    pub log: FoodLog,
    pub replayed: bool,
}

#[derive(Clone)]
pub struct FoodLogService {
    food_log_repo: Arc<dyn FoodLogRepo>,
    catalog: Arc<dyn CatalogReadPort>,
    nutrient_catalog: Arc<dyn NutrientCatalogReadPort>,
    unit_converter: Arc<UnitConverter>,
    meals: Arc<dyn MealReadPort>,
    policy: FoodLogPolicy,
}

impl FoodLogService {
    pub fn new(
        food_log_repo: Arc<dyn FoodLogRepo>,
        catalog: Arc<dyn CatalogReadPort>,
        nutrient_catalog: Arc<dyn NutrientCatalogReadPort>,
        unit_converter: Arc<UnitConverter>,
        meals: Arc<dyn MealReadPort>,
    ) -> Self {
        Self {
            food_log_repo,
            catalog,
            nutrient_catalog,
            unit_converter,
            meals,
            policy: FoodLogPolicy,
        }
    }

    pub async fn log_item(
        &self,
        actor_id: Uuid,
        input: LogFoodInput,
    ) -> Result<FoodLog, JournalError> {
        let log = self.build_log(actor_id, input, None).await?;
        self.food_log_repo.create(&log).await?;
        Ok(log)
    }

    pub async fn log_item_idempotent(
        &self,
        actor_id: Uuid,
        input: LogFoodInput,
        idempotency_key: Option<IdempotencyKey>,
    ) -> Result<FoodLogCreateOutcome, JournalError> {
        let Some(idempotency_key) = idempotency_key else {
            let log = self.log_item(actor_id, input).await?;
            return Ok(FoodLogCreateOutcome {
                log,
                replayed: false,
            });
        };

        let fingerprint = food_log_create_fingerprint(&input);

        if let Some(log) = self
            .food_log_repo
            .find_by_user_and_key(actor_id, &idempotency_key)
            .await?
        {
            return replay_existing_log(log, &fingerprint);
        }

        let log = self
            .build_log(
                actor_id,
                input,
                Some((idempotency_key.clone(), fingerprint.clone())),
            )
            .await?;
        match self.food_log_repo.create(&log).await {
            Ok(()) => Ok(FoodLogCreateOutcome {
                log,
                replayed: false,
            }),
            Err(JournalError::DuplicateIdempotencyKey) => {
                let log = self
                    .food_log_repo
                    .find_by_user_and_key(actor_id, &idempotency_key)
                    .await?
                    .ok_or_else(|| {
                        JournalError::Conflict(
                            "idempotency key changed during a concurrent request; retry".into(),
                        )
                    })?;
                replay_existing_log(log, &fingerprint)
            }
            Err(error) => Err(error),
        }
    }

    pub async fn log_ad_hoc_food(
        &self,
        actor_id: Uuid,
        input: LogAdHocFoodInput,
    ) -> Result<FoodLog, JournalError> {
        let log = self.preview_ad_hoc_food(actor_id, input).await?;
        self.food_log_repo.create(&log).await?;
        Ok(log)
    }

    /// The log that [`Self::log_item`] would save.
    pub async fn preview_item(
        &self,
        actor_id: Uuid,
        input: LogFoodInput,
    ) -> Result<FoodLog, JournalError> {
        self.build_log(actor_id, input, None).await
    }

    /// The log that [`Self::log_ad_hoc_food`] would save.
    pub async fn preview_ad_hoc_food(
        &self,
        actor_id: Uuid,
        input: LogAdHocFoodInput,
    ) -> Result<FoodLog, JournalError> {
        let nutrient_catalog = self.nutrient_catalog.nutrient_catalog().await?;
        Ok(FoodLogBuilder::new_ad_hoc(
            actor_id,
            input.log_date,
            input.name,
            input.brand,
            input.quantity,
            input.nutrients,
            &nutrient_catalog,
        )?
        .meal_slot(input.meal_slot)
        .device_timezone(input.device_timezone)
        .notes(input.notes)
        .build())
    }

    pub async fn log_items(
        &self,
        actor_id: Uuid,
        inputs: Vec<LogFoodInput>,
    ) -> Result<Vec<FoodLog>, JournalError> {
        validate_log_batch_len(inputs.len())?;
        let mut logs = Vec::with_capacity(inputs.len());
        for input in inputs {
            logs.push(self.build_log(actor_id, input, None).await?);
        }
        self.food_log_repo.create_many(&logs).await?;
        Ok(logs)
    }

    async fn build_log(
        &self,
        actor_id: Uuid,
        input: LogFoodInput,
        idempotency: Option<(IdempotencyKey, String)>,
    ) -> Result<FoodLog, JournalError> {
        check_entered_quantity("quantity", input.quantity.amount())?;
        let builder = match input.item {
            FoodLogItemRef::Product(product_id) => {
                let product = self
                    .catalog
                    .resolve_products(actor_id, &[product_id])
                    .await?
                    .into_iter()
                    .find_map(|(id, product)| (id == product_id).then_some(product))
                    .ok_or_else(|| JournalError::NotFound("product not found".into()))?;
                let nutrition = product.nutrition_for(&input.quantity, &self.unit_converter)?;
                FoodLogBuilder::new(
                    actor_id,
                    input.log_date,
                    FoodLogItemSnapshot::from_product(&product),
                    input.quantity,
                    nutrition,
                )
                .meal_slot(input.meal_slot)
                .device_timezone(input.device_timezone)
                .notes(input.notes)
            }
            FoodLogItemRef::Meal(meal_id) => {
                let resolved = self.meals.resolve_loggable_meal(actor_id, meal_id).await?;
                let nutrition = resolved.meal.nutrition_for(
                    &input.quantity,
                    &resolved.products,
                    &self.unit_converter,
                )?;
                FoodLogBuilder::new(
                    actor_id,
                    input.log_date,
                    FoodLogItemSnapshot::from_meal(&resolved.meal),
                    input.quantity,
                    nutrition,
                )
                .meal_slot(input.meal_slot)
                .device_timezone(input.device_timezone)
                .notes(input.notes)
            }
        };
        let builder = match idempotency {
            Some((key, fingerprint)) => builder.idempotency(key, fingerprint),
            None => builder,
        };
        Ok(builder.build())
    }

    pub async fn update_food_log(
        &self,
        id: FoodLogId,
        actor_id: Uuid,
        input: UpdateFoodInput,
    ) -> Result<FoodLog, JournalError> {
        let existing = self.get_food_log(id, actor_id).await?;
        if input
            .expected_updated_at
            .is_some_and(|expected| expected != existing.updated_at())
        {
            return Err(JournalError::changed("food log"));
        }

        // Clients resend the stored quantity when only the notes changed, and it
        // may predate the limits.
        let new_quantity = input
            .quantity
            .filter(|sent| !sent.is_resend_of(existing.quantity_amount(), existing.quantity_unit()))
            .map(Quantity::try_from)
            .transpose()?;
        if let Some(quantity) = &new_quantity {
            check_entered_quantity("quantity", quantity.amount())?;
        }
        let new_item = input
            .item
            .filter(|item| Some(item) != existing.item().as_ref().as_ref());
        let log_date = input.log_date.unwrap_or(existing.log_date());
        let meal_slot = match input.meal_slot {
            Some(opt) => opt,
            None => existing.meal_slot(),
        };
        let device_timezone = match input.device_timezone {
            Some(opt) => opt,
            None => existing.device_timezone().map(str::to_owned),
        };
        let notes = input
            .notes
            .unwrap_or_else(|| existing.notes().map(str::to_owned));

        if new_item.is_none() && new_quantity.is_none() {
            let updated = existing.update_details(log_date, meal_slot, device_timezone, notes);
            self.food_log_repo.update(&updated, &existing).await?;
            return Ok(updated);
        }
        let quantity = new_quantity.unwrap_or_else(|| {
            Quantity::new(existing.quantity_amount(), existing.quantity_unit().clone())
                .expect("existing food log quantity must be valid")
        });

        let updated = match existing.item() {
            FoodLogItemSnapshot::AdHoc { .. } => {
                if new_item.is_some() {
                    return Err(JournalError::Validation(
                        "the item of an ad-hoc food log cannot be changed".into(),
                    ));
                }
                existing.update_ad_hoc_log(log_date, meal_slot, device_timezone, quantity, notes)?
            }
            _ => match new_item.or_else(|| existing.item().as_ref()) {
                Some(FoodLogItemRef::Product(product_id)) => {
                    let product = self
                        .catalog
                        .resolve_products(actor_id, &[product_id])
                        .await?
                        .into_iter()
                        .find_map(|(id, product)| (id == product_id).then_some(product))
                        .ok_or_else(|| JournalError::NotFound("product not found".into()))?;
                    existing.update_product_log(
                        log_date,
                        meal_slot,
                        device_timezone,
                        &product,
                        quantity,
                        &self.unit_converter,
                        notes,
                    )?
                }
                Some(FoodLogItemRef::Meal(meal_id)) => {
                    let resolved = self.meals.resolve_loggable_meal(actor_id, meal_id).await?;
                    existing.update_meal_log(
                        log_date,
                        meal_slot,
                        device_timezone,
                        &resolved.meal,
                        quantity,
                        &resolved.products,
                        &self.unit_converter,
                        notes,
                    )?
                }
                None => unreachable!("product and meal snapshots always have references"),
            },
        };

        self.food_log_repo.update(&updated, &existing).await?;
        Ok(updated)
    }

    pub async fn delete_food_log(&self, id: FoodLogId, actor_id: Uuid) -> Result<(), JournalError> {
        self.get_food_log(id, actor_id).await?;
        self.food_log_repo.delete(id).await
    }

    pub async fn get_food_log(
        &self,
        id: FoodLogId,
        actor_id: Uuid,
    ) -> Result<FoodLog, JournalError> {
        let log = self
            .food_log_repo
            .find_by_id(id)
            .await?
            .ok_or_else(|| JournalError::NotFound("food log not found".into()))?;
        self.policy.authorize_access(actor_id, &log)?;
        Ok(log)
    }

    pub async fn list_food_logs(
        &self,
        actor_id: Uuid,
        log_date: NaiveDate,
    ) -> Result<Vec<FoodLog>, JournalError> {
        self.food_log_repo
            .list_by_user_and_date(actor_id, log_date)
            .await
    }
}

#[derive(Serialize)]
struct CanonicalFoodLogCreateRequest<'a> {
    log_date: NaiveDate,
    meal_slot: Option<&'a str>,
    device_timezone: Option<&'a str>,
    item_type: &'static str,
    item_id: Uuid,
    quantity_amount: &'a str,
    quantity_unit: &'a str,
    notes: Option<&'a str>,
}

fn food_log_create_fingerprint(input: &LogFoodInput) -> String {
    let (item_type, item_id) = match &input.item {
        FoodLogItemRef::Product(id) => ("product", id.0),
        FoodLogItemRef::Meal(id) => ("meal", id.0),
    };
    // Full-precision shortest round-trip spelling, NOT the 6dp wire
    // canonical form: distinct stored quantities must fingerprint
    // distinctly (0.0000003 vs 0.0000004 are different requests), while
    // representation variants of one value (100, 100.0, 1e2) coincide.
    // For ordinary ≤17-significant-digit decimal inputs this reproduces
    // the pre-switch decimal normalize() string, so retries of
    // already-stored requests keep replaying across the deploy; inputs
    // with more significant digits than an f64 can round-trip may
    // fingerprint differently and surface as an idempotency conflict.
    let quantity_amount = input.quantity.amount().to_shortest_string();
    let canonical = CanonicalFoodLogCreateRequest {
        log_date: input.log_date,
        meal_slot: input.meal_slot.map(|slot| slot.as_str()),
        device_timezone: input.device_timezone.as_deref(),
        item_type,
        item_id,
        quantity_amount: &quantity_amount,
        quantity_unit: input.quantity.unit().0.as_str(),
        notes: input.notes.as_deref(),
    };
    let bytes =
        serde_json::to_vec(&canonical).expect("canonical food-log create request must serialize");
    hex::encode(Sha256::digest(bytes))
}

fn replay_existing_log(
    log: FoodLog,
    fingerprint: &str,
) -> Result<FoodLogCreateOutcome, JournalError> {
    if log.request_fingerprint() != Some(fingerprint) {
        return Err(JournalError::Conflict(
            "idempotency_key was already used with a different request".into(),
        ));
    }
    Ok(FoodLogCreateOutcome {
        log,
        replayed: true,
    })
}

#[async_trait]
pub trait FoodLogQueryPort: Send + Sync {
    async fn list_logs_for_date(
        &self,
        actor_id: Uuid,
        date: NaiveDate,
    ) -> Result<Vec<FoodLog>, JournalError>;
}

#[async_trait]
impl FoodLogQueryPort for FoodLogService {
    async fn list_logs_for_date(
        &self,
        actor_id: Uuid,
        date: NaiveDate,
    ) -> Result<Vec<FoodLog>, JournalError> {
        self.list_food_logs(actor_id, date).await
    }
}

#[cfg(test)]
mod tests {
    use super::super::test_support::*;
    use super::*;
    use crate::catalog::domain::calculation::Quantity;
    use crate::catalog::domain::{NutrientCode, Product, ProductId, UnitCode};
    use crate::journal::food_log::domain::{
        FoodLogItemRef, FoodLogItemSnapshot, FoodLogNutrientSnapshot, JournalError, MealSlot,
    };
    use crate::journal::meal::domain::MealId;
    use crate::shared::amount::Amount;
    use rstest::rstest;
    use uuid::Uuid;

    #[tokio::test]
    async fn log_ad_hoc_rejects_unknown_nutrient_code() {
        let services = make_services(None);
        let snapshot = |code: &str, amount: i64, unit: &str| FoodLogNutrientSnapshot {
            nutrient_code: NutrientCode(code.into()),
            amount: Amount::from(amount),
            unit: UnitCode(unit.into()),
        };

        let result = services
            .log_ad_hoc_food(
                Uuid::new_v4(),
                LogAdHocFoodInput {
                    log_date: sample_log_date(),
                    meal_slot: None,
                    device_timezone: None,
                    name: "Mystery food".into(),
                    brand: None,
                    quantity: Quantity::new(Amount::ONE, UnitCode("serving".into())).unwrap(),
                    nutrients: vec![
                        snapshot("ENERGY_KCAL", 100, "kcal"),
                        snapshot("PROTEIN_G", 1, "g"),
                        snapshot("CARBS_G", 1, "g"),
                        snapshot("FAT_G", 1, "g"),
                        snapshot("NOT_A_NUTRIENT", 1, "g"),
                    ],
                    notes: None,
                },
            )
            .await;

        match result {
            Err(JournalError::Validation(message)) => assert!(
                message.contains("unknown ad-hoc nutrient code: NOT_A_NUTRIENT"),
                "unexpected message: {message}"
            ),
            Ok(_) => panic!("unknown nutrient must be rejected"),
            Err(other) => panic!("unexpected error: {other}"),
        }
    }

    #[tokio::test]
    async fn log_ad_hoc_rejects_nutrient_unit_mismatch() {
        let services = make_services(None);
        let snapshot = |code: &str, amount: i64, unit: &str| FoodLogNutrientSnapshot {
            nutrient_code: NutrientCode(code.into()),
            amount: Amount::from(amount),
            unit: UnitCode(unit.into()),
        };

        let result = services
            .log_ad_hoc_food(
                Uuid::new_v4(),
                LogAdHocFoodInput {
                    log_date: sample_log_date(),
                    meal_slot: None,
                    device_timezone: None,
                    name: "Mystery food".into(),
                    brand: None,
                    quantity: Quantity::new(Amount::ONE, UnitCode("serving".into())).unwrap(),
                    nutrients: vec![
                        snapshot("ENERGY_KCAL", 100, "kcal"),
                        snapshot("PROTEIN_G", 1, "g"),
                        snapshot("CARBS_G", 1, "g"),
                        snapshot("FAT_G", 1, "g"),
                        snapshot("FIBER_G", 1, "kcal"),
                    ],
                    notes: None,
                },
            )
            .await;

        match result {
            Err(JournalError::Validation(message)) => {
                assert_eq!(message, "FIBER_G must use unit g")
            }
            Ok(_) => panic!("unit mismatch must be rejected"),
            Err(other) => panic!("unexpected error: {other}"),
        }
    }

    #[tokio::test]
    async fn log_items_rejects_empty_and_oversized_batches_before_building_logs() {
        let services = make_services(None);

        let empty = services.log_items(Uuid::new_v4(), Vec::new()).await;
        assert!(matches!(
            empty,
            Err(JournalError::Validation(message)) if message == "batch must contain at least one log"
        ));

        // The catalog has no products, so building any log would fail with
        // NotFound; the length error proves the batch bound is checked first.
        let oversized = (0..51)
            .map(|_| LogFoodInput {
                log_date: sample_log_date(),
                meal_slot: None,
                device_timezone: None,
                item: FoodLogItemRef::Product(ProductId(Uuid::new_v4())),
                quantity: Quantity::new(Amount::from_scaled(100, 0), UnitCode("g".to_string()))
                    .unwrap(),
                notes: None,
            })
            .collect();
        let result = services.log_items(Uuid::new_v4(), oversized).await;
        assert!(matches!(
            result,
            Err(JournalError::Validation(message)) if message == "batch cannot contain more than 50 logs"
        ));
    }

    fn fingerprint_input(amount: Amount) -> LogFoodInput {
        LogFoodInput {
            log_date: sample_log_date(),
            meal_slot: Some(MealSlot::Lunch),
            device_timezone: None,
            item: FoodLogItemRef::Product(ProductId(Uuid::nil())),
            quantity: Quantity::new(amount, UnitCode("g".to_string())).unwrap(),
            notes: None,
        }
    }

    #[test]
    fn fingerprint_uses_shortest_amount_string() {
        // Representation variants of one stored value share a fingerprint,
        // so a retried create with "100.0" or 1e2 replays the log created
        // with "100".
        let whole: Amount = "100".parse().unwrap();
        for variant in ["100.0", "1e2", "100.00"] {
            let parsed: Amount = variant.parse().unwrap();
            assert_eq!(
                food_log_create_fingerprint(&fingerprint_input(whole)),
                food_log_create_fingerprint(&fingerprint_input(parsed)),
                "{variant} must replay"
            );
        }
        // Distinct stored values conflict, including computed f64
        // artifacts: 0.1 + 0.2 is a different f64 than literal 0.3 and
        // must not silently replay as the same request.
        let computed = Amount::new(0.1).unwrap() + Amount::new(0.2).unwrap();
        let intentional: Amount = "0.3".parse().unwrap();
        assert_ne!(
            food_log_create_fingerprint(&fingerprint_input(computed)),
            food_log_create_fingerprint(&fingerprint_input(intentional))
        );
        let other: Amount = "101".parse().unwrap();
        assert_ne!(
            food_log_create_fingerprint(&fingerprint_input(whole)),
            food_log_create_fingerprint(&fingerprint_input(other))
        );
    }

    #[test]
    fn fingerprint_distinguishes_beyond_six_places() {
        // Full precision: quantities differing only beyond 6dp are
        // different requests and must conflict, not replay. (The earlier
        // canonical-6dp fingerprint wrongly collapsed these.)
        for (a, b) in [
            ("0.3333333", "0.3333339"),
            ("0.0000003", "0.0000004"),
            ("1.23456789", "1.234568"),
            ("1.23456789", "1.2345674"),
        ] {
            let left: Amount = a.parse().unwrap();
            let right: Amount = b.parse().unwrap();
            assert_ne!(
                food_log_create_fingerprint(&fingerprint_input(left)),
                food_log_create_fingerprint(&fingerprint_input(right)),
                "{a} vs {b} must conflict"
            );
        }
        // Rollout compatibility: for plain decimal inputs with at most
        // ~17 significant digits, the shortest spelling reproduces the
        // pre-switch decimal normalize() string (e.g. "28.349523125"),
        // so retries of already-stored requests keep replaying. Inputs
        // with more significant digits than an f64 round-trips may
        // fingerprint differently across the deploy and surface as a
        // conflict; that residual class is documented here rather than
        // hidden behind a lossy canonicalization.
        let spelled: Amount = "28.349523125".parse().unwrap();
        assert_eq!(spelled.to_shortest_string(), "28.349523125");
        let via_scaled = Amount::from_scaled(28_349_523_125, 9);
        assert_eq!(
            food_log_create_fingerprint(&fingerprint_input(spelled)),
            food_log_create_fingerprint(&fingerprint_input(via_scaled))
        );
    }

    #[derive(Clone, Copy, Debug)]
    enum MissingLoggableItem {
        Product,
        Meal,
    }

    #[rstest]
    #[case::product_not_found(MissingLoggableItem::Product)]
    #[case::meal_not_found(MissingLoggableItem::Meal)]
    #[tokio::test]
    async fn log_food_rejects_missing_item(#[case] missing: MissingLoggableItem) {
        let (services, item) = match missing {
            MissingLoggableItem::Product => (
                make_services(None),
                FoodLogItemRef::Product(ProductId(Uuid::new_v4())),
            ),
            MissingLoggableItem::Meal => (
                make_services_with_meal(Some(sample_product()), sample_meal()),
                FoodLogItemRef::Meal(MealId::new()),
            ),
        };

        let result = services
            .log_item(
                Uuid::new_v4(),
                LogFoodInput {
                    log_date: sample_log_date(),
                    device_timezone: None,
                    meal_slot: Some(MealSlot::Lunch),
                    item,
                    quantity: Quantity::new(Amount::from_scaled(100, 0), UnitCode("g".to_string()))
                        .unwrap(),
                    notes: None,
                },
            )
            .await;

        assert!(
            matches!(&result, Err(JournalError::NotFound(_))),
            "expected NotFound, got {result:?}"
        );
    }

    #[tokio::test]
    async fn test_get_food_log_hides_another_users_log() {
        let services = make_services(Some(sample_product()));
        let owner = Uuid::new_v4();
        let other = Uuid::new_v4();

        let created = services
            .log_item(
                owner,
                LogFoodInput {
                    log_date: sample_log_date(),
                    device_timezone: None,
                    meal_slot: Some(MealSlot::Breakfast),
                    item: FoodLogItemRef::Product(ProductId(Uuid::nil())),
                    quantity: Quantity::new(Amount::from_scaled(100, 0), UnitCode("g".to_string()))
                        .unwrap(),
                    notes: None,
                },
            )
            .await
            .unwrap();

        assert!(matches!(
            services.get_food_log(created.id(), other).await,
            Err(JournalError::NotFound(_))
        ));
        assert!(services.get_food_log(created.id(), owner).await.is_ok());
    }

    #[tokio::test]
    async fn test_update_food_log_can_clear_optional_fields() {
        let services = make_services(Some(sample_product()));
        let user_id = Uuid::new_v4();

        let created = services
            .log_item(
                user_id,
                LogFoodInput {
                    log_date: sample_log_date(),
                    device_timezone: Some("Asia/Kolkata".to_string()),
                    meal_slot: Some(MealSlot::Lunch),
                    item: FoodLogItemRef::Product(ProductId(Uuid::nil())),
                    quantity: Quantity::new(Amount::from_scaled(100, 0), UnitCode("g".to_string()))
                        .unwrap(),
                    notes: Some("clear me".to_string()),
                },
            )
            .await
            .unwrap();

        let updated = services
            .update_food_log(
                created.id(),
                user_id,
                UpdateFoodInput {
                    expected_updated_at: None,
                    log_date: None,
                    device_timezone: Some(None),
                    meal_slot: Some(None),
                    item: None,
                    quantity: None,
                    notes: Some(None),
                },
            )
            .await
            .unwrap();

        assert_eq!(updated.meal_slot(), None);
        assert_eq!(updated.device_timezone(), None);
        assert_eq!(updated.notes(), None);
    }

    #[derive(Clone, Copy, Debug)]
    enum ExpectedLogOutcome {
        Energy(i64),
        Validation,
    }

    // Sample product: 100 kcal per 100 g. 2 kg = 2000 g -> 2000 kcal.
    // Serving: 30 g per slice; 2 slices = 60 g -> 60 kcal.
    #[rstest]
    #[case::kg_is_converted_to_grams(sample_product(), 2, "kg", ExpectedLogOutcome::Energy(2000))]
    #[case::serving_multiples_are_expanded(
        sample_product_with_serving(),
        2,
        "slice",
        ExpectedLogOutcome::Energy(60)
    )]
    #[case::unknown_unit_is_rejected(sample_product(), 1, "cup", ExpectedLogOutcome::Validation)]
    #[tokio::test]
    async fn log_product_converts_quantity_units(
        #[case] product: Product,
        #[case] amount: i64,
        #[case] unit: &str,
        #[case] expected: ExpectedLogOutcome,
    ) {
        let services = make_services(Some(product));

        let result = services
            .log_item(
                Uuid::new_v4(),
                LogFoodInput {
                    log_date: sample_log_date(),
                    device_timezone: None,
                    meal_slot: None,
                    item: FoodLogItemRef::Product(ProductId(Uuid::nil())),
                    quantity: Quantity::new(Amount::from(amount), UnitCode(unit.to_string()))
                        .unwrap(),
                    notes: None,
                },
            )
            .await;

        match expected {
            ExpectedLogOutcome::Energy(expected_energy) => {
                let log = result.expect("quantity with a known unit should be logged");
                assert_eq!(log.nutrient_snapshots().len(), 1);
                assert_eq!(log.nutrient_snapshots()[0].nutrient_code.0, "ENERGY_KCAL");
                assert_eq!(
                    log.nutrient_snapshots()[0].amount,
                    Amount::from(expected_energy)
                );
            }
            ExpectedLogOutcome::Validation => {
                assert!(
                    matches!(&result, Err(JournalError::Validation(_))),
                    "expected Validation, got {result:?}"
                );
            }
        }
    }

    #[tokio::test]
    async fn test_update_existing_meal_log_recalculates_without_item_payload() {
        let services = make_services_with_meal(Some(sample_product()), sample_meal());
        let user_id = Uuid::new_v4();

        let created = services
            .log_item(
                user_id,
                LogFoodInput {
                    log_date: sample_log_date(),
                    device_timezone: None,
                    meal_slot: Some(MealSlot::Dinner),
                    item: FoodLogItemRef::Meal(MealId(Uuid::nil())),
                    quantity: Quantity::new(Amount::from_scaled(100, 0), UnitCode("g".to_string()))
                        .unwrap(),
                    notes: None,
                },
            )
            .await
            .unwrap();

        let updated = services
            .update_food_log(
                created.id(),
                user_id,
                UpdateFoodInput {
                    expected_updated_at: None,
                    log_date: None,
                    device_timezone: None,
                    meal_slot: None,
                    item: None,
                    quantity: Some(
                        Quantity::new(Amount::from_scaled(200, 0), UnitCode("g".to_string()))
                            .unwrap()
                            .into(),
                    ),
                    notes: None,
                },
            )
            .await
            .unwrap();

        assert!(matches!(updated.item(), FoodLogItemSnapshot::Meal { .. }));
        assert_eq!(updated.quantity_amount(), Amount::from_scaled(200, 0));
        assert_eq!(
            updated.nutrient_snapshots()[0].amount,
            Amount::from_scaled(200, 0)
        );
    }
}
