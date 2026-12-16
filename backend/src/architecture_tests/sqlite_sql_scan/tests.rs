#![cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]

//! Cheap tripwire for obvious `engine-sqlite` regressions (Postgres-only
//! SQL tokens, raw chrono values bypassing `DbTimestamp`). This scan is
//! intentionally heuristic and is NOT proof of portability: the real
//! oracles are the full backend suite on SQLite (Phase 4) and snapshot
//! equality on migrated data (Phase 6).
//!
//! Known limits: SQL assembled through `format!`/`concat!`, identifiers
//! hidden behind aliases/constants, and cfg gates on non-item expressions
//! or match arms (only item-level cfg on fn/impl/mod/use/const/static/
//! struct/etc. is honored) are not tracked.

use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};

const PG_ONLY_TEST_FILES: &[&str] = &[
    "architecture_tests/sqlite_sql_scan/tests.rs",
    "catalog/infra/db/product/tests.rs",
    "db/sqlite_tests.rs",
    "journal/food_log/app/test_support.rs",
];

struct Literal {
    end: usize,
    content_start: usize,
    content_end: usize,
    is_string: bool,
}

fn is_ident_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'_'
}

fn blank_range(out: &mut [char], start: usize, end: usize) {
    for ch in &mut out[start..end] {
        if *ch != '\n' && *ch != '\r' {
            *ch = ' ';
        }
    }
}

fn line_comment_end(chars: &[char], start: usize) -> usize {
    let mut i = start;
    while i < chars.len() && chars[i] != '\n' {
        i += 1;
    }
    i
}

fn block_comment_end(chars: &[char], start: usize) -> usize {
    let mut i = start + 2;
    let mut depth = 1usize;
    while i < chars.len() && depth > 0 {
        if chars[i] == '/' && chars.get(i + 1) == Some(&'*') {
            depth += 1;
            i += 2;
        } else if chars[i] == '*' && chars.get(i + 1) == Some(&'/') {
            depth -= 1;
            i += 2;
        } else {
            i += 1;
        }
    }
    i
}

fn raw_string_prefix(chars: &[char], start: usize) -> Option<(usize, usize)> {
    let mut i = start;
    if matches!(chars.get(i), Some('b') | Some('c')) {
        if chars.get(i + 1) == Some(&'r') {
            i += 2;
        } else {
            return None;
        }
    } else if chars.get(i) == Some(&'r') {
        i += 1;
    } else {
        return None;
    }
    let mut hashes = 0usize;
    while chars.get(i) == Some(&'#') {
        hashes += 1;
        i += 1;
    }
    if chars.get(i) == Some(&'"') {
        Some((i, hashes))
    } else {
        None
    }
}

fn normal_string_end(chars: &[char], quote: usize) -> usize {
    let mut i = quote + 1;
    while i < chars.len() {
        match chars[i] {
            '\\' => i += 2,
            '"' => return i + 1,
            _ => i += 1,
        }
    }
    chars.len()
}

fn char_literal_end(chars: &[char], quote: usize) -> Option<usize> {
    if chars.get(quote + 1) == Some(&'\\') {
        let mut i = quote + 1;
        while i < chars.len() {
            if chars[i] == '\\' {
                i += 2;
            } else if chars[i] == '\'' {
                return Some(i + 1);
            } else {
                i += 1;
            }
        }
        Some(chars.len())
    } else if chars.get(quote + 2) == Some(&'\'') {
        Some(quote + 3)
    } else {
        None
    }
}

