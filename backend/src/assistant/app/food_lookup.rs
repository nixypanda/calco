use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use chrono::{NaiveDate, Utc};
use tokio::task::JoinSet;

use super::{
    AssistantError, FoodDraftAcceptancePort, FoodVocabulary, FoodVocabularyPort, ModelUsage,
    SupportedNutrient,
};
use crate::assistant::domain::food_lookup::{
    ExtractedFacts, LookupMatch, LookupQuery, WebPage, flag_disagreement, verify_facts,
};
use crate::assistant::domain::{DraftNutrient, DraftServing, FoodDraft, FoodDraftBuilder};
use crate::shared::amount::Amount;

const MAX_PAGES: usize = 4;
const MAX_MATCHES: usize = 3;
const EXTRACTION_TIMEOUT: Duration = Duration::from_secs(45);
const SERVING_UNIT: &str = "serving";

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum LookupError {
    #[error("the daily web search limit is used up")]
    DailyLimitReached,
    #[error("web search is unavailable")]
    SearchUnavailable,
    #[error(transparent)]
    Assistant(#[from] AssistantError),
}

/// Outbound boundary for web search. It returns page text, so CalCo never
/// fetches a URL that a search result chose.
#[async_trait]
pub trait WebSearch: Send + Sync {
    async fn search(&self, query: &LookupQuery) -> Result<Vec<WebPage>, LookupError>;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Extraction {
    pub facts: Option<ExtractedFacts>,
    pub usage: Option<ModelUsage>,
}

/// Reads one untrusted page. Implementations must give the model no tools and
/// nothing about the user beyond the query.
#[async_trait]
pub trait FactExtractor: Send + Sync {
    async fn extract(
        &self,
        query: &LookupQuery,
        page: &WebPage,
        nutrients: &[SupportedNutrient],
    ) -> Result<Extraction, AssistantError>;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FoodCandidate {
    /// Named after what the user asked for, never after the page.
    pub draft: FoodDraft,
    pub evidence: LookupMatch,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FoodLookupResult {
    pub candidates: Vec<FoodCandidate>,
    pub usage: ModelUsage,
}

/// Caps paid searches for the whole instance. It lives in memory, so a restart
/// resets it; the search plan's own limit is the hard stop.
pub struct SearchBudget {
    daily_limit: u32,
    used: Mutex<(NaiveDate, u32)>,
}

impl SearchBudget {
    pub fn new(daily_limit: u32) -> Self {
        Self {
            daily_limit,
            used: Mutex::new((NaiveDate::MIN, 0)),
        }
    }

    fn take(&self, today: NaiveDate) -> Result<(), LookupError> {
        let mut used = self
            .used
            .lock()
            .map_err(|_| LookupError::Assistant(AssistantError::Internal))?;
        if used.0 != today {
            *used = (today, 0);
        }
        if used.1 >= self.daily_limit {
            return Err(LookupError::DailyLimitReached);
        }
        used.1 += 1;
        Ok(())
    }
}

pub struct FoodLookupService {
    search: Arc<dyn WebSearch>,
    extractor: Arc<dyn FactExtractor>,
    vocabulary: Arc<dyn FoodVocabularyPort>,
    acceptance: Arc<dyn FoodDraftAcceptancePort>,
    budget: SearchBudget,
}

impl FoodLookupService {
    pub fn new(
        search: Arc<dyn WebSearch>,
        extractor: Arc<dyn FactExtractor>,
        vocabulary: Arc<dyn FoodVocabularyPort>,
        acceptance: Arc<dyn FoodDraftAcceptancePort>,
        budget: SearchBudget,
    ) -> Self {
        Self {
            search,
            extractor,
            vocabulary,
            acceptance,
            budget,
        }
    }

    pub async fn lookup(&self, query: &LookupQuery) -> Result<FoodLookupResult, LookupError> {
        let vocabulary = self.vocabulary.supported_vocabulary().await?;
        self.budget.take(Utc::now().date_naive())?;
        let pages: Vec<WebPage> = self
            .search
            .search(query)
            .await?
            .into_iter()
            .take(MAX_PAGES)
            .collect();
        let page_count = pages.len();

        let mut reads = JoinSet::new();
        for (index, page) in pages.into_iter().enumerate() {
            let extractor = self.extractor.clone();
            let query = query.clone();
            let nutrients = vocabulary.nutrients.clone();
            reads.spawn(async move {
                let read = tokio::time::timeout(
                    EXTRACTION_TIMEOUT,
                    extractor.extract(&query, &page, &nutrients),
                )
                .await
                .unwrap_or(Err(AssistantError::ModelUnavailable));
                (index, page, read)
            });
        }
        let mut reads = reads.join_all().await;
        reads.sort_by_key(|(index, _, _)| *index);

        let units = nutrient_units(&vocabulary);
        let mut usage = ModelUsage {
            input_tokens: None,
            output_tokens: None,
        };
        let mut failures = Vec::new();
        let mut matches = Vec::new();
        for (_, page, read) in reads {
            let extraction = match read {
                Ok(extraction) => extraction,
                Err(error) => {
                    failures.push(error);
                    continue;
                }
            };
            usage = usage.plus(extraction.usage);
            let Some(facts) = extraction.facts else {
                continue;
            };
            match verify_facts(query, &page, facts, &units) {
                Ok(found) => matches.push(found),
                Err(reason) => tracing::info!(%reason, "web nutrition facts rejected"),
            }
        }
        if page_count > 0 && failures.len() == page_count {
            return Err(failures[0].clone().into());
        }

        matches.truncate(MAX_MATCHES);
        flag_disagreement(&mut matches);
        let mut candidates = Vec::with_capacity(matches.len());
        for evidence in matches {
            let Ok(draft) = match_to_draft(query, &evidence, &vocabulary) else {
                continue;
            };
            match self.acceptance.validate_draft(&draft).await {
                Ok(()) => candidates.push(FoodCandidate { draft, evidence }),
                Err(AssistantError::InvalidModelResponse) => {}
                Err(error) => return Err(error.into()),
            }
        }
        Ok(FoodLookupResult { candidates, usage })
    }
}

fn nutrient_units(vocabulary: &FoodVocabulary) -> HashMap<String, String> {
    vocabulary
        .nutrients
        .iter()
        .map(|nutrient| (nutrient.code.clone(), nutrient.unit.clone()))
        .collect()
}

fn match_to_draft(
    query: &LookupQuery,
    found: &LookupMatch,
    vocabulary: &FoodVocabulary,
) -> Result<FoodDraft, crate::assistant::domain::DraftValidationError> {
    let nutrients = found
        .nutrients
        .iter()
        .map(|value| DraftNutrient::new(value.code.clone(), value.amount_per_100g))
        .collect::<Result<Vec<_>, _>>()?;
    let mut draft = FoodDraftBuilder::new(query.name())
        .optional_brand(query.brand().map(str::to_owned))
        .nutrients(nutrients);
    let has_serving_unit = vocabulary
        .serving_units
        .iter()
        .any(|unit| unit.code == SERVING_UNIT);
    if let Some(grams) = found.serving_grams.filter(|_| has_serving_unit) {
        draft = draft
            .servings([DraftServing::new(SERVING_UNIT.into(), grams)?])
            .default_quantity(Amount::ONE, SERVING_UNIT);
    }
    draft.build()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn search_budget_blocks_at_the_limit_and_resets_the_next_day() {
        let budget = SearchBudget::new(2);
        let today = NaiveDate::from_ymd_opt(2026, 12, 27).unwrap();

        assert!(budget.take(today).is_ok());
        assert!(budget.take(today).is_ok());
        assert_eq!(budget.take(today), Err(LookupError::DailyLimitReached));
        assert!(budget.take(today.succ_opt().unwrap()).is_ok());
    }
}
