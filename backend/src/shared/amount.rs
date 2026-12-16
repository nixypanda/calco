//! `Amount`: the shared finite `f64` amount type replacing exact decimals.
//!
//! Invariant: the wrapped value is always finite and never negative zero.
//! Every construction path (fallible constructors, `From` for integers,
//! deserialization, sqlx decode, arithmetic) enforces this, which makes
//! manual `Eq`/`Ord`/`Hash` impls sound where a bare `f64` could not derive
//! them.
//!
//! Wire format: a JSON string with at most 6 decimal places, trailing zeros
//! trimmed, never exponent notation, and `-0` rendered as `"0"`. Storage
//! keeps the full `f64`; only the wire (and [`Amount::round_dp`]) rounds.
//!
//! Range: magnitudes are bounded by the previous decimal type's maximum
//! (`79228162514264337593543950335`, about `7.92e28`). Parsing, deserializing,
//! and the fallible constructor reject larger magnitudes (including the
//! scientific spellings the old type rejected, such as `1e100`), so values
//! accepted from the wire cannot later overflow `f64` arithmetic in normal
//! domain paths.
//!
//! Rounding mode (pinned): round-half-to-even on the *shortest decimal
//! representation* of the stored `f64` (Rust's shortest round-trip digits,
//! expanded from scientific form). `round_dp` and the canonical wire
//! format both use this one algorithm, so `parse(format(x)) ==
//! round_dp(6)(x)` holds by construction, and ties that the old decimal
//! type rounded half-to-even (for example `1.2345625` at 6dp) keep their
//! result. The cost is O(significant digits), independent of `dp`: asking
//! for an absurd `dp` (up to `u32::MAX`) is an identity when no digits lie
//! beyond it, never a huge allocation.

use std::borrow::Cow;
use std::fmt;
use std::hash::{Hash, Hasher};
use std::iter::Sum;
use std::ops::{Add, AddAssign, Div, DivAssign, Mul, MulAssign, Neg, Sub, SubAssign};
use std::str::FromStr;

use schemars::{JsonSchema, Schema, SchemaGenerator, json_schema};
use sea_query::{ArrayType, ColumnType, Nullable, Value, ValueType, ValueTypeErr};
use serde::{Deserialize, Deserializer, Serialize, Serializer, de};
use sqlx::Database;
use sqlx::decode::Decode;
use sqlx::encode::{Encode, IsNull};
use sqlx::error::BoxDynError;
use sqlx::types::Type;

use crate::db::Db;

/// Error returned when an [`Amount`] is constructed from a non-finite or
/// unparseable value.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InvalidAmount;

impl fmt::Display for InvalidAmount {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("amount must be a finite number within the decimal range")
    }
}

impl std::error::Error for InvalidAmount {}

fn normalize_zero(value: f64) -> f64 {
    if value == 0.0 { 0.0 } else { value }
}

/// A finite numeric amount backed by `f64`. See the module docs for the
/// invariant and the canonical wire format.
#[derive(Debug, Clone, Copy)]
pub struct Amount(f64);

/// Largest magnitude an `Amount` may hold: the previous decimal type's
/// maximum, `79228162514264337593543950335` (2^96 - 1), rounded to the
/// nearest `f64`. Inputs beyond this were unrepresentable before the
/// switch and remain rejected at parse/deserialization/construction.
pub const MAX_ABS: f64 = 7.9228162514264337593543950335e28;

impl Amount {
    pub const MAX_ABS: f64 = MAX_ABS;
    pub const ZERO: Self = Self(0.0);
    pub const ONE: Self = Self(1.0);

    /// Fallible constructor: rejects NaN, both infinities, and magnitudes
    /// above [`Amount::MAX_ABS`]; normalizes `-0.0` to `0.0`.
    pub fn new(value: f64) -> Result<Self, InvalidAmount> {
        if value.is_finite() && value.abs() <= MAX_ABS {
            Ok(Self(normalize_zero(value)))
        } else {
            Err(InvalidAmount)
        }
    }

    /// Internal constructor for results whose magnitude is already known
    /// to be finite and in range by construction (rounding a bounded
    /// value can overshoot the bound by at most one `f64` ulp at the
    /// extreme). Skips the range check; callers guarantee finiteness.
    fn from_raw(value: f64) -> Self {
        debug_assert!(value.is_finite());
        Self(normalize_zero(value))
    }

    /// Parse an amount from a string (see [`FromStr`]).
    pub fn parse_str(value: &str) -> Result<Self, InvalidAmount> {
        value.parse()
    }

    /// Constant constructor from an integer (always finite and in range).
    /// Enables `const MAX_FOOD: Amount = Amount::from_i64(100);` at call
    /// sites. Note `as f64` conversion: integers beyond 2^53 lose integer
    /// precision (the nearest `f64` is stored), matching `From` impls.
    pub const fn from_i64(value: i64) -> Self {
        Self(value as f64)
    }

    /// Build from a signed mantissa and decimal scale:
    /// `from_scaled(25, 1) == 2.5`. Implemented as a decimal-exponent
    /// parse, so any `scale` (including ones past `f64` range, which
    /// underflow to zero) is handled without overflow.
    pub fn from_scaled(mantissa: i64, scale: u32) -> Self {
        let text = format!("{mantissa}e-{scale}");
        let value: f64 = text.parse().expect("scaled integer amount parses");
        Self::new(value).expect("scaled integer amount must be in range")
    }

    pub fn as_f64(self) -> f64 {
        self.0
    }

    /// Round to `dp` decimal places, half-to-even on the shortest decimal
    /// representation (see module docs). Works for every `dp` in O(digits)
    /// time: places beyond the stored digits cannot change the value.
    pub fn round_dp(self, dp: u32) -> Self {
        let (negative, digits, point_pos) = rounded_shortest(self.0, dp);
        if digits.is_empty() {
            return Self::ZERO;
        }
        // Rebuild a (possibly scientific) string and parse it back; the
        // parser is correctly rounded, so the result is the nearest f64
        // to the rounded decimal.
        let mut text = String::with_capacity(digits.len() + 8);
        if negative {
            text.push('-');
        }
        text.push(digits[0] as char);
        if digits.len() > 1 {
            text.push('.');
            text.push_str(std::str::from_utf8(&digits[1..]).expect("ascii digits"));
        }
        text.push('e');
        text.push_str(&(point_pos - 1).to_string());
        let value: f64 = text.parse().expect("rounded decimal parses");
        Self::from_raw(value)
    }

    /// Canonical wire string: at most 6 decimal places, trailing zeros
    /// trimmed, never exponent notation, `-0` rendered as `"0"`. Derived
    /// from the same shortest-decimal rounding as [`Amount::round_dp`] at
    /// 6dp, so parsing it returns exactly `round_dp(6)`.
    pub fn to_canonical_string(self) -> String {
        let (negative, digits, point_pos) = rounded_shortest(self.0, 6);
        if digits.is_empty() {
            return "0".to_owned();
        }
        expand_decimal(negative, &digits, point_pos)
    }

    /// Full-precision shortest round-trip decimal string (no exponent,
    /// no trailing zeros): the unique shortest string that parses back
    /// to the exact stored `f64`. Used where distinct stored values must
    /// stay distinct (the food-log idempotency fingerprint). For inputs
    /// originally written as plain decimals with at most ~17 significant
    /// digits this reproduces the old decimal `normalize()` string.
    pub fn to_shortest_string(self) -> String {
        if self.0 == 0.0 {
            return "0".to_owned();
        }
        let (negative, digits, point_pos) = shortest_decimal(self.0);
        expand_decimal(negative, &digits, point_pos)
    }
}

/// Shortest round-trip decimal digits of a finite nonzero `f64`, from
/// Rust's scientific formatter: `(negative, digits, point_pos)` where
/// `digits` are ASCII decimal digits (no dot, no trailing zeros) and the
/// value is `digits[0].digits[1..] * 10^(point_pos - 1)`.
fn shortest_decimal(value: f64) -> (bool, Vec<u8>, i32) {
    let text = format!("{:e}", value);
    let (negative, rest) = match text.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, text.as_str()),
    };
    let (mantissa, exponent) = rest.split_once('e').expect("scientific format");
    let mut digits: Vec<u8> = mantissa.bytes().filter(|b| *b != b'.').collect();
    while digits.len() > 1 && *digits.last().expect("digits") == b'0' {
        digits.pop();
    }
    let point_pos: i32 = exponent.parse::<i32>().expect("exponent") + 1;
    (negative, digits, point_pos)
}