fn literal_at(chars: &[char], start: usize) -> Option<Literal> {
    let current = *chars.get(start)?;
    if current == '"' {
        let end = normal_string_end(chars, start);
        return Some(Literal {
            end,
            content_start: start + 1,
            content_end: end.saturating_sub(1).max(start + 1),
            is_string: true,
        });
    }
    if matches!(current, 'b' | 'c') && chars.get(start + 1) == Some(&'"') {
        let quote = start + 1;
        let end = normal_string_end(chars, quote);
        return Some(Literal {
            end,
            content_start: quote + 1,
            content_end: end.saturating_sub(1).max(quote + 1),
            is_string: true,
        });
    }
    if let Some((quote, hashes)) = raw_string_prefix(chars, start) {
        let mut i = quote + 1;
        while i < chars.len() {
            if chars[i] == '"' {
                let mut closing = true;
                for offset in 0..hashes {
                    if chars.get(i + 1 + offset) != Some(&'#') {
                        closing = false;
                        break;
                    }
                }
                if closing {
                    let end = i + 1 + hashes;
                    return Some(Literal {
                        end,
                        content_start: quote + 1,
                        content_end: i,
                        is_string: true,
                    });
                }
            }
            i += 1;
        }
        return Some(Literal {
            end: chars.len(),
            content_start: quote + 1,
            content_end: chars.len(),
            is_string: true,
        });
    }
    if current == '\'' {
        return char_literal_end(chars, start).map(|end| Literal {
            end,
            content_start: 0,
            content_end: 0,
            is_string: false,
        });
    }
    if current == 'b' && chars.get(start + 1) == Some(&'\'') {
        return char_literal_end(chars, start + 1).map(|end| Literal {
            end,
            content_start: 0,
            content_end: 0,
            is_string: false,
        });
    }
    None
}

fn skip_brace_block(chars: &[char], open: usize) -> usize {
    let mut depth = 1usize;
    let mut i = open + 1;
    while i < chars.len() {
        if chars[i] == '/' && chars.get(i + 1) == Some(&'/') {
            i = line_comment_end(chars, i);
            continue;
        }
        if chars[i] == '/' && chars.get(i + 1) == Some(&'*') {
            i = block_comment_end(chars, i);
            continue;
        }
        if let Some(literal) = literal_at(chars, i) {
            i = literal.end;
            continue;
        }
        match chars[i] {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if depth == 0 {
                    return i + 1;
                }
            }
            _ => {}
        }
        i += 1;
    }
    chars.len()
}

fn skip_construct_end(chars: &[char], start: usize) -> usize {
    let mut i = start;
    let mut parens = 0i32;
    let mut brackets = 0i32;
    while i < chars.len() {
        if chars[i] == '/' && chars.get(i + 1) == Some(&'/') {
            i = line_comment_end(chars, i);
            continue;
        }
        if chars[i] == '/' && chars.get(i + 1) == Some(&'*') {
            i = block_comment_end(chars, i);
            continue;
        }
        if let Some(literal) = literal_at(chars, i) {
            i = literal.end;
            continue;
        }
        match chars[i] {
            '(' => parens += 1,
            ')' => parens -= 1,
            '[' => brackets += 1,
            ']' => brackets -= 1,
            '{' if parens == 0 && brackets == 0 => {
                let mut end = skip_brace_block(chars, i);
                while end < chars.len() && chars[end].is_whitespace() {
                    end += 1;
                }
                if chars.get(end) == Some(&';') {
                    end += 1;
                }
                return end;
            }
            ';' if parens == 0 && brackets == 0 => return i + 1,
            _ => {}
        }
        i += 1;
    }
    i
}

fn skip_ws_and_comments(chars: &[char], mut i: usize) -> usize {
    loop {
        while i < chars.len() && chars[i].is_whitespace() {
            i += 1;
        }
        if chars[i..].starts_with(&['/', '/']) {
            i = line_comment_end(chars, i);
            continue;
        }
        if chars[i..].starts_with(&['/', '*']) {
            i = block_comment_end(chars, i);
            continue;
        }
        return i;
    }
}

fn read_ident_chars(chars: &[char], start: usize) -> Option<(String, usize)> {
    let mut i = start;
    while i < chars.len() && (chars[i].is_ascii_alphanumeric() || chars[i] == '_') {
        i += 1;
    }
    if i == start {
        None
    } else {
        Some((chars[start..i].iter().collect(), i))
    }
}

fn skip_paren_group(chars: &[char], start: usize) -> usize {
    let mut depth = 0usize;
    let mut i = start;
    while i < chars.len() {
        match chars[i] {
            '(' => depth += 1,
            ')' => {
                depth = depth.saturating_sub(1);
                i += 1;
                if depth == 0 {
                    return i;
                }
                continue;
            }
            _ => {}
        }
        i += 1;
    }
    chars.len()
}

