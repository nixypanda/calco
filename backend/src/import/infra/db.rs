use std::collections::{BTreeSet, HashMap, HashSet};

use crate::catalog::domain::Category;
use crate::db::{DbPool, DbQueryBuilder, DbTimestamp, DbTransaction};
use crate::shared::amount::Amount;
use crate::shared::json_canonical::canonicalize_json_text;
use async_trait::async_trait;
use uuid::Uuid;

use crate::import::domain::*;

#[cfg(feature = "engine-postgres")]
const LOCK_JOB_STATUS_SQL: &str = "SELECT status FROM imports WHERE id = $1 FOR UPDATE";
#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
const LOCK_JOB_STATUS_SQL: &str = "SELECT status FROM imports WHERE id = $1";
#[cfg(feature = "engine-postgres")]
const IMPORT_ERROR_RAW_PAYLOAD_SQL: &str = "SELECT row_number, error, raw_payload::text, created_at FROM import_errors WHERE import_id = $1";
#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
const IMPORT_ERROR_RAW_PAYLOAD_SQL: &str =
    "SELECT row_number, error, raw_payload, created_at FROM import_errors WHERE import_id = $1";

type ImportErrorDedupKey = (Option<i32>, String, Option<String>);

fn canonicalize_payload_text(raw_text: &str) -> Result<String, ImportError> {
    canonicalize_json_text(raw_text)
        .map_err(|error| ImportError::Validation(format!("invalid raw_payload JSON: {error}")))
}

/// Validate raw JSON payload text with the same exact constraints Postgres
/// `jsonb` enforces on persistence (valid JSON, depth <= 1000, no `\u0000`,
/// numbers within the `numeric` range). Used by every raw_payload write path.
pub fn validate_raw_payload_text(raw_text: &str) -> Result<(), ImportError> {
    canonicalize_payload_text(raw_text).map(|_| ())
}

fn canonical_stored_payload(raw_payload: Option<String>) -> Result<Option<String>, ImportError> {
    match raw_payload {
        None => Ok(None),
        Some(text) => canonicalize_payload_text(&text).map(Some),
    }
}

fn canonical_incoming_payload(
    raw_payload: Option<&serde_json::Value>,
) -> Result<Option<String>, ImportError> {
    match raw_payload {
        None => Ok(None),
        Some(value) => {
            let text = serde_json::to_string(value).map_err(|error| {
                ImportError::Validation(format!(
                    "import error raw_payload cannot be serialized: {error}"
                ))
            })?;
            canonicalize_payload_text(&text).map(Some)
        }
    }
}

async fn load_import_error_keys(
    tx: &mut DbTransaction<'_>,
    import_id: ImportId,
) -> Result<(HashSet<ImportErrorDedupKey>, Option<DbTimestamp>), ImportError> {
    let rows: Vec<(Option<i32>, String, Option<String>, DbTimestamp)> =
        sqlx::query_as(IMPORT_ERROR_RAW_PAYLOAD_SQL)
            .bind(import_id.0)
            .fetch_all(&mut **tx)
            .await?;
    let mut keys = HashSet::with_capacity(rows.len());
    let mut last_created_at: Option<DbTimestamp> = None;
    for (row_number, error, raw_payload, created_at) in rows {
        let canonical = canonical_stored_payload(raw_payload)?;
        keys.insert((row_number, error, canonical));
        last_created_at = Some(match last_created_at {
            Some(previous) if previous >= created_at => previous,
            _ => created_at,
        });
    }
    Ok((keys, last_created_at))
}

fn staged_row_number_key(row_number: Option<i32>) -> (bool, i32) {
    // Match SQL `ORDER BY row_number NULLS LAST` with ascending integers.
    (row_number.is_none(), row_number.unwrap_or(0))
}

fn error_timestamp(base: DbTimestamp, index: usize) -> DbTimestamp {
    let offset = i64::try_from(index).expect("import error index fits in i64");
    DbTimestamp::from_timestamp_micros(base.timestamp_micros() + offset)
        .expect("import error timestamp stays in range")
}

