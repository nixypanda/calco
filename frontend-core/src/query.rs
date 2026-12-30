//! The search box's `category:` operators.
use crate::{
    api::{Cmd, Reply},
    ctx::{Ctx, after},
    model::{CategorySuggestion, Items},
};
use facet::Facet;
use serde::{Deserialize, Serialize};

pub const DEBOUNCE_MS: u64 = 300;
const PREFIXES: [&str; 2] = ["category:", "-category:"];

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Completion {
    pub text: String,
    pub count: Option<u32>,
}

/// Splits before the last token. A quoted value keeps its spaces.
fn split_last(query: &str) -> (&str, &str) {
    let mut quoted = false;
    let mut start = 0;
    for (i, c) in query.char_indices() {
        if c == '"' {
            quoted = !quoted;
        } else if c.is_whitespace() && !quoted {
            start = i + c.len_utf8();
        }
    }
    query.split_at(start)
}

fn category_value(query: &str) -> Option<(&'static str, String)> {
    let token = split_last(query).1;
    let prefix = PREFIXES.into_iter().find(|p| token.starts_with(p))?;
    let value = token[prefix.len()..].trim();
    let value = value.strip_prefix('"').unwrap_or(value);
    Some((prefix, value.strip_suffix('"').unwrap_or(value).to_owned()))
}

/// The text of a search box with its category completions.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct SearchBox {
    pub text: String,
    ticket: u32,
    suggestions: Vec<CategorySuggestion>,
}

impl SearchBox {
    pub fn ticket(&self) -> u32 {
        self.ticket
    }

    pub fn bump_ticket(&mut self) -> u32 {
        self.ticket += 1;
        self.ticket
    }

    pub fn set(&mut self, text: String) {
        self.text = text;
        self.bump_ticket();
        if category_value(&self.text).is_none() {
            self.suggestions.clear();
        }
    }

    pub fn debounce<E: Send + 'static>(
        &self,
        elapsed: impl FnOnce(u32) -> E + Send + 'static,
    ) -> Cmd<E> {
        let ticket = self.ticket;
        after(DEBOUNCE_MS, move || elapsed(ticket))
    }

    pub fn suggest<E, F>(&self, ctx: &Ctx, done: F) -> Cmd<E>
    where
        E: Send + 'static,
        F: FnOnce(u32, Reply<Items<CategorySuggestion>>) -> E + Send + 'static,
    {
        let ticket = self.ticket;
        match category_value(&self.text) {
            Some((_, value)) => ctx.api.categories(&value, move |r| done(ticket, r)),
            None => Cmd::done(),
        }
    }

    pub fn suggested(
        &mut self,
        ctx: &mut Ctx,
        ticket: u32,
        reply: Reply<Items<CategorySuggestion>>,
    ) {
        let items = reply.map(|r| r.items).unwrap_or_else(|e| {
            ctx.failed(e);
            Vec::new()
        });
        if ticket == self.ticket {
            self.suggestions = items;
        }
    }

    pub fn completions(&self) -> Vec<Completion> {
        let token = split_last(&self.text).1.to_lowercase();
        if token.is_empty() {
            return Vec::new();
        }
        match category_value(&self.text) {
            Some((prefix, _)) => self
                .suggestions
                .iter()
                .map(|s| {
                    let quote = if s.value.contains(char::is_whitespace) {
                        "\""
                    } else {
                        ""
                    };
                    Completion {
                        text: format!("{prefix}{quote}{}{quote}", s.value),
                        count: Some(s.count),
                    }
                })
                .collect(),
            None => PREFIXES
                .into_iter()
                .filter(|p| p.starts_with(&token))
                .map(|p| Completion {
                    text: p.into(),
                    count: None,
                })
                .collect(),
        }
    }

    pub fn completed(&self, completion: &str) -> String {
        format!("{}{completion}", split_last(&self.text).0)
    }
}
