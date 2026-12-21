//! Constraint/error mapping proofs over the real schema and repositories.

use calco_backend::auth::domain::{
    AuthError, Identity, IdentityId, IdentityRepo, PasswordHash, UserProfile, UserProfileRepo,
    Username,
};
use calco_backend::auth::infra::db::{SqliteIdentityRepo, SqliteUserProfileRepo};
use calco_backend::catalog::domain::calculation::Quantity;
use calco_backend::catalog::domain::{
    ExternalProductBatch, ExternalProductBuilder, ExternalSource, Nutrient, NutrientCatalog,
    NutrientCode, Product, ProductRepo, UnitCode,
};
use calco_backend::catalog::error::CatalogError;
use calco_backend::catalog::infra::SqliteProductRepo;
use calco_backend::db::{DbPool, DbTimestamp};
use calco_backend::journal::error::JournalError;
use calco_backend::journal::food_log::domain::{
    FoodLogBuilder, FoodLogNutrientSnapshot, FoodLogRepo, IdempotencyKey, MealSlot,
};
use calco_backend::journal::food_log::infra::SqliteFoodLogRepo;
use calco_backend::shared::amount::Amount;
use chrono::{NaiveDate, Utc};
use uuid::Uuid;

async fn seed_identity_and_profile(pool: &DbPool, label: &str) -> (Uuid, Uuid) {
    let identity_id = Uuid::new_v4();
    let user_id = Uuid::new_v4();
    let now = DbTimestamp::now();
    sqlx::query(
        "INSERT INTO identities (id, username, password_hash, role, status, created_at, updated_at, session_security_stamp) \
         VALUES ($1, $2, 'test-password-hash', 'user', 'active', $3, $3, $4)",
    )
    .bind(identity_id)
    .bind(format!("{label}-{identity_id}"))
    .bind(now)
    .bind(Uuid::new_v4())
    .execute(pool)
    .await
    .expect("seed identity");
    sqlx::query(
        "INSERT INTO user_profiles (id, identity_id, display_name, created_at, updated_at) \
         VALUES ($1, $2, $3, $4, $4)",
    )
    .bind(user_id)
    .bind(identity_id)
    .bind(label)
    .bind(now)
    .execute(pool)
    .await
    .expect("seed user profile");
    (identity_id, user_id)
}

fn ad_hoc_nutrient_catalog() -> NutrientCatalog {
    [
        ("ENERGY_KCAL", "kcal"),
        ("PROTEIN_G", "g"),
        ("CARBS_G", "g"),
        ("FAT_G", "g"),
    ]
    .into_iter()
    .map(|(code, unit)| Nutrient {
        code: NutrientCode(code.into()),
        name: code.into(),
        unit: UnitCode(unit.into()),
        category: "test".into(),
    })
    .collect()
}