/// Round the shortest decimal of `value` to `dp` decimal places,
/// half-to-even at the dropped digit. Returns the same triple shape as
/// [`shortest_decimal`]; an empty digit vector means zero.
fn rounded_shortest(value: f64, dp: u32) -> (bool, Vec<u8>, i32) {
    if value == 0.0 {
        return (false, Vec::new(), 1);
    }
    let (negative, digits, point_pos) = shortest_decimal(value);
    // Digits kept are those at decimal places >= -dp. Digit `i` sits at
    // place `point_pos - 1 - i`, so the kept count is `point_pos + dp`.
    let keep_count = point_pos as i64 + dp as i64;
    if keep_count >= digits.len() as i64 {
        return (negative, digits, point_pos);
    }
    if keep_count < 0 {
        // The first significant digit lies below the half-unit place, so
        // the value is under half of the last kept unit and rounds to 0.
        return (negative, Vec::new(), 1);
    }
    let kept_len = keep_count as usize;
    let first_dropped = digits[kept_len];
    let round_up = if first_dropped > b'5' {
        true
    } else if first_dropped < b'5' {
        false
    } else if digits[kept_len + 1..].iter().any(|d| *d != b'0') {
        true
    } else {
        // Exact tie: round to even.
        kept_len > 0 && (digits[kept_len - 1] - b'0') % 2 == 1
    };
    if !round_up {
        let mut kept = digits[..kept_len].to_vec();
        trim_trailing_zero_digits(&mut kept);
        return (negative, kept, point_pos);
    }
    if kept_len == 0 {
        // Rounded up from zero to one unit in the last place (dp). This
        // branch implies dp == -point_pos, a small number for f64 input.
        return (negative, vec![b'1'], 1 - dp as i32);
    }
    let incremented = increment_digits(&digits[..kept_len]);
    let overflowed = incremented.len() > kept_len;
    let mut kept = incremented;
    trim_trailing_zero_digits(&mut kept);
    let point_pos = if overflowed { point_pos + 1 } else { point_pos };
    (negative, kept, point_pos)
}

fn trim_trailing_zero_digits(digits: &mut Vec<u8>) {
    while digits.last() == Some(&b'0') {
        digits.pop();
    }
}

fn increment_digits(digits: &[u8]) -> Vec<u8> {
    let mut result = digits.to_vec();
    let mut i = result.len();
    loop {
        if i == 0 {
            result.insert(0, b'1');
            return result;
        }
        i -= 1;
        if result[i] == b'9' {
            result[i] = b'0';
        } else {
            result[i] += 1;
            return result;
        }
    }
}

/// Expand `(negative, digits, point_pos)` to a plain decimal string with
/// no exponent notation.
fn expand_decimal(negative: bool, digits: &[u8], point_pos: i32) -> String {
    let digits_str = std::str::from_utf8(digits).expect("ascii digits");
    let mut out = String::new();
    if negative {
        out.push('-');
    }
    if point_pos <= 0 {
        out.push_str("0.");
        for _ in 0..(-point_pos) {
            out.push('0');
        }
        out.push_str(digits_str);
    } else if point_pos as usize >= digits.len() {
        out.push_str(digits_str);
        for _ in digits.len()..point_pos as usize {
            out.push('0');
        }
    } else {
        let split = point_pos as usize;
        out.push_str(&digits_str[..split]);
        out.push('.');
        out.push_str(&digits_str[split..]);
    }
    out
}

impl Default for Amount {
    fn default() -> Self {
        Self::ZERO
    }
}

impl FromStr for Amount {
    type Err = InvalidAmount;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        parse_amount_string(value)
    }
}

/// Parse an amount string with the acceptance rules of the decimal type
/// this replaces: plain and scientific notation (signed exponents
/// included), underscores allowed after a digit in the mantissa, exponent
/// magnitude at most 28 in scientific spelling, and magnitude within
/// [`MAX_ABS`]. `f64` parsing itself also accepts the NaN/infinity words;
/// the range/finite checks in [`Amount::new`] reject those, as they do
/// overflow spellings such as `1e1000`.
fn parse_amount_string(value: &str) -> Result<Amount, InvalidAmount> {
    if value.is_empty() {
        return Err(InvalidAmount);
    }
    let (mantissa, exponent) = match value.find(['e', 'E']) {
        Some(idx) => (&value[..idx], Some(&value[idx + 1..])),
        None => (value, None),
    };
    if let Some(exponent) = exponent {
        if exponent.contains('_') {
            return Err(InvalidAmount);
        }
        let exp: i64 = exponent.parse().map_err(|_| InvalidAmount)?;
        // Range check before any abs(): `i64::MIN.abs()` would overflow.
        if !(-28..=28).contains(&exp) {
            return Err(InvalidAmount);
        }
    }
    let mut cleaned = String::with_capacity(value.len());
    let mut seen_digit = false;
    for ch in mantissa.chars() {
        match ch {
            '_' => {
                if !seen_digit {
                    return Err(InvalidAmount);
                }
            }
            _ => {
                if ch.is_ascii_digit() {
                    seen_digit = true;
                }
                cleaned.push(ch);
            }
        }
    }
    if let Some(exponent) = exponent {
        cleaned.push('e');
        cleaned.push_str(exponent);
    }
    let parsed: f64 = cleaned.parse().map_err(|_| InvalidAmount)?;
    Amount::new(parsed)
}

impl TryFrom<f64> for Amount {
    type Error = InvalidAmount;

    fn try_from(value: f64) -> Result<Self, Self::Error> {
        Self::new(value)
    }
}

impl TryFrom<f32> for Amount {
    type Error = InvalidAmount;

    fn try_from(value: f32) -> Result<Self, Self::Error> {
        Self::new(f64::from(value))
    }
}

// Integer conversions are exact only up to 2^53 in magnitude; larger
// integers (only reachable via u64/usize) round to the nearest f64. All
// integer inputs are far below MAX_ABS, so conversion never fails.
macro_rules! impl_from_int {
    ($($ty:ty),* $(,)?) => {
        $(
            impl From<$ty> for Amount {
                fn from(value: $ty) -> Self {
                    Self(normalize_zero(value as f64))
                }
            }
        )*
    };
}
impl_from_int!(i8, i16, i32, i64, isize, u8, u16, u32, u64, usize);

impl PartialEq for Amount {
    fn eq(&self, other: &Self) -> bool {
        self.0 == other.0
    }
}

impl Eq for Amount {}

impl PartialOrd for Amount {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for Amount {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        // Finite, and `-0.0` is normalized away at construction, so
        // `total_cmp` agrees with `==` (no NaN, no negative-zero pair).
        self.0.total_cmp(&other.0)
    }
}

impl Hash for Amount {
    fn hash<H: Hasher>(&self, state: &mut H) {
        // Canonical bits: finite + normalized `-0.0` means equal amounts
        // always hash equally.
        self.0.to_bits().hash(state);
    }
}

impl fmt::Display for Amount {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.to_canonical_string())
    }
}

fn checked_result(value: f64, op: &str) -> Amount {
    Amount::new(value).unwrap_or_else(|_| {
        panic!("Amount {op} produced a non-finite or out-of-range result ({value}); amounts must stay finite")
    })
}

impl Add for Amount {
    type Output = Amount;

    fn add(self, rhs: Self) -> Self {
        checked_result(self.0 + rhs.0, "addition")
    }
}

impl Sub for Amount {
    type Output = Amount;

    fn sub(self, rhs: Self) -> Self {
        checked_result(self.0 - rhs.0, "subtraction")
    }
}

impl Mul for Amount {
    type Output = Amount;

    fn mul(self, rhs: Self) -> Self {
        checked_result(self.0 * rhs.0, "multiplication")
    }
}

impl Div for Amount {
    type Output = Amount;

    fn div(self, rhs: Self) -> Self {
        checked_result(self.0 / rhs.0, "division")
    }
}

impl Neg for Amount {
    type Output = Amount;

    fn neg(self) -> Self {
        // Negating zero would produce `-0.0`; normalize it back. Negation of
        // a finite value is always finite.
        Amount(normalize_zero(-self.0))
    }
}

impl AddAssign for Amount {
    fn add_assign(&mut self, rhs: Self) {
        *self = *self + rhs;
    }
}

impl SubAssign for Amount {
    fn sub_assign(&mut self, rhs: Self) {
        *self = *self - rhs;
    }
}

