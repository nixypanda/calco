use async_trait::async_trait;
use chrono::{DateTime, Utc};
use sea_query::{
    DeleteStatement, Expr, ExprTrait, Iden, InsertStatement, PostgresQueryBuilder, Query,
};
use sea_query_sqlx::SqlxBinder;
use sqlx::PgPool;
use uuid::Uuid;

use crate::auth::domain::*;

#[derive(Iden)]
#[iden = "oauth_authorization_codes"]
enum OAuthAuthorizationCodes {
    Table,
    CodeHash,
    IdentityId,
    ClientId,
    ClientName,
    RedirectUri,
    CodeChallenge,
    Scope,
    Resource,
    CreatedAt,
    ExpiresAt,
    ConsumedAt,
    ReplayedAt,
    ApiKeyId,
}

#[derive(Clone)]
pub struct PgOAuthCodeRepo {
    pool: PgPool,
}

impl PgOAuthCodeRepo {
    pub fn new(pool: PgPool) -> Self {
        Self { pool }
    }
}

fn oauth_authorization_code_columns() -> [OAuthAuthorizationCodes; 13] {
    [
        OAuthAuthorizationCodes::CodeHash,
        OAuthAuthorizationCodes::IdentityId,
        OAuthAuthorizationCodes::ClientId,
        OAuthAuthorizationCodes::ClientName,
        OAuthAuthorizationCodes::RedirectUri,
        OAuthAuthorizationCodes::CodeChallenge,
        OAuthAuthorizationCodes::Scope,
        OAuthAuthorizationCodes::Resource,
        OAuthAuthorizationCodes::CreatedAt,
        OAuthAuthorizationCodes::ExpiresAt,
        OAuthAuthorizationCodes::ConsumedAt,
        OAuthAuthorizationCodes::ReplayedAt,
        OAuthAuthorizationCodes::ApiKeyId,
    ]
}

fn oauth_authorization_code_create_statement(code: &OAuthAuthorizationCode) -> InsertStatement {
    Query::insert()
        .into_table(OAuthAuthorizationCodes::Table)
        .columns(oauth_authorization_code_columns())
        .values_panic([
            code.code_hash.0.as_str().into(),
            code.identity_id.0.into(),
            code.client_id.as_str().into(),
            code.client_name.as_str().into(),
            code.redirect_uri.as_str().into(),
            code.code_challenge.as_str().into(),
            code.scope.as_str().into(),
            code.resource.as_deref().into(),
            code.created_at.into(),
            code.expires_at.into(),
            code.consumed_at.into(),
            code.replayed_at.into(),
            code.api_key_id.map(|id| id.0).into(),
        ])
        .to_owned()
}

fn oauth_authorization_code_delete_by_expires_at_statement(
    cutoff: DateTime<Utc>,
) -> DeleteStatement {
    Query::delete()
        .from_table(OAuthAuthorizationCodes::Table)
        .and_where(Expr::col(OAuthAuthorizationCodes::ExpiresAt).lt(cutoff))
        .to_owned()
}

const OAUTH_AUTHORIZATION_CODE_SELECT_COLUMNS: &str = r#"
    code_hash, identity_id, client_id, client_name, redirect_uri,
    code_challenge, scope, resource, created_at, expires_at,
    consumed_at, replayed_at, api_key_id
"#;

#[async_trait]
impl OAuthCodeRepo for PgOAuthCodeRepo {
    async fn create(&self, code: &OAuthAuthorizationCode) -> Result<(), AuthError> {
        let (sql, values) =
            oauth_authorization_code_create_statement(code).build_sqlx(PostgresQueryBuilder);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&self.pool)
            .await?;

