use crate::db::{DbPool, DbTimestamp, QB};
use async_trait::async_trait;
use sea_query::{
    Condition, Expr, ExprTrait, Iden, InsertStatement, Order, Query, SelectStatement,
    UpdateStatement,
};
use sea_query_sqlx::SqlxBinder;
use uuid::Uuid;

use crate::auth::domain::*;

#[derive(Iden)]
enum ApiKeys {
    Table,
    Id,
    IdentityId,
    IdentitySecurityStamp,
    Name,
    TokenHash,
    TokenHint,
    Scope,
    CreatedAt,
    LastUsedAt,
    ExpiresAt,
    RevokedAt,
}

#[derive(Clone)]
pub struct PgApiKeyRepo {
    pool: DbPool,
}

impl PgApiKeyRepo {
    pub fn new(pool: DbPool) -> Self {
        Self { pool }
    }
}

fn api_key_columns() -> [ApiKeys; 11] {
    [
        ApiKeys::Id,
        ApiKeys::IdentityId,
        ApiKeys::IdentitySecurityStamp,
        ApiKeys::Name,
        ApiKeys::TokenHash,
        ApiKeys::TokenHint,
        ApiKeys::Scope,
        ApiKeys::CreatedAt,
        ApiKeys::LastUsedAt,
        ApiKeys::ExpiresAt,
        ApiKeys::RevokedAt,
    ]
}

fn api_key_create_statement(key: &ApiKey) -> InsertStatement {
    Query::insert()
        .into_table(ApiKeys::Table)
        .columns(api_key_columns())
        .values_panic([
            key.id.0.into(),
            key.identity_id.0.into(),
            key.identity_security_stamp.0.into(),
            key.name.as_str().into(),
            key.token_hash.0.as_str().into(),
            key.token_hint.as_str().into(),
            key.scope.as_str().into(),
            DbTimestamp::from_datetime(key.created_at).into(),
            DbTimestamp::from_option(key.last_used_at).into(),
            DbTimestamp::from_option(key.expires_at).into(),
            DbTimestamp::from_option(key.revoked_at).into(),
        ])
        .to_owned()
}

fn api_key_find_by_token_hash_statement(token_hash: &str) -> SelectStatement {
    Query::select()
        .columns(api_key_columns())
        .from(ApiKeys::Table)
        .and_where(Expr::col(ApiKeys::TokenHash).eq(token_hash))
        .to_owned()
}

fn api_key_find_by_id_statement(id: ApiKeyId) -> SelectStatement {
    Query::select()
        .columns(api_key_columns())
        .from(ApiKeys::Table)
        .and_where(Expr::col(ApiKeys::Id).eq(id.0))
        .to_owned()
}

fn api_key_find_by_id_and_identity_id_statement(
    id: ApiKeyId,
    identity_id: IdentityId,
) -> SelectStatement {
    Query::select()
        .columns(api_key_columns())
        .from(ApiKeys::Table)
        .and_where(Expr::col(ApiKeys::Id).eq(id.0))
        .and_where(Expr::col(ApiKeys::IdentityId).eq(identity_id.0))
        .to_owned()
}

fn api_key_list_by_identity_id_statement(identity_id: IdentityId) -> SelectStatement {
    Query::select()
        .columns(api_key_columns())
        .from(ApiKeys::Table)
        .and_where(Expr::col(ApiKeys::IdentityId).eq(identity_id.0))
        .order_by(ApiKeys::CreatedAt, Order::Desc)
        .order_by(ApiKeys::Id, Order::Desc)
        .to_owned()
}

fn api_key_update_statement(key: &ApiKey) -> UpdateStatement {
    Query::update()
        .table(ApiKeys::Table)
        .values([
            (ApiKeys::IdentityId, key.identity_id.0.into()),
            (
                ApiKeys::IdentitySecurityStamp,
                key.identity_security_stamp.0.into(),
            ),
            (ApiKeys::Name, key.name.as_str().into()),
            (ApiKeys::TokenHash, key.token_hash.0.as_str().into()),
            (ApiKeys::TokenHint, key.token_hint.as_str().into()),
            (ApiKeys::Scope, key.scope.as_str().into()),
            (
                ApiKeys::CreatedAt,
                DbTimestamp::from_datetime(key.created_at).into(),
            ),
            (
                ApiKeys::LastUsedAt,
                DbTimestamp::from_option(key.last_used_at).into(),
            ),
            (
                ApiKeys::ExpiresAt,
                DbTimestamp::from_option(key.expires_at).into(),
            ),
            (
                ApiKeys::RevokedAt,
                DbTimestamp::from_option(key.revoked_at).into(),
            ),
        ])
        .and_where(Expr::col(ApiKeys::Id).eq(key.id.0))
        .and_where(Expr::col(ApiKeys::IdentityId).eq(key.identity_id.0))
        .and_where(
            Condition::any()
                .add(Expr::col(ApiKeys::RevokedAt).is_null())
                .add(Expr::val(DbTimestamp::from_option(key.revoked_at)).is_not_null())
                .into(),
        )
        .to_owned()
}

