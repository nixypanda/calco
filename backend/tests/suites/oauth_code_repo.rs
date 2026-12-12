use calco_backend::auth::domain::{
    ApiKeyId, ApiKeyScope, AuthorizationCodeConsumption, Identity, IdentityId, IdentityRepo,
    OAuthAuthorizationCode, OAuthCodeHash, OAuthCodeRepo, PasswordHash, Username,
    generate_authorization_code,
};
use calco_backend::auth::infra::pg::{PgIdentityRepo, PgOAuthCodeRepo};
use chrono::{DateTime, Duration, Utc};
use sqlx::PgPool;
use uuid::Uuid;

// Microsecond-aligned so the Postgres timestamptz round trip is exact.
fn fixture_now() -> DateTime<Utc> {
    DateTime::from_timestamp(1_780_000_000, 0).unwrap()
}

async fn create_identity(pool: &PgPool, username: &str) -> Identity {
    let identity = Identity::new_user(
        Username::new(username).unwrap(),
        PasswordHash("hash".into()),
        fixture_now(),
    );
    PgIdentityRepo::new(pool.clone())
        .create(&identity)
        .await
        .unwrap();
    identity
}

fn oauth_code(
    identity_id: IdentityId,
    created_at: DateTime<Utc>,
    expires_at: DateTime<Utc>,
) -> (String, OAuthAuthorizationCode) {
    let raw_code = generate_authorization_code();
    let code = OAuthAuthorizationCode {
        code_hash: OAuthCodeHash::of(&raw_code),
        identity_id,
        client_id: "https://opencode.ai/client.json".to_string(),
        client_name: "OpenCode".to_string(),
        redirect_uri: "http://127.0.0.1:1234/callback".to_string(),
        code_challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM".to_string(),
        scope: ApiKeyScope::ReadWrite,
        resource: Some("https://calco.example.com/api/mcp".to_string()),
        created_at,
        expires_at,
        consumed_at: None,
        replayed_at: None,
        api_key_id: None,
    };
    (raw_code, code)
}

fn fresh_code(identity_id: IdentityId) -> (String, OAuthAuthorizationCode) {
    let now = fixture_now();
    oauth_code(identity_id, now, now + Duration::seconds(120))
}

#[sqlx::test]
async fn create_plus_consume_happy_path(pool: PgPool) {
    let identity = create_identity(&pool, "oauth-consume-user").await;
    let repo = PgOAuthCodeRepo::new(pool.clone());
    let (_raw, code) = fresh_code(identity.id);
    repo.create(&code).await.unwrap();

    let consumed_at = fixture_now() + Duration::seconds(10);
    let result = repo.consume(&code.code_hash, consumed_at).await.unwrap();

    let AuthorizationCodeConsumption::Consumed(consumed) = result else {
        panic!("expected Consumed, got {result:?}");
    };
    assert_eq!(consumed.code_hash, code.code_hash);
    assert_eq!(consumed.identity_id, code.identity_id);
    assert_eq!(consumed.client_id, code.client_id);
    assert_eq!(consumed.client_name, code.client_name);
    assert_eq!(consumed.redirect_uri, code.redirect_uri);
    assert_eq!(consumed.code_challenge, code.code_challenge);
    assert_eq!(consumed.scope, code.scope);
    assert_eq!(consumed.resource, code.resource);
    assert_eq!(consumed.created_at, code.created_at);
    assert_eq!(consumed.expires_at, code.expires_at);
    assert_eq!(consumed.consumed_at, Some(consumed_at));
    assert_eq!(consumed.replayed_at, None);
    assert_eq!(consumed.api_key_id, None);
}

#[sqlx::test]
async fn second_consume_is_already_consumed_with_attached_api_key(pool: PgPool) {
    let identity = create_identity(&pool, "oauth-replay-user").await;
    let repo = PgOAuthCodeRepo::new(pool.clone());
    let (_raw, code) = fresh_code(identity.id);
    repo.create(&code).await.unwrap();

    let consumed_at = fixture_now() + Duration::seconds(5);
    let first = repo.consume(&code.code_hash, consumed_at).await.unwrap();
    assert!(matches!(first, AuthorizationCodeConsumption::Consumed(_)));

    let key_id = ApiKeyId::new();
    let already_replayed = repo.attach_api_key(&code.code_hash, key_id).await.unwrap();
    assert!(!already_replayed, "no replay flagged the code yet");

    let second = repo
        .consume(&code.code_hash, consumed_at + Duration::seconds(1))
        .await
        .unwrap();
    let AuthorizationCodeConsumption::AlreadyConsumed(replayed) = second else {
        panic!("expected AlreadyConsumed, got {second:?}");
    };
    assert_eq!(replayed.api_key_id, Some(key_id));
    assert_eq!(replayed.consumed_at, Some(consumed_at));
    assert_eq!(replayed.replayed_at, None);
}

