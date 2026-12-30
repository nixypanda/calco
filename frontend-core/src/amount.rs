//! Decimal amounts. The wire carries decimals as strings, so nothing here goes through floats.
use rust_decimal::{Decimal, RoundingStrategy, prelude::ToPrimitive};

/// Mirror `MAX_QUANTITY` and `MAX_NUTRIENT_AMOUNT` in `backend/src/catalog/domain/limits.rs`.
/// Rows saved before the limits may exceed them, so they apply to typed input only.
pub const MAX_QUANTITY: Decimal = Decimal::from_parts(1_000_000, 0, 0, false, 0);
pub const MAX_NUTRIENT: Decimal = Decimal::from_parts(1_000_000_000, 0, 0, false, 0);
pub const SCALE: u32 = 6;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AmountError {
    Missing,
    Invalid,
    TooLarge,
}

/// One comma is a decimal separator because some regions' keypads only offer that.
pub fn parse(raw: &str) -> Option<Decimal> {
    let text = raw.trim();
    let text = if text.contains(',') && !text.contains('.') && text.matches(',').count() == 1 {
        text.replace(',', ".")
    } else {
        text.to_owned()
    };
    let plain = text.chars().all(|c| c.is_ascii_digit() || c == '.')
        && text.matches('.').count() <= 1
        && text.chars().any(|c| c.is_ascii_digit());
    if !plain {
        return None;
    }
    let text = text.strip_suffix('.').unwrap_or(&text);
    let text = if text.starts_with('.') {
        format!("0{text}")
    } else {
        text.to_owned()
    };
    text.parse().ok()
}

pub fn parse_input(raw: &str, max: Decimal) -> Result<Decimal, AmountError> {
    if raw.trim().is_empty() {
        return Err(AmountError::Missing);
    }
    let value = parse(raw).ok_or(AmountError::Invalid)?;
    if value.scale() > SCALE {
        return Err(AmountError::Invalid);
    }
    if value > max {
        Err(AmountError::TooLarge)
    } else {
        Ok(value)
    }
}

pub fn parse_positive(raw: &str, max: Decimal) -> Result<Decimal, AmountError> {
    match parse_input(raw, max)? {
        value if value.is_zero() => Err(AmountError::Invalid),
        value => Ok(value),
    }
}

/// Server amounts: anything unreadable or negative counts as zero.
pub fn stored(raw: &str) -> Decimal {
    raw.parse::<Decimal>()
        .or_else(|_| Decimal::from_scientific(raw))
        .ok()
        .filter(|v| !v.is_sign_negative())
        .unwrap_or_default()
}

pub fn stored_positive(raw: &str) -> Option<Decimal> {
    Some(stored(raw)).filter(|v| !v.is_zero())
}

pub fn round(value: Decimal, digits: u32) -> Decimal {
    value.round_dp_with_strategy(digits, RoundingStrategy::MidpointAwayFromZero)
}

pub fn canonical(value: Decimal) -> String {
    trimmed(value, SCALE)
}

pub fn trimmed(value: Decimal, digits: u32) -> String {
    round(value, digits).normalize().to_string()
}

/// Rounds to `digits` decimals and keeps trailing zeros, e.g. `2.5` -> `"2.50"`.
pub fn fixed(value: Decimal, digits: u32) -> String {
    let rounded = round(value, digits);
    let rounded = if rounded.is_zero() {
        Decimal::ZERO
    } else {
        rounded
    };
    format!("{:.*}", digits as usize, rounded)
}

pub fn trimmed_text(raw: &str, digits: u32) -> String {
    raw.parse()
        .map_or_else(|_| raw.to_owned(), |v| trimmed(v, digits))
}

pub fn whole(value: Decimal) -> String {
    let digits = round(value.abs(), 0).normalize().to_string();
    let mut out = String::new();
    for (i, c) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(c);
    }
    if value.is_sign_negative() && digits != "0" {
        format!("-{out}")
    } else {
        out
    }
}

pub fn compact(value: Decimal) -> String {
    compact_to(value, 2)
}

pub fn compact_to(value: Decimal, digits: u32) -> String {
    let thousand = Decimal::ONE_THOUSAND;
    if value >= thousand {
        format!("{}k", trimmed(value / thousand, digits))
    } else {
        trimmed(value, 0)
    }
}

pub fn fraction(value: Decimal, target: Decimal) -> f64 {
    if target > Decimal::ZERO {
        value
            .checked_div(target)
            .and_then(|f| f.to_f64())
            .unwrap_or(1.0)
            .clamp(0.0, 1.0)
    } else {
        0.0
    }
}
