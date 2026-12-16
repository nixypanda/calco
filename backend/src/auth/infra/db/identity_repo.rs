use crate::db::{DbPool, DbTimestamp, QB};
use async_trait::async_trait;
use sea_query::{Expr, ExprTrait, Iden, InsertStatement, Query, SelectStatement, UpdateStatement};
use sea_query_sqlx::SqlxBinder;
use std::collections::HashSet;
use uuid::Uuid;

use crate::auth::domain::*;

#[derive(Iden)]
enum Identities {
    Table,
    Id,
    Username,
    PasswordHash,
    Role,
    Status,
    SessionSecurityStamp,
    CreatedAt,
    UpdatedAt,
}

#[derive(Clone)]
pub struct PgIdentityRepo {
    pool: DbPool,
}
impl PgIdentityRepo {
    pub fn new(pool: DbPool) -> Self {
        Self { pool }
    }
}

fn identity_columns() -> [Identities; 8] {
    [
        Identities::Id,
        Identities::Username,
        Identities::PasswordHash,
        Identities::Role,
        Identities::Status,
        Identities::SessionSecurityStamp,
        Identities::CreatedAt,
        Identities::UpdatedAt,
    ]
}

fn identity_find_by_username_statement(username: &str) -> SelectStatement {
    Query::select()
        .columns(identity_columns())
        .from(Identities::Table)
        .and_where(Expr::col(Identities::Username).eq(username))
        .to_owned()
}

fn identity_find_by_id_statement(id: IdentityId) -> SelectStatement {
    Query::select()
        .columns(identity_columns())
        .from(Identities::Table)
        .and_where(Expr::col(Identities::Id).eq(id.0))
        .to_owned()
}

const IDENTITY_FIND_BY_IDS_BATCH_SIZE: usize = 500;

fn identity_find_by_ids_statement(ids: &[Uuid]) -> SelectStatement {
    Query::select()
        .columns(identity_columns())
        .from(Identities::Table)
        .and_where(Expr::col(Identities::Id).is_in(ids.to_vec()))
        .to_owned()
}

fn identity_create_statement(identity: &Identity) -> InsertStatement {
    Query::insert()
        .into_table(Identities::Table)
        .columns(identity_columns())
        .values_panic([
            identity.id.0.into(),
            identity.username.as_str().into(),
            identity.password_hash.0.as_str().into(),
            identity.role.as_str().into(),
            identity.status.as_str().into(),
            identity.session_security_stamp.0.into(),
            DbTimestamp::from_datetime(identity.created_at).into(),
            DbTimestamp::from_datetime(identity.updated_at).into(),
        ])
        .to_owned()
}

fn identity_update_statement(identity: &Identity) -> UpdateStatement {
    Query::update()
        .table(Identities::Table)
        .values([
            (
                Identities::PasswordHash,
                identity.password_hash.0.as_str().into(),
            ),
            (Identities::Status, identity.status.as_str().into()),
            (
                Identities::SessionSecurityStamp,
                identity.session_security_stamp.0.into(),
            ),
            (
                Identities::UpdatedAt,
                DbTimestamp::from_datetime(identity.updated_at).into(),
            ),
        ])
        .and_where(Expr::col(Identities::Id).eq(identity.id.0))
        .to_owned()
}

fn identity_exists_admin_statement() -> SelectStatement {
    Query::select()
        .expr(Expr::exists(
            Query::select()
                .expr(Expr::val(1))
                .from(Identities::Table)
                .and_where(Expr::col(Identities::Role).eq(IdentityRole::Admin.as_str()))
                .to_owned(),
        ))
        .to_owned()
}

#[async_trait]
impl IdentityRepo for PgIdentityRepo {
    async fn find_by_username(&self, username: &str) -> Result<Option<Identity>, AuthError> {
        let (sql, values) = identity_find_by_username_statement(username).build_sqlx(QB);
        let row =
            sqlx::query_as_with::<_, IdentityRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_optional(&self.pool)
                .await?;

        row.map(identity_row_to_identity).transpose()
    }

    async fn find_by_id(&self, id: IdentityId) -> Result<Option<Identity>, AuthError> {
        let (sql, values) = identity_find_by_id_statement(id).build_sqlx(QB);
        let row =
            sqlx::query_as_with::<_, IdentityRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_optional(&self.pool)
                .await?;

        row.map(identity_row_to_identity).transpose()
    }