/// Only honor cfg gates attached to Rust item declarations (not match
/// arms or expression blocks) so a cfg on one arm cannot hide the
/// following ungated code.
fn is_item_start(chars: &[char], start: usize) -> bool {
    let mut i = skip_ws_and_comments(chars, start);
    loop {
        let Some((word, after)) = read_ident_chars(chars, i) else {
            return false;
        };
        match word.as_str() {
            "pub" => {
                i = skip_ws_and_comments(chars, after);
                if chars.get(i) == Some(&'(') {
                    i = skip_paren_group(chars, i);
                }
                i = skip_ws_and_comments(chars, i);
            }
            "async" | "unsafe" | "default" => {
                i = skip_ws_and_comments(chars, after);
            }
            "extern" => {
                i = skip_ws_and_comments(chars, after);
                if chars.get(i) == Some(&'"') {
                    if let Some(literal) = literal_at(chars, i) {
                        i = literal.end;
                    }
                }
                i = skip_ws_and_comments(chars, i);
            }
            "fn" | "impl" | "mod" | "use" | "const" | "static" | "struct" | "enum" | "trait"
            | "type" | "union" => return true,
            _ => return false,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum CfgValue {
    True,
    False,
    Unknown,
}

#[derive(Debug, Clone)]
enum CfgPred {
    Atom(String, Option<String>),
    All(Vec<CfgPred>),
    Any(Vec<CfgPred>),
    Not(Box<CfgPred>),
}

fn cfg_skip_ws(chars: &[char], pos: &mut usize) {
    while *pos < chars.len() && chars[*pos].is_whitespace() {
        *pos += 1;
    }
}

fn cfg_parse_string(chars: &[char], pos: &mut usize) -> Option<String> {
    cfg_skip_ws(chars, pos);
    if chars.get(*pos) != Some(&'"') {
        return None;
    }
    *pos += 1;
    let mut value = String::new();
    while *pos < chars.len() {
        match chars[*pos] {
            '\\' => {
                *pos += 1;
                let ch = *chars.get(*pos)?;
                value.push(ch);
                *pos += 1;
            }
            '"' => {
                *pos += 1;
                return Some(value);
            }
            ch => {
                value.push(ch);
                *pos += 1;
            }
        }
    }
    None
}

fn cfg_parse_pred(chars: &[char], pos: &mut usize) -> Option<CfgPred> {
    cfg_skip_ws(chars, pos);
    let (name, after) = read_ident_chars(chars, *pos)?;
    *pos = after;
    cfg_skip_ws(chars, pos);
    if chars.get(*pos) == Some(&'(') {
        *pos += 1;
        let mut args = Vec::new();
        loop {
            cfg_skip_ws(chars, pos);
            if chars.get(*pos) == Some(&')') {
                *pos += 1;
                break;
            }
            if *pos >= chars.len() {
                return None;
            }
            args.push(cfg_parse_pred(chars, pos)?);
            cfg_skip_ws(chars, pos);
            match chars.get(*pos) {
                Some(',') => *pos += 1,
                Some(')') => {
                    *pos += 1;
                    break;
                }
                _ => return None,
            }
        }
        match name.as_str() {
            "all" => Some(CfgPred::All(args)),
            "any" => Some(CfgPred::Any(args)),
            "not" if args.len() == 1 => Some(CfgPred::Not(Box::new(
                args.into_iter().next().expect("one cfg arg"),
            ))),
            _ => None,
        }
    } else if chars.get(*pos) == Some(&'=') {
        *pos += 1;
        Some(CfgPred::Atom(name, Some(cfg_parse_string(chars, pos)?)))
    } else {
        Some(CfgPred::Atom(name, None))
    }
}

fn eval_cfg(pred: &CfgPred) -> CfgValue {
    match pred {
        CfgPred::Atom(name, value) => match (name.as_str(), value.as_deref()) {
            ("test", None) => CfgValue::False,
            ("feature", Some("engine-sqlite")) => CfgValue::True,
            ("feature", Some("engine-postgres")) => CfgValue::False,
            _ => CfgValue::Unknown,
        },
        CfgPred::All(items) => {
            let mut saw_unknown = false;
            for item in items {
                match eval_cfg(item) {
                    CfgValue::False => return CfgValue::False,
                    CfgValue::Unknown => saw_unknown = true,
                    CfgValue::True => {}
                }
            }
            if saw_unknown {
                CfgValue::Unknown
            } else {
                CfgValue::True
            }
        }
        CfgPred::Any(items) => {
            let mut saw_unknown = false;
            for item in items {
                match eval_cfg(item) {
                    CfgValue::True => return CfgValue::True,
                    CfgValue::Unknown => saw_unknown = true,
                    CfgValue::False => {}
                }
            }
            if saw_unknown {
                CfgValue::Unknown
            } else {
                CfgValue::False
            }
        }
        CfgPred::Not(inner) => match eval_cfg(inner) {
            CfgValue::True => CfgValue::False,
            CfgValue::False => CfgValue::True,
            CfgValue::Unknown => CfgValue::Unknown,
        },
    }
}

/// Whether this attribute definitely disables its item under
/// `engine-sqlite` production (test code off, PG feature off). Only
/// definitely-false predicates skip; unknown/any(test, ...) items are
/// scanned conservatively.
fn cfg_skips_item(content: &str) -> bool {
    let trimmed = content.trim();
    let Some(rest) = trimmed.strip_prefix("cfg") else {
        return false;
    };
    let rest = rest.trim_start();
    if !rest.starts_with('(') {
        return false;
    }
    let chars: Vec<char> = rest.chars().collect();
    let mut pos = 1usize;
    let Some(pred) = cfg_parse_pred(&chars, &mut pos) else {
        return false;
    };
    cfg_skip_ws(&chars, &mut pos);
    if chars.get(pos) != Some(&')') {
        return false;
    }
    pos += 1;
    cfg_skip_ws(&chars, &mut pos);
    if pos != chars.len() {
        return false;
    }
    matches!(eval_cfg(&pred), CfgValue::False)
}

fn attribute_end(chars: &[char], open_bracket: usize) -> Option<(String, usize)> {
    let mut i = open_bracket + 1;
    let mut depth = 1usize;
    let mut content = String::new();
    while i < chars.len() {
        let ch = chars[i];
        if ch == '[' {
            depth += 1;
        } else if ch == ']' {
            depth -= 1;
            if depth == 0 {
                return Some((content, i + 1));
            }
        }
        if depth > 0 {
            content.push(ch);
        }
        i += 1;
    }
    None
}

/// Replace comments and definitely-inactive item declarations with
/// spaces while keeping string literals and line numbers intact.
/// Only item declarations are skipped; cfg on an expression or match
/// arm leaves the following tokens visible to the scan.
fn blank_non_sqlite_production_regions(src: &str) -> String {
    let chars: Vec<char> = src.chars().collect();
    let mut out = chars.clone();
    let mut i = 0usize;
    let mut skip_next_item = false;
    while i < chars.len() {
        if chars[i] == '/' && chars.get(i + 1) == Some(&'/') {
            let end = line_comment_end(&chars, i);
            blank_range(&mut out, i, end);
            i = end;
            continue;
        }
        if chars[i] == '/' && chars.get(i + 1) == Some(&'*') {
            let end = block_comment_end(&chars, i);
            blank_range(&mut out, i, end);
            i = end;
            continue;
        }
        if chars[i] == '#' && chars.get(i + 1) == Some(&'[') {
            if let Some((content, end)) = attribute_end(&chars, i + 1) {
                blank_range(&mut out, i, end);
                if cfg_skips_item(&content) {
                    skip_next_item = true;
                }
                i = end;
                continue;
            }
        }
        if skip_next_item {
            if chars[i].is_whitespace() {
                i += 1;
                continue;
            }
            if is_item_start(&chars, i) {
                let end = skip_construct_end(&chars, i);
                blank_range(&mut out, i, end);
                i = end;
                skip_next_item = false;
                continue;
            }
            skip_next_item = false;
        }
        if let Some(literal) = literal_at(&chars, i) {
            i = literal.end;
            continue;
        }
        i += 1;
    }
    out.into_iter().collect()
}

fn extract_string_literals(stripped: &str) -> Vec<(usize, String)> {
    let chars: Vec<char> = stripped.chars().collect();
    let mut literals = Vec::new();
    let mut line = 1usize;
    let mut i = 0usize;
    while i < chars.len() {
        if let Some(literal) = literal_at(&chars, i) {
            if literal.is_string {
                let content: String = chars[literal.content_start..literal.content_end]
                    .iter()
                    .collect();
                literals.push((line, content));
            }
            for ch in &chars[i..literal.end] {
                if *ch == '\n' {
                    line += 1;
                }
            }
            i = literal.end;
            continue;
        }
        if chars[i] == '\n' {
            line += 1;
        }
        i += 1;
    }
    literals
}

fn word_matches_at(lower: &str, pos: usize, word: &str) -> bool {
    if !lower[pos..].starts_with(word) {
        return false;
    }
    let bytes = lower.as_bytes();
    let after = pos + word.len();
    (pos == 0 || !is_ident_byte(bytes[pos - 1]))
        && (after >= bytes.len() || !is_ident_byte(bytes[after]))
}

fn find_word_offsets(lower: &str, word: &str) -> Vec<usize> {
    let bytes = lower.as_bytes();
    let mut offsets = Vec::new();
    let mut start = 0usize;
    while let Some(rel) = lower[start..].find(word) {
        let pos = start + rel;
        let before = pos == 0 || !is_ident_byte(bytes[pos - 1]);
        let after = pos + word.len() >= bytes.len() || !is_ident_byte(bytes[pos + word.len()]);
        if before && after {
            offsets.push(pos);
        }
        start = pos + word.len();
    }
    offsets
}

fn find_phrase_offsets(lower: &str, words: &[&str]) -> Vec<usize> {
    let bytes = lower.as_bytes();
    let mut offsets = Vec::new();
    'outer: for start in find_word_offsets(lower, words[0]) {
        let mut pos = start + words[0].len();
        for word in &words[1..] {
            let whitespace_start = pos;
            while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
                pos += 1;
            }
            if pos == whitespace_start || !word_matches_at(lower, pos, word) {
                continue 'outer;
            }
            pos += word.len();
        }
        offsets.push(start);
    }
    offsets
}

fn find_word_then_char_offsets(lower: &str, word: &str, expected: char) -> Vec<usize> {
    let bytes = lower.as_bytes();
    let mut offsets = Vec::new();
    for start in find_word_offsets(lower, word) {
        let mut pos = start + word.len();
        while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
            pos += 1;
        }
        if bytes.get(pos).copied() == Some(expected as u8) {
            offsets.push(start);
        }
    }
    offsets
}

