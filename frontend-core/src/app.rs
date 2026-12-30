use crate::{
    Effect,
    api::{Api, ApiError, Cmd, Reply},
    ctx::{Clock, Ctx, Navigation, Session, Shell, ShellOp, SignedOutReason, shell},
    date::LocalDate,
    i18n::Language,
    model::{BootstrapStatus, LoginSession, Role},
    nutrition::Quantity,
    page::*,
    route::{Access, AdminStatus, Route, Tab, access},
    store::{Store, StoreEvent},
};
use crux_core::{App, Command, render::render};
use facet::Facet;
use serde::{Deserialize, Serialize};

#[derive(Default)]
pub struct CalCo;

#[derive(Default)]
pub struct Model {
    state: AppState,
    next_pane: u32,
    /// Counts sessions, so a reply meant for the previous user is dropped.
    epoch: u32,
}

#[derive(Default)]
enum AppState {
    #[default]
    Starting,
    StartFailed(ApiError),
    Ready(ReadyModel),
}

impl AppState {
    fn error(&self) -> Option<&ApiError> {
        match self {
            Self::Starting => None,
            Self::StartFailed(error) => Some(error),
            Self::Ready(ready) => ready.error.as_ref(),
        }
    }
}

struct ReadyModel {
    ctx: Ctx,
    admin: AdminStatus,
    /// The last route shown, or the route to open when there are no panes.
    /// When `panes` is non-empty it matches the last pane.
    route: Route,
    panes: Vec<Pane>,
    /// The stacks of native tabs that aren't on screen.
    parked: Vec<Vec<Pane>>,
    /// A failure to start or sign out, shown over the current view.
    error: Option<ApiError>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct PaneId(u32);

impl PaneId {
    fn new(raw: u32) -> Self {
        Self(raw)
    }