impl MulAssign for Amount {
    fn mul_assign(&mut self, rhs: Self) {
        *self = *self * rhs;
    }
}

impl DivAssign for Amount {
    fn div_assign(&mut self, rhs: Self) {
        *self = *self / rhs;
    }
}

impl Sum for Amount {
    fn sum<I: Iterator<Item = Self>>(iter: I) -> Self {
        iter.fold(Self::ZERO, |acc, value| acc + value)
    }
}

impl<'a> Sum<&'a Amount> for Amount {
    fn sum<I: Iterator<Item = &'a Self>>(iter: I) -> Self {
        iter.fold(Self::ZERO, |acc, value| acc + *value)
    }
}

impl Serialize for Amount {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&self.to_canonical_string())
    }
}

struct AmountVisitor;

impl<'de> de::Visitor<'de> for AmountVisitor {
    type Value = Amount;

    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("an Amount as a string or number")
    }

    fn visit_str<E: de::Error>(self, value: &str) -> Result<Amount, E> {
        // Scientific-notation strings are accepted (the previous decimal
        // type accepted them); NaN/infinity words and overflow reject here.
        value
            .parse::<Amount>()
            .map_err(|_| E::custom("invalid Amount string"))
    }

    fn visit_string<E: de::Error>(self, value: String) -> Result<Amount, E> {
        self.visit_str(&value)
    }

    fn visit_f64<E: de::Error>(self, value: f64) -> Result<Amount, E> {
        Amount::new(value).map_err(|_| E::custom("Amount must be finite"))
    }

    fn visit_i64<E: de::Error>(self, value: i64) -> Result<Amount, E> {
        Ok(Amount::from_i64(value))
    }

    fn visit_u64<E: de::Error>(self, value: u64) -> Result<Amount, E> {
        Ok(Amount(normalize_zero(value as f64)))
    }
}

impl<'de> Deserialize<'de> for Amount {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        deserializer.deserialize_any(AmountVisitor)
    }
}

impl JsonSchema for Amount {
    fn inline_schema() -> bool {
        true
    }

    fn schema_name() -> Cow<'static, str> {
        "Amount".into()
    }

    fn json_schema(generator: &mut SchemaGenerator) -> Schema {
        // Byte-identical fragments to the decimal schema this replaces
        // (captured before the switch; see the schema snapshot tests):
        // deserialize contexts also accept numbers and exponent notation,
        // serialize contexts are plain decimal strings.
        if generator.contract().is_deserialize() {
            json_schema!({
                "type": ["string", "number"],
                "pattern": r"^-?\d+(\.\d+)?([eE]\d+)?$"
            })
        } else {
            json_schema!({
                "type": "string",
                "pattern": r"^-?\d+(\.\d+)?$"
            })
        }
    }
}

// sqlx: FLOAT8 pass-through with the finite invariant enforced on decode.
// A transparent derive would bypass validation, hence the manual impls.

impl Type<Db> for Amount {
    fn type_info() -> <Db as Database>::TypeInfo {
        <f64 as Type<Db>>::type_info()
    }

    fn compatible(ty: &<Db as Database>::TypeInfo) -> bool {
        <f64 as Type<Db>>::compatible(ty)
    }
}

impl<'q> Encode<'q, Db> for Amount {
    fn encode(self, buf: &mut <Db as Database>::ArgumentBuffer) -> Result<IsNull, BoxDynError> {
        <f64 as Encode<'q, Db>>::encode(self.0, buf)
    }

    fn encode_by_ref(
        &self,
        buf: &mut <Db as Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        <f64 as Encode<'q, Db>>::encode_by_ref(&self.0, buf)
    }

    fn produces(&self) -> Option<<Db as Database>::TypeInfo> {
        <f64 as Encode<'q, Db>>::produces(&self.0)
    }

    fn size_hint(&self) -> usize {
        <f64 as Encode<'q, Db>>::size_hint(&self.0)
    }
}

impl<'r> Decode<'r, Db> for Amount {
    fn decode(value: <Db as Database>::ValueRef<'r>) -> Result<Self, BoxDynError> {
        // sqlx-sqlite's raw f64 decode coerces SQL NULL to 0.0 instead of
        // rejecting it. Reject NULL explicitly so a non-optional Amount decode
        // has the same error behavior on both engines (Option<Amount> still
        // handles NULL through sqlx's Option wrapper before reaching here).
        if sqlx::ValueRef::is_null(&value) {
            return Err("Amount cannot decode SQL NULL".into());
        }
        let decoded = <f64 as Decode<Db>>::decode(value)?;
        Amount::new(decoded)
            .map_err(|_| "Amount must be finite: database returned a non-finite float8".into())
    }
}

// sea-query: bind as a double value so statements built with the query
// builder carry amounts without any decimal feature.

impl From<Amount> for Value {
    fn from(amount: Amount) -> Self {
        Value::Double(Some(amount.0))
    }
}

impl Nullable for Amount {
    fn null() -> Value {
        Value::Double(None)
    }
}

impl ValueType for Amount {
    fn try_from(value: Value) -> Result<Self, ValueTypeErr> {
        match value {
            Value::Double(Some(x)) => Amount::new(x).map_err(|_| ValueTypeErr),
            // Plain integers convert exactly-enough (a statement may bind an
            // integer literal where an amount is read back).
            Value::Int(Some(x)) => Ok(Amount::from_i64(i64::from(x))),
            Value::BigInt(Some(x)) => Ok(Amount::from_i64(x)),
            _ => Err(ValueTypeErr),
        }
    }

    fn type_name() -> String {
        "Amount".to_owned()
    }

    fn array_type() -> ArrayType {
        ArrayType::Double
    }