fn find_extract_epoch_offsets(lower: &str) -> Vec<usize> {
    let bytes = lower.as_bytes();
    let mut offsets = Vec::new();
    for start in find_word_offsets(lower, "extract") {
        let mut pos = start + "extract".len();
        while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
            pos += 1;
        }
        if bytes.get(pos).copied() != Some(b'(') {
            continue;
        }
        pos += 1;
        while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
            pos += 1;
        }
        if word_matches_at(lower, pos, "epoch") {
            offsets.push(start);
        }
    }
    offsets
}

fn find_prefix_word_offsets(lower: &str, prefix: &str) -> Vec<usize> {
    let bytes = lower.as_bytes();
    let mut offsets = Vec::new();
    let mut start = 0usize;
    while let Some(rel) = lower[start..].find(prefix) {
        let pos = start + rel;
        let before = pos == 0 || !is_ident_byte(bytes[pos - 1]);
        let after = pos + prefix.len();
        let followed_by_ident = after < bytes.len() && is_ident_byte(bytes[after]);
        if before && followed_by_ident {
            offsets.push(pos);
        }
        start = pos + prefix.len();
    }
    offsets
}

fn sql_tokens_in_literal(content: &str) -> Vec<(usize, String)> {
    let lower = content.to_ascii_lowercase();
    let bytes = lower.as_bytes();
    let mut found: Vec<(usize, String)> = Vec::new();

    for (word, label) in [
        ("btrim", "btrim"),
        ("ilike", "ILIKE"),
        ("gen_random_uuid", "gen_random_uuid"),
        ("information_schema", "information_schema"),
        ("pg_trgm", "pg_trgm"),
        ("string_agg", "string_agg"),
        ("array_agg", "array_agg"),
        ("split_part", "split_part"),
        ("date_trunc", "date_trunc"),
        ("to_char", "to_char"),
        ("generate_series", "generate_series"),
        ("lateral", "LATERAL"),
        ("current_timestamp", "CURRENT_TIMESTAMP"),
        ("clock_timestamp", "clock_timestamp"),
    ] {
        for pos in find_word_offsets(&lower, word) {
            found.push((pos, label.to_owned()));
        }
    }
    for (prefix, label) in [("pg_", "pg_"), ("jsonb_", "jsonb_")] {
        for pos in find_prefix_word_offsets(&lower, prefix) {
            found.push((pos, label.to_owned()));
        }
    }
    for (words, label) in [
        (&["for", "update"][..], "FOR UPDATE"),
        (&["lock", "table"][..], "LOCK TABLE"),
        (&["distinct", "on"][..], "DISTINCT ON"),
        (&["similar", "to"][..], "SIMILAR TO"),
    ] {
        for pos in find_phrase_offsets(&lower, words) {
            found.push((pos, label.to_owned()));
        }
    }
    for (word, ch, label) in [
        ("similarity", '(', "similarity("),
        ("any", '(', "ANY("),
        ("array", '[', "ARRAY["),
    ] {
        for pos in find_word_then_char_offsets(&lower, word, ch) {
            found.push((pos, label.to_owned()));
        }
    }
    for pos in find_extract_epoch_offsets(&lower) {
        found.push((pos, "EXTRACT(EPOCH".to_owned()));
    }
    for pos in find_word_offsets(&lower, "now") {
        if pos > 0 && matches!(bytes[pos - 1], b'.' | b':') {
            continue;
        }
        let mut cursor = pos + "now".len();
        while cursor < bytes.len() && bytes[cursor].is_ascii_whitespace() {
            cursor += 1;
        }
        if bytes.get(cursor).copied() != Some(b'(') {
            continue;
        }
        cursor += 1;
        while cursor < bytes.len() && bytes[cursor].is_ascii_whitespace() {
            cursor += 1;
        }
        if bytes.get(cursor).copied() == Some(b')') {
            found.push((pos, "NOW()".to_owned()));
        }
    }

    let sql_like = [
        "select", "insert", "update", "delete", "where", "from", "join", "values", "order",
        "group", "having",
    ]
    .iter()
    .any(|word| !find_word_offsets(&lower, word).is_empty());
    let known_cast_types = [
        "double precision",
        "timestamptz",
        "timestamp",
        "numeric",
        "bigint",
        "integer",
        "int",
        "uuid",
        "text",
    ];
    let mut index = 0usize;
    while index + 1 < bytes.len() {
        if bytes[index] == b':' && bytes[index + 1] == b':' {
            let prev = lower[..index].trim_end().chars().next_back();
            let mut pos = index + 2;
            while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
                pos += 1;
            }
            let next = lower[pos..].chars().next();
            let prev_ok = matches!(
                prev,
                Some(value)
                    if value.is_alphanumeric()
                        || matches!(value, '_' | ')' | '\'' | '"' | '?' | '$')
            );
            let next_ok = matches!(
                next,
                Some(value) if value.is_ascii_alphabetic() || value == '"' || value == '_'
            );
            let known_cast = known_cast_types.iter().any(|ty| {
                lower[pos..].starts_with(ty)
                    && (pos + ty.len() >= bytes.len() || !is_ident_byte(bytes[pos + ty.len()]))
            });
            if (sql_like || known_cast) && prev_ok && next_ok {
                found.push((index, "::".to_owned()));
            }
            index += 2;
        } else {
            index += 1;
        }
    }

    for (pos, ch) in lower.char_indices() {
        if ch != '~' {
            continue;
        }
        let prev = lower[..pos].trim_end().chars().next_back();
        let next = lower[pos + 1..].trim_start().chars().next();
        let prev_ok = matches!(
            prev,
            Some(value)
                if value.is_alphanumeric()
                    || matches!(value, '_' | ')' | '\'' | '"' | '!' | '?')
        );
        let next_ok = !matches!(next, Some(']') | Some('[') | Some('-'));
        if prev_ok && next_ok {
            found.push((pos, "~".to_owned()));
        }
    }

    found
}