fn ad_hoc_log(
    user_id: Uuid,
    idempotency_key: Option<&str>,
) -> calco_backend::journal::food_log::domain::FoodLog {
    let date = NaiveDate::from_ymd_opt(2026, 6, 1).expect("valid date");
    let quantity = Quantity::new(Amount::from(100), UnitCode("g".into())).expect("valid quantity");
    let snapshots = vec![
        FoodLogNutrientSnapshot {
            nutrient_code: NutrientCode("ENERGY_KCAL".into()),
            amount: Amount::from(100),
            unit: UnitCode("kcal".into()),
        },
        FoodLogNutrientSnapshot {
            nutrient_code: NutrientCode("PROTEIN_G".into()),
            amount: Amount::from(5),
            unit: UnitCode("g".into()),
        },
        FoodLogNutrientSnapshot {
            nutrient_code: NutrientCode("CARBS_G".into()),
            amount: Amount::from(10),
            unit: UnitCode("g".into()),
        },
        FoodLogNutrientSnapshot {
            nutrient_code: NutrientCode("FAT_G".into()),
            amount: Amount::from(2),
            unit: UnitCode("g".into()),
        },
    ];
    let builder = FoodLogBuilder::new_ad_hoc(
        user_id,
        date,
        "Error mapping ad-hoc".into(),
        None,
        quantity,
        snapshots,
        &ad_hoc_nutrient_catalog(),
    )
    .expect("valid ad-hoc builder")
    .meal_slot(Some(MealSlot::Breakfast))
    .device_timezone(Some("UTC".into()));
    match idempotency_key {
        Some(key) => builder
            .idempotency(
                IdempotencyKey::new(key).expect("valid idempotency key"),
                "a".repeat(64),
            )
            .build(),
        None => builder.build(),
    }
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn constraint_violations_classify_to_domain_errors(pool: DbPool) {
    let now = DbTimestamp::now();

    // UNIQUE violation: duplicate identity username.
    let username = "error-mapping-unique-user";
    let first_identity_id = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO identities (id, username, password_hash, role, status, created_at, updated_at, session_security_stamp) \
         VALUES ($1, $2, 'test-password-hash', 'user', 'active', $3, $3, $4)",
    )
    .bind(first_identity_id)
    .bind(username)
    .bind(now)
    .bind(Uuid::new_v4())
    .execute(&pool)
    .await
    .expect("seed first identity");
    let duplicate_identity_id = Uuid::new_v4();
    let duplicate = sqlx::query(
        "INSERT INTO identities (id, username, password_hash, role, status, created_at, updated_at, session_security_stamp) \
         VALUES ($1, $2, 'test-password-hash', 'user', 'active', $3, $3, $4)",
    )
    .bind(duplicate_identity_id)
    .bind(username)
    .bind(now)
    .bind(Uuid::new_v4())
    .execute(&pool)
    .await;
    let error = duplicate.expect_err("duplicate username must violate UNIQUE");
    let database_error = error
        .as_database_error()
        .unwrap_or_else(|| panic!("expected a database error, got: {error}"));
    assert!(
        database_error.is_unique_violation(),
        "expected unique violation, got: {error}"
    );
    let surviving: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM identities WHERE id = $1")
        .bind(duplicate_identity_id)
        .fetch_one(&pool)
        .await
        .expect("count failed duplicate row");
    assert_eq!(surviving, 0, "failed duplicate insert must not survive");

    // FOREIGN KEY violation: profile pointing at a missing identity.
    let orphan_profile_id = Uuid::new_v4();
    let orphan_profile = sqlx::query(
        "INSERT INTO user_profiles (id, identity_id, display_name, created_at, updated_at) \
         VALUES ($1, $2, 'Orphan', $3, $3)",
    )
    .bind(orphan_profile_id)
    .bind(Uuid::new_v4())
    .bind(now)
    .execute(&pool)
    .await;
    let error = orphan_profile.expect_err("orphan profile must violate FK");
    let database_error = error
        .as_database_error()
        .unwrap_or_else(|| panic!("expected a database error, got: {error}"));
    assert!(
        database_error.is_foreign_key_violation(),
        "expected foreign-key violation, got: {error}"
    );
    let surviving: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM user_profiles WHERE id = $1")
        .bind(orphan_profile_id)
        .fetch_one(&pool)
        .await
        .expect("count failed orphan profile");
    assert_eq!(surviving, 0, "failed orphan insert must not survive");

    // CHECK violation: negative default_quantity on a valid external product.
    let bad_product_id = Uuid::new_v4();
    let bad_product = sqlx::query(
        "INSERT INTO products (id, source, source_id, visibility, name, default_quantity, default_unit, created_at, updated_at) \
         VALUES ($1, 'OFF', 'error-mapping-check', 'global', 'Check Violation', -1, 'g', $2, $2)",
    )
    .bind(bad_product_id)
    .bind(now)
    .execute(&pool)
    .await;
    let error = bad_product.expect_err("negative quantity must violate CHECK");
    let database_error = error
        .as_database_error()
        .unwrap_or_else(|| panic!("expected a database error, got: {error}"));
    assert!(
        database_error.is_check_violation(),
        "expected CHECK violation, got: {error}"
    );
    let surviving: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM products WHERE id = $1")
        .bind(bad_product_id)
        .fetch_one(&pool)
        .await
        .expect("count failed check row");
    assert_eq!(surviving, 0, "failed CHECK insert must not survive");
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn idempotency_fk_and_check_errors_map_to_domain_errors(pool: DbPool) {
    // Journal duplicate idempotency key -> DuplicateIdempotencyKey.
    let (_identity_id, user_id) = seed_identity_and_profile(&pool, "error-mapping-journal").await;
    let food_log_repo = SqliteFoodLogRepo::new(pool.clone());
    food_log_repo
        .create(&ad_hoc_log(user_id, Some("mapping-key")))
        .await
        .expect("first keyed log succeeds");
    let err = food_log_repo
        .create(&ad_hoc_log(user_id, Some("mapping-key")))
        .await
        .expect_err("duplicate idempotency key must be rejected");
    assert!(
        matches!(err, JournalError::DuplicateIdempotencyKey),
        "expected DuplicateIdempotencyKey, got {err:?}"
    );

    // Journal FK violation (unknown profile) -> JournalError::Database.
    let err = food_log_repo
        .create(&ad_hoc_log(Uuid::new_v4(), None))
        .await
        .expect_err("unknown user must fail the food_logs FK");
    assert!(
        matches!(err, JournalError::Database(_)),
        "expected JournalError::Database for FK violation, got {err:?}"
    );

    // Auth FK violation -> AuthError::Database.
    let orphan_profile = UserProfile::new(IdentityId::new(), "Orphan Profile", Utc::now());
    let err = SqliteUserProfileRepo::new(pool.clone())
        .create(&orphan_profile)
        .await
        .expect_err("orphan profile must fail the user_profiles FK");
    assert!(
        matches!(err, AuthError::Database(_)),
        "expected AuthError::Database for FK violation, got {err:?}"
    );

    // Duplicate identity -> UsernameTaken; second admin -> AdminAlreadyExists.
    let identity_repo = SqliteIdentityRepo::new(pool.clone());
    let now = Utc::now();
    let password = PasswordHash("hash".into());
    identity_repo
        .create(&Identity::new_admin(
            Username::new("mapping-admin").unwrap(),
            password.clone(),
            now,
        ))
        .await
        .expect("first admin");
    let err = identity_repo
        .create(&Identity::new_admin(
            Username::new("mapping-second-admin").unwrap(),
            password.clone(),
            now,
        ))
        .await
        .expect_err("second admin must be rejected");
    assert!(
        matches!(err, AuthError::AdminAlreadyExists),
        "expected AdminAlreadyExists, got {err:?}"
    );
    identity_repo
        .create(&Identity::new_user(
            Username::new("mapping-user").unwrap(),
            password.clone(),
            now,
        ))
        .await
        .expect("first user");
    let err = identity_repo
        .create(&Identity::new_user(
            Username::new("mapping-user").unwrap(),
            password,
            now,
        ))
        .await
        .expect_err("duplicate username must be rejected");
    assert!(
        matches!(err, AuthError::UsernameTaken),
        "expected UsernameTaken, got {err:?}"
    );

    // Catalog PK collision -> CatalogError::Database.
    let catalog = NutrientCatalog::default();
    let first = Product::new_external(
        ExternalSource::Off,
        ExternalProductBuilder::new("mapping-pk-first", "Mapping Product"),
        &catalog,
    )
    .expect("first external product");
    let mut second = Product::new_external(
        ExternalSource::Off,
        ExternalProductBuilder::new("mapping-pk-second", "Mapping Product"),
        &catalog,
    )
    .expect("second external product");
    second.id = first.id;
    let batch = ExternalProductBatch::new(vec![first, second]).expect("valid batch");
    let err = SqliteProductRepo::new(pool.clone())
        .upsert_external_many(&batch)
        .await
        .expect_err("PK collision must fail the upsert");
    assert!(
        matches!(err, CatalogError::Database(_)),
        "expected CatalogError::Database for PK collision, got {err:?}"
    );

    // CHECK violation classification remains the standard sqlx predicate.
    let check_error = sqlx::query(
        "INSERT INTO products (id, source, source_id, visibility, name, default_quantity, default_unit, created_at, updated_at) \
         VALUES ($1, 'OFF', 'mapping-check', 'global', 'Bad', -1, 'g', $2, $2)",
    )
    .bind(Uuid::new_v4())
    .bind(DbTimestamp::now())
    .execute(&pool)
    .await
    .expect_err("negative quantity must violate CHECK");
    assert!(
        check_error
            .as_database_error()
            .is_some_and(|error| error.is_check_violation()),
        "expected CHECK violation, got: {check_error}"
    );
}