#[async_trait]
impl ApiKeyRepo for PgApiKeyRepo {
    async fn create(&self, key: &ApiKey) -> Result<(), AuthError> {
        let (sql, values) = api_key_create_statement(key).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&self.pool)
            .await?;

        Ok(())
    }

    async fn find_by_token_hash(&self, token_hash: &str) -> Result<Option<ApiKey>, AuthError> {
        let (sql, values) = api_key_find_by_token_hash_statement(token_hash).build_sqlx(QB);
        let row = sqlx::query_as_with::<_, ApiKeyRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .fetch_optional(&self.pool)
            .await?;

        row.map(api_key_row_to_api_key).transpose()
    }

    async fn find_by_id(&self, id: ApiKeyId) -> Result<Option<ApiKey>, AuthError> {
        let (sql, values) = api_key_find_by_id_statement(id).build_sqlx(QB);
        let row = sqlx::query_as_with::<_, ApiKeyRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .fetch_optional(&self.pool)
            .await?;

        row.map(api_key_row_to_api_key).transpose()
    }

    async fn find_by_id_and_identity_id(
        &self,
        id: ApiKeyId,
        identity_id: IdentityId,
    ) -> Result<Option<ApiKey>, AuthError> {
        let (sql, values) =
            api_key_find_by_id_and_identity_id_statement(id, identity_id).build_sqlx(QB);
        let row = sqlx::query_as_with::<_, ApiKeyRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .fetch_optional(&self.pool)
            .await?;

        row.map(api_key_row_to_api_key).transpose()
    }

    async fn list_by_identity_id(&self, id: IdentityId) -> Result<Vec<ApiKey>, AuthError> {
        let (sql, values) = api_key_list_by_identity_id_statement(id).build_sqlx(QB);
        let rows =
            sqlx::query_as_with::<_, ApiKeyRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_all(&self.pool)
                .await?;

        rows.into_iter().map(api_key_row_to_api_key).collect()
    }

    async fn update(&self, key: &ApiKey) -> Result<(), AuthError> {
        let (sql, values) = api_key_update_statement(key).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&self.pool)
            .await?;

        Ok(())
    }
}

#[derive(sqlx::FromRow)]
struct ApiKeyRow {
    id: Uuid,
    identity_id: Uuid,
    identity_security_stamp: Uuid,
    name: String,
    token_hash: String,
    token_hint: String,
    scope: String,
    created_at: DbTimestamp,
    last_used_at: Option<DbTimestamp>,
    expires_at: Option<DbTimestamp>,
    revoked_at: Option<DbTimestamp>,
}

fn api_key_row_to_api_key(row: ApiKeyRow) -> Result<ApiKey, AuthError> {
    Ok(ApiKey {
        id: ApiKeyId(row.id),
        identity_id: IdentityId(row.identity_id),
        identity_security_stamp: SessionSecurityStamp(row.identity_security_stamp),
        name: ApiKeyName::new(&row.name)?,
        token_hash: ApiKeyTokenHash(row.token_hash),
        token_hint: row.token_hint,
        scope: row.scope.parse()?,
        created_at: row.created_at.into(),
        last_used_at: DbTimestamp::to_option(row.last_used_at),
        expires_at: DbTimestamp::to_option(row.expires_at),
        revoked_at: DbTimestamp::to_option(row.revoked_at),
    })
}

#[cfg(test)]
mod tests {
    use chrono::{DateTime, Utc};

    use super::*;
    use crate::auth::infra::db::{PgIdentityRepo, PgUserProfileRepo};

