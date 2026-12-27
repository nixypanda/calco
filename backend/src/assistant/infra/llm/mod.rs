//! Generic language-model transport kept local to the assistant context.

mod openai;
mod tool_chat;

#[cfg(test)]
pub(crate) use openai::ChatResponse;
pub(crate) use openai::{
    Auth, ChatClient, ChatError, ChatMessage, ChatRequest, ChatRole, OpenAiClient, OpenAiConfig,
    ResponseFormat, TokenUsage, bearer_header_from_file,
};
