use std::sync::Arc;

use chrono::NaiveDate;
use uuid::Uuid;

use crate::journal::error::JournalError;
use crate::journal::food_log::app::FoodLogQueryPort;
use crate::journal::guidance::domain::{
    NutrientGuidanceRepo, NutritionDetails, nutrition_details_from_logs,
};

#[derive(Clone)]
pub struct NutritionDetailsService {
    food_logs: Arc<dyn FoodLogQueryPort>,
    nutrient_guidance_repo: Arc<dyn NutrientGuidanceRepo>,
}

impl NutritionDetailsService {
    pub fn new(
        food_logs: Arc<dyn FoodLogQueryPort>,
        nutrient_guidance_repo: Arc<dyn NutrientGuidanceRepo>,
    ) -> Self {
        Self {
            food_logs,
            nutrient_guidance_repo,
        }
    }
    pub async fn get_for_date(
        &self,
        actor_id: Uuid,
        date: NaiveDate,
    ) -> Result<NutritionDetails, JournalError> {
        let logs = self.food_logs.list_logs_for_date(actor_id, date).await?;
        Ok(nutrition_details_from_logs(
            date,
            self.nutrient_guidance_repo.current(),
            logs,
        ))
    }
}
