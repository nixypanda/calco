use std::sync::Arc;

use async_trait::async_trait;
use uuid::Uuid;

use crate::catalog::domain::ProductId;
use crate::catalog::domain::ProductLogHistory;
use crate::catalog::domain::search_ranking::SearchRecency;
use crate::catalog::error::CatalogError;
use crate::journal::error::JournalError;
use crate::journal::food_log::domain::FoodLogRepo;

/// Adapts the journal's food-log recency query to the catalog's
/// [`ProductLogHistory`] port, keeping the catalog context free of journal
/// dependencies.
pub struct FoodLogProductHistory {
    repo: Arc<dyn FoodLogRepo>,
}

impl FoodLogProductHistory {
    pub fn new(repo: Arc<dyn FoodLogRepo>) -> Self {
        Self { repo }
    }
}

#[async_trait]
impl ProductLogHistory for FoodLogProductHistory {
    async fn list_product_recency(
        &self,
        user_id: Uuid,
    ) -> Result<Vec<(ProductId, SearchRecency)>, CatalogError> {
        let rows = self
            .repo
            .list_product_recency_by_user(user_id)
            .await
            .map_err(|error| match error {
                JournalError::Database(error) => CatalogError::Database(error),
                other => CatalogError::Internal(other.to_string()),
            })?;

        Ok(rows
            .into_iter()
            .map(|row| {
                (
                    row.product_id,
                    SearchRecency::new(row.last_log_date, row.last_logged_at),
                )
            })
            .collect())
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use chrono::NaiveDate;

    use super::*;
    use crate::journal::food_log::domain::{
        FoodLog, FoodLogId, FoodLogItemRef, FoodLogListFilter, IdempotencyKey, MealLogRecency,
        ProductLogRecency,
    };

    struct StubFoodLogRepo {
        product_recency: Mutex<Option<Result<Vec<ProductLogRecency>, JournalError>>>,
    }

    impl StubFoodLogRepo {
        fn with_rows(rows: Vec<ProductLogRecency>) -> Self {
            Self {
                product_recency: Mutex::new(Some(Ok(rows))),
            }
        }

        fn with_error(error: JournalError) -> Self {
            Self {
                product_recency: Mutex::new(Some(Err(error))),
            }
        }
    }

    #[async_trait]
    impl FoodLogRepo for StubFoodLogRepo {
        async fn create(&self, _log: &FoodLog) -> Result<(), JournalError> {
            Ok(())
        }

        async fn create_many(&self, _logs: &[FoodLog]) -> Result<(), JournalError> {
            Ok(())
        }

        async fn find_by_id(&self, _id: FoodLogId) -> Result<Option<FoodLog>, JournalError> {
            Ok(None)
        }

        async fn find_by_user_and_key(
            &self,
            _user_id: Uuid,
            _idempotency_key: &IdempotencyKey,
        ) -> Result<Option<FoodLog>, JournalError> {
            Ok(None)
        }

        async fn list_by_user_and_date(
            &self,
            _user_id: Uuid,
            _log_date: NaiveDate,
        ) -> Result<Vec<FoodLog>, JournalError> {
            Ok(Vec::new())
        }

        async fn list_by_filter(
            &self,
            _filter: FoodLogListFilter,
        ) -> Result<Vec<FoodLog>, JournalError> {
            Ok(Vec::new())
        }

        async fn list_meal_recency_by_user(
            &self,
            _user_id: Uuid,
        ) -> Result<Vec<MealLogRecency>, JournalError> {
            Ok(Vec::new())
        }

        async fn list_product_recency_by_user(
            &self,
            _user_id: Uuid,
        ) -> Result<Vec<ProductLogRecency>, JournalError> {
            self.product_recency
                .lock()
                .unwrap()
                .take()
                .unwrap_or_else(|| Ok(Vec::new()))
        }

        async fn list_latest_by_user_and_items(
            &self,
            _user_id: Uuid,
            _items: &[FoodLogItemRef],
        ) -> Result<Vec<FoodLog>, JournalError> {
            Ok(Vec::new())
        }

        async fn update(&self, _log: &FoodLog, _replacing: &FoodLog) -> Result<(), JournalError> {
            Ok(())
        }

        async fn delete(&self, _id: FoodLogId) -> Result<(), JournalError> {
            Ok(())
        }
    }

    #[tokio::test]
    async fn product_history_maps_repo_rows_and_errors() {
        let product_id = ProductId::new();
        let date = NaiveDate::from_ymd_opt(2026, 1, 2).unwrap();
        let logged_at = date.and_hms_opt(8, 0, 0).unwrap().and_utc();

        let history = FoodLogProductHistory::new(Arc::new(StubFoodLogRepo::with_rows(vec![
            ProductLogRecency {
                product_id,
                last_log_date: date,
                last_logged_at: logged_at,
            },
        ])));
        assert_eq!(
            history.list_product_recency(Uuid::new_v4()).await.unwrap(),
            vec![(product_id, SearchRecency::new(date, logged_at))]
        );

        let history = FoodLogProductHistory::new(Arc::new(StubFoodLogRepo::with_error(
            JournalError::Database(sqlx::Error::RowNotFound),
        )));
        let error = history
            .list_product_recency(Uuid::new_v4())
            .await
            .unwrap_err();
        assert!(matches!(error, CatalogError::Database(_)));

        let history = FoodLogProductHistory::new(Arc::new(StubFoodLogRepo::with_error(
            JournalError::Validation("bad recency".into()),
        )));
        let error = history
            .list_product_recency(Uuid::new_v4())
            .await
            .unwrap_err();
        match error {
            CatalogError::Internal(message) => {
                assert!(message.contains("bad recency"), "got {message}");
            }
            other => panic!("expected Internal, got {other:?}"),
        }
    }
}