    async fn find_by_ids(&self, ids: &[IdentityId]) -> Result<Vec<Identity>, AuthError> {
        let mut seen = HashSet::new();
        let ids: Vec<Uuid> = ids
            .iter()
            .map(|id| id.0)
            .filter(|id| seen.insert(*id))
            .collect();
        let mut identities = Vec::new();
        for chunk in ids.chunks(IDENTITY_FIND_BY_IDS_BATCH_SIZE) {
            let (sql, values) = identity_find_by_ids_statement(chunk).build_sqlx(QB);
            let rows =
                sqlx::query_as_with::<_, IdentityRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                    .fetch_all(&self.pool)
                    .await?;
            for row in rows {
                identities.push(identity_row_to_identity(row)?);
            }
        }
        Ok(identities)
    }

    async fn create(&self, identity: &Identity) -> Result<(), AuthError> {
        let (sql, values) = identity_create_statement(identity).build_sqlx(QB);
        let result = sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&self.pool)
            .await;

        match result {
            Ok(_) => Ok(()),
            // Portable mapping: engines do not all report which constraint
            // fired, so re-read the conflicting state instead of inspecting
            // a constraint name (see map_identity_insert_error).
            Err(err) => Err(self.map_identity_insert_error(identity, err).await),
        }
    }

    async fn update(&self, identity: &Identity) -> Result<(), AuthError> {
        let (sql, values) = identity_update_statement(identity).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&self.pool)
            .await?;

        Ok(())
    }

    async fn exists_admin(&self) -> Result<bool, AuthError> {
        let (sql, values) = identity_exists_admin_statement().build_sqlx(QB);
        let row: (bool,) =
            sqlx::query_as_with::<_, (bool,), _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_one(&self.pool)
                .await?;

        Ok(row.0)
    }
}

impl PgIdentityRepo {
    async fn map_identity_insert_error(&self, identity: &Identity, err: sqlx::Error) -> AuthError {
        if let sqlx::Error::Database(db_err) = &err
            && db_err.is_unique_violation()
        {
            // Deterministic precedence, independent of which index the
            // engine happened to check first:
            //   1. attempted id already exists  -> Database (PK collision,
            //      never mis-reported as a username/admin conflict)
            //   2. username already exists      -> UsernameTaken
            //   3. admin insert with an admin present -> AdminAlreadyExists
            //   4. anything else                -> Database
            if matches!(self.find_by_id(identity.id).await, Ok(Some(_))) {
                return AuthError::Database(err);
            }
            if let Ok(Some(_)) = self.find_by_username(identity.username.as_str()).await {
                return AuthError::UsernameTaken;
            }
            if identity.role == IdentityRole::Admin
                && let Ok(true) = self.exists_admin().await
            {
                return AuthError::AdminAlreadyExists;
            }
        }
        AuthError::Database(err)
    }
}

#[derive(sqlx::FromRow)]
struct IdentityRow {
    id: Uuid,
    username: String,
    password_hash: String,
    role: String,
    status: String,
    session_security_stamp: Uuid,
    created_at: DbTimestamp,
    updated_at: DbTimestamp,
}

fn identity_row_to_identity(row: IdentityRow) -> Result<Identity, AuthError> {
    Ok(Identity {
        id: IdentityId(row.id),
        username: Username::new(&row.username)?,
        password_hash: PasswordHash(row.password_hash),
        role: row.role.parse::<IdentityRole>()?,
        status: row.status.parse::<IdentityStatus>()?,
        session_security_stamp: SessionSecurityStamp(row.session_security_stamp),
        created_at: row.created_at.into(),
        updated_at: row.updated_at.into(),
    })
}

#[cfg(test)]
mod tests {
    use chrono::{DateTime, Utc};

    use super::*;

    fn identity(username: &str, admin: bool) -> Identity {
        let now = DateTime::from_timestamp(1_780_000_000, 0).expect("valid fixture time");
        let username = Username::new(username).expect("valid username");
        if admin {
            Identity::new_admin(username, PasswordHash("hash".into()), now)
        } else {
            Identity::new_user(username, PasswordHash("hash".into()), now)
        }
    }

