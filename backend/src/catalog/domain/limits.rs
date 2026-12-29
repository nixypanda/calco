//! Limits on amounts people enter. Rows saved before these limits, and external
//! catalog data, may break them, so never check when loading, and let an edit
//! resend a stored amount unchanged. Clients send whole meals and foods back. The iOS app mirrors both values in `Data/CustomFood.swift`.

use super::CatalogError;
use crate::shared::amount::Amount;

pub const MAX_QUANTITY: Amount = Amount::from_i64(1_000_000);
/// Higher than [`MAX_QUANTITY`] because nutrients measured in µg run to large
/// numbers.
pub const MAX_NUTRIENT_AMOUNT: Amount = Amount::from_i64(1_000_000_000);

/// The smallest amount a response can show, since responses round to six decimals.
/// Nutrients have no minimum: zero is a real value for them.
fn min_quantity() -> Amount {
    Amount::from_scaled(1, 6)
}

pub fn check_entered_quantity(label: &str, amount: Amount) -> Result<(), CatalogError> {
    if amount < min_quantity() {
        return Err(CatalogError::Validation(format!(
            "{label} is too small; the minimum is {}",
            min_quantity()
        )));
    }
    check_at_most(label, amount, MAX_QUANTITY)
}

pub fn check_entered_nutrient(code: &str, amount: Amount) -> Result<(), CatalogError> {
    check_at_most(&format!("{code} amount"), amount, MAX_NUTRIENT_AMOUNT)
}

/// Whether a resent amount is the stored one. Responses round to six decimals,
/// so a client can't send back more precision than that.
pub fn is_resent_amount(sent: Amount, stored: Amount) -> bool {
    sent.round_dp(6) == stored.round_dp(6)
}

fn check_at_most(label: &str, amount: Amount, maximum: Amount) -> Result<(), CatalogError> {
    if amount > maximum {
        return Err(CatalogError::Validation(format!(
            "{label} is too large; the maximum is {maximum}"
        )));
    }
    Ok(())
}
