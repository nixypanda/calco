//! Tavily web search. Results carry page text, so nothing here follows a URL.

use std::collections::HashMap;
use std::path::Path;
use std::time::Duration;

use async_trait::async_trait;
use reqwest::header::{AUTHORIZATION, HeaderValue};
use reqwest::{Client, Url};
use serde::{Deserialize, Serialize};

use super::llm::{ChatError, bearer_header_from_file};
use crate::assistant::app::{LookupError, WebSearch};
use crate::assistant::domain::food_lookup::{LookupCountry, LookupQuery, WebPage};
use crate::catalog::domain::SourceUrl;

const ENDPOINT: &str = "https://api.tavily.com/search";
const MAX_RESULTS: u8 = 10;
const MAX_PAGES_PER_SITE: usize = 2;
const MAX_RESPONSE_BYTES: usize = 8 * 1024 * 1024;

pub(crate) struct TavilySearch {
    client: Client,
    endpoint: Url,
    authorization: HeaderValue,
}

impl TavilySearch {
    pub(crate) fn new(api_key_file: &Path) -> Result<Self, ChatError> {
        Self::with_endpoint(
            api_key_file,
            Url::parse(ENDPOINT).expect("static Tavily URL is valid"),
        )
    }

    fn with_endpoint(api_key_file: &Path, endpoint: Url) -> Result<Self, ChatError> {
        Ok(Self {
            client: Client::builder()
                .redirect(reqwest::redirect::Policy::none())
                .connect_timeout(Duration::from_secs(5))
                .timeout(Duration::from_secs(20))
                .build()
                .map_err(|_| ChatError::Internal)?,
            endpoint,
            authorization: bearer_header_from_file(api_key_file)?,
        })
    }
}

#[derive(Serialize)]
struct SearchRequest {
    query: String,
    /// `basic` costs one credit; `advanced` costs two.
    search_depth: &'static str,
    max_results: u8,
    include_raw_content: &'static str,
    include_answer: bool,
    safe_search: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    country: Option<&'static str>,
}

#[derive(Deserialize)]
struct SearchResponse {
    results: Vec<SearchResult>,
}

#[derive(Deserialize)]
struct SearchResult {
    url: String,
    #[serde(default)]
    title: String,
    raw_content: Option<String>,
}

#[async_trait]
impl WebSearch for TavilySearch {
    async fn search(&self, query: &LookupQuery) -> Result<Vec<WebPage>, LookupError> {
        let mut response = self
            .client
            .post(self.endpoint.clone())
            .header(AUTHORIZATION, self.authorization.clone())
            .json(&SearchRequest {
                query: query.search_text(),
                search_depth: "basic",
                max_results: MAX_RESULTS,
                include_raw_content: "markdown",
                include_answer: false,
                safe_search: true,
                country: query.country().map(country_name),
            })
            .send()
            .await
            .map_err(|error| {
                tracing::error!(timeout = error.is_timeout(), "web search request failed");
                LookupError::SearchUnavailable
            })?;
        if !response.status().is_success() {
            tracing::error!(status = %response.status(), "web search request failed");
            return Err(LookupError::SearchUnavailable);
        }
        let mut body = Vec::new();
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|_| LookupError::SearchUnavailable)?
        {
            if chunk.len() > MAX_RESPONSE_BYTES.saturating_sub(body.len()) {
                tracing::error!("web search response is too large");
                return Err(LookupError::SearchUnavailable);
            }
            body.extend_from_slice(&chunk);
        }
        let response: SearchResponse = serde_json::from_slice(&body).map_err(|_| {
            tracing::error!(
                body_bytes = body.len(),
                "web search response could not be parsed"
            );
            LookupError::SearchUnavailable
        })?;
        Ok(usable_pages(response.results))
    }
}

/// Limits each site, so a single site can't supply every match.
fn usable_pages(results: Vec<SearchResult>) -> Vec<WebPage> {
    let mut hosts: HashMap<String, usize> = HashMap::new();
    results
        .into_iter()
        .filter_map(|result| {
            let text = result
                .raw_content
                .filter(|text| text.bytes().any(|byte| byte.is_ascii_digit()))?;
            let url = Url::parse(SourceUrl::new(&result.url).ok()?.as_str()).ok()?;
            let host = url.host_str()?.trim_start_matches("www.").to_owned();
            let pages = hosts.entry(host).or_default();
            *pages += 1;
            (*pages <= MAX_PAGES_PER_SITE).then_some(WebPage {
                url,
                title: result.title,
                text,
            })
        })
        .collect()
}

