use std::time::Duration;

use async_trait::async_trait;

use crate::auth::domain::{ClientMetadataFetchError, ClientMetadataFetcher};

const MAX_BODY_BYTES: usize = 16 * 1024;
const DEFAULT_TIMEOUT: Duration = Duration::from_secs(3);

pub struct HttpClientMetadataFetcher {
    client: reqwest::Client,
    allow_http: bool,
}

impl HttpClientMetadataFetcher {
    pub fn new() -> Self {
        Self::build(DEFAULT_TIMEOUT, false)
            .expect("failed to build http client for oauth client metadata")
    }

    fn build(timeout: Duration, allow_http: bool) -> Result<Self, reqwest::Error> {
        let client = reqwest::Client::builder()
            .timeout(timeout)
            .redirect(reqwest::redirect::Policy::none())
            .user_agent(format!("calco-oauth/{}", env!("CARGO_PKG_VERSION")))
            .build()?;
        Ok(Self { client, allow_http })
    }

    #[cfg(test)]
    fn new_for_test(timeout: Duration, allow_http: bool) -> Self {
        Self::build(timeout, allow_http)
            .expect("failed to build http client for oauth client metadata test")
    }
}

impl Default for HttpClientMetadataFetcher {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl ClientMetadataFetcher for HttpClientMetadataFetcher {
    async fn fetch(&self, url: &url::Url) -> Result<Vec<u8>, ClientMetadataFetchError> {
        let allowed = url.scheme() == "https" || (self.allow_http && url.scheme() == "http");
        if !allowed {
            return Err(ClientMetadataFetchError::Transport(
                "non-https client metadata url refused".to_string(),
            ));
        }

        let mut response = self
            .client
            .get(url.clone())
            .header(reqwest::header::ACCEPT, "application/json")
            .send()
            .await
            .map_err(|error| ClientMetadataFetchError::Transport(error.to_string()))?;

        if response.status() != reqwest::StatusCode::OK {
            return Err(ClientMetadataFetchError::UnexpectedStatus(
                response.status().as_u16(),
            ));
        }

        let content_type_is_json = response
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            .is_some_and(|value| {
                let media_type = value.split(';').next().unwrap_or("").trim();
                media_type.eq_ignore_ascii_case("application/json")
            });
        if !content_type_is_json {
            return Err(ClientMetadataFetchError::InvalidContentType);
        }

        if let Some(content_length) = response.content_length()
            && content_length > MAX_BODY_BYTES as u64
        {
            return Err(ClientMetadataFetchError::BodyTooLarge);
        }

        let mut body = Vec::new();
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|error| ClientMetadataFetchError::Transport(error.to_string()))?
        {
            if body.len() + chunk.len() > MAX_BODY_BYTES {
                return Err(ClientMetadataFetchError::BodyTooLarge);
            }
            body.extend_from_slice(&chunk);
        }

