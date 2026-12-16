use crate::db::{DbPool, DbTimestamp, QB};
use async_trait::async_trait;
use sea_query::{Expr, ExprTrait, Iden, InsertStatement, Order, Query, SelectStatement};
use sea_query_sqlx::SqlxBinder;
use uuid::Uuid;

use crate::auth::domain::*;

#[derive(Iden)]
enum UserProfiles {
    Table,
    Id,
    IdentityId,
    DisplayName,
    CreatedAt,
    UpdatedAt,
}

#[derive(Clone)]
pub struct PgUserProfileRepo {
    pool: DbPool,
}
impl PgUserProfileRepo {
    pub fn new(pool: DbPool) -> Self {
        Self { pool }
    }
}

fn profile_columns() -> [UserProfiles; 5] {
    [
        UserProfiles::Id,
        UserProfiles::IdentityId,
        UserProfiles::DisplayName,
        UserProfiles::CreatedAt,
        UserProfiles::UpdatedAt,
    ]
}

fn user_profile_find_by_identity_id_statement(identity_id: IdentityId) -> SelectStatement {
    Query::select()
        .columns(profile_columns())
        .from(UserProfiles::Table)
        .and_where(Expr::col(UserProfiles::IdentityId).eq(identity_id.0))
        .to_owned()
}

fn user_profile_find_by_id_statement(id: Uuid) -> SelectStatement {
    Query::select()
        .columns(profile_columns())
        .from(UserProfiles::Table)
        .and_where(Expr::col(UserProfiles::Id).eq(id))
        .to_owned()
}

fn user_profile_create_statement(profile: &UserProfile) -> InsertStatement {
    Query::insert()
        .into_table(UserProfiles::Table)
        .columns(profile_columns())
        .values_panic([
            profile.id.into(),
            profile.identity_id.0.into(),
            profile.display_name.as_str().into(),
            DbTimestamp::from_datetime(profile.created_at).into(),
            DbTimestamp::from_datetime(profile.updated_at).into(),
        ])
        .to_owned()
}

fn user_profile_list_all_statement() -> SelectStatement {
    Query::select()
        .columns(profile_columns())
        .from(UserProfiles::Table)
        .order_by(UserProfiles::CreatedAt, Order::Desc)
        .order_by(UserProfiles::Id, Order::Desc)
        .to_owned()
}

#[async_trait]
impl UserProfileRepo for PgUserProfileRepo {
    async fn find_by_identity_id(
        &self,
        identity_id: IdentityId,
    ) -> Result<Option<UserProfile>, AuthError> {
        let (sql, values) = user_profile_find_by_identity_id_statement(identity_id).build_sqlx(QB);
        let row =
            sqlx::query_as_with::<_, ProfileRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_optional(&self.pool)
                .await?;

        Ok(row.map(profile_row_to_user_profile))
    }

    async fn find_by_id(&self, id: Uuid) -> Result<Option<UserProfile>, AuthError> {
        let (sql, values) = user_profile_find_by_id_statement(id).build_sqlx(QB);
        let row =
            sqlx::query_as_with::<_, ProfileRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_optional(&self.pool)
                .await?;

        Ok(row.map(profile_row_to_user_profile))
    }

    async fn create(&self, profile: &UserProfile) -> Result<(), AuthError> {
        let (sql, values) = user_profile_create_statement(profile).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&self.pool)
            .await?;

        Ok(())
    }

    async fn list_all(&self) -> Result<Vec<UserProfile>, AuthError> {
        let (sql, values) = user_profile_list_all_statement().build_sqlx(QB);
        let rows =
            sqlx::query_as_with::<_, ProfileRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_all(&self.pool)
                .await?;

        Ok(rows.into_iter().map(profile_row_to_user_profile).collect())
    }
}

#[derive(sqlx::FromRow)]
struct ProfileRow {
    id: Uuid,
    identity_id: Uuid,
    display_name: String,
    created_at: DbTimestamp,
    updated_at: DbTimestamp,
}

fn profile_row_to_user_profile(row: ProfileRow) -> UserProfile {
    UserProfile {
        id: row.id,
        identity_id: IdentityId(row.identity_id),
        display_name: row.display_name,
        created_at: row.created_at.into(),
        updated_at: row.updated_at.into(),
    }
}

#[cfg(test)]
mod tests {
    use chrono::{DateTime, Utc};

    use super::*;
    use crate::auth::infra::db::PgIdentityRepo;

    fn sentinel(secs: i64, nanos: u32) -> DateTime<Utc> {
        DateTime::from_timestamp(secs, nanos).expect("valid fixture time")
    }

    #[cfg_attr(
        feature = "engine-postgres",
        sqlx::test(migrations = "migrations/postgres")
    )]
    #[cfg_attr(
        all(feature = "engine-sqlite", not(feature = "engine-postgres")),
        sqlx::test(migrations = "migrations/sqlite")
    )]
    async fn create_persists_supplied_timestamps_exactly(pool: DbPool) {
        let identity = Identity::new_user(
            Username::new("profile-sentinel").unwrap(),
            PasswordHash("hash".into()),
            sentinel(1_700_000_000, 111_111_000),
        );
        PgIdentityRepo::new(pool.clone())
            .create(&identity)
            .await
            .unwrap();

        let created_at = sentinel(1_700_000_100, 222_222_000);
        let updated_at = sentinel(1_700_000_200, 333_333_000);
        let mut profile = UserProfile::new(identity.id, "Sentinel", created_at);
        profile.updated_at = updated_at;

        let repo = PgUserProfileRepo::new(pool);
        repo.create(&profile).await.unwrap();

        let found = repo
            .find_by_id(profile.id)
            .await
            .unwrap()
            .expect("profile exists");
        assert_eq!(found.created_at, created_at);
        assert_eq!(found.updated_at, updated_at);
        let by_identity = repo
            .find_by_identity_id(identity.id)
            .await
            .unwrap()
            .expect("profile by identity");
        assert_eq!(by_identity.created_at, created_at);
        assert_eq!(by_identity.updated_at, updated_at);
    }
}
