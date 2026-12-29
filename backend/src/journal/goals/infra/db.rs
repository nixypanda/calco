use crate::db::{DbPool, DbTimestamp, QB};
use crate::shared::amount::Amount;
use async_trait::async_trait;
use chrono::NaiveDate;
use sea_query::{
    DeleteStatement, Expr, ExprTrait, Iden, InsertStatement, OnConflict, Order, Query,
    SelectStatement,
};
use sea_query_sqlx::SqlxBinder;
use uuid::Uuid;

use crate::journal::goals::domain::{GoalTarget, GoalTargetRepo, GoalTargets};

#[derive(Iden)]
enum GoalTargetVersions {
    Table,
    Id,
    UserId,
    EffectiveFrom,
    CalorieTarget,
    ProteinTargetG,
    CarbsTargetG,
    FatTargetG,
    CreatedAt,
    UpdatedAt,
}

#[derive(Clone)]
pub struct SqliteGoalTargetRepo {
    pool: DbPool,
}

impl SqliteGoalTargetRepo {
    pub fn new(pool: DbPool) -> Self {
        Self { pool }
    }
}

fn goal_target_find_effective_for_date_statement(
    user_id: Uuid,
    requested_date: NaiveDate,
) -> SelectStatement {
    Query::select()
        .columns([
            GoalTargetVersions::Id,
            GoalTargetVersions::UserId,
            GoalTargetVersions::EffectiveFrom,
            GoalTargetVersions::CalorieTarget,
            GoalTargetVersions::ProteinTargetG,
            GoalTargetVersions::CarbsTargetG,
            GoalTargetVersions::FatTargetG,
            GoalTargetVersions::CreatedAt,
            GoalTargetVersions::UpdatedAt,
        ])
        .from(GoalTargetVersions::Table)
        .and_where(Expr::col(GoalTargetVersions::UserId).eq(user_id))
        .and_where(Expr::col(GoalTargetVersions::EffectiveFrom).lte(requested_date))
        .order_by(GoalTargetVersions::EffectiveFrom, Order::Desc)
        .limit(1)
        .to_owned()
}

fn goal_target_upsert_statement(goal_target: &GoalTarget) -> InsertStatement {
    Query::insert()
        .into_table(GoalTargetVersions::Table)
        .columns([
            GoalTargetVersions::Id,
            GoalTargetVersions::UserId,
            GoalTargetVersions::EffectiveFrom,
            GoalTargetVersions::CalorieTarget,
            GoalTargetVersions::ProteinTargetG,
            GoalTargetVersions::CarbsTargetG,
            GoalTargetVersions::FatTargetG,
            GoalTargetVersions::CreatedAt,
            GoalTargetVersions::UpdatedAt,
        ])
        .values_panic([
            goal_target.id.into(),
            goal_target.user_id.into(),
            goal_target.effective_from.into(),
            goal_target.targets.calorie_target.into(),
            goal_target.targets.protein_target_g.into(),
            goal_target.targets.carbs_target_g.into(),
            goal_target.targets.fat_target_g.into(),
            DbTimestamp::from_datetime(goal_target.created_at).into(),
            DbTimestamp::from_datetime(goal_target.updated_at).into(),
        ])
        .on_conflict(
            OnConflict::columns([
                GoalTargetVersions::UserId,
                GoalTargetVersions::EffectiveFrom,
            ])
            .update_columns([
                GoalTargetVersions::CalorieTarget,
                GoalTargetVersions::ProteinTargetG,
                GoalTargetVersions::CarbsTargetG,
                GoalTargetVersions::FatTargetG,
                GoalTargetVersions::UpdatedAt,
            ])
            .to_owned(),
        )
        .to_owned()
}

fn goal_target_delete_by_user_id_and_later_date_statement(
    goal_target: &GoalTarget,
) -> DeleteStatement {
    Query::delete()
        .from_table(GoalTargetVersions::Table)
        .and_where(Expr::col(GoalTargetVersions::UserId).eq(goal_target.user_id))
        .and_where(Expr::col(GoalTargetVersions::EffectiveFrom).gt(goal_target.effective_from))
        .to_owned()
}

