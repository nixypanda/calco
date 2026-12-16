//! Engine aliases and the portable timestamp type.
//!
//! Everything outside this module talks to the database through these
//! aliases, so the engine switch (Part 2) is an alias flip here plus fixing
//! whatever no longer compiles. On the current engine `DbTimestamp` is a
//! pass-through to `timestamptz`; on SQLite it will encode as integer
//! microseconds since epoch.
//!
//! Part 2 warning: switching only the sqlx `Encode`/`Decode`/`Type` impls
//! below is NOT enough. The sea-query glue further down
//! (`From<DbTimestamp> for Value`, `Nullable`, `ValueType`) currently maps
//! onto the sea-query datetime value variant, which the Postgres binder
//! encodes as a native timestamp, bypassing the sqlx impls entirely. On
//! SQLite those impls must instead produce an integer-microseconds value
//! so sea-query-bound timestamps are stored as INTEGER µs too; the sea
//! path test in this module is the regression guard for that flip.

use chrono::{DateTime, Utc};
use sea_query::{ArrayType, ColumnType, Nullable, Value, ValueType, ValueTypeErr};
use sqlx::decode::Decode;
use sqlx::encode::{Encode, IsNull};
use sqlx::error::BoxDynError;
#[cfg(feature = "engine-postgres")]
use sqlx::postgres::{PgArgumentBuffer, PgTypeInfo, PgValueRef};
use sqlx::types::Type;

#[cfg(feature = "engine-postgres")]
pub type Db = sqlx::Postgres;
#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
pub type Db = sqlx::Sqlite;
pub type DbPool = sqlx::Pool<Db>;
#[cfg(feature = "engine-postgres")]
pub type DbRow = sqlx::postgres::PgRow;
#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
pub type DbRow = sqlx::sqlite::SqliteRow;
pub type DbTransaction<'a> = sqlx::Transaction<'a, Db>;
pub type DbQueryBuilder = sqlx::QueryBuilder<Db>;
#[cfg(feature = "engine-postgres")]
pub type DbPoolOptions = sqlx::postgres::PgPoolOptions;
#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
pub type DbPoolOptions = sqlx::sqlite::SqlitePoolOptions;

#[cfg(feature = "engine-postgres")]
pub const QB: sea_query::PostgresQueryBuilder = sea_query::PostgresQueryBuilder;
#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
pub const QB: sea_query::SqliteQueryBuilder = sea_query::SqliteQueryBuilder;

/// Construct the production database pool for the selected engine.
///
/// Both engines use a small pool. SQLite opens/creates the database file with
/// foreign keys enforced on every connection, WAL journaling, NORMAL
/// synchronous mode, and a 5 second busy timeout.
pub async fn connect_pool(database_url: &str) -> Result<DbPool, sqlx::Error> {
    #[cfg(feature = "engine-postgres")]
    {
        DbPoolOptions::new()
            .max_connections(5)
            .connect(database_url)
            .await
    }
    #[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
    {
        use sqlx::sqlite::{SqliteConnectOptions, SqliteJournalMode, SqliteSynchronous};
        use std::str::FromStr;
        use std::time::Duration;

        let options = SqliteConnectOptions::from_str(database_url)?
            .create_if_missing(true)
            .foreign_keys(true)
            .journal_mode(SqliteJournalMode::Wal)
            .synchronous(SqliteSynchronous::Normal)
            .busy_timeout(Duration::from_secs(5));
        DbPoolOptions::new()
            .max_connections(5)
            .connect_with(options)
            .await
    }
}

/// Begin a transaction that may write.
///
/// Every write transaction in the app must start here. On Postgres this is a
/// plain `BEGIN`. On SQLite it is `BEGIN IMMEDIATE` so the write lock is taken
/// up front: a deferred transaction that reads and then writes can fail with
/// `SQLITE_BUSY` in WAL mode, even with a busy timeout.
pub async fn begin_write(pool: &DbPool) -> Result<DbTransaction<'static>, sqlx::Error> {
    #[cfg(feature = "engine-postgres")]
    {
        pool.begin().await
    }
    #[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
    {
        pool.begin_with("BEGIN IMMEDIATE").await
    }
}

#[cfg(feature = "engine-postgres")]
const BEGIN_READ_SNAPSHOT_SQL: &str = "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY";