fn collect_rs_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let mut entries: Vec<PathBuf> = fs::read_dir(dir)
        .expect("read src tree")
        .map(|entry| entry.expect("read src entry").path())
        .collect();
    entries.sort();
    for path in entries {
        if path.is_dir() {
            collect_rs_files(&path, out);
        } else if path.extension().and_then(|ext| ext.to_str()) == Some("rs") {
            out.push(path);
        }
    }
}

fn relative_path(src: &Path, path: &Path) -> String {
    path.strip_prefix(src)
        .expect("path under src")
        .to_string_lossy()
        .replace('\\', "/")
}

fn compact_code(line: &str) -> String {
    line.chars().filter(|ch| !ch.is_whitespace()).collect()
}

fn sql_violations_in_source(relative: &str, text: &str) -> Vec<String> {
    let stripped = blank_non_sqlite_production_regions(text);
    let mut lines_tokens: BTreeSet<(usize, String)> = BTreeSet::new();
    for (start_line, content) in extract_string_literals(&stripped) {
        for (offset, token) in sql_tokens_in_literal(&content) {
            let line_in_content = content[..offset.min(content.len())].matches('\n').count();
            lines_tokens.insert((start_line + line_in_content, token));
        }
    }
    lines_tokens
        .into_iter()
        .map(|(line, token)| {
            format!("src/{relative}:{line}: PG-only SQL token `{token}` under engine-sqlite")
        })
        .collect()
}

