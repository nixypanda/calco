use crate::shared::amount::{Amount, InvalidAmount};
use async_trait::async_trait;
use chrono::{DateTime, NaiveDate, Utc};
use chrono_tz::Tz;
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

        let expected_calories =
            calories_from_macros(protein_target_g, carbs_target_g, fat_target_g)
                .map_err(|_| JournalError::Validation("the goal targets are too large".into()))?;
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

fn calories_from_macros(
    protein_g: Amount,
    carbs_g: Amount,
    fat_g: Amount,
) -> Result<Amount, InvalidAmount> {
    protein_g
        .checked_mul(Amount::from(4))?
        .checked_add(carbs_g.checked_mul(Amount::from(4))?)?
        .checked_add(fat_g.checked_mul(Amount::from(9))?)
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

    /// Creates today's target, rejecting a date that is not today in
    /// `device_timezone`. Timezone validity is checked first.
    pub fn create_for_today(
        user_id: Uuid,
        local_date: NaiveDate,
        device_timezone: &str,
        targets: GoalTargets,
        now: DateTime<Utc>,
    ) -> Result<Self, JournalError> {
        let tz: Tz = device_timezone
            .parse()
            .map_err(|_| JournalError::Validation("invalid device_timezone".into()))?;
        let today_in_timezone = now.with_timezone(&tz).date_naive();

        if local_date != today_in_timezone {
            return Err(JournalError::Validation(
                "local_date must match today's date in device_timezone".into(),
            ));
        }

        Ok(Self::create(user_id, local_date, targets, now))
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct GoalTargetSnapshot {
    pub requested_date: NaiveDate,
    pub effective_from: Option<NaiveDate>,
    pub source: GoalTargetSource,
    pub targets: GoalTargets,
}

impl GoalTargetSnapshot {
    /// Snapshot for a requested date: the saved goal when effective, else defaults.
    pub fn resolve(requested_date: NaiveDate, goal: Option<GoalTarget>) -> Self {
        match goal {
            Some(goal) => Self::saved(requested_date, &goal),
            None => Self {
                requested_date,
                effective_from: None,
                source: GoalTargetSource::Default,
                targets: GoalTargets::defaults(),
            },
        }
    }

    /// Snapshot of a saved goal, effective from the goal's own date.
    pub fn saved(requested_date: NaiveDate, goal: &GoalTarget) -> Self {
        Self {
            requested_date,
            effective_from: Some(goal.effective_from),
            source: GoalTargetSource::Saved,
            targets: goal.targets.clone(),
        }
    }
}

#[async_trait]
pub trait GoalTargetRepo: Send + Sync {
    async fn find_effective_for_date(
        &self,
        user_id: Uuid,
        requested_date: NaiveDate,
    ) -> Result<Option<GoalTarget>, JournalError>;
    /// Also deletes the user's later-dated goals. They exist only when the last save
    /// was made further east, and would replace this newer one a day later.
    async fn upsert_and_delete_later(&self, goal_target: &GoalTarget) -> Result<(), JournalError>;
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    fn fixed_now() -> DateTime<Utc> {
        Utc.with_ymd_and_hms(2026, 1, 1, 20, 0, 0).unwrap()
    }

    #[test]
    fn create_for_today_rejects_invalid_timezone() {
        // 1999-01-01 is today in no timezone, so only the tz check can reject.
        let err = GoalTarget::create_for_today(
            Uuid::new_v4(),
            NaiveDate::from_ymd_opt(1999, 1, 1).unwrap(),
            "Mars/Olympus",
            GoalTargets::defaults(),
            fixed_now(),
        )
        .unwrap_err();

        assert!(matches!(err, JournalError::Validation(msg) if msg == "invalid device_timezone"));
    }

    #[test]
    fn create_for_today_rejects_date_not_today_in_timezone() {
        // 2026-01-01T20:00Z is already 2026-01-02 in Asia/Kolkata (UTC+5:30).
        let err = GoalTarget::create_for_today(
            Uuid::new_v4(),
            NaiveDate::from_ymd_opt(2026, 1, 1).unwrap(),
            "Asia/Kolkata",
            GoalTargets::defaults(),
            fixed_now(),
        )
        .unwrap_err();

        assert!(matches!(err, JournalError::Validation(msg)
                if msg == "local_date must match today's date in device_timezone"));
    }

    #[test]
    fn create_for_today_accepts_timezone_boundary_and_stamps_now() {
        let now = fixed_now();
        let local_date = NaiveDate::from_ymd_opt(2026, 1, 2).unwrap();
        let targets = GoalTargets::defaults();

        let goal = GoalTarget::create_for_today(
            Uuid::new_v4(),
            local_date,
            "Asia/Kolkata",
            targets.clone(),
            now,
        )
        .unwrap();

        assert_eq!(goal.effective_from, local_date);
        assert_eq!(goal.created_at, now);
        assert_eq!(goal.updated_at, now);
        assert_eq!(goal.targets, targets);
    }

    #[test]
    fn create_for_today_accepts_negative_offset_boundary() {
        // 2026-01-01T04:00Z is still 2025-12-31 in America/Los_Angeles (UTC-8).
        let now = Utc.with_ymd_and_hms(2026, 1, 1, 4, 0, 0).unwrap();

        let goal = GoalTarget::create_for_today(
            Uuid::new_v4(),
            NaiveDate::from_ymd_opt(2025, 12, 31).unwrap(),
            "America/Los_Angeles",
            GoalTargets::defaults(),
            now,
        )
        .unwrap();
        assert_eq!(
            goal.effective_from,
            NaiveDate::from_ymd_opt(2025, 12, 31).unwrap()
        );

        let err = GoalTarget::create_for_today(
            Uuid::new_v4(),
            NaiveDate::from_ymd_opt(2026, 1, 1).unwrap(),
            "America/Los_Angeles",
            GoalTargets::defaults(),
            now,
        )
        .unwrap_err();
        assert!(matches!(err, JournalError::Validation(msg)
                if msg == "local_date must match today's date in device_timezone"));
    }

    #[test]
    fn goal_snapshot_resolve_preserves_default_and_saved_shapes() {
        let requested_date = NaiveDate::from_ymd_opt(2026, 6, 20).unwrap();
        let effective_from = NaiveDate::from_ymd_opt(2026, 6, 15).unwrap();
        let saved_targets = GoalTargets::new(
            Amount::from(1620),
            Amount::from(100),
            Amount::from(125),
            Amount::from(80),
        )
        .unwrap();
        let goal = GoalTarget::create(
            Uuid::new_v4(),
            effective_from,
            saved_targets.clone(),
            fixed_now(),
        );

        let default_snapshot = GoalTargetSnapshot::resolve(requested_date, None);
        assert_eq!(default_snapshot.requested_date, requested_date);
        assert_eq!(default_snapshot.effective_from, None);
        assert_eq!(default_snapshot.source, GoalTargetSource::Default);
        assert_eq!(default_snapshot.targets, GoalTargets::defaults());

        let saved_snapshot = GoalTargetSnapshot::resolve(requested_date, Some(goal.clone()));
        assert_eq!(saved_snapshot.requested_date, requested_date);
        assert_eq!(saved_snapshot.effective_from, Some(effective_from));
        assert_eq!(saved_snapshot.source, GoalTargetSource::Saved);
        assert_eq!(saved_snapshot.targets, saved_targets);

        assert_eq!(
            GoalTargetSnapshot::saved(requested_date, &goal),
            saved_snapshot
        );
    }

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