/// Begin a read-only repeatable-read snapshot transaction.
///
/// This is the read-only counterpart used by multi-query read paths; it is
/// not a write transaction entry point and must not be swapped for
/// [`begin_write`]. Postgres pins a repeatable-read read-only snapshot; on
/// SQLite in WAL mode a plain deferred `BEGIN` gives snapshot isolation.
pub async fn begin_read_snapshot(pool: &DbPool) -> Result<DbTransaction<'static>, sqlx::Error> {
    #[cfg(feature = "engine-postgres")]
    {
        let mut tx = pool.begin().await?;
        sqlx::query(BEGIN_READ_SNAPSHOT_SQL)
            .execute(&mut *tx)
            .await?;
        Ok(tx)
    }
    #[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
    {
        pool.begin().await
    }
}

/// A timestamp as stored in the database.
///
/// Postgres `timestamptz` stores microsecond precision and rounds to it,
/// while [`DbTimestamp::from_datetime`] truncates (via
/// `timestamp_micros`/`from_timestamp_micros`, floor semantics). Truncating
/// on construction makes the in-memory value exactly equal to the stored
/// one, which the future SQLite encoding (integer µs since epoch) also
/// requires. Domain and DTO types keep plain `DateTime<Utc>`; only infra
/// row structs and binds use `DbTimestamp`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct DbTimestamp(DateTime<Utc>);

impl DbTimestamp {
    /// Truncate `dt` to whole microseconds (floor, including pre-epoch).
    pub fn from_datetime(dt: DateTime<Utc>) -> Self {
        let micros = dt.timestamp_micros();
        Self(
            DateTime::from_timestamp_micros(micros)
                .expect("truncated timestamp out of range for DbTimestamp"),
        )
    }

    pub fn now() -> Self {
        Self::from_datetime(Utc::now())
    }

    /// Construct from integer microseconds since epoch. Kept for the
    /// SQLite encoding in Part 2, whose decode side produces exactly this.
    pub fn from_timestamp_micros(micros: i64) -> Option<Self> {
        DateTime::from_timestamp_micros(micros).map(Self)
    }

    pub fn timestamp_micros(self) -> i64 {
        self.0.timestamp_micros()
    }

    pub fn to_datetime(self) -> DateTime<Utc> {
        self.0
    }

    pub fn from_option(value: Option<DateTime<Utc>>) -> Option<Self> {
        value.map(Self::from_datetime)
    }

    pub fn to_option(value: Option<Self>) -> Option<DateTime<Utc>> {
        value.map(Self::to_datetime)
    }
}

impl From<DateTime<Utc>> for DbTimestamp {
    fn from(dt: DateTime<Utc>) -> Self {
        Self::from_datetime(dt)
    }
}

impl From<DbTimestamp> for DateTime<Utc> {
    fn from(ts: DbTimestamp) -> Self {
        ts.0
    }
}

// Postgres pass-through: delegate to the `DateTime<Utc>` sqlx impls, which
// speak `timestamptz`. Truncation on decode is a no-op for values Postgres
// stored (already µs), and keeps the invariant if a value arrives with
// finer precision from elsewhere.
#[cfg(feature = "engine-postgres")]
impl Type<Db> for DbTimestamp {
    fn type_info() -> PgTypeInfo {
        <DateTime<Utc> as Type<Db>>::type_info()
    }

    fn compatible(ty: &PgTypeInfo) -> bool {
        <DateTime<Utc> as Type<Db>>::compatible(ty)
    }
}

#[cfg(feature = "engine-postgres")]
impl<'q> Encode<'q, Db> for DbTimestamp {
    fn encode(self, buf: &mut PgArgumentBuffer) -> Result<IsNull, BoxDynError> {
        <DateTime<Utc> as Encode<'q, Db>>::encode(self.0, buf)
    }

    fn encode_by_ref(&self, buf: &mut PgArgumentBuffer) -> Result<IsNull, BoxDynError> {
        <DateTime<Utc> as Encode<'q, Db>>::encode_by_ref(&self.0, buf)
    }

    fn produces(&self) -> Option<PgTypeInfo> {
        <DateTime<Utc> as Encode<'q, Db>>::produces(&self.0)
    }

    fn size_hint(&self) -> usize {
        <DateTime<Utc> as Encode<'q, Db>>::size_hint(&self.0)
    }
}

#[cfg(feature = "engine-postgres")]
impl<'r> Decode<'r, Db> for DbTimestamp {
    fn decode(value: PgValueRef<'r>) -> Result<Self, BoxDynError> {
        if sqlx::ValueRef::is_null(&value) {
            return Err("DbTimestamp cannot decode SQL NULL".into());
        }
        Ok(Self::from_datetime(<DateTime<Utc> as Decode<Db>>::decode(
            value,
        )?))
    }
}

