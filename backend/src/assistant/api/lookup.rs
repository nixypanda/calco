//! JSON types for web nutrition facts in chat requests and cards.

use serde::{Deserialize, Serialize};

use crate::assistant::domain::food_lookup::{FactBasis, LookupCountry, LookupMatch, LookupWarning};
use crate::shared::amount::Amount;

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
pub(super) struct WebSourceDto {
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

impl From<LookupMatch> for WebSourceDto {
    fn from(evidence: LookupMatch) -> Self {
        Self {
            matched_name: evidence.product_name,
            basis: match evidence.basis {
                FactBasis::Per100g => "per_100g",
                FactBasis::Per100ml => "per_100ml",
                FactBasis::PerServing => "per_serving",
                FactBasis::NotStated => "not_stated",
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
            warnings: evidence
                .warnings
                .into_iter()
                .map(LookupWarning::as_str)
                .collect(),
        }
    }
}
