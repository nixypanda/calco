use crate::{
    Effect,
    api::{Api, ApiError, Cmd},
    cache::Load,
    date::LocalDate,
    i18n::{Language, t, tf},
    model::{LogId, LoginSession, MealId, ProductId, Unit, UnitKind, UserId},
    route::Route,
    store::{Store, StoreEvent},
    widget::{Widget, WidgetDay},
};
use crux_core::Command;
use crux_time::Time;
use facet::Facet;
use serde::{Deserialize, Serialize};
use std::time::Duration;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
#[repr(C)]
pub enum ShellOp {
    Navigate {
        path: String,
        replace: bool,
    },
    CopyText(String),
    SetLanguage(Language),
    StartScanner,
    StopScanner,
    PreparePhotos {
        limit: u32,
    },
    ForgetPhotos(Vec<String>),
    SendChat {
        url: String,
        request: String,
        photos: Vec<String>,
    },
    CancelChat,
    ReadClock,
    ScrollTo(String),
    SaveWidget(WidgetDay),
    ClearWidget,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
#[repr(C)]
pub enum ShellReply {
    Done,
    Failed,
    Photos {
        ids: Vec<String>,
        unreadable: u32,
    },
    Http {
        status: u16,
        retry_after: Option<u32>,
        body: Vec<u8>,
    },
    TimedOut,
    Clock {
        clock: Clock,
        fresh_id: String,
    },
}

impl crux_core::capability::Operation for ShellOp {
    type Output = ShellReply;
}

/// What the device knows about now. The shell sends it at start, on return to the foreground and
/// at midnight.
#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct DeviceClock {
    pub today: String,
    pub local_time: String,
    pub timezone: String,
    pub country: Option<String>,
}
pub type Clock = DeviceClock;

/// Why there is no signed-in session.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SignedOutReason {
    /// The user signed out, or never had a session.
    User,
    /// A request failed because the session ended.
    Expired,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Session {
    Loading,
    SignedIn(LoginSession),
    SignedOut(SignedOutReason),
}

