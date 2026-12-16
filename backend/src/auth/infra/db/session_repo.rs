use crate::db::{DbPool, DbTimestamp, QB};
use async_trait::async_trait;
use sea_query::{
    Condition, Expr, ExprTrait, Iden, InsertStatement, Query, SelectStatement, UpdateStatement,
};
use sea_query_sqlx::SqlxBinder;
use uuid::Uuid;

use crate::auth::domain::*;

#[derive(Iden)]
enum Sessions {
    Table,
    Id,
    IdentityId,
    IdentitySecurityStamp,
    SessionTokenHash,
    CreatedAt,
    LastSeenAt,
    ExpiresAt,
    RevokedAt,
}

#[derive(Clone)]
pub struct PgSessionRepo {
    pool: DbPool,
}
impl PgSessionRepo {
    pub fn new(pool: DbPool) -> Self {
        Self { pool }
    }
}

fn session_columns() -> [Sessions; 8] {
    [
        Sessions::Id,
        Sessions::IdentityId,
        Sessions::IdentitySecurityStamp,
        Sessions::SessionTokenHash,
        Sessions::CreatedAt,
        Sessions::LastSeenAt,
        Sessions::ExpiresAt,
        Sessions::RevokedAt,
    ]
}

fn session_create_statement(session: &Session) -> InsertStatement {
    Query::insert()
        .into_table(Sessions::Table)
        .columns(session_columns())
        .values_panic([
            session.id.into(),
            session.identity_id.0.into(),
            session.identity_security_stamp.0.into(),
            session.session_token_hash.0.as_str().into(),
            DbTimestamp::from_datetime(session.created_at).into(),
            DbTimestamp::from_datetime(session.last_seen_at).into(),
            DbTimestamp::from_datetime(session.expires_at).into(),
            DbTimestamp::from_option(session.revoked_at).into(),
        ])
        .to_owned()
}

fn session_find_by_token_hash_statement(token_hash: &str) -> SelectStatement {
    Query::select()
        .columns(session_columns())
        .from(Sessions::Table)
        .and_where(Expr::col(Sessions::SessionTokenHash).eq(token_hash))
        .to_owned()
}

fn session_update_statement(session: &Session) -> UpdateStatement {
    Query::update()
        .table(Sessions::Table)
        .values([
            (Sessions::IdentityId, session.identity_id.0.into()),
            (
                Sessions::IdentitySecurityStamp,
                session.identity_security_stamp.0.into(),
            ),
            (
                Sessions::SessionTokenHash,
                session.session_token_hash.0.as_str().into(),
            ),
            (
                Sessions::CreatedAt,
                DbTimestamp::from_datetime(session.created_at).into(),
            ),
            (
                Sessions::LastSeenAt,
                DbTimestamp::from_datetime(session.last_seen_at).into(),
            ),
            (
                Sessions::ExpiresAt,
                DbTimestamp::from_datetime(session.expires_at).into(),
            ),
            (
                Sessions::RevokedAt,
                DbTimestamp::from_option(session.revoked_at).into(),
            ),
        ])
        .and_where(Expr::col(Sessions::Id).eq(session.id))
        .and_where(
            Condition::any()
                .add(Expr::col(Sessions::RevokedAt).is_null())
                .add(Expr::val(DbTimestamp::from_option(session.revoked_at)).is_not_null())
                .into(),
        )
        .to_owned()
}

#[async_trait]
impl SessionRepo for PgSessionRepo {
    async fn create(&self, session: &Session) -> Result<(), AuthError> {
        let (sql, values) = session_create_statement(session).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&self.pool)
            .await?;

        Ok(())
    }

    async fn find_by_token_hash(&self, token_hash: &str) -> Result<Option<Session>, AuthError> {
        let (sql, values) = session_find_by_token_hash_statement(token_hash).build_sqlx(QB);
        let row =
            sqlx::query_as_with::<_, SessionRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_optional(&self.pool)
                .await?;

        Ok(row.map(session_row_to_session))
    }

    async fn update(&self, session: &Session) -> Result<(), AuthError> {
        let (sql, values) = session_update_statement(session).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&self.pool)
            .await?;

        Ok(())
    }
}

#[derive(sqlx::FromRow)]
struct SessionRow {
    id: Uuid,
    identity_id: Uuid,
    identity_security_stamp: Uuid,
    session_token_hash: String,
    created_at: DbTimestamp,
    last_seen_at: DbTimestamp,
    expires_at: DbTimestamp,
    revoked_at: Option<DbTimestamp>,
}

fn session_row_to_session(row: SessionRow) -> Session {
    Session {
        id: row.id,
        identity_id: IdentityId(row.identity_id),
        identity_security_stamp: SessionSecurityStamp(row.identity_security_stamp),
        session_token_hash: SessionTokenHash(row.session_token_hash),
        created_at: row.created_at.into(),
        last_seen_at: row.last_seen_at.into(),
        expires_at: row.expires_at.into(),
        revoked_at: DbTimestamp::to_option(row.revoked_at),
    }
}

#[cfg(test)]
mod tests {
    use chrono::{DateTime, Utc};

    use super::*;

