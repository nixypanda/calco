use std::collections::{BTreeSet, HashMap};

use crate::catalog::domain::Category;
use crate::db::{DbPool, DbQueryBuilder, DbTimestamp, DbTransaction};
use crate::shared::amount::Amount;
use async_trait::async_trait;
use uuid::Uuid;

use crate::import::domain::*;

#[cfg(feature = "engine-postgres")]
const LOCK_JOB_STATUS_SQL: &str = "SELECT status FROM imports WHERE id = $1 FOR UPDATE";
#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
const LOCK_JOB_STATUS_SQL: &str = "SELECT status FROM imports WHERE id = $1";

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
        for error in errors {
            self.add_error_in_tx(&mut tx, import_id, error).await?;
        }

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
        for error in errors {
            self.add_error_in_tx(&mut tx, import_id, error).await?;
        }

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
        for error in errors {
            self.add_error_in_tx(&mut tx, import_id, error).await?;
        }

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

                let parent_rows = sqlx::query_as::<_, StagedProductRow>(
                    r#"SELECT source, source_id, barcode, name, brand, raw_payload, row_number
                       FROM staging_products WHERE import_id = $1
                       ORDER BY source, source_id"#,
                )
                .bind(import_id.0)
                .fetch_all(&mut *tx)
                .await?;

                let category_rows: Vec<(String, String, String)> = sqlx::query_as(
                    r#"SELECT source, source_id, category
                       FROM staging_product_categories WHERE import_id = $1
                       ORDER BY source, source_id, category"#,
                )
                .bind(import_id.0)
                .fetch_all(&mut *tx)
                .await?;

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
                        // Sort in Rust byte order rather than relying on the
                        // database collation from the staging query's ORDER BY.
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
                let nutrients = sqlx::query_as::<_, StagedNutrientRow>(
                    r#"SELECT source, source_id, nutrient_code, amount_per_100g, raw_payload, row_number
                       FROM staging_product_nutrients WHERE import_id = $1
                       ORDER BY source, source_id, row_number NULLS LAST, nutrient_code"#,
                )
                .bind(import_id.0)
                .fetch_all(&mut *tx)
                .await?
                .into_iter()
                .map(Into::into)
                .collect();
                let servings = sqlx::query_as::<_, StagedServingRow>(
                    r#"SELECT source, source_id, unit, grams_per_unit, raw_payload, row_number
                       FROM staging_product_servings WHERE import_id = $1
                       ORDER BY source, source_id, row_number NULLS LAST, unit"#,
                )
                .bind(import_id.0)
                .fetch_all(&mut *tx)
                .await?
                .into_iter()
                .map(Into::into)
                .collect();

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
                for error in errors {
                    self.add_error_in_tx(&mut tx, import_id, &error).await?;
                }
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

    async fn add_error_in_tx(
        &self,
        tx: &mut DbTransaction<'_>,
        import_id: ImportId,
        error: &ImportErrorRecord,
    ) -> Result<(), ImportError> {
        sqlx::query(
            r#"INSERT INTO import_errors (id, import_id, row_number, error, raw_payload, created_at)
               SELECT $1, $2, $3, $4, $5, $6
               WHERE NOT EXISTS (
                   SELECT 1 FROM import_errors
                   WHERE import_id = $2
                     AND row_number IS NOT DISTINCT FROM $3
                     AND error = $4
                     AND raw_payload IS NOT DISTINCT FROM $5
               )"#,
        )
        .bind(Uuid::new_v4())
        .bind(import_id.0)
        .bind(error.row_number)
        .bind(&error.error)
        .bind(&error.raw_payload)
        .bind(DbTimestamp::now())
        .execute(&mut **tx)
        .await?;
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