#[sqlx::test]
async fn unknown_hash_is_not_found_or_expired(pool: PgPool) {
    let repo = PgOAuthCodeRepo::new(pool.clone());
    let unknown = OAuthCodeHash::of("no-such-code");
    let result = repo.consume(&unknown, fixture_now()).await.unwrap();
    assert_eq!(result, AuthorizationCodeConsumption::NotFoundOrExpired);
}

#[sqlx::test]
async fn expired_code_is_not_found_or_expired_and_not_marked_consumed(pool: PgPool) {
    let identity = create_identity(&pool, "oauth-expired-user").await;
    let repo = PgOAuthCodeRepo::new(pool.clone());
    let now = fixture_now();
    let (_raw, code) = oauth_code(
        identity.id,
        now - Duration::seconds(600),
        now - Duration::seconds(300),
    );
    repo.create(&code).await.unwrap();

    let result = repo.consume(&code.code_hash, now).await.unwrap();
    assert_eq!(result, AuthorizationCodeConsumption::NotFoundOrExpired);

    let stored_consumed_at: Option<DateTime<Utc>> = sqlx::query_scalar(
        "SELECT consumed_at FROM oauth_authorization_codes WHERE code_hash = $1",
    )
    .bind(code.code_hash.0.as_str())
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(stored_consumed_at, None);
}

#[sqlx::test]
async fn consumed_code_stays_already_consumed_after_expiry(pool: PgPool) {
    let identity = create_identity(&pool, "oauth-consumed-expired-user").await;
    let repo = PgOAuthCodeRepo::new(pool.clone());
    let (_raw, code) = fresh_code(identity.id);
    repo.create(&code).await.unwrap();

    let consumed_at = fixture_now() + Duration::seconds(5);
    let first = repo.consume(&code.code_hash, consumed_at).await.unwrap();
    assert!(matches!(first, AuthorizationCodeConsumption::Consumed(_)));

    let later = repo
        .consume(&code.code_hash, fixture_now() + Duration::hours(1))
        .await
        .unwrap();
    assert!(matches!(
        later,
        AuthorizationCodeConsumption::AlreadyConsumed(_)
    ));
}

#[sqlx::test]
async fn concurrent_consume_yields_exactly_one_consumed(pool: PgPool) {
    let identity = create_identity(&pool, "oauth-concurrent-user").await;
    let repo = PgOAuthCodeRepo::new(pool.clone());
    let (_raw, code) = fresh_code(identity.id);
    repo.create(&code).await.unwrap();

    let consumed_at = fixture_now() + Duration::seconds(5);
    let mut handles = Vec::new();
    for _ in 0..8 {
        let repo = repo.clone();
        let hash = code.code_hash.clone();
        handles.push(tokio::spawn(async move {
            repo.consume(&hash, consumed_at).await.unwrap()
        }));
    }

    let mut consumed_count = 0;
    let mut already_consumed_count = 0;
    for handle in handles {
        match handle.await.unwrap() {
            AuthorizationCodeConsumption::Consumed(row) => {
                consumed_count += 1;
                assert_eq!(row.consumed_at, Some(consumed_at));
            }
            AuthorizationCodeConsumption::AlreadyConsumed(row) => {
                already_consumed_count += 1;
                assert_eq!(row.consumed_at, Some(consumed_at));
            }
            AuthorizationCodeConsumption::NotFoundOrExpired => {
                panic!("concurrent consume returned NotFoundOrExpired");
            }
        }
    }
    assert_eq!(consumed_count, 1);
    assert_eq!(already_consumed_count, 7);
}

#[sqlx::test]
async fn attach_api_key_persists(pool: PgPool) {
    let identity = create_identity(&pool, "oauth-attach-user").await;
    let repo = PgOAuthCodeRepo::new(pool.clone());
    let (_raw, code) = fresh_code(identity.id);
    repo.create(&code).await.unwrap();

    let key_id = ApiKeyId::new();
    let already_replayed = repo.attach_api_key(&code.code_hash, key_id).await.unwrap();
    assert!(!already_replayed, "no replay flagged the code yet");

    let stored: Option<Uuid> =
        sqlx::query_scalar("SELECT api_key_id FROM oauth_authorization_codes WHERE code_hash = $1")
            .bind(code.code_hash.0.as_str())
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(stored, Some(key_id.0));

    let result = repo
        .consume(&code.code_hash, fixture_now() + Duration::seconds(1))
        .await
        .unwrap();
    let AuthorizationCodeConsumption::Consumed(consumed) = result else {
        panic!("expected Consumed, got {result:?}");
    };
    assert_eq!(consumed.api_key_id, Some(key_id));
}