    #[cfg_attr(
        feature = "engine-postgres",
        sqlx::test(migrations = "migrations/postgres")
    )]
    #[cfg_attr(
        all(feature = "engine-sqlite", not(feature = "engine-postgres")),
        sqlx::test(migrations = "migrations/sqlite")
    )]
    async fn stale_record_seen_does_not_unrevoke_a_session(pool: DbPool) {
        let identity_id = Uuid::new_v4();
        let session_id = Uuid::new_v4();
        let security_stamp = Uuid::new_v4();
        let token_hash = format!("stale-session-{session_id}");

        let seeded_at = Utc::now();
        sqlx::query(
            r#"
            INSERT INTO identities (
                id, username, password_hash, role, status, session_security_stamp,
                created_at, updated_at
            )
            VALUES ($1, $2, 'test-password-hash', 'user', 'active', $3, $4, $4)
            "#,
        )
        .bind(identity_id)
        .bind(format!("stale-session-{identity_id}"))
        .bind(security_stamp)
        .bind(DbTimestamp::from_datetime(seeded_at))
        .execute(&pool)
        .await
        .unwrap();

        sqlx::query(
            r#"
            INSERT INTO sessions (
                id, identity_id, identity_security_stamp, session_token_hash,
                created_at, last_seen_at, expires_at, revoked_at
            )
            VALUES ($1, $2, $3, $4, $5, $5, $6, NULL)
            "#,
        )
        .bind(session_id)
        .bind(identity_id)
        .bind(security_stamp)
        .bind(&token_hash)
        .bind(DbTimestamp::from_datetime(seeded_at))
        .bind(DbTimestamp::from_datetime(
            seeded_at + chrono::Duration::hours(1),
        ))
        .execute(&pool)
        .await
        .unwrap();

        let aged_last_seen: DbTimestamp = sqlx::query_scalar(
            "UPDATE sessions SET last_seen_at = $2 WHERE id = $1 RETURNING last_seen_at",
        )
        .bind(session_id)
        .bind(DbTimestamp::from_datetime(
            seeded_at - chrono::Duration::hours(2),
        ))
        .fetch_one(&pool)
        .await
        .unwrap();

        let repo = PgSessionRepo::new(pool.clone());
        let stale = repo
            .find_by_token_hash(&token_hash)
            .await
            .unwrap()
            .expect("session should exist");
        assert!(stale.revoked_at.is_none());

        repo.update(&stale.record_seen(Utc::now())).await.unwrap();
        let refreshed_last_seen: DbTimestamp =
            sqlx::query_scalar("SELECT last_seen_at FROM sessions WHERE id = $1")
                .bind(session_id)
                .fetch_one(&pool)
                .await
                .unwrap();
        assert!(
            refreshed_last_seen > aged_last_seen,
            "live session heartbeat must advance last_seen_at"
        );

        let current = repo
            .find_by_token_hash(&token_hash)
            .await
            .unwrap()
            .expect("session should exist");
        repo.update(&current.revoke(Utc::now())).await.unwrap();
        repo.update(&stale.record_seen(Utc::now())).await.unwrap();

        let (last_seen_after, revoked_at): (DbTimestamp, Option<DbTimestamp>) =
            sqlx::query_as("SELECT last_seen_at, revoked_at FROM sessions WHERE id = $1")
                .bind(session_id)
                .fetch_one(&pool)
                .await
                .unwrap();
        assert_eq!(last_seen_after, refreshed_last_seen);
        assert!(revoked_at.is_some());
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
        let identity_id = Uuid::new_v4();
        let security_stamp = Uuid::new_v4();
        let seeded_at = sentinel(1_700_000_000, 42_000);
        sqlx::query(
            r#"
            INSERT INTO identities (
                id, username, password_hash, role, status, session_security_stamp,
                created_at, updated_at
            )
            VALUES ($1, $2, 'test-password-hash', 'user', 'active', $3, $4, $4)
            "#,
        )
        .bind(identity_id)
        .bind(format!("sentinel-session-{identity_id}"))
        .bind(security_stamp)
        .bind(DbTimestamp::from_datetime(seeded_at))
        .execute(&pool)
        .await
        .unwrap();

        let created_at = sentinel(1_700_000_100, 123_123_000);
        let last_seen_at = sentinel(1_700_000_200, 234_234_000);
        let expires_at = sentinel(1_700_086_400, 345_345_000);
        let session = Session {
            id: Uuid::new_v4(),
            identity_id: IdentityId(identity_id),
            identity_security_stamp: SessionSecurityStamp(security_stamp),
            session_token_hash: SessionTokenHash("sentinel-session-hash".into()),
            created_at,
            last_seen_at,
            expires_at,
            revoked_at: None,
        };
        let repo = PgSessionRepo::new(pool.clone());
        repo.create(&session).await.unwrap();

        let found = repo
            .find_by_token_hash("sentinel-session-hash")
            .await
            .unwrap()
            .expect("session exists");
        assert_eq!(found.created_at, created_at);
        assert_eq!(found.last_seen_at, last_seen_at);
        assert_eq!(found.expires_at, expires_at);
        assert_eq!(found.revoked_at, None);

        let seen_at = sentinel(1_700_000_300, 456_456_000);
        repo.update(&found.record_seen(seen_at)).await.unwrap();
        let found = repo
            .find_by_token_hash("sentinel-session-hash")
            .await
            .unwrap()
            .unwrap();
        assert_eq!(found.created_at, created_at, "created_at must be preserved");
        assert_eq!(found.last_seen_at, seen_at);
        assert_eq!(found.expires_at, expires_at);

        let revoked_at = sentinel(1_700_000_400, 567_567_000);
        repo.update(&found.revoke(revoked_at)).await.unwrap();
        let found = repo
            .find_by_token_hash("sentinel-session-hash")
            .await
            .unwrap()
            .unwrap();
        assert_eq!(found.revoked_at, Some(revoked_at));
        assert_eq!(found.created_at, created_at);
        assert_eq!(found.last_seen_at, seen_at);
    }
}