/// Canonical write form for staged categories (trim/lowercase, blanks
/// dropped, deduped, sorted).
fn normalized_staging_categories(categories: &[String]) -> Vec<String> {
    let mut set = BTreeSet::new();
    for category in categories {
        if let Some(normalized) = Category::new(category) {
            set.insert(normalized.0);
        }
    }
    set.into_iter().collect()
}

pub struct PgImportRepo {
    pool: DbPool,
}

impl PgImportRepo {
    pub fn new(pool: DbPool) -> Self {
        Self { pool }
    }
}

#[async_trait]
impl ImportRepo for PgImportRepo {
    async fn create_job(&self, job: &ImportJob) -> Result<(), ImportError> {
        sqlx::query(
            r#"INSERT INTO imports (id, source, status, created_by, created_at)
               VALUES ($1, $2, $3, $4, $5)"#,
        )
        .bind(job.id.0)
        .bind(&job.source)
        .bind(job.status.as_str())
        .bind(job.created_by)
        .bind(DbTimestamp::from_datetime(job.created_at))
        .execute(&self.pool)
        .await?;
        Ok(())
    }

    async fn find_job(&self, id: ImportId) -> Result<Option<ImportJob>, ImportError> {
        let row = sqlx::query_as::<_, ImportRow>(
            r#"SELECT id, source, status, created_by, created_at, committed_at, failed_at
               FROM imports WHERE id = $1"#,
        )
        .bind(id.0)
        .fetch_optional(&self.pool)
        .await?;

        Ok(row.map(import_row_to_job))
    }

    async fn stage_foods(
        &self,
        import_id: ImportId,
        foods: &[StagedImportProduct],
        errors: &[ImportErrorRecord],
    ) -> Result<(), ImportError> {
        let mut tx = crate::db::begin_write(&self.pool).await?;
        self.lock_pending_job(&mut tx, import_id).await?;

        // Keyed by food identity so a duplicated key later in this same
        // call replaces (never duplicates) the earlier entry's pairs.
        let mut categories_by_food: HashMap<(String, String), Vec<String>> = HashMap::new();
        for food in foods {
            let _ = canonical_incoming_payload(food.raw_payload.as_ref())?;
            let categories = normalized_staging_categories(&food.categories);
            sqlx::query(
                r#"INSERT INTO staging_products (import_id, source, source_id, barcode, name, brand, raw_payload, row_number)
                   VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
                   ON CONFLICT (import_id, source, source_id) DO UPDATE SET
                       barcode = EXCLUDED.barcode, name = EXCLUDED.name, brand = EXCLUDED.brand,
                       raw_payload = EXCLUDED.raw_payload, row_number = EXCLUDED.row_number"#,
            )
            .bind(import_id.0)
            .bind(&food.source)
            .bind(&food.source_id)
            .bind(&food.barcode)
            .bind(&food.name)
            .bind(&food.brand)
            .bind(&food.raw_payload)
            .bind(food.row_number)
            .execute(&mut *tx)
            .await?;

            // Replace child rows wholesale so re-staging never leaves
            // stale categories behind.
            sqlx::query(
                "DELETE FROM staging_product_categories \
                 WHERE import_id = $1 AND source = $2 AND source_id = $3",
            )
            .bind(import_id.0)
            .bind(&food.source)
            .bind(&food.source_id)
            .execute(&mut *tx)
            .await?;

            categories_by_food.insert((food.source.clone(), food.source_id.clone()), categories);
        }

        let category_pairs: Vec<(String, String, String)> = categories_by_food
            .into_iter()
            .flat_map(|((source, source_id), categories)| {
                categories
                    .into_iter()
                    .map(move |category| (source.clone(), source_id.clone(), category))
            })
            .collect();
        for batch in category_pairs.chunks(500) {
            let mut query = DbQueryBuilder::new(
                "INSERT INTO staging_product_categories \
                 (import_id, source, source_id, category) ",
            );
            let import_id_value = import_id.0;
            query.push_values(batch.iter(), |mut row, pair| {
                row.push_bind(import_id_value)
                    .push_bind(pair.0.clone())
                    .push_bind(pair.1.clone())
                    .push_bind(pair.2.clone());
            });
            query.build().execute(&mut *tx).await?;
        }
        self.add_errors_in_tx(&mut tx, import_id, errors).await?;

        tx.commit().await?;
        Ok(())
    }

