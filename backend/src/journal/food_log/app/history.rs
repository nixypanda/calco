use chrono::NaiveDate;
use std::sync::Arc;
use uuid::Uuid;

use crate::journal::food_log::domain::*;

#[derive(Clone)]
pub struct FoodLogHistoryService {
    food_log_repo: Arc<dyn FoodLogRepo>,
}

impl FoodLogHistoryService {
    pub fn new(food_log_repo: Arc<dyn FoodLogRepo>) -> Self {
        Self { food_log_repo }
    }

    pub async fn latest_slots_before(
        &self,
        user_id: Uuid,
        before_date: NaiveDate,
        lookback_days: Option<i64>,
    ) -> Result<Vec<LatestSlotLogs>, JournalError> {
        let date_range = latest_slots_window(before_date, lookback_days)?;
        let logs = self
            .food_log_repo
            .list_by_filter(FoodLogListFilter {
                user_id,
                date_range,
                meal_slot: None,
                items: Vec::new(),
            })
            .await?;

        Ok(latest_slots_from_logs(logs))
    }

    pub async fn list_recent_items(
        &self,
        user_id: Uuid,
        from_date: NaiveDate,
        to_date: NaiveDate,
        meal_slot: Option<MealSlot>,
    ) -> Result<Vec<RecentFoodLogItem>, JournalError> {
        let date_range = history_range(from_date, to_date)?;

        let logs = self
            .food_log_repo
            .list_by_filter(FoodLogListFilter {
                user_id,
                date_range,
                meal_slot,
                items: Vec::new(),
            })
            .await?;

        Ok(recent_items_from_logs(logs, to_date))
    }

    pub async fn summarize_by_date(
        &self,
        user_id: Uuid,
        from_date: NaiveDate,
        to_date: NaiveDate,
    ) -> Result<Vec<FoodLogDaySummary>, JournalError> {
        let date_range = history_range(from_date, to_date)?;

        let logs = self
            .food_log_repo
            .list_by_filter(FoodLogListFilter {
                user_id,
                date_range,
                meal_slot: None,
                items: Vec::new(),
            })
            .await?;

        Ok(summarize_logs_by_date(logs))
    }

    pub async fn find_last_used_items(
        &self,
        user_id: Uuid,
        from_date: NaiveDate,
        to_date: NaiveDate,
        meal_slot: Option<MealSlot>,
        items: &[FoodLogItemRef],
    ) -> Result<Vec<RecentFoodLogItem>, JournalError> {
        if items.is_empty() {
            return Ok(Vec::new());
        }

        let date_range = history_range(from_date, to_date)?;

        let logs = self
            .food_log_repo
            .list_by_filter(FoodLogListFilter {
                user_id,
                date_range,
                meal_slot,
                items: items.to_vec(),
            })
            .await?;

        Ok(recent_items_from_logs(logs, to_date))
    }

    pub async fn meal_recency(&self, user_id: Uuid) -> Result<Vec<MealLogRecency>, JournalError> {
        self.food_log_repo.list_meal_recency_by_user(user_id).await
    }

    pub async fn latest_logs_for_items(
        &self,
        user_id: Uuid,
        items: &[FoodLogItemRef],
    ) -> Result<Vec<FoodLog>, JournalError> {
        if items.is_empty() {
            return Ok(Vec::new());
        }
        self.food_log_repo
            .list_latest_by_user_and_items(user_id, items)
            .await
    }
}

#[cfg(test)]
mod tests {
    use super::super::test_support::*;
    use super::super::{FoodLogService, LogFoodInput};
    use super::FoodLogHistoryService;
    use crate::catalog::domain::calculation::Quantity;
    use crate::catalog::domain::{ProductId, UnitCode};
    use crate::journal::food_log::domain::{
        FoodLog, FoodLogItemRef, FoodLogRepo, JournalError, MealSlot,
    };
    use crate::shared::amount::Amount;
    use chrono::NaiveDate;
    use std::sync::Arc;
    use uuid::Uuid;

