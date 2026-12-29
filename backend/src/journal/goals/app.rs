use std::sync::Arc;

use chrono::NaiveDate;

use crate::journal::error::JournalError;
use crate::journal::goals::domain::{GoalTarget, GoalTargetRepo, GoalTargetSnapshot, GoalTargets};
use crate::shared::clock::{Clock, SystemClock};

#[derive(Clone)]
pub struct GoalTargetService {
    repo: Arc<dyn GoalTargetRepo>,
    clock: Arc<dyn Clock>,
}

impl GoalTargetService {
    pub fn new(repo: Arc<dyn GoalTargetRepo>) -> Self {
        Self::with_clock(repo, Arc::new(SystemClock))
    }

    pub fn with_clock(repo: Arc<dyn GoalTargetRepo>, clock: Arc<dyn Clock>) -> Self {
        Self { repo, clock }
    }

    pub async fn get_goal_for_date(
        &self,
        actor_id: uuid::Uuid,
        requested_date: NaiveDate,
    ) -> Result<GoalTargetSnapshot, JournalError> {
        let goal_target = self
            .repo
            .find_effective_for_date(actor_id, requested_date)
            .await?;
        Ok(GoalTargetSnapshot::resolve(requested_date, goal_target))
    }

    pub async fn save_goal_for_today(
        &self,
        actor_id: uuid::Uuid,
        local_date: NaiveDate,
        device_timezone: &str,
        targets: GoalTargets,
    ) -> Result<GoalTargetSnapshot, JournalError> {
        let now = self.clock.now();
        let goal =
            GoalTarget::create_for_today(actor_id, local_date, device_timezone, targets, now)?;
        self.repo.upsert_and_delete_later(&goal).await?;

        Ok(GoalTargetSnapshot::saved(local_date, &goal))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::shared::amount::Amount;
    use async_trait::async_trait;
    use chrono::{Duration, NaiveDate, TimeZone, Utc};
    use chrono_tz::Tz;
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use uuid::Uuid;

    use crate::journal::goals::domain::{GoalTarget, GoalTargetSource};

    struct CountingClock {
        now: chrono::DateTime<Utc>,
        calls: AtomicUsize,
    }

    impl CountingClock {
        fn new(now: chrono::DateTime<Utc>) -> Self {
            Self {
                now,
                calls: AtomicUsize::new(0),
            }
        }
    }

    impl Clock for CountingClock {
        fn now(&self) -> chrono::DateTime<Utc> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            self.now
        }
    }

    struct MockGoalTargetRepo {
        goal_targets: Mutex<Vec<GoalTarget>>,
    }

    impl MockGoalTargetRepo {
        fn new(goal_targets: Vec<GoalTarget>) -> Self {
            Self {
                goal_targets: Mutex::new(goal_targets),
            }
        }
    }

    #[async_trait]
    impl GoalTargetRepo for MockGoalTargetRepo {
        async fn find_effective_for_date(
            &self,
            user_id: Uuid,
            requested_date: NaiveDate,
        ) -> Result<Option<GoalTarget>, JournalError> {
            let goal_targets = self.goal_targets.lock().unwrap();
            Ok(goal_targets
                .iter()
                .filter(|goal| goal.user_id == user_id && goal.effective_from <= requested_date)
                .max_by_key(|goal| goal.effective_from)
                .cloned())
        }

        async fn upsert_and_delete_later(
            &self,
            goal_target: &GoalTarget,
        ) -> Result<(), JournalError> {
            let mut goal_targets = self.goal_targets.lock().unwrap();
            goal_targets.retain(|goal| {
                goal.user_id != goal_target.user_id
                    || goal.effective_from <= goal_target.effective_from
            });
            match goal_targets.iter_mut().find(|goal| {
                goal.user_id == goal_target.user_id
                    && goal.effective_from == goal_target.effective_from
            }) {
                Some(existing) => {
                    existing.targets = goal_target.targets.clone();
                    existing.updated_at = goal_target.updated_at;
                }
                None => goal_targets.push(goal_target.clone()),
            }
            Ok(())
        }
    }

    impl MockGoalTargetRepo {
        async fn find_by_user_id_and_effective_from(
            &self,
            user_id: Uuid,
            effective_from: NaiveDate,
        ) -> Result<Option<GoalTarget>, JournalError> {
            let goal_targets = self.goal_targets.lock().unwrap();
            Ok(goal_targets
                .iter()
                .find(|goal| goal.user_id == user_id && goal.effective_from == effective_from)
                .cloned())
        }
    }

