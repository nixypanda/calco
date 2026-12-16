//! Exact JSON canonicalization for cross-engine dedup.
//!
//! Postgres `jsonb` equality is semantic: object key order and duplicate keys
//! collapse (last duplicate wins), strings compare after unescaping, and
//! numbers compare as arbitrary-precision decimals (`1 = 1.0 = 1.00`,
//! `1e2 = 100`, `-0 = 0`, while `1.0000000000000000001 != 1`). SQLite stores
//! JSON as TEXT, so we parse the JSON text ourselves rather than going through
//! `serde_json::Value` (which would collapse large integers and high-precision
//! decimals into `f64`).
//!
//! The canonical form is a deterministic string with distinct type prefixes:
//! - `null`, `true`, `false`
//! - strings: canonical JSON string with decoded escapes and raw UTF-8
//! - numbers: `n:<sign><significant digits>e<decimal exponent>`
//! - arrays: `[` + canonical elements in order + `]`
//! - objects: `{` + canonical key/value pairs sorted by decoded key + `}`
//!   (last duplicate key wins).

use std::collections::BTreeMap;
use std::fmt;

/// Maximum JSON nesting depth, matching SQLite's `json_valid()` limit.
pub const MAX_JSON_DEPTH: usize = 1000;
const POSTGRES_MAX_INTEGER_DIGITS: i64 = 131_072;
const POSTGRES_MAX_FRACTION_DIGITS: i64 = 16_383;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JsonCanonicalError {
    message: String,
    position: usize,
}

impl JsonCanonicalError {
    fn new(position: usize, message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            position,
        }
    }
}

impl fmt::Display for JsonCanonicalError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "invalid JSON at byte {}: {}",
            self.position, self.message
        )
    }
}

impl std::error::Error for JsonCanonicalError {}

/// Parse JSON text and produce an exact, deterministic canonical form.
pub fn canonicalize_json_text(text: &str) -> Result<String, JsonCanonicalError> {
    let mut parser = Parser { text, pos: 0 };
    let canonical = parser.parse_value(0)?;
    parser.skip_whitespace();
    if parser.pos != parser.text.len() {
        return Err(parser.error("trailing characters after JSON value"));
    }
    Ok(canonical)
}

struct Parser<'a> {
    text: &'a str,
    pos: usize,
}