        Ok(())
    }

    async fn consume(
        &self,
        hash: &OAuthCodeHash,
        now: DateTime<Utc>,
    ) -> Result<AuthorizationCodeConsumption, AuthError> {
        // Atomic single-statement consume: the row lock taken by UPDATE makes
        // concurrent consumes serialize, and the predicates ensure only an
        // unconsumed, unexpired code transitions to consumed.
        let consume_sql = format!(
            r#"
            UPDATE oauth_authorization_codes
            SET consumed_at = $2
            WHERE code_hash = $1
              AND consumed_at IS NULL
              AND expires_at > $2
            RETURNING {OAUTH_AUTHORIZATION_CODE_SELECT_COLUMNS}
            "#
        );
        let row = sqlx::query_as::<_, OAuthAuthorizationCodeRow>(sqlx::AssertSqlSafe(
            consume_sql.as_str(),
        ))
        .bind(hash.0.as_str())
        .bind(now)
        .fetch_optional(&self.pool)
        .await?;

        if let Some(row) = row {
            return Ok(AuthorizationCodeConsumption::Consumed(
                oauth_authorization_code_row_to_oauth_authorization_code(row)?,
            ));
        }

        // No row was consumed: either the code does not exist, it expired
        // unconsumed, or it was already consumed. A follow-up read only
        // distinguishes the replay case, which callers must be able to see.
        let lookup_sql = format!(
            r#"
            SELECT {OAUTH_AUTHORIZATION_CODE_SELECT_COLUMNS}
            FROM oauth_authorization_codes
            WHERE code_hash = $1
            "#
        );
        let existing = sqlx::query_as::<_, OAuthAuthorizationCodeRow>(sqlx::AssertSqlSafe(
            lookup_sql.as_str(),
        ))
        .bind(hash.0.as_str())
        .fetch_optional(&self.pool)
        .await?;

        match existing {
            Some(row) if row.consumed_at.is_some() => {
                Ok(AuthorizationCodeConsumption::AlreadyConsumed(
                    oauth_authorization_code_row_to_oauth_authorization_code(row)?,
                ))
            }
            _ => Ok(AuthorizationCodeConsumption::NotFoundOrExpired),
        }
    }

    async fn attach_api_key(
        &self,
        hash: &OAuthCodeHash,
        key_id: ApiKeyId,
    ) -> Result<bool, AuthError> {
        // Single statement: the row lock serializes against a concurrent
        // mark_replayed, so the returned flag is exactly whether a replay
        // had already flagged the code when this attach landed. An unknown
        // hash updates no row and reports `false`.
        let replayed: Option<bool> = sqlx::query_scalar(
            r#"
            UPDATE oauth_authorization_codes
            SET api_key_id = $2
            WHERE code_hash = $1
            RETURNING replayed_at IS NOT NULL
            "#,
        )
        .bind(hash.0.as_str())
        .bind(key_id.0)
        .fetch_optional(&self.pool)
        .await?;

        Ok(replayed.unwrap_or(false))
    }

    async fn mark_replayed(
        &self,
        hash: &OAuthCodeHash,
        now: DateTime<Utc>,
    ) -> Result<Option<ApiKeyId>, AuthError> {
        // Single statement: COALESCE keeps the first replay timestamp, and
        // RETURNING reports the key attached so far (None when the winner
        // has not attached yet, or the code is unknown and updates no row).
        let key_id: Option<Option<Uuid>> = sqlx::query_scalar(
            r#"
            UPDATE oauth_authorization_codes
            SET replayed_at = COALESCE(replayed_at, $2)
            WHERE code_hash = $1
            RETURNING api_key_id
            "#,
        )
        .bind(hash.0.as_str())
        .bind(now)
        .fetch_optional(&self.pool)
        .await?;

        Ok(key_id.flatten().map(ApiKeyId))
    }

    async fn delete_expired_before(&self, cutoff: DateTime<Utc>) -> Result<u64, AuthError> {
        let (sql, values) = oauth_authorization_code_delete_by_expires_at_statement(cutoff)
            .build_sqlx(PostgresQueryBuilder);
        let result = sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&self.pool)
            .await?;

        Ok(result.rows_affected())
    }
}

#[derive(sqlx::FromRow)]
struct OAuthAuthorizationCodeRow {
    code_hash: String,
    identity_id: Uuid,
    client_id: String,
    client_name: String,
    redirect_uri: String,
    code_challenge: String,
    scope: String,
    resource: Option<String>,
    created_at: DateTime<Utc>,
    expires_at: DateTime<Utc>,
    consumed_at: Option<DateTime<Utc>>,
    replayed_at: Option<DateTime<Utc>>,
    api_key_id: Option<Uuid>,
}

fn oauth_authorization_code_row_to_oauth_authorization_code(
    row: OAuthAuthorizationCodeRow,
) -> Result<OAuthAuthorizationCode, AuthError> {
    Ok(OAuthAuthorizationCode {
        code_hash: OAuthCodeHash(row.code_hash),
        identity_id: IdentityId(row.identity_id),
        client_id: row.client_id,
        client_name: row.client_name,
        redirect_uri: row.redirect_uri,
        code_challenge: row.code_challenge,
        scope: row.scope.parse()?,
        resource: row.resource,
        created_at: row.created_at,
        expires_at: row.expires_at,
        consumed_at: row.consumed_at,
        replayed_at: row.replayed_at,
        api_key_id: row.api_key_id.map(ApiKeyId),
    })
}
