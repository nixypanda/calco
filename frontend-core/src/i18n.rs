use facet::Facet;
use serde::{Deserialize, Serialize};
use std::{collections::HashMap, sync::LazyLock};

#[derive(Facet, Serialize, Deserialize, Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(C)]
pub enum Language {
    #[default]
    English,
    Hindi,
}

type Table = HashMap<String, String>;

static ENGLISH: LazyLock<Table> = LazyLock::new(|| {
    let mut table = read(include_str!("../../frontend-web/i18n/en_US.json"));
    table.extend(read(include_str!("../i18n/en_US.json")));
    table
});
static HINDI: LazyLock<Table> =
    LazyLock::new(|| read(include_str!("../../frontend-web/i18n/hi_IN.json")));

fn read(json: &str) -> Table {
    serde_json::from_str(json).expect("translation files are flat string maps")
}

pub fn has(key: &str) -> bool {
    ENGLISH.contains_key(key)
}

pub fn t(lang: Language, key: &str) -> String {
    let table = match lang {
        Language::English => &ENGLISH,
        Language::Hindi => &HINDI,
    };
    table
        .get(key)
        .or_else(|| ENGLISH.get(key))
        .cloned()
        .unwrap_or_else(|| key.to_owned())
}

pub fn tf(lang: Language, key: &str, args: &[&str]) -> String {
    let template = t(lang, key);
    let mut out = String::new();
    let mut rest = template.as_str();
    while let Some(open) = rest.find('{') {
        out.push_str(&rest[..open]);
        rest = &rest[open..];
        let Some(close) = rest.find('}') else { break };
        match rest[1..close]
            .parse::<usize>()
            .ok()
            .and_then(|i| args.get(i))
        {
            Some(arg) => out.push_str(arg),
            None => out.push_str(&rest[..=close]),
        }
        rest = &rest[close + 1..];
    }
    out + rest
}