// SQLite stores timestamps as INTEGER microseconds since the Unix epoch.
// sqlx's built-in `DateTime<Utc>` impl speaks TEXT on SQLite, so the custom
// encoding above/below is mandatory. Negative/pre-epoch values round-trip
// exactly (the schema's CHECK constraints may still reject them).
#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
impl Type<Db> for DbTimestamp {
    fn type_info() -> <Db as sqlx::Database>::TypeInfo {
        <i64 as Type<Db>>::type_info()
    }

    fn compatible(ty: &<Db as sqlx::Database>::TypeInfo) -> bool {
        <i64 as Type<Db>>::compatible(ty)
    }
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
impl<'q> Encode<'q, Db> for DbTimestamp {
    fn encode_by_ref(
        &self,
        buf: &mut <Db as sqlx::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        <i64 as Encode<'q, Db>>::encode(self.timestamp_micros(), buf)
    }

    fn produces(&self) -> Option<<Db as sqlx::Database>::TypeInfo> {
        <i64 as Encode<'q, Db>>::produces(&self.timestamp_micros())
    }

    fn size_hint(&self) -> usize {
        <i64 as Encode<'q, Db>>::size_hint(&self.timestamp_micros())
    }
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
impl<'r> Decode<'r, Db> for DbTimestamp {
    fn decode(value: <Db as sqlx::Database>::ValueRef<'r>) -> Result<Self, BoxDynError> {
        // sqlx-sqlite's raw i64 decode coerces SQL NULL to 0; reject NULL
        // explicitly so non-optional DbTimestamp decodes fail on both engines
        // (Option<DbTimestamp> still handles NULL via sqlx's Option wrapper).
        if sqlx::ValueRef::is_null(&value) {
            return Err("DbTimestamp cannot decode SQL NULL".into());
        }
        let micros = <i64 as Decode<'r, Db>>::decode(value)?;
        Self::from_timestamp_micros(micros)
            .ok_or_else(|| "DbTimestamp microseconds out of range".into())
    }
}

// sea-query glue: a `DbTimestamp` binds through sea-query as a
// `timestamptz` value on Postgres and as INTEGER microseconds on SQLite.
// Both the value and type conversions must match the engine's sqlx encoding,
// otherwise sea-query-bound timestamps bypass the µs encoding entirely.
#[cfg(feature = "engine-postgres")]
impl From<DbTimestamp> for Value {
    fn from(ts: DbTimestamp) -> Self {
        Value::ChronoDateTimeUtc(Some(ts.0))
    }
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
impl From<DbTimestamp> for Value {
    fn from(ts: DbTimestamp) -> Self {
        Value::BigInt(Some(ts.timestamp_micros()))
    }
}

#[cfg(feature = "engine-postgres")]
impl Nullable for DbTimestamp {
    fn null() -> Value {
        Value::ChronoDateTimeUtc(None)
    }
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
impl Nullable for DbTimestamp {
    fn null() -> Value {
        Value::BigInt(None)
    }
}

#[cfg(feature = "engine-postgres")]
impl sea_query::DateTimeLikeValue for DbTimestamp {}

#[cfg(feature = "engine-postgres")]
impl ValueType for DbTimestamp {
    fn try_from(v: Value) -> Result<Self, ValueTypeErr> {
        match v {
            Value::ChronoDateTimeUtc(Some(x)) => Ok(Self::from_datetime(x)),
            _ => Err(ValueTypeErr),
        }
    }

    fn type_name() -> String {
        "DbTimestamp".to_owned()
    }

    fn array_type() -> ArrayType {
        ArrayType::ChronoDateTimeUtc
    }

    fn column_type() -> ColumnType {
        ColumnType::TimestampWithTimeZone
    }
}

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
impl ValueType for DbTimestamp {
    fn try_from(v: Value) -> Result<Self, ValueTypeErr> {
        match v {
            Value::BigInt(Some(x)) => Self::from_timestamp_micros(x).ok_or(ValueTypeErr),
            _ => Err(ValueTypeErr),
        }
    }

    fn type_name() -> String {
        "DbTimestamp".to_owned()
    }

    fn array_type() -> ArrayType {
        ArrayType::BigInt
    }

