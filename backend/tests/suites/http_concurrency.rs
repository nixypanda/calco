//! Concurrency proofs over the real HTTP router and database pool.
//!
//! On Postgres these run against the `#[sqlx::test]` injected pool. On SQLite
//! they use the production `connect_pool` options on a unique temp file (WAL,
//! NORMAL, 5s busy timeout, max_connections=5) because the `#[sqlx::test]`
//! SQLite pool intentionally uses sqlx defaults (DELETE journal mode).

use crate::common::*;
use axum::Router;
use axum::http::{Method, StatusCode};
use calco_backend::db::{DbPool, DbTimestamp};
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::Barrier;
use tokio::task::JoinSet;
use uuid::Uuid;

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
struct TempDbFile {
    path: std::path::PathBuf,
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
impl TempDbFile {
    fn new(label: &str) -> Self {
        use std::sync::atomic::{AtomicU64, Ordering};
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let id = COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "calco-http-concurrency-{}-{}-{}.db",
            std::process::id(),
            label,
            id
        ));
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", path.display()));
        }
        Self { path }
    }

    fn url(&self) -> String {
        format!("sqlite://{}", self.path.display())
    }
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
impl Drop for TempDbFile {
    fn drop(&mut self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.path.display()));
        }
    }
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
async fn setup_sqlite(label: &str) -> (TempDbFile, DbPool, Router) {
    let file = TempDbFile::new(label);
    let pool = calco_backend::db::connect_pool(&file.url())
        .await
        .expect("connect production sqlite pool");
    sqlx::migrate!("migrations/sqlite")
        .run(&pool)
        .await
        .expect("migrate sqlite file database");
    let router = app(pool.clone()).await;
    (file, pool, router)
}

async fn create_product_via_http(router: &Router, user: &str, name: &str) -> String {
    let payload = json!({
        "name": name,
        "brand": "ConcurrencyCo",
        "categories": ["concurrency"],
        "default_quantity": 1,
        "default_unit": "g",
        "nutrients": [
            { "code": "ENERGY_KCAL", "amount_per_100g": 100 },
            { "code": "PROTEIN_G", "amount_per_100g": 5 },
            { "code": "CARBS_G", "amount_per_100g": 10 },
            { "code": "FAT_G", "amount_per_100g": 2 }
        ],
        "servings": [{ "unit": "serving", "grams_per_unit": 100 }]
    });
    let created: Value = post_json(
        router,
        "/api/foods/custom",
        user,
        &payload,
        StatusCode::CREATED,
    )
    .await;
    created["id"]
        .as_str()
        .expect("created product id")
        .to_owned()
}

