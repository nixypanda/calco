//! Canonical nutrient codes shared by catalog, journal, and API summaries.

pub const ENERGY_KCAL: &str = "ENERGY_KCAL";
pub const PROTEIN_G: &str = "PROTEIN_G";
pub const CARBS_G: &str = "CARBS_G";
pub const FAT_G: &str = "FAT_G";
pub const FIBER_G: &str = "FIBER_G";

/// Macros every custom food / ad-hoc log must carry, with their canonical unit.
pub const REQUIRED_MACROS: [(&str, &str); 4] = [
    (ENERGY_KCAL, "kcal"),
    (PROTEIN_G, "g"),
    (CARBS_G, "g"),
    (FAT_G, "g"),
];

/// Nutrients shown in search/summary cards.
pub const SUMMARY_NUTRIENT_CODES: [&str; 5] = [ENERGY_KCAL, PROTEIN_G, CARBS_G, FAT_G, FIBER_G];

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::domain::REQUIRED_CUSTOM_FOOD_NUTRIENT_CODES;

    #[test]
    fn required_custom_food_codes_match_required_macros_order() {
        let macro_codes: Vec<&str> = REQUIRED_MACROS.iter().map(|(code, _)| *code).collect();
        assert_eq!(REQUIRED_CUSTOM_FOOD_NUTRIENT_CODES, macro_codes);
    }
}
