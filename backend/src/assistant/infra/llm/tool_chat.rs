//! Tool calling over OpenAI-compatible Chat Completions.

use std::time::Duration;

use async_trait::async_trait;
use reqwest::StatusCode;
use reqwest::header::RETRY_AFTER;
use serde::Deserialize;
use serde_json::{Value, json};

use super::openai::{OpenAiClient, image_data_url, read_bounded_body};
use crate::assistant::app::chat::{ChatEntry, ChatModel, ChatModelRequest, ModelReply, ToolCall};
use crate::assistant::app::{AssistantError, ModelUsage};

const MAX_ATTEMPTS: u32 = 3;
const FIRST_RETRY_DELAY: Duration = Duration::from_millis(300);
const MAX_OUTPUT_TOKENS: u32 = 16_384;

#[async_trait]
impl ChatModel for OpenAiClient {
    async fn reply(&self, request: ChatModelRequest<'_>) -> Result<ModelReply, AssistantError> {
        let mut body = json!({
            "model": self.model,
            "messages": request.entries.iter().map(wire_message).collect::<Vec<_>>(),
            "tools": request.tools.iter().map(|tool| json!({
                "type": "function",
                "function": {
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": tool.parameters,
                },
            })).collect::<Vec<_>>(),
            "tool_choice": "auto",
        });
        if self.groq_compatibility {
            body["max_tokens"] = json!(MAX_OUTPUT_TOKENS);
            body["reasoning_format"] = json!("hidden");
        } else {
            body["max_completion_tokens"] = json!(MAX_OUTPUT_TOKENS);
        }

        let headers = self.headers(request.conversation_id);
        let mut delay = FIRST_RETRY_DELAY;
        for attempt in 1..=MAX_ATTEMPTS {
            let sent = self
                .client
                .post(self.endpoint.clone())
                .headers(headers.clone())
                // A model may think for over a minute about a hard photo.
                .timeout(
                    request
                        .deadline
                        .saturating_duration_since(tokio::time::Instant::now()),
                )
                .json(&body)
                .send()
                .await;
            let wait = match sent {
                Ok(response) if response.status().is_success() => {
                    let bytes = read_bounded_body(response)
                        .await
                        .map_err(|_| AssistantError::ModelUnavailable)?;
                    return parse_reply(&bytes).inspect_err(|_| {
                        tracing::error!(body_bytes = bytes.len(), "chat reply could not be used");
                    });
                }
                Ok(response) => {
                    let status = response.status();
                    tracing::warn!(%status, attempt, "chat request failed");
                    if status != StatusCode::TOO_MANY_REQUESTS && !status.is_server_error() {
                        break;
                    }
                    response
                        .headers()
                        .get(RETRY_AFTER)
                        .and_then(|value| value.to_str().ok()?.parse().ok())
                        .map(Duration::from_secs)
                }
                Err(error) => {
                    tracing::warn!(timeout = error.is_timeout(), attempt, "chat request failed");
                    // A request that got through may still be running and billed.
                    if !error.is_connect() {
                        break;
                    }
                    None
                }
            }
            .unwrap_or(delay);
            if attempt == MAX_ATTEMPTS || tokio::time::Instant::now() + wait >= request.deadline {
                break;
            }
            tokio::time::sleep(wait).await;
            delay *= 2;
        }
        Err(AssistantError::ModelUnavailable)
    }
}

fn wire_message(entry: &ChatEntry) -> Value {
    match entry {
        ChatEntry::System(text) => json!({"role": "system", "content": text}),
        ChatEntry::User(text) => json!({"role": "user", "content": text}),
        ChatEntry::UserWithPhotos { text, photos } => {
            let mut parts = vec![json!({"type": "text", "text": text})];
            parts.extend(photos.iter().map(|photo| {
                let url = image_data_url(photo.mime_type.as_str(), &photo.bytes);
                json!({"type": "image_url", "image_url": {"url": url}})
            }));
            json!({"role": "user", "content": parts})
        }
        ChatEntry::Assistant(text) => json!({"role": "assistant", "content": text}),
        ChatEntry::Model(message) => message.clone(),
        ChatEntry::ToolResult { call_id, content } => {
            json!({"role": "tool", "tool_call_id": call_id, "content": content})
        }
    }
}

#[derive(Deserialize)]
struct WireReply {
    choices: Vec<WireChoice>,
    #[serde(default)]
    usage: Option<WireUsage>,
}

#[derive(Deserialize)]
struct WireChoice {
    message: Value,
    #[serde(default)]
    finish_reason: Option<String>,
}

#[derive(Deserialize)]
struct WireUsage {
    #[serde(default)]
    prompt_tokens: Option<u64>,
    #[serde(default)]
    completion_tokens: Option<u64>,
}

fn parse_reply(bytes: &[u8]) -> Result<ModelReply, AssistantError> {
    let invalid = AssistantError::InvalidModelResponse;
    let reply: WireReply = serde_json::from_slice(bytes).map_err(|_| invalid.clone())?;
    let choice = reply.choices.into_iter().next().ok_or(invalid.clone())?;
    if matches!(
        choice.finish_reason.as_deref(),
        Some("length" | "content_filter")
    ) {
        return Err(invalid);
    }
    let mut message = choice.message;
    if !message.is_object() {
        return Err(invalid);
    }
    message["role"] = json!("assistant");
    let calls = match message.get_mut("tool_calls") {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::Array(calls)) => calls
            .iter_mut()
            .enumerate()
            .map(|(index, call)| read_call(index, call))
            .collect::<Option<Vec<_>>>()
            .ok_or(invalid)?,
        Some(_) => return Err(invalid),
    };
    Ok(ModelReply {
        text: message["content"].as_str().map(str::to_owned),
        message,
        calls,
        usage: reply.usage.map(|usage| ModelUsage {
            input_tokens: usage.prompt_tokens,
            output_tokens: usage.completion_tokens,
        }),
    })
}

