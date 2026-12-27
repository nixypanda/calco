use super::*;
use crate::shared::amount::Amount;
use chrono::NaiveDate;
use sea_query::{Alias, Expr, ExprTrait, Query};
use sea_query_sqlx::SqlxBinder;
use serde_json::json;
use sqlx::sqlite::{SqliteConnectOptions, SqliteJournalMode, SqliteSynchronous};
use std::path::{Path, PathBuf};
use std::str::FromStr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use uuid::Uuid;

static TEMP_DB_COUNTER: AtomicU64 = AtomicU64::new(0);

struct TempDbFile {
    path: PathBuf,
}

impl TempDbFile {
    fn new(label: &str) -> Self {
        let id = TEMP_DB_COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "calco-sqlite-{}-{}-{}.db",
            std::process::id(),
            label,
            id
        ));
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", path.display()));
        }
        Self { path }
    }

    fn create(&self) {
        std::fs::File::create(&self.path).expect("create empty database file");
    }

    fn url(&self) -> String {
        format!("sqlite://{}", self.path.display())
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDbFile {
    fn drop(&mut self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.path.display()));
        }
    }
}

async fn memory_pool() -> DbPool {
    let options = SqliteConnectOptions::from_str("sqlite::memory:")
        .expect("parse in-memory sqlite url")
        .foreign_keys(true);
    DbPoolOptions::new()
        .max_connections(1)
        .connect_with(options)
        .await
        .expect("connect in-memory sqlite")
}

fn utc(secs: i64, nanos: u32) -> DateTime<Utc> {
    DateTime::from_timestamp(secs, nanos).expect("valid timestamp fixture")
}

#[tokio::test]
async fn timestamp_round_trip_via_sqlx() {
    let pool = memory_pool().await;
    sqlx::query("CREATE TABLE t (ts INTEGER NOT NULL) STRICT")
        .execute(&pool)
        .await
        .expect("create strict timestamp table");

    let dt = utc(1_780_000_000, 123_456_999);
    let ts = DbTimestamp::from_datetime(dt);
    assert_eq!(ts.timestamp_micros(), 1_780_000_000_123_456);
    sqlx::query("INSERT INTO t (ts) VALUES ($1)")
        .bind(ts)
        .execute(&pool)
        .await
        .expect("insert DbTimestamp");
    let (stored_type, stored_micros): (String, i64) =
        sqlx::query_as("SELECT typeof(ts), ts FROM t")
            .fetch_one(&pool)
            .await
            .expect("read stored timestamp");
    assert_eq!(stored_type, "integer");
    assert_eq!(stored_micros, ts.timestamp_micros());
    let decoded: DbTimestamp = sqlx::query_scalar("SELECT ts FROM t")
        .fetch_one(&pool)
        .await
        .expect("decode DbTimestamp");
    assert_eq!(decoded, ts);

    // Sub-microsecond input floors (including before 1970) before storage.
    let pre = DbTimestamp::from_datetime(DateTime::from_timestamp_nanos(-876_543_211));
    assert_eq!(pre.timestamp_micros(), -876_544);
    sqlx::query("INSERT INTO t (ts) VALUES ($1)")
        .bind(pre)
        .execute(&pool)
        .await
        .expect("insert pre-epoch DbTimestamp");
    let stored_pre: i64 = sqlx::query_scalar("SELECT ts FROM t WHERE ts < 0")
        .fetch_one(&pool)
        .await
        .expect("read pre-epoch timestamp");
    assert_eq!(stored_pre, -876_544);
    let decoded_pre: DbTimestamp = sqlx::query_scalar("SELECT ts FROM t WHERE ts < 0")
        .fetch_one(&pool)
        .await
        .expect("decode pre-epoch timestamp");
    assert_eq!(decoded_pre, pre);

    // Option Some/None preserves integer/NULL.
    sqlx::query("CREATE TABLE t_opt (ts INTEGER) STRICT")
        .execute(&pool)
        .await
        .expect("create nullable timestamp table");
    sqlx::query("INSERT INTO t_opt (ts) VALUES ($1)")
        .bind(Some(ts))
        .execute(&pool)
        .await
        .expect("insert Some(DbTimestamp)");
    sqlx::query("INSERT INTO t_opt (ts) VALUES ($1)")
        .bind(Option::<DbTimestamp>::None)
        .execute(&pool)
        .await
        .expect("insert None DbTimestamp");
    let rows: Vec<(String, Option<i64>)> =
        sqlx::query_as("SELECT typeof(ts), ts FROM t_opt ORDER BY rowid")
            .fetch_all(&pool)
            .await
            .expect("read option timestamps");
    assert_eq!(
        rows,
        vec![
            ("integer".to_owned(), Some(ts.timestamp_micros())),
            ("null".to_owned(), None),
        ]
    );
    let decoded_some: Option<DbTimestamp> =
        sqlx::query_scalar("SELECT ts FROM t_opt WHERE rowid = 1")
            .fetch_one(&pool)
            .await
            .expect("decode Some(DbTimestamp)");
    assert_eq!(decoded_some, Some(ts));
    let decoded_none: Option<DbTimestamp> =
        sqlx::query_scalar("SELECT ts FROM t_opt WHERE rowid = 2")
            .fetch_one(&pool)
            .await
            .expect("decode NULL timestamp");
    assert_eq!(decoded_none, None);
}