impl<'a> Parser<'a> {
    fn bytes(&self) -> &'a [u8] {
        self.text.as_bytes()
    }

    fn peek(&self) -> Option<u8> {
        self.bytes().get(self.pos).copied()
    }

    fn error(&self, message: impl Into<String>) -> JsonCanonicalError {
        JsonCanonicalError::new(self.pos, message)
    }

    fn skip_whitespace(&mut self) {
        while let Some(byte) = self.peek() {
            if matches!(byte, b' ' | b'\t' | b'\n' | b'\r') {
                self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn expect_keyword(&mut self, keyword: &str) -> Result<(), JsonCanonicalError> {
        if self.text[self.pos..].starts_with(keyword) {
            self.pos += keyword.len();
            Ok(())
        } else {
            Err(self.error(format!("expected `{keyword}`")))
        }
    }

    fn parse_value(&mut self, depth: usize) -> Result<String, JsonCanonicalError> {
        if depth > MAX_JSON_DEPTH {
            return Err(self.error(format!(
                "JSON nesting exceeds maximum depth {MAX_JSON_DEPTH}"
            )));
        }
        self.skip_whitespace();
        match self.peek() {
            Some(b'n') => {
                self.expect_keyword("null")?;
                Ok("null".to_owned())
            }
            Some(b't') => {
                self.expect_keyword("true")?;
                Ok("true".to_owned())
            }
            Some(b'f') => {
                self.expect_keyword("false")?;
                Ok("false".to_owned())
            }
            Some(b'"') => {
                let decoded = self.parse_string()?;
                Ok(quote_json_string(&decoded))
            }
            Some(b'[') => self.parse_array(depth),
            Some(b'{') => self.parse_object(depth),
            Some(byte) if byte == b'-' || byte.is_ascii_digit() => self.parse_number(),
            Some(_) => Err(self.error("unexpected character")),
            None => Err(self.error("unexpected end of input")),
        }
    }

    fn parse_array(&mut self, depth: usize) -> Result<String, JsonCanonicalError> {
        self.pos += 1; // '['
        let mut out = String::from("[");
        self.skip_whitespace();
        if self.peek() == Some(b']') {
            self.pos += 1;
            out.push(']');
            return Ok(out);
        }
        let mut first = true;
        loop {
            self.skip_whitespace();
            let element = self.parse_value(depth + 1)?;
            if !first {
                out.push(',');
            }
            first = false;
            out.push_str(&element);
            self.skip_whitespace();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                }
                Some(b']') => {
                    self.pos += 1;
                    out.push(']');
                    return Ok(out);
                }
                _ => return Err(self.error("expected ',' or ']' in array")),
            }
        }
    }

    fn parse_object(&mut self, depth: usize) -> Result<String, JsonCanonicalError> {
        self.pos += 1; // '{'
        // BTreeMap iterates keys in Rust string (UTF-8 byte) order and insert
        // overwrites earlier duplicates, matching Postgres jsonb's last-wins
        // duplicate key handling.
        let mut entries: BTreeMap<String, String> = BTreeMap::new();
        self.skip_whitespace();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok("{}".to_owned());
        }
        loop {
            self.skip_whitespace();
            let key = self.parse_string()?;
            self.skip_whitespace();
            if self.peek() != Some(b':') {
                return Err(self.error("expected ':' in object"));
            }
            self.pos += 1;
            let value = self.parse_value(depth + 1)?;
            entries.insert(key, value);
            self.skip_whitespace();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                }
                Some(b'}') => {
                    self.pos += 1;
                    break;
                }
                _ => return Err(self.error("expected ',' or '}' in object")),
            }
        }
        let mut out = String::from("{");
        for (index, (key, value)) in entries.into_iter().enumerate() {
            if index > 0 {
                out.push(',');
            }
            out.push_str(&quote_json_string(&key));
            out.push(':');
            out.push_str(&value);
        }
        out.push('}');
        Ok(out)
    }

    fn parse_string(&mut self) -> Result<String, JsonCanonicalError> {
        if self.peek() != Some(b'"') {
            return Err(self.error("expected string"));
        }
        self.pos += 1;
        let mut out = String::new();
        while let Some(byte) = self.peek() {
            match byte {
                b'"' => {
                    self.pos += 1;
                    return Ok(out);
                }
                b'\\' => {
                    self.pos += 1;
                    let escape = self
                        .peek()
                        .ok_or_else(|| self.error("unterminated escape sequence"))?;
                    self.pos += 1;
                    match escape {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{0008}'),
                        b'f' => out.push('\u{000C}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let first = self.parse_hex_quad()?;
                            let scalar = if (0xD800..=0xDBFF).contains(&first) {
                                if self.peek() != Some(b'\\')
                                    || self.bytes().get(self.pos + 1) != Some(&b'u')
                                {
                                    return Err(self.error("unpaired high surrogate"));
                                }
                                self.pos += 2;
                                let second = self.parse_hex_quad()?;
                                if !(0xDC00..=0xDFFF).contains(&second) {
                                    return Err(self.error("invalid low surrogate"));
                                }
                                0x10000
                                    + (((first as u32 - 0xD800) << 10) | (second as u32 - 0xDC00))
                            } else if (0xDC00..=0xDFFF).contains(&first) {
                                return Err(self.error("unpaired low surrogate"));
                            } else {
                                first as u32
                            };
                            let ch = char::from_u32(scalar)
                                .ok_or_else(|| self.error("invalid unicode scalar"))?;
                            if ch == '\0' {
                                return Err(self
                                    .error("NUL character is not supported by PostgreSQL jsonb"));
                            }
                            out.push(ch);
                        }
                        _ => return Err(self.error("invalid escape sequence")),
                    }
                }
                0x00..=0x1F => {
                    return Err(self.error("unescaped control character in string"));
                }
                0x20..=0x7F => {
                    out.push(byte as char);
                    self.pos += 1;
                }
                _ => {
                    let ch = self.text[self.pos..]
                        .chars()
                        .next()
                        .ok_or_else(|| self.error("invalid UTF-8"))?;
                    out.push(ch);
                    self.pos += ch.len_utf8();
                }
            }
        }
        Err(self.error("unterminated string"))
    }

    fn parse_hex_quad(&mut self) -> Result<u16, JsonCanonicalError> {
        let mut value = 0u16;
        for _ in 0..4 {
            let byte = self
                .peek()
                .ok_or_else(|| self.error("incomplete unicode escape"))?;
            let digit = match byte {
                b'0'..=b'9' => (byte - b'0') as u16,
                b'a'..=b'f' => (byte - b'a' + 10) as u16,
                b'A'..=b'F' => (byte - b'A' + 10) as u16,
                _ => return Err(self.error("invalid hex digit in unicode escape")),
            };
            self.pos += 1;
            value = (value << 4) | digit;
        }
        Ok(value)
    }

    fn parse_number(&mut self) -> Result<String, JsonCanonicalError> {
        let negative = if self.peek() == Some(b'-') {
            self.pos += 1;
            true
        } else {
            false
        };
        let int_start = self.pos;
        match self.peek() {
            Some(b'0') => {
                self.pos += 1;
                if matches!(self.peek(), Some(b'0'..=b'9')) {
                    return Err(self.error("leading zero in number"));
                }
            }
            Some(b'1'..=b'9') => {
                self.pos += 1;
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            _ => return Err(self.error("invalid number")),
        }
        let int_digits = &self.text[int_start..self.pos];

        let mut frac_digits = "";
        if self.peek() == Some(b'.') {
            self.pos += 1;
            let frac_start = self.pos;
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(self.error("invalid fractional part"));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
            frac_digits = &self.text[frac_start..self.pos];
        }

        let mut exponent: i64 = 0;
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.pos += 1;
            let negative_exponent = match self.peek() {
                Some(b'+') => {
                    self.pos += 1;
                    false
                }
                Some(b'-') => {
                    self.pos += 1;
                    true
                }
                _ => false,
            };
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(self.error("invalid exponent"));
            }
            let mut magnitude: i128 = 0;
            while let Some(byte @ b'0'..=b'9') = self.peek() {
                self.pos += 1;
                magnitude = magnitude
                    .checked_mul(10)
                    .and_then(|value| value.checked_add((byte - b'0') as i128))
                    .ok_or_else(|| self.error("exponent out of range"))?;
            }
            let signed = if negative_exponent {
                -magnitude
            } else {
                magnitude
            };
            exponent = i64::try_from(signed).map_err(|_| self.error("exponent out of range"))?;
        }

        let mut digits = String::with_capacity(int_digits.len() + frac_digits.len());
        digits.push_str(int_digits);
        digits.push_str(frac_digits);
        let frac_len =
            i64::try_from(frac_digits.len()).map_err(|_| self.error("fraction too long"))?;
        let mut decimal_exponent = exponent
            .checked_sub(frac_len)
            .ok_or_else(|| self.error("exponent out of range"))?;

        let significant = digits.trim_start_matches('0');
        if significant.is_empty() {
            // All zero spellings (0, -0, 0.0, -0.000, 0e10) normalize to 0.
            return Ok("n:0".to_owned());
        }
        let mut significant = significant.to_owned();
        while significant.ends_with('0') {
            significant.pop();
            decimal_exponent = decimal_exponent
                .checked_add(1)
                .ok_or_else(|| self.error("exponent out of range"))?;
        }
        let significant_len =
            i64::try_from(significant.len()).map_err(|_| self.error("number out of range"))?;
        let integer_digits = if decimal_exponent >= 0 {
            significant_len
                .checked_add(decimal_exponent)
                .ok_or_else(|| self.error("number out of range"))?
        } else {
            significant_len
                .checked_add(decimal_exponent)
                .ok_or_else(|| self.error("number out of range"))?
                .max(0)
        };
        let fraction_digits = if decimal_exponent < 0 {
            decimal_exponent
                .checked_neg()
                .ok_or_else(|| self.error("number out of range"))?
        } else {
            0
        };
        if integer_digits > POSTGRES_MAX_INTEGER_DIGITS
            || fraction_digits > POSTGRES_MAX_FRACTION_DIGITS
        {
            return Err(self.error("number out of range for PostgreSQL jsonb numeric"));
        }
        let sign = if negative { "-" } else { "" };
        Ok(format!("n:{sign}{significant}e{decimal_exponent}"))
    }
}

fn quote_json_string(value: &str) -> String {
    use std::fmt::Write as _;

    let mut out = String::with_capacity(value.len() + 2);
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{0008}' => out.push_str("\\b"),
            '\u{000C}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch if (ch as u32) < 0x20 => {
                let _ = write!(out, "\\u{:04x}", ch as u32);
            }
            ch => out.push(ch),
        }
    }
    out.push('"');
    out
}
