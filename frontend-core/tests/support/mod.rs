//! A shell without a device: it records what the core asks for and answers as the test says.
#![allow(dead_code)]
pub use calco_core::ctx::Shell as PlatformShell;
use calco_core::{
    CalCo, Effect, Event, Model, ViewModel,
    app::{PageEvent, PageView, Start},
    ctx::{Clock, ShellOp, ShellReply, Status},
    i18n::Language,
};
use crux_core::{App, Command, Request};
use crux_http::{
    HttpError,
    protocol::{HttpRequest, HttpResponse, HttpResult},
};
use crux_time::{TimeRequest, TimeResponse};
use serde_json::{Value, json};
use std::collections::VecDeque;

pub const TODAY: &str = "2026-03-10";

pub struct Shell {
    model: Model,
    commands: Vec<Command<Effect, Event>>,
    http: Vec<Request<HttpRequest>>,
    timers: Vec<Request<TimeRequest>>,
    asked: Vec<Request<ShellOp>>,
    pub told: Vec<ShellOp>,
    server: Vec<(String, Value)>,
    pub platform: PlatformShell,
}

pub fn clock(today: &str) -> Clock {
    Clock {
        today: today.into(),
        local_time: "12:30".into(),
        timezone: "Asia/Kolkata".into(),
        country: Some("IN".into()),
    }
}

fn is_question(op: &ShellOp) -> bool {
    matches!(
        op,
        ShellOp::ReadClock
            | ShellOp::SendChat { .. }
            | ShellOp::PreparePhotos { .. }
            | ShellOp::CopyText(_)
    )
}

impl Shell {
    /// Opens `path` as a signed-in user against the canned server.
    pub fn open(path: &str) -> Self {
        Self::open_with(path, |_| {})
    }

    pub fn open_with(path: &str, setup: impl FnOnce(&mut Self)) -> Self {
        let mut shell = Self::cold();
        shell.serve(
            "GET /api/auth/bootstrap/status",
            json!({ "admin_exists": true }),
        );
        shell.serve("GET /api/auth/session", session("user"));
        for (route, body) in defaults() {
            shell.serve(route, body);
        }
        setup(&mut shell);
        shell.start(path);
        shell
    }

    /// An iOS app: it never asks about first-time setup.
    pub fn open_native(path: &str, setup: impl FnOnce(&mut Self)) -> Self {
        Self::open_with(path, |shell| {
            shell.platform = PlatformShell::Ios;
            shell
                .server
                .retain(|(route, _)| !route.contains("bootstrap"));
            setup(shell);
        })
    }

    pub fn cold() -> Self {
        Self {
            model: Model::default(),
            commands: Vec::new(),
            http: Vec::new(),
            timers: Vec::new(),
            asked: Vec::new(),
            told: Vec::new(),
            server: Vec::new(),
            platform: PlatformShell::Web,
        }
    }

    pub fn start(&mut self, path: &str) {
        self.start_at("https://calco.test", path);
    }

    pub fn start_at(&mut self, server: &str, path: &str) {
        self.send(Event::Start(Start {
            api_base: server.into(),
            language: Language::English,
            clock: clock(TODAY),
            path: path.into(),
            shell: self.platform,
            widget: self.platform.is_native(),
        }));
    }

    /// Answers every matching request from now on. The longest match wins.
    pub fn serve(&mut self, route: &str, body: Value) {
        self.server.retain(|(r, _)| r != route);
        self.server.push((route.into(), body));
    }

    /// Leaves matching requests waiting for `reply` or `fail`.
    pub fn hold(&mut self, route: &str) {
        self.serve(route, Value::String("hold".into()));
    }

    pub fn send(&mut self, event: Event) {
        let mut events = VecDeque::from([event]);
        while let Some(event) = events.pop_front() {
            self.commands.push(CalCo.update(event, &mut self.model));
            for command in &mut self.commands {
                while let Some(effect) = command.effects().next() {
                    match effect {
                        Effect::Render(_) => {}
                        Effect::Http(request) => self.http.push(request),
                        Effect::Time(request) => self.timers.push(request),
                        Effect::Shell(request) if is_question(&request.operation) => {
                            self.asked.push(request)
                        }
                        Effect::Shell(request) => self.told.push(request.operation.clone()),
                    }
                }
                events.extend(command.events());
            }
            self.commands.retain_mut(|c| !c.is_done());
            if events.is_empty() {
                self.answer_from_server();
                for command in &mut self.commands {
                    events.extend(command.events());
                }
            }
        }
    }

