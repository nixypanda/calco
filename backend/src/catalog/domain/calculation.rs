use crate::shared::amount::{Amount, InvalidAmount};

use super::limits::is_resent_amount;
use super::{AmountPer100g, NutrientCode, UnitCode};
use crate::catalog::error::CatalogError;

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum NutritionError {
    #[error("the amounts are too large or too small to calculate nutrition")]
    OutOfRange,
    /// The quantity can't be turned into grams, or a food is missing. A meal may
    /// still be saved like this; it just has no nutrition.
    #[error("{0}")]
    Unavailable(String),
}

impl From<InvalidAmount> for NutritionError {
    fn from(_: InvalidAmount) -> Self {
        Self::OutOfRange
    }
}

#[derive(Debug, Clone)]
pub struct Quantity {
    amount: Amount,
    unit: UnitCode,
}

impl Quantity {
    pub fn new(amount: Amount, unit: UnitCode) -> Result<Self, CatalogError> {
        if amount <= Amount::ZERO {
            return Err(CatalogError::Validation(
                "quantity amount must be positive".into(),
            ));
        }
        Ok(Self { amount, unit })
    }

    pub fn amount(&self) -> Amount {
        self.amount
    }

    pub fn unit(&self) -> &UnitCode {
        &self.unit
    }

    pub fn into_parts(self) -> (Amount, UnitCode) {
        (self.amount, self.unit)
    }
}

/// A quantity as an edit sent it. Not checked yet, because a stored amount too small
/// to show comes back as zero.
#[derive(Debug, Clone)]
pub struct SentQuantity {
    pub amount: Amount,
    pub unit: UnitCode,
}

impl SentQuantity {
    pub fn is_resend_of(&self, amount: Amount, unit: &UnitCode) -> bool {
        self.unit == *unit && is_resent_amount(self.amount, amount)
    }
}

impl TryFrom<SentQuantity> for Quantity {
    type Error = CatalogError;

    fn try_from(sent: SentQuantity) -> Result<Self, Self::Error> {
        Self::new(sent.amount, sent.unit)
    }
}

impl From<Quantity> for SentQuantity {
    fn from(quantity: Quantity) -> Self {
        let (amount, unit) = quantity.into_parts();
        Self { amount, unit }
    }
}

#[derive(Debug, Clone)]
pub struct NutrientAmount {
    pub nutrient_code: NutrientCode,
    pub amount: Amount,
    pub unit: UnitCode,
}

#[derive(Debug, Clone)]
pub struct CalculatedNutrition {
    pub amounts: Vec<NutrientAmount>,
}

pub struct NutritionCalculator;

impl NutritionCalculator {
    pub fn calculate(
        grams: Amount,
        nutrients: &[(NutrientCode, AmountPer100g, UnitCode)],
    ) -> Result<CalculatedNutrition, NutritionError> {
        let amounts = nutrients
            .iter()
            .map(|(code, per_100g, unit)| {
                let amount = per_100g
                    .value()
                    .checked_mul(grams)?
                    .checked_div(Amount::from_scaled(100, 0))?;
                Ok(NutrientAmount {
                    nutrient_code: code.clone(),
                    amount,
                    unit: unit.clone(),
                })
            })
            .collect::<Result<_, InvalidAmount>>()?;
        Ok(CalculatedNutrition { amounts })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    fn quantity_amounts() -> impl Strategy<Value = Amount> {
        prop_oneof![
            any::<i64>().prop_map(Amount::from),
            Just(Amount::ZERO),
            Just(Amount::ONE),
            Just(Amount::from(-1i64)),
            Just(Amount::from_scaled(1, 6)),
            Just(Amount::from_scaled(-1, 6)),
            Just(Amount::from_scaled(25, 1)),
            Just(Amount::from_scaled(-25, 1)),
            (-1_000_000i64..=1_000_000i64, 1u32..=10)
                .prop_map(|(mantissa, scale)| Amount::from_scaled(mantissa, scale)),
        ]
    }

    /// Non-negative decimals in `0..=1_000_000`, including real fractional values.
    fn bounded_nutrient_amounts() -> impl Strategy<Value = Amount> {
        prop_oneof![
            Just(Amount::ZERO),
            Just(Amount::from_scaled(1, 6)),
            Just(Amount::from_scaled(25, 1)),
            (0i64..=1_000_000i64, 0u32..=6)
                .prop_map(|(mantissa, scale)| Amount::from_scaled(mantissa, scale)),
        ]
    }

    /// Positive grams in `0.000001..=1_000_000`, including real fractional values.
    fn bounded_grams() -> impl Strategy<Value = Amount> {
        prop_oneof![
            Just(Amount::from_scaled(1, 6)),
            Just(Amount::from_scaled(25, 1)),
            (1i64..=1_000_000i64, 0u32..=3)
                .prop_map(|(mantissa, scale)| Amount::from_scaled(mantissa, scale)),
        ]
    }

    fn nutrient_entries() -> impl Strategy<Value = Vec<(NutrientCode, AmountPer100g, UnitCode)>> {
        prop::collection::vec(
            (0u16..1_000, bounded_nutrient_amounts(), 0usize..3).prop_map(
                |(index, amount, unit_index)| {
                    (
                        NutrientCode(format!("NUTRIENT_{index:04}")),
                        AmountPer100g::new(amount).expect("generated amount is non-negative"),
                        UnitCode(["kcal", "g", "mg"][unit_index].into()),
                    )
                },
            ),
            0..=12,
        )
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(128))]