fn country_name(country: LookupCountry) -> &'static str {
    match country {
        LookupCountry::Australia => "australia",
        LookupCountry::Canada => "canada",
        LookupCountry::France => "france",
        LookupCountry::Germany => "germany",
        LookupCountry::India => "india",
        LookupCountry::Ireland => "ireland",
        LookupCountry::Japan => "japan",
        LookupCountry::Nepal => "nepal",
        LookupCountry::NewZealand => "new zealand",
        LookupCountry::Pakistan => "pakistan",
        LookupCountry::Singapore => "singapore",
        LookupCountry::SriLanka => "sri lanka",
        LookupCountry::UnitedArabEmirates => "united arab emirates",
        LookupCountry::UnitedKingdom => "united kingdom",
        LookupCountry::UnitedStates => "united states",
    }
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex};

    use axum::http::{HeaderMap, StatusCode};
    use axum::routing::post;
    use axum::{Json, Router};
    use serde_json::{Value, json};

    use super::*;

    type Seen = Arc<Mutex<Option<(Value, String)>>>;

    async fn search_against(status: StatusCode, body: Value) -> (TavilySearch, Seen) {
        let seen = Seen::default();
        let recorded = seen.clone();
        let app = Router::new().route(
            "/search",
            post(
                move |headers: HeaderMap, Json(request): Json<Value>| async move {
                    *recorded.lock().unwrap() =
                        Some((request, headers[AUTHORIZATION].to_str().unwrap().to_owned()));
                    (status, Json(body))
                },
            ),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let key = std::env::temp_dir().join(format!("calco-tavily-{}", uuid::Uuid::new_v4()));
        std::fs::write(&key, "test-key\n").unwrap();
        let search = TavilySearch::with_endpoint(
            &key,
            Url::parse(&format!("http://{address}/search")).unwrap(),
        )
        .unwrap();
        std::fs::remove_file(key).unwrap();
        (search, seen)
    }

    #[tokio::test]
    async fn sends_only_the_query_and_keeps_two_usable_pages_per_site() {
        let page = |url: &str, text: Value| json!({"url": url, "title": "t", "raw_content": text});
        let (search, seen) = search_against(
            StatusCode::OK,
            json!({"results": [
                page("https://www.shop.example/a", json!("Protein 9 g")),
                page("https://shop.example/b", json!("Protein 8 g")),
                page("https://shop.example/c", json!("Protein 8 g")),
                page("https://empty.example/", Value::Null),
                page("https://prose.example/", json!("no figures")),
                page("ftp://files.example/", json!("Protein 7 g")),
                page("https://brand.example/", json!("Protein 6 g")),
            ]}),
        )
        .await;
        let query =
            LookupQuery::new("protein bar", Some("Acme"), Some(LookupCountry::India)).unwrap();

        let pages = search.search(&query).await.unwrap();

        let urls: Vec<&str> = pages.iter().map(|page| page.url.as_str()).collect();
        assert_eq!(
            urls,
            [
                "https://www.shop.example/a",
                "https://shop.example/b",
                "https://brand.example/"
            ]
        );
        let (request, authorization) = seen.lock().unwrap().take().unwrap();
        assert_eq!(authorization, "Bearer test-key");
        assert_eq!(
            request,
            json!({
                "query": "Acme protein bar nutrition facts per 100g",
                "search_depth": "basic",
                "max_results": 10,
                "include_raw_content": "markdown",
                "include_answer": false,
                "safe_search": true,
                "country": "india"
            })
        );
    }

    #[tokio::test]
    async fn an_exhausted_plan_is_unavailable() {
        let (search, _) = search_against(
            StatusCode::from_u16(432).unwrap(),
            json!({"detail": {"error": "limit"}}),
        )
        .await;
        let query = LookupQuery::new("dal", None, None).unwrap();

        assert_eq!(
            search.search(&query).await,
            Err(LookupError::SearchUnavailable)
        );
    }
}