#[tokio::test]
async fn timestamp_sea_query_path_is_integer() {
    let pool = memory_pool().await;
    sqlx::query("CREATE TABLE t (id INTEGER PRIMARY KEY, ts INTEGER) STRICT")
        .execute(&pool)
        .await
        .expect("create strict timestamp table");

    let dt = utc(1_780_000_000, 123_456_999);
    let ts = DbTimestamp::from_datetime(dt);

    assert_eq!(Value::from(ts), Value::BigInt(Some(ts.timestamp_micros())));
    assert_eq!(<DbTimestamp as Nullable>::null(), Value::BigInt(None));
    assert_eq!(
        Value::from(Option::<DbTimestamp>::None),
        Value::BigInt(None)
    );
    assert_eq!(
        <DbTimestamp as ValueType>::try_from(Value::BigInt(Some(ts.timestamp_micros())))
            .expect("BigInt timestamp converts"),
        ts
    );
    assert!(<DbTimestamp as ValueType>::try_from(Value::BigInt(None)).is_err());
    assert!(<DbTimestamp as ValueType>::try_from(Value::ChronoDateTimeUtc(Some(dt))).is_err());
    assert!(<DbTimestamp as ValueType>::try_from(Value::Int(Some(1))).is_err());

    // Insert via the From<DbTimestamp> for Value path.
    let statement = Query::insert()
        .into_table(Alias::new("t"))
        .columns([Alias::new("id"), Alias::new("ts")])
        .values_panic([1i64.into(), ts.into()])
        .to_owned();
    let (sql, values) = statement.build_sqlx(QB);
    sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
        .execute(&pool)
        .await
        .expect("insert DbTimestamp via sea-query");

    // Insert via Expr::val.
    let statement = Query::insert()
        .into_table(Alias::new("t"))
        .columns([Alias::new("id"), Alias::new("ts")])
        .values_panic([2i64.into(), Expr::val(ts)])
        .to_owned();
    let (sql, values) = statement.build_sqlx(QB);
    sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
        .execute(&pool)
        .await
        .expect("insert Expr::val(DbTimestamp) via sea-query");

    // Insert explicit Option::<DbTimestamp>::None.
    let statement = Query::insert()
        .into_table(Alias::new("t"))
        .columns([Alias::new("id"), Alias::new("ts")])
        .values_panic([3i64.into(), Expr::val(Option::<DbTimestamp>::None)])
        .to_owned();
    let (sql, values) = statement.build_sqlx(QB);
    sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
        .execute(&pool)
        .await
        .expect("insert NULL DbTimestamp via sea-query");

    let rows: Vec<(i64, String, Option<i64>)> =
        sqlx::query_as("SELECT id, typeof(ts), ts FROM t ORDER BY id")
            .fetch_all(&pool)
            .await
            .expect("read sea-query timestamps");
    assert_eq!(
        rows,
        vec![
            (1, "integer".to_owned(), Some(ts.timestamp_micros())),
            (2, "integer".to_owned(), Some(ts.timestamp_micros())),
            (3, "null".to_owned(), None),
        ]
    );

    let decoded: DbTimestamp = sqlx::query_scalar("SELECT ts FROM t WHERE id = 1")
        .fetch_one(&pool)
        .await
        .expect("decode sea-query timestamp");
    assert_eq!(decoded, ts);
    let decoded_expr: DbTimestamp = sqlx::query_scalar("SELECT ts FROM t WHERE id = 2")
        .fetch_one(&pool)
        .await
        .expect("decode Expr::val timestamp");
    assert_eq!(decoded_expr, ts);
    let decoded_none: Option<DbTimestamp> = sqlx::query_scalar("SELECT ts FROM t WHERE id = 3")
        .fetch_one(&pool)
        .await
        .expect("decode NULL sea-query timestamp");
    assert_eq!(decoded_none, None);

    // Update path uses the same glue both ways.
    let statement = Query::update()
        .table(Alias::new("t"))
        .value(Alias::new("ts"), ts)
        .and_where(Expr::col(Alias::new("id")).eq(3i64))
        .to_owned();
    let (sql, values) = statement.build_sqlx(QB);
    sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
        .execute(&pool)
        .await
        .expect("update NULL timestamp via sea-query");
    let updated: DbTimestamp = sqlx::query_scalar("SELECT ts FROM t WHERE id = 3")
        .fetch_one(&pool)
        .await
        .expect("decode updated timestamp");
    assert_eq!(updated, ts);

    let statement = Query::update()
        .table(Alias::new("t"))
        .value(Alias::new("ts"), Option::<DbTimestamp>::None)
        .and_where(Expr::col(Alias::new("id")).eq(3i64))
        .to_owned();
    let (sql, values) = statement.build_sqlx(QB);
    sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
        .execute(&pool)
        .await
        .expect("update timestamp to NULL via sea-query");
    let updated_none: Option<DbTimestamp> = sqlx::query_scalar("SELECT ts FROM t WHERE id = 3")
        .fetch_one(&pool)
        .await
        .expect("decode updated NULL timestamp");
    assert_eq!(updated_none, None);
}