    fn answer_from_server(&mut self) {
        let mut waiting = Vec::new();
        for mut request in std::mem::take(&mut self.http) {
            let line = line(&request.operation);
            let canned = self
                .server
                .iter()
                .filter(|(r, _)| line.starts_with(r.as_str()))
                .max_by_key(|(r, _)| r.len());
            match canned {
                Some((_, body)) if *body != "hold" => {
                    let response = HttpResponse::ok().json(body).build();
                    request
                        .resolve(HttpResult::Ok(response))
                        .expect("one answer");
                }
                _ => waiting.push(request),
            }
        }
        self.http = waiting;
    }

    fn drain(&mut self) {
        let mut events = Vec::new();
        for command in &mut self.commands {
            events.extend(command.events());
        }
        events.into_iter().for_each(|e| self.send(e));
    }

    fn take(&mut self, route: &str) -> Request<HttpRequest> {
        let index = self
            .http
            .iter()
            .position(|r| line(&r.operation).starts_with(route));
        let index =
            index.unwrap_or_else(|| panic!("no request {route}; waiting: {:?}", self.waiting()));
        self.http.remove(index)
    }

    fn resolve(&mut self, route: &str, result: HttpResult) {
        self.take(route).resolve(result).expect("one answer");
        self.drain();
    }

    pub fn reply(&mut self, route: &str, body: Value) {
        self.resolve(
            route,
            HttpResult::Ok(HttpResponse::ok().json(&body).build()),
        );
    }

    pub fn fail(&mut self, route: &str, status: u16, code: &str) {
        let body = json!({ "error": { "code": code, "message": format!("server says {code}") } });
        self.resolve(
            route,
            HttpResult::Ok(HttpResponse::status(status).json(&body).build()),
        );
    }

    pub fn drop_connection(&mut self, route: &str) {
        self.resolve(route, HttpResult::Err(HttpError::Io("offline".into())));
    }

    pub fn waiting(&self) -> Vec<String> {
        self.http.iter().map(|r| line(&r.operation)).collect()
    }

    pub fn is_waiting(&self, route: &str) -> bool {
        self.waiting().iter().any(|l| l.starts_with(route))
    }

    pub fn body(&self, route: &str) -> Value {
        let request = self
            .http
            .iter()
            .find(|r| line(&r.operation).starts_with(route));
        let request =
            request.unwrap_or_else(|| panic!("no request {route}; waiting: {:?}", self.waiting()));
        serde_json::from_slice(&request.operation.body).expect("a json body")
    }

    /// Lets every running timer end, oldest first.
    pub fn wait(&mut self) {
        for mut timer in std::mem::take(&mut self.timers) {
            let TimeRequest::NotifyAfter { id, .. } = timer.operation else {
                continue;
            };
            timer
                .resolve(TimeResponse::DurationElapsed { id })
                .expect("one answer");
        }
        self.drain();
    }

    pub fn has_timer(&self) -> bool {
        !self.timers.is_empty()
    }

    pub fn question(&self) -> Option<&ShellOp> {
        self.asked.last().map(|r| &r.operation)
    }

    pub fn answer(&mut self, reply: ShellReply) {
        self.asked.remove(0).resolve(reply).expect("one answer");
        self.drain();
    }

    pub fn go(&mut self, path: &str) {
        self.send(Event::Navigated(path.into()));
    }

    pub fn page(&mut self, event: PageEvent) {
        let pane = self.view().panes.last().expect("a page").id;
        self.send(Event::Page { pane, event });
    }

    pub fn view(&self) -> ViewModel {
        CalCo.view(&self.model)
    }

    pub fn shown(&self) -> PageView {
        self.view().panes.pop().expect("a page").page
    }

    pub fn path(&self) -> String {
        self.view()
            .panes
            .last()
            .map(|p| p.path.clone())
            .unwrap_or_default()
    }

    pub fn paths(&self) -> Vec<String> {
        self.view().panes.into_iter().map(|p| p.path).collect()
    }
}

/// `GET /api/logs?log_date=2026-03-10`
fn line(request: &HttpRequest) -> String {
    format!(
        "{} {}",
        request.method,
        request.url.trim_start_matches("https://calco.test")
    )
}

#[macro_export]
macro_rules! shown {
    ($shell:expr, $page:ident) => {
        match $shell.shown() {
            calco_core::app::PageView::$page(view) => view,
            other => panic!("expected {}, got {other:?}", stringify!($page)),
        }
    };
}