    fn column_type() -> ColumnType {
        ColumnType::Double
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    use std::cmp::Ordering;
    use std::collections::HashSet;

    fn amount(value: f64) -> Amount {
        Amount::new(value).expect("finite fixture")
    }

    #[test]
    fn constructor_rejects_non_finite_and_normalizes_negative_zero() {
        assert!(Amount::new(f64::NAN).is_err());
        assert!(Amount::new(f64::INFINITY).is_err());
        assert!(Amount::new(f64::NEG_INFINITY).is_err());
        assert!(<Amount as TryFrom<f64>>::try_from(f64::NAN).is_err());
        // Decimal-equivalent range: the old maximum is accepted, larger
        // magnitudes (however spelled) are rejected at construction.
        assert!(Amount::new(Amount::MAX_ABS).is_ok());
        assert!(Amount::new(1e28).is_ok());
        assert!(Amount::new(8e28).is_err());
        assert!(Amount::new(1e29).is_err());
        assert!(Amount::new(1e100).is_err());
        assert!(<Amount as TryFrom<f32>>::try_from(1.5f32).is_ok_and(|v| v == amount(1.5)));
        assert!(<Amount as TryFrom<f32>>::try_from(f32::NAN).is_err());
        assert!(<Amount as TryFrom<f32>>::try_from(f32::INFINITY).is_err());
        assert_eq!(Amount::from_i64(0).as_f64().to_bits(), 0.0f64.to_bits());
        let neg_zero = amount(-0.0);
        assert_eq!(neg_zero, Amount::ZERO);
        assert_eq!(neg_zero.as_f64().to_bits(), 0.0f64.to_bits());
        assert_eq!(neg_zero.to_canonical_string(), "0");
        assert_eq!((-Amount::ZERO).as_f64().to_bits(), 0.0f64.to_bits());
    }

    #[test]
    fn eq_ord_hash_are_consistent_including_signed_zero() {
        let neg_zero = amount(-0.0);
        let zero = Amount::ZERO;
        assert_eq!(neg_zero, zero);
        assert_eq!(neg_zero.cmp(&zero), Ordering::Equal);
        let mut set = HashSet::new();
        set.insert(neg_zero);
        assert!(set.contains(&zero));
        assert!(amount(-5.0) < amount(0.0));
        assert!(amount(0.0) < amount(1e-9));
        assert!(amount(-1e20) < amount(-1.0));
        assert!(amount(840000000.0) > amount(0.000001));
    }

    #[test]
    fn canonical_format_table() {
        // (stored value, canonical string). Tiny values are stored exactly
        // but render at 6dp on the wire.
        let cases: &[(f64, &str)] = &[
            (250.0, "250"),
            (0.1 + 0.2, "0.3"),
            (52.345 * 37.0 / 100.0, "19.36765"),
            (0.000001, "0.000001"),
            (0.0000003, "0"),
            (33.333333333333, "33.333333"),
            (840000000.1234567, "840000000.123457"),
            (1e20, "100000000000000000000"),
            (-0.0, "0"),
            (-0.0000003, "0"),
            (-2.5, "-2.5"),
            (100.0, "100"),
            (7.50, "7.5"),
        ];
        for (value, expected) in cases {
            let parsed = amount(*value);
            assert_eq!(
                parsed.to_canonical_string(),
                *expected,
                "canonical for {value:?}"
            );
            assert_eq!(parsed.to_string(), *expected, "Display for {value:?}");
            assert!(
                !parsed.to_canonical_string().contains(['e', 'E']),
                "no exponent for {value:?}"
            );
        }
        // Storage keeps the tiny value even though the wire shows "0".
        assert_eq!(amount(0.0000003).as_f64(), 0.0000003);
    }

    #[test]
    fn round_dp_ties_are_half_to_even_and_match_formatting() {
        // Half-to-even at the dropped digit (the decimal round_dp
        // semantics): these are the pinned tie cases.
        // 0.0000005 -> 0 (0 even), 0.0000015 -> 0.000002 (2 even),
        // 1.2345625 -> 1.234562 (2 even); negatives mirror.
        assert_eq!(amount(0.0000005).round_dp(6), Amount::ZERO);
        assert_eq!(amount(0.0000005).to_canonical_string(), "0");
        assert_eq!(
            amount(0.0000015).round_dp(6).to_canonical_string(),
            "0.000002"
        );
        assert_eq!(
            amount(1.2345625).round_dp(6).to_canonical_string(),
            "1.234562"
        );
        assert_eq!(amount(1.2345625).to_canonical_string(), "1.234562");
        assert_eq!(amount(-0.0000005).round_dp(6), Amount::ZERO);
        assert_eq!(amount(-0.0000005).to_canonical_string(), "0");
        assert_eq!(
            amount(-0.0000015).round_dp(6).to_canonical_string(),
            "-0.000002"
        );
        assert_eq!(
            amount(-1.2345625).round_dp(6).to_canonical_string(),
            "-1.234562"
        );
        assert_eq!(amount(-1.2345625).to_canonical_string(), "-1.234562");
        // Exact binary ties also follow half-to-even on both paths.
        assert_eq!(amount(2.5).round_dp(0), amount(2.0));
        assert_eq!(amount(3.5).round_dp(0), amount(4.0));
        assert_eq!(amount(-2.5).round_dp(0), amount(-2.0));
        assert_eq!(
            amount(0.0078125).round_dp(6).to_canonical_string(),
            "0.007812"
        );
        assert_eq!(
            amount(0.0234375).round_dp(6).to_canonical_string(),
            "0.023438"
        );
        // Shortest-decimal tie at the dropped digit, matching the old
        // decimal round_dp on the spelled decimal value.
        assert_eq!(
            amount(0.0001255).round_dp(6).to_canonical_string(),
            "0.000126"
        );
        assert_eq!(
            amount(-0.0001255).round_dp(6).to_canonical_string(),
            "-0.000126"
        );
        // Around 2^53 the scaled-integer shortcut used to switch
        // algorithms; shortest-decimal rounding is the identity here
        // (values are integers at this magnitude) on both sides of the
        // boundary.
        for v in [
            9_007_199_254_740_992.0,
            9_007_199_254_740_994.0,
            8_400_000_000.123457,
        ] {
            let parsed = amount(v);
            assert_eq!(parsed.round_dp(6), parsed, "round_dp(6) identity at {v}");
            assert_eq!(
                parsed.to_canonical_string().parse::<Amount>(),
                Ok(parsed),
                "canonical round-trip at {v}"
            );
        }
        // Absurd dp values neither hang nor allocate proportionally:
        // rounding beyond the stored digits is the identity, and a
        // subnormal-scale value rounds to zero at 29dp.
        assert_eq!(amount(1.5).round_dp(u32::MAX), amount(1.5));
        assert_eq!(amount(1e-300).round_dp(400), amount(1e-300));
        assert_eq!(amount(1e-300).round_dp(29), Amount::ZERO);
    }

    #[test]
    fn parse_format_round_trip_is_round_dp_six() {
        for value in [
            250.0,
            0.1 + 0.2,
            0.0000003,
            33.333333333333,
            840000000.1234567,
            1e20,
            -12.3456789,
            1.2345625,
        ] {
            let parsed = amount(value);
            let reparsed: Amount = parsed
                .to_canonical_string()
                .parse()
                .expect("canonical string parses");
            assert_eq!(reparsed, parsed.round_dp(6), "value {value:?}");
        }
    }

    #[test]
    fn serde_serializes_as_canonical_string() {
        assert_eq!(serde_json::to_string(&amount(250.0)).unwrap(), "\"250\"");
        assert_eq!(
            serde_json::to_string(&amount(0.1 + 0.2)).unwrap(),
            "\"0.3\""
        );
        assert_eq!(serde_json::to_string(&amount(-0.0)).unwrap(), "\"0\"");
        assert_eq!(
            serde_json::to_string(&Some(amount(1.5))).unwrap(),
            "\"1.5\""
        );
        assert_eq!(
            serde_json::to_string(&Option::<Amount>::None).unwrap(),
            "null"
        );
    }

    #[test]
    fn serde_deserializes_string_or_number_and_rejects_garbage() {
        let ok: &[(serde_json::Value, f64)] = &[
            (serde_json::json!("250"), 250.0),
            (serde_json::json!(250), 250.0),
            (serde_json::json!(250.5), 250.5),
            (serde_json::json!("1e3"), 1000.0),
            (serde_json::json!("1E3"), 1000.0),
            (serde_json::json!("1e-3"), 0.001),
            (serde_json::json!("1e+3"), 1000.0),
            (serde_json::json!(-5), -5.0),
            (serde_json::json!("-0.0"), 0.0),
            (serde_json::json!(".5"), 0.5),
            (serde_json::json!("5."), 5.0),
            (serde_json::json!("+5"), 5.0),
            // Underscores after a digit, as the old decimal parser
            // accepted (separators are dropped before parsing).
            (serde_json::json!("1_000"), 1000.0),
            (serde_json::json!("1__0"), 10.0),
            (serde_json::json!("1e28"), 1e28),
            (serde_json::json!("0.0000003"), 0.0000003),
            (
                serde_json::json!("79228162514264337593543950335"),
                Amount::MAX_ABS,
            ),
        ];
        for (value, expected) in ok {
            let parsed: Amount =
                serde_json::from_value(value.clone()).unwrap_or_else(|e| panic!("{value}: {e}"));
            assert_eq!(parsed, amount(*expected), "input {value}");
        }
        let bad = [
            serde_json::json!(true),
            serde_json::json!(null),
            serde_json::json!("NaN"),
            serde_json::json!("nan"),
            serde_json::json!("inf"),
            serde_json::json!("-inf"),
            serde_json::json!("infinity"),
            serde_json::json!(""),
            serde_json::json!("abc"),
            serde_json::json!("1e1000"),
            // Decimal-era rejections pinned: exponent magnitude over 28
            // in scientific spelling, magnitudes over the decimal
            // maximum, leading underscore, underscore in the exponent.
            serde_json::json!("1e100"),
            serde_json::json!("1e29"),
            serde_json::json!("8e28"),
            serde_json::json!("1e-29"),
            // Exponent spellings at the i64 extremes must reject cleanly
            // (abs() on i64::MIN would overflow).
            serde_json::json!("1e-9223372036854775808"),
            serde_json::json!("1e9223372036854775807"),
            serde_json::json!("_100"),
            serde_json::json!("1e1_0"),
            serde_json::json!(" 1"),
            serde_json::json!([]),
            serde_json::json!({}),
            serde_json::json!([1]),
        ];
        for value in bad {
            assert!(
                serde_json::from_value::<Amount>(value.clone()).is_err(),
                "input {value} must be rejected"
            );
        }
        // Negative zero through JSON text keeps canonical bits.
        let from_text: Amount = serde_json::from_str("-0.0").expect("json -0.0");
        assert_eq!(from_text.as_f64().to_bits(), 0.0f64.to_bits());
    }

    #[test]
    fn arithmetic_basics_and_sum() {
        assert_eq!(Amount::ZERO + Amount::ONE, Amount::ONE);
        assert_eq!(amount(2.5) * Amount::from(4), amount(10.0));
        assert_eq!(amount(7.5) / Amount::from(2), amount(3.75));
        assert_eq!(amount(5.0) - amount(8.0), amount(-3.0));
        let total: Amount = [amount(1.0), amount(2.0), amount(3.5)].into_iter().sum();
        assert_eq!(total, amount(6.5));
        let parts = [amount(1.0), amount(2.0), amount(3.5)];
        let total_refs: Amount = parts.iter().sum();
        assert_eq!(total_refs, amount(6.5));
        assert_eq!(Amount::ZERO + Amount::ZERO, Amount::ZERO);
        assert_eq!((-amount(1.5)).as_f64(), -1.5);
    }

    #[test]
    #[should_panic(expected = "non-finite")]
    fn arithmetic_overflow_panics() {
        let _ = Amount::from_raw(1e308) * amount(10.0);
    }

    #[test]
    #[should_panic(expected = "out-of-range")]
    fn arithmetic_out_of_range_product_panics() {
        // Both operands are accepted wire values, but their product
        // leaves even the bounded range; the invariant panics rather
        // than storing an unrepresentable amount (the old decimal type
        // panicked on overflow the same way).
        let _ = amount(7e28) * amount(7e28);
    }

    #[test]
    #[should_panic(expected = "non-finite")]
    fn subtraction_overflow_panics() {
        let _ = Amount::from_raw(-1e308) - Amount::from_raw(1e308);
    }

    #[test]
    #[should_panic(expected = "non-finite")]
    fn division_overflow_panics() {
        let _ = Amount::from_raw(1e308) / amount(1e-308);
    }

    #[test]
    #[should_panic(expected = "non-finite")]
    fn division_by_zero_panics() {
        let _ = Amount::ONE / Amount::ZERO;
    }

    #[test]
    #[should_panic(expected = "non-finite")]
    fn zero_divided_by_zero_panics() {
        let _ = Amount::ZERO / Amount::ZERO;
    }

    #[test]
    fn from_scaled_matches_scaled_integer_meaning() {
        assert_eq!(Amount::from_scaled(25, 1), amount(2.5));
        assert_eq!(Amount::from_scaled(1, 6), amount(0.000001));
        assert_eq!(Amount::from_scaled(-1, 6), amount(-0.000001));
        assert_eq!(
            Amount::from_scaled(120_123457, 6).to_canonical_string(),
            "120.123457"
        );
        // Absurd scales underflow to zero instead of overflowing the
        // power-of-ten divisor.
        assert_eq!(Amount::from_scaled(1, 1000), Amount::ZERO);
        assert_eq!(Amount::from_scaled(1, u32::MAX), Amount::ZERO);
        assert_eq!(Amount::from_scaled(-1, 1000), Amount::ZERO);
    }

    #[test]
    fn shortest_string_is_full_precision_round_trip() {
        // Shortest round-trip spelling: distinct stored values stay
        // distinct, representation variants of one value coincide, and
        // plain-decimal inputs reproduce their spelled form (the old
        // decimal normalize() behaviour for <=17 significant digits).
        assert_eq!(amount(100.0).to_shortest_string(), "100");
        assert_eq!(amount(100.5).to_shortest_string(), "100.5");
        assert_eq!(amount(0.0000003).to_shortest_string(), "0.0000003");
        assert_eq!(amount(0.0000004).to_shortest_string(), "0.0000004");
        assert_eq!(
            amount(0.1 + 0.2).to_shortest_string(),
            "0.30000000000000004"
        );
        assert_eq!(
            "28.349523125"
                .parse::<Amount>()
                .unwrap()
                .to_shortest_string(),
            "28.349523125"
        );
        assert_eq!(amount(1e20).to_shortest_string(), "100000000000000000000");
        assert_eq!(amount(-2.5).to_shortest_string(), "-2.5");
        for value in [250.0, 0.3333333, 0.3333339, 840000000.1234567, 1e28] {
            let parsed = amount(value);
            assert_eq!(
                parsed.to_shortest_string().parse::<Amount>(),
                Ok(parsed),
                "shortest round-trip for {value:?}"
            );
        }
    }

    #[test]
    fn serde_round_trip_lands_on_round_dp_six() {
        for value in [
            250.0,
            0.1 + 0.2,
            0.0000003,
            33.333333333333,
            840000000.1234567,
        ] {
            let parsed = amount(value);
            let encoded = serde_json::to_string(&parsed).unwrap();
            let decoded: Amount = serde_json::from_str(&encoded).unwrap();
            assert_eq!(decoded, parsed.round_dp(6), "value {value:?}");
        }
        // Option<Amount> null round-trips as JSON null.
        let none: Option<Amount> = serde_json::from_str("null").unwrap();
        assert_eq!(none, None);
    }

    #[test]
    fn json_schema_fragments_match_captured_decimal_schema() {
        // Captured before the switch from the decimal schema (schemars with
        // the decimal feature): deserialize contexts accept string|number
        // with an exponent-tolerant pattern; serialize contexts are plain
        // decimal strings. The Amount fragments embedded in DTO/tool
        // schemas must be byte-identical JSON values.
        #[derive(JsonSchema)]
        #[allow(dead_code)]
        struct Probe {
            amount: Amount,
        }

        let schema = schemars::schema_for!(Probe).to_value();
        let fragment = &schema["properties"]["amount"];
        assert_eq!(
            *fragment,
            serde_json::json!({
                "type": ["string", "number"],
                "pattern": r"^-?\d+(\.\d+)?([eE]\d+)?$"
            })
        );
        assert!(
            !schema.to_string().contains("$ref"),
            "Amount must inline, never emit a named ref: {schema}"
        );

        // Serialize contract fragment.
        let mut generator = SchemaGenerator::new(
            schemars::generate::SchemaSettings::default()
                .with(|s| s.contract = schemars::generate::Contract::Serialize),
        );
        let serialize_schema = Probe::json_schema(&mut generator);
        let serialize_value = serialize_schema.to_value();
        assert_eq!(
            serialize_value["properties"]["amount"],
            serde_json::json!({
                "type": "string",
                "pattern": r"^-?\d+(\.\d+)?$"
            })
        );
    }

    #[test]
    fn json_schema_goldens_for_real_dtos_in_both_contracts() {
        // Golden fragments for every shape Amount takes in real DTOs and
        // MCP tool schemas. The amount sub-schema must equal the captured
        // decimal fragment in both serde contracts (deserialize accepts
        // string|number with exponent; serialize is a plain decimal
        // string), Option adds "null" to the type list, nested holders
        // keep Amount inline inside their $defs entry, and no schema may
        // ever reference a named Amount definition.
        use crate::catalog::api::dto::ProductNutrientDto;
        use crate::catalog::api::http::CreateCustomFoodRequest;
        use crate::journal::food_log::api::mcp::CreateLogParams;

        fn deserialize_schema<T: JsonSchema>() -> serde_json::Value {
            schemars::schema_for!(T).to_value()
        }
        fn serialize_schema<T: JsonSchema>() -> serde_json::Value {
            let generator = SchemaGenerator::new(
                schemars::generate::SchemaSettings::default()
                    .with(|s| s.contract = schemars::generate::Contract::Serialize),
            );
            generator.into_root_schema_for::<T>().to_value()
        }

        const DE_PATTERN: &str = r"^-?\d+(\.\d+)?([eE]\d+)?$";
        const SE_PATTERN: &str = r"^-?\d+(\.\d+)?$";

        #[derive(JsonSchema)]
        #[allow(dead_code)]
        struct ProbeOption {
            amount: Option<Amount>,
        }
        #[derive(JsonSchema)]
        #[allow(dead_code)]
        struct InnerProbe {
            amount: Amount,
        }
        #[derive(JsonSchema)]
        #[allow(dead_code)]
        struct OuterProbe {
            inner: InnerProbe,
            amount: Amount,
        }

        // Option<Amount>: null joins the type list in both contracts.
        assert_eq!(
            deserialize_schema::<ProbeOption>()["properties"]["amount"],
            serde_json::json!({"type": ["string", "number", "null"], "pattern": DE_PATTERN})
        );
        assert_eq!(
            serialize_schema::<ProbeOption>()["properties"]["amount"],
            serde_json::json!({"type": ["string", "null"], "pattern": SE_PATTERN})
        );

        // Nested holder: Amount stays inline inside $defs.
        let outer = deserialize_schema::<OuterProbe>();
        assert_eq!(
            outer["$defs"]["InnerProbe"]["properties"]["amount"],
            serde_json::json!({"type": ["string", "number"], "pattern": DE_PATTERN})
        );
        assert!(
            !outer.to_string().contains("$defs/Amount"),
            "Amount must never be a named definition: {outer}"
        );

        // Catalog response DTO, both contracts.
        assert_eq!(
            deserialize_schema::<ProductNutrientDto>()["properties"]["amount_per_100g"],
            serde_json::json!({"type": ["string", "number"], "pattern": DE_PATTERN})
        );
        assert_eq!(
            serialize_schema::<ProductNutrientDto>()["properties"]["amount_per_100g"],
            serde_json::json!({"type": "string", "pattern": SE_PATTERN})
        );

        // Catalog create request: Option field at top level plus nested
        // nutrient/serving $defs (descriptions are part of the golden).
        let create_de = deserialize_schema::<CreateCustomFoodRequest>();
        assert_eq!(
            create_de["properties"]["default_quantity"],
            serde_json::json!({
                "description": "Optional default portion amount. Must be sent together with `default_unit`.",
                "type": ["string", "number", "null"], "pattern": DE_PATTERN
            })
        );
        assert_eq!(
            create_de["$defs"]["CreateProductNutrientDto"]["properties"]["amount_per_100g"],
            serde_json::json!({
                "description": "Amount per 100 g in the nutrient's catalog unit.",
                "type": ["string", "number"], "pattern": DE_PATTERN
            })
        );
        assert_eq!(
            create_de["$defs"]["CreateProductServingDto"]["properties"]["grams_per_unit"],
            serde_json::json!({
                "description": "Grams per one of this serving.",
                "type": ["string", "number"], "pattern": DE_PATTERN
            })
        );
        let create_se = serialize_schema::<CreateCustomFoodRequest>();
        assert_eq!(
            create_se["$defs"]["CreateProductNutrientDto"]["properties"]["amount_per_100g"],
            serde_json::json!({
                "description": "Amount per 100 g in the nutrient's catalog unit.",
                "type": "string", "pattern": SE_PATTERN
            })
        );
        assert_eq!(
            create_se["properties"]["default_quantity"],
            serde_json::json!({
                "description": "Optional default portion amount. Must be sent together with `default_unit`.",
                "type": ["string", "null"], "pattern": SE_PATTERN
            })
        );
        assert!(
            !create_de.to_string().contains("$defs/Amount"),
            "no Amount definition in create schema: {create_de}"
        );

        // MCP tool input: LogQuantityParam lives in $defs.
        let mcp_schema = deserialize_schema::<CreateLogParams>();
        assert_eq!(
            mcp_schema["$defs"]["LogQuantityParam"]["properties"]["amount"],
            serde_json::json!({
                "description": "Positive decimal amount.",
                "type": ["string", "number"], "pattern": DE_PATTERN
            })
        );
        assert!(
            !mcp_schema.to_string().contains("$defs/Amount"),
            "no Amount definition in MCP schema: {mcp_schema}"
        );
    }

    fn finite_amounts() -> impl Strategy<Value = Amount> {
        prop_oneof![
            any::<f64>().prop_filter("finite in range", |v| v.is_finite() && v.abs() <= MAX_ABS),
            // Tiny and large magnitudes the format must still handle.
            Just(0.0000003),
            Just(-0.0000003),
            Just(0.000001),
            Just(840000000.1234567),
            Just(1e20),
            Just(-0.0),
        ]
        // Signed zero flows through Amount::new, which normalizes it;
        // the generator deliberately does not pre-normalize.
        .prop_map(|v| Amount::new(v).expect("finite in range"))
    }

    fn assert_within_ulp_and_wire_ulp(
        left: Amount,
        right: Amount,
        scale_hint: f64,
    ) -> Result<(), proptest::test_runner::TestCaseError> {
        let diff = (left.as_f64() - right.as_f64()).abs();
        let scale = scale_hint
            .max(left.as_f64().abs())
            .max(right.as_f64().abs());
        // A handful of correctly-rounded operations accumulate at most a
        // few ulps; the subnormal floor keeps the bound meaningful near
        // zero without an absolute epsilon that swallows wire ulps.
        let ulp_tol = scale * f64::EPSILON * 8.0 + f64::from_bits(8);
        prop_assert!(
            diff <= ulp_tol,
            "left {left} vs right {right} differ by {diff} beyond {ulp_tol}"
        );
        let canonical_diff = (left.round_dp(6).as_f64() - right.round_dp(6).as_f64()).abs();
        prop_assert!(
            canonical_diff <= 1e-6 + ulp_tol,
            "canonical left {left} vs right {right} differ by {canonical_diff}"
        );
        Ok(())
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(256))]