    async fn stage_nutrients(
        &self,
        import_id: ImportId,
        nutrients: &[StagedImportNutrient],
        errors: &[ImportErrorRecord],
    ) -> Result<(), ImportError> {
        let mut tx = crate::db::begin_write(&self.pool).await?;
        self.lock_pending_job(&mut tx, import_id).await?;

        for nutrient in nutrients {
            let _ = canonical_incoming_payload(nutrient.raw_payload.as_ref())?;
            sqlx::query(
                r#"INSERT INTO staging_product_nutrients (import_id, source, source_id, nutrient_code, amount_per_100g, raw_payload, row_number)
                   VALUES ($1, $2, $3, $4, $5, $6, $7)
                   ON CONFLICT (import_id, source, source_id, nutrient_code) DO UPDATE SET
                       amount_per_100g = EXCLUDED.amount_per_100g,
                       raw_payload = EXCLUDED.raw_payload, row_number = EXCLUDED.row_number"#,
            )
            .bind(import_id.0)
            .bind(&nutrient.source)
            .bind(&nutrient.source_id)
            .bind(&nutrient.nutrient_code)
            .bind(nutrient.amount_per_100g)
            .bind(&nutrient.raw_payload)
            .bind(nutrient.row_number)
            .execute(&mut *tx)
            .await?;
        }
        self.add_errors_in_tx(&mut tx, import_id, errors).await?;

        tx.commit().await?;
        Ok(())
    }

    async fn stage_servings(
        &self,
        import_id: ImportId,
        servings: &[StagedImportServing],
        errors: &[ImportErrorRecord],
    ) -> Result<(), ImportError> {
        let mut tx = crate::db::begin_write(&self.pool).await?;
        self.lock_pending_job(&mut tx, import_id).await?;

        for s in servings {
            let _ = canonical_incoming_payload(s.raw_payload.as_ref())?;
            sqlx::query(
                r#"INSERT INTO staging_product_servings (import_id, source, source_id, unit, grams_per_unit, raw_payload, row_number)
                   VALUES ($1, $2, $3, $4, $5, $6, $7)
                   ON CONFLICT (import_id, source, source_id, unit) DO UPDATE SET
                       grams_per_unit = EXCLUDED.grams_per_unit,
                       raw_payload = EXCLUDED.raw_payload,
                       row_number = EXCLUDED.row_number"#,
            )
            .bind(import_id.0)
            .bind(&s.source)
            .bind(&s.source_id)
            .bind(&s.unit)
            .bind(s.grams_per_unit)
            .bind(&s.raw_payload)
            .bind(s.row_number)
            .execute(&mut *tx)
            .await?;
        }
        self.add_errors_in_tx(&mut tx, import_id, errors).await?;

        tx.commit().await?;
        Ok(())
    }