async fn concurrent_keyed_log_writes_body(router: Router, pool: DbPool) {
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product_id = create_product_via_http(&router, &user, "Keyed Race Product").await;

    // Same key, same payload: exactly one CREATED, all others replay with OK.
    const SAME_KEY_TASKS: usize = 8;
    let barrier = Arc::new(Barrier::new(SAME_KEY_TASKS));
    let mut set = JoinSet::new();
    for _ in 0..SAME_KEY_TASKS {
        let router = router.clone();
        let user = user.clone();
        let barrier = barrier.clone();
        let payload = json!({
            "log_date": "2026-06-01",
            "meal_slot": "breakfast",
            "device_timezone": "UTC",
            "item": { "type": "product", "id": product_id },
            "quantity": { "amount": 100, "unit": "g" },
            "notes": "same-key race",
            "idempotency_key": "concurrency-same-key"
        });
        set.spawn(async move {
            barrier.wait().await;
            let request = json_request(Method::POST, "/api/logs", Some(&user), &payload);
            let (status, _headers, bytes) = send(&router, request).await;
            (status, bytes)
        });
    }

    let mut created = 0;
    let mut replayed = 0;
    let mut ids = std::collections::HashSet::new();
    while let Some(result) = set.join_next().await {
        let (status, bytes) = result.expect("same-key request task panicked");
        let body = String::from_utf8_lossy(&bytes);
        assert!(
            !body.contains("SQLITE_BUSY") && !body.contains("database is locked"),
            "SQLite lock error leaked: {body}"
        );
        assert!(
            status.is_success(),
            "unexpected same-key status {status}: {body}"
        );
        let parsed: Value = parse_json(&bytes);
        ids.insert(parsed["id"].as_str().expect("log id").to_owned());
        match status {
            StatusCode::CREATED => created += 1,
            StatusCode::OK => replayed += 1,
            other => panic!("unexpected same-key status {other}: {body}"),
        }
    }
    assert_eq!(created, 1, "exactly one request must create the log");
    assert_eq!(replayed, SAME_KEY_TASKS - 1);
    assert_eq!(ids.len(), 1, "replays must return the same log id");
    let same_key_rows: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM food_logs WHERE idempotency_key = 'concurrency-same-key'",
    )
    .fetch_one(&pool)
    .await
    .expect("count same-key rows");
    assert_eq!(same_key_rows, 1);

    // Conflicting payload race: one CREATED and one CONFLICT (409), one row.
    let barrier = Arc::new(Barrier::new(2));
    let mut contenders = JoinSet::new();
    for (amount, notes) in [(100, "conflict-a"), (200, "conflict-b")] {
        let router = router.clone();
        let user = user.clone();
        let barrier = barrier.clone();
        let product_id = product_id.clone();
        contenders.spawn(async move {
            let payload = json!({
                "log_date": "2026-06-02",
                "meal_slot": "lunch",
                "device_timezone": "UTC",
                "item": { "type": "product", "id": product_id },
                "quantity": { "amount": amount, "unit": "g" },
                "notes": notes,
                "idempotency_key": "concurrency-conflict-key"
            });
            barrier.wait().await;
            let request = json_request(Method::POST, "/api/logs", Some(&user), &payload);
            let (status, _headers, bytes) = send(&router, request).await;
            (status, bytes)
        });
    }
    let mut statuses = Vec::new();
    while let Some(result) = contenders.join_next().await {
        let (status, bytes) = result.expect("conflict request task panicked");
        let body = String::from_utf8_lossy(&bytes);
        assert!(
            !body.contains("SQLITE_BUSY") && !body.contains("database is locked"),
            "SQLite lock error leaked: {body}"
        );
        assert!(
            status == StatusCode::CREATED || status == StatusCode::CONFLICT,
            "unexpected conflict status {status}: {body}"
        );
        if status == StatusCode::CONFLICT {
            let parsed: Value = parse_json(&bytes);
            assert_eq!(parsed["error"]["code"], "conflict");
        }
        statuses.push(status);
    }
    statuses.sort();
    assert_eq!(statuses, [StatusCode::CREATED, StatusCode::CONFLICT]);
    let conflict_rows: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM food_logs WHERE idempotency_key = 'concurrency-conflict-key'",
    )
    .fetch_one(&pool)
    .await
    .expect("count conflict-key rows");
    assert_eq!(conflict_rows, 1);
}