#[sqlx::test]
async fn delete_expired_before_deletes_only_old_rows(pool: PgPool) {
    let identity = create_identity(&pool, "oauth-cleanup-user").await;
    let repo = PgOAuthCodeRepo::new(pool.clone());
    let now = fixture_now();
    let cutoff = now - Duration::days(1);

    let (_r1, old_one) = oauth_code(
        identity.id,
        now - Duration::days(3),
        now - Duration::days(2),
    );
    let (_r2, old_two) = oauth_code(
        identity.id,
        now - Duration::days(2),
        cutoff - Duration::seconds(1),
    );
    let (_r3, boundary) = oauth_code(identity.id, now - Duration::days(2), cutoff);
    let (_r4, fresh) = fresh_code(identity.id);

    for code in [&old_one, &old_two, &boundary, &fresh] {
        repo.create(code).await.unwrap();
    }

    let deleted = repo.delete_expired_before(cutoff).await.unwrap();
    assert_eq!(deleted, 2);

    let remaining: Vec<String> =
        sqlx::query_scalar("SELECT code_hash FROM oauth_authorization_codes ORDER BY code_hash")
            .fetch_all(&pool)
            .await
            .unwrap();
    let mut expected = vec![boundary.code_hash.0.clone(), fresh.code_hash.0.clone()];
    expected.sort();
    assert_eq!(remaining, expected);
}

#[sqlx::test]
async fn raw_authorization_code_is_never_stored(pool: PgPool) {
    let identity = create_identity(&pool, "oauth-raw-user").await;
    let repo = PgOAuthCodeRepo::new(pool.clone());
    let (raw_code, code) = fresh_code(identity.id);
    repo.create(&code).await.unwrap();

    let columns: Vec<String> = sqlx::query_scalar(
        r#"
        SELECT column_name
        FROM information_schema.columns
        WHERE table_name = 'oauth_authorization_codes'
        ORDER BY ordinal_position
        "#,
    )
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(
        columns,
        vec![
            "code_hash",
            "identity_id",
            "client_id",
            "client_name",
            "redirect_uri",
            "code_challenge",
            "scope",
            "resource",
            "created_at",
            "expires_at",
            "consumed_at",
            "replayed_at",
            "api_key_id",
        ]
    );
    // The raw code must appear in NO column VALUE of the stored row. Serialize
    // the whole row to JSON text (every value) and assert absence there; the
    // stored hash is asserted present first so the row selected is proven
    // non-vacuously the right one.
    let row_json: String = sqlx::query_scalar(
        "SELECT to_jsonb(t)::text FROM oauth_authorization_codes t WHERE code_hash = $1",
    )
    .bind(code.code_hash.0.as_str())
    .fetch_one(&pool)
    .await
    .unwrap();
    assert!(
        row_json.contains(&code.code_hash.0),
        "row JSON must contain the stored code_hash: {row_json}"
    );
    assert!(
        !row_json.contains(&raw_code),
        "raw authorization code must appear in no column value of the stored row: {row_json}"
    );

    let stored_hash: String = sqlx::query_scalar(
        "SELECT code_hash FROM oauth_authorization_codes WHERE identity_id = $1",
    )
    .bind(identity.id.0)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(stored_hash, OAuthCodeHash::of(&raw_code).0);
    assert_ne!(stored_hash, raw_code);

    let (client_id, client_name, redirect_uri, code_challenge, scope, resource): (
        String,
        String,
        String,
        String,
        String,
        Option<String>,
    ) = sqlx::query_as(
        r#"
        SELECT client_id, client_name, redirect_uri, code_challenge, scope, resource
        FROM oauth_authorization_codes
        WHERE code_hash = $1
        "#,
    )
    .bind(code.code_hash.0.as_str())
    .fetch_one(&pool)
    .await
    .unwrap();
    // Exact-value pins first: this also proves `resource` is present
    // (non-NULL) in this row, so the raw-code absence check below is
    // non-vacuous for every column including `resource`.
    assert_eq!(client_id, code.client_id);
    assert_eq!(client_name, code.client_name);
    assert_eq!(redirect_uri, code.redirect_uri);
    assert_eq!(code_challenge, code.code_challenge);
    assert_eq!(scope, code.scope.as_str());
    assert_eq!(
        resource.as_deref(),
        code.resource.as_deref(),
        "resource must be stored non-NULL so its raw-code check is real"
    );
    for stored_value in [
        client_id.as_str(),
        client_name.as_str(),
        redirect_uri.as_str(),
        code_challenge.as_str(),
        scope.as_str(),
        resource
            .as_deref()
            .expect("resource present (asserted above)"),
    ] {
        assert!(
            !stored_value.contains(&raw_code),
            "raw code leaked into stored value {stored_value:?}"
        );
    }
}