        // Property: canonical output is a plain decimal with at most 6dp,
        // never exponent notation, and `-0` never appears.
        // Why: wire consumers decode strings with a decimal pattern at ≤6dp.
        #[test]
        fn canonical_form_is_plain_decimal_at_most_six_places(value in finite_amounts()) {
            let text = value.to_canonical_string();
            prop_assert!(!text.contains(['e', 'E']), "exponent in {text}");
            prop_assert_ne!(text.as_str(), "-0");
            prop_assert!(!text.ends_with('.'), "trailing dot in {text}");
            if let Some((_, frac)) = text.split_once('.') {
                prop_assert!(frac.len() <= 6, "more than 6dp in {text}");
                prop_assert!(!frac.ends_with('0') || frac.len() == 1 && frac == "0", "untrimmed {text}");
            }
            // Round-trip through the wire equals round_dp(6) and is idempotent.
            let reparsed: Amount = text.parse().expect("canonical parses");
            prop_assert_eq!(reparsed, value.round_dp(6));
            // Independent oracle: the stdlib formatter's own 6dp rounding
            // must land within one wire ulp (plus a few f64 ulps at large
            // magnitudes) of the shortest-decimal result.
            let via_formatter: f64 = format!("{:.6}", value.as_f64())
                .parse()
                .expect("formatter output parses");
            let diff = (reparsed.as_f64() - via_formatter).abs();
            prop_assert!(
                diff <= 1e-6 + value.as_f64().abs() * f64::EPSILON * 4.0,
                "canonical {text} vs formatter {via_formatter} differ by {diff} for {value:?}"
            );
            prop_assert_eq!(reparsed.to_canonical_string(), text);
            prop_assert_eq!(value.round_dp(6).round_dp(6), value.round_dp(6));
        }