#[tokio::test]
async fn uuid_encodes_as_16_byte_blob() {
    let pool = memory_pool().await;
    sqlx::query(
        "CREATE TABLE t (\
             slot INTEGER PRIMARY KEY, \
             id BLOB NOT NULL CHECK (length(id) = 16), \
             opt_id BLOB CHECK (length(opt_id) = 16)\
         ) STRICT",
    )
    .execute(&pool)
    .await
    .expect("create strict uuid table");

    let id = Uuid::parse_str("0198c2e4-7a1b-7c3d-9e2f-112233445566").unwrap();
    let other = Uuid::parse_str("0198c2e4-0000-7000-8000-000000000002").unwrap();

    // sqlx Some / None.
    sqlx::query("INSERT INTO t (slot, id, opt_id) VALUES (1, $1, $2)")
        .bind(id)
        .bind(Some(other))
        .execute(&pool)
        .await
        .expect("insert sqlx Some(Uuid)");
    sqlx::query("INSERT INTO t (slot, id, opt_id) VALUES (2, $1, $2)")
        .bind(other)
        .bind(Option::<Uuid>::None)
        .execute(&pool)
        .await
        .expect("insert sqlx None Uuid");

    // sea-query Some / None via direct Value and Expr::val.
    let statement = Query::insert()
        .into_table(Alias::new("t"))
        .columns([Alias::new("slot"), Alias::new("id"), Alias::new("opt_id")])
        .values_panic([3i64.into(), id.into(), Some(other).into()])
        .to_owned();
    let (sql, values) = statement.build_sqlx(QB);
    sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
        .execute(&pool)
        .await
        .expect("insert sea-query Some(Uuid)");
    let statement = Query::insert()
        .into_table(Alias::new("t"))
        .columns([Alias::new("slot"), Alias::new("id"), Alias::new("opt_id")])
        .values_panic([
            4i64.into(),
            Expr::val(other),
            Expr::val(Option::<Uuid>::None),
        ])
        .to_owned();
    let (sql, values) = statement.build_sqlx(QB);
    sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
        .execute(&pool)
        .await
        .expect("insert sea-query None Uuid");

    let rows: Vec<(i64, String, i64, String)> =
        sqlx::query_as("SELECT slot, typeof(id), length(id), typeof(opt_id) FROM t ORDER BY slot")
            .fetch_all(&pool)
            .await
            .expect("read uuid storage types");
    assert_eq!(
        rows,
        vec![
            (1, "blob".to_owned(), 16, "blob".to_owned()),
            (2, "blob".to_owned(), 16, "null".to_owned()),
            (3, "blob".to_owned(), 16, "blob".to_owned()),
            (4, "blob".to_owned(), 16, "null".to_owned()),
        ]
    );

    for (slot, expected_id, expected_opt) in [
        (1, id, Some(other)),
        (2, other, None),
        (3, id, Some(other)),
        (4, other, None),
    ] {
        let raw_id: Vec<u8> = sqlx::query_scalar("SELECT id FROM t WHERE slot = $1")
            .bind(slot)
            .fetch_one(&pool)
            .await
            .expect("read raw uuid blob");
        assert_eq!(raw_id, expected_id.as_bytes());
        let decoded_id: Uuid = sqlx::query_scalar("SELECT id FROM t WHERE slot = $1")
            .bind(slot)
            .fetch_one(&pool)
            .await
            .expect("decode uuid");
        assert_eq!(decoded_id, expected_id);
        let decoded_opt: Option<Uuid> = sqlx::query_scalar("SELECT opt_id FROM t WHERE slot = $1")
            .bind(slot)
            .fetch_one(&pool)
            .await
            .expect("decode optional uuid");
        assert_eq!(decoded_opt, expected_opt);
        if let Some(expected) = expected_opt {
            let raw_opt: Vec<u8> = sqlx::query_scalar("SELECT opt_id FROM t WHERE slot = $1")
                .bind(slot)
                .fetch_one(&pool)
                .await
                .expect("read raw optional uuid blob");
            assert_eq!(raw_opt, expected.as_bytes());
        }
    }
}