    #[cfg_attr(
        feature = "engine-postgres",
        sqlx::test(migrations = "migrations/postgres")
    )]
    #[cfg_attr(
        all(feature = "engine-sqlite", not(feature = "engine-postgres")),
        sqlx::test(migrations = "migrations/sqlite")
    )]
    async fn stale_record_used_does_not_unrevoke_an_api_key(pool: DbPool) {
        // Microsecond-aligned so the timestamptz round trip is exact.
        let now = DateTime::from_timestamp(1_780_000_000, 0).unwrap();
        let identity = Identity::new_user(
            Username::new("api-key-race").unwrap(),
            PasswordHash("hash".into()),
            now,
        );
        PgIdentityRepo::new(pool.clone())
            .create(&identity)
            .await
            .unwrap();
        PgUserProfileRepo::new(pool.clone())
            .create(&UserProfile::new(identity.id, "API Key Race", now))
            .await
            .unwrap();

        let (_, key) = create_api_key(
            &identity,
            ApiKeyName::new("Race").unwrap(),
            ApiKeyScope::Read,
            None,
            now,
        )
        .unwrap();
        let repo = PgApiKeyRepo::new(pool);
        repo.create(&key).await.unwrap();

        let stale = repo.find_by_id(key.id).await.unwrap().expect("api key");
        assert!(stale.revoked_at.is_none());

        let mut wrong_owner = stale.clone();
        wrong_owner.identity_id = IdentityId::new();
        repo.update(&wrong_owner.record_used(now)).await.unwrap();
        let untouched = repo.find_by_id(key.id).await.unwrap().unwrap();
        assert!(untouched.revoked_at.is_none());
        assert!(untouched.last_used_at.is_none());

        let used = stale.record_used(now);
        repo.update(&used).await.unwrap();
        let refreshed = repo.find_by_id(key.id).await.unwrap().unwrap();
        assert_eq!(
            refreshed.last_used_at,
            Some(now),
            "live key authentication must persist last_used_at"
        );

        let revoked_at = Utc::now();
        repo.update(&refreshed.revoke(revoked_at)).await.unwrap();
        let revoked = repo.find_by_id(key.id).await.unwrap().unwrap();
        let revoked_at = revoked.revoked_at.expect("key should be revoked");
        assert_eq!(revoked.last_used_at, Some(now));

        repo.update(&stale.record_used(now + chrono::Duration::seconds(1)))
            .await
            .unwrap();

        let stored = repo.find_by_id(key.id).await.unwrap().unwrap();
        assert_eq!(stored.revoked_at, Some(revoked_at));
        assert_eq!(stored.last_used_at, Some(now));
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
        let identity = Identity::new_user(
            Username::new("api-key-sentinel").unwrap(),
            PasswordHash("hash".into()),
            sentinel(1_700_000_000, 111_000_000),
        );
        PgIdentityRepo::new(pool.clone())
            .create(&identity)
            .await
            .unwrap();
        PgUserProfileRepo::new(pool.clone())
            .create(&UserProfile::new(
                identity.id,
                "API Key Sentinel",
                sentinel(1_700_000_000, 222_000_000),
            ))
            .await
            .unwrap();

        let created_at = sentinel(1_700_000_100, 123_456_000);
        let last_used_at = sentinel(1_700_000_200, 234_567_000);
        let expires_at = sentinel(1_800_000_000, 345_678_000);
        let (_, mut key) = create_api_key(
            &identity,
            ApiKeyName::new("Sentinel").unwrap(),
            ApiKeyScope::Read,
            Some(expires_at),
            created_at,
        )
        .unwrap();
        key.last_used_at = Some(last_used_at);

        let repo = PgApiKeyRepo::new(pool);
        repo.create(&key).await.unwrap();
        let found = repo.find_by_id(key.id).await.unwrap().unwrap();
        assert_eq!(found.created_at, created_at);
        assert_eq!(found.last_used_at, Some(last_used_at));
        assert_eq!(found.expires_at, Some(expires_at));
        assert_eq!(found.revoked_at, None);

        let used_at = sentinel(1_700_000_300, 456_789_000);
        repo.update(&found.record_used(used_at)).await.unwrap();
        let found = repo.find_by_id(key.id).await.unwrap().unwrap();
        assert_eq!(found.created_at, created_at);
        assert_eq!(found.last_used_at, Some(used_at));
        assert_eq!(found.expires_at, Some(expires_at));

        let revoked_at = sentinel(1_700_000_400, 567_890_000);
        repo.update(&found.revoke(revoked_at)).await.unwrap();
        let found = repo.find_by_id(key.id).await.unwrap().unwrap();
        assert_eq!(found.revoked_at, Some(revoked_at));
        assert_eq!(found.created_at, created_at);
        assert_eq!(found.last_used_at, Some(used_at));
    }
}
