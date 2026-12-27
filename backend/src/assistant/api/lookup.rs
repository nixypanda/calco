//! `POST /ai/food-lookup`: web nutrition facts for a food the user names.

use std::time::Instant;

use axum::Json;
use axum::extract::State;
use axum::extract::rejection::JsonRejection;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use serde::{Deserialize, Serialize};

use super::http::{
    DraftHttpResult, FoodDraftResponse, admit, assistant_failure, failure, rejected, trace_outcome,
};
use crate::assistant::app::{FoodCandidate, LookupError};
use crate::assistant::composition::AssistantComponents;
use crate::assistant::domain::food_lookup::{FactBasis, LookupCountry, LookupQuery, LookupWarning};
use crate::auth::api::http::SessionUser;
use crate::shared::amount::Amount;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct FoodLookupRequest {
    name: String,
    brand: Option<String>,
    country: Option<CountryDto>,
}

/// ISO 3166-1 alpha-2 codes for the countries lookup can favour.
#[derive(Debug, Clone, Copy, Deserialize)]
pub(crate) enum CountryDto {
    #[serde(rename = "AE")]
    UnitedArabEmirates,
    #[serde(rename = "AU")]
    Australia,
    #[serde(rename = "CA")]
    Canada,
    #[serde(rename = "DE")]
    Germany,
    #[serde(rename = "FR")]
    France,
    #[serde(rename = "GB")]
    UnitedKingdom,
    #[serde(rename = "IE")]
    Ireland,
    #[serde(rename = "IN")]
    India,
    #[serde(rename = "JP")]
    Japan,
    #[serde(rename = "LK")]
    SriLanka,
    #[serde(rename = "NP")]
    Nepal,
    #[serde(rename = "NZ")]
    NewZealand,
    #[serde(rename = "PK")]
    Pakistan,
    #[serde(rename = "SG")]
    Singapore,
    #[serde(rename = "US")]
    UnitedStates,
}

impl From<CountryDto> for LookupCountry {
    fn from(value: CountryDto) -> Self {
        match value {
            CountryDto::UnitedArabEmirates => Self::UnitedArabEmirates,
            CountryDto::Australia => Self::Australia,
            CountryDto::Canada => Self::Canada,
            CountryDto::Germany => Self::Germany,
            CountryDto::France => Self::France,
            CountryDto::UnitedKingdom => Self::UnitedKingdom,
            CountryDto::Ireland => Self::Ireland,
            CountryDto::India => Self::India,
            CountryDto::Japan => Self::Japan,
            CountryDto::SriLanka => Self::SriLanka,
            CountryDto::Nepal => Self::Nepal,
            CountryDto::NewZealand => Self::NewZealand,
            CountryDto::Pakistan => Self::Pakistan,
            CountryDto::Singapore => Self::Singapore,
            CountryDto::UnitedStates => Self::UnitedStates,
        }
    }
}

#[derive(Serialize)]
struct FoodLookupResponse {
    /// The exact text sent to the search provider.
    search_text: String,
    matches: Vec<FoodMatchDto>,
}

#[derive(Serialize)]
pub(super) struct FoodMatchDto {
    draft: FoodDraftResponse,
    /// The name printed on the page. Untrusted: show it as plain text.
    matched_name: String,
    basis: &'static str,
    basis_quote: String,
    serving_grams: Option<Amount>,
    evidence: Vec<EvidenceDto>,
    source_url: String,
    warnings: Vec<&'static str>,
}

#[derive(Serialize)]
struct EvidenceDto {
    code: String,
    quote: String,
}

impl From<FoodCandidate> for FoodMatchDto {
    fn from(FoodCandidate { draft, evidence }: FoodCandidate) -> Self {
        Self {
            draft: draft.into(),
            matched_name: evidence.product_name,
            basis: match evidence.basis {
                FactBasis::Per100g => "per_100g",
                FactBasis::Per100ml => "per_100ml",
                FactBasis::PerServing => "per_serving",
            },
            basis_quote: evidence.basis_quote,
            serving_grams: evidence.serving_grams,
            evidence: evidence
                .nutrients
                .into_iter()
                .map(|value| EvidenceDto {
                    code: value.code,
                    quote: value.quote,
                })
                .collect(),
            source_url: evidence.source_url.into(),
            warnings: evidence.warnings.into_iter().map(warning_code).collect(),
        }
    }
}

pub(crate) fn warning_code(warning: LookupWarning) -> &'static str {
    match warning {
        LookupWarning::NameDiffers => "name_differs",
        LookupWarning::AmbiguousColumn => "ambiguous_column",
        LookupWarning::EnergyMismatch => "energy_mismatch",
        LookupWarning::ConvertedFromServing => "converted_from_serving",
        LookupWarning::SourcesDisagree => "sources_disagree",
    }
}

pub(super) async fn food_lookup_handler(
    user: SessionUser,
    State(components): State<AssistantComponents>,
    request: Result<Json<FoodLookupRequest>, JsonRejection>,
) -> Response {
    let started = Instant::now();
    let result = lookup(components, user.profile.id, request).await;
    trace_outcome("food lookup", user.profile.id, started, &result);
    result.response
}

async fn lookup(
    components: AssistantComponents,
    user_id: uuid::Uuid,
    request: Result<Json<FoodLookupRequest>, JsonRejection>,
) -> DraftHttpResult {
    let Some(service) = components.food_lookup_service() else {
        return failure(
            StatusCode::SERVICE_UNAVAILABLE,
            "lookup_disabled",
            "web lookup is unavailable",
        );
    };
    let _permit = match admit(&components, user_id) {
        Ok(permit) => permit,
        Err(result) => return *result,
    };
    let query = request.ok().and_then(|Json(request)| {
        LookupQuery::new(
            &request.name,
            request.brand.as_deref(),
            request.country.map(Into::into),
        )
        .ok()
    });
    let Some(query) = query else {
        return rejected(
            StatusCode::BAD_REQUEST,
            "invalid_lookup",
            "enter a food name; name and brand can be up to 100 characters",
            "lookup request failed validation",
        );
    };
    match service.lookup(&query).await {
        Ok(result) => DraftHttpResult {
            response: Json(FoodLookupResponse {
                search_text: query.search_text(),
                matches: result.candidates.into_iter().map(Into::into).collect(),
            })
            .into_response(),
            outcome: "success",
            usage: Some(result.usage),
            rejection_reason: None,
        },
        Err(LookupError::DailyLimitReached) => failure(
            StatusCode::TOO_MANY_REQUESTS,
            "lookup_limit_reached",
            "today's web searches are used up",
        ),
        Err(LookupError::SearchUnavailable) => failure(
            StatusCode::BAD_GATEWAY,
            "search_unavailable",
            "web search is unavailable",
        ),
        Err(LookupError::Assistant(error)) => assistant_failure(error),
    }
}