    #[tokio::test]
    async fn latest_logs_for_items_without_items_skips_the_repository() {
        let repository = Arc::new(MockFoodLogRepo::new());
        let history_services =
            FoodLogHistoryService::new(repository.clone() as Arc<dyn FoodLogRepo>);

        let logs = history_services
            .latest_logs_for_items(Uuid::new_v4(), &[])
            .await
            .unwrap();

        assert!(logs.is_empty());
        assert_eq!(
            repository.latest_by_user_and_items_calls(),
            0,
            "an empty item list must not reach the repository"
        );
    }

    #[tokio::test]
    async fn latest_slots_before_resolves_every_slot_in_one_call() {
        let (services, history_services) = make_services_and_history(Some(sample_product()));
        let user_id = Uuid::new_v4();
        let friday = NaiveDate::from_ymd_opt(2026, 6, 19).unwrap();
        let sunday = NaiveDate::from_ymd_opt(2026, 6, 21).unwrap();
        let monday = NaiveDate::from_ymd_opt(2026, 6, 22).unwrap();

        log_test_product(&services, user_id, friday, MealSlot::Breakfast, 100).await;
        log_test_product(&services, user_id, friday, MealSlot::Breakfast, 150).await;
        log_test_product(&services, user_id, friday, MealSlot::Lunch, 200).await;
        log_test_product(&services, user_id, sunday, MealSlot::Lunch, 250).await;

        let slots = history_services
            .latest_slots_before(user_id, monday, Some(30))
            .await
            .unwrap();

        assert_eq!(
            slots
                .iter()
                .map(|slot| (slot.meal_slot, slot.source_date, slot.logs.len()))
                .collect::<Vec<_>>(),
            vec![
                (MealSlot::Breakfast, friday, 2),
                (MealSlot::Lunch, sunday, 1),
            ]
        );
        assert_eq!(
            slots[1].logs[0].quantity_amount(),
            Amount::from_scaled(250, 0)
        );
    }

    #[tokio::test]
    async fn latest_slots_before_ignores_the_before_date_itself() {
        let (services, history_services) = make_services_and_history(Some(sample_product()));
        let user_id = Uuid::new_v4();
        let sunday = NaiveDate::from_ymd_opt(2026, 6, 21).unwrap();
        let monday = NaiveDate::from_ymd_opt(2026, 6, 22).unwrap();

        log_test_product(&services, user_id, sunday, MealSlot::Breakfast, 125).await;
        log_test_product(&services, user_id, monday, MealSlot::Breakfast, 150).await;

        let slots = history_services
            .latest_slots_before(user_id, monday, Some(30))
            .await
            .unwrap();

        assert_eq!(slots.len(), 1);
        assert_eq!(slots[0].source_date, sunday);
        assert_eq!(
            slots[0].logs[0].quantity_amount(),
            Amount::from_scaled(125, 0)
        );
    }

    #[tokio::test]
    async fn latest_slots_before_omits_slots_outside_the_lookback_window() {
        let (services, history_services) = make_services_and_history(Some(sample_product()));
        let user_id = Uuid::new_v4();
        let old_date = NaiveDate::from_ymd_opt(2026, 5, 1).unwrap();
        let friday = NaiveDate::from_ymd_opt(2026, 6, 19).unwrap();
        let monday = NaiveDate::from_ymd_opt(2026, 6, 22).unwrap();

        log_test_product(&services, user_id, old_date, MealSlot::Breakfast, 100).await;
        log_test_product(&services, user_id, friday, MealSlot::Dinner, 150).await;

        let slots = history_services
            .latest_slots_before(user_id, monday, Some(7))
            .await
            .unwrap();

        assert_eq!(slots.len(), 1);
        assert_eq!(slots[0].meal_slot, MealSlot::Dinner);
    }

    #[tokio::test]
    async fn history_rejects_invalid_lookback_days() {
        let history_services = empty_history_services();
        let result = history_services
            .latest_slots_before(
                Uuid::new_v4(),
                NaiveDate::from_ymd_opt(2026, 6, 22).unwrap(),
                Some(0),
            )
            .await;

        assert!(matches!(
            result,
            Err(JournalError::Validation(message)) if message == "lookback_days must be between 1 and 90"
        ));
    }

