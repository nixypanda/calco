//! JSON payload equivalence proofs for import-error dedup.
//!
//! `PAIRS` is the shared hardcoded table of JSON texts with their expected
//! semantic equality under Postgres `jsonb` rules. The PG-only oracle test
//! checks the Rust canonicalizer against the real `jsonb = jsonb` operator;
//! the dual-engine test pushes every pair through the actual import-error
//! dedup path (raw SQL seed of the stored side + repository staging of the
//! incoming side).

use calco_backend::db::{DbPool, DbTimestamp};
use calco_backend::import::domain::{
    ImportError, ImportErrorRecord, ImportId, ImportJob, ImportRepo, StagedImportProduct,
};
use calco_backend::import::infra::db::{PgImportRepo, validate_raw_payload_text};
use calco_backend::shared::json_canonical::canonicalize_json_text;
use serde_json::Value;
use uuid::Uuid;

const PAIRS: &[(&str, &str, bool)] = &[
    // Number normalization: same exact value, different spelling.
    (r#"1"#, r#"1.0"#, true),
    (r#"1.0"#, r#"1.00"#, true),
    (r#"1e2"#, r#"100"#, true),
    (r#"100"#, r#"1E2"#, true),
    (r#"1.5"#, r#"15e-1"#, true),
    (r#"0.1"#, r#"1e-1"#, true),
    (r#"-0"#, r#"0"#, true),
    (r#"0.0"#, r#"-0.0"#, true),
    (r#"0e10"#, r#"-0.000"#, true),
    (r#"123"#, r#"123.000"#, true),
    (r#"9007199254740992"#, r#"9007199254740992.0"#, true),
    (r#"1"#, r#"1.0000000000000000"#, true),
    (r#"1e-20"#, r#"0.00000000000000000001"#, true),
    (r#"-1.5"#, r#"-15e-1"#, true),
    (r#"-1.5"#, r#"-1.50"#, true),
    // Exact decimals / integers beyond f64/u64 precision.
    (r#"1.0000000000000000001"#, r#"1"#, false),
    (r#"18446744073709551617"#, r#"18446744073709551615"#, false),
    (r#"1e-20"#, r#"1e-21"#, false),
    (r#"1e2"#, r#"1e-2"#, false),
    (r#"-1.5"#, r#"1.5"#, false),
    // Objects: key order, whitespace, duplicate keys (last wins), nesting.
    (r#"{"a":1,"b":2}"#, r#"{"b":2,"a":1}"#, true),
    (
        r#"{ "a" : 1 , "b" : [1, 2] }"#,
        r#"{"b":[1,2],"a":1}"#,
        true,
    ),
    (r#"{"a":1,"a":2}"#, r#"{"a":2}"#, true),
    (r#"{"a":1,"a":2}"#, r#"{"a":1}"#, false),
    (
        r#"{"a":{"z":1,"y":[true,false,null]}}"#,
        r#"{"a":{"y":[true,false,null],"z":1}}"#,
        true,
    ),
    (r#"{"a":1}"#, r#"{"a":"1"}"#, false),
    (r#"{"a":1}"#, r#"{"a":1,"b":null}"#, false),
    // Arrays: order matters; numbers normalize inside arrays.
    (r#"[1,2,3]"#, r#"[1.0,2e0,3.00]"#, true),
    (r#"[1,2]"#, r#"[2,1]"#, false),
    (r#"["a","b"]"#, r#"["a","b","c"]"#, false),
    (
        r#"[{"b":2,"a":1},[1,2]]"#,
        r#"[{"a":1,"b":2},[1.0,2]]"#,
        true,
    ),
    (r#"[[],{},[{}]]"#, r#"[[],{},[{}]]"#, true),
    // Scalars and empty containers.
    (r#"true"#, r#"true"#, true),
    (r#"true"#, r#"false"#, false),
    (r#"null"#, r#"null"#, true),
    (r#"null"#, r#"false"#, false),
    (r#"{}"#, r#"{}"#, true),
    (r#"[]"#, r#"[]"#, true),
    (r#"{}"#, r#"[]"#, false),
    (r#"1"#, r#""1""#, false),
    // Strings: escapes decode to the same unescaped value.
    (r#""\u00e9""#, r#""é""#, true),
    (r#""\u0061\u0062""#, r#""ab""#, true),
    (r#""\u0041""#, r#""A""#, true),
    (r#""a\/b""#, r#""a/b""#, true),
    (r#""\u00e9""#, r#""e""#, false),
    (r#""line\nbreak""#, r#""line\nbreak""#, true),
    (r#""\uD83D\uDE00""#, r#""😀""#, true),
    (r#""\uD83D\uDE00""#, r#""😃""#, false),
    // Escaped duplicate keys collapse to the same decoded key.
    (r#"{"\u0061":1}"#, r#"{"a":1}"#, true),
    (r#"{"a":1,"\u0061":2}"#, r#"{"a":2}"#, true),
    (r#"{"a":1,"\u0061":2}"#, r#"{"a":1}"#, false),
];

#[cfg(feature = "engine-postgres")]
async fn seed_raw_error(
    pool: &DbPool,
    import_id: ImportId,
    row_number: i32,
    error_message: &str,
    raw_json: &str,
) {
    sqlx::query(
        "INSERT INTO import_errors (id, import_id, row_number, error, raw_payload, created_at) \
         VALUES ($1, $2, $3, $4, $5::jsonb, $6)",
    )
    .bind(Uuid::new_v4())
    .bind(import_id.0)
    .bind(Some(row_number))
    .bind(error_message)
    .bind(raw_json)
    .bind(DbTimestamp::now())
    .execute(pool)
    .await
    .expect("seed raw import_errors row");
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
async fn seed_raw_error(
    pool: &DbPool,
    import_id: ImportId,
    row_number: i32,
    error_message: &str,
    raw_json: &str,
) {
    sqlx::query(
        "INSERT INTO import_errors (id, import_id, row_number, error, raw_payload, created_at) \
         VALUES ($1, $2, $3, $4, $5, $6)",
    )
    .bind(Uuid::new_v4())
    .bind(import_id.0)
    .bind(Some(row_number))
    .bind(error_message)
    .bind(raw_json)
    .bind(DbTimestamp::now())
    .execute(pool)
    .await
    .expect("seed raw import_errors row");
}

#[cfg(feature = "engine-postgres")]
#[sqlx::test(migrations = false)]
async fn json_canonical_equality_matches_postgres_jsonb_oracle(pool: DbPool) {
    assert!(
        PAIRS.len() >= 30,
        "oracle table must cover at least 30 pairs"
    );
    for (left, right, expected_equal) in PAIRS {
        let canonical_equal = canonicalize_json_text(left).expect("left pair canonicalizes")
            == canonicalize_json_text(right).expect("right pair canonicalizes");
        assert_eq!(
            canonical_equal, *expected_equal,
            "canonicalizer result mismatch for {left} vs {right}"
        );

        let postgres_equal: bool = sqlx::query_scalar("SELECT $1::jsonb = $2::jsonb")
            .bind(*left)
            .bind(*right)
            .fetch_one(&pool)
            .await
            .unwrap_or_else(|error| {
                panic!("postgres jsonb oracle failed for {left} vs {right}: {error}")
            });
        assert_eq!(
            canonical_equal, postgres_equal,
            "canonicalizer disagreed with postgres jsonb equality for {left} vs {right}"
        );
        assert_eq!(
            postgres_equal, *expected_equal,
            "postgres oracle disagreed with expected table for {left} vs {right}"
        );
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
async fn json_canonical_equality_table_matches_import_dedup(pool: DbPool) {
    assert!(
        PAIRS.len() >= 30,
        "dedup table must cover at least 30 pairs"
    );
    let repo = PgImportRepo::new(pool.clone());
    let job = ImportJob::new("OFF".into(), None);
    let import_id = job.id;
    repo.create_job(&job).await.expect("create import job");

    for (index, (left, right, expected_equal)) in PAIRS.iter().enumerate() {
        let left_canonical = canonicalize_json_text(left).expect("left pair canonicalizes");
        let right_canonical = canonicalize_json_text(right).expect("right pair canonicalizes");
        assert_eq!(
            left_canonical == right_canonical,
            *expected_equal,
            "canonicalizer result mismatch for pair {index}: {left} vs {right}"
        );

        // The incoming side goes through `serde_json::Value` in production,
        // so every right-hand pair must stay semantically lossless across that
        // round-trip.
        let right_value: Value = serde_json::from_str(right)
            .unwrap_or_else(|error| panic!("right pair {right} must parse as Value: {error}"));
        let right_value_text = serde_json::to_string(&right_value).expect("serialize right Value");
        assert_eq!(
            canonicalize_json_text(&right_value_text).expect("round-tripped right canonicalizes"),
            right_canonical,
            "right pair {right} did not survive serde_json::Value canonical round-trip"
        );

        let row_number = i32::try_from(index + 1).expect("pair index fits i32");
        let error_message = format!("canonical pair {index}");
        seed_raw_error(&pool, import_id, row_number, &error_message, left).await;
        repo.stage_foods(
            import_id,
            &[],
            &[ImportErrorRecord {
                row_number: Some(row_number),
                error: error_message.clone(),
                raw_payload: Some(right_value),
            }],
        )
        .await
        .expect("stage dedup error");

        let count: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM import_errors \
             WHERE import_id = $1 AND row_number = $2 AND error = $3",
        )
        .bind(import_id.0)
        .bind(row_number)
        .bind(&error_message)
        .fetch_one(&pool)
        .await
        .expect("count pair errors");
        let expected_count = if *expected_equal { 1 } else { 2 };
        assert_eq!(
            count, expected_count,
            "dedup path mismatch for pair {index}: {left} vs {right}"
        );
    }
}

#[test]
fn json_canonical_rejects_invalid_json_and_excessive_depth() {
    let invalid_cases = [
        "01",
        "-01",
        "-",
        "1.",
        ".5",
        r#""\uD800""#,
        r#""\uDC00""#,
        r#""\uD800\u0041""#,
        "\"raw\nnewline\"",
        "\"raw\ttab\"",
        "1 2",
        r#""\x""#,
        r#""\uZZZZ""#,
        r#""\u12""#,
        "[1,]",
        r#"{"a":1,}"#,
        r#"{"a" 1}"#,
        "{a:1}",
        "",
        "   ",
        "[1 2]",
        "1e",
        "\u{001F}",
        r#""\u0000""#,
        "1e131072",
        "-1e131072",
        "1e-16384",
    ];
    assert!(invalid_cases.len() >= 15);
    for case in invalid_cases {
        assert!(
            canonicalize_json_text(case).is_err(),
            "invalid JSON must be rejected: {case:?}"
        );
    }

    let accepted_depth = format!("{}0{}", "[".repeat(1000), "]".repeat(1000));
    canonicalize_json_text(&accepted_depth).expect("depth 1000 must be accepted");
    let rejected_depth = format!("{}0{}", "[".repeat(1001), "]".repeat(1001));
    let error = canonicalize_json_text(&rejected_depth).expect_err("depth 1001 must fail");
    assert!(
        error.to_string().contains("depth"),
        "depth error should mention depth: {error}"
    );

    for accepted_number in ["1e131071", "-1e131071", "1e-16383", "0", "-0.0"] {
        canonicalize_json_text(accepted_number)
            .unwrap_or_else(|error| panic!("{accepted_number} should be accepted: {error}"));
    }
}

#[cfg(feature = "engine-postgres")]
#[sqlx::test(migrations = false)]
async fn postgres_jsonb_rejects_nul_and_out_of_range_numeric_payloads(pool: DbPool) {
    let rejected = [r#""\u0000""#, r#"1e131072"#, r#"-1e131072"#, r#"1e-16384"#];
    for raw in rejected {
        let result: Result<bool, _> = sqlx::query_scalar("SELECT $1::jsonb IS NOT NULL")
            .bind(raw)
            .fetch_one(&pool)
            .await;
        assert!(
            result.is_err(),
            "PostgreSQL jsonb should reject raw payload {raw}"
        );
    }
    let accepted = [r#"1e131071"#, r#"-1e131071"#, r#"1e-16383"#, r#"123"#];
    for raw in accepted {
        let result: Result<bool, _> = sqlx::query_scalar("SELECT $1::jsonb IS NOT NULL")
            .bind(raw)
            .fetch_one(&pool)
            .await;
        assert_eq!(
            result.unwrap_or_else(|error| panic!("PostgreSQL jsonb should accept {raw}: {error}")),
            true,
            "PostgreSQL jsonb should accept raw payload {raw}"
        );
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
async fn import_payload_write_path_rejects_postgres_jsonb_incompatible_json(pool: DbPool) {
    let repo = PgImportRepo::new(pool.clone());
    let job = ImportJob::new("OFF".into(), None);
    let import_id = job.id;
    repo.create_job(&job).await.expect("create import job");

    // NUL via serde_json::Value through the actual repository error-write path.
    let nul_value = Value::String("\u{0}".to_owned());
    let error = repo
        .stage_foods(
            import_id,
            &[],
            &[ImportErrorRecord {
                row_number: Some(1),
                error: "nul".into(),
                raw_payload: Some(nul_value.clone()),
            }],
        )
        .await
        .expect_err("NUL raw_payload must be rejected on both engines");
    match error {
        ImportError::Validation(message) => {
            assert!(
                message.contains("NUL"),
                "NUL rejection message should name NUL: {message}"
            );
        }
        other => panic!("expected ImportError::Validation, got {other:?}"),
    }
    let error_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM import_errors WHERE import_id = $1")
            .bind(import_id.0)
            .fetch_one(&pool)
            .await
            .expect("count import errors");
    assert_eq!(error_count, 0);

    // NUL via the actual staging-product write path, and whole transaction rollback.
    let staged = repo
        .stage_foods(
            import_id,
            &[StagedImportProduct {
                source: "OFF".into(),
                source_id: "nul-product".into(),
                barcode: None,
                name: "Nul Product".into(),
                brand: None,
                categories: vec![],
                raw_payload: Some(nul_value),
                row_number: Some(1),
            }],
            &[],
        )
        .await
        .expect_err("staging product with NUL raw_payload must fail on both engines");
    assert!(
        matches!(staged, ImportError::Validation(_)),
        "expected ImportError::Validation, got {staged:?}"
    );
    let staged_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM staging_products WHERE import_id = $1")
            .bind(import_id.0)
            .fetch_one(&pool)
            .await
            .expect("count staged products");
    assert_eq!(staged_count, 0);

    // Numbers beyond Postgres jsonb's numeric range are rejected by the shared
    // raw-payload validator on both engines; boundary values are accepted.
    for raw in ["1e131072", "-1e131072", "1e-16384"] {
        let error = validate_raw_payload_text(raw)
            .expect_err("out-of-range numeric raw payload must be rejected");
        assert!(
            matches!(error, ImportError::Validation(_)),
            "expected ImportError::Validation for {raw}, got {error:?}"
        );
    }
    for raw in ["1e131071", "-1e131071", "1e-16383", r#"{"n":1.0}"#] {
        validate_raw_payload_text(raw)
            .unwrap_or_else(|error| panic!("{raw} should be accepted: {error}"));
    }
}
