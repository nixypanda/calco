use crate::{
    Effect,
    chat::{ChatAvailability, ChatReply},
    date::LocalDate,
    i18n::{Language, t, tf},
    model::*,
};
use crux_core::Command;
use crux_http::{HttpError, command::Http};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use url::Url;

pub type Cmd<E> = Command<Effect, E>;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ApiError {
    BadUrl,
    Timeout,
    Network,
    Status {
        status: u16,
        code: String,
        message: String,
    },
    RateLimited(Option<u32>),
    BadBody,
}

pub type Reply<T> = Result<T, ApiError>;

#[derive(Deserialize)]
struct ErrorBody {
    error: ErrorDetail,
}

#[derive(Deserialize)]
struct ErrorDetail {
    code: String,
    message: String,
}

impl From<HttpError> for ApiError {
    fn from(error: HttpError) -> Self {
        match error.code() {
            Some(429) => {
                let seconds = error
                    .header("retry-after")
                    .and_then(|v| v.to_str().ok())
                    .and_then(|v| v.parse().ok());
                Self::RateLimited(seconds)
            }
            Some(status) => {
                let detail = error.body_json::<ErrorBody>().map(|b| b.error);
                let (code, message) =
                    detail.map_or(("unknown".into(), String::new()), |d| (d.code, d.message));
                Self::Status {
                    status,
                    code,
                    message,
                }
            }
            None => match error {
                HttpError::Timeout => Self::Timeout,
                HttpError::Io(_) => Self::Network,
                HttpError::Url(_) => Self::BadUrl,
                _ => Self::BadBody,
            },
        }
    }
}

impl ApiError {
    pub fn status(&self) -> Option<u16> {
        match self {
            Self::Status { status, .. } => Some(*status),
            _ => None,
        }
    }

    fn is(&self, status: u16, code: &str) -> bool {
        matches!(self, Self::Status { status: s, code: c, .. } if *s == status && c == code)
    }

    pub fn code(&self) -> &str {
        match self {
            Self::Status { code, .. } => code,
            _ => "",
        }
    }

    pub fn is_unauthorized(&self) -> bool {
        self.status() == Some(401)
    }

    pub fn is_conflict(&self) -> bool {
        self.is(409, "conflict")
    }

    pub fn is_missing_components(&self) -> bool {
        self.is(404, "missing_components")
    }

    /// The request may have reached the server, so repeating a create could duplicate it.
    pub fn may_have_saved(&self) -> bool {
        match self {
            Self::Timeout | Self::Network | Self::BadBody => true,
            Self::Status { status, .. } => *status == 408 || *status >= 500,
            Self::BadUrl | Self::RateLimited(_) => false,
        }
    }

    pub fn text(&self, lang: Language) -> String {
        let key = match self {
            Self::BadUrl => "ApiErrorBadUrl",
            Self::Timeout => "ApiErrorTimeout",
            Self::Network => "ApiErrorNetwork",
            Self::BadBody => "ApiErrorBadBody",
            Self::RateLimited(Some(s)) => {
                return tf(lang, "ApiErrorRateLimitedSeconds", &[&s.to_string()]);
            }
            Self::RateLimited(None) => "ApiErrorRateLimited",
            _ if self.is_conflict() => "ApiErrorConflict",
            _ if self.is_missing_components() => "ApiErrorMissingComponents",
            Self::Status { code, message, .. } => match code.as_str() {
                "invalid_credentials" => "ApiErrorInvalidCredentials",
                "invalid_password" => "ApiErrorInvalidPassword",
                "invalid_username" => "ApiErrorInvalidUsername",
                "identity_disabled" => "ApiErrorIdentityDisabled",
                "admin_already_exists" => "ApiErrorAdminAlreadyExists",
                "cannot_disable_admin" => "ApiErrorCannotDisableAdmin",
                "username_taken" => "ApiErrorUsernameTaken",
                "api_key_limit_reached" => "ApiErrorApiKeyLimitReached",
                "api_key_not_found" => "ApiErrorApiKeyNotFound",
                "invalid_api_key_name" => "ApiErrorInvalidApiKeyName",
                "invalid_api_key_scope" => "ApiErrorInvalidApiKeyScope",
                "invalid_api_key_expiry" => "ApiErrorInvalidApiKeyExpiry",
                "insufficient_scope" => "ApiErrorInsufficientScope",
                "" | "unknown" => "ApiErrorServer",
                _ if message.trim().is_empty() => "ApiErrorServer",
                _ => return message.clone(),
            },
        };
        t(lang, key)
    }
}

#[derive(Clone, Copy)]
enum Verb {
    Get,
    Post,
    Put,
    Delete,
}

#[derive(Clone, Debug)]
pub struct Api {
    base: Url,
}