        // Property: Eq/Hash/Ord agree on generated values (incl. raw -0.0
        // inputs, which Amount::new normalizes during wrapping).
        // Why: grouping and map keys rely on canonical equality.
        #[test]
        fn eq_hash_ord_are_consistent(a in finite_amounts(), b in finite_amounts()) {
            let mut set = HashSet::new();
            set.insert(a);
            prop_assert_eq!(set.contains(&b), a == b);
            prop_assert_eq!(a.cmp(&b), b.cmp(&a).reverse());
            prop_assert_eq!(a == b, a.cmp(&b) == Ordering::Equal);
            // Hash uses canonical bits: equal values (post-normalization) share bits.
            if a == b {
                prop_assert_eq!(a.as_f64().to_bits(), b.as_f64().to_bits());
            }
        }

        // Property: reassociation stays within a few f64 ulps and one
        // canonical wire ulp. (Two-operand commutativity is bit-exact in
        // IEEE arithmetic, so it would prove nothing; associativity is
        // where f64 evaluation order actually bites.)
        // Why: nutrient totals must not depend on summation order beyond
        // float noise and the 6dp wire rounding.
        #[test]
        fn arithmetic_associativity_within_ulp_and_wire_ulp(
            a in finite_amounts(),
            b in finite_amounts(),
            c in finite_amounts(),
        ) {
            let (x, y, z) = (a.as_f64(), b.as_f64(), c.as_f64());
            // Addition chain: assume every partial result stays an
            // accepted Amount so the operations cannot panic.
            let s1 = x + y;
            let s2 = y + z;
            let t1 = s1 + z;
            let t2 = x + s2;
            prop_assume!(s1.is_finite() && s1.abs() <= MAX_ABS);
            prop_assume!(s2.is_finite() && s2.abs() <= MAX_ABS);
            prop_assume!(t1.is_finite() && t1.abs() <= MAX_ABS);
            prop_assume!(t2.is_finite() && t2.abs() <= MAX_ABS);
            let left = a + b + c;
            let right = a + (b + c);
            // Cancellation can make the result far smaller than the
            // operands; reassociation error scales with the operands.
            let sum_hint = x.abs().max(y.abs()).max(z.abs()).max(t1.abs()).max(t2.abs());
            assert_within_ulp_and_wire_ulp(left, right, sum_hint)?;
            // Multiplication chain, same assumptions.
            let p1 = x * y;
            let p2 = y * z;
            let m1 = p1 * z;
            let m2 = x * p2;
            prop_assume!(p1.is_finite() && p1.abs() <= MAX_ABS);
            prop_assume!(p2.is_finite() && p2.abs() <= MAX_ABS);
            prop_assume!(m1.is_finite() && m1.abs() <= MAX_ABS);
            prop_assume!(m2.is_finite() && m2.abs() <= MAX_ABS);
            // Subnormal intermediates lose relative precision by
            // construction; reassociation bounds only apply to normals.
            prop_assume!(p1 == 0.0 || p1.abs() >= f64::MIN_POSITIVE);
            prop_assume!(p2 == 0.0 || p2.abs() >= f64::MIN_POSITIVE);
            prop_assume!(m1 == 0.0 || m1.abs() >= f64::MIN_POSITIVE);
            prop_assume!(m2 == 0.0 || m2.abs() >= f64::MIN_POSITIVE);
            let left = a * b * c;
            let right = a * (b * c);
            assert_within_ulp_and_wire_ulp(left, right, m1.abs().max(m2.abs()))?;
        }
    }

    #[test]
    fn sea_query_value_conversion_round_trips() {
        let value = amount(19.36765);
        let sea: Value = value.into();
        assert_eq!(sea, Value::Double(Some(19.36765)));
        assert_eq!(
            <Amount as ValueType>::try_from(sea).expect("convert"),
            value
        );
        let none: Value = Option::<Amount>::None.into();
        assert_eq!(none, Value::Double(None));
        assert!(<Amount as ValueType>::try_from(Value::Double(None)).is_err());
        assert!(<Amount as ValueType>::try_from(Value::Double(Some(f64::NAN))).is_err());
        assert_eq!(
            <Amount as ValueType>::try_from(Value::Int(Some(42))).expect("int converts"),
            Amount::from(42)
        );
    }

    #[cfg_attr(
        feature = "engine-postgres",
        sqlx::test(migrations = "migrations/postgres")
    )]
    #[cfg_attr(
        all(feature = "engine-sqlite", not(feature = "engine-postgres")),
        sqlx::test(migrations = "migrations/sqlite")
    )]
    async fn sqlx_round_trip_and_non_finite_decode_fails(pool: crate::db::DbPool) {
        #[cfg(feature = "engine-postgres")]
        {
            let stored: Amount = sqlx::query_scalar("SELECT $1::double precision")
                .bind(amount(19.36765))
                .fetch_one(&pool)
                .await
                .expect("round-trip Amount");
            assert_eq!(stored, amount(19.36765));

            let stored_some: Option<Amount> = sqlx::query_scalar("SELECT $1::double precision")
                .bind(Some(amount(-2.5)))
                .fetch_one(&pool)
                .await
                .expect("round-trip Option Some");
            assert_eq!(stored_some, Some(amount(-2.5)));

            let stored_none: Option<Amount> = sqlx::query_scalar("SELECT NULL::double precision")
                .fetch_one(&pool)
                .await
                .expect("round-trip NULL");
            assert_eq!(stored_none, None);

            // Raw non-finite doubles in the database must fail to decode.
            for sql in [
                "SELECT 'NaN'::double precision",
                "SELECT 'Infinity'::double precision",
                "SELECT '-Infinity'::double precision",
            ] {
                let result: Result<Amount, _> = sqlx::query_scalar(sql).fetch_one(&pool).await;
                assert!(result.is_err(), "{sql} must reject non-finite decode");
            }

            // A raw negative zero decodes to canonical positive zero bits.
            let neg_zero: Amount = sqlx::query_scalar("SELECT '-0'::double precision")
                .fetch_one(&pool)
                .await
                .expect("decode -0");
            assert_eq!(neg_zero.as_f64().to_bits(), 0.0f64.to_bits());
        }
        #[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
        {
            let stored: Amount = sqlx::query_scalar("SELECT $1")
                .bind(amount(19.36765))
                .fetch_one(&pool)
                .await
                .expect("round-trip Amount");
            assert_eq!(stored, amount(19.36765));

            let stored_some: Option<Amount> = sqlx::query_scalar("SELECT $1")
                .bind(Some(amount(-2.5)))
                .fetch_one(&pool)
                .await
                .expect("round-trip Option Some");
            assert_eq!(stored_some, Some(amount(-2.5)));

            let stored_none: Option<Amount> = sqlx::query_scalar("SELECT $1")
                .bind(Option::<Amount>::None)
                .fetch_one(&pool)
                .await
                .expect("round-trip Option None bind");
            assert_eq!(stored_none, None);

            // SQLite stores a bound NaN as NULL (so Amount decode sees SQL
            // NULL and fails); positive/negative infinity are stored as REAL
            // and must fail Amount's finite-decode guard.
            let nan_is_null: bool = sqlx::query_scalar("SELECT $1 IS NULL")
                .bind(f64::NAN)
                .fetch_one(&pool)
                .await
                .expect("probe NaN storage");
            assert!(nan_is_null, "SQLite must store NaN as NULL");
            let nan_result: Result<Amount, _> = sqlx::query_scalar("SELECT $1")
                .bind(f64::NAN)
                .fetch_one(&pool)
                .await;
            assert!(
                nan_result.is_err(),
                "stored NaN-as-NULL must reject Amount decode"
            );
            for value in [f64::INFINITY, f64::NEG_INFINITY] {
                let raw: f64 = sqlx::query_scalar("SELECT $1")
                    .bind(value)
                    .fetch_one(&pool)
                    .await
                    .expect("SQLite stores infinity as REAL");
                assert_eq!(raw.to_bits(), value.to_bits());
                let result: Result<Amount, _> = sqlx::query_scalar("SELECT $1")
                    .bind(value)
                    .fetch_one(&pool)
                    .await;
                assert!(result.is_err(), "{value} must reject non-finite decode");
            }

            // A raw negative zero decodes to canonical positive zero bits.
            let neg_zero: Amount = sqlx::query_scalar("SELECT $1")
                .bind(-0.0f64)
                .fetch_one(&pool)
                .await
                .expect("decode -0");
            assert_eq!(neg_zero.as_f64().to_bits(), 0.0f64.to_bits());
        }
    }

    #[cfg_attr(
        feature = "engine-postgres",
        sqlx::test(migrations = "migrations/postgres")
    )]
    #[cfg_attr(
        all(feature = "engine-sqlite", not(feature = "engine-postgres")),
        sqlx::test(migrations = "migrations/sqlite")
    )]
    async fn fresh_database_has_no_numeric_columns_and_checks_survive(pool: crate::db::DbPool) {
        // Every former NUMERIC amount column is now an exact float type, and
        // no NUMERIC columns remain anywhere in the schema.
        let expected: &[(&str, &str, bool)] = &[
            ("units", "canonical_grams", false),
            ("products", "default_quantity", false),
            ("product_nutrients", "amount_per_100g", true),
            ("product_servings", "grams_per_unit", true),
            ("food_logs", "quantity", true),
            ("food_log_nutrients", "amount", true),
            ("meals", "total_quantity_amount", false),
            ("meal_components", "quantity", true),
            ("staging_product_nutrients", "amount_per_100g", true),
            ("staging_product_servings", "grams_per_unit", true),
            ("goal_target_versions", "calorie_target", true),
            ("goal_target_versions", "protein_target_g", true),
            ("goal_target_versions", "carbs_target_g", true),
            ("goal_target_versions", "fat_target_g", true),
        ];
        assert_eq!(expected.len(), 14);

        #[cfg(feature = "engine-postgres")]
        {
            let numeric_count: i64 = sqlx::query_scalar(
                "SELECT COUNT(*) FROM information_schema.columns WHERE udt_name = 'numeric' AND table_schema = 'public'",
            )
            .fetch_one(&pool)
            .await
            .expect("count numeric columns");
            assert_eq!(numeric_count, 0);

            for (table, column, not_null) in expected {
                let udt: String = sqlx::query_scalar(
                    "SELECT udt_name FROM information_schema.columns \
                     WHERE table_name = $1 AND column_name = $2 AND table_schema = 'public'",
                )
                .bind(table)
                .bind(column)
                .fetch_one(&pool)
                .await
                .unwrap_or_else(|e| panic!("{table}.{column} must exist: {e}"));
                assert_eq!(udt, "float8", "{table}.{column} must be double precision");

                let nullable: String = sqlx::query_scalar(
                    "SELECT is_nullable FROM information_schema.columns \
                     WHERE table_schema = 'public' AND table_name = $1 AND column_name = $2",
                )
                .bind(table)
                .bind(column)
                .fetch_one(&pool)
                .await
                .unwrap_or_else(|e| panic!("{table}.{column} must exist: {e}"));
                assert_eq!(
                    nullable,
                    if *not_null { "NO" } else { "YES" },
                    "{table}.{column} nullability must survive migration"
                );
            }
        }
        #[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
        {
            for (table, column, not_null) in expected {
                let rows: Vec<(i64, String, String, i64, Option<String>, i64)> = sqlx::query_as(
                    sqlx::AssertSqlSafe(format!("PRAGMA table_info(\"{table}\")")),
                )
                .fetch_all(&pool)
                .await
                .expect("read table_info");
                let row = rows
                    .into_iter()
                    .find(|row| row.1 == *column)
                    .unwrap_or_else(|| panic!("{table}.{column} must exist"));
                assert_eq!(row.2, "REAL", "{table}.{column} must be declared REAL");
                assert_eq!(
                    row.3 != 0,
                    *not_null,
                    "{table}.{column} nullability must survive migration"
                );
            }
            let tables: Vec<String> = sqlx::query_scalar(
                "SELECT name FROM sqlite_master \
                 WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name <> '_sqlx_migrations'",
            )
            .fetch_all(&pool)
            .await
            .expect("list sqlite tables");
            for table in tables {
                let rows: Vec<(i64, String, String, i64, Option<String>, i64)> = sqlx::query_as(
                    sqlx::AssertSqlSafe(format!("PRAGMA table_info(\"{table}\")")),
                )
                .fetch_all(&pool)
                .await
                .expect("read table_info");
                for row in rows {
                    assert_ne!(
                        row.2.to_ascii_uppercase(),
                        "NUMERIC",
                        "{table}.{} must not be declared NUMERIC",
                        row.1
                    );
                }
            }
        }

        // CHECK constraints survive: a negative default quantity is still
        // rejected, a positive one is accepted.
        let now = crate::db::DbTimestamp::now();
        let bad_product_id = uuid::Uuid::new_v4();
        let bad = sqlx::query(
            "INSERT INTO products (id, source, source_id, visibility, name, default_quantity, default_unit, created_at, updated_at) \
             VALUES ($1, 'OFF', 'bad-quantity', 'global', 'Bad Quantity', -1, 'g', $2, $2)",
        )
        .bind(bad_product_id)
        .bind(now)
        .execute(&pool)
        .await;
        assert!(bad.is_err(), "negative default_quantity must violate CHECK");

        let product_id = uuid::Uuid::new_v4();
        let returned_id: uuid::Uuid = sqlx::query_scalar(
            "INSERT INTO products (id, source, source_id, visibility, name, default_quantity, default_unit, created_at, updated_at) \
             VALUES ($1, 'OFF', 'good-quantity', 'global', 'Good Quantity', 10, 'g', $2, $2) RETURNING id",
        )
        .bind(product_id)
        .bind(now)
        .fetch_one(&pool)
        .await
        .expect("valid product insert");
        assert_eq!(returned_id, product_id);
        let nutrient_id: uuid::Uuid =
            sqlx::query_scalar("SELECT id FROM nutrients WHERE code = 'ENERGY_KCAL'")
                .fetch_one(&pool)
                .await
                .expect("seeded nutrient");
        let bad_nutrient = sqlx::query(
            "INSERT INTO product_nutrients (product_id, nutrient_id, amount_per_100g, created_at, updated_at) \
             VALUES ($1, $2, -0.5, $3, $3)",
        )
        .bind(product_id)
        .bind(nutrient_id)
        .bind(now)
        .execute(&pool)
        .await;
        assert!(
            bad_nutrient.is_err(),
            "negative amount_per_100g must violate CHECK"
        );

        // Remaining amount CHECKs survived too: serving grams must be
        // positive in both the catalog and staging tables.
        let bad_serving = sqlx::query(
            "INSERT INTO product_servings (id, product_id, unit, grams_per_unit, position, created_at) \
             VALUES ($1, $2, 'g', -1, 0, $3)",
        )
        .bind(uuid::Uuid::new_v4())
        .bind(product_id)
        .bind(now)
        .execute(&pool)
        .await;
        assert!(
            bad_serving.is_err(),
            "negative grams_per_unit must violate CHECK"
        );

        let import_id = uuid::Uuid::new_v4();
        sqlx::query(
            "INSERT INTO imports (id, source, status, created_at) VALUES ($1, 'OFF', 'pending', $2)",
        )
        .bind(import_id)
        .bind(now)
        .execute(&pool)
        .await
        .expect("valid import insert");
        let bad_staging = sqlx::query(
            "INSERT INTO staging_product_servings \
             (import_id, source, source_id, unit, grams_per_unit) \
             VALUES ($1, 'OFF', 'staging-check', 'g', -5)",
        )
        .bind(import_id)
        .execute(&pool)
        .await;
        assert!(
            bad_staging.is_err(),
            "negative staging grams_per_unit must violate CHECK"
        );
    }

    #[cfg_attr(
        feature = "engine-postgres",
        sqlx::test(migrations = "migrations/postgres")
    )]
    #[cfg_attr(
        all(feature = "engine-sqlite", not(feature = "engine-postgres")),
        sqlx::test(migrations = "migrations/sqlite")
    )]
    async fn postgres_storage_is_exact_f64_while_wire_rounds(pool: crate::db::DbPool) {
        // Storage keeps the exact f64 bits; only the wire string rounds
        // to 6dp. A tiny value renders as "0" on the wire but must come
        // back bit-identical, and a >6dp large value must not be
        // truncated to its wire form in storage.
        for (value, wire) in [
            (0.0000003f64, "0"),
            (840000000.1234567f64, "840000000.123457"),
        ] {
            let stored_amount = amount(value);
            assert_eq!(stored_amount.to_canonical_string(), wire);
            #[cfg(feature = "engine-postgres")]
            let row: (Amount, f64) =
                sqlx::query_as("SELECT $1::double precision, $1::double precision")
                    .bind(stored_amount)
                    .fetch_one(&pool)
                    .await
                    .expect("storage round-trip");
            #[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
            let row: (Amount, f64) = sqlx::query_as("SELECT $1, $1")
                .bind(stored_amount)
                .fetch_one(&pool)
                .await
                .expect("storage round-trip");
            assert_eq!(
                row.0.as_f64().to_bits(),
                value.to_bits(),
                "Amount bits must survive storage for {value}"
            );
            assert_eq!(
                row.1.to_bits(),
                value.to_bits(),
                "raw float8 bits must survive storage for {value}"
            );
            assert_eq!(row.0, stored_amount);
        }
        let tiny = amount(0.0000003);
        assert_eq!(tiny.to_canonical_string(), "0");
        assert_eq!(tiny.as_f64(), 0.0000003, "stored value is not wire-rounded");
    }

    #[cfg_attr(
        feature = "engine-postgres",
        sqlx::test(migrations = "migrations/postgres")
    )]
    #[cfg_attr(
        all(feature = "engine-sqlite", not(feature = "engine-postgres")),
        sqlx::test(migrations = "migrations/sqlite")
    )]
    async fn sea_query_binding_round_trips_through_database(pool: crate::db::DbPool) {
        use sea_query::{Expr, Query};
        use sea_query_sqlx::SqlxBinder;

        let value = amount(52.345);
        let query = Query::select().expr(Expr::val(value)).to_owned();
        let (sql, values) = query.build_sqlx(crate::db::QB);
        let stored: Amount =
            sqlx::query_scalar_with::<_, Amount, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_one(&pool)
                .await
                .expect("sea-query Amount round-trip");
        assert_eq!(stored, value);

        let query = Query::select()
            .expr(Expr::val(Option::<Amount>::None))
            .to_owned();
        let (sql, values) = query.build_sqlx(crate::db::QB);
        let stored_none: Option<Amount> = sqlx::query_scalar_with::<_, Option<Amount>, _>(
            sqlx::AssertSqlSafe(sql.as_str()),
            values,
        )
        .fetch_one(&pool)
        .await
        .expect("sea-query Amount NULL round-trip");
        assert_eq!(stored_none, None);
    }
}
