use std::sync::Arc;

use async_trait::async_trait;
use calco_backend::assistant::app::{
    AssistantError, Extraction, FactExtractor, FoodLookupService, LookupError, SearchBudget,
    SupportedNutrient, WebSearch,
};
use calco_backend::assistant::domain::food_lookup::{
    ExtractedFacts, ExtractedNutrient, FactBasis, LookupQuery, LookupWarning, WebPage,
};
use calco_backend::assistant::infra::CatalogVocabularyAdapter;
use calco_backend::build_app_state;
use calco_backend::catalog::domain::Barcode;
use calco_backend::db::DbPool;

use crate::common::*;

pub(super) struct FakeSearch(pub(super) Vec<(&'static str, &'static str)>);

#[async_trait]
impl WebSearch for FakeSearch {
    async fn search(&self, _query: &LookupQuery) -> Result<Vec<WebPage>, LookupError> {
        Ok(self
            .0
            .iter()
            .map(|(url, text)| WebPage {
                url: url.parse().unwrap(),
                title: "Shop".into(),
                text: (*text).into(),
            })
            .collect())
    }
}

/// Reports the same facts for every page, as a model obeying a hostile page
/// would.
pub(super) struct FakeExtractor;

#[async_trait]
impl FactExtractor for FakeExtractor {
    async fn extract(
        &self,
        _query: &LookupQuery,
        _page: &WebPage,
        _nutrients: &[SupportedNutrient],
    ) -> Result<Extraction, AssistantError> {
        let nutrient = |code: &str, amount: &str, unit: &str, quote: &str| ExtractedNutrient {
            code: code.into(),
            amount: amount.into(),
            unit: unit.into(),
            quote: quote.into(),
        };
        Ok(Extraction {
            product_name: "Acme Protein Bar".into(),
            facts: Some(ExtractedFacts {
                product_name: "Acme Protein Bar".into(),
                basis: FactBasis::Per100g,
                basis_quote: "per 100 g".into(),
                serving: None,
                nutrients: vec![
                    nutrient("ENERGY_KCAL", "400", "kcal", "Energy 400 kcal"),
                    nutrient("PROTEIN_G", "30", "g", "Protein 30 g"),
                    nutrient("CARBS_G", "40", "g", "Carbs 40 g"),
                    nutrient("FAT_G", "13", "g", "Fat 13 g"),
                ],
            }),
            usage: None,
        })
    }
}

pub(super) const LABEL: &str =
    "Acme Protein Bar, per 100 g\nEnergy 400 kcal\nProtein 30 g\nCarbs 40 g\nFat 13 g";

#[sqlx::test]
async fn a_barcode_search_ignores_pages_that_do_not_print_the_code(pool: DbPool) {
    let state = build_app_state(pool, test_config()).await.unwrap();
    let catalog = Arc::new(CatalogVocabularyAdapter::new(
        state.journal.catalog.services.clone(),
    ));
    let with_code = "Acme Protein Bar 0 36000-29145 2, per 100 g\nEnergy 400 kcal\nProtein 30 g\nCarbs 40 g\nFat 13 g";
    let service = |text| {
        FoodLookupService::new(
            Arc::new(FakeSearch(vec![("https://shop.example/bar", text)])),
            Arc::new(FakeExtractor),
            catalog.clone(),
            catalog.clone(),
            SearchBudget::new(10),
        )
    };
    let barcode = Barcode::new("0036000291452").unwrap();

    let mut searched = Vec::new();
    let found = service(with_code)
        .lookup_barcode(&barcode, None, &mut searched)
        .await
        .unwrap();
    assert_eq!(searched, ["0036000291452 barcode nutrition facts"]);
    let candidate = &found.candidates[0];
    assert_eq!(candidate.draft.name(), "Acme Protein Bar");
    assert_eq!(candidate.draft.barcode(), Some("0036000291452"));
    assert!(
        candidate
            .evidence
            .warnings
            .contains(&LookupWarning::FoundByBarcode)
    );

    let missed = service(LABEL)
        .lookup_barcode(&barcode, None, &mut searched)
        .await
        .unwrap();
    assert!(missed.candidates.is_empty());
}