    fn sample_targets(calories: i64, protein: i64, carbs: i64, fat: i64) -> GoalTargets {
        GoalTargets::new(
            Amount::from(calories),
            Amount::from(protein),
            Amount::from(carbs),
            Amount::from(fat),
        )
        .unwrap()
    }

    #[tokio::test]
    async fn effective_goal_lookup_does_not_cross_user_boundaries() {
        let actor_id = Uuid::new_v4();
        let other_user_id = Uuid::new_v4();
        let requested_date = NaiveDate::from_ymd_opt(2026, 6, 16).unwrap();
        let other_users_targets = sample_targets(2290, 160, 255, 70);
        let service =
            GoalTargetService::new(Arc::new(MockGoalTargetRepo::new(vec![GoalTarget::create(
                other_user_id,
                NaiveDate::from_ymd_opt(2026, 6, 15).unwrap(),
                other_users_targets,
                Utc::now(),
            )])));

        let snapshot = service
            .get_goal_for_date(actor_id, requested_date)
            .await
            .unwrap();

        assert_eq!(snapshot.source, GoalTargetSource::Default);
        assert_eq!(snapshot.targets, GoalTargets::defaults());
    }

    #[tokio::test]
    async fn save_today_does_not_overwrite_another_users_goal() {
        // Fixed instant: 2026-01-01T20:00Z is already 2026-01-02 in Asia/Kolkata.
        let now = Utc.with_ymd_and_hms(2026, 1, 1, 20, 0, 0).unwrap();
        let actor_id = Uuid::new_v4();
        let other_user_id = Uuid::new_v4();
        let timezone = "Asia/Kolkata";
        let local_date = now
            .with_timezone(&timezone.parse::<Tz>().unwrap())
            .date_naive();
        let other_users_targets = sample_targets(2100, 150, 240, 60);
        let repo = Arc::new(MockGoalTargetRepo::new(vec![GoalTarget::create(
            other_user_id,
            local_date,
            other_users_targets.clone(),
            now - Duration::days(1),
        )]));
        let service =
            GoalTargetService::with_clock(repo.clone(), Arc::new(CountingClock::new(now)));

        service
            .save_goal_for_today(
                actor_id,
                local_date,
                timezone,
                sample_targets(2290, 160, 255, 70),
            )
            .await
            .unwrap();

        let other_users_goal = repo
            .find_by_user_id_and_effective_from(other_user_id, local_date)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(other_users_goal.targets, other_users_targets);
        assert_eq!(repo.goal_targets.lock().unwrap().len(), 2);
    }

    #[tokio::test]
    async fn save_rejects_non_today_local_date() {
        // Fixed instant so the "yesterday" date cannot race a real midnight.
        let now = Utc.with_ymd_and_hms(2026, 1, 1, 20, 0, 0).unwrap();
        let services = GoalTargetService::with_clock(
            Arc::new(MockGoalTargetRepo::new(vec![])),
            Arc::new(CountingClock::new(now)),
        );
        let user_id = Uuid::new_v4();
        let timezone = "Asia/Kolkata";
        let local_date = now
            .with_timezone(&timezone.parse::<Tz>().unwrap())
            .date_naive()
            - Duration::days(1);

        let result = services
            .save_goal_for_today(
                user_id,
                local_date,
                timezone,
                sample_targets(2100, 150, 240, 60),
            )
            .await;

        assert!(matches!(result, Err(JournalError::Validation(_))));
    }

    #[tokio::test]
    async fn save_with_fixed_clock_reads_clock_once_and_stamps_now() {
        // 2026-01-01T20:00Z is already 2026-01-02 in Asia/Kolkata (UTC+5:30).
        let now = Utc.with_ymd_and_hms(2026, 1, 1, 20, 0, 0).unwrap();
        let clock = Arc::new(CountingClock::new(now));
        let repo = Arc::new(MockGoalTargetRepo::new(vec![]));
        let service = GoalTargetService::with_clock(repo.clone(), clock.clone());
        let actor_id = Uuid::new_v4();
        let local_date = NaiveDate::from_ymd_opt(2026, 1, 2).unwrap();

        service
            .save_goal_for_today(
                actor_id,
                local_date,
                "Asia/Kolkata",
                sample_targets(1620, 100, 125, 80),
            )
            .await
            .unwrap();

        assert_eq!(clock.calls.load(Ordering::SeqCst), 1);
        let stored = repo
            .find_by_user_id_and_effective_from(actor_id, local_date)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(stored.created_at, now);
        assert_eq!(stored.updated_at, now);
    }
}