fn datetime_violations_in_source(relative: &str, text: &str) -> Vec<String> {
    let stripped = blank_non_sqlite_production_regions(text);
    let lines: Vec<&str> = stripped.lines().collect();
    let mut violations = Vec::new();
    let timestamp_fields = [
        "created_at",
        "updated_at",
        "last_seen_at",
        "last_used_at",
        "expires_at",
        "revoked_at",
        "committed_at",
        "failed_at",
    ];
    let bind_contexts = [
        ".bind(",
        ".push_bind(",
        "Expr::val(",
        "Expr::value(",
        ".value(",
        "values_panic(",
        "Expr::cust(",
        "Func::cust(",
    ];
    let is_infra = relative.contains("/infra/");
    for (index, line) in lines.iter().enumerate() {
        let compact = compact_code(line);
        if compact.contains("ChronoDateTimeUtc") {
            violations.push(format!(
                "src/{relative}:{}: `ChronoDateTimeUtc` bypasses DbTimestamp \
                 (bind through DbTimestamp/Value::BigInt)",
                index + 1
            ));
        }
        if compact.contains("sqlx::types::chrono") || compact.contains("sqlx::chrono") {
            violations.push(format!(
                "src/{relative}:{}: raw sqlx chrono type in production code",
                index + 1
            ));
        }
        if is_infra
            && (compact.contains("DateTime<")
                || compact.contains("NaiveDateTime")
                || compact.contains("Utc::"))
        {
            violations.push(format!(
                "src/{relative}:{}: raw chrono datetime type/value in infra code \
                 (row structs use DbTimestamp; binds wrap DbTimestamp::from_datetime)",
                index + 1
            ));
        }
        let has_bind_context = bind_contexts.iter().any(|token| compact.contains(token));
        if has_bind_context && compact.contains("Utc::now(") {
            violations.push(format!(
                "src/{relative}:{}: Utc::now() bound into a query/sea-query value \
                 (wrap in DbTimestamp)",
                index + 1
            ));
        }
        if has_bind_context {
            let mut segment = compact;
            if !line.contains(')')
                && let Some(next) = lines.get(index + 1)
            {
                segment.push_str(&compact_code(next));
            }
            let timestamp_bind = timestamp_fields
                .iter()
                .any(|field| segment.contains(&format!(".{field}")));
            if timestamp_bind && !segment.contains("DbTimestamp") {
                violations.push(format!(
                    "src/{relative}:{}: timestamp field bound without DbTimestamp \
                     (raw DateTime<Utc> would encode as SQLite TEXT)",
                    index + 1
                ));
            }
        }
    }
    violations.sort();
    violations
}