    fn column_type() -> ColumnType {
        ColumnType::BigInteger
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;
    use std::path::{Path, PathBuf};

    fn bare_begin_offender(line: &str) -> bool {
        let trimmed = line.trim_start();
        if trimmed.starts_with("//") {
            return false;
        }
        line.contains(".begin()")
            || line.contains(".begin_with(")
            || line.contains("Transaction::begin(")
    }

    fn collect_bare_begin_offenders(
        dir: &Path,
        db_rs: &Path,
        manifest_dir: &Path,
        offenders: &mut Vec<String>,
    ) {
        let mut entries: Vec<PathBuf> = std::fs::read_dir(dir)
            .expect("read src directory")
            .map(|entry| entry.expect("read src entry").path())
            .collect();
        entries.sort();
        for path in entries {
            if path.is_dir() {
                collect_bare_begin_offenders(&path, db_rs, manifest_dir, offenders);
            } else if path.extension().and_then(|ext| ext.to_str()) == Some("rs") && path != db_rs {
                let contents = std::fs::read_to_string(&path).expect("read source file");
                let display = path.strip_prefix(manifest_dir).unwrap_or(&path);
                for (index, line) in contents.lines().enumerate() {
                    if bare_begin_offender(line) {
                        offenders.push(format!("{}:{}", display.display(), index + 1));
                    }
                }
            }
        }
    }

    #[test]
    fn write_transactions_start_through_db_begin_write() {
        for offender in [
            "let mut tx = self.pool.begin().await?;",
            "pool.begin();",
            "pool.begin_with(\"BEGIN IMMEDIATE\").await?;",
            "let tx = Transaction::begin(conn).await;",
        ] {
            assert!(
                bare_begin_offender(offender),
                "expected bare begin offender: {offender}"
            );
        }
        for allowed in [
            "let mut tx = crate::db::begin_write(&self.pool).await?;",
            "let mut tx = crate::db::begin_read_snapshot(&self.pool).await?;",
            "// pool.begin() is banned outside db/mod.rs",
        ] {
            assert!(
                !bare_begin_offender(allowed),
                "expected allowed line: {allowed}"
            );
        }

        let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
        let src_dir = manifest_dir.join("src");
        let db_rs = src_dir.join("db").join("mod.rs");
        let mut offenders = Vec::new();
        collect_bare_begin_offenders(&src_dir, &db_rs, manifest_dir, &mut offenders);
        assert!(
            offenders.is_empty(),
            "bare .begin() outside src/db/mod.rs; use db::begin_write instead:\n{}",
            offenders.join("\n")
        );
    }

    fn utc(secs: i64, nanos: u32) -> DateTime<Utc> {
        DateTime::from_timestamp(secs, nanos).expect("valid timestamp fixture")
    }

    #[test]
    fn truncation_is_not_rounding() {
        // 999ns past a whole µs must drop, not round up to the next µs.
        let dt = utc(1_780_000_000, 123_456_999);
        let ts = DbTimestamp::from_datetime(dt);
        assert_eq!(ts.timestamp_micros(), 1_780_000_000_123_456);
        assert_eq!(ts.to_datetime(), utc(1_780_000_000, 123_456_000));
    }

    #[test]
    fn microsecond_aligned_identity() {
        let dt = Utc.with_ymd_and_hms(2026, 12, 15, 9, 30, 5).unwrap()
            + chrono::Duration::microseconds(123_456);
        let ts = DbTimestamp::from_datetime(dt);
        assert_eq!(ts.to_datetime(), dt);
        assert_eq!(DbTimestamp::from(dt), ts);
        assert_eq!(DateTime::<Utc>::from(ts), dt);
    }

    #[test]
    fn pre_epoch_floors_to_microsecond() {
        // 1969-12-31T23:59:59.123456789Z is -876543.211µs; floor to µs is
        // -876544µs (not truncation toward zero, which would be -876543).
        let dt = DateTime::from_timestamp_nanos(-876_543_211);
        let ts = DbTimestamp::from_datetime(dt);
        assert_eq!(ts.timestamp_micros(), -876_544);
        assert_eq!(
            ts.to_datetime(),
            DateTime::from_timestamp_nanos(-876_544_000)
        );
        // And the µs-aligned value is a fixed point.
        assert_eq!(DbTimestamp::from_datetime(ts.to_datetime()), ts);
    }

    #[test]
    fn option_helpers_convert_both_ways() {
        let dt = utc(1_780_000_000, 999_999);
        assert_eq!(DbTimestamp::from_option(None), None);
        assert_eq!(
            DbTimestamp::from_option(Some(dt)),
            Some(DbTimestamp::from_datetime(dt))
        );
        let ts = DbTimestamp::from_datetime(dt);
        assert_eq!(DbTimestamp::to_option(Some(ts)), Some(ts.to_datetime()));
        assert_eq!(DbTimestamp::to_option(None), None);
    }

    #[sqlx::test(migrations = false)]
    async fn postgres_round_trip_is_exact_after_truncation(pool: DbPool) {
        let dt = utc(1_780_000_000, 123_456_789);
        let ts = DbTimestamp::from_datetime(dt);
        let expected = utc(1_780_000_000, 123_456_000);

        #[cfg(feature = "engine-postgres")]
        {
            let stored: DbTimestamp = sqlx::query_scalar("SELECT $1::timestamptz")
                .bind(ts)
                .fetch_one(&pool)
                .await
                .expect("round-trip DbTimestamp");
            assert_eq!(stored, ts);
            assert_eq!(stored.to_datetime(), expected);

            // Binding through `Option` preserves both Some and None.
            let stored_some: Option<DbTimestamp> = sqlx::query_scalar("SELECT $1::timestamptz")
                .bind(Some(ts))
                .fetch_one(&pool)
                .await
                .expect("round-trip Option Some");
            assert_eq!(stored_some, Some(ts));
            let stored_none: Option<DbTimestamp> = sqlx::query_scalar("SELECT $1::timestamptz")
                .bind(Option::<DbTimestamp>::None)
                .fetch_one(&pool)
                .await
                .expect("round-trip Option None bind");
            assert_eq!(stored_none, None);

            // Pre-epoch value round-trips exactly too.
            let pre = DbTimestamp::from_datetime(DateTime::from_timestamp_nanos(-876_543_211));
            let stored_pre: DbTimestamp = sqlx::query_scalar("SELECT $1::timestamptz")
                .bind(pre)
                .fetch_one(&pool)
                .await
                .expect("round-trip pre-epoch");
            assert_eq!(stored_pre, pre);

            // NULL stays NULL through Option.
            let none: Option<DbTimestamp> = sqlx::query_scalar("SELECT NULL::timestamptz")
                .fetch_one(&pool)
                .await
                .expect("round-trip NULL");
            assert_eq!(none, None);
        }

        #[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
        {
            // SQLite stores timestamps as INTEGER microseconds; check both
            // the decoded value and the storage type through a bound SELECT.
            let (stored_type, stored): (String, DbTimestamp) =
                sqlx::query_as("SELECT typeof($1), $1")
                    .bind(ts)
                    .fetch_one(&pool)
                    .await
                    .expect("round-trip DbTimestamp");
            assert_eq!(stored_type, "integer");
            assert_eq!(stored, ts);
            assert_eq!(stored.to_datetime(), expected);

            let (some_type, stored_some): (String, Option<DbTimestamp>) =
                sqlx::query_as("SELECT typeof($1), $1")
                    .bind(Some(ts))
                    .fetch_one(&pool)
                    .await
                    .expect("round-trip Option Some");
            assert_eq!(some_type, "integer");
            assert_eq!(stored_some, Some(ts));
            let stored_none: Option<DbTimestamp> = sqlx::query_scalar("SELECT $1")
                .bind(Option::<DbTimestamp>::None)
                .fetch_one(&pool)
                .await
                .expect("round-trip Option None bind");
            assert_eq!(stored_none, None);

            let pre = DbTimestamp::from_datetime(DateTime::from_timestamp_nanos(-876_543_211));
            let (pre_type, stored_pre): (String, DbTimestamp) =
                sqlx::query_as("SELECT typeof($1), $1")
                    .bind(pre)
                    .fetch_one(&pool)
                    .await
                    .expect("round-trip pre-epoch");
            assert_eq!(pre_type, "integer");
            assert_eq!(stored_pre, pre);

            let none: Option<DbTimestamp> = sqlx::query_scalar("SELECT NULL")
                .fetch_one(&pool)
                .await
                .expect("round-trip NULL");
            assert_eq!(none, None);
        }
    }

    #[test]
    fn sea_query_value_type_try_from_truncates() {
        let sub_us = utc(1_780_000_000, 123_456_999);
        #[cfg(feature = "engine-postgres")]
        {
            let decoded =
                <DbTimestamp as ValueType>::try_from(Value::ChronoDateTimeUtc(Some(sub_us)))
                    .expect("sea-query value should convert");
            assert_eq!(decoded, DbTimestamp::from_datetime(sub_us));
            assert_eq!(decoded.to_datetime(), utc(1_780_000_000, 123_456_000));
            assert!(<DbTimestamp as ValueType>::try_from(Value::ChronoDateTimeUtc(None)).is_err());
            assert!(<DbTimestamp as ValueType>::try_from(Value::Int(Some(1))).is_err());
            // Nullable glue: Option<DbTimestamp> converts through Value/None.
            let none_value: Value = Option::<DbTimestamp>::None.into();
            assert_eq!(none_value, Value::ChronoDateTimeUtc(None));
            let some_value: Value = Some(decoded).into();
            assert_eq!(
                <DbTimestamp as ValueType>::try_from(some_value).expect("some value converts"),
                decoded
            );
        }
        #[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
        {
            let ts = DbTimestamp::from_datetime(sub_us);
            assert_eq!(ts.to_datetime(), utc(1_780_000_000, 123_456_000));
            let decoded =
                <DbTimestamp as ValueType>::try_from(Value::BigInt(Some(ts.timestamp_micros())))
                    .expect("sea-query value should convert");
            assert_eq!(decoded, ts);
            assert!(<DbTimestamp as ValueType>::try_from(Value::BigInt(None)).is_err());
            assert!(
                <DbTimestamp as ValueType>::try_from(Value::ChronoDateTimeUtc(Some(sub_us)))
                    .is_err()
            );
            assert!(<DbTimestamp as ValueType>::try_from(Value::Int(Some(1))).is_err());
            // Nullable glue: Option<DbTimestamp> converts through Value/None.
            let none_value: Value = Option::<DbTimestamp>::None.into();
            assert_eq!(none_value, Value::BigInt(None));
            let some_value: Value = Some(decoded).into();
            assert_eq!(
                <DbTimestamp as ValueType>::try_from(some_value).expect("some value converts"),
                decoded
            );
        }
    }

    #[cfg(feature = "engine-postgres")]
    fn null_timestamp_sql() -> &'static str {
        "SELECT NULL::timestamptz"
    }