    #[tokio::test]
    async fn history_rejects_recent_items_inverted_date_range() {
        let history_services = empty_history_services();
        let result = history_services
            .list_recent_items(
                Uuid::new_v4(),
                NaiveDate::from_ymd_opt(2026, 6, 22).unwrap(),
                NaiveDate::from_ymd_opt(2026, 6, 21).unwrap(),
                None,
            )
            .await;

        assert!(matches!(result, Err(JournalError::Validation(_))));
    }

    #[tokio::test]
    async fn find_last_used_items_empty_items_returns_ok_before_range_validation() {
        let history_services = empty_history_services();

        let inverted = history_services
            .find_last_used_items(
                Uuid::new_v4(),
                NaiveDate::from_ymd_opt(2026, 6, 22).unwrap(),
                NaiveDate::from_ymd_opt(2026, 6, 21).unwrap(),
                None,
                &[],
            )
            .await;
        assert!(matches!(inverted, Ok(items) if items.is_empty()));

        let too_long = history_services
            .find_last_used_items(
                Uuid::new_v4(),
                NaiveDate::from_ymd_opt(2025, 1, 1).unwrap(),
                NaiveDate::from_ymd_opt(2026, 1, 3).unwrap(),
                None,
                &[],
            )
            .await;
        assert!(matches!(too_long, Ok(items) if items.is_empty()));
    }

    #[tokio::test]
    async fn history_summarizes_logs_by_date_for_requested_user() {
        let (services, history_services) = make_services_and_history(Some(sample_product()));
        let user_id = Uuid::new_v4();
        let other_user_id = Uuid::new_v4();
        let friday = NaiveDate::from_ymd_opt(2026, 6, 19).unwrap();
        let monday = NaiveDate::from_ymd_opt(2026, 6, 22).unwrap();

        log_test_product(&services, user_id, friday, MealSlot::Breakfast, 100).await;
        log_test_product(&services, user_id, friday, MealSlot::Lunch, 150).await;
        log_test_product(&services, user_id, monday, MealSlot::Dinner, 200).await;
        log_test_product(&services, other_user_id, friday, MealSlot::Breakfast, 500).await;

        let summaries = history_services
            .summarize_by_date(user_id, friday, monday)
            .await
            .unwrap();

        assert_eq!(summaries.len(), 2);
        assert_eq!(summaries[0].log_date, friday);
        assert_eq!(summaries[0].energy_kcal, Amount::from_scaled(250, 0));
        assert_eq!(summaries[1].log_date, monday);
        assert_eq!(summaries[1].energy_kcal, Amount::from_scaled(200, 0));
    }

    #[tokio::test]
    async fn history_rejects_summary_ranges_over_366_days() {
        let history_services = empty_history_services();
        let from_date = NaiveDate::from_ymd_opt(2025, 1, 1).unwrap();
        let to_date = NaiveDate::from_ymd_opt(2026, 1, 3).unwrap();

        let result = history_services
            .summarize_by_date(Uuid::new_v4(), from_date, to_date)
            .await;

        assert!(matches!(result, Err(JournalError::Validation(_))));
    }

    async fn log_test_product(
        services: &FoodLogService,
        user_id: Uuid,
        log_date: NaiveDate,
        meal_slot: MealSlot,
        amount_g: i64,
    ) -> FoodLog {
        services
            .log_item(
                user_id,
                LogFoodInput {
                    log_date,
                    device_timezone: None,
                    meal_slot: Some(meal_slot),
                    item: FoodLogItemRef::Product(ProductId(Uuid::nil())),
                    quantity: Quantity::new(
                        Amount::from_scaled(amount_g, 0),
                        UnitCode("g".to_string()),
                    )
                    .unwrap(),
                    notes: None,
                },
            )
            .await
            .unwrap()
    }
}
