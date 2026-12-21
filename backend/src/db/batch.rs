//! Shared batch-write helpers for repositories in every context.
//!
//! They resolve nutrient codes against the shared `nutrients` catalog table
//! and execute multi-row inserts in bounded chunks. Contexts map
//! [`NutrientIdError`] into their own error type through `From` impls next to
//! those error definitions.

use std::collections::HashMap;

use sea_query::{Expr, ExprTrait, Iden, InsertStatement, Query};
use sea_query_sqlx::SqlxBinder;
use uuid::Uuid;

use super::{DbTransaction, QB};

/// Failure while resolving nutrient codes to catalog ids.
#[derive(Debug, thiserror::Error)]
pub enum NutrientIdError {
    #[error(transparent)]
    Database(#[from] sqlx::Error),
    #[error("{0}")]
    UnknownCode(String),
}

/// Iden for the shared `nutrients` catalog table.
#[derive(Iden)]
enum Nutrients {
    Table,
    Id,
    Code,
}

/// Resolve a list of nutrient codes (one entry per snapshot, duplicates
/// allowed) to their database ids, validating that every code exists.
///
/// Returns a map from code to nutrient id. The `entity` label is used in the
/// validation error message (e.g. `"food log snapshot"` / `"product"`).
pub async fn resolve_nutrient_ids(
    tx: &mut DbTransaction<'_>,
    codes: &[String],
    entity: &str,
) -> Result<HashMap<String, Uuid>, NutrientIdError> {
    if codes.is_empty() {
        return Ok(HashMap::new());
    }

    // Unique codes for the lookup query.
    let mut unique_codes: Vec<String> = codes.to_vec();
    unique_codes.sort();
    unique_codes.dedup();

    let (sql, values) = Query::select()
        .columns([Nutrients::Code, Nutrients::Id])
        .from(Nutrients::Table)
        .and_where(Expr::col(Nutrients::Code).is_in(unique_codes.to_vec()))
        .to_owned()
        .build_sqlx(QB);
    let rows: Vec<(String, Uuid)> =
        sqlx::query_as_with::<_, (String, Uuid), _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .fetch_all(&mut **tx)
            .await?;
    let nutrient_ids: HashMap<String, Uuid> = rows.into_iter().collect();

    // Validate that every snapshot's code resolved.
    let resolved_count = codes
        .iter()
        .filter(|c| nutrient_ids.contains_key(c.as_str()))
        .count();
    if resolved_count != codes.len() {
        return Err(NutrientIdError::UnknownCode(format!(
            "unknown nutrient code in {} (expected {} rows, inserted {})",
            entity,
            codes.len(),
            resolved_count
        )));
    }

    Ok(nutrient_ids)
}

/// Execute a multi-row insert in bounded chunks, returning the total number
/// of rows affected.
///
/// `total` is the number of logical rows. `build(start, end)` produces the
/// `InsertStatement` for the slice `[start..end]` (it may capture the data
/// and resolved id map by reference). `chunk_size` caps rows per statement.
pub async fn insert_chunked<F>(
    tx: &mut DbTransaction<'_>,
    total: usize,
    chunk_size: usize,
    mut build: F,
) -> Result<usize, sqlx::Error>
where
    F: FnMut(usize, usize) -> InsertStatement,
{
    if total == 0 {
        return Ok(0);
    }

    let mut written: usize = 0;
    let mut start = 0;
    while start < total {
        let end = (start + chunk_size).min(total);
        let statement = build(start, end);
        let (sql, values) = statement.build_sqlx(QB);
        let result = sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut **tx)
            .await?;
        written += result.rows_affected() as usize;
        start = end;
    }
    Ok(written)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::error::CatalogError;
    use crate::db::DbPool;
    use crate::journal::error::JournalError;

