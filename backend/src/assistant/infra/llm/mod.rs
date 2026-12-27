//! Generic language-model transport kept local to the assistant context.

mod openai;
mod tool_chat;

pub(crate) use openai::{
    Auth, ChatClient, ChatError, ChatImage, ChatMessage, ChatRequest, ChatResponse, ChatRole,
    OpenAiClient, OpenAiConfig, ResponseFormat, TokenUsage, bearer_header_from_file,
};