    fn raw(self) -> u32 {
        self.0
    }
}

struct Pane {
    id: PaneId,
    route: Route,
    page: Page,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
pub struct Start {
    pub api_base: String,
    pub language: Language,
    pub clock: Clock,
    pub path: String,
    /// The shell running the app. A native shell has tabs that keep their own stack, and a
    /// finished form goes back to where it was opened. It also chooses its server when signing
    /// in, and never sets one up.
    pub shell: Shell,
    /// Keep today's totals in the home-screen widget.
    pub widget: bool,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum Event {
    Start(Start),
    /// The address changed: a link, the back button or a swipe.
    Navigated(String),
    /// A native tab was chosen, named by its root's path.
    Select(String),
    /// Opens one of the settings pages chosen by a typed target, not a path.
    OpenSettings(SettingsTarget),
    /// The user went back to this pane.
    Back(u32),
    /// Leaves a server that can't be reached for the sign-in page.
    ChangeServer,
    ClockChanged(Clock),
    Foreground,
    Retry,
    /// The user has read why signing out failed.
    DismissError,
    SetLanguage(Language),
    Logout,
    Page {
        pane: u32,
        event: PageEvent,
    },
    #[serde(skip)]
    #[facet(skip)]
    Answered {
        epoch: u32,
        pane: u32,
        event: PageEvent,
    },
    #[serde(skip)]
    #[facet(skip)]
    Stored(u32, #[facet(opaque)] StoreEvent),
    #[serde(skip)]
    #[facet(skip)]
    Bootstrapped(#[facet(opaque)] Reply<BootstrapStatus>),
    #[serde(skip)]
    #[facet(skip)]
    SessionLoaded(#[facet(opaque)] Reply<LoginSession>),
    #[serde(skip)]
    #[facet(skip)]
    LoggedOut(#[facet(opaque)] Reply<()>),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct ViewModel {
    pub loading: bool,
    pub start_error: Option<crate::ctx::Problem>,
    pub tab: Option<Tab>,
    pub tabs: Vec<TabView>,
    pub user: Option<String>,
    pub username: Option<String>,
    /// The account has a role this app doesn't know, so it can only sign out.
    pub unsupported: bool,
    pub notice: Option<String>,
    /// Oldest first. The last pane is the current page.
    pub panes: Vec<PaneView>,
    /// The pane a wide layout shows beside the current one.
    pub side: Option<u32>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct TabView {
    pub tab: Tab,
    pub label: String,
    pub path: String,
}

#[derive(Facet, Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub enum PaneRole {
    Main,
    Detail,
}

#[derive(Facet, Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub enum BlankPage {
    Library,
    Settings,
    NotFound,
}

#[derive(Facet, Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub enum SettingsTarget {
    Goals,
    MealSlots,
    ApiKeys,
}

impl SettingsTarget {
    pub fn route(self) -> Route {
        match self {
            Self::Goals => Route::Goals {
                date: None,
                calendar: None,
            },
            Self::MealSlots => Route::DiarySettings,
            Self::ApiKeys => Route::ApiKeys,
        }
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct PaneView {
    pub id: u32,
    pub path: String,
    pub title: String,
    /// Leaving loses something the user typed.
    pub dirty: bool,
    pub role: PaneRole,
    pub page: PageView,
}

macro_rules! pages {
    ($($name:ident: $model:ty, $event:ty, $view:ty;)+) => {
        enum Page {
            Blank(BlankPage),
            $($name($model),)+
        }

        #[derive(Facet, Serialize, Deserialize, Clone, Debug)]
        #[repr(C)]
        pub enum PageEvent {
            $($name($event),)+
        }

        #[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
        #[repr(C)]
        #[allow(clippy::large_enum_variant)]
        pub enum PageView {
            Blank(BlankPage),
            $($name($view),)+
        }

        impl Page {
            fn accepts(&self, event: &PageEvent) -> bool {
                $(
                    if matches!(self, Self::$name(_)) {
                        return matches!(event, PageEvent::$name(_));
                    }
                )+
                false
            }
        }
    };
}

pages! {
    SignIn: users::SignIn, users::SignInEvent, users::SignInView;
    Users: (), users::UsersEvent, users::UsersView;
    CreateUser: users::CreateUser, users::CreateUserEvent, users::CreateUserView;
    EditUser: users::EditUser, users::EditUserEvent, users::EditUserView;
    Diary: diary::Model, diary::Event, diary::View;
    Calendar: calendar::Model, calendar::Event, calendar::View;
    Details: details::Model, details::Event, details::View;
    Goals: goals::Model, goals::Event, goals::View;
    MealSlots: settings::Slots, settings::SlotsEvent, settings::SlotsView;
    ApiKeys: settings::Keys, settings::KeysEvent, settings::KeysView;
    NewApiKey: settings::NewKey, settings::NewKeyEvent, settings::NewKeyView;
    LogEntry: log_entry::Model, log_entry::Event, log_entry::View;
    Search: search::Model, search::Event, search::View;
    Food: food::Model, food::Event, food::View;
    FoodEditor: food_editor::Model, food_editor::Event, food_editor::View;
    Library: library::List, library::LibraryListEvent, library::LibraryListView;
    CustomFood: library::Food, library::FoodEvent, library::FoodView;
    Meal: meal::Model, meal::Event, meal::View;
    MealEditor: meal_editor::Model, meal_editor::Event, meal_editor::View;
    Chat: chat::Model, chat::Event, chat::View;
}

impl Page {
    fn open(route: &Route, ctx: &Ctx) -> Self {
        let today = ctx.today;
        // The diary has no future days, whatever the address says.
        let past = |date: Option<LocalDate>| date.unwrap_or(today).min(today);
        match route.clone() {
            Route::Setup => Self::SignIn(users::SignIn::new(true)),
            Route::Login => Self::SignIn(users::SignIn::new(false)),
            Route::Admin => Self::Users(()),
            Route::AdminCreateUser => Self::CreateUser(Default::default()),
            Route::AdminEditUser(id) => Self::EditUser(users::EditUser::new(id)),
            Route::Diary { date, calendar } => Self::Diary(diary::Model::new(past(date), calendar)),
            Route::Calendar(month) if ctx.is_native() => {
                Self::Calendar(calendar::Model::reaching(month, today))
            }
            Route::Calendar(month) => Self::Calendar(calendar::Model::new(month, today)),
            Route::Details(date) => Self::Details(details::Model::new(past(date))),
            Route::Goals { date, calendar } => {
                Self::Goals(goals::Model::new(date, calendar, today))
            }
            Route::DiarySettings => Self::MealSlots(Default::default()),
            Route::ApiKeys => Self::ApiKeys(Default::default()),
            Route::ApiKeyCreate => Self::NewApiKey(Default::default()),
            Route::LogEntry { id, .. } => Self::LogEntry(log_entry::Model::new(id)),
            Route::AdHocLog {
                date,
                slot,
                barcode,
            } => Self::FoodEditor(food_editor::Model::log(
                date.unwrap_or(today),
                slot,
                barcode,
                if ctx.is_native() {
                    Quantity::new("100", "g")
                } else {
                    Quantity::new("1", "serving")
                },
            )),
            Route::Chat => Self::Chat(Default::default()),
            Route::Search { date, slot } => Self::Search(search::Model::new(date, slot, ctx.shell)),
            Route::Food {
                id,
                date,
                slot,
                note,
            } => Self::Food(food::Model::new(id, date, slot, note)),
            Route::CustomFoods => Self::Library(library::List::new(library::Kind::Foods)),
            Route::CustomFoodCreate => Self::FoodEditor(food_editor::Model::create(ctx.shell)),
            Route::CustomFoodEdit(id) => Self::FoodEditor(food_editor::Model::edit(id)),
            Route::CustomFood(id) => Self::CustomFood(library::Food::new(id)),
            Route::Meals => Self::Library(library::List::new(library::Kind::Meals)),
            Route::MealCreate => Self::MealEditor(meal_editor::Model::new(None)),
            Route::MealEdit(id) => Self::MealEditor(meal_editor::Model::new(Some(id))),
            Route::Meal { id, date, slot } => Self::Meal(meal::Model::new(id, date, slot)),
            Route::Library => Self::Blank(BlankPage::Library),
            Route::Settings => Self::Blank(BlankPage::Settings),
            Route::Root | Route::NotFound => Self::Blank(BlankPage::NotFound),
        }
    }

    /// Moves an open page to another date or meal, keeping what the user set up on it.
    fn retarget(&mut self, route: &Route, today: LocalDate) -> bool {
        let past = |date: &Option<LocalDate>| date.unwrap_or(today).min(today);
        match (self, route) {
            (Self::Diary(page), Route::Diary { date, calendar }) => {
                page.retarget(past(date), *calendar)
            }
            (Self::Search(page), Route::Search { date, slot }) => page.retarget(*date, *slot),
            (page @ Self::Details(_), Route::Details(date)) => {
                *page = Self::Details(details::Model::new(past(date)))
            }
            (page @ Self::Calendar(_), Route::Calendar(month)) => {
                *page = Self::Calendar(calendar::Model::new(*month, today))
            }
            (Self::Goals(page), Route::Goals { date, calendar }) => {
                page.retarget(*date, *calendar, today);
            }
            _ => return false,
        }
        true
    }

    fn is_dirty(&self) -> bool {
        match self {
            Self::Goals(page) => page.is_dirty(),
            Self::MealSlots(page) => page.is_dirty(),
            Self::LogEntry(page) => page.is_dirty(),
            Self::FoodEditor(page) => page.is_dirty(),
            Self::MealEditor(page) => page.is_dirty(),
            _ => false,
        }
    }

    /// Returns whether the camera must stop.
    fn leave(&mut self) -> bool {
        match self {
            Self::Search(page) => page.leave(),
            Self::Chat(page) => page.leave(),
            _ => false,
        }
    }

    fn sync(&mut self, ctx: &mut Ctx) -> Cmd<PageEvent> {
        match self {
            Self::Blank(_) | Self::SignIn(_) | Self::CreateUser(_) | Self::NewApiKey(_) => {}
            Self::Users(()) => ctx.need_users(()),
            Self::EditUser(page) => page.sync(ctx),
            Self::Calendar(page) => return page.sync(ctx).map_event(PageEvent::Calendar),
            Self::Details(page) => page.sync(ctx),
            Self::Goals(page) => page.sync(ctx),
            Self::MealSlots(page) => page.sync(ctx),
            Self::ApiKeys(page) => page.sync(ctx),
            Self::Library(page) => page.sync(ctx),
            Self::CustomFood(page) => page.sync(ctx),
            Self::Chat(page) => page.sync(ctx),
            Self::Diary(page) => return page.sync(ctx).map_event(PageEvent::Diary),
            Self::LogEntry(page) => return page.sync(ctx).map_event(PageEvent::LogEntry),
            Self::Search(page) => return page.sync(ctx).map_event(PageEvent::Search),
            Self::Food(page) => return page.sync(ctx).map_event(PageEvent::Food),
            Self::FoodEditor(page) => return page.sync(ctx).map_event(PageEvent::FoodEditor),
            Self::Meal(page) => return page.sync(ctx).map_event(PageEvent::Meal),
            Self::MealEditor(page) => return page.sync(ctx).map_event(PageEvent::MealEditor),
        }
        Cmd::done()
    }

    fn update(&mut self, event: PageEvent, ctx: &mut Ctx) -> Option<Cmd<PageEvent>> {
        if !self.accepts(&event) {
            return None;
        }
        macro_rules! route {
            ($($name:ident),+; $($plain:pat => $act:expr),+) => {
                match (self, event) {
                    $((Self::$name(page), PageEvent::$name(event)) => Some(page.update(event, ctx).map_event(PageEvent::$name)),)+
                    $($plain => { $act; Some(Cmd::done()) })+
                    _ => unreachable!("page accepted only its own event"),
                }
            };
        }
        route!(
            SignIn, CreateUser, EditUser, Diary, Calendar, Details, Goals, MealSlots, ApiKeys, NewApiKey, LogEntry, Search, Food, FoodEditor,
            Library, CustomFood, Meal, MealEditor, Chat;
            (Self::Users(()), PageEvent::Users(event)) => users::update_users(event, ctx)

        )
    }

    fn view(&self, ctx: &Ctx) -> PageView {
        macro_rules! route {
            ($($name:ident),+) => {
                match self {
                    Self::Blank(page) => PageView::Blank(*page),
                    Self::Users(()) => PageView::Users(users::view_users(ctx)),
                    Self::CreateUser(page) => PageView::CreateUser(page.view()),
                    $(Self::$name(page) => PageView::$name(page.view(ctx)),)+
                }
            };
        }
        route!(
            SignIn, EditUser, Diary, Calendar, Details, Goals, MealSlots, ApiKeys, NewApiKey,
            LogEntry, Search, Food, FoodEditor, Library, CustomFood, Meal, MealEditor, Chat
        )
    }
}

impl Pane {
    fn new(id: PaneId, route: Route, ctx: &Ctx) -> Self {
        let page = Page::open(&route, ctx);
        Self { id, route, page }
    }

    fn id(&self) -> PaneId {
        self.id
    }

    fn route(&self) -> &Route {
        &self.route
    }

    fn is_dirty(&self) -> bool {
        self.page.is_dirty()
    }

    fn leave(&mut self) -> bool {
        self.page.leave()
    }

    /// Moves the page and its route together, so they cannot disagree.
    fn retarget(&mut self, route: &Route, today: LocalDate) -> bool {
        if self.page.retarget(route, today) {
            self.route = route.clone();
            true
        } else {
            false
        }
    }

    fn sync(&mut self, ctx: &mut Ctx, epoch: u32) -> Cmd<Event> {
        from_page(epoch, self.id, self.page.sync(ctx))
    }

    fn update(&mut self, event: PageEvent, ctx: &mut Ctx, epoch: u32) -> Option<Cmd<Event>> {
        let command = self.page.update(event, ctx)?;
        Some(from_page(epoch, self.id, command))
    }

    fn view(&self, ctx: &Ctx) -> PageView {
        self.page.view(ctx)
    }

    fn is_diary(&self) -> bool {
        matches!(self.page, Page::Diary(_))
    }

    fn expire_sign_in(&mut self) {
        debug_assert!(matches!(self.page, Page::SignIn(_)));
        self.page = Page::SignIn(users::SignIn::expired());
    }

    fn day_turned(&mut self, from: LocalDate, to: LocalDate) {
        if let Page::Diary(diary) = &mut self.page {
            diary.day_turned(from, to);
        }
    }

    fn retry_search(&mut self, ctx: &mut Ctx, epoch: u32) -> Option<Cmd<Event>> {
        let Page::Search(search) = &mut self.page else {
            return None;
        };
        Some(from_page(
            epoch,
            self.id,
            search.retry(ctx).map_event(PageEvent::Search),
        ))
    }
}

impl ReadyModel {
    fn new(ctx: Ctx, admin: AdminStatus, route: Route) -> Self {
        debug_assert!(matches!(ctx.session, Session::Loading));
        let admin = match admin {
            AdminStatus::Absent => AdminStatus::Unknown,
            other => other,
        };
        Self {
            ctx,
            admin,
            route,
            panes: Vec::new(),
            parked: Vec::new(),
            error: None,
        }
    }

    fn load_session(&mut self) -> Cmd<Event> {
        self.error = None;
        match self.admin {
            AdminStatus::Present => self.ctx.api.session(Event::SessionLoaded),
            AdminStatus::Unknown | AdminStatus::Absent => {
                self.ctx.api.bootstrap_status(Event::Bootstrapped)
            }
        }
    }

    fn session_admin_consistent(&self) -> bool {
        match (&self.ctx.session, self.admin) {
            (Session::Loading, AdminStatus::Unknown | AdminStatus::Present) => true,
            (Session::SignedOut(_), AdminStatus::Absent | AdminStatus::Present) => true,
            (Session::SignedIn(_), AdminStatus::Present) => true,
            _ => false,
        }
    }

    fn reset_session(&mut self, session: Session) {
        self.ctx.session = session;
        self.ctx.store = Store::default();
        self.panes.clear();
        self.parked.clear();
    }

    /// Replaces the session, keeping the admin status compatible with it.
    fn apply_session(&mut self, session: Session) {
        match &session {
            Session::Loading => {
                if self.admin == AdminStatus::Absent {
                    self.admin = AdminStatus::Unknown;
                }
            }
            Session::SignedIn(_) => self.admin = AdminStatus::Present,
            Session::SignedOut(_) => {
                if self.admin == AdminStatus::Unknown {
                    self.admin = AdminStatus::Present;
                }
            }
        }
        self.reset_session(session);
        debug_assert!(self.session_admin_consistent());
    }

    fn apply_bootstrap(&mut self, admin_exists: bool) {
        if admin_exists {
            self.admin = AdminStatus::Present;
        } else {
            self.admin = AdminStatus::Absent;
            self.reset_session(Session::SignedOut(SignedOutReason::User));
        }
        debug_assert!(self.session_admin_consistent());
    }

    fn sign_in(&mut self, session: Session, epoch: &mut u32) {
        self.apply_session(session);
        *epoch += 1;
    }

    fn route_to_panes(&mut self) {
        if let Some(last) = self.panes.last() {
            self.route = last.route().clone();
        }
    }

    fn push(&mut self, route: Route, next_pane: &mut u32) {
        *next_pane += 1;
        let id = PaneId::new(*next_pane);
        let pane = Pane::new(id, route.clone(), &self.ctx);
        self.panes.push(pane);
        self.route = route;
    }

    /// Applies what a page or a reply asked for: a sign-in, an expired session or a new address.
    fn settle(&mut self, next_pane: &mut u32, epoch: &mut u32) -> Cmd<Event> {
        let mut commands: Vec<Cmd<Event>> = Vec::new();
        let native = self.ctx.is_native();
        let navigation = self.ctx.take_navigation();
        if matches!(navigation, Some(Navigation::Close)) && self.panes.len() > 1 {
            self.panes.pop();
            self.route_to_panes();
        }
        if let Some(login) = self.ctx.signed_in.take() {
            self.sign_in(Session::SignedIn(login), epoch);
        } else if self.ctx.session.is_expired() {
            self.sign_in(Session::SignedOut(SignedOutReason::User), epoch);
            commands.push(shell(ShellOp::Navigate {
                path: Route::Login.path(),
                replace: true,
            }));
            commands.push(self.resolve(Route::Login, true, next_pane));
            if let Some(pane) = self.panes.last_mut() {
                pane.expire_sign_in();
            }
        }
        let go = match navigation {
            Some(Navigation::Push(route)) => Some((route, false)),
            Some(Navigation::Replace(route)) => Some((route, true)),
            Some(Navigation::Close) | None => None,
        };
        if let Some((route, replace)) = go.filter(|_| commands.is_empty()) {
            if replace && self.returns_from(&route) {
                self.panes.pop();
                self.route_to_panes();
            } else {
                commands.push(shell(ShellOp::Navigate {
                    path: route.path(),
                    // In a browser, Back returns to the form that was saved.
                    replace: replace && native,
                }));
                commands.push(self.resolve(route, replace, next_pane));
            }
        } else if self.panes.is_empty() {
            let route = self.route.clone();
            commands.push(self.resolve(route, true, next_pane));
        }
        commands.push(self.sync(*epoch));
        Command::all(commands)
    }

    fn resolve(&mut self, route: Route, replace: bool, next_pane: &mut u32) -> Cmd<Event> {
        match access(&self.ctx.session, self.admin, &route) {
            Access::Hold => {
                if self.panes.is_empty() {
                    self.route = route;
                }
                Command::done()
            }
            Access::Render => {
                let scanning = self
                    .panes
                    .last_mut()
                    .filter(|pane| pane.route() != &route)
                    .is_some_and(Pane::leave);
                self.show(route, replace, next_pane);
                if scanning {
                    shell(ShellOp::StopScanner)
                } else {
                    Command::done()
                }
            }
            Access::Redirect(to) => {
                let navigate = shell(ShellOp::Navigate {
                    path: to.path(),
                    replace: true,
                });
                navigate.and(self.resolve(to, true, next_pane))
            }
        }
    }

    /// Going to a page that is already open returns to it, so Back finds it as it was left.
    fn show(&mut self, route: Route, replace: bool, next_pane: &mut u32) {
        let today = self.ctx.today;
        if let Some(index) = self.panes.iter().position(|pane| pane.route() == &route) {
            self.panes.truncate(index + 1);
            self.route = route;
            return;
        }
        if let Some(index) = self
            .panes
            .iter_mut()
            .rposition(|pane| pane.retarget(&route, today))
        {
            self.panes.truncate(index + 1);
            self.route = route;
            return;
        }
        if replace {
            self.panes.pop();
        }
        if self.ctx.is_native() {
            self.push(route, next_pane);
            return;
        }
        if self
            .panes
            .last()
            .is_some_and(|pane| pane.route().tab() != route.tab() || route.is_root())
        {
            self.panes.clear();
        }
        let kept = self
            .panes
            .first()
            .is_some_and(|pane| pane.route().stays_beside());
        if let Some(context) = route.context().filter(|_| !kept) {
            self.push(context, next_pane);
        }
        self.push(route, next_pane);
    }

    /// Forms end at the diary. One opened from another native tab goes back there instead.
    fn returns_from(&self, route: &Route) -> bool {
        self.ctx.is_native()
            && self.panes.len() > 1
            && matches!(route, Route::Diary { .. })
            && !self.panes.iter().any(Pane::is_diary)
    }

    fn select(&mut self, route: Route) -> Cmd<Event> {
        let is_root = |panes: &Vec<Pane>| {
            panes.first().is_some_and(|pane| {
                std::mem::discriminant(pane.route()) == std::mem::discriminant(&route)
            })
        };
        if is_root(&self.panes) || !matches!(self.ctx.session, Session::SignedIn(_)) {
            return Command::done();
        }
        let scanning = self.panes.last_mut().is_some_and(Pane::leave);
        let next = self
            .parked
            .iter()
            .position(is_root)
            .map(|i| self.parked.remove(i));
        let departed = std::mem::replace(&mut self.panes, next.unwrap_or_default());
        if !departed.is_empty() {
            self.parked.push(departed);
        }
        self.route = self.panes.last().map_or(route, |pane| pane.route().clone());
        if scanning {
            shell(ShellOp::StopScanner)
        } else {
            Command::done()
        }
    }

    fn back(&mut self, id: PaneId) -> Cmd<Event> {
        let Some(index) = self.panes.iter().position(|pane| pane.id() == id) else {
            return Command::done();
        };
        let scanning =
            index + 1 < self.panes.len() && self.panes.last_mut().is_some_and(Pane::leave);
        self.panes.truncate(index + 1);
        self.route_to_panes();
        if scanning {
            shell(ShellOp::StopScanner)
        } else {
            Command::done()
        }
    }

    /// Keeps a diary that showed the old today on the new one.
    fn day_turned(&mut self, from: LocalDate, to: LocalDate) {
        for pane in self
            .panes
            .iter_mut()
            .chain(self.parked.iter_mut().flatten())
        {
            pane.day_turned(from, to);
        }
    }

    fn side(&self) -> Option<usize> {
        let ([first, ..], last) = (self.panes.split_last()?.1, self.panes.last()?) else {
            return None;
        };
        (last.route().is_detail() && first.route().stays_beside()).then_some(0)
    }

    fn pane_role(&self, index: usize, side: Option<usize>) -> PaneRole {
        if let Some(side) = side {
            return if index == side {
                PaneRole::Main
            } else {
                PaneRole::Detail
            };
        }
        let detail = self.panes.get(index).is_some_and(|pane| {
            matches!(
                pane.route(),
                Route::Food { .. }
                    | Route::LogEntry { .. }
                    | Route::Meal { .. }
                    | Route::CustomFood(_)
                    | Route::Details(_)
                    | Route::Search { date: Some(_), .. }
            )
        });
        if detail {
            PaneRole::Detail
        } else {
            PaneRole::Main
        }
    }

    /// Loads what the pages on screen lack. Pages underneath catch up when they return.
    fn sync(&mut self, epoch: u32) -> Cmd<Event> {
        let side = self.side();
        let last = self.panes.len().wrapping_sub(1);
        // A native split shows the tab's root beside whatever is open on it.
        let root = self.ctx.is_native().then_some(0);
        let Self { ctx, panes, .. } = self;
        let mut commands: Vec<Cmd<Event>> = Vec::new();
        for (index, pane) in panes.iter_mut().enumerate() {
            if index == last || Some(index) == side || Some(index) == root {
                commands.push(pane.sync(ctx, epoch));
            }
        }
        commands.push(ctx.widget());
        commands.extend(
            ctx.requests
                .drain(..)
                .map(|c| c.map_event(move |e| Event::Stored(epoch, e))),
        );
        Command::all(commands)
    }

    fn retry(&mut self, epoch: u32) -> Cmd<Event> {
        let Self { ctx, panes, .. } = self;
        ctx.store.clear_failed();
        panes
            .last_mut()
            .and_then(|pane| pane.retry_search(ctx, epoch))
            .unwrap_or_else(Command::done)
    }

    fn page(&mut self, id: PaneId, event: PageEvent, epoch: u32) -> Option<Cmd<Event>> {
        if let Some(index) = self.panes.iter().position(|pane| pane.id() == id) {
            let Self { ctx, panes, .. } = self;
            let command = panes[index]
                .update(event, ctx, epoch)
                .unwrap_or_else(Command::done);
            return Some(command);
        }
        let stack_index = self
            .parked
            .iter()
            .position(|stack| stack.iter().any(|pane| pane.id() == id))?;
        let index = self.parked[stack_index]
            .iter()
            .position(|pane| pane.id() == id)?;
        let Self { ctx, parked, .. } = self;
        let stack = &mut parked[stack_index];
        let Some(command) = stack[index].update(event, ctx, epoch) else {
            return Some(Command::done());
        };
        // It may close its own form, but never move the tab the user is on now.
        let navigation = ctx.take_navigation();
        let truncates = matches!(
            navigation,
            Some(Navigation::Replace(_)) | Some(Navigation::Close)
        );
        if truncates && index > 0 {
            stack.truncate(index);
        }
        Some(command)
    }
}

impl Model {
    fn ready_mut(&mut self) -> Option<&mut ReadyModel> {
        match &mut self.state {
            AppState::Ready(ready) => Some(ready),
            _ => None,
        }
    }

    fn load_session(&mut self) -> Cmd<Event> {
        self.ready_mut()
            .map_or_else(Command::done, ReadyModel::load_session)
    }

    fn sign_in(&mut self, session: Session) {
        if let Some(ready) = self.ready_mut() {
            ready.apply_session(session);
        }
        self.epoch += 1;
    }

    fn settle(&mut self) -> Cmd<Event> {
        let Self {
            state,
            next_pane,
            epoch,
            ..
        } = self;
        let AppState::Ready(ready) = state else {
            return Command::done();
        };
        ready.settle(next_pane, epoch)
    }

    fn resolve(&mut self, route: Route, replace: bool) -> Cmd<Event> {
        let Self {
            state, next_pane, ..
        } = self;
        let AppState::Ready(ready) = state else {
            return Command::done();
        };
        ready.resolve(route, replace, next_pane)
    }

    fn select(&mut self, route: Route) -> Cmd<Event> {
        match &mut self.state {
            AppState::Ready(ready) => ready.select(route),
            _ => Command::done(),
        }
    }

    fn back(&mut self, id: PaneId) -> Cmd<Event> {
        match &mut self.state {
            AppState::Ready(ready) => ready.back(id),
            _ => Command::done(),
        }
    }

    fn clock_changed(&mut self, clock: Clock) {
        if let Ok(today) = clock.today.parse()
            && let Some(ready) = self.ready_mut()
        {
            let before = std::mem::replace(&mut ready.ctx.today, today);
            ready.ctx.clock = clock;
            ready.day_turned(before, today);
        }
    }

    fn retry(&mut self) -> Cmd<Event> {
        let epoch = self.epoch;
        match &mut self.state {
            AppState::Ready(ready) => ready.retry(epoch),
            _ => Command::done(),
        }
    }

    fn page(&mut self, id: PaneId, event: PageEvent) -> Option<Cmd<Event>> {
        let epoch = self.epoch;
        match &mut self.state {
            AppState::Ready(ready) => ready.page(id, event, epoch),
            _ => None,
        }
    }

    fn refresh_all(&mut self) {
        if let Some(ready) = self.ready_mut() {
            ready.ctx.store.refresh_all();
        }
    }

    fn clear_error(&mut self) {
        if let Some(ready) = self.ready_mut() {
            ready.error = None;
        } else if matches!(self.state, AppState::StartFailed(_)) {
            self.state = AppState::Starting;
        }
    }

    fn fail_start(&mut self, error: ApiError) {
        if let Some(ready) = self.ready_mut() {
            ready.error = Some(error);
        } else {
            self.state = AppState::StartFailed(error);
        }
    }
}

fn from_page(epoch: u32, pane: PaneId, command: Cmd<PageEvent>) -> Cmd<Event> {
    let pane = pane.raw();
    command.map_event(move |event| Event::Answered { epoch, pane, event })
}

impl App for CalCo {
    type Event = Event;
    type Model = Model;
    type ViewModel = ViewModel;
    type Effect = Effect;

    fn update(&self, event: Event, model: &mut Model) -> Command<Effect, Event> {
        if let Event::Select(_)
        | Event::OpenSettings(_)
        | Event::Back(_)
        | Event::Navigated(_)
        | Event::Page { .. } = &event
            && let Some(ready) = model.ready_mut()
        {
            ready.ctx.notice = None;
        }
        let command = match event {
            Event::Start(start) => {
                let known = Api::new(&start.api_base);
                let native = start.shell.is_native();
                // A native shell may not know its server yet; signing in names one.
                let nowhere = native && known.is_none();
                let api = known.or_else(|| nowhere.then(Api::nowhere));
                let (Some(api), Ok(today)) = (api, start.clock.today.parse()) else {
                    model.fail_start(ApiError::BadUrl);
                    return render();
                };
                let mut ctx = Ctx::new(api, start.language, start.clock, today, start.shell);
                ctx.widget = start.widget.then(Default::default);
                let route = Route::try_parse(&start.path).unwrap_or(Route::NotFound);
                let admin = if native {
                    AdminStatus::Present
                } else {
                    AdminStatus::Unknown
                };
                model.state = AppState::Ready(ReadyModel::new(ctx, admin, route));
                model.epoch += 1;
                if !nowhere {
                    return model.load_session().and(render());
                }
                model.sign_in(Session::SignedOut(SignedOutReason::User));
                Command::done()
            }
            Event::Select(path) => model.select(Route::try_parse(&path).unwrap_or(Route::NotFound)),
            Event::OpenSettings(target) => model.resolve(target.route(), false),
            Event::Back(pane) => model.back(PaneId::new(pane)),
            Event::ChangeServer => {
                model.clear_error();
                model.sign_in(Session::SignedOut(SignedOutReason::User));
                Command::done()
            }
            Event::Bootstrapped(Ok(status)) => {
                let Some(ready) = model.ready_mut() else {
                    return Command::done();
                };
                ready.apply_bootstrap(status.admin_exists);
                if status.admin_exists {
                    return model.load_session().and(render());
                }
                model.epoch += 1;
                Command::done()
            }
            Event::SessionLoaded(Ok(login)) => {
                model.sign_in(Session::SignedIn(login));
                Command::done()
            }
            Event::SessionLoaded(Err(error)) if error.is_unauthorized() => {
                model.sign_in(Session::SignedOut(SignedOutReason::User));
                Command::done()
            }
            Event::Bootstrapped(Err(error)) | Event::SessionLoaded(Err(error)) => {
                model.fail_start(error);
                return render();
            }
            Event::Navigated(path) => {
                model.resolve(Route::try_parse(&path).unwrap_or(Route::NotFound), false)
            }
            Event::ClockChanged(clock) => {
                model.clock_changed(clock);
                Command::done()
            }
            Event::Foreground => {
                model.refresh_all();
                Command::done()
            }
            Event::Retry => {
                if model.state.error().is_some() {
                    if matches!(&model.state, AppState::StartFailed(_)) {
                        return render();
                    }
                    return model.load_session().and(render());
                }
                model.retry()
            }
            Event::DismissError => {
                model.clear_error();
                Command::done()
            }
            Event::SetLanguage(language) => {
                if let Some(ready) = model.ready_mut() {
                    ready.ctx.lang = language;
                }
                shell(ShellOp::SetLanguage(language))
            }
            Event::Logout => match &mut model.state {
                AppState::Ready(ready) => ready.ctx.api.logout(Event::LoggedOut),
                _ => Command::done(),
            },
            Event::LoggedOut(Err(error)) if !error.is_unauthorized() => {
                // Signing out here while the cookie still works would only look signed out.
                model.fail_start(error);
                return render();
            }
            Event::LoggedOut(_) => {
                model.sign_in(Session::SignedOut(SignedOutReason::User));
                if let Some(ready) = model.ready_mut() {
                    ready.ctx.replace(Route::Login);
                }
                Command::done()
            }
            Event::Page { pane, event } => model
                .page(PaneId::new(pane), event)
                .unwrap_or_else(Command::done),
            Event::Answered { epoch, .. } | Event::Stored(epoch, _) if epoch != model.epoch => {
                return Command::done();
            }
            Event::Answered { pane, event, .. } => {
                match model.page(PaneId::new(pane), event) {
                    Some(command) => command,
                    None => {
                        // The page is gone, but its request may have changed something others
                        // show.
                        model.refresh_all();
                        Command::done()
                    }
                }
            }
            Event::Stored(_, event) => {
                if let Some(ready) = model.ready_mut()
                    && let Some(error) = ready.ctx.store.settle(event)
                {
                    ready.ctx.failed(error);
                }
                Command::done()
            }
        };
        command.and(model.settle()).and(render())
    }

    fn view(&self, model: &Model) -> ViewModel {
        let AppState::Ready(ready) = &model.state else {
            return ViewModel {
                loading: true,
                ..ViewModel::default()
            };
        };
        let ctx = &ready.ctx;
        let login = if let Session::SignedIn(login) = &ctx.session {
            Some(login)
        } else {
            None
        };
        let mut tabs = Vec::new();
        if let Some(login) = login {
            let all = [
                (
                    Tab::Diary,
                    "NavDiary",
                    Route::Diary {
                        date: None,
                        calendar: None,
                    },
                ),
                (Tab::Library, "NavLibrary", Route::Library),
                (Tab::Chat, "NavAi", Route::Chat),
                (Tab::Settings, "NavSettings", Route::Settings),
                (Tab::Admin, "NavAdmin", Route::Admin),
            ];
            let allowed = |tab| tab != Tab::Admin || login.identity.role == Role::Admin;
            tabs.extend(all.into_iter().filter(|(tab, ..)| allowed(*tab)).map(
                |(tab, key, route)| TabView {
                    tab,
                    label: ctx.t(key),
                    path: route.path(),
                },
            ));
        }
        let name = |l: &LoginSession| {
            l.profile
                .as_ref()
                .map_or_else(|| l.identity.username.clone(), |p| p.display_name.clone())
        };
        let side = ready.side();
        ViewModel {
            loading: ready.panes.is_empty() && ready.error.is_none(),
            start_error: ready.error.as_ref().map(|e| ctx.problem(e)),
            tab: if ctx.is_native() {
                ready.panes.first()
            } else {
                ready.panes.last()
            }
            .map(|pane| pane.route().tab()),
            tabs,
            user: login.map(name),
            username: login.map(|l| l.identity.username.clone()),
            unsupported: login.is_some_and(|l| l.identity.role == Role::Other),
            notice: ctx.notice.clone(),
            panes: ready
                .panes
                .iter()
                .enumerate()
                .map(|(index, pane)| PaneView {
                    id: pane.id().raw(),
                    path: pane.route().path(),
                    title: ctx.t(pane.route().title_key()),
                    dirty: pane.is_dirty(),
                    role: ready.pane_role(index, side),
                    page: pane.view(ctx),
                })
                .collect(),
            side: side.map(|i| ready.panes[i].id().raw()),
        }
    }
}