        Ok(body)
    }
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex};

    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    use super::*;

    const CAP: usize = 16 * 1024;

    async fn spawn_server(
        raw_response: Vec<u8>,
        delay: Duration,
    ) -> (url::Url, Arc<Mutex<String>>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let captured = Arc::new(Mutex::new(String::new()));
        let captured_clone = captured.clone();
        tokio::spawn(async move {
            if let Ok((mut stream, _)) = listener.accept().await {
                let mut buffer = [0u8; 4096];
                let mut request = Vec::new();
                loop {
                    match tokio::time::timeout(Duration::from_millis(500), stream.read(&mut buffer))
                        .await
                    {
                        Ok(Ok(0)) | Ok(Err(_)) | Err(_) => break,
                        Ok(Ok(read)) => {
                            request.extend_from_slice(&buffer[..read]);
                            if request.windows(4).any(|window| window == b"\r\n\r\n")
                                || request.len() > 16 * 1024
                            {
                                break;
                            }
                        }
                    }
                }
                *captured_clone.lock().unwrap() = String::from_utf8_lossy(&request).into_owned();
                if delay > Duration::ZERO {
                    tokio::time::sleep(delay).await;
                }
                let _ = stream.write_all(&raw_response).await;
                let _ = stream.shutdown().await;
            }
        });
        let url = url::Url::parse(&format!("http://{address}/client.json")).unwrap();
        (url, captured)
    }

    fn http_response(status: &str, headers: &[(&str, &str)], body: &[u8]) -> Vec<u8> {
        let mut response = format!("HTTP/1.1 {status}\r\n").into_bytes();
        for (name, value) in headers {
            response.extend_from_slice(format!("{name}: {value}\r\n").as_bytes());
        }
        response.extend_from_slice(b"\r\n");
        response.extend_from_slice(body);
        response
    }

    fn json_response(body: &[u8]) -> Vec<u8> {
        let length = body.len().to_string();
        http_response(
            "200 OK",
            &[
                ("Content-Type", "application/json; charset=utf-8"),
                ("Content-Length", &length),
                ("Connection", "close"),
            ],
            body,
        )
    }

    fn test_fetcher(timeout: Duration) -> HttpClientMetadataFetcher {
        HttpClientMetadataFetcher::new_for_test(timeout, true)
    }

    #[tokio::test]
    async fn oauth_fetch_success_returns_body_and_sends_expected_headers() {
        let body = br#"{"client_id":"https://opencode.ai/client.json"}"#;
        let (url, captured) = spawn_server(json_response(body), Duration::ZERO).await;

        let fetched = test_fetcher(Duration::from_secs(3))
            .fetch(&url)
            .await
            .unwrap();

        assert_eq!(fetched, body);
        let request = captured.lock().unwrap().to_ascii_lowercase();
        assert!(
            request.contains("accept: application/json"),
            "request was {request:?}"
        );
        assert!(
            request.contains(&format!(
                "user-agent: calco-oauth/{}",
                env!("CARGO_PKG_VERSION")
            )),
            "request was {request:?}"
        );
    }

    #[tokio::test]
    async fn oauth_fetch_404_is_unexpected_status() {
        let (url, _) = spawn_server(
            http_response(
                "404 Not Found",
                &[
                    ("Content-Type", "application/json"),
                    ("Content-Length", "0"),
                ],
                b"",
            ),
            Duration::ZERO,
        )
        .await;

        match test_fetcher(Duration::from_secs(3)).fetch(&url).await {
            Err(ClientMetadataFetchError::UnexpectedStatus(404)) => {}
            other => panic!("expected UnexpectedStatus(404), got {other:?}"),
        }
    }

    #[tokio::test]
    async fn oauth_fetch_redirect_is_not_followed() {
        let (url, _) = spawn_server(
            http_response(
                "302 Found",
                &[
                    ("Location", "http://127.0.0.1/other"),
                    ("Content-Type", "application/json"),
                    ("Content-Length", "0"),
                ],
                b"",
            ),
            Duration::ZERO,
        )
        .await;

        match test_fetcher(Duration::from_secs(3)).fetch(&url).await {
            Err(ClientMetadataFetchError::UnexpectedStatus(302)) => {}
            other => panic!("expected UnexpectedStatus(302), got {other:?}"),
        }
    }

    #[tokio::test]
    async fn oauth_fetch_wrong_content_type_is_invalid_content_type() {
        let (url, _) = spawn_server(
            http_response(
                "200 OK",
                &[("Content-Type", "text/plain"), ("Content-Length", "2")],
                b"{}",
            ),
            Duration::ZERO,
        )
        .await;

        match test_fetcher(Duration::from_secs(3)).fetch(&url).await {
            Err(ClientMetadataFetchError::InvalidContentType) => {}
            other => panic!("expected InvalidContentType, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn oauth_fetch_structured_json_suffix_content_type_is_invalid_content_type() {
        let (url, _) = spawn_server(
            http_response(
                "200 OK",
                &[
                    ("Content-Type", "application/vnd.api+json"),
                    ("Content-Length", "2"),
                ],
                b"{}",
            ),
            Duration::ZERO,
        )
        .await;

        match test_fetcher(Duration::from_secs(3)).fetch(&url).await {
            Err(ClientMetadataFetchError::InvalidContentType) => {}
            other => panic!("expected InvalidContentType, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn oauth_fetch_body_just_under_cap_succeeds() {
        let body = vec![b'a'; CAP - 1];
        let (url, _) = spawn_server(json_response(&body), Duration::ZERO).await;

        let fetched = test_fetcher(Duration::from_secs(3))
            .fetch(&url)
            .await
            .unwrap();

        assert_eq!(fetched.len(), CAP - 1);
        assert_eq!(fetched, body);
    }

    #[tokio::test]
    async fn oauth_fetch_body_over_cap_with_content_length_is_too_large_up_front() {
        let body = vec![b'a'; CAP + 1];
        let (url, _) = spawn_server(json_response(&body), Duration::ZERO).await;

        match test_fetcher(Duration::from_secs(3)).fetch(&url).await {
            Err(ClientMetadataFetchError::BodyTooLarge) => {}
            other => panic!("expected BodyTooLarge, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn oauth_fetch_chunked_body_over_cap_is_too_large_while_reading() {
        let chunk = vec![b'a'; 10_000];
        let mut body = Vec::new();
        body.extend_from_slice(format!("{:x}\r\n", chunk.len()).as_bytes());
        body.extend_from_slice(&chunk);
        body.extend_from_slice(b"\r\n");
        body.extend_from_slice(format!("{:x}\r\n", chunk.len()).as_bytes());
        body.extend_from_slice(&chunk);
        body.extend_from_slice(b"\r\n0\r\n\r\n");

        let (url, _) = spawn_server(
            http_response(
                "200 OK",
                &[
                    ("Content-Type", "application/json"),
                    ("Transfer-Encoding", "chunked"),
                    ("Connection", "close"),
                ],
                &body,
            ),
            Duration::ZERO,
        )
        .await;

        match test_fetcher(Duration::from_secs(3)).fetch(&url).await {
            Err(ClientMetadataFetchError::BodyTooLarge) => {}
            other => panic!("expected BodyTooLarge, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn oauth_fetch_slow_server_times_out_as_transport_error() {
        let (url, _) = spawn_server(json_response(br#"{}"#), Duration::from_millis(500)).await;

        match test_fetcher(Duration::from_millis(100)).fetch(&url).await {
            Err(ClientMetadataFetchError::Transport(_)) => {}
            other => panic!("expected Transport, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn oauth_production_fetcher_refuses_non_https_url() {
        let url = url::Url::parse("http://127.0.0.1:9/client.json").unwrap();
        match HttpClientMetadataFetcher::new().fetch(&url).await {
            Err(ClientMetadataFetchError::Transport(_)) => {}
            other => panic!("expected Transport for http url, got {other:?}"),
        }
    }
}
