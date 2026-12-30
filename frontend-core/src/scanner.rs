//! The barcode scanner state and the barcode text helpers shared by search and chat.
use facet::Facet;
use serde::{Deserialize, Serialize};

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
#[repr(C)]
pub enum BarcodeScanner {
    Idle,
    Starting,
    Scanning,
    Failed(String),
}

/// Swift's Foundation already has a `Scanner`.
pub type Scanner = BarcodeScanner;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
#[repr(C)]
pub enum ScannerEvent {
    Started,
    Stopped,
    Detected(String),
    Failed(Option<String>),
}

pub fn digits(raw: &str) -> String {
    raw.chars().filter(|c| !matches!(c, ' ' | '-')).collect()
}

pub fn is_barcode(code: &str) -> bool {
    (4..=24).contains(&code.len()) && code.chars().all(|c| c.is_ascii_digit())
}
