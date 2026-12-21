use crate::catalog::domain::{AmountPer100g, ExternalSource};
use crate::shared::amount::Amount;
use async_trait::async_trait;
use chrono::{DateTime, Utc};
use serde_json;
use std::str::FromStr;
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ImportId(pub Uuid);

impl Default for ImportId {
    fn default() -> Self {
        Self::new()
    }
}

impl ImportId {
    pub fn new() -> Self {
        Self(Uuid::new_v4())
    }
}

impl From<Uuid> for ImportId {
    fn from(id: Uuid) -> Self {
        Self(id)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImportStatus {
    Pending,
    Running,
    Committed,
    Failed,
}

impl ImportStatus {
    pub fn as_str(&self) -> &'static str {
        match self {
            ImportStatus::Pending => "pending",
            ImportStatus::Running => "running",
            ImportStatus::Committed => "committed",
            ImportStatus::Failed => "failed",
        }
    }
}

impl FromStr for ImportStatus {
    type Err = String;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "pending" => Ok(ImportStatus::Pending),
            "running" => Ok(ImportStatus::Running),
            "committed" => Ok(ImportStatus::Committed),
            "failed" => Ok(ImportStatus::Failed),
            _ => Err(format!("invalid import status: {s}")),
        }
    }
}

#[derive(Debug, Clone)]
pub struct ImportJob {
    pub id: ImportId,
    pub source: String,
    pub status: ImportStatus,
    pub created_by: Option<Uuid>,
    pub created_at: DateTime<Utc>,
    pub committed_at: Option<DateTime<Utc>>,
    pub failed_at: Option<DateTime<Utc>>,
}

impl ImportJob {
    pub fn new(source: String, created_by: Option<Uuid>) -> Self {
        Self {
            id: ImportId::new(),
            source,
            status: ImportStatus::Pending,
            created_by,
            created_at: Utc::now(),
            committed_at: None,
            failed_at: None,
        }
    }

    /// Rows may only be staged while the job is pending.
    pub fn ensure_stageable(&self, what: &str) -> Result<(), ImportError> {
        if self.status != ImportStatus::Pending {
            return Err(ImportError::InvalidStatus(format!(
                "can only stage {what} on a pending import"
            )));
        }
        Ok(())
    }
}

#[derive(Debug, Clone)]
pub struct StagedImportProduct {
    pub source: String,
    pub source_id: String,
    pub barcode: Option<String>,
    pub name: String,
    pub brand: Option<String>,
    pub categories: Vec<String>,
    pub raw_payload: Option<serde_json::Value>,
    pub row_number: Option<i32>,
}

impl StagedImportProduct {
    pub fn validate(&self) -> Result<(), String> {
        ExternalSource::from_str(&self.source)?;
        if self.source_id.trim().is_empty() {
            return Err("source_id is required".into());
        }
        if self.name.trim().is_empty() {
            return Err("name is required".into());
        }
        Ok(())
    }
}

#[derive(Debug, Clone)]
pub struct StagedImportServing {
    pub source: String,
    pub source_id: String,
    pub unit: String,
    pub grams_per_unit: Amount,
    pub raw_payload: Option<serde_json::Value>,
    pub row_number: Option<i32>,
}

impl StagedImportServing {
    pub fn validate(&self) -> Result<(), String> {
        ExternalSource::from_str(&self.source)?;
        if self.source_id.trim().is_empty() {
            return Err("source_id is required".into());
        }
        if self.unit.trim().is_empty() {
            return Err("unit is required".into());
        }
        if self.grams_per_unit <= Amount::ZERO {
            return Err("grams_per_unit must be positive".into());
        }
        Ok(())
    }
}

#[derive(Debug, Clone)]
pub struct StagedImportNutrient {
    pub source: String,
    pub source_id: String,
    pub nutrient_code: String,
    pub amount_per_100g: Amount,
    pub raw_payload: Option<serde_json::Value>,
    pub row_number: Option<i32>,
}

