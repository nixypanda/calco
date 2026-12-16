use crate::common::*;
use axum::http::StatusCode;
use calco_backend::catalog::domain::{
    ExternalProductBatch, ExternalProductBuilder, ExternalSource, NutrientCatalog, Product,
    ProductRepo,
};
use calco_backend::catalog::infra::PgProductRepo;
use calco_backend::db::{DbPool, DbTimestamp};
use serde_json::{Value, json};

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn import_lifecycle_happy_path(pool: DbPool) {
    let router = app(pool).await;
    let admin = bootstrap_admin(&router).await;
    // Need a user too so we can call /api/foods/search later to verify products surfaced.
    let user = create_user_session(&router, &admin, "tester", "testpassword").await;

    // ── 1. Create import job ────────────────────────────────────────────
    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap().to_string();
    assert_eq!(created["source"], "OFF");

    // ── 2. Stage foods ──────────────────────────────────────────────────
    let foods_payload = json!({
        "rows": [
            {
                "row_number": 1,
                "source": "OFF",
                "source_id": "111111",
                "barcode": "111111",
                "name": "Imported Yogurt",
                "brand": "ImportCo",
                "categories": ["dairy"],
            },
            {
                "row_number": 2,
                "source": "OFF",
                "source_id": "222222",
                "barcode": "222222",
                "name": "Imported Bar",
                "brand": "ImportCo",
                "categories": ["snacks"],
            }
        ]
    });
    let staged: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &foods_payload,
        StatusCode::OK,
    )
    .await;
    assert_eq!(staged["accepted"], 2);
    assert_eq!(staged["rejected"], 0);

    // ── 3. Stage nutrients ──────────────────────────────────────────────
    let nutrients_payload = json!({
        "rows": [
            {
                "row_number": 1,
                "source": "OFF",
                "source_id": "111111",
                "nutrient_code": "ENERGY_KCAL",
                "amount_per_100g": 90
            },
            {
                "row_number": 2,
                "source": "OFF",
                "source_id": "222222",
                "nutrient_code": "ENERGY_KCAL",
                "amount_per_100g": 480
            }
        ]
    });
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/nutrients"),
        &admin,
        &nutrients_payload,
        StatusCode::OK,
    )
    .await;

    // ── 4. Stage servings ───────────────────────────────────────────────
    let servings_payload = json!({
        "rows": [
            {
                "row_number": 1,
                "source": "OFF",
                "source_id": "111111",
                "unit": "cup",
                "grams_per_unit": 245
            }
        ]
    });
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/servings"),
        &admin,
        &servings_payload,
        StatusCode::OK,
    )
    .await;

    // ── 5. Commit ───────────────────────────────────────────────────────
    let commit: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(commit["status"], "committed");
    assert_eq!(commit["products_created"], 2);
    assert_eq!(commit["nutrients_written"], 2);
    assert_eq!(commit["servings_written"], 1);

    // A terminal import cannot be committed again, so the catalog is not invoked twice.
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::CONFLICT,
    )
    .await;

    // ── 6. Status reflects committed state ──────────────────────────────
    let status: Value = get_json(&router, &format!("/api/imports/{import_id}"), &admin).await;
    assert_eq!(status["status"], "committed");
    assert!(status["committed_at"].is_string());

    // ── 7. Imported products are surfaced via the catalog barcode lookup ─
    let yogurt: Value = get_json(&router, "/api/foods/barcode/111111", &user).await;
    assert_eq!(yogurt["name"], "Imported Yogurt");
    assert_eq!(yogurt["visibility"], "global");
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn import_commit_records_errors_for_unknown_nutrient(pool: DbPool) {
    let router = app(pool).await;
    let admin = bootstrap_admin(&router).await;

    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap().to_string();

    let foods_payload = json!({
        "rows": [{
            "row_number": 1,
            "source": "OFF",
            "source_id": "333333",
            "name": "Mystery Food",
            "categories": []
        }]
    });
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &foods_payload,
        StatusCode::OK,
    )
    .await;

    // Reference a nutrient code that doesn't exist in the catalog
    let bad_nutrients = json!({
        "rows": [{
            "row_number": 1,
            "source": "OFF",
            "source_id": "333333",
            "nutrient_code": "NOT_A_REAL_NUTRIENT",
            "amount_per_100g": 10
        }]
    });
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/nutrients"),
        &admin,
        &bad_nutrients,
        StatusCode::OK,
    )
    .await;

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::CONFLICT,
    )
    .await;

    let errors: Value =
        get_json(&router, &format!("/api/imports/{import_id}/errors"), &admin).await;
    let items = errors["items"].as_array().expect("errors items missing");
    assert_eq!(items.len(), 1, "retry must not duplicate the import error");
}