#[test]
fn sqlite_production_code_has_no_postgres_only_sql() {
    let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    let src = manifest_dir.join("src");
    let mut files = Vec::new();
    collect_rs_files(&src, &mut files);
    let mut violations = Vec::new();
    for path in files {
        let relative = relative_path(&src, &path);
        if PG_ONLY_TEST_FILES.contains(&relative.as_str()) {
            continue;
        }
        let text = fs::read_to_string(&path).expect("read source file");
        violations.extend(sql_violations_in_source(&relative, &text));
    }
    violations.sort();
    assert!(
        violations.is_empty(),
        "PG-only SQL found in production code (use portable SQL or gate \
         with #[cfg(feature = \"engine-postgres\")]):\n{}",
        violations.join("\n")
    );
}

#[test]
fn sqlite_production_code_avoids_raw_datetime_bindings() {
    let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    let src = manifest_dir.join("src");
    let mut files = Vec::new();
    collect_rs_files(&src, &mut files);
    let mut violations = Vec::new();
    for path in files {
        let relative = relative_path(&src, &path);
        if PG_ONLY_TEST_FILES.contains(&relative.as_str()) {
            continue;
        }
        let text = fs::read_to_string(&path).expect("read source file");
        violations.extend(datetime_violations_in_source(&relative, &text));
    }
    violations.sort();
    assert!(
        violations.is_empty(),
        "raw datetime/PG sea-query timestamp usage under engine-sqlite:\n{}",
        violations.join("\n")
    );
}