    #[test]
    fn nutrient_id_error_maps_to_each_context() {
        let message = "unknown nutrient code in product (expected 1 rows, inserted 0)";

        let catalog_error = CatalogError::from(NutrientIdError::UnknownCode(message.to_owned()));
        match catalog_error {
            CatalogError::Validation(value) => assert_eq!(value, message),
            other => panic!("expected CatalogError::Validation, got {other:?}"),
        }

        let journal_error = JournalError::from(NutrientIdError::UnknownCode(message.to_owned()));
        match journal_error {
            JournalError::Validation(value) => assert_eq!(value, message),
            other => panic!("expected JournalError::Validation, got {other:?}"),
        }

        let catalog_error = CatalogError::from(NutrientIdError::Database(sqlx::Error::RowNotFound));
        assert!(matches!(
            catalog_error,
            CatalogError::Database(sqlx::Error::RowNotFound)
        ));

        let journal_error = JournalError::from(NutrientIdError::Database(sqlx::Error::RowNotFound));
        assert!(matches!(
            journal_error,
            JournalError::Database(sqlx::Error::RowNotFound)
        ));
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn resolve_nutrient_ids_counts_snapshot_occurrences(pool: DbPool) {
        let mut tx = crate::db::begin_write(&pool).await.expect("begin write");
        let codes = vec!["ENERGY_KCAL".to_owned(), "ENERGY_KCAL".to_owned()];

        let resolved = resolve_nutrient_ids(&mut tx, &codes, "product")
            .await
            .expect("duplicate known codes resolve");

        // One map entry, but the resolved count is per snapshot occurrence.
        assert_eq!(resolved.len(), 1);
        assert!(resolved.contains_key("ENERGY_KCAL"));
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn resolve_nutrient_ids_reports_unknown_code_among_duplicates(pool: DbPool) {
        let mut tx = crate::db::begin_write(&pool).await.expect("begin write");
        let codes = vec![
            "ENERGY_KCAL".to_owned(),
            "ENERGY_KCAL".to_owned(),
            "NOT_A_CODE".to_owned(),
        ];

        let error = resolve_nutrient_ids(&mut tx, &codes, "product")
            .await
            .expect_err("unknown code must be rejected");

        match error {
            NutrientIdError::UnknownCode(message) => assert_eq!(
                message,
                "unknown nutrient code in product (expected 3 rows, inserted 2)"
            ),
            other => panic!("expected NutrientIdError::UnknownCode, got {other:?}"),
        }
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn resolve_nutrient_ids_returns_empty_map_for_no_codes(pool: DbPool) {
        let mut tx = crate::db::begin_write(&pool).await.expect("begin write");

        let resolved = resolve_nutrient_ids(&mut tx, &[], "product")
            .await
            .expect("no codes resolve to an empty map");

        assert!(resolved.is_empty());
    }

    #[derive(Iden)]
    enum Units {
        Table,
        Code,
        Name,
        Kind,
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn insert_chunked_accumulates_rows_and_reports_every_chunk_range(pool: DbPool) {
        let mut tx = crate::db::begin_write(&pool).await.expect("begin write");
        let ranges = std::cell::RefCell::new(Vec::new());

        let written = insert_chunked(&mut tx, 101, 100, |start, end| {
            ranges.borrow_mut().push((start, end));
            let mut statement = Query::insert();
            statement
                .into_table(Units::Table)
                .columns([Units::Code, Units::Name, Units::Kind]);
            for index in start..end {
                statement.values_panic([
                    format!("unit-{index}").into(),
                    format!("Unit {index}").into(),
                    "mass".to_owned().into(),
                ]);
            }
            statement
        })
        .await
        .expect("insert chunks");

        assert_eq!(written, 101, "rows affected must accumulate across chunks");
        assert_eq!(*ranges.borrow(), vec![(0, 100), (100, 101)]);

        tx.commit().await.expect("commit");
        let stored: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM units WHERE code LIKE 'unit-%'")
            .fetch_one(&pool)
            .await
            .expect("count units");
        assert_eq!(stored, 101);
    }
}