#[cfg(feature = "engine-postgres")]
async fn seed_stored_import_error(
    pool: &DbPool,
    import_id: uuid::Uuid,
    row_number: i32,
    error_message: &str,
    raw_json: &str,
) {
    sqlx::query(
        "INSERT INTO import_errors (id, import_id, row_number, error, raw_payload, created_at) \
         VALUES ($1, $2, $3, $4, $5::jsonb, $6)",
    )
    .bind(uuid::Uuid::new_v4())
    .bind(import_id)
    .bind(Some(row_number))
    .bind(error_message)
    .bind(raw_json)
    .bind(DbTimestamp::now())
    .execute(pool)
    .await
    .expect("seed stored import_errors row");
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
async fn seed_stored_import_error(
    pool: &DbPool,
    import_id: uuid::Uuid,
    row_number: i32,
    error_message: &str,
    raw_json: &str,
) {
    sqlx::query(
        "INSERT INTO import_errors (id, import_id, row_number, error, raw_payload, created_at) \
         VALUES ($1, $2, $3, $4, $5, $6)",
    )
    .bind(uuid::Uuid::new_v4())
    .bind(import_id)
    .bind(Some(row_number))
    .bind(error_message)
    .bind(raw_json)
    .bind(DbTimestamp::now())
    .execute(pool)
    .await
    .expect("seed stored import_errors row");
}

async fn count_import_errors_for(
    pool: &DbPool,
    import_id: uuid::Uuid,
    row_number: i32,
    error_message: &str,
) -> i64 {
    sqlx::query_scalar(
        "SELECT COUNT(*) FROM import_errors \
         WHERE import_id = $1 AND row_number = $2 AND error = $3",
    )
    .bind(import_id)
    .bind(row_number)
    .bind(error_message)
    .fetch_one(pool)
    .await
    .expect("count import errors")
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn duplicate_import_errors_suppressed_for_equivalent_raw_payload_json(pool: DbPool) {
    use calco_backend::import::domain::{ImportErrorRecord, ImportJob, ImportRepo};
    use calco_backend::import::infra::db::PgImportRepo;

    let repo = PgImportRepo::new(pool.clone());
    let job = ImportJob::new("OFF".into(), None);
    let import_id = job.id;
    repo.create_job(&job).await.expect("create import job");

    // Seed stored errors with raw SQL and non-canonical JSON text:
    // whitespace, key order, and numeric spelling differ from serde_json's
    // canonical compact output. SQLite stores TEXT; Postgres stores jsonb.
    let stored_row = 7i32;
    let stored_error = "name is required";
    seed_stored_import_error(
        &pool,
        import_id.0,
        stored_row,
        stored_error,
        r#"{ "b": 2, "a": { "z": [1, 2], "y": 1 } }"#,
    )
    .await;

    let stage_error =
        |row_number: i32, error_message: &'static str, raw_payload: serde_json::Value| {
            let repo = &repo;
            async move {
                let error = ImportErrorRecord {
                    row_number: Some(row_number),
                    error: error_message.to_owned(),
                    raw_payload: Some(raw_payload),
                };
                repo.stage_foods(import_id, &[], &[error])
                    .await
                    .expect("stage error");
            }
        };

    // Semantic equal: same key/value tree, different key order, whitespace,
    // and nested key order. Must be suppressed.
    stage_error(
        stored_row,
        stored_error,
        serde_json::json!({
            "a": { "y": 1, "z": [1, 2] },
            "b": 2
        }),
    )
    .await;
    assert_eq!(
        count_import_errors_for(&pool, import_id.0, stored_row, stored_error).await,
        1,
        "equivalent JSON payload must not duplicate the stored error"
    );

    // Genuinely different payload must insert a second row.
    stage_error(
        stored_row,
        stored_error,
        serde_json::json!({
            "a": { "y": 1, "z": [1, 2] },
            "b": 3
        }),
    )
    .await;
    assert_eq!(
        count_import_errors_for(&pool, import_id.0, stored_row, stored_error).await,
        2,
        "different JSON payload must insert a new error row"
    );

    // Numeric-equivalent payloads follow jsonb equality: 1 == 1.0,
    // 1e2 == 100, and -0 == 0.0, while a different number inserts a second row.
    let int_row = 8i32;
    let int_error = "numeric int equivalence";
    seed_stored_import_error(&pool, import_id.0, int_row, int_error, r#"{"n": 1}"#).await;
    stage_error(int_row, int_error, serde_json::json!({"n": 1.0})).await;
    assert_eq!(
        count_import_errors_for(&pool, import_id.0, int_row, int_error).await,
        1,
        "1 and 1.0 must dedup as equal numbers"
    );
    stage_error(int_row, int_error, serde_json::json!({"n": 2})).await;
    assert_eq!(
        count_import_errors_for(&pool, import_id.0, int_row, int_error).await,
        2,
        "a different number must insert a second error row"
    );

    let exponent_row = 9i32;
    let exponent_error = "numeric exponent equivalence";
    seed_stored_import_error(
        &pool,
        import_id.0,
        exponent_row,
        exponent_error,
        r#"{"n": 1e2}"#,
    )
    .await;
    stage_error(exponent_row, exponent_error, serde_json::json!({"n": 100})).await;
    assert_eq!(
        count_import_errors_for(&pool, import_id.0, exponent_row, exponent_error).await,
        1,
        "1e2 and 100 must dedup as equal numbers"
    );

    let zero_row = 10i32;
    let zero_error = "numeric zero equivalence";
    seed_stored_import_error(&pool, import_id.0, zero_row, zero_error, r#"{"n": -0}"#).await;
    stage_error(zero_row, zero_error, serde_json::json!({"n": 0.0})).await;
    assert_eq!(
        count_import_errors_for(&pool, import_id.0, zero_row, zero_error).await,
        1,
        "-0 and 0.0 must dedup as equal numbers"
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
async fn large_batch_of_identical_validation_errors_dedups_to_one_row(pool: DbPool) {
    let router = app(pool).await;
    let admin = bootstrap_admin(&router).await;
    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().expect("import id").to_owned();

    let rows: Vec<Value> = (0..2000)
        .map(|_| {
            json!({
                "row_number": 1,
                "source": "",
                "source_id": "",
                "name": "",
                "categories": []
            })
        })
        .collect();
    let staged: Value = tokio::time::timeout(
        std::time::Duration::from_secs(30),
        post_json(
            &router,
            &format!("/api/imports/{import_id}/foods"),
            &admin,
            &json!({ "rows": rows }),
            StatusCode::OK,
        ),
    )
    .await
    .expect("2000-row staging call must complete without a quadratic timeout");
    assert_eq!(staged["accepted"], 0);
    assert_eq!(staged["rejected"], 2000);

    let errors: Value =
        get_json(&router, &format!("/api/imports/{import_id}/errors"), &admin).await;
    let items = errors["items"].as_array().expect("errors items");
    assert_eq!(
        items.len(),
        1,
        "2000 identical validation errors must dedup to one row"
    );
    assert_eq!(items[0]["row_number"], 1);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn import_errors_keep_transaction_then_insertion_order(pool: DbPool) {
    use calco_backend::import::domain::{ImportErrorRecord, ImportJob, ImportRepo};
    use calco_backend::import::infra::db::PgImportRepo;

    let repo = PgImportRepo::new(pool.clone());
    let job = ImportJob::new("OFF".into(), None);
    let import_id = job.id;
    repo.create_job(&job).await.expect("create import job");
    let error = |row_number: i32, message: &'static str| ImportErrorRecord {
        row_number: Some(row_number),
        error: message.to_owned(),
        raw_payload: None,
    };

    // Duplicate at index 0 must not advance the timestamp offset of the next
    // inserted row: offsets count inserted rows, not input positions.
    repo.stage_foods(
        import_id,
        &[],
        &[
            error(1, "tx1-first"),
            error(1, "tx1-first"),
            error(2, "tx1-second"),
        ],
    )
    .await
    .expect("first staging transaction");
    let first_rows: Vec<(String, DbTimestamp)> = sqlx::query_as(
        "SELECT error, created_at FROM import_errors WHERE import_id = $1 ORDER BY created_at, id",
    )
    .bind(import_id.0)
    .fetch_all(&pool)
    .await
    .expect("load first transaction errors");
    assert_eq!(
        first_rows
            .iter()
            .map(|(name, _)| name.as_str())
            .collect::<Vec<_>>(),
        vec!["tx1-first", "tx1-second"]
    );
    assert_eq!(
        first_rows[1].1.timestamp_micros() - first_rows[0].1.timestamp_micros(),
        1,
        "inserted-row offset must skip the suppressed duplicate"
    );

    // A second staging transaction immediately afterwards must sort after all
    // rows from the first transaction.
    repo.stage_foods(
        import_id,
        &[],
        &[error(3, "tx2-first"), error(4, "tx2-second")],
    )
    .await
    .expect("second staging transaction");
    let rows: Vec<(String, DbTimestamp)> = sqlx::query_as(
        "SELECT error, created_at FROM import_errors WHERE import_id = $1 ORDER BY created_at, id",
    )
    .bind(import_id.0)
    .fetch_all(&pool)
    .await
    .expect("load both transactions");
    assert_eq!(
        rows.iter()
            .map(|(name, _)| name.as_str())
            .collect::<Vec<_>>(),
        vec!["tx1-first", "tx1-second", "tx2-first", "tx2-second"]
    );
    for pair in rows.windows(2) {
        assert!(
            pair[0].1 < pair[1].1,
            "error timestamps must strictly increase across transactions"
        );
    }

    // Cross-transaction monotonicity also holds when the newest existing row
    // is ahead of the wall clock: the next transaction starts at last + 1µs.
    let future =
        DbTimestamp::from_timestamp_micros(DbTimestamp::now().timestamp_micros() + 1_000_000)
            .expect("future timestamp in range");
    sqlx::query(
        "INSERT INTO import_errors (id, import_id, row_number, error, raw_payload, created_at) \
         VALUES ($1, $2, $3, $4, NULL, $5)",
    )
    .bind(uuid::Uuid::new_v4())
    .bind(import_id.0)
    .bind(5i32)
    .bind("future-error")
    .bind(future)
    .execute(&pool)
    .await
    .expect("seed future-dated error");
    repo.stage_foods(import_id, &[], &[error(6, "tx3-after-future")])
        .await
        .expect("third staging transaction");
    let after_future: DbTimestamp = sqlx::query_scalar(
        "SELECT created_at FROM import_errors \
         WHERE import_id = $1 AND error = 'tx3-after-future'",
    )
    .bind(import_id.0)
    .fetch_one(&pool)
    .await
    .expect("load tx3 timestamp");
    assert_eq!(
        after_future.timestamp_micros(),
        future.timestamp_micros() + 1,
        "new transaction must continue at last existing created_at + 1µs"
    );
    let ordered: Vec<String> = sqlx::query_scalar(
        "SELECT error FROM import_errors WHERE import_id = $1 ORDER BY created_at, id",
    )
    .bind(import_id.0)
    .fetch_all(&pool)
    .await
    .expect("load ordered errors");
    assert_eq!(
        ordered,
        vec![
            "tx1-first",
            "tx1-second",
            "tx2-first",
            "tx2-second",
            "future-error",
            "tx3-after-future"
        ]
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
async fn import_commit_orders_servings_and_errors_in_rust_byte_order(pool: DbPool) {
    const DIVERGENT: [&str; 8] = ["Z", "a", "a-b", "a_b", "ab", "B", "b", "é"];
    const EXPECTED: [&str; 8] = ["B", "Z", "a", "a-b", "a_b", "ab", "b", "é"];

    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let user = create_user_session(&router, &admin, "collation-user", "testpassword").await;

    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().expect("import id").to_owned();

    let mut food_rows = vec![json!({
        "row_number": 1,
        "source": "OFF",
        "source_id": "byte-order-product",
        "barcode": "byte-order-barcode",
        "name": "Byte Order Product",
        "categories": ["collation"]
    })];
    let mut nutrient_rows = Vec::new();
    for source_id in DIVERGENT {
        food_rows.push(json!({
            "row_number": 1,
            "source": "OFF",
            "source_id": source_id,
            "name": format!("Byte Order Token {source_id}"),
            "categories": ["collation"]
        }));
        nutrient_rows.push(json!({
            "row_number": 1,
            "source": "OFF",
            "source_id": source_id,
            "nutrient_code": format!("UNKNOWN_{source_id}"),
            "amount_per_100g": 10
        }));
    }
    let staged_food: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &json!({ "rows": food_rows }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(staged_food["accepted"], 9);
    let staged_nutrients: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/nutrients"),
        &admin,
        &json!({ "rows": nutrient_rows }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(staged_nutrients["accepted"], 8);
    assert_eq!(staged_nutrients["rejected"], 0);

    let mut serving_rows = Vec::new();
    for unit in DIVERGENT {
        serving_rows.push(json!({
            "row_number": 1,
            "source": "OFF",
            "source_id": "byte-order-product",
            "unit": unit,
            "grams_per_unit": 10
        }));
        serving_rows.push(json!({
            "row_number": 1,
            "source": "OFF",
            "source_id": "orphan-byte-order",
            "unit": unit,
            "grams_per_unit": 10
        }));
    }
    let staged_servings: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/servings"),
        &admin,
        &json!({ "rows": serving_rows }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(staged_servings["accepted"], 16);
    assert_eq!(staged_servings["rejected"], 0);

    let committed: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(committed["status"], "committed");
    assert_eq!(committed["products_created"], 9);
    assert_eq!(committed["servings_written"], 8);
    assert_eq!(committed["errors_logged"], 16);

    let product: Value = get_json(&router, "/api/foods/barcode/byte-order-barcode", &user).await;
    let api_units: Vec<&str> = product["servings"]
        .as_array()
        .expect("product servings")
        .iter()
        .map(|serving| serving["unit"].as_str().expect("serving unit"))
        .collect();
    assert_eq!(
        api_units, EXPECTED,
        "API serving order must follow Rust byte order"
    );

    let product_id = uuid::Uuid::parse_str(product["id"].as_str().expect("product id")).unwrap();
    let positions: Vec<(i32, String)> = sqlx::query_as(
        "SELECT position, unit FROM product_servings WHERE product_id = $1 ORDER BY position",
    )
    .bind(product_id)
    .fetch_all(&pool)
    .await
    .expect("load serving positions");
    let expected_positions: Vec<(i32, String)> = EXPECTED
        .iter()
        .enumerate()
        .map(|(index, unit)| (index as i32, (*unit).to_owned()))
        .collect();
    assert_eq!(
        positions, expected_positions,
        "stored serving positions must follow Rust byte order"
    );

    let errors: Value =
        get_json(&router, &format!("/api/imports/{import_id}/errors"), &admin).await;
    let error_messages: Vec<String> = errors["items"]
        .as_array()
        .expect("errors items")
        .iter()
        .map(|item| item["error"].as_str().expect("error message").to_owned())
        .collect();
    let mut expected_errors: Vec<String> = EXPECTED
        .iter()
        .map(|source_id| format!("Unknown nutrient code: UNKNOWN_{source_id}"))
        .collect();
    expected_errors.extend(
        EXPECTED.iter().map(|unit| {
            format!("No staged product for serving unit {unit}: OFF/orphan-byte-order")
        }),
    );
    assert_eq!(
        error_messages, expected_errors,
        "import error order across products and orphan servings must follow Rust byte order"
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
async fn running_import_can_be_committed(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "USDA" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap();
    let foods_payload = json!({
        "rows": [{
            "row_number": 1,
            "source": "USDA",
            "source_id": "resume-1",
            "name": "Resumable food",
            "categories": []
        }]
    });
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &foods_payload,
        StatusCode::OK,
    )
    .await;
    sqlx::query("UPDATE imports SET status = 'running' WHERE id = $1")
        .bind(uuid::Uuid::parse_str(import_id).unwrap())
        .execute(&pool)
        .await
        .unwrap();

    let committed: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(committed["status"], "committed");
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn retrying_invalid_staging_does_not_duplicate_errors(pool: DbPool) {
    let router = app(pool).await;
    let admin = bootstrap_admin(&router).await;
    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "USDA" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap();
    let invalid_food = json!({
        "rows": [{
            "row_number": null,
            "source": "",
            "source_id": "",
            "name": "",
            "categories": []
        }]
    });

    for _ in 0..2 {
        let staged: Value = post_json(
            &router,
            &format!("/api/imports/{import_id}/foods"),
            &admin,
            &invalid_food,
            StatusCode::OK,
        )
        .await;
        assert_eq!(staged["accepted"], 0);
        assert_eq!(staged["rejected"], 1);
    }

    let errors: Value =
        get_json(&router, &format!("/api/imports/{import_id}/errors"), &admin).await;
    let items = errors["items"].as_array().expect("errors items missing");
    assert_eq!(items.len(), 1);
    assert!(items[0]["row_number"].is_null());
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn validation_failure_marks_import_failed(pool: DbPool) {
    let router = app(pool).await;
    let admin = bootstrap_admin(&router).await;
    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap();
    let duplicate_after_normalization = json!({
        "rows": [
            {
                "row_number": 1,
                "source": "OFF",
                "source_id": "duplicate",
                "name": "First",
                "categories": []
            },
            {
                "row_number": 2,
                "source": "OFF",
                "source_id": " duplicate ",
                "name": "Second",
                "categories": []
            }
        ]
    });
    let staged: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &duplicate_after_normalization,
        StatusCode::OK,
    )
    .await;
    assert_eq!(staged["accepted"], 2);

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::BAD_REQUEST,
    )
    .await;
    let status: Value = get_json(&router, &format!("/api/imports/{import_id}"), &admin).await;
    assert_eq!(status["status"], "failed");
    assert!(status["failed_at"].is_string());

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::CONFLICT,
    )
    .await;
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn committed_import_is_not_replayed(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap();
    sqlx::query("UPDATE imports SET status = 'committed', committed_at = $2 WHERE id = $1")
        .bind(uuid::Uuid::parse_str(import_id).unwrap())
        .bind(DbTimestamp::now())
        .execute(&pool)
        .await
        .unwrap();

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::CONFLICT,
    )
    .await;
}

async fn stage_import_food(
    router: &axum::Router,
    admin: &str,
    import_id: &str,
    categories: Vec<String>,
) {
    let payload = json!({
        "rows": [{
            "row_number": 1,
            "source": "OFF",
            "source_id": "stage-cats-1",
            "barcode": "stage-cats-barcode",
            "name": "Staged Cats Food",
            "categories": categories,
        }]
    });
    let staged: Value = post_json(
        router,
        &format!("/api/imports/{import_id}/foods"),
        admin,
        &payload,
        StatusCode::OK,
    )
    .await;
    assert_eq!(staged["accepted"], 1);
}

async fn staged_child_categories(pool: &DbPool, import_uuid: uuid::Uuid) -> Vec<String> {
    sqlx::query_scalar::<_, String>(
        "SELECT category FROM staging_product_categories \
         WHERE import_id = $1 AND source = 'OFF' AND source_id = 'stage-cats-1' \
         ORDER BY category",
    )
    .bind(import_uuid)
    .fetch_all(pool)
    .await
    .expect("staged child rows")
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn import_staging_categories_roundtrip_and_restage_replaces(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let user = create_user_session(&router, &admin, "stage-cats-user", "testpassword").await;

    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap().to_string();
    let import_uuid = uuid::Uuid::parse_str(&import_id).unwrap();

    // First stage (mixed case + duplicate input): child rows are the
    // normalized set.
    stage_import_food(
        &router,
        &admin,
        &import_id,
        vec!["Snacks".into(), "dairy".into(), "DAIRY".into()],
    )
    .await;
    assert_eq!(
        staged_child_categories(&pool, import_uuid).await,
        vec!["dairy", "snacks"]
    );

    // Re-staging different categories replaces stale child rows.
    stage_import_food(&router, &admin, &import_id, vec!["Replacement".into()]).await;
    assert_eq!(
        staged_child_categories(&pool, import_uuid).await,
        vec!["replacement"]
    );

    // Re-staging identical categories is idempotent (no PK errors).
    stage_import_food(&router, &admin, &import_id, vec!["replacement".into()]).await;
    assert_eq!(
        staged_child_categories(&pool, import_uuid).await,
        vec!["replacement"]
    );

    // Re-staging an empty set leaves zero child rows.
    stage_import_food(&router, &admin, &import_id, vec![]).await;
    assert!(staged_child_categories(&pool, import_uuid).await.is_empty());

    // Final categories, a nutrient, then commit.
    stage_import_food(&router, &admin, &import_id, vec!["final-cat".into()]).await;
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/nutrients"),
        &admin,
        &json!({
            "rows": [{
                "row_number": 1,
                "source": "OFF",
                "source_id": "stage-cats-1",
                "nutrient_code": "ENERGY_KCAL",
                "amount_per_100g": 90
            }]
        }),
        StatusCode::OK,
    )
    .await;
    let commit: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(commit["status"], "committed");
    assert_eq!(commit["products_created"], 1);

    // Committed product carries the staged categories in child rows and
    // API reads/search see them.
    let product: Value = get_json(&router, "/api/foods/barcode/stage-cats-barcode", &user).await;
    assert_eq!(product["categories"], json!(["final-cat"]));
    let product_uuid = uuid::Uuid::parse_str(product["id"].as_str().unwrap()).unwrap();
    let committed_child_rows: Vec<String> = sqlx::query_scalar(
        "SELECT category FROM product_categories WHERE product_id = $1 ORDER BY category",
    )
    .bind(product_uuid)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(committed_child_rows, vec!["final-cat"]);

    let search: Value = get_json(
        &router,
        "/api/foods/search?q=category:final-cat&scope=all",
        &user,
    )
    .await;
    let ids: Vec<&str> = search["items"]
        .as_array()
        .expect("search items")
        .iter()
        .filter_map(|item| item["id"].as_str())
        .collect();
    assert!(
        ids.contains(&product["id"].as_str().unwrap()),
        "committed categories must be searchable; got {ids:?}"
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
async fn import_staging_same_call_duplicate_identity_keeps_last_categories(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let user = create_user_session(&router, &admin, "dup-staging-user", "testpassword").await;

    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap().to_string();
    let import_uuid = uuid::Uuid::parse_str(&import_id).unwrap();

    // One call, same identity twice with different categories.
    let staged: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &json!({
            "rows": [
                {
                    "row_number": 1,
                    "source": "OFF",
                    "source_id": "dup-staging-1",
                    "barcode": "dup-staging-barcode",
                    "name": "First staging",
                    "categories": ["first-cat"],
                },
                {
                    "row_number": 2,
                    "source": "OFF",
                    "source_id": "dup-staging-1",
                    "barcode": "dup-staging-barcode",
                    "name": "Second staging",
                    "categories": [" Second-Cat ", "second-cat"],
                }
            ]
        }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(staged["accepted"], 2);

    // Exactly one staging row, carrying the LAST category set in the
    // child table.
    let parent_count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM staging_products WHERE import_id = $1 AND source_id = 'dup-staging-1'",
    )
    .bind(import_uuid)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(parent_count, 1);
    let child_rows: Vec<String> = sqlx::query_scalar(
        "SELECT category FROM staging_product_categories \
         WHERE import_id = $1 AND source_id = 'dup-staging-1' ORDER BY category",
    )
    .bind(import_uuid)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(child_rows, vec!["second-cat"]);

    // Commit (with a nutrient so the catalog aggregate is complete)
    // surfaces only the last category set.
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/nutrients"),
        &admin,
        &json!({
            "rows": [{
                "row_number": 1,
                "source": "OFF",
                "source_id": "dup-staging-1",
                "nutrient_code": "ENERGY_KCAL",
                "amount_per_100g": 10
            }]
        }),
        StatusCode::OK,
    )
    .await;
    let commit: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(commit["status"], "committed");
    assert_eq!(commit["products_created"], 1);

    let product: Value = get_json(&router, "/api/foods/barcode/dup-staging-barcode", &user).await;
    assert_eq!(product["name"], "Second staging");
    assert_eq!(product["categories"], json!(["second-cat"]));
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn import_staging_commit_reads_child_categories(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let user = create_user_session(&router, &admin, "stage-div-user", "testpassword").await;

    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap().to_string();
    let import_uuid = uuid::Uuid::parse_str(&import_id).unwrap();

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &json!({
            "rows": [{
                "row_number": 1,
                "source": "OFF",
                "source_id": "stage-div-1",
                "barcode": "staging-div-barcode",
                "name": "Staging Child Food",
                "categories": ["child-cat"],
            }]
        }),
        StatusCode::OK,
    )
    .await;

    // Tamper the staged child row: prepare_commit must read
    // staging_product_categories.
    sqlx::query(
        "UPDATE staging_product_categories SET category = 'tampered-child-cat' \
         WHERE import_id = $1 AND source_id = 'stage-div-1'",
    )
    .bind(import_uuid)
    .execute(&pool)
    .await
    .unwrap();

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/nutrients"),
        &admin,
        &json!({
            "rows": [{
                "row_number": 1,
                "source": "OFF",
                "source_id": "stage-div-1",
                "nutrient_code": "ENERGY_KCAL",
                "amount_per_100g": 10
            }]
        }),
        StatusCode::OK,
    )
    .await;
    let commit: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(commit["status"], "committed");

    let product: Value = get_json(&router, "/api/foods/barcode/staging-div-barcode", &user).await;
    assert_eq!(
        product["categories"],
        json!(["tampered-child-cat"]),
        "committed product must carry the staged child category"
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
async fn running_import_reapplies_catalog_after_pre_finalize_crash(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "USDA" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap();
    let import_uuid = uuid::Uuid::parse_str(import_id).unwrap();
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &json!({
            "rows": [{
                "row_number": 1,
                "source": "USDA",
                "source_id": "crash-window",
                "barcode": "crash-window-barcode",
                "name": "Crash window food",
                "categories": ["crashcat"]
            }]
        }),
        StatusCode::OK,
    )
    .await;
    sqlx::query("UPDATE imports SET status = 'running' WHERE id = $1")
        .bind(import_uuid)
        .execute(&pool)
        .await
        .unwrap();

    // Simulate the pre-crash catalog write (with a stale category);
    // the replayed commit must converge to the staged categories.
    let product = Product::new_external(
        ExternalSource::Usda,
        ExternalProductBuilder::new("crash-window", "Crash window food")
            .barcode(Some("crash-window-barcode".into()))
            .categories(vec!["stale-cat".into()]),
        &NutrientCatalog::default(),
    )
    .unwrap();
    let batch = ExternalProductBatch::new(vec![product]).unwrap();
    let catalog_result = PgProductRepo::new(pool.clone())
        .upsert_external_many(&batch)
        .await
        .unwrap();
    assert_eq!(catalog_result.created, 1);

    let committed: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(committed["products_created"], 0);
    assert_eq!(committed["status"], "committed");

    let found = PgProductRepo::new(pool.clone())
        .find_by_barcode("crash-window-barcode", None)
        .await
        .unwrap()
        .expect("replayed product exists");
    let categories: Vec<String> = found
        .categories
        .iter()
        .map(|category| category.0.clone())
        .collect();
    assert_eq!(
        categories,
        vec!["crashcat"],
        "crash replay must replace the stale category with the staged one"
    );
    let child_rows: Vec<String> = sqlx::query_scalar(
        "SELECT category FROM product_categories WHERE product_id = $1 ORDER BY category",
    )
    .bind(found.id.0)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(
        child_rows,
        vec!["crashcat"],
        "no stale category rows after replay"
    );
}