async fn stored_replayed_at(pool: &PgPool, hash: &OAuthCodeHash) -> Option<DateTime<Utc>> {
    sqlx::query_scalar("SELECT replayed_at FROM oauth_authorization_codes WHERE code_hash = $1")
        .bind(hash.0.as_str())
        .fetch_one(pool)
        .await
        .unwrap()
}

#[sqlx::test]
async fn mark_replayed_before_attach_then_attach_reports_replayed(pool: PgPool) {
    let identity = create_identity(&pool, "oauth-mark-before-attach-user").await;
    let repo = PgOAuthCodeRepo::new(pool.clone());
    let (_raw, code) = fresh_code(identity.id);
    repo.create(&code).await.unwrap();

    let consumed_at = fixture_now() + Duration::seconds(5);
    let first = repo.consume(&code.code_hash, consumed_at).await.unwrap();
    assert!(matches!(first, AuthorizationCodeConsumption::Consumed(_)));

    // Replay lands before the winner attaches: no key id to return yet.
    let replayed_at = consumed_at + Duration::seconds(1);
    let marked = repo
        .mark_replayed(&code.code_hash, replayed_at)
        .await
        .unwrap();
    assert_eq!(marked, None);
    assert_eq!(
        stored_replayed_at(&pool, &code.code_hash).await,
        Some(replayed_at)
    );

    // The winner's attach now reports the code was already flagged.
    let key_id = ApiKeyId::new();
    let already_replayed = repo.attach_api_key(&code.code_hash, key_id).await.unwrap();
    assert!(already_replayed);

    // A second mark returns the attached key and keeps the first timestamp.
    let marked_again = repo
        .mark_replayed(&code.code_hash, replayed_at + Duration::seconds(30))
        .await
        .unwrap();
    assert_eq!(marked_again, Some(key_id));
    assert_eq!(
        stored_replayed_at(&pool, &code.code_hash).await,
        Some(replayed_at)
    );

    // The already-consumed view carries the replay flag too.
    let second = repo
        .consume(&code.code_hash, consumed_at + Duration::seconds(2))
        .await
        .unwrap();
    let AuthorizationCodeConsumption::AlreadyConsumed(row) = second else {
        panic!("expected AlreadyConsumed, got {second:?}");
    };
    assert_eq!(row.replayed_at, Some(replayed_at));
    assert_eq!(row.api_key_id, Some(key_id));
}

#[sqlx::test]
async fn attach_then_mark_replayed_returns_the_key_id(pool: PgPool) {
    let identity = create_identity(&pool, "oauth-mark-after-attach-user").await;
    let repo = PgOAuthCodeRepo::new(pool.clone());
    let (_raw, code) = fresh_code(identity.id);
    repo.create(&code).await.unwrap();

    let consumed_at = fixture_now() + Duration::seconds(5);
    let first = repo.consume(&code.code_hash, consumed_at).await.unwrap();
    assert!(matches!(first, AuthorizationCodeConsumption::Consumed(_)));

    let key_id = ApiKeyId::new();
    let already_replayed = repo.attach_api_key(&code.code_hash, key_id).await.unwrap();
    assert!(!already_replayed, "attach landed before any replay");

    // Replay after attach: the attached key id is returned for revocation.
    let replayed_at = consumed_at + Duration::seconds(1);
    let marked = repo
        .mark_replayed(&code.code_hash, replayed_at)
        .await
        .unwrap();
    assert_eq!(marked, Some(key_id));
    assert_eq!(
        stored_replayed_at(&pool, &code.code_hash).await,
        Some(replayed_at)
    );

    // Marking again is idempotent: same key id, first timestamp kept.
    let marked_again = repo
        .mark_replayed(&code.code_hash, replayed_at + Duration::seconds(30))
        .await
        .unwrap();
    assert_eq!(marked_again, Some(key_id));
    assert_eq!(
        stored_replayed_at(&pool, &code.code_hash).await,
        Some(replayed_at)
    );
}

#[sqlx::test]
async fn mark_replayed_and_attach_of_unknown_hash_are_none_and_false(pool: PgPool) {
    let repo = PgOAuthCodeRepo::new(pool.clone());
    let unknown = OAuthCodeHash::of("no-such-code-at-all");

    let marked = repo.mark_replayed(&unknown, fixture_now()).await.unwrap();
    assert_eq!(marked, None);

    let already_replayed = repo
        .attach_api_key(&unknown, ApiKeyId::new())
        .await
        .unwrap();
    assert!(!already_replayed);

    let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM oauth_authorization_codes")
        .fetch_one(&pool)
        .await
        .unwrap();
    assert_eq!(count, 0, "unknown hash must not create a row");
}
