use chrono::NaiveDate;

use crate::shared::amount::Amount;

use crate::catalog::domain::{NutrientCode, UnitCode};
use crate::journal::error::JournalError;
use crate::journal::food_log::domain::{FoodLog, FoodLogItemSnapshot};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NutrientDetailsSection {
    Overview,
    Carbohydrates,
    Fats,
    Limits,
    VitaminsMinerals,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NutrientGuidanceKind {
    Informational,
    Adequacy,
    Maximum,
}

/// A value object in an immutable, authoritative nutrition-details specification.
#[derive(Debug, Clone, PartialEq)]
pub struct NutrientGuidance {
    nutrient_code: NutrientCode,
    display_name: String,
    unit: UnitCode,
    section: NutrientDetailsSection,
    kind: NutrientGuidanceKind,
    reference_amount: Option<Amount>,
}

impl NutrientGuidance {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        nutrient_code: NutrientCode,
        display_name: impl Into<String>,
        unit: UnitCode,
        section: NutrientDetailsSection,
        kind: NutrientGuidanceKind,
        reference_amount: Option<Amount>,
    ) -> Result<Self, JournalError> {
        match (kind, reference_amount) {
            (NutrientGuidanceKind::Informational, None) => {}
            (NutrientGuidanceKind::Informational, Some(_)) => {
                return Err(JournalError::Validation(
                    "informational nutrient guidance cannot have a reference amount".into(),
                ));
            }
            (_, Some(amount)) if amount > Amount::ZERO => {}
            _ => {
                return Err(JournalError::Validation(
                    "adequacy and maximum nutrient guidance require a positive reference amount"
                        .into(),
                ));
            }
        }
        Ok(Self {
            nutrient_code,
            display_name: display_name.into(),
            unit,
            section,
            kind,
            reference_amount,
        })
    }

    pub fn nutrient_code(&self) -> &NutrientCode {
        &self.nutrient_code
    }
    pub fn display_name(&self) -> &str {
        &self.display_name
    }
    pub fn unit(&self) -> &UnitCode {
        &self.unit
    }
    pub fn section(&self) -> NutrientDetailsSection {
        self.section
    }
    pub fn kind(&self) -> NutrientGuidanceKind {
        self.kind
    }
    pub fn reference_amount(&self) -> Option<Amount> {
        self.reference_amount
    }
}

/// The static FDA-backed configuration aggregate used to derive nutrition details.
#[derive(Debug, Clone, PartialEq)]
pub struct NutrientGuidanceSet {
    code: String,
    name: String,
    authority: String,
    jurisdiction: String,
    population_label: String,
    source_url: String,
    guidance: Vec<NutrientGuidance>,
}

impl NutrientGuidanceSet {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        code: impl Into<String>,
        name: impl Into<String>,
        authority: impl Into<String>,
        jurisdiction: impl Into<String>,
        population_label: impl Into<String>,
        source_url: impl Into<String>,
        guidance: Vec<NutrientGuidance>,
    ) -> Result<Self, JournalError> {
        if guidance.is_empty() {
            return Err(JournalError::Validation(
                "nutrient guidance set must contain at least one entry".into(),
            ));
        }
        let mut codes = std::collections::HashSet::new();
        if guidance
            .iter()
            .any(|entry| !codes.insert(entry.nutrient_code().0.clone()))
        {
            return Err(JournalError::Validation(
                "nutrient guidance set cannot contain duplicate nutrient codes".into(),
            ));
        }
        Ok(Self {
            code: code.into(),
            name: name.into(),
            authority: authority.into(),
            jurisdiction: jurisdiction.into(),
            population_label: population_label.into(),
            source_url: source_url.into(),
            guidance,
        })
    }
    pub fn code(&self) -> &str {
        &self.code
    }
    pub fn name(&self) -> &str {
        &self.name
    }
    pub fn authority(&self) -> &str {
        &self.authority
    }
    pub fn jurisdiction(&self) -> &str {
        &self.jurisdiction
    }
    pub fn population_label(&self) -> &str {
        &self.population_label
    }
    pub fn source_url(&self) -> &str {
        &self.source_url
    }
    pub fn guidance(&self) -> &[NutrientGuidance] {
        &self.guidance
    }
}