pub fn message(status: &Status) -> String {
    match status {
        Status::Failed(problem) => problem.message.clone(),
        other => panic!("not failed: {other:?}"),
    }
}

fn defaults() -> Vec<(&'static str, Value)> {
    vec![
        (
            "GET /api/diary-preferences",
            json!({ "enabled_meal_slots": ["breakfast", "lunch", "dinner"] }),
        ),
        ("GET /api/logs?", json!({ "items": [] })),
        ("GET /api/logs/latest-slots", json!({ "slots": [] })),
        ("GET /api/logs/recent-items", json!({ "items": [] })),
        ("GET /api/logs/summary", json!({ "days": [] })),
        ("POST /api/logs/last-used", json!({ "items": [] })),
        (
            "GET /api/goal",
            goal(TODAY, "2000", "100", "250", "66.666666"),
        ),
        (
            "GET /api/units",
            json!({ "items": [unit("g", "mass"), unit("kg", "mass"), unit("cup", "volume")] }),
        ),
        (
            "GET /api/nutrients",
            json!({ "items": [
            { "code": "ENERGY_KCAL", "unit": "kcal", "category": "energy" },
            { "code": "FIBER_G", "unit": "g", "category": "carbs" },
        ] }),
        ),
        (
            "GET /api/ai/status",
            json!({ "enabled": true, "supports_images": true }),
        ),
    ]
}

pub fn unit(code: &str, kind: &str) -> Value {
    json!({ "code": code, "name": code, "kind": kind })
}

pub fn session(role: &str) -> Value {
    json!({
        "identity": { "id": "u1", "username": "asha", "role": role },
        "profile": { "display_name": "Asha" },
    })
}

pub fn goal(date: &str, kcal: &str, protein: &str, carbs: &str, fat: &str) -> Value {
    json!({
        "requested_date": date, "effective_from": null, "source": "saved",
        "calorie_target": kcal, "protein_target_g": protein, "carbs_target_g": carbs, "fat_target_g": fat,
    })
}

pub fn nutrients(kcal: &str, protein: &str, carbs: &str, fat: &str) -> Value {
    json!([
        { "code": "ENERGY_KCAL", "amount": kcal, "unit": "kcal" },
        { "code": "PROTEIN_G", "amount": protein, "unit": "g" },
        { "code": "CARBS_G", "amount": carbs, "unit": "g" },
        { "code": "FAT_G", "amount": fat, "unit": "g" },
    ])
}

pub fn log(id: &str, slot: &str, kcal: &str, protein: &str) -> Value {
    json!({
        "id": id, "log_date": TODAY, "device_timezone": null, "meal_slot": slot,
        "item": { "type": "product", "id": "oats", "name": "Oats", "brand": "Mill" },
        "quantity": { "amount": "50", "unit": "g" },
        "nutrients": nutrients(kcal, protein, "20", "5"),
        "notes": null, "updated_at": "v1",
    })
}

pub fn with(mut value: Value, changes: Value) -> Value {
    for (key, change) in changes.as_object().expect("an object") {
        value[key] = change.clone();
    }
    value
}

pub fn food(id: &str) -> Value {
    json!({
        "id": id, "visibility": "private", "barcode": null, "name": "Oats", "brand": "Mill",
        "categories": ["Cereal"], "default_quantity": null, "default_unit": null,
        "nutrition_summary": { "per_100g": { "energy_kcal": "380", "protein_g": "13", "carbs_g": "60", "fat_g": "7" } },
        "nutrients": [
            { "code": "ENERGY_KCAL", "amount_per_100g": "380", "unit": "kcal" },
            { "code": "PROTEIN_G", "amount_per_100g": "13", "unit": "g" },
            { "code": "CARBS_G", "amount_per_100g": "60", "unit": "g" },
            { "code": "FAT_G", "amount_per_100g": "7", "unit": "g" },
        ],
        "servings": [{ "unit": "cup", "grams_per_unit": "40.123456" }],
        "allowed_units": [unit("g", "mass"), unit("cup", "volume")],
        "source_url": "https://www.mill.example/oats", "updated_at": "v1",
    })
}

pub fn meal(id: &str) -> Value {
    json!({
        "id": id, "name": "Porridge", "notes": null, "total_quantity": { "amount": "300", "unit": "g" },
        "nutrition_summary": { "energy_kcal": "420", "protein_g": "14", "carbs_g": "62", "fat_g": "9" },
        "components": [{ "item": { "type": "product", "id": "oats" }, "quantity": { "amount": "0.0004", "unit": "g" } }],
        "updated_at": "v1",
    })
}