impl StagedImportNutrient {
    pub fn validate(&self) -> Result<(), String> {
        ExternalSource::from_str(&self.source)?;
        if self.source_id.trim().is_empty() {
            return Err("source_id is required".into());
        }
        if self.nutrient_code.trim().is_empty() {
            return Err("nutrient_code is required".into());
        }
        AmountPer100g::new(self.amount_per_100g).map_err(|e| e.to_string())?;
        Ok(())
    }
}

#[derive(Debug, Clone)]
pub struct ImportErrorRecord {
    pub row_number: Option<i32>,
    pub error: String,
    pub raw_payload: Option<serde_json::Value>,
}

#[derive(Debug, thiserror::Error)]
pub enum ImportError {
    #[error("not_found: {0}")]
    NotFound(String),
    #[error("invalid_status: {0}")]
    InvalidStatus(String),
    #[error("validation: {0}")]
    Validation(String),
    #[error("database: {0}")]
    Database(#[from] sqlx::Error),
    #[error("catalog: {0}")]
    Catalog(String),
}

#[derive(Debug, Clone)]
pub struct ImportCommitResult {
    pub products_created: i64,
    pub products_updated: i64,
    pub nutrients_written: i64,
    pub servings_written: i64,
    pub errors_logged: i64,
}

#[derive(Debug, Clone, Default)]
pub struct StagedImportBatch {
    pub products: Vec<StagedImportProduct>,
    pub nutrients: Vec<StagedImportNutrient>,
    pub servings: Vec<StagedImportServing>,
}

#[derive(Debug, Clone)]
pub enum ImportCommitOutcome {
    Committed {
        result: ImportCommitResult,
        errors: Vec<ImportErrorRecord>,
    },
    Failed,
}

#[async_trait]
pub trait ImportRepo: Send + Sync {
    async fn create_job(&self, job: &ImportJob) -> Result<(), ImportError>;
    async fn find_job(&self, id: ImportId) -> Result<Option<ImportJob>, ImportError>;
    async fn stage_foods(
        &self,
        import_id: ImportId,
        foods: &[StagedImportProduct],
        errors: &[ImportErrorRecord],
    ) -> Result<(), ImportError>;
    async fn stage_nutrients(
        &self,
        import_id: ImportId,
        nutrients: &[StagedImportNutrient],
        errors: &[ImportErrorRecord],
    ) -> Result<(), ImportError>;
    async fn stage_servings(
        &self,
        import_id: ImportId,
        servings: &[StagedImportServing],
        errors: &[ImportErrorRecord],
    ) -> Result<(), ImportError>;
    async fn prepare_commit(&self, import_id: ImportId) -> Result<StagedImportBatch, ImportError>;
    async fn finish_commit(
        &self,
        import_id: ImportId,
        outcome: ImportCommitOutcome,
    ) -> Result<(), ImportError>;
    async fn get_errors(&self, import_id: ImportId) -> Result<Vec<ImportErrorRecord>, ImportError>;
}

#[cfg(test)]
mod tests {
    use super::*;

    fn product(source: &str, source_id: &str, name: &str) -> StagedImportProduct {
        StagedImportProduct {
            source: source.into(),
            source_id: source_id.into(),
            barcode: None,
            name: name.into(),
            brand: None,
            categories: vec![],
            raw_payload: None,
            row_number: Some(1),
        }
    }

    fn nutrient(
        source: &str,
        source_id: &str,
        nutrient_code: &str,
        amount_per_100g: Amount,
    ) -> StagedImportNutrient {
        StagedImportNutrient {
            source: source.into(),
            source_id: source_id.into(),
            nutrient_code: nutrient_code.into(),
            amount_per_100g,
            raw_payload: None,
            row_number: Some(1),
        }
    }

    fn serving(
        source: &str,
        source_id: &str,
        unit: &str,
        grams_per_unit: Amount,
    ) -> StagedImportServing {
        StagedImportServing {
            source: source.into(),
            source_id: source_id.into(),
            unit: unit.into(),
            grams_per_unit,
            raw_payload: None,
            row_number: Some(1),
        }
    }

