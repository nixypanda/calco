use std::cmp::Ordering;

/// Canonical order for nutrient arrays in API responses.
///
/// The static nutrition-guidance list in
/// `journal/guidance/infra/static_guidance.rs` must match this sequence in
/// order, enforced by a unit test there. Codes absent from this list sort after
/// listed codes, by code ascending.
pub const NUTRIENT_DISPLAY_ORDER: &[&str] = &[
    "ENERGY_KCAL",
    "PROTEIN_G",
    "CARBS_G",
    "FAT_G",
    "FIBER_G",
    "SUGAR_G",
    "ADDED_SUGAR_G",
    "SATURATED_FAT_G",
    "TRANS_FAT_G",
    "MONOUNSATURATED_FAT_G",
    "POLYUNSATURATED_FAT_G",
    "SODIUM_MG",
    "CHOLESTEROL_MG",
    "POTASSIUM_MG",
    "CALCIUM_MG",
    "IRON_MG",
    "MAGNESIUM_MG",
    "VITAMIN_D_UG",
    "VITAMIN_B12_UG",
];

/// Rank of a nutrient code in the canonical display order. Codes absent from
/// [`NUTRIENT_DISPLAY_ORDER`] share the trailing rank.
pub fn nutrient_display_rank(code: &str) -> usize {
    NUTRIENT_DISPLAY_ORDER
        .iter()
        .position(|candidate| *candidate == code)
        .unwrap_or(NUTRIENT_DISPLAY_ORDER.len())
}

/// Total comparator for nutrient codes: canonical display order first, then
/// code ascending for unranked codes.
pub fn compare_nutrient_codes(left: &str, right: &str) -> Ordering {
    nutrient_display_rank(left)
        .cmp(&nutrient_display_rank(right))
        .then_with(|| left.cmp(right))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn display_order_has_no_duplicate_codes() {
        let unique: HashSet<&str> = NUTRIENT_DISPLAY_ORDER.iter().copied().collect();
        assert_eq!(unique.len(), NUTRIENT_DISPLAY_ORDER.len());
    }

    #[test]
    fn canonical_display_order_matches_pinned_sequence() {
        const EXPECTED: [&str; 19] = [
            "ENERGY_KCAL",
            "PROTEIN_G",
            "CARBS_G",
            "FAT_G",
            "FIBER_G",
            "SUGAR_G",
            "ADDED_SUGAR_G",
            "SATURATED_FAT_G",
            "TRANS_FAT_G",
            "MONOUNSATURATED_FAT_G",
            "POLYUNSATURATED_FAT_G",
            "SODIUM_MG",
            "CHOLESTEROL_MG",
            "POTASSIUM_MG",
            "CALCIUM_MG",
            "IRON_MG",
            "MAGNESIUM_MG",
            "VITAMIN_D_UG",
            "VITAMIN_B12_UG",
        ];
        assert_eq!(NUTRIENT_DISPLAY_ORDER, EXPECTED.as_slice());
    }

    #[test]
    fn comparator_is_total_with_unranked_codes_after_canonical_codes() {
        let mut codes = vec!["ZINC_MG", "FOLATE_UG", "UNKNOWN_B", "UNKNOWN_A"];
        codes.extend(NUTRIENT_DISPLAY_ORDER.iter().copied());
        codes.sort_by(|left, right| compare_nutrient_codes(left, right));

        for left in &codes {
            for right in &codes {
                let ordering = compare_nutrient_codes(left, right);
                if left == right {
                    assert_eq!(ordering, Ordering::Equal);
                } else {
                    assert_ne!(ordering, Ordering::Equal, "{left} and {right} tied");
                    assert_eq!(
                        ordering,
                        compare_nutrient_codes(right, left).reverse(),
                        "{left} vs {right} is not antisymmetric"
                    );
                }
            }
        }
        for pair in codes.windows(2) {
            assert_eq!(
                compare_nutrient_codes(pair[0], pair[1]),
                Ordering::Less,
                "{pair:?} is out of order"
            );
        }

        assert_eq!(
            &codes[..NUTRIENT_DISPLAY_ORDER.len()],
            NUTRIENT_DISPLAY_ORDER
        );
        assert_eq!(
            &codes[NUTRIENT_DISPLAY_ORDER.len()..],
            ["FOLATE_UG", "UNKNOWN_A", "UNKNOWN_B", "ZINC_MG"]
        );
    }
}