pub trait NutrientGuidanceRepo: Send + Sync {
    fn current(&self) -> NutrientGuidanceSet;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NutrientCoverage {
    None,
    Partial,
    Complete,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NutritionDetailsStatus {
    NoData,
    PartialData,
    Available,
    BelowReference,
    MetReference,
    WithinLimit,
    OverLimit,
}

#[derive(Debug, Clone, PartialEq)]
pub struct NutritionDetailsEntry {
    pub guidance: NutrientGuidance,
    pub known_amount: Option<Amount>,
    pub items_with_data: usize,
    pub coverage: NutrientCoverage,
    pub status: NutritionDetailsStatus,
}
#[derive(Debug, Clone, PartialEq)]
pub struct NutritionDetails {
    pub date: NaiveDate,
    pub guidance_set: NutrientGuidanceSet,
    pub logged_items: usize,
    pub nutrients: Vec<NutritionDetailsEntry>,
}

pub fn nutrition_details_from_logs(
    date: NaiveDate,
    guidance_set: NutrientGuidanceSet,
    logs: Vec<FoodLog>,
) -> NutritionDetails {
    let logged_items = logs.len();
    let nutrients = guidance_set
        .guidance()
        .iter()
        .map(|guidance| detail_entry_from_logs(guidance, &logs))
        .collect();
    NutritionDetails {
        date,
        guidance_set,
        logged_items,
        nutrients,
    }
}

fn detail_entry_from_logs(guidance: &NutrientGuidance, logs: &[FoodLog]) -> NutritionDetailsEntry {
    let mut amount = Amount::ZERO;
    let mut items_with_data = 0;
    for log in logs {
        let mut item_has_data = false;
        for snapshot in log.nutrient_snapshots() {
            if snapshot.nutrient_code == *guidance.nutrient_code()
                && snapshot.unit == *guidance.unit()
            {
                amount = amount.saturating_add(snapshot.amount);
                item_has_data = true;
            }
        }
        if item_has_data {
            items_with_data += 1;
        }
    }
    let has_meal_log = logs
        .iter()
        .any(|log| matches!(log.item(), FoodLogItemSnapshot::Meal { .. }));
    let coverage = match (logs.len(), items_with_data, has_meal_log) {
        (_, 0, _) => NutrientCoverage::None,
        (count, items, false) if count == items => NutrientCoverage::Complete,
        _ => NutrientCoverage::Partial,
    };
    // Day totals are compared (and reported) at canonical 6dp: f64
    // summation can land an ulp under a threshold (27.999999999999996
    // for a true 28) that decimal summation met exactly.
    let known_amount = (items_with_data > 0).then_some(amount.round_dp(6));
    let status = status_for(guidance, known_amount, coverage);
    NutritionDetailsEntry {
        guidance: guidance.clone(),
        known_amount,
        items_with_data,
        coverage,
        status,
    }
}

fn status_for(
    guidance: &NutrientGuidance,
    known_amount: Option<Amount>,
    coverage: NutrientCoverage,
) -> NutritionDetailsStatus {
    let Some(amount) = known_amount else {
        return NutritionDetailsStatus::NoData;
    };
    match guidance.kind() {
        NutrientGuidanceKind::Informational if coverage == NutrientCoverage::Complete => {
            NutritionDetailsStatus::Available
        }
        NutrientGuidanceKind::Informational => NutritionDetailsStatus::PartialData,
        NutrientGuidanceKind::Adequacy
            if amount.round_dp(6)
                >= guidance
                    .reference_amount()
                    .expect("validated guidance")
                    .round_dp(6) =>
        {
            NutritionDetailsStatus::MetReference
        }
        NutrientGuidanceKind::Adequacy if coverage == NutrientCoverage::Partial => {
            NutritionDetailsStatus::PartialData
        }
        NutrientGuidanceKind::Adequacy => NutritionDetailsStatus::BelowReference,
        NutrientGuidanceKind::Maximum
            if amount.round_dp(6)
                > guidance
                    .reference_amount()
                    .expect("validated guidance")
                    .round_dp(6) =>
        {
            NutritionDetailsStatus::OverLimit
        }
        NutrientGuidanceKind::Maximum if coverage == NutrientCoverage::Partial => {
            NutritionDetailsStatus::PartialData
        }
        NutrientGuidanceKind::Maximum => NutritionDetailsStatus::WithinLimit,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::domain::ProductId;
    use crate::journal::food_log::domain::{FoodLogId, FoodLogNutrientSnapshot};
    use crate::journal::meal::domain::MealId;
    use chrono::Utc;
    use uuid::Uuid;

    fn date() -> NaiveDate {
        NaiveDate::from_ymd_opt(2026, 8, 14).unwrap()
    }
    fn log(snapshots: Vec<(&str, Amount, &str)>) -> FoodLog {
        log_with(
            Uuid::new_v4(),
            FoodLogItemSnapshot::Product {
                id: ProductId::new(),
                name: "Test food".into(),
                brand: None,
            },
            snapshots,
        )
    }

    fn log_with(
        user_id: Uuid,
        item: FoodLogItemSnapshot,
        snapshots: Vec<(&str, Amount, &str)>,
    ) -> FoodLog {
        let now = Utc::now();
        FoodLog::restore(
            FoodLogId::new(),
            user_id,
            date(),
            None,
            None,
            item,
            Amount::ONE,
            UnitCode("g".into()),
            snapshots
                .into_iter()
                .map(|(code, amount, unit)| FoodLogNutrientSnapshot {
                    nutrient_code: NutrientCode(code.into()),
                    amount,
                    unit: UnitCode(unit.into()),
                })
                .collect(),
            None,
            None,
            None,
            now,
            now,
        )
    }
    fn guidance(
        code: &str,
        name: &str,
        unit: &str,
        section: NutrientDetailsSection,
        kind: NutrientGuidanceKind,
        amount: Option<Amount>,
    ) -> NutrientGuidance {
        NutrientGuidance::new(
            NutrientCode(code.into()),
            name,
            UnitCode(unit.into()),
            section,
            kind,
            amount,
        )
        .expect("test nutrient guidance must be valid")
    }

    /// The entries of the static FDA set that these tests exercise.
    fn set() -> NutrientGuidanceSet {
        NutrientGuidanceSet::new(
            "us_fda_dv_adult_2020",
            "FDA Nutrition Facts Daily Values",
            "U.S. Food and Drug Administration",
            "US",
            "Adults and children 4 years and older",
            "https://www.fda.gov/food/nutrition-facts-label/daily-value-nutrition-and-supplement-facts-labels",
            vec![
                guidance(
                    "ENERGY_KCAL",
                    "Energy",
                    "kcal",
                    NutrientDetailsSection::Overview,
                    NutrientGuidanceKind::Informational,
                    None,
                ),
                guidance(
                    "FIBER_G",
                    "Dietary Fiber",
                    "g",
                    NutrientDetailsSection::Carbohydrates,
                    NutrientGuidanceKind::Adequacy,
                    Some(Amount::from(28)),
                ),
                guidance(
                    "SUGAR_G",
                    "Total Sugars",
                    "g",
                    NutrientDetailsSection::Carbohydrates,
                    NutrientGuidanceKind::Informational,
                    None,
                ),
                guidance(
                    "SODIUM_MG",
                    "Sodium",
                    "mg",
                    NutrientDetailsSection::Limits,
                    NutrientGuidanceKind::Maximum,
                    Some(Amount::from(2300)),
                ),
            ],
        )
        .expect("test nutrient guidance must be valid")
    }
    fn entry<'a>(report: &'a NutritionDetails, code: &str) -> &'a NutritionDetailsEntry {
        report
            .nutrients
            .iter()
            .find(|entry| entry.guidance.nutrient_code().0 == code)
            .unwrap()
    }

    #[test]
    fn guidance_enforces_reference_invariants() {
        let code = NutrientCode("IRON_MG".into());
        let unit = UnitCode("mg".into());
        assert!(
            NutrientGuidance::new(
                code.clone(),
                "Iron",
                unit.clone(),
                NutrientDetailsSection::VitaminsMinerals,
                NutrientGuidanceKind::Informational,
                Some(Amount::ONE)
            )
            .is_err()
        );
        assert!(
            NutrientGuidance::new(
                code.clone(),
                "Iron",
                unit.clone(),
                NutrientDetailsSection::VitaminsMinerals,
                NutrientGuidanceKind::Adequacy,
                None
            )
            .is_err()
        );
        assert!(
            NutrientGuidance::new(
                code,
                "Iron",
                unit,
                NutrientDetailsSection::VitaminsMinerals,
                NutrientGuidanceKind::Maximum,
                Some(Amount::ZERO)
            )
            .is_err()
        );
    }

    #[test]
    fn complete_informational_data_is_available_and_explicit_zero_is_data() {
        let report = nutrition_details_from_logs(
            date(),
            set(),
            vec![log(vec![("SUGAR_G", Amount::ZERO, "g")])],
        );
        let sugar = entry(&report, "SUGAR_G");
        assert_eq!(sugar.known_amount, Some(Amount::ZERO));
        assert_eq!(sugar.coverage, NutrientCoverage::Complete);
        assert_eq!(sugar.status, NutritionDetailsStatus::Available);
    }

    #[test]
    fn no_snapshots_report_no_data() {
        let report = nutrition_details_from_logs(date(), set(), vec![log(vec![])]);

        let energy = entry(&report, "ENERGY_KCAL");
        assert_eq!(energy.known_amount, None);
        assert_eq!(energy.coverage, NutrientCoverage::None);
        assert_eq!(energy.status, NutritionDetailsStatus::NoData);
    }

    #[test]
    fn informational_nutrient_with_partial_items_is_partial_data() {
        let report = nutrition_details_from_logs(
            date(),
            set(),
            vec![log(vec![("SUGAR_G", Amount::from(5), "g")]), log(vec![])],
        );

        let sugar = entry(&report, "SUGAR_G");
        assert_eq!(sugar.known_amount, Some(Amount::from(5)));
        assert_eq!(sugar.coverage, NutrientCoverage::Partial);
        assert_eq!(sugar.status, NutritionDetailsStatus::PartialData);
    }

    #[test]
    fn adequacy_status_tracks_reference_threshold_with_complete_coverage() {
        let below = nutrition_details_from_logs(
            date(),
            set(),
            vec![log(vec![("FIBER_G", Amount::from(27), "g")])],
        );
        let fiber = entry(&below, "FIBER_G");
        assert_eq!(fiber.coverage, NutrientCoverage::Complete);
        assert_eq!(fiber.status, NutritionDetailsStatus::BelowReference);

        for amount in [Amount::from(28), Amount::from(30)] {
            let report = nutrition_details_from_logs(
                date(),
                set(),
                vec![log(vec![("FIBER_G", amount, "g")])],
            );
            assert_eq!(
                entry(&report, "FIBER_G").status,
                NutritionDetailsStatus::MetReference
            );
        }
    }

    #[test]
    fn adequacy_partial_coverage_status_tracks_amount_threshold() {
        let below = nutrition_details_from_logs(
            date(),
            set(),
            vec![log(vec![("FIBER_G", Amount::from(10), "g")]), log(vec![])],
        );

        let fiber = entry(&below, "FIBER_G");
        assert_eq!(fiber.known_amount, Some(Amount::from(10)));
        assert_eq!(fiber.coverage, NutrientCoverage::Partial);
        assert_eq!(fiber.status, NutritionDetailsStatus::PartialData);

        let at_reference = nutrition_details_from_logs(
            date(),
            set(),
            vec![log(vec![("FIBER_G", Amount::from(28), "g")]), log(vec![])],
        );

        let fiber = entry(&at_reference, "FIBER_G");
        assert_eq!(fiber.coverage, NutrientCoverage::Partial);
        assert_eq!(fiber.status, NutritionDetailsStatus::MetReference);
    }

    #[test]
    fn adequacy_threshold_uses_canonical_6dp_for_ulp_below_totals() {
        // A stored snapshot computed a hair under the 28g reference
        // (27.999999999999996) is a true 28 at canonical precision and
        // must meet the reference, not report BelowReference.
        let artifact: Amount = "27.999999999999996".parse().unwrap();
        let report =
            nutrition_details_from_logs(date(), set(), vec![log(vec![("FIBER_G", artifact, "g")])]);
        let fiber = entry(&report, "FIBER_G");
        assert_eq!(
            fiber.known_amount.map(|a| a.to_canonical_string()),
            Some("28".to_string())
        );
        assert_eq!(fiber.status, NutritionDetailsStatus::MetReference);

        // Genuinely below at canonical precision still reports below.
        let below: Amount = "27.9999994".parse().unwrap();
        let report =
            nutrition_details_from_logs(date(), set(), vec![log(vec![("FIBER_G", below, "g")])]);
        assert_eq!(
            entry(&report, "FIBER_G").status,
            NutritionDetailsStatus::BelowReference
        );
    }

    #[test]
    fn maximum_threshold_uses_canonical_6dp_for_ulp_over_totals() {
        // 2300.0000004 canonicalizes to the 2300 limit (within limit);
        // 2300.000001 is genuinely over at 6dp.
        let at_limit: Amount = "2300.0000004".parse().unwrap();
        let report = nutrition_details_from_logs(
            date(),
            set(),
            vec![log(vec![("SODIUM_MG", at_limit, "mg")])],
        );
        assert_eq!(
            entry(&report, "SODIUM_MG").status,
            NutritionDetailsStatus::WithinLimit
        );

        let over: Amount = "2300.000001".parse().unwrap();
        let report =
            nutrition_details_from_logs(date(), set(), vec![log(vec![("SODIUM_MG", over, "mg")])]);
        assert_eq!(
            entry(&report, "SODIUM_MG").status,
            NutritionDetailsStatus::OverLimit
        );
    }

    #[test]
    fn maximum_status_tracks_reference_threshold_with_complete_coverage() {
        let over = nutrition_details_from_logs(
            date(),
            set(),
            vec![log(vec![("SODIUM_MG", Amount::from(2301), "mg")])],
        );
        let sodium = entry(&over, "SODIUM_MG");
        assert_eq!(sodium.coverage, NutrientCoverage::Complete);
        assert_eq!(sodium.status, NutritionDetailsStatus::OverLimit);

        for amount in [Amount::from(2300), Amount::from(1000)] {
            let report = nutrition_details_from_logs(
                date(),
                set(),
                vec![log(vec![("SODIUM_MG", amount, "mg")])],
            );
            assert_eq!(
                entry(&report, "SODIUM_MG").status,
                NutritionDetailsStatus::WithinLimit
            );
        }
    }

    #[test]
    fn maximum_partial_coverage_status_tracks_amount_threshold() {
        let report = nutrition_details_from_logs(
            date(),
            set(),
            vec![
                log(vec![("SODIUM_MG", Amount::from(1000), "mg")]),
                log(vec![]),
            ],
        );

        let sodium = entry(&report, "SODIUM_MG");
        assert_eq!(sodium.known_amount, Some(Amount::from(1000)));
        assert_eq!(sodium.coverage, NutrientCoverage::Partial);
        assert_eq!(sodium.status, NutritionDetailsStatus::PartialData);

        let over = nutrition_details_from_logs(
            date(),
            set(),
            vec![
                log(vec![("SODIUM_MG", Amount::from(2301), "mg")]),
                log(vec![]),
            ],
        );

        let sodium = entry(&over, "SODIUM_MG");
        assert_eq!(sodium.coverage, NutrientCoverage::Partial);
        assert_eq!(sodium.status, NutritionDetailsStatus::OverLimit);
    }

    #[test]
    fn meal_log_with_complete_item_data_is_still_partial_coverage() {
        let meal_log = log_with(
            Uuid::new_v4(),
            FoodLogItemSnapshot::Meal {
                id: MealId::new(),
                name: "Test meal".into(),
            },
            vec![("SUGAR_G", Amount::from(5), "g")],
        );
        let report = nutrition_details_from_logs(date(), set(), vec![meal_log]);

        let sugar = entry(&report, "SUGAR_G");
        assert_eq!(sugar.known_amount, Some(Amount::from(5)));
        assert_eq!(sugar.coverage, NutrientCoverage::Partial);
        assert_eq!(sugar.status, NutritionDetailsStatus::PartialData);
    }

    #[test]
    fn detail_entry_counts_each_log_once_with_duplicate_snapshots() {
        let energy_guidance = set()
            .guidance()
            .iter()
            .find(|guidance| guidance.nutrient_code().0 == "ENERGY_KCAL")
            .unwrap()
            .clone();
        let entry = detail_entry_from_logs(
            &energy_guidance,
            &[log(vec![
                ("ENERGY_KCAL", Amount::from(100), "kcal"),
                ("ENERGY_KCAL", Amount::from(50), "kcal"),
            ])],
        );

        assert_eq!(entry.known_amount, Some(Amount::from(150)));
        assert_eq!(entry.items_with_data, 1);
        assert_eq!(entry.coverage, NutrientCoverage::Complete);
    }
}