#[async_trait]
impl GoalTargetRepo for SqliteGoalTargetRepo {
    async fn find_effective_for_date(
        &self,
        user_id: Uuid,
        requested_date: NaiveDate,
    ) -> Result<Option<GoalTarget>, crate::journal::error::JournalError> {
        let (sql, values) =
            goal_target_find_effective_for_date_statement(user_id, requested_date).build_sqlx(QB);
        let row =
            sqlx::query_as_with::<_, GoalTargetRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_optional(&self.pool)
                .await?;

        row.map(goal_target_row_to_domain).transpose()
    }

    async fn upsert_and_delete_later(
        &self,
        goal_target: &GoalTarget,
    ) -> Result<(), crate::journal::error::JournalError> {
        let mut tx = crate::db::begin_write(&self.pool).await?;
        for (sql, values) in [
            goal_target_upsert_statement(goal_target).build_sqlx(QB),
            goal_target_delete_by_user_id_and_later_date_statement(goal_target).build_sqlx(QB),
        ] {
            sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .execute(&mut *tx)
                .await?;
        }
        tx.commit().await?;
        Ok(())
    }
}

fn goal_target_row_to_domain(
    row: GoalTargetRow,
) -> Result<GoalTarget, crate::journal::error::JournalError> {
    Ok(GoalTarget {
        id: row.id,
        user_id: row.user_id,
        effective_from: row.effective_from,
        targets: GoalTargets::new(
            row.calorie_target,
            row.protein_target_g,
            row.carbs_target_g,
            row.fat_target_g,
        )?,
        created_at: row.created_at.into(),
        updated_at: row.updated_at.into(),
    })
}

#[derive(sqlx::FromRow)]
struct GoalTargetRow {
    id: Uuid,
    user_id: Uuid,
    effective_from: NaiveDate,
    calorie_target: Amount,
    protein_target_g: Amount,
    carbs_target_g: Amount,
    fat_target_g: Amount,
    created_at: DbTimestamp,
    updated_at: DbTimestamp,
}

#[cfg(test)]
mod tests {
    use chrono::{DateTime, Utc};

    use super::*;

    fn date(year: i32, month: u32, day: u32) -> NaiveDate {
        NaiveDate::from_ymd_opt(year, month, day).unwrap()
    }

    fn timestamp(day: NaiveDate, hour: u32) -> DateTime<Utc> {
        day.and_hms_opt(hour, 0, 0).unwrap().and_utc()
    }

    async fn seed_identity_and_profile(pool: &DbPool, label: &str) -> Uuid {
        let identity_id = Uuid::new_v4();
        let user_id = Uuid::new_v4();

        sqlx::query(
            r#"
            INSERT INTO identities (
                id, username, password_hash, role, status, created_at, updated_at,
                session_security_stamp
            )
            VALUES ($1, $2, 'test-password-hash', 'user', 'active', $4, $4, $3)
            "#,
        )
        .bind(identity_id)
        .bind(format!("{label}-{identity_id}"))
        .bind(Uuid::new_v4())
        .bind(DbTimestamp::now())
        .execute(pool)
        .await
        .expect("seed identity");

        sqlx::query(
            r#"
            INSERT INTO user_profiles (id, identity_id, display_name, created_at, updated_at)
            VALUES ($1, $2, $3, $4, $4)
            "#,
        )
        .bind(user_id)
        .bind(identity_id)
        .bind(label)
        .bind(DbTimestamp::now())
        .execute(pool)
        .await
        .expect("seed user profile");

        user_id
    }

    #[sqlx::test]
    async fn finds_latest_effective_goal_on_or_before_date(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "goals-effective-date").await;
        let other_user_id = seed_identity_and_profile(&pool, "goals-effective-date-other").await;
        let repository = SqliteGoalTargetRepo::new(pool.clone());

        let february = GoalTarget::create(
            user_id,
            date(2026, 2, 1),
            GoalTargets::new(
                Amount::from(2290),
                Amount::from(160),
                Amount::from(255),
                Amount::from(70),
            )
            .expect("valid goal targets"),
            timestamp(date(2026, 2, 1), 8),
        );
        let other_user_goal = GoalTarget::create(
            other_user_id,
            date(2026, 1, 15),
            GoalTargets::new(
                Amount::from(1560),
                Amount::from(120),
                Amount::from(180),
                Amount::from(40),
            )
            .expect("valid other-user goal targets"),
            timestamp(date(2026, 1, 15), 8),
        );
        let january = GoalTarget::create(
            user_id,
            date(2026, 1, 1),
            GoalTargets::defaults(),
            timestamp(date(2026, 3, 1), 8),
        );