    fn expected(message: Option<&str>) -> Result<(), String> {
        match message {
            Some(message) => Err(message.into()),
            None => Ok(()),
        }
    }

    #[test]
    fn ensure_stageable_is_ok_only_for_pending_and_names_the_stage() {
        for what in ["foods", "nutrients", "servings"] {
            let mut job = ImportJob::new("USDA".into(), None);
            assert!(job.ensure_stageable(what).is_ok());

            for status in [
                ImportStatus::Running,
                ImportStatus::Committed,
                ImportStatus::Failed,
            ] {
                job.status = status;
                match job.ensure_stageable(what) {
                    Err(ImportError::InvalidStatus(message)) => assert_eq!(
                        message,
                        format!("can only stage {what} on a pending import")
                    ),
                    other => panic!("expected invalid status for {status:?}, got {other:?}"),
                }
            }
        }
    }

    #[test]
    fn staged_import_product_validate_reports_first_failure() {
        let cases = [
            ("BAD", "", "", Some("invalid source: BAD")),
            ("OFF", "  ", "", Some("source_id is required")),
            ("OFF", "  ", "  ", Some("source_id is required")),
            ("OFF", "x", "  ", Some("name is required")),
            ("OFF", "x", "Food", None),
        ];

        for (source, source_id, name, message) in cases {
            assert_eq!(
                product(source, source_id, name).validate(),
                expected(message),
                "source={source:?} source_id={source_id:?} name={name:?}"
            );
        }
    }

    #[test]
    fn staged_import_nutrient_validate_reports_first_failure() {
        let negative = Amount::from_scaled(-1, 0);
        let cases = [
            ("BAD", "", "", negative, Some("invalid source: BAD")),
            (
                "OFF",
                "  ",
                "ENERGY_KCAL",
                Amount::ONE,
                Some("source_id is required"),
            ),
            ("OFF", "  ", "  ", negative, Some("source_id is required")),
            (
                "OFF",
                "  ",
                "ENERGY_KCAL",
                negative,
                Some("source_id is required"),
            ),
            (
                "OFF",
                "x",
                "  ",
                negative,
                Some("nutrient_code is required"),
            ),
            (
                "OFF",
                "x",
                "ENERGY_KCAL",
                negative,
                Some("validation: nutrient amount must be non-negative"),
            ),
            ("OFF", "x", "ENERGY_KCAL", Amount::ONE, None),
        ];

        for (source, source_id, nutrient_code, amount, message) in cases {
            assert_eq!(
                nutrient(source, source_id, nutrient_code, amount).validate(),
                expected(message),
                "source={source:?} source_id={source_id:?} code={nutrient_code:?} amount={amount:?}"
            );
        }
    }

    #[test]
    fn staged_import_serving_validate_reports_first_failure() {
        let negative = Amount::from_scaled(-1, 0);
        let cases = [
            ("BAD", "", "", Amount::ONE, Some("invalid source: BAD")),
            (
                "OFF",
                "  ",
                "cup",
                Amount::ONE,
                Some("source_id is required"),
            ),
            ("OFF", "x", "  ", Amount::ONE, Some("unit is required")),
            ("OFF", "x", "  ", Amount::ZERO, Some("unit is required")),
            (
                "OFF",
                "  ",
                "cup",
                Amount::ZERO,
                Some("source_id is required"),
            ),
            (
                "OFF",
                "x",
                "cup",
                Amount::ZERO,
                Some("grams_per_unit must be positive"),
            ),
            (
                "OFF",
                "x",
                "cup",
                negative,
                Some("grams_per_unit must be positive"),
            ),
            ("OFF", "x", "cup", Amount::ONE, None),
        ];

        for (source, source_id, unit, grams, message) in cases {
            assert_eq!(
                serving(source, source_id, unit, grams).validate(),
                expected(message),
                "source={source:?} source_id={source_id:?} unit={unit:?} grams={grams:?}"
            );
        }
    }
}