    async fn prepare_commit(&self, import_id: ImportId) -> Result<StagedImportBatch, ImportError> {
        let mut tx = crate::db::begin_write(&self.pool).await?;
        let status = self.lock_job_status(&mut tx, import_id).await?;
        match status.parse().unwrap_or(ImportStatus::Failed) {
            ImportStatus::Pending | ImportStatus::Running => {
                let has_foods: (bool,) = sqlx::query_as(
                    "SELECT EXISTS(SELECT 1 FROM staging_products WHERE import_id = $1)",
                )
                .bind(import_id.0)
                .fetch_one(&mut *tx)
                .await?;
                if !has_foods.0 {
                    return Err(ImportError::Validation("no staged foods to commit".into()));
                }

                if status == ImportStatus::Pending.as_str() {
                    sqlx::query("UPDATE imports SET status = 'running' WHERE id = $1")
                        .bind(import_id.0)
                        .execute(&mut *tx)
                        .await?;
                }

                // The SQL ORDER BY clauses below are only a convenient fetch
                // order: Postgres collation (locale-dependent) and SQLite
                // BINARY ordering differ. Every text ordering below is
                // re-established in Rust with explicit UTF-8 byte-order keys
                // so commit output is identical on both engines.
                let mut parent_rows = sqlx::query_as::<_, StagedProductRow>(
                    r#"SELECT source, source_id, barcode, name, brand, raw_payload, row_number
                       FROM staging_products WHERE import_id = $1
                       ORDER BY source, source_id"#,
                )
                .bind(import_id.0)
                .fetch_all(&mut *tx)
                .await?;
                parent_rows.sort_by(|left, right| {
                    (&left.source, &left.source_id).cmp(&(&right.source, &right.source_id))
                });

                let mut category_rows: Vec<(String, String, String)> = sqlx::query_as(
                    r#"SELECT source, source_id, category
                       FROM staging_product_categories WHERE import_id = $1
                       ORDER BY source, source_id, category"#,
                )
                .bind(import_id.0)
                .fetch_all(&mut *tx)
                .await?;
                category_rows.sort_by(|left, right| {
                    (&left.0, &left.1, &left.2).cmp(&(&right.0, &right.1, &right.2))
                });

                let mut categories_by_food: HashMap<(String, String), Vec<String>> = HashMap::new();
                for (source, source_id, category) in category_rows {
                    categories_by_food
                        .entry((source, source_id))
                        .or_default()
                        .push(category);
                }

                let products = parent_rows
                    .into_iter()
                    .map(|row| {
                        let mut categories = categories_by_food
                            .remove(&(row.source.clone(), row.source_id.clone()))
                            .unwrap_or_default();
                        categories.sort_unstable();
                        categories.dedup();
                        StagedImportProduct {
                            source: row.source,
                            source_id: row.source_id,
                            barcode: row.barcode,
                            name: row.name,
                            brand: row.brand,
                            categories,
                            raw_payload: row.raw_payload,
                            row_number: row.row_number,
                        }
                    })
                    .collect();

                let mut nutrient_rows = sqlx::query_as::<_, StagedNutrientRow>(
                    r#"SELECT source, source_id, nutrient_code, amount_per_100g, raw_payload, row_number
                       FROM staging_product_nutrients WHERE import_id = $1
                       ORDER BY source, source_id, row_number NULLS LAST, nutrient_code"#,
                )
                .bind(import_id.0)
                .fetch_all(&mut *tx)
                .await?;
                nutrient_rows.sort_by(|left, right| {
                    (
                        &left.source,
                        &left.source_id,
                        staged_row_number_key(left.row_number),
                        &left.nutrient_code,
                    )
                        .cmp(&(
                            &right.source,
                            &right.source_id,
                            staged_row_number_key(right.row_number),
                            &right.nutrient_code,
                        ))
                });
                let nutrients = nutrient_rows.into_iter().map(Into::into).collect();

                let mut serving_rows = sqlx::query_as::<_, StagedServingRow>(
                    r#"SELECT source, source_id, unit, grams_per_unit, raw_payload, row_number
                       FROM staging_product_servings WHERE import_id = $1
                       ORDER BY source, source_id, row_number NULLS LAST, unit"#,
                )
                .bind(import_id.0)
                .fetch_all(&mut *tx)
                .await?;
                serving_rows.sort_by(|left, right| {
                    (
                        &left.source,
                        &left.source_id,
                        staged_row_number_key(left.row_number),
                        &left.unit,
                    )
                        .cmp(&(
                            &right.source,
                            &right.source_id,
                            staged_row_number_key(right.row_number),
                            &right.unit,
                        ))
                });
                let servings = serving_rows.into_iter().map(Into::into).collect();

                tx.commit().await?;
                Ok(StagedImportBatch {
                    products,
                    nutrients,
                    servings,
                })
            }
            ImportStatus::Failed => Err(ImportError::InvalidStatus(
                "cannot commit a failed import".into(),
            )),
            ImportStatus::Committed => Err(ImportError::InvalidStatus(
                "cannot commit an already committed import".into(),
            )),
        }
    }

