use crate::shared::amount::Amount;
use async_trait::async_trait;
use chrono::{DateTime, NaiveDate, Utc};
use uuid::Uuid;

use crate::journal::error::JournalError;

pub const DEFAULT_CALORIE_TARGET: i64 = 2100;
pub const DEFAULT_PROTEIN_TARGET_G: i64 = 150;
pub const DEFAULT_CARBS_TARGET_G: i64 = 240;
pub const DEFAULT_FAT_TARGET_G: i64 = 60;

#[derive(Clone, Debug, PartialEq)]
pub struct GoalTargets {
    pub calorie_target: Amount,
    pub protein_target_g: Amount,
    pub carbs_target_g: Amount,
    pub fat_target_g: Amount,
}

impl GoalTargets {
    pub fn new(
        calorie_target: Amount,
        protein_target_g: Amount,
        carbs_target_g: Amount,
        fat_target_g: Amount,
    ) -> Result<Self, JournalError> {
        if calorie_target <= Amount::ZERO {
            return Err(JournalError::Validation(
                "calorie_target must be greater than 0".into(),
            ));
        }
        if protein_target_g < Amount::ZERO {
            return Err(JournalError::Validation(
                "protein_target_g must be greater than or equal to 0".into(),
            ));
        }
        if carbs_target_g < Amount::ZERO {
            return Err(JournalError::Validation(
                "carbs_target_g must be greater than or equal to 0".into(),
            ));
        }
        if fat_target_g < Amount::ZERO {
            return Err(JournalError::Validation(
                "fat_target_g must be greater than or equal to 0".into(),
            ));
        }

        let expected_calories = protein_target_g * Amount::from(4)
            + carbs_target_g * Amount::from(4)
            + fat_target_g * Amount::from(9);
        // Compare at canonical 6dp: f64 macro arithmetic can land an ulp
        // away from the spelled calorie total (e.g. protein 44.02 +
        // carbs 373.03 + fat 20.67 gives 1854.2299999999998, not the
        // spelled 1854.23) even when the decimal values agree exactly.
        if calorie_target.round_dp(6) != expected_calories.round_dp(6) {
            return Err(JournalError::Validation(
                "calorie_target must equal protein_target_g * 4 + carbs_target_g * 4 + fat_target_g * 9".into(),
            ));
        }

        Ok(Self {
            calorie_target,
            protein_target_g,
            carbs_target_g,
            fat_target_g,
        })
    }

    pub fn defaults() -> Self {
        Self {
            calorie_target: Amount::from(DEFAULT_CALORIE_TARGET),
            protein_target_g: Amount::from(DEFAULT_PROTEIN_TARGET_G),
            carbs_target_g: Amount::from(DEFAULT_CARBS_TARGET_G),
            fat_target_g: Amount::from(DEFAULT_FAT_TARGET_G),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GoalTargetSource {
    Default,
    Saved,
}

#[derive(Clone, Debug, PartialEq)]
pub struct GoalTarget {
    pub id: Uuid,
    pub user_id: Uuid,
    pub effective_from: NaiveDate,
    pub targets: GoalTargets,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

impl GoalTarget {
    pub fn create(
        user_id: Uuid,
        effective_from: NaiveDate,
        targets: GoalTargets,
        now: DateTime<Utc>,
    ) -> Self {
        Self {
            id: Uuid::new_v4(),
            user_id,
            effective_from,
            targets,
            created_at: now,
            updated_at: now,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct GoalTargetSnapshot {
    pub requested_date: NaiveDate,
    pub effective_from: Option<NaiveDate>,
    pub source: GoalTargetSource,
    pub targets: GoalTargets,
}

#[async_trait]
pub trait GoalTargetRepo: Send + Sync {
    async fn find_effective_for_date(
        &self,
        user_id: Uuid,
        requested_date: NaiveDate,
    ) -> Result<Option<GoalTarget>, JournalError>;
    async fn upsert(&self, goal_target: &GoalTarget) -> Result<(), JournalError>;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn goal_targets_accept_decimal_exact_formula_at_canonical_precision() {
        // 44.02*4 + 373.03*4 + 20.67*9 == 1854.23 in decimal, but plain
        // f64 evaluation yields 1854.2299999999998. Canonical 6dp
        // comparison accepts the spelled total.
        let result = GoalTargets::new(
            "1854.23".parse().unwrap(),
            "44.02".parse().unwrap(),
            "373.03".parse().unwrap(),
            "20.67".parse().unwrap(),
        );
        assert!(
            result.is_ok(),
            "decimal-exact formula must accept: {result:?}"
        );

        // A genuinely different total still rejects.
        let result = GoalTargets::new(
            "1854.24".parse().unwrap(),
            "44.02".parse().unwrap(),
            "373.03".parse().unwrap(),
            "20.67".parse().unwrap(),
        );
        assert!(matches!(result, Err(JournalError::Validation(_))));
    }

    #[test]
    fn goal_targets_reject_formula_mismatch() {
        let result = GoalTargets::new(
            Amount::from(100),
            Amount::from(10),
            Amount::from(10),
            Amount::from(10),
        );

        assert!(matches!(result, Err(JournalError::Validation(_))));
    }
}