    #[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
    fn null_timestamp_sql() -> &'static str {
        "SELECT NULL"
    }

    #[sqlx::test(migrations = false)]
    async fn non_optional_timestamp_rejects_sql_null(pool: DbPool) {
        let result: Result<DbTimestamp, _> = sqlx::query_scalar(null_timestamp_sql())
            .fetch_one(&pool)
            .await;
        assert!(
            result.is_err(),
            "non-optional DbTimestamp must reject SQL NULL on both engines"
        );
    }

    #[sqlx::test(migrations = false)]
    async fn sea_query_path_truncates_sub_microsecond_input(pool: DbPool) {
        use sea_query::{Expr, Query};
        use sea_query_sqlx::SqlxBinder;

        // A sub-microsecond input bound through sea-query (not raw sqlx)
        // must land on .123456, never round to .123457. This is the path
        // Part 2 must rewire to INTEGER µs (see the sea-query glue note).
        let dt = utc(1_780_000_000, 123_456_999);
        let ts = DbTimestamp::from_datetime(dt);

        let query = Query::select().expr(Expr::val(ts)).to_owned();
        let (sql, values) = query.build_sqlx(QB);
        let stored: DbTimestamp =
            sqlx::query_scalar_with::<_, DbTimestamp, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_one(&pool)
                .await
                .expect("sea-query round-trip");
        assert_eq!(stored, ts);
        assert_eq!(stored.to_datetime(), utc(1_780_000_000, 123_456_000));
        assert_ne!(stored.to_datetime(), utc(1_780_000_000, 123_457_000));

        // Option<DbTimestamp> through sea-query as well.
        let query = Query::select()
            .expr(Expr::val(Option::<DbTimestamp>::None))
            .to_owned();
        let (sql, values) = query.build_sqlx(QB);
        let stored_none: Option<DbTimestamp> =
            sqlx::query_scalar_with::<_, Option<DbTimestamp>, _>(
                sqlx::AssertSqlSafe(sql.as_str()),
                values,
            )
            .fetch_one(&pool)
            .await
            .expect("sea-query NULL round-trip");
        assert_eq!(stored_none, None);
    }
}

#[cfg(all(feature = "engine-sqlite", test))]
mod sqlite_tests;