async fn concurrent_distinct_writes_body(router: Router, pool: DbPool) {
    let (admin, user) = bootstrap_and_user(&router).await;
    let log_product_id = create_product_via_http(&router, &user, "Distinct Writes Product").await;

    let created_import: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created_import["id"].as_str().expect("import id").to_owned();

    const PER_KIND: usize = 5;
    let total_tasks = PER_KIND * 4;
    let barrier = Arc::new(Barrier::new(total_tasks));
    let mut set = JoinSet::new();

    for index in 0..PER_KIND {
        // Custom food write.
        {
            let router = router.clone();
            let user = user.clone();
            let barrier = barrier.clone();
            set.spawn(async move {
                let payload = json!({
                    "name": format!("Concurrent Food {index}"),
                    "brand": "ConcurrencyCo",
                    "categories": ["concurrency"],
                    "default_quantity": 1,
                    "default_unit": "g",
                    "nutrients": [
                        { "code": "ENERGY_KCAL", "amount_per_100g": 100 + index },
                        { "code": "PROTEIN_G", "amount_per_100g": 5 },
                        { "code": "CARBS_G", "amount_per_100g": 10 },
                        { "code": "FAT_G", "amount_per_100g": 2 }
                    ],
                    "servings": [{ "unit": "serving", "grams_per_unit": 100 }]
                });
                barrier.wait().await;
                let request =
                    json_request(Method::POST, "/api/foods/custom", Some(&user), &payload);
                let (status, _headers, bytes) = send(&router, request).await;
                ("custom_food", status, bytes)
            });
        }
        // Food log write.
        {
            let router = router.clone();
            let user = user.clone();
            let barrier = barrier.clone();
            let log_product_id = log_product_id.clone();
            set.spawn(async move {
                let payload = json!({
                    "log_date": "2026-06-03",
                    "meal_slot": "snack",
                    "device_timezone": "UTC",
                    "item": { "type": "product", "id": log_product_id },
                    "quantity": { "amount": 100 + index, "unit": "g" },
                    "notes": format!("concurrent log {index}")
                });
                barrier.wait().await;
                let request = json_request(Method::POST, "/api/logs", Some(&user), &payload);
                let (status, _headers, bytes) = send(&router, request).await;
                ("food_log", status, bytes)
            });
        }
        // Import stage foods write on the same import job.
        {
            let router = router.clone();
            let admin = admin.clone();
            let barrier = barrier.clone();
            let import_id = import_id.clone();
            set.spawn(async move {
                let payload = json!({
                    "rows": [{
                        "row_number": index + 1,
                        "source": "OFF",
                        "source_id": format!("concurrent-import-{index}"),
                        "name": format!("Concurrent Imported {index}"),
                        "categories": ["concurrency"]
                    }]
                });
                barrier.wait().await;
                let request = json_request(
                    Method::POST,
                    &format!("/api/imports/{import_id}/foods"),
                    Some(&admin),
                    &payload,
                );
                let (status, _headers, bytes) = send(&router, request).await;
                ("import_food", status, bytes)
            });
        }
        // Import stage nutrients write on the same import job.
        {
            let router = router.clone();
            let admin = admin.clone();
            let barrier = barrier.clone();
            let import_id = import_id.clone();
            set.spawn(async move {
                let payload = json!({
                    "rows": [{
                        "row_number": index + 1,
                        "source": "OFF",
                        "source_id": format!("concurrent-import-{index}"),
                        "nutrient_code": "ENERGY_KCAL",
                        "amount_per_100g": 100 + index
                    }]
                });
                barrier.wait().await;
                let request = json_request(
                    Method::POST,
                    &format!("/api/imports/{import_id}/nutrients"),
                    Some(&admin),
                    &payload,
                );
                let (status, _headers, bytes) = send(&router, request).await;
                ("import_nutrient", status, bytes)
            });
        }
    }

    let mut counts = std::collections::BTreeMap::new();
    while let Some(result) = set.join_next().await {
        let (kind, status, bytes) = result.expect("distinct-write task panicked");
        let body = String::from_utf8_lossy(&bytes);
        assert!(
            !body.contains("SQLITE_BUSY") && !body.contains("database is locked"),
            "SQLite lock error leaked in {kind}: {body}"
        );
        let expected = match kind {
            "custom_food" | "food_log" => StatusCode::CREATED,
            _ => StatusCode::OK,
        };
        assert_eq!(status, expected, "{kind} failed: {body}");
        if kind.starts_with("import_") {
            let parsed: Value = parse_json(&bytes);
            assert_eq!(parsed["accepted"], 1, "{kind} body: {body}");
            assert_eq!(parsed["rejected"], 0, "{kind} body: {body}");
        }
        *counts.entry(kind).or_insert(0usize) += 1;
    }
    for kind in ["custom_food", "food_log", "import_food", "import_nutrient"] {
        assert_eq!(counts.get(kind), Some(&PER_KIND), "missing {kind}");
    }

    let committed: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(committed["status"], "committed");
    assert_eq!(committed["products_created"], PER_KIND as i64);
    assert_eq!(committed["nutrients_written"], PER_KIND as i64);

    let custom_names: Vec<String> =
        sqlx::query_scalar("SELECT name FROM products WHERE source = 'USER'")
            .fetch_all(&pool)
            .await
            .expect("load user product names");
    let concurrent_food_count = custom_names
        .iter()
        .filter(|name| name.starts_with("Concurrent Food "))
        .count();
    assert_eq!(
        concurrent_food_count, PER_KIND,
        "every concurrent custom food must persist: {custom_names:?}"
    );

    let log_count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM food_logs")
        .fetch_one(&pool)
        .await
        .expect("count food logs");
    assert_eq!(log_count, PER_KIND as i64);

    let staged_food_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM staging_products WHERE import_id = $1")
            .bind(Uuid::parse_str(&import_id).expect("import id uuid"))
            .fetch_one(&pool)
            .await
            .expect("count staged foods");
    assert_eq!(staged_food_count, PER_KIND as i64);
    let staged_nutrient_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM staging_product_nutrients WHERE import_id = $1")
            .bind(Uuid::parse_str(&import_id).expect("import id uuid"))
            .fetch_one(&pool)
            .await
            .expect("count staged nutrients");
    assert_eq!(staged_nutrient_count, PER_KIND as i64);
    let import_error_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM import_errors WHERE import_id = $1")
            .bind(Uuid::parse_str(&import_id).expect("import id uuid"))
            .fetch_one(&pool)
            .await
            .expect("count import errors");
    assert_eq!(import_error_count, 0);

    let imported_source_ids: Vec<String> = sqlx::query_scalar(
        "SELECT source_id FROM products WHERE source = 'OFF' ORDER BY source_id",
    )
    .fetch_all(&pool)
    .await
    .expect("load imported products");
    assert_eq!(
        imported_source_ids,
        (0..PER_KIND)
            .map(|index| format!("concurrent-import-{index}"))
            .collect::<Vec<_>>()
    );
}