    async fn finish_commit(
        &self,
        import_id: ImportId,
        outcome: ImportCommitOutcome,
    ) -> Result<(), ImportError> {
        let mut tx = crate::db::begin_write(&self.pool).await?;
        let status = self.lock_job_status(&mut tx, import_id).await?;
        if status != ImportStatus::Running.as_str() {
            return Err(ImportError::InvalidStatus(
                "can only finish a running import".into(),
            ));
        }

        match outcome {
            ImportCommitOutcome::Committed { result, errors } => {
                self.add_errors_in_tx(&mut tx, import_id, &errors).await?;
                sqlx::query(
                    r#"UPDATE imports
                       SET status = 'committed', committed_at = $2,
                           products_created = $3, products_updated = $4,
                           nutrients_written = $5, servings_written = $6,
                           errors_logged = $7
                       WHERE id = $1"#,
                )
                .bind(import_id.0)
                .bind(DbTimestamp::now())
                .bind(result.products_created)
                .bind(result.products_updated)
                .bind(result.nutrients_written)
                .bind(result.servings_written)
                .bind(result.errors_logged)
                .execute(&mut *tx)
                .await?;
            }
            ImportCommitOutcome::Failed => {
                sqlx::query("UPDATE imports SET status = 'failed', failed_at = $2 WHERE id = $1")
                    .bind(import_id.0)
                    .bind(DbTimestamp::now())
                    .execute(&mut *tx)
                    .await?;
            }
        }

        tx.commit().await?;
        Ok(())
    }

    async fn get_errors(&self, import_id: ImportId) -> Result<Vec<ImportErrorRecord>, ImportError> {
        let rows = sqlx::query_as::<_, ImportErrorRow>(
            r#"SELECT row_number, error, raw_payload FROM import_errors WHERE import_id = $1 ORDER BY created_at, id"#,
        )
        .bind(import_id.0)
        .fetch_all(&self.pool)
        .await?;

        Ok(rows.into_iter().map(import_error_row_to_record).collect())
    }
}

impl PgImportRepo {
    async fn lock_pending_job(
        &self,
        tx: &mut DbTransaction<'_>,
        import_id: ImportId,
    ) -> Result<(), ImportError> {
        // Postgres takes a row lock; on SQLite the surrounding `begin_write`
        // transaction is already BEGIN IMMEDIATE and holds the single-writer
        // lock for this read check.
        let row: Option<(String,)> = sqlx::query_as(LOCK_JOB_STATUS_SQL)
            .bind(import_id.0)
            .fetch_optional(&mut **tx)
            .await?;
        let Some((status,)) = row else {
            return Err(ImportError::NotFound("import job not found".into()));
        };
        if status != ImportStatus::Pending.as_str() {
            return Err(ImportError::InvalidStatus(
                "can only stage rows on a pending import".into(),
            ));
        }
        Ok(())
    }

    async fn lock_job_status(
        &self,
        tx: &mut DbTransaction<'_>,
        import_id: ImportId,
    ) -> Result<String, ImportError> {
        // Postgres takes a row lock; SQLite's BEGIN IMMEDIATE transaction
        // already serialises writers.
        sqlx::query_scalar(LOCK_JOB_STATUS_SQL)
            .bind(import_id.0)
            .fetch_optional(&mut **tx)
            .await?
            .ok_or_else(|| ImportError::NotFound("import job not found".into()))
    }