#[tokio::test]
async fn json_text_and_date_round_trip() {
    let pool = memory_pool().await;
    sqlx::query(
        "CREATE TABLE documents (\
             id INTEGER PRIMARY KEY, \
             raw_payload TEXT CHECK (json_valid(raw_payload))\
         ) STRICT",
    )
    .execute(&pool)
    .await
    .expect("create strict json table");
    sqlx::query(
        "CREATE TABLE days (\
             log_date TEXT NOT NULL \
                 CHECK (log_date GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]')\
         ) STRICT",
    )
    .execute(&pool)
    .await
    .expect("create strict date table");

    let payload = json!({ "b": 1, "a": [true, "x"] });
    sqlx::query("INSERT INTO documents (id, raw_payload) VALUES (1, $1)")
        .bind(sqlx::types::Json(payload.clone()))
        .execute(&pool)
        .await
        .expect("insert Json payload");
    sqlx::query("INSERT INTO documents (id, raw_payload) VALUES (2, $1)")
        .bind(Some(sqlx::types::Json(json!({ "ok": true }))))
        .execute(&pool)
        .await
        .expect("insert Some(Json) payload");
    sqlx::query("INSERT INTO documents (id, raw_payload) VALUES (3, $1)")
        .bind(Option::<sqlx::types::Json<serde_json::Value>>::None)
        .execute(&pool)
        .await
        .expect("insert None Json payload");

    let (stored_type, valid, raw): (String, i64, String) = sqlx::query_as(
        "SELECT typeof(raw_payload), json_valid(raw_payload), raw_payload \
         FROM documents WHERE id = 1",
    )
    .fetch_one(&pool)
    .await
    .expect("read raw json text");
    assert_eq!(stored_type, "text");
    assert_eq!(valid, 1);
    // serde_json preserve_order is off: compact with sorted keys.
    assert_eq!(raw, r#"{"a":[true,"x"],"b":1}"#);

    let decoded: sqlx::types::Json<serde_json::Value> =
        sqlx::query_scalar("SELECT raw_payload FROM documents WHERE id = 1")
            .fetch_one(&pool)
            .await
            .expect("decode Json payload");
    assert_eq!(decoded.0, payload);
    let decoded_some: Option<sqlx::types::Json<serde_json::Value>> =
        sqlx::query_scalar("SELECT raw_payload FROM documents WHERE id = 2")
            .fetch_one(&pool)
            .await
            .expect("decode Some(Json) payload");
    assert_eq!(decoded_some.map(|json| json.0), Some(json!({ "ok": true })));
    let decoded_none: Option<sqlx::types::Json<serde_json::Value>> =
        sqlx::query_scalar("SELECT raw_payload FROM documents WHERE id = 3")
            .fetch_one(&pool)
            .await
            .expect("decode None Json payload");
    assert_eq!(decoded_none, None);
    let row_types: Vec<(i64, String)> =
        sqlx::query_as("SELECT id, typeof(raw_payload) FROM documents ORDER BY id")
            .fetch_all(&pool)
            .await
            .expect("read Json storage types");
    assert_eq!(
        row_types,
        vec![
            (1, "text".to_owned()),
            (2, "text".to_owned()),
            (3, "null".to_owned()),
        ]
    );

    // Production import rows use bare serde_json::Value directly; it must
    // round-trip through the same TEXT/JsonValue bridge.
    sqlx::query("INSERT INTO documents (id, raw_payload) VALUES (4, $1)")
        .bind(Some(json!({ "z": 1, "a": "ü" })))
        .execute(&pool)
        .await
        .expect("insert bare serde_json::Value");
    let raw_direct: String = sqlx::query_scalar("SELECT raw_payload FROM documents WHERE id = 4")
        .fetch_one(&pool)
        .await
        .expect("read bare json value");
    assert_eq!(raw_direct, r#"{"a":"ü","z":1}"#);
    let decoded_direct: Option<serde_json::Value> =
        sqlx::query_scalar("SELECT raw_payload FROM documents WHERE id = 4")
            .fetch_one(&pool)
            .await
            .expect("decode bare serde_json::Value");
    assert_eq!(decoded_direct, Some(json!({ "a": "ü", "z": 1 })));

    let inserted_dates = [
        NaiveDate::from_ymd_opt(2026, 1, 10).unwrap(),
        NaiveDate::from_ymd_opt(2025, 12, 31).unwrap(),
        NaiveDate::from_ymd_opt(2026, 1, 2).unwrap(),
    ];
    for date in inserted_dates {
        sqlx::query("INSERT INTO days (log_date) VALUES ($1)")
            .bind(date)
            .execute(&pool)
            .await
            .expect("insert NaiveDate");
    }
    let stored_dates: Vec<(String, String)> =
        sqlx::query_as("SELECT typeof(log_date), log_date FROM days ORDER BY log_date")
            .fetch_all(&pool)
            .await
            .expect("read stored dates");
    assert_eq!(
        stored_dates,
        vec![
            ("text".to_owned(), "2025-12-31".to_owned()),
            ("text".to_owned(), "2026-01-02".to_owned()),
            ("text".to_owned(), "2026-01-10".to_owned()),
        ]
    );
    let decoded_date: NaiveDate =
        sqlx::query_scalar("SELECT log_date FROM days WHERE log_date = $1")
            .bind(NaiveDate::from_ymd_opt(2026, 1, 10).unwrap())
            .fetch_one(&pool)
            .await
            .expect("decode NaiveDate");
    assert_eq!(decoded_date, NaiveDate::from_ymd_opt(2026, 1, 10).unwrap());
}

#[tokio::test]
async fn amount_real_round_trip() {
    let pool = memory_pool().await;
    sqlx::query("CREATE TABLE t (slot INTEGER PRIMARY KEY, amount REAL NOT NULL) STRICT")
        .execute(&pool)
        .await
        .expect("create strict amount table");
    sqlx::query("CREATE TABLE t_opt (slot INTEGER PRIMARY KEY, amount REAL) STRICT")
        .execute(&pool)
        .await
        .expect("create strict nullable amount table");

    let values = [0.0000003_f64, -2.5, Amount::MAX_ABS, 52.345, 0.0];
    for (slot, value) in values.iter().enumerate() {
        sqlx::query("INSERT INTO t (slot, amount) VALUES ($1, $2)")
            .bind(slot as i64)
            .bind(Amount::new(*value).expect("valid amount"))
            .execute(&pool)
            .await
            .expect("insert Amount");
    }
    for (slot, value) in values.iter().enumerate() {
        let (stored_type, stored): (String, Amount) =
            sqlx::query_as("SELECT typeof(amount), amount FROM t WHERE slot = $1")
                .bind(slot as i64)
                .fetch_one(&pool)
                .await
                .expect("read Amount");
        assert_eq!(stored_type, "real");
        assert_eq!(stored.as_f64().to_bits(), value.to_bits());
        let raw: f64 = sqlx::query_scalar("SELECT amount FROM t WHERE slot = $1")
            .bind(slot as i64)
            .fetch_one(&pool)
            .await
            .expect("read raw amount real");
        assert_eq!(raw.to_bits(), value.to_bits());
    }

    sqlx::query("INSERT INTO t_opt (slot, amount) VALUES (1, $1)")
        .bind(Some(Amount::new(-2.5).expect("valid amount")))
        .execute(&pool)
        .await
        .expect("insert Some(Amount)");
    sqlx::query("INSERT INTO t_opt (slot, amount) VALUES (2, $1)")
        .bind(Option::<Amount>::None)
        .execute(&pool)
        .await
        .expect("insert None Amount");
    let rows: Vec<(String, Option<Amount>)> =
        sqlx::query_as("SELECT typeof(amount), amount FROM t_opt ORDER BY slot")
            .fetch_all(&pool)
            .await
            .expect("read optional amounts");
    assert_eq!(rows[0].0, "real", "Some(Amount) must be stored as REAL");
    assert_eq!(rows[0].1, Some(Amount::new(-2.5).unwrap()));
    assert_eq!(rows[1], ("null".to_owned(), None));
    let decoded_none: Option<Amount> =
        sqlx::query_scalar("SELECT amount FROM t_opt WHERE slot = 2")
            .fetch_one(&pool)
            .await
            .expect("decode NULL amount");
    assert_eq!(decoded_none, None);
}

#[tokio::test]
async fn pool_options_apply_to_every_connection() {
    let temp = TempDbFile::new("pool-options");
    assert!(
        connect_pool(&temp.url()).await.is_err(),
        "a missing database file must fail startup"
    );
    assert!(
        !temp.path().exists(),
        "the pool must not create the database file"
    );
    temp.create();
    let pool = connect_pool(&temp.url())
        .await
        .expect("connect production sqlite pool");
    assert!(
        pool.options().get_max_connections() >= 5,
        "production pool must allow at least 5 connections"
    );

    let mut guards = Vec::new();
    for index in 0..5 {
        let conn = tokio::time::timeout(Duration::from_secs(5), pool.acquire())
            .await
            .unwrap_or_else(|_| panic!("timed out acquiring connection {index}"))
            .expect("acquire sqlite connection");
        guards.push(conn);
    }
    for (index, mut conn) in guards.into_iter().enumerate() {
        let foreign_keys: i64 = sqlx::query_scalar("PRAGMA foreign_keys")
            .fetch_one(&mut *conn)
            .await
            .expect("read foreign_keys pragma");
        assert_eq!(foreign_keys, 1, "connection {index}: foreign_keys");
        let journal_mode: String = sqlx::query_scalar("PRAGMA journal_mode")
            .fetch_one(&mut *conn)
            .await
            .expect("read journal_mode pragma");
        assert_eq!(
            journal_mode.to_ascii_lowercase(),
            "wal",
            "connection {index}: journal_mode"
        );
        let synchronous: i64 = sqlx::query_scalar("PRAGMA synchronous")
            .fetch_one(&mut *conn)
            .await
            .expect("read synchronous pragma");
        assert_eq!(synchronous, 1, "connection {index}: synchronous");
        let busy_timeout: i64 = sqlx::query_scalar("PRAGMA busy_timeout")
            .fetch_one(&mut *conn)
            .await
            .expect("read busy_timeout pragma");
        assert_eq!(busy_timeout, 5000, "connection {index}: busy_timeout");
    }
    drop(pool);
}

#[tokio::test]
async fn begin_write_is_begin_immediate() {
    let temp = TempDbFile::new("begin-write");
    temp.create();
    let pool = connect_pool(&temp.url())
        .await
        .expect("connect production sqlite pool");
    sqlx::query("CREATE TABLE t (v INTEGER NOT NULL) STRICT")
        .execute(&pool)
        .await
        .expect("create table");

    // B uses busy_timeout(0), so its BEGIN IMMEDIATE verdict is
    // immediate and deterministic: SQLITE_BUSY iff A already holds the
    // write lock, success iff A does not.
    let options = SqliteConnectOptions::from_str(&temp.url())
        .expect("parse sqlite url")
        .create_if_missing(true)
        .foreign_keys(true)
        .journal_mode(SqliteJournalMode::Wal)
        .synchronous(SqliteSynchronous::Normal)
        .busy_timeout(Duration::ZERO);
    let pool_b = DbPoolOptions::new()
        .max_connections(1)
        .connect_with(options)
        .await
        .expect("connect second sqlite pool");

    let tx_a = begin_write(&pool).await.expect("begin A");
    // A has not executed any statement: BEGIN IMMEDIATE must already hold
    // the write lock, so B's BEGIN fails with SQLITE_BUSY.
    let blocked = match begin_write(&pool_b).await {
        Ok(tx) => {
            let _ = tx.rollback().await;
            panic!(
                "second begin_write succeeded while the first held the write lock \
                 (BEGIN is not IMMEDIATE)"
            );
        }
        Err(error) => error,
    };
    let code = match &blocked {
        sqlx::Error::Database(database_error) => database_error.code(),
        _ => None,
    };
    assert!(
        code.as_deref().is_some_and(|code| code.starts_with('5')),
        "second begin_write should fail with SQLITE_BUSY while A holds the lock, got {blocked:?}"
    );

    tx_a.rollback().await.expect("rollback A");
    let tx_b = begin_write(&pool_b)
        .await
        .expect("B should begin after A rolled back");
    tx_b.rollback().await.expect("rollback B");
    drop(pool_b);
    drop(pool);
}

#[tokio::test]
async fn begin_read_snapshot_sees_stable_snapshot_under_wal() {
    let temp = TempDbFile::new("read-snapshot");
    temp.create();
    let pool = connect_pool(&temp.url())
        .await
        .expect("connect production sqlite pool");
    sqlx::query("CREATE TABLE t (v INTEGER NOT NULL) STRICT")
        .execute(&pool)
        .await
        .expect("create table");
    sqlx::query("INSERT INTO t (v) VALUES (1)")
        .execute(&pool)
        .await
        .expect("seed row");

    let mut reader = begin_read_snapshot(&pool).await.expect("begin reader");
    let before: Vec<i64> = sqlx::query_scalar("SELECT v FROM t ORDER BY v")
        .fetch_all(&mut *reader)
        .await
        .expect("reader initial read");
    assert_eq!(before, vec![1]);

    // WAL lets a writer proceed while the reader holds its snapshot.
    let mut writer = tokio::time::timeout(Duration::from_secs(2), begin_write(&pool))
        .await
        .expect("begin_write must not block on a read snapshot")
        .expect("begin writer");
    sqlx::query("INSERT INTO t (v) VALUES (2)")
        .execute(&mut *writer)
        .await
        .expect("writer insert");
    tokio::time::timeout(Duration::from_secs(2), writer.commit())
        .await
        .expect("writer commit timed out")
        .expect("commit writer");

    let during: Vec<i64> = sqlx::query_scalar("SELECT v FROM t ORDER BY v")
        .fetch_all(&mut *reader)
        .await
        .expect("reader re-read");
    assert_eq!(
        during,
        vec![1],
        "reader snapshot must not see the committed writer"
    );

    reader.commit().await.expect("commit reader");
    let after: Vec<i64> = sqlx::query_scalar("SELECT v FROM t ORDER BY v")
        .fetch_all(&pool)
        .await
        .expect("read after snapshot commits");
    assert_eq!(after, vec![1, 2]);
    drop(pool);
}

async fn execute_built(
    pool: &DbPool,
    label: &str,
    (sql, values): (String, sea_query_sqlx::SqlxValues),
) -> u64 {
    let result = tokio::time::timeout(
        Duration::from_secs(15),
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values).execute(pool),
    )
    .await
    .unwrap_or_else(|_| panic!("{label}: timed out"))
    .unwrap_or_else(|error| panic!("{label}: statement failed (variable limit?): {error}"));
    result.rows_affected()
}

async fn assert_bind_budget(pool: &DbPool, label: &str, binds: usize) {
    assert!(binds > 0, "{label}: bind budget must be non-zero");
    let mut query = DbQueryBuilder::new("INSERT INTO budget_probe (v) ");
    query.push_values(0..binds, |mut row, value| {
        row.push_bind(value as i64);
    });
    let result = tokio::time::timeout(Duration::from_secs(15), query.build().execute(pool))
        .await
        .unwrap_or_else(|_| panic!("{label}: {binds}-bind probe timed out"))
        .unwrap_or_else(|error| {
            panic!("{label}: {binds}-bind statement failed (variable limit?): {error}")
        });
    assert_eq!(
        result.rows_affected(),
        binds as u64,
        "{label}: probe insert row count"
    );
}

#[tokio::test]
async fn upsert_bind_budget_fits_sqlite_variable_limit() {
    use crate::catalog::domain::{
        Barcode, Brand, ExternalProductId, ExternalSource, Product, ProductId, ProductName,
        ProductOrigin, ProductVisibility, UnitCode,
    };
    use crate::catalog::infra::db::product::children::{
        ProductNutrientInsertRow, ProductServingInsertRow,
        product_nutrient_delete_by_product_ids_statement, product_nutrients_insert_statement,
        product_serving_delete_by_product_ids_statement, product_servings_insert_statement,
    };
    use crate::catalog::infra::db::product::statements::{
        product_categories_insert_statement, product_categories_load_by_product_ids_statement,
        product_insert_external_statement, product_resolve_external_ids_statement,
        product_update_updated_at_by_ids_statement,
    };
    use crate::catalog::infra::db::product::{
        CATEGORY_CHANGED_UPDATE_BATCH_SIZE, CATEGORY_DELETE_BATCH, CATEGORY_INSERT_BATCH,
        CATEGORY_PAIR_BATCH, PRODUCT_LOAD_BATCH_SIZE, PRODUCT_NUTRIENT_INSERT_BATCH_SIZE,
        PRODUCT_SERVING_INSERT_BATCH_SIZE, PRODUCT_UPSERT_CHUNK_SIZE,
    };

    let pool = memory_pool().await;
    sqlx::query(
        "CREATE TABLE products (\
             id BLOB NOT NULL, source TEXT NOT NULL, source_id TEXT NOT NULL, \
             user_id BLOB, visibility TEXT NOT NULL, barcode TEXT, name TEXT NOT NULL, \
             brand TEXT, default_quantity REAL, default_unit TEXT, \
             created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, \
             UNIQUE (source, source_id)\
         ) STRICT",
    )
    .execute(&pool)
    .await
    .expect("create products bind budget table");
    sqlx::query(
        "CREATE TABLE product_nutrients (\
             product_id BLOB NOT NULL, nutrient_id BLOB NOT NULL, \
             amount_per_100g REAL NOT NULL, source TEXT, confidence TEXT, \
             created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL\
         ) STRICT",
    )
    .execute(&pool)
    .await
    .expect("create product_nutrients bind budget table");
    sqlx::query(
        "CREATE TABLE product_servings (\
             id BLOB NOT NULL PRIMARY KEY, product_id BLOB NOT NULL, unit TEXT NOT NULL, \
             grams_per_unit REAL NOT NULL, position INTEGER NOT NULL, \
             created_at INTEGER NOT NULL\
         ) STRICT",
    )
    .execute(&pool)
    .await
    .expect("create product_servings bind budget table");
    sqlx::query(
        "CREATE TABLE product_categories (\
             product_id BLOB NOT NULL, category TEXT NOT NULL, \
             PRIMARY KEY (product_id, category)\
         ) STRICT",
    )
    .execute(&pool)
    .await
    .expect("create product_categories bind budget table");
    sqlx::query("CREATE TABLE budget_probe (v INTEGER NOT NULL) STRICT")
        .execute(&pool)
        .await
        .expect("create bind budget probe table");

    let now = utc(1_780_000_000, 0);
    let products: Vec<Product> = (0..PRODUCT_UPSERT_CHUNK_SIZE)
        .map(|index| Product {
            id: ProductId(Uuid::from_u128(index as u128 + 1)),
            origin: ProductOrigin::External {
                source: ExternalSource::Off,
                source_id: ExternalProductId::new(format!("budget-{index}"))
                    .expect("valid budget source id"),
                barcode: Some(Barcode(format!("budget-barcode-{index}"))),
            },
            visibility: ProductVisibility::Global,
            name: ProductName::new(&format!("Budget Product {index}"))
                .expect("valid budget product name"),
            brand: Some(Brand(format!("Budget Brand {index}"))),
            categories: Vec::new(),
            default_quantity: Some(Amount::ONE),
            default_unit: Some(UnitCode("g".into())),
            nutrients: Vec::new(),
            servings: Vec::new(),
            source_url: None,
            created_at: now,
            updated_at: now,
        })
        .collect();
    let product_refs: Vec<&Product> = products.iter().collect();

    // Real external-product insert and resolve builders at one chunk.
    let (sql, values) = product_insert_external_statement(&product_refs).build_sqlx(QB);
    let inserted = execute_built(&pool, "external product insert batch", (sql, values)).await;
    assert_eq!(inserted, PRODUCT_UPSERT_CHUNK_SIZE as u64);
    let (sql, values) = product_resolve_external_ids_statement(&product_refs).build_sqlx(QB);
    let rows = tokio::time::timeout(
        Duration::from_secs(15),
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values).fetch_all(&pool),
    )
    .await
    .expect("resolve external ids batch timed out")
    .expect("resolve external ids batch failed (variable limit?)");
    assert_eq!(rows.len(), PRODUCT_UPSERT_CHUNK_SIZE);

    // Real child-table delete builders over one PRODUCT_LOAD_BATCH_SIZE chunk.
    let delete_ids: Vec<Uuid> = (0..PRODUCT_LOAD_BATCH_SIZE)
        .map(|index| Uuid::from_u128(2_000_000 + index as u128))
        .collect();
    let (sql, values) =
        product_nutrient_delete_by_product_ids_statement(&delete_ids).build_sqlx(QB);
    assert_eq!(
        execute_built(&pool, "nutrient delete by product ids batch", (sql, values)).await,
        0
    );
    let (sql, values) = product_serving_delete_by_product_ids_statement(&delete_ids).build_sqlx(QB);
    assert_eq!(
        execute_built(&pool, "serving delete by product ids batch", (sql, values)).await,
        0
    );

    // Real child-table insert builders at one batch each.
    let nutrient_rows: Vec<ProductNutrientInsertRow> = (0..PRODUCT_NUTRIENT_INSERT_BATCH_SIZE)
        .map(|index| ProductNutrientInsertRow {
            product_id: delete_ids[0],
            nutrient_id: Uuid::from_u128(3_000_000 + index as u128),
            amount: Amount::ONE,
            source: Some("OFF".into()),
            confidence: Some("approved".into()),
            created_at: DbTimestamp::from_datetime(now),
            updated_at: DbTimestamp::from_datetime(now),
        })
        .collect();
    let (sql, values) = product_nutrients_insert_statement(&nutrient_rows).build_sqlx(QB);
    assert_eq!(
        execute_built(&pool, "nutrient insert batch", (sql, values)).await,
        PRODUCT_NUTRIENT_INSERT_BATCH_SIZE as u64
    );

    let serving_rows: Vec<ProductServingInsertRow> = (0..PRODUCT_SERVING_INSERT_BATCH_SIZE)
        .map(|index| ProductServingInsertRow {
            id: Uuid::from_u128(4_000_000 + index as u128),
            product_id: delete_ids[0],
            unit: "g".into(),
            grams_per_unit: Amount::ONE,
            position: <i32 as TryFrom<usize>>::try_from(index).expect("position fits i32"),
            created_at: DbTimestamp::from_datetime(now),
        })
        .collect();
    let (sql, values) = product_servings_insert_statement(&serving_rows).build_sqlx(QB);
    assert_eq!(
        execute_built(&pool, "serving insert batch", (sql, values)).await,
        PRODUCT_SERVING_INSERT_BATCH_SIZE as u64
    );

    // Real category insert/load/update builders at their batch sizes.
    let category_product_id = Uuid::from_u128(5_000_000);
    let categories: Vec<String> = (0..CATEGORY_INSERT_BATCH)
        .map(|index| format!("budget-category-{index}"))
        .collect();
    let (sql, values) =
        product_categories_insert_statement(category_product_id, &categories).build_sqlx(QB);
    assert_eq!(
        execute_built(&pool, "category insert batch", (sql, values)).await,
        CATEGORY_INSERT_BATCH as u64
    );
    let category_ids: Vec<Uuid> = (0..PRODUCT_LOAD_BATCH_SIZE)
        .map(|index| Uuid::from_u128(6_000_000 + index as u128))
        .collect();
    let (sql, values) =
        product_categories_load_by_product_ids_statement(&category_ids).build_sqlx(QB);
    let loaded = tokio::time::timeout(
        Duration::from_secs(15),
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values).fetch_all(&pool),
    )
    .await
    .expect("category load batch timed out")
    .expect("category load batch failed (variable limit?)");
    assert!(loaded.is_empty());
    let update_ids: Vec<Uuid> = (0..CATEGORY_CHANGED_UPDATE_BATCH_SIZE)
        .map(|index| Uuid::from_u128(7_000_000 + index as u128))
        .collect();
    let (sql, values) =
        product_update_updated_at_by_ids_statement(update_ids, DbTimestamp::from_datetime(now))
            .build_sqlx(QB);
    assert_eq!(
        execute_built(&pool, "category changed update batch", (sql, values)).await,
        0
    );

    // Inline raw QueryBuilder/CTE paths have no standalone builder; probe
    // their exact bind counts from the same chunk constants.
    assert_bind_budget(
        &pool,
        "raw upsert scalar update CTE batch",
        PRODUCT_UPSERT_CHUNK_SIZE * 10,
    )
    .await;
    assert_bind_budget(
        &pool,
        "raw category pair insert batch",
        CATEGORY_PAIR_BATCH * 2,
    )
    .await;
    assert_bind_budget(
        &pool,
        "raw category delete batch",
        CATEGORY_DELETE_BATCH + 1,
    )
    .await;
    drop(pool);
}