        // Insertion order (January before February) and created_at order
        // (January later than February) both contradict effective-date order.
        repository
            .upsert_and_delete_later(&january)
            .await
            .expect("upsert january goal");
        repository
            .upsert_and_delete_later(&february)
            .await
            .expect("upsert february goal");
        repository
            .upsert_and_delete_later(&other_user_goal)
            .await
            .expect("upsert other-user goal");

        let before_first = repository
            .find_effective_for_date(user_id, date(2025, 12, 31))
            .await
            .expect("find goal before first effective date");
        assert!(before_first.is_none());

        let on_january_effective_date = repository
            .find_effective_for_date(user_id, date(2026, 1, 1))
            .await
            .expect("find january goal on its effective date")
            .expect("january goal is effective on its own effective date");
        assert_eq!(on_january_effective_date.effective_from, date(2026, 1, 1));
        assert_eq!(
            on_january_effective_date.targets.calorie_target,
            Amount::from(2100)
        );

        let on_february_effective_date = repository
            .find_effective_for_date(user_id, date(2026, 2, 1))
            .await
            .expect("find february goal on its effective date")
            .expect("february goal is effective on its own effective date");
        assert_eq!(on_february_effective_date.effective_from, date(2026, 2, 1));
        assert_eq!(
            on_february_effective_date.targets.calorie_target,
            Amount::from(2290)
        );
        assert_eq!(
            on_february_effective_date.targets.protein_target_g,
            Amount::from(160)
        );
        assert_eq!(
            on_february_effective_date.targets.carbs_target_g,
            Amount::from(255)
        );
        assert_eq!(
            on_february_effective_date.targets.fat_target_g,
            Amount::from(70)
        );

        let after_january = repository
            .find_effective_for_date(user_id, date(2026, 2, 15))
            .await
            .expect("find february goal after its effective date")
            .expect("february goal is effective after its effective date");
        assert_eq!(after_january.effective_from, date(2026, 2, 1));
        assert_eq!(after_january.targets.calorie_target, Amount::from(2290));

        let between = repository
            .find_effective_for_date(user_id, date(2026, 1, 15))
            .await
            .expect("find january goal between effective dates")
            .expect("january goal is effective between effective dates");
        assert_eq!(
            between.effective_from,
            date(2026, 1, 1),
            "another user's goal must not be selected"
        );
        assert_eq!(between.targets.calorie_target, Amount::from(2100));
    }

    fn sentinel_dt(year: i32, micros: i64) -> DateTime<Utc> {
        use chrono::{Duration, TimeZone};
        Utc.with_ymd_and_hms(year, 1, 2, 3, 4, 5).unwrap() + Duration::microseconds(micros)
    }

    #[sqlx::test]
    async fn upsert_persists_supplied_timestamps_and_preserves_created(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "goals-sentinel").await;
        let repository = SqliteGoalTargetRepo::new(pool);

        let created_at = sentinel_dt(2020, 123_456);
        let first = GoalTarget::create(
            user_id,
            date(2026, 2, 1),
            GoalTargets::defaults(),
            created_at,
        );
        repository.upsert_and_delete_later(&first).await.unwrap();
        let found = repository
            .find_effective_for_date(user_id, date(2026, 2, 1))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(found.created_at, created_at);
        assert_eq!(found.updated_at, created_at);

        let updated_at = sentinel_dt(2021, 654_321);
        let second = GoalTarget::create(
            user_id,
            date(2026, 2, 1),
            GoalTargets::new(
                Amount::from(2290),
                Amount::from(160),
                Amount::from(255),
                Amount::from(70),
            )
            .unwrap(),
            updated_at,
        );
        repository.upsert_and_delete_later(&second).await.unwrap();
        let found = repository
            .find_effective_for_date(user_id, date(2026, 2, 1))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            found.created_at, created_at,
            "created_at must be preserved on upsert"
        );
        assert_eq!(
            found.updated_at, updated_at,
            "updated_at must be the supplied value"
        );
        assert_eq!(found.targets.calorie_target, Amount::from(2290));
    }
}