async fn concurrent_reads_succeed_while_writer_holds_lock_body(router: Router, pool: DbPool) {
    let (_admin, user) = bootstrap_and_user(&router).await;
    let product_id = create_product_via_http(&router, &user, "Lock Reader Product").await;
    let product_uuid = Uuid::parse_str(&product_id).expect("product id uuid");

    let before: Value = get_json(&router, &format!("/api/foods/{product_id}"), &user).await;
    assert_eq!(before["name"], "Lock Reader Product");

    let mut writer = calco_backend::db::begin_write(&pool)
        .await
        .expect("begin write transaction");
    sqlx::query("UPDATE products SET name = $1, updated_at = $2 WHERE id = $3")
        .bind("Lock Writer Updated")
        .bind(DbTimestamp::now())
        .bind(product_uuid)
        .execute(&mut *writer)
        .await
        .expect("same write transaction updates the product");

    // The writer lock is still held. A read through the real router must
    // complete promptly under WAL/MVCC and must see the previous committed row.
    let read_router = router.clone();
    let read_user = user.clone();
    let read_uri = format!("/api/foods/{product_id}");
    let (status, body) = tokio::time::timeout(Duration::from_secs(2), async move {
        let request = empty_request(Method::GET, &read_uri, Some(&read_user));
        let (status, _headers, bytes) = send(&read_router, request).await;
        (status, parse_json::<Value>(&bytes))
    })
    .await
    .expect("GET must not block on the held write transaction");
    assert_eq!(status, StatusCode::OK, "body: {body}");
    assert_eq!(
        body["name"], "Lock Reader Product",
        "uncommitted writer update must stay invisible to the reader"
    );

    writer.commit().await.expect("commit writer transaction");
    let after: Value = get_json(&router, &format!("/api/foods/{product_id}"), &user).await;
    assert_eq!(
        after["name"], "Lock Writer Updated",
        "committed writer update must become visible"
    );
}

// sqlx::test 0.9.1 has no runtime-flavor option: its generated #[test] calls
// sqlx_core::rt::test_block_on, which builds a current-thread Tokio runtime
// (sqlx-macros-core test_attr.rs). The barrier + JoinSet still interleave the
// concurrent DB awaits on that runtime; the production-pool SQLite tests below
// explicitly use `#[tokio::test(flavor = "multi_thread", worker_threads = 4)]`.
#[cfg(feature = "engine-postgres")]
#[sqlx::test(migrations = "migrations/postgres")]
async fn concurrent_http_keyed_log_writes_serialize_without_busy_errors(pool: DbPool) {
    let router = app(pool.clone()).await;
    concurrent_keyed_log_writes_body(router, pool).await;
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_http_keyed_log_writes_serialize_without_busy_errors() {
    let (file, pool, router) = setup_sqlite("keyed").await;
    concurrent_keyed_log_writes_body(router, pool.clone()).await;
    pool.close().await;
    drop(file);
}

#[cfg(feature = "engine-postgres")]
#[sqlx::test(migrations = "migrations/postgres")]
async fn concurrent_http_distinct_writes_all_persist(pool: DbPool) {
    let router = app(pool.clone()).await;
    concurrent_distinct_writes_body(router, pool).await;
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_http_distinct_writes_all_persist() {
    let (file, pool, router) = setup_sqlite("distinct").await;
    concurrent_distinct_writes_body(router, pool.clone()).await;
    pool.close().await;
    drop(file);
}

#[cfg(feature = "engine-postgres")]
#[sqlx::test(migrations = "migrations/postgres")]
async fn concurrent_http_reads_succeed_while_writer_holds_lock(pool: DbPool) {
    let router = app(pool.clone()).await;
    concurrent_reads_succeed_while_writer_holds_lock_body(router, pool).await;
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_http_reads_succeed_while_writer_holds_lock() {
    let (file, pool, router) = setup_sqlite("reads").await;
    concurrent_reads_succeed_while_writer_holds_lock_body(router, pool.clone()).await;
    pool.close().await;
    drop(file);
}