    async fn add_errors_in_tx(
        &self,
        tx: &mut DbTransaction<'_>,
        import_id: ImportId,
        errors: &[ImportErrorRecord],
    ) -> Result<(), ImportError> {
        if errors.is_empty() {
            return Ok(());
        }
        // Load the existing error set once per transaction, then dedup new
        // errors against it as we insert them. Keys use the exact JSON
        // canonical form (matching Postgres jsonb equality) plus the
        // row_number/error fields. Timestamps continue strictly after the
        // newest existing error for this import so consecutive staging
        // transactions preserve insertion order.
        let (mut seen, last_created_at) = load_import_error_keys(tx, import_id).await?;
        let now = DbTimestamp::now();
        let base = match last_created_at {
            Some(last) if last >= now => {
                let next_micros = last
                    .timestamp_micros()
                    .checked_add(1)
                    .expect("import error timestamp overflow");
                DbTimestamp::from_timestamp_micros(next_micros)
                    .expect("import error timestamp stays in range")
            }
            _ => now,
        };
        let mut inserted = 0usize;
        for error in errors {
            let canonical = canonical_incoming_payload(error.raw_payload.as_ref())?;
            let key = (error.row_number, error.error.clone(), canonical);
            if !seen.insert(key) {
                continue;
            }
            let created_at = error_timestamp(base, inserted);
            sqlx::query(
                r#"INSERT INTO import_errors (id, import_id, row_number, error, raw_payload, created_at)
                   VALUES ($1, $2, $3, $4, $5, $6)"#,
            )
            .bind(Uuid::new_v4())
            .bind(import_id.0)
            .bind(error.row_number)
            .bind(&error.error)
            .bind(&error.raw_payload)
            .bind(created_at)
            .execute(&mut **tx)
            .await?;
            inserted += 1;
        }
        Ok(())
    }
}

#[derive(sqlx::FromRow)]
struct StagedProductRow {
    source: String,
    source_id: String,
    barcode: Option<String>,
    name: String,
    brand: Option<String>,
    raw_payload: Option<serde_json::Value>,
    row_number: Option<i32>,
}

#[derive(sqlx::FromRow)]
struct StagedNutrientRow {
    source: String,
    source_id: String,
    nutrient_code: String,
    amount_per_100g: Amount,
    raw_payload: Option<serde_json::Value>,
    row_number: Option<i32>,
}

impl From<StagedNutrientRow> for StagedImportNutrient {
    fn from(row: StagedNutrientRow) -> Self {
        Self {
            source: row.source,
            source_id: row.source_id,
            nutrient_code: row.nutrient_code,
            amount_per_100g: row.amount_per_100g,
            raw_payload: row.raw_payload,
            row_number: row.row_number,
        }
    }
}

#[derive(sqlx::FromRow)]
struct StagedServingRow {
    source: String,
    source_id: String,
    unit: String,
    grams_per_unit: Amount,
    raw_payload: Option<serde_json::Value>,
    row_number: Option<i32>,
}

impl From<StagedServingRow> for StagedImportServing {
    fn from(row: StagedServingRow) -> Self {
        Self {
            source: row.source,
            source_id: row.source_id,
            unit: row.unit,
            grams_per_unit: row.grams_per_unit,
            raw_payload: row.raw_payload,
            row_number: row.row_number,
        }
    }
}

#[derive(sqlx::FromRow)]
struct ImportRow {
    id: Uuid,
    source: String,
    status: String,
    created_by: Option<Uuid>,
    created_at: DbTimestamp,
    committed_at: Option<DbTimestamp>,
    failed_at: Option<DbTimestamp>,
}

fn import_row_to_job(row: ImportRow) -> ImportJob {
    ImportJob {
        id: ImportId(row.id),
        source: row.source,
        status: row.status.parse().unwrap_or(ImportStatus::Failed),
        created_by: row.created_by,
        created_at: row.created_at.into(),
        committed_at: DbTimestamp::to_option(row.committed_at),
        failed_at: DbTimestamp::to_option(row.failed_at),
    }
}

#[derive(sqlx::FromRow)]
struct ImportErrorRow {
    row_number: Option<i32>,
    error: String,
    raw_payload: Option<serde_json::Value>,
}

fn import_error_row_to_record(row: ImportErrorRow) -> ImportErrorRecord {
    ImportErrorRecord {
        row_number: row.row_number,
        error: row.error,
        raw_payload: row.raw_payload,
    }
}
