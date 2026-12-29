use chrono::NaiveDate;

/// Only `YYYY-MM-DD`. Chrono's `%Y` also takes signs, more than four digits and
/// missing padding, which the database's date checks then refuse.
pub fn parse_strict_date(value: &str) -> Option<NaiveDate> {
    let bytes = value.as_bytes();
    let is_padded = bytes.len() == 10
        && bytes.iter().enumerate().all(|(index, byte)| match index {
            4 | 7 => *byte == b'-',
            _ => byte.is_ascii_digit(),
        });
    if !is_padded {
        return None;
    }
    NaiveDate::parse_from_str(value, "%Y-%m-%d").ok()
}