/// Reads one call and repairs it in place. The message goes back to the
/// provider, and some reject a history with a missing ID or invalid JSON
/// arguments, which would fail every later step.
fn read_call(index: usize, call: &mut Value) -> Option<ToolCall> {
    let name = call["function"]["name"].as_str()?.to_owned();
    let id = match call["id"].as_str() {
        Some(id) if !id.is_empty() => id.to_owned(),
        _ => format!("call_{index}"),
    };
    let arguments = match &call["function"]["arguments"] {
        Value::Null => Ok(json!({})),
        Value::String(text) if text.trim().is_empty() => Ok(json!({})),
        Value::String(text) => serde_json::from_str(text)
            .map_err(|error| format!("arguments are not valid JSON: {error}")),
        other => Ok(other.clone()),
    }
    .and_then(|value: Value| {
        if value.is_object() {
            Ok(value)
        } else {
            Err("arguments must be a JSON object".to_owned())
        }
    });
    call["id"] = json!(id);
    call["type"] = json!("function");
    call["function"]["arguments"] = json!(
        arguments
            .as_ref()
            .map_or_else(|_| "{}".to_owned(), Value::to_string)
    );
    Some(ToolCall {
        id,
        name,
        arguments,
    })
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use axum::http::HeaderMap;
    use axum::routing::post;
    use axum::{Json, Router};
    use tokio::sync::Mutex;
    use uuid::Uuid;

    use super::super::{Auth, OpenAiConfig};
    use super::*;

    type Requests = Arc<Mutex<Vec<Value>>>;

    async fn client(mut replies: Vec<(u16, Value)>) -> (OpenAiClient, Requests) {
        replies.reverse();
        let replies = Arc::new(Mutex::new(replies));
        let requests = Requests::default();
        let seen = requests.clone();
        let app = Router::new().route(
            "/chat",
            post(move |_: HeaderMap, Json(body): Json<Value>| async move {
                seen.lock().await.push(body);
                let (status, body) = replies.lock().await.pop().unwrap();
                (StatusCode::from_u16(status).unwrap(), Json(body))
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let client = OpenAiClient::new(OpenAiConfig {
            endpoint: format!("http://{address}/chat").parse().unwrap(),
            model: "test".into(),
            auth: Auth::None,
        })
        .unwrap();
        (client, requests)
    }

    async fn reply(
        client: &OpenAiClient,
        entries: &[ChatEntry],
    ) -> Result<ModelReply, AssistantError> {
        client
            .reply(ChatModelRequest {
                conversation_id: Uuid::nil(),
                entries,
                tools: &[],
                deadline: tokio::time::Instant::now() + Duration::from_secs(10),
            })
            .await
    }

    fn call(id: Value, arguments: Value) -> Value {
        json!({"id": id, "type": "function", "function": {"name": "search_foods", "arguments": arguments}})
    }

    #[tokio::test]
    async fn parallel_calls_are_read_and_bad_ones_repaired_before_going_back() {
        let message = json!({
            "role": "assistant", "content": null, "reasoning_content": "keep me",
            "tool_calls": [
                call(json!("a"), json!("{\"query\":\"dal\"}")),
                call(Value::Null, json!("{\"query\":")),
            ],
        });
        let done = json!({"choices": [{"message": {"content": "ok"}, "finish_reason": "stop"}]});
        let (client, requests) = client(vec![
            (
                200,
                json!({"choices": [{"message": message, "finish_reason": "tool_calls"}]}),
            ),
            (200, done),
        ])
        .await;

        let first = reply(&client, &[ChatEntry::User("hi".into())])
            .await
            .unwrap();
        assert_eq!(first.calls[0].arguments, Ok(json!({"query": "dal"})));
        assert_eq!(first.calls[1].id, "call_1");
        assert!(first.calls[1].arguments.is_err());

        let entries = [
            ChatEntry::User("hi".into()),
            ChatEntry::Model(first.message),
        ];
        assert_eq!(
            reply(&client, &entries).await.unwrap().text.as_deref(),
            Some("ok")
        );
        let sent = &requests.lock().await[1]["messages"][1];
        assert_eq!(sent["reasoning_content"], "keep me");
        assert_eq!(sent["tool_calls"][1]["id"], "call_1");
        assert_eq!(sent["tool_calls"][1]["function"]["arguments"], "{}");
    }

    #[tokio::test]
    async fn a_cut_off_reply_is_refused_even_when_its_call_parses() {
        let message =
            json!({"content": null, "tool_calls": [call(json!("a"), json!("{\"query\":\"d\"}"))]});
        let (client, _) = client(vec![(
            200,
            json!({"choices": [{"message": message, "finish_reason": "length"}]}),
        )])
        .await;

        assert_eq!(
            reply(&client, &[]).await,
            Err(AssistantError::InvalidModelResponse)
        );
    }

    #[tokio::test]
    async fn only_temporary_failures_are_retried() {
        let ok = json!({"choices": [{"message": {"content": "ok"}}]});
        let (busy, busy_requests) =
            client(vec![(503, json!({})), (429, json!({})), (200, ok)]).await;
        assert!(reply(&busy, &[]).await.is_ok());
        assert_eq!(busy_requests.lock().await.len(), 3);

        let (rejected, rejected_requests) = client(vec![(400, json!({}))]).await;
        assert_eq!(
            reply(&rejected, &[]).await,
            Err(AssistantError::ModelUnavailable)
        );
        assert_eq!(rejected_requests.lock().await.len(), 1);
    }
}