#[test]
fn fixture_not_test_item_is_scanned() {
    let source = r##"
#[cfg(not(test))]
fn probe() {
    let _ = "SELECT NOW()";
}
"##;
    let violations = sql_violations_in_source("fixture.rs", source);
    assert_eq!(violations.len(), 1, "{violations:?}");
    assert!(violations[0].contains("NOW()"), "{violations:?}");
}

#[test]
fn fixture_match_arm_cfg_does_not_hide_following_ungated_arm() {
    let source = r##"
fn probe(value: i64) {
    let _ = match value {
#[cfg(feature = "engine-postgres")]
1 => ("pg", value),
_ => "SELECT NOW()",
    };
}
"##;
    let violations = sql_violations_in_source("fixture.rs", source);
    assert_eq!(violations.len(), 1, "{violations:?}");
    assert!(violations[0].contains("NOW()"), "{violations:?}");
}

#[test]
fn fixture_regex_operator_with_spaces_is_flagged() {
    let source = r##"fn probe() { let _ = "name ~ '^x'"; }"##;
    let violations = sql_violations_in_source("fixture.rs", source);
    assert!(
        violations.iter().any(|violation| violation.contains("`~`")),
        "{violations:?}"
    );
}

#[test]
fn fixture_expr_cust_argument_is_scanned() {
    let source = r##"fn probe() -> Expr { Expr::cust("date_trunc('day', created_at)") }"##;
    let violations = sql_violations_in_source("fixture.rs", source);
    assert!(
        violations
            .iter()
            .any(|violation| violation.contains("date_trunc")),
        "{violations:?}"
    );
}

#[test]
fn fixture_equivalent_pg_cfg_forms_are_skipped() {
    let source = r##"
#[cfg( all( feature = "engine-postgres" , unix ) )]
fn pg_only() {
    let _ = "SELECT NOW()";
}

#[cfg(feature="engine-postgres")]
impl PgThing {
    fn value() -> Value { Value::ChronoDateTimeUtc(None) }
}

#[cfg(not(feature = "engine-sqlite"))]
fn also_pg_only() {
    let _ = "SELECT date_trunc('day', created_at)";
}
"##;
    assert!(sql_violations_in_source("fixture.rs", source).is_empty());
    assert!(datetime_violations_in_source("fixture.rs", source).is_empty());
}

#[test]
fn fixture_chrono_datetime_utc_in_db_rs_is_flagged() {
    let source = r##"fn probe() -> Value { Value::ChronoDateTimeUtc(None) }"##;
    let violations = datetime_violations_in_source("db/mod.rs", source);
    assert!(
        violations
            .iter()
            .any(|violation| violation.contains("ChronoDateTimeUtc")),
        "{violations:?}"
    );
    let infra_source = r##"fn probe(_: DateTime < Utc>) {}"##;
    let violations = datetime_violations_in_source("auth/infra/db/probe.rs", infra_source);
    assert!(
        violations
            .iter()
            .any(|violation| violation.contains("DateTime < Utc>")
                || violation.contains("raw chrono")),
        "{violations:?}"
    );
    let utc_now_source = r##"fn probe() { let _ = Expr::val(Utc :: now()); }"##;
    let violations = datetime_violations_in_source("db/mod.rs", utc_now_source);
    assert!(
        violations
            .iter()
            .any(|violation| violation.contains("Utc::now()")),
        "{violations:?}"
    );
}