impl Session {
    pub fn is_expired(&self) -> bool {
        matches!(self, Self::SignedOut(SignedOutReason::Expired))
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub enum ErrorPose {
    Unreachable,
    RateLimited,
    ServerError,
    NotFound,
    Forbidden,
    Maintenance,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Problem {
    pub title: String,
    pub message: String,
    pub pose: ErrorPose,
}

/// The platform shell running the app core.
#[derive(Facet, Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub enum Shell {
    Web,
    Ios,
}

impl Shell {
    /// Whether this is a native app shell rather than the web browser.
    /// iOS is native today; a future Android shell is native too.
    pub fn is_native(self) -> bool {
        !matches!(self, Self::Web)
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
#[repr(C)]
pub enum Status {
    Loading,
    Ready,
    Failed(Problem),
}

/// A navigation a page asked for. A page asks for at most one per event.
pub(crate) enum Navigation {
    Push(Route),
    Replace(Route),
    /// Closes a page that native shells push and the web keeps open.
    Close,
}

pub struct Ctx {
    pub api: Api,
    pub lang: Language,
    pub today: LocalDate,
    pub clock: Clock,
    pub session: Session,
    pub store: Store,
    pub(crate) navigation: Option<Navigation>,
    pub(crate) signed_in: Option<LoginSession>,
    pub(crate) requests: Vec<Cmd<StoreEvent>>,
    /// The shell running this session. It decides what differs on native platforms.
    pub(crate) shell: Shell,
    pub(crate) widget: Option<Widget>,
    /// Said once, on the page a finished form returns to.
    pub(crate) notice: Option<String>,
}

macro_rules! needs {
    ($($name:ident($key:ident: $ty:ty) => $field:ident;)+) => {
        impl Ctx {
            $(pub fn $name(&mut self, $key: $ty) {
                let request = self.store.$field(&self.api, $key);
                self.requests.extend(request);
            })+
        }
    };
}

needs! {
    need_day(key: LocalDate) => days;
    need_goal(key: LocalDate) => goals;
    need_latest(key: LocalDate) => latest;
    need_prefs(key: ()) => prefs;
    need_calendar(key: crate::date::Month) => calendar;
    need_details(key: LocalDate) => details;
    need_log(key: LogId) => logs;
    need_recents(key: (LocalDate, Option<crate::model::MealSlot>)) => recents;
    need_food(key: ProductId) => foods;
    need_custom_foods(key: ()) => custom_foods;
    need_meals(key: ()) => meals;
    need_meal(key: MealId) => meal;
    need_units(key: ()) => units;
    need_nutrients(key: ()) => nutrients;
    need_api_keys(key: ()) => api_keys;
    need_users(key: ()) => users;
    need_user(key: UserId) => user;
    need_chat(key: ()) => chat;
}

impl Ctx {
    pub fn new(api: Api, lang: Language, clock: Clock, today: LocalDate, shell: Shell) -> Self {
        Self {
            api,
            lang,
            today,
            clock,
            session: Session::Loading,
            store: Store::default(),
            navigation: None,
            signed_in: None,
            requests: Vec::new(),
            shell,
            widget: None,
            notice: None,
        }
    }

    /// Whether this session runs in a native app shell rather than the browser.
    pub fn is_native(&self) -> bool {
        self.shell.is_native()
    }

    pub fn t(&self, key: &str) -> String {
        t(self.lang, key)
    }

    pub fn tf(&self, key: &str, args: &[&str]) -> String {
        tf(self.lang, key, args)
    }

    pub fn go(&mut self, route: Route) {
        self.navigation = Some(Navigation::Push(route));
    }

    /// Leaves a finished form, so Back doesn't return to it.
    pub fn replace(&mut self, route: Route) {
        self.navigation = Some(Navigation::Replace(route));
    }

    /// Closes a page that native shells push and the web keeps open.
    pub fn close(&mut self) {
        if self.is_native() {
            self.navigation = Some(Navigation::Close);
        }
    }

    pub(crate) fn take_navigation(&mut self) -> Option<Navigation> {
        self.navigation.take()
    }

    pub fn timezone(&self) -> Option<String> {
        crate::text::non_blank(&self.clock.timezone)
    }

    /// Every failed request passes through here, so an expired session ends in one place.
    pub fn failed(&mut self, error: ApiError) -> String {
        if error.is_unauthorized() && matches!(self.session, Session::SignedIn(_)) {
            self.session = Session::SignedOut(SignedOutReason::Expired);
        }
        error.text(self.lang)
    }

    pub fn failed_create(&mut self, error: ApiError) -> String {
        // The server's own explanation says more than the general warning.
        let explained =
            matches!(&error, ApiError::Status { message, .. } if !message.trim().is_empty());
        if error.may_have_saved() && !explained {
            self.t("LogMaybeSaved")
        } else {
            self.failed(error)
        }
    }

    pub fn problem(&self, error: &ApiError) -> Problem {
        let (pose, title) = match error {
            ApiError::Timeout | ApiError::Network | ApiError::BadUrl => {
                (ErrorPose::Unreachable, "RingoTitleUnreachable")
            }
            ApiError::RateLimited(_) => (ErrorPose::RateLimited, "RingoTitleRateLimited"),
            _ => match error.status() {
                Some(404) => (ErrorPose::NotFound, "RingoTitleNotFound"),
                Some(403) => (ErrorPose::Forbidden, "RingoTitleForbidden"),
                Some(503) => (ErrorPose::Maintenance, "RingoTitleMaintenance"),
                _ => (ErrorPose::ServerError, "RingoTitleServerError"),
            },
        };
        Problem {
            title: self.t(title),
            message: error.text(self.lang),
            pose,
        }
    }

    pub fn status<V>(&self, load: &Load<V>) -> Status {
        match load {
            Load::Loading => Status::Loading,
            Load::Ready(_) => Status::Ready,
            Load::Failed(error) => Status::Failed(self.problem(error)),
        }
    }

    pub fn units(&self) -> Vec<Unit> {
        self.store
            .units
            .get(&())
            .filter(|u| !u.is_empty())
            .cloned()
            .unwrap_or_else(|| {
                vec![Unit {
                    code: "g".into(),
                    name: "Gram".into(),
                    kind: UnitKind::Mass,
                }]
            })
    }
}

pub fn shell<E: Send + 'static>(op: ShellOp) -> Cmd<E> {
    Command::notify_shell(op).build()
}

pub fn ask<E: Send + 'static>(
    op: ShellOp,
    done: impl FnOnce(ShellReply) -> E + Send + 'static,
) -> Cmd<E> {
    Command::request_from_shell(op).then_send(done)
}

pub fn after<E: Send + 'static>(millis: u64, event: impl FnOnce() -> E + Send + 'static) -> Cmd<E> {
    Time::<Effect, E>::notify_after(Duration::from_millis(millis))
        .0
        .then_send(move |_| event())
}
