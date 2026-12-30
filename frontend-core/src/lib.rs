//! CalCo's client: every rule, request and word that doesn't depend on how a screen is drawn.
pub mod amount;
pub mod api;
pub mod app;
pub mod cache;
pub mod chat;
pub mod ctx;
pub mod date;
#[cfg(not(target_arch = "wasm32"))]
pub mod ffi;
pub mod food_view;
pub mod form;
pub mod i18n;
pub mod item_view;
pub mod level;
pub mod meal_support;
pub mod model;
pub mod nutrition;
pub mod nutrition_view;
pub mod page;
pub mod query;
pub mod route;
pub mod scanner;
pub mod store;
pub mod text;
#[cfg(target_arch = "wasm32")]
pub mod web;
pub mod widget;

pub use app::{CalCo, Event, Model, ViewModel};

use crux_core::{macros::effect, render::RenderOperation};
use crux_http::protocol::HttpRequest;
use crux_time::TimeRequest;

#[effect(facet_typegen)]
#[derive(Debug)]
pub enum Effect {
    Render(RenderOperation),
    Http(HttpRequest),
    Time(TimeRequest),
    Shell(ctx::ShellOp),
}
