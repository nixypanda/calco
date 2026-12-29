//! What the web shell calls. Every value crosses as JSON, in the types `elm_typegen` writes.
use crate::CalCo;
use crux_core::{
    Core,
    bridge::{Bridge, EffectId, JsonFfiFormat},
};
use wasm_bindgen::prelude::*;

#[wasm_bindgen]
pub struct WebCore(Bridge<CalCo, JsonFfiFormat>);

fn json<E: std::error::Error>(
    call: impl FnOnce(&mut Vec<u8>) -> Result<(), E>,
) -> Result<String, JsError> {
    let mut out = Vec::new();
    call(&mut out)?;
    Ok(String::from_utf8(out)?)
}

#[wasm_bindgen]
impl WebCore {
    #[wasm_bindgen(constructor)]
    #[allow(clippy::new_without_default)]
    pub fn new() -> Self {
        Self(Bridge::new(Core::new()))
    }

    /// Returns the effects to carry out.
    pub fn update(&self, event: &str) -> Result<String, JsError> {
        json(|out| self.0.update(event.as_bytes(), out))
    }

    /// Answers an effect, and returns the effects that follow.
    pub fn resolve(&self, id: u32, reply: &str) -> Result<String, JsError> {
        json(|out| self.0.resolve(EffectId(id), reply.as_bytes(), out))
    }

    pub fn view(&self) -> Result<String, JsError> {
        json(|out| self.0.view(out))
    }
}