#[tokio::test]
async fn sqlite_supports_required_syntax() {
    let pool = memory_pool().await;
    let version: String = sqlx::query_scalar("SELECT sqlite_version()")
        .fetch_one(&pool)
        .await
        .expect("read sqlite_version()");
    let parts: Vec<u32> = version
        .split('.')
        .map(|part| part.parse().expect("numeric sqlite version component"))
        .collect();
    assert!(parts.len() >= 2, "unexpected sqlite version {version}");
    let parsed = (parts[0], parts[1], *parts.get(2).unwrap_or(&0));
    assert!(
        parsed >= (3, 39, 0),
        "SQLite {version} is too old: need >= 3.39 for IS DISTINCT FROM, \
         RETURNING, and partial ON CONFLICT targets"
    );

    // Smoke the portable SQL forms the repositories rely on.
    let distinct: i64 = sqlx::query_scalar("SELECT 1 IS DISTINCT FROM 2")
        .fetch_one(&pool)
        .await
        .expect("IS DISTINCT FROM");
    assert_eq!(distinct, 1);
    sqlx::query("CREATE TABLE probe (id INTEGER PRIMARY KEY, key TEXT, value INTEGER) STRICT")
        .execute(&pool)
        .await
        .expect("create probe table");
    sqlx::query("CREATE UNIQUE INDEX probe_key_idx ON probe (key) WHERE key IS NOT NULL")
        .execute(&pool)
        .await
        .expect("create partial unique index");
    let first: Option<i64> = sqlx::query_scalar(
        "INSERT INTO probe (id, key, value) VALUES (1, 'a', 1) \
         ON CONFLICT (key) WHERE key IS NOT NULL DO NOTHING RETURNING id",
    )
    .fetch_optional(&pool)
    .await
    .expect("partial ON CONFLICT RETURNING insert");
    assert_eq!(first, Some(1));
    let duplicate: Option<i64> = sqlx::query_scalar(
        "INSERT INTO probe (id, key, value) VALUES (2, 'a', 1) \
         ON CONFLICT (key) WHERE key IS NOT NULL DO NOTHING RETURNING id",
    )
    .fetch_optional(&pool)
    .await
    .expect("partial ON CONFLICT DO NOTHING insert");
    assert_eq!(duplicate, None);
    sqlx::query(
        "INSERT INTO probe (id, key, value) VALUES (2, 'a', 5) \
         ON CONFLICT (key) WHERE key IS NOT NULL DO UPDATE SET value = EXCLUDED.value",
    )
    .execute(&pool)
    .await
    .expect("partial ON CONFLICT DO UPDATE with EXCLUDED");
    let value: i64 = sqlx::query_scalar("SELECT value FROM probe WHERE key = 'a'")
        .fetch_one(&pool)
        .await
        .expect("read upserted probe row");
    assert_eq!(value, 5);
    drop(pool);
}