    #[cfg_attr(
        feature = "engine-postgres",
        sqlx::test(migrations = "migrations/postgres")
    )]
    #[cfg_attr(
        all(feature = "engine-sqlite", not(feature = "engine-postgres")),
        sqlx::test(migrations = "migrations/sqlite")
    )]
    async fn duplicate_username_maps_to_username_taken(pool: DbPool) {
        let repo = PgIdentityRepo::new(pool);
        repo.create(&identity("taken-name", false)).await.unwrap();

        let err = repo
            .create(&identity("taken-name", false))
            .await
            .expect_err("duplicate username must be rejected");
        assert!(
            matches!(err, AuthError::UsernameTaken),
            "expected UsernameTaken, got {err:?}"
        );
    }

    #[cfg_attr(
        feature = "engine-postgres",
        sqlx::test(migrations = "migrations/postgres")
    )]
    #[cfg_attr(
        all(feature = "engine-sqlite", not(feature = "engine-postgres")),
        sqlx::test(migrations = "migrations/sqlite")
    )]
    async fn second_admin_maps_to_admin_already_exists(pool: DbPool) {
        let repo = PgIdentityRepo::new(pool);
        repo.create(&identity("first-admin", true)).await.unwrap();

        let err = repo
            .create(&identity("second-admin", true))
            .await
            .expect_err("second admin must be rejected");
        assert!(
            matches!(err, AuthError::AdminAlreadyExists),
            "expected AdminAlreadyExists, got {err:?}"
        );
    }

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
    async fn create_and_update_persist_supplied_timestamps_exactly(pool: DbPool) {
        let repo = PgIdentityRepo::new(pool);
        let created_at = sentinel(1_700_000_000, 123_456_000);
        let updated_at = sentinel(1_700_000_100, 654_321_000);
        let mut identity = Identity::new_user(
            Username::new("sentinel-user").expect("valid username"),
            PasswordHash("hash".into()),
            created_at,
        );
        identity.updated_at = updated_at;
        repo.create(&identity).await.unwrap();

        let found = repo
            .find_by_id(identity.id)
            .await
            .unwrap()
            .expect("identity exists");
        assert_eq!(found.created_at, created_at);
        assert_eq!(found.updated_at, updated_at);

        let later = sentinel(1_700_000_200, 999_888_000);
        let changed = found.change_password(PasswordHash("hash2".into()), later);
        repo.update(&changed).await.unwrap();

        let found = repo.find_by_id(identity.id).await.unwrap().unwrap();
        assert_eq!(found.created_at, created_at, "created_at must be preserved");
        assert_eq!(
            found.updated_at, later,
            "updated_at must be the supplied value"
        );
    }

    #[cfg_attr(
        feature = "engine-postgres",
        sqlx::test(migrations = "migrations/postgres")
    )]
    #[cfg_attr(
        all(feature = "engine-sqlite", not(feature = "engine-postgres")),
        sqlx::test(migrations = "migrations/sqlite")
    )]
    async fn both_username_and_admin_duplicate_prefer_username_taken(pool: DbPool) {
        let repo = PgIdentityRepo::new(pool);
        repo.create(&identity("boss-admin", true)).await.unwrap();

        // New id, but both the username and the single-admin slot collide:
        // the deterministic precedence is UsernameTaken.
        let err = repo
            .create(&identity("boss-admin", true))
            .await
            .expect_err("duplicate admin username must be rejected");
        assert!(
            matches!(err, AuthError::UsernameTaken),
            "expected UsernameTaken, got {err:?}"
        );
    }

    #[cfg_attr(
        feature = "engine-postgres",
        sqlx::test(migrations = "migrations/postgres")
    )]
    #[cfg_attr(
        all(feature = "engine-sqlite", not(feature = "engine-postgres")),
        sqlx::test(migrations = "migrations/sqlite")
    )]
    async fn primary_key_collision_maps_to_database_even_with_admin_present(pool: DbPool) {
        let repo = PgIdentityRepo::new(pool);
        let first = identity("boss-admin", true);
        repo.create(&first).await.unwrap();

        // Same primary key, different username, admin role: this is a PK
        // collision and must not be mis-reported via username/admin state.
        let mut colliding = first.clone();
        colliding.username = Username::new("other-admin").expect("valid username");
        let err = repo
            .create(&colliding)
            .await
            .expect_err("primary-key collision must be rejected");
        assert!(
            matches!(err, AuthError::Database(_)),
            "expected Database error for PK collision, got {err:?}"
        );
    }
}