type Query<'a> = &'a [(&'a str, String)];

impl Api {
    pub fn new(base: &str) -> Option<Self> {
        let base = Url::parse(base).ok()?;
        (matches!(base.scheme(), "http" | "https") && base.host().is_some())
            .then_some(Self { base })
    }

    /// Stands in until the user names a server.
    pub fn nowhere() -> Self {
        Self::new("https://calco.invalid").expect("constant url")
    }

    fn url(&self, path: &[&str], query: Query) -> Url {
        let mut url = self.base.clone();
        if let Ok(mut segments) = url.path_segments_mut() {
            segments.pop_if_empty().push("api").extend(path);
        }
        if !query.is_empty() {
            url.query_pairs_mut().extend_pairs(query);
        }
        url
    }

    fn send<T, E, F>(
        &self,
        verb: Verb,
        path: &[&str],
        query: Query,
        body: Option<Vec<u8>>,
        mime: &str,
        done: F,
    ) -> Cmd<E>
    where
        T: DeserializeOwned + Send + 'static,
        E: Send + 'static,
        F: FnOnce(Reply<T>) -> E + Send + 'static,
    {
        let url = self.url(path, query);
        let mut request = match verb {
            Verb::Get => Http::<Effect, E>::get(url),
            Verb::Post => Http::post(url),
            Verb::Put => Http::put(url),
            Verb::Delete => Http::delete(url),
        };
        request = request.header("accept", "application/json");
        if let Some(body) = body {
            request = request.body_bytes(body).header("content-type", mime);
        }
        request.build().then_send(move |result| {
            done(result.map_err(ApiError::from).and_then(|mut response| {
                let bytes = response.body_bytes().unwrap_or_default();
                let bytes = if bytes.is_empty() {
                    b"null".to_vec()
                } else {
                    bytes
                };
                serde_json::from_slice(&bytes).map_err(|_| ApiError::BadBody)
            }))
        })
    }

    fn get<T, E, F>(&self, path: &[&str], query: Query, done: F) -> Cmd<E>
    where
        T: DeserializeOwned + Send + 'static,
        E: Send + 'static,
        F: FnOnce(Reply<T>) -> E + Send + 'static,
    {
        self.send(Verb::Get, path, query, None, "", done)
    }

    fn write<T, E, F>(&self, verb: Verb, path: &[&str], body: &impl Serialize, done: F) -> Cmd<E>
    where
        T: DeserializeOwned + Send + 'static,
        E: Send + 'static,
        F: FnOnce(Reply<T>) -> E + Send + 'static,
    {
        let body = serde_json::to_vec(body).expect("request bodies are plain data");
        self.send(verb, path, &[], Some(body), "application/json", done)
    }

    fn act<E, F>(&self, verb: Verb, path: &[&str], done: F) -> Cmd<E>
    where
        E: Send + 'static,
        F: FnOnce(Reply<()>) -> E + Send + 'static,
    {
        self.send(
            verb,
            path,
            &[],
            None,
            "",
            move |r: Reply<serde::de::IgnoredAny>| done(r.map(|_| ())),
        )
    }
}

macro_rules! endpoints {
    ($($name:ident($($arg:ident: $ty:ty),*) -> $out:ty = $verb:ident [$($seg:expr),+] $(? [$($query:expr),*])? $(<- $body:expr)?;)+) => {
        impl Api {
            $(pub fn $name<E, F>(&self, $($arg: $ty,)* done: F) -> Cmd<E>
            where
                E: Send + 'static,
                F: FnOnce(Reply<$out>) -> E + Send + 'static,
            {
                endpoints!(@call self, done, $verb, [$($seg),+] $(? [$($query),*])? $(<- $body)?)
            })+
        }
    };
    (@call $self:ident, $done:ident, Get, [$($seg:expr),+]) => { $self.get(&[$($seg),+], &[], $done) };
    (@call $self:ident, $done:ident, Get, [$($seg:expr),+] ? [$($query:expr),*]) => { $self.get(&[$($seg),+], &[$($query),*], $done) };
    (@call $self:ident, $done:ident, $verb:ident, [$($seg:expr),+] <- $body:expr) => { $self.write(Verb::$verb, &[$($seg),+], $body, $done) };
    (@call $self:ident, $done:ident, $verb:ident, [$($seg:expr),+]) => { $self.act(Verb::$verb, &[$($seg),+], $done) };
}

endpoints! {
    bootstrap_status() -> BootstrapStatus = Get ["auth", "bootstrap", "status"];
    bootstrap_admin(body: &Credentials) -> LoginSession = Post ["auth", "bootstrap", "admin"] <- body;
    login(body: &Credentials) -> LoginSession = Post ["auth", "login"] <- body;
    session() -> LoginSession = Get ["auth", "session"];
    logout() -> () = Post ["auth", "logout"];
    api_keys() -> Items<ApiKey> = Get ["auth", "api-keys"];
    create_api_key(body: &NewApiKey) -> CreatedApiKey = Post ["auth", "api-keys"] <- body;
    revoke_api_key(id: ApiKeyId) -> () = Delete ["auth", "api-keys", id.as_str()];
    users() -> Users = Get ["admin", "users"];
    user(id: UserId) -> User = Get ["admin", "users", id.as_str()];
    create_user(body: &NewUser) -> LoginSession = Post ["admin", "users"] <- body;
    reset_password(id: UserId, password: &str) -> serde::de::IgnoredAny = Post ["admin", "users", id.as_str(), "reset-password"] <- &serde_json::json!({ "new_password": password });
    disable_user(id: UserId) -> () = Post ["admin", "users", id.as_str(), "disable"];
    enable_user(id: UserId) -> () = Post ["admin", "users", id.as_str(), "enable"];
    goal(date: LocalDate) -> Goal = Get ["goal"] ? [("date", date.to_string())];
    save_goal(body: &GoalWrite) -> Goal = Put ["goal"] <- body;
    diary_prefs() -> DiaryPrefs = Get ["diary-preferences"];
    save_diary_prefs(body: &DiaryPrefs) -> DiaryPrefs = Put ["diary-preferences"] <- body;
    logs(date: LocalDate) -> Items<FoodLog> = Get ["logs"] ? [("log_date", date.to_string())];
    log(id: LogId) -> FoodLog = Get ["logs", id.as_str()];
    create_log(body: &NewLog) -> FoodLog = Post ["logs"] <- body;
    create_ad_hoc_log(body: &NewAdHocLog) -> FoodLog = Post ["logs", "ad-hoc"] <- body;
    create_logs(body: &[NewLog]) -> Items<FoodLog> = Post ["logs", "batch"] <- &serde_json::json!({ "items": body });
    update_log(id: LogId, body: &LogEdit) -> FoodLog = Put ["logs", id.as_str()] <- body;
    move_log(id: LogId, slot: MealSlot) -> FoodLog = Put ["logs", id.as_str()] <- &serde_json::json!({ "meal_slot": slot });
    delete_log(id: LogId) -> () = Delete ["logs", id.as_str()];
    latest_slots(before: LocalDate) -> LatestSlots = Get ["logs", "latest-slots"] ? [("before", before.to_string()), ("lookback_days", "30".into())];
    recent_items(from: LocalDate, to: LocalDate) -> Items<RecentItem> = Get ["logs", "recent-items"] ? [("from_date", from.to_string()), ("to_date", to.to_string())];
    recent_items_in(from: LocalDate, to: LocalDate, slot: MealSlot) -> Items<RecentItem> = Get ["logs", "recent-items"] ? [("from_date", from.to_string()), ("to_date", to.to_string()), ("meal_slot", slot.code().into())];
    summaries(from: LocalDate, to: LocalDate) -> DaySummaries = Get ["logs", "summary"] ? [("from_date", from.to_string()), ("to_date", to.to_string())];
    last_used(body: &LastUsedRequest) -> Items<RecentItem> = Post ["logs", "last-used"] <- body;
    search(q: &str, scope: &str, offset: u32) -> SearchPage = Get ["log-items", "search"] ? [("q", q.into()), ("scope", scope.into()), ("offset", offset.to_string()), ("limit", "25".into())];
    categories(q: &str) -> Items<CategorySuggestion> = Get ["foods", "categories"] ? [("q", q.into()), ("limit", "8".into())];
    barcode(code: &str) -> BarcodeLookup = Get ["foods", "barcode", code];
    food(id: ProductId) -> Product = Get ["foods", id.as_str()];
    custom_foods() -> Items<Product> = Get ["foods", "custom"];
    create_food(body: &FoodWrite) -> Created = Post ["foods", "custom"] <- body;
    update_food(id: ProductId, body: &FoodWrite) -> Created = Put ["foods", "custom", id.as_str()] <- body;
    delete_food(id: ProductId) -> () = Delete ["foods", "custom", id.as_str()];
    units() -> Items<Unit> = Get ["units"];
    nutrients() -> Items<NutrientDef> = Get ["nutrients"];
    meals() -> Items<Meal> = Get ["meals"];
    meal(id: MealId) -> Meal = Get ["meals", id.as_str()];
    create_meal(body: &MealWrite) -> Meal = Post ["meals"] <- body;
    update_meal(id: MealId, body: &MealWrite) -> Meal = Put ["meals", id.as_str()] <- body;
    delete_meal(id: MealId) -> () = Delete ["meals", id.as_str()];
    meal_nutrients(id: MealId, amount: &str, unit: &str) -> MealNutrition = Get ["meals", id.as_str(), "nutrients"] ? [("amount", amount.into()), ("unit", unit.into())];
    details(date: LocalDate) -> Details = Get ["nutrition", "details"] ? [("date", date.to_string())];
    chat_status() -> ChatAvailability = Get ["ai", "status"];
}

impl Api {
    /// Photos stay in the shell, so it sends the multipart request and hands back the raw response.
    pub fn chat_url(&self) -> String {
        self.url(&["ai", "chat"], &[]).to_string()
    }

    pub fn chat_reply(status: u16, retry_after: Option<u32>, body: &[u8]) -> Reply<ChatReply> {
        match status {
            200..=299 => serde_json::from_slice(body).map_err(|_| ApiError::BadBody),
            429 => Err(ApiError::RateLimited(retry_after)),
            _ => {
                let detail = serde_json::from_slice::<ErrorBody>(body)
                    .map(|b| b.error)
                    .ok();
                let (code, message) =
                    detail.map_or(("unknown".into(), String::new()), |d| (d.code, d.message));
                Err(ApiError::Status {
                    status,
                    code,
                    message,
                })
            }
        }
    }
}