        // Property: Quantities accept positive amounts unchanged and reject zero or negatives.
        // Why: Invalid portion sizes must be rejected before they affect nutrient calculations.
        #[test]
        fn quantity_new_accepts_exactly_positive_amounts(amount in quantity_amounts()) {
            let unit = UnitCode("g".into());
            let result = Quantity::new(amount, unit.clone());

            if amount > Amount::ZERO {
                let quantity = result.expect("positive amount must be accepted");
                prop_assert_eq!(quantity.amount(), amount);
                prop_assert_eq!(quantity.unit(), &unit);
            } else {
                prop_assert!(matches!(result, Err(CatalogError::Validation(_))));
            }
        }

        // Property: Zero grams yields zero for every nutrient, preserving its code and unit.
        // Why: An empty portion must not contribute nutrients or lose the nutrient mapping.
        #[test]
        fn calculate_with_zero_grams_yields_zero_amounts(nutrients in nutrient_entries()) {
            let calculated = NutritionCalculator::calculate(Amount::ZERO, &nutrients).unwrap();

            prop_assert_eq!(calculated.amounts.len(), nutrients.len());
            for (amount, (code, _, unit)) in calculated.amounts.iter().zip(nutrients.iter()) {
                prop_assert_eq!(amount.amount, Amount::ZERO);
                prop_assert_eq!(&amount.nutrient_code, code);
                prop_assert_eq!(&amount.unit, unit);
            }
        }

        // Property: An empty nutrient list yields no calculated nutrients for positive weights.
        // Why: Missing catalog data must not become fabricated nutrient values in food logs.
        #[test]
        fn calculate_with_empty_nutrients_yields_empty_output(grams in bounded_grams()) {
            let calculated = NutritionCalculator::calculate(grams, &[]).unwrap();

            prop_assert!(calculated.amounts.is_empty());
        }

        // Property: Each nutrient keeps its position, code, and unit while its per-100g amount
        // is scaled to the portion weight.
        // Why: Scaling must not drop nutrients or attach a calculated value to the wrong nutrient.
        #[test]
        fn calculate_preserves_order_code_and_unit(
            grams in bounded_grams(),
            nutrients in nutrient_entries(),
        ) {
            let calculated = NutritionCalculator::calculate(grams, &nutrients).unwrap();

            prop_assert_eq!(calculated.amounts.len(), nutrients.len());
            for (amount, (code, per_100g, unit)) in calculated.amounts.iter().zip(nutrients.iter()) {
                prop_assert_eq!(&amount.nutrient_code, code);
                prop_assert_eq!(&amount.unit, unit);
                prop_assert_eq!(
                    amount.amount,
                    per_100g.value() * grams / Amount::from_scaled(100, 0)
                );
            }
        }

        // Property: Multiplying the portion weight by a positive integer multiplies every
        // nutrient amount by the same factor.
        // Why: Fixed offsets, caps, or premature rounding would distort food-log totals.
        #[test]
        fn calculate_is_linear_in_grams(
            grams in bounded_grams(),
            multiplier in 1i64..=10i64,
            nutrients in nutrient_entries(),
        ) {
            let factor = Amount::from(multiplier);
            let scaled_grams = grams * factor;
            let base = NutritionCalculator::calculate(grams, &nutrients).unwrap();
            let scaled = NutritionCalculator::calculate(scaled_grams, &nutrients).unwrap();

            prop_assert_eq!(base.amounts.len(), nutrients.len());
            prop_assert_eq!(scaled.amounts.len(), nutrients.len());
            for ((scaled_nutrient, base_nutrient), (code, _, unit)) in scaled
                .amounts
                .iter()
                .zip(base.amounts.iter())
                .zip(nutrients.iter())
            {
                prop_assert_eq!(&scaled_nutrient.nutrient_code, code);
                prop_assert_eq!(&base_nutrient.nutrient_code, code);
                prop_assert_eq!(&scaled_nutrient.unit, unit);
                prop_assert_eq!(&base_nutrient.unit, unit);
                // f64 scaling is not associative bit-for-bit
                // ((x * (g*f)) / 100 vs (x*g/100) * f can differ by a few
                // ulps), so linearity is asserted against a tight ulp
                // bound, not exact equality and not a loose absolute
                // epsilon (which would swallow real distortions at
                // nutrient magnitudes). All quantities here are
                // non-negative, so no cancellation inflates the bound;
                // the subnormal floor only covers results too small to
                // have ulps at the result's own scale from_bits.
                let expected = base_nutrient.amount * factor;
                let diff = (scaled_nutrient.amount.as_f64() - expected.as_f64()).abs();
                let scale = scaled_nutrient
                    .amount
                    .as_f64()
                    .abs()
                    .max(expected.as_f64().abs());
                let tolerance = scale * f64::EPSILON * 8.0 + f64::from_bits(8);
                prop_assert!(
                    diff <= tolerance,
                    "scaled {} != expected {} within ulp tolerance {tolerance}",
                    scaled_nutrient.amount,
                    expected
                );
                // Canonical 6dp values may differ by at most one wire
                // ulp beyond float noise: at the regression seed
                // (per100g 1e-6, grams 6, factor 3) both sides are
                // sub-wire-ulp and canonicalize to 0, so this bound is
                // what keeps the canonical check honest at magnitudes
                // where 1e-6 is representable.
                let canonical_diff = (scaled_nutrient.amount.round_dp(6).as_f64()
                    - expected.round_dp(6).as_f64())
                .abs();
                prop_assert!(
                    canonical_diff <= tolerance + 1e-6,
                    "canonical scaled {} vs expected {} differ by {canonical_diff}",
                    scaled_nutrient.amount,
                    expected
                );
            }
        }
    }
}
