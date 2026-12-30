use crate::{
    Effect,
    api::{Api, Cmd, Reply},
    ctx::{Clock, Ctx, Session, Shell, ShellOp, shell},
    date::LocalDate,
    i18n::Language,
    model::{BootstrapStatus, LoginSession, Role},
    nutrition::Quantity,
    page::*,
    route::{Access, Route, Tab, access},
    store::{Store, StoreEvent},
};
use crux_core::{App, Command, render::render};
use facet::Facet;
use serde::{Deserialize, Serialize};

#[derive(Default)]
pub struct CalCo;

#[derive(Default)]
pub struct Model {
    ctx: Option<Ctx>,
    admin_exists: Option<bool>,
    start_error: Option<crate::api::ApiError>,
    route: Option<Route>,
    panes: Vec<Pane>,
    /// The stacks of native tabs that aren't on screen.
    parked: Vec<Vec<Pane>>,
    next_pane: u32,
    /// Counts sessions, so a reply meant for the previous user is dropped.
    epoch: u32,
}

struct Pane {
    id: u32,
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

    fn update(&mut self, event: PageEvent, ctx: &mut Ctx) -> Cmd<PageEvent> {
        macro_rules! route {
            ($($name:ident),+; $($plain:pat => $act:expr),+) => {
                match (self, event) {
                    $((Self::$name(page), PageEvent::$name(event)) => page.update(event, ctx).map_event(PageEvent::$name),)+
                    $($plain => { $act; Cmd::done() })+
                    _ => Cmd::done(),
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

impl Model {
    fn load_session(&mut self) -> Cmd<Event> {
        let Some(ctx) = &self.ctx else {
            return Command::done();
        };
        self.start_error = None;
        match self.admin_exists {
            Some(true) => ctx.api.session(Event::SessionLoaded),
            _ => ctx.api.bootstrap_status(Event::Bootstrapped),
        }
    }

    fn sign_in(&mut self, session: Session) {
        if let Some(ctx) = &mut self.ctx {
            ctx.session = session;
            ctx.store = Store {
                rereads_days: ctx.is_native(),
                ..Store::default()
            };
            ctx.expired = false;
        }
        self.panes.clear();
        self.parked.clear();
        self.epoch += 1;
    }

    /// Applies what a page or a reply asked for: a sign-in, an expired session or a new address.
    fn settle(&mut self) -> Cmd<Event> {
        let Some(ctx) = &mut self.ctx else {
            return Command::done();
        };
        let mut commands: Vec<Cmd<Event>> = Vec::new();
        let native = ctx.is_native();
        let go = ctx.go.take();
        if std::mem::take(&mut ctx.close) && self.panes.len() > 1 {
            self.panes.pop();
        }
        if let Some(login) = ctx.signed_in.take() {
            self.admin_exists = Some(true);
            self.sign_in(Session::SignedIn(login));
        } else if ctx.expired && matches!(ctx.session, Session::SignedIn(_)) {
            self.sign_in(Session::SignedOut);
            commands.push(shell(ShellOp::Navigate {
                path: Route::Login.path(),
                replace: true,
            }));
            commands.push(self.resolve(Route::Login, true));
            if let Some(pane) = self.panes.last_mut() {
                pane.page = Page::SignIn(users::SignIn::expired());
            }
        }
        if let Some((route, replace)) = go.filter(|_| commands.is_empty()) {
            if replace && self.returns_from(&route) {
                self.panes.pop();
            } else {
                commands.push(shell(ShellOp::Navigate {
                    path: route.path(),
                    // In a browser, Back returns to the form that was saved.
                    replace: replace && native,
                }));
                commands.push(self.resolve(route, replace));
            }
        } else if self.panes.is_empty() {
            let route = self.route.clone().unwrap_or(Route::Root);
            commands.push(self.resolve(route, true));
        }
        commands.push(self.sync());
        Command::all(commands)
    }

    fn resolve(&mut self, route: Route, replace: bool) -> Cmd<Event> {
        self.route = Some(route.clone());
        let Some(ctx) = &self.ctx else {
            return Command::done();
        };
        match access(&ctx.session, self.admin_exists, &route) {
            Access::Hold => Command::done(),
            Access::Render => {
                let leaving = self.panes.last_mut().filter(|p| p.route != route);
                let scanning = leaving.is_some_and(|p| p.page.leave());
                self.show(route, replace);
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
                navigate.and(self.resolve(to, true))
            }
        }
    }

    /// Going to a page that is already open returns to it, so Back finds it as it was left.
    fn show(&mut self, route: Route, replace: bool) {
        let Some(ctx) = &self.ctx else { return };
        let today = ctx.today;
        if let Some(index) = self.panes.iter().position(|p| p.route == route) {
            self.panes.truncate(index + 1);
            return;
        }
        if let Some(index) = self
            .panes
            .iter_mut()
            .rposition(|p| p.page.retarget(&route, today))
        {
            self.panes.truncate(index + 1);
            self.panes[index].route = route;
            return;
        }
        if replace {
            self.panes.pop();
        }
        if ctx.is_native() {
            return self.push(route);
        }
        if self
            .panes
            .last()
            .is_some_and(|p| p.route.tab() != route.tab() || route.is_root())
        {
            self.panes.clear();
        }
        let kept = self.panes.first().is_some_and(|p| p.route.stays_beside());
        if let Some(context) = route.context().filter(|_| !kept) {
            self.push(context);
        }
        self.push(route);
    }

    fn push(&mut self, route: Route) {
        if let Some(ctx) = &self.ctx {
            self.next_pane += 1;
            let page = Page::open(&route, ctx);
            self.panes.push(Pane {
                id: self.next_pane,
                route,
                page,
            });
        }
    }

    /// Forms end at the diary. One opened from another native tab goes back there instead.
    fn returns_from(&self, route: &Route) -> bool {
        self.ctx.as_ref().is_some_and(|c| c.is_native())
            && self.panes.len() > 1
            && matches!(route, Route::Diary { .. })
            && !self.panes.iter().any(|p| matches!(p.page, Page::Diary(_)))
    }

    fn select(&mut self, route: Route) -> Cmd<Event> {
        let is_root = |panes: &Vec<Pane>| {
            panes
                .first()
                .is_some_and(|p| std::mem::discriminant(&p.route) == std::mem::discriminant(&route))
        };
        if is_root(&self.panes)
            || !matches!(
                self.ctx.as_ref().map(|c| &c.session),
                Some(Session::SignedIn(_))
            )
        {
            return Command::done();
        }
        let scanning = self.panes.last_mut().is_some_and(|p| p.page.leave());
        let next = self
            .parked
            .iter()
            .position(is_root)
            .map(|i| self.parked.remove(i));
        let departed = std::mem::replace(&mut self.panes, next.unwrap_or_default());
        if !departed.is_empty() {
            self.parked.push(departed);
        }
        self.route = Some(route);
        if scanning {
            shell(ShellOp::StopScanner)
        } else {
            Command::done()
        }
    }

    fn back(&mut self, id: u32) -> Cmd<Event> {
        let Some(index) = self.panes.iter().position(|p| p.id == id) else {
            return Command::done();
        };
        let scanning =
            index + 1 < self.panes.len() && self.panes.last_mut().is_some_and(|p| p.page.leave());
        self.panes.truncate(index + 1);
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
            if let Page::Diary(diary) = &mut pane.page {
                diary.day_turned(from, to);
            }
        }
    }

    fn side(&self) -> Option<usize> {
        let ([first, ..], last) = (self.panes.split_last()?.1, self.panes.last()?) else {
            return None;
        };
        (last.route.is_detail() && first.route.stays_beside()).then_some(0)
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
                pane.route,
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
    fn sync(&mut self) -> Cmd<Event> {
        let side = self.side();
        let last = self.panes.len().wrapping_sub(1);
        // A native split shows the tab's root beside whatever is open on it.
        let root = self
            .ctx
            .as_ref()
            .is_some_and(|c| c.is_native())
            .then_some(0);
        let epoch = self.epoch;
        let Some(ctx) = &mut self.ctx else {
            return Command::done();
        };
        let mut commands: Vec<Cmd<Event>> = Vec::new();
        for (index, pane) in self.panes.iter_mut().enumerate() {
            if index == last || Some(index) == side || Some(index) == root {
                commands.push(from_page(epoch, pane.id, pane.page.sync(ctx)));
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

    fn page(&mut self, id: u32, event: PageEvent) -> Option<Cmd<Event>> {
        let epoch = self.epoch;
        let ctx = self.ctx.as_mut()?;
        if let Some(pane) = self.panes.iter_mut().find(|p| p.id == id) {
            return Some(from_page(epoch, id, pane.page.update(event, ctx)));
        }
        let stack = self
            .parked
            .iter_mut()
            .find(|panes| panes.iter().any(|p| p.id == id))?;
        let index = stack.iter().position(|p| p.id == id)?;
        let command = from_page(epoch, id, stack[index].page.update(event, ctx));
        // It may close its own form, but never move the tab the user is on now.
        let closes = std::mem::take(&mut ctx.close);
        if (ctx.go.take().is_some_and(|(_, replace)| replace) || closes) && index > 0 {
            stack.truncate(index);
        }
        Some(command)
    }
}

fn from_page(epoch: u32, pane: u32, command: Cmd<PageEvent>) -> Cmd<Event> {
    command.map_event(move |event| Event::Answered { epoch, pane, event })
}

impl App for CalCo {
    type Event = Event;
    type Model = Model;
    type ViewModel = ViewModel;
    type Effect = Effect;

    fn update(&self, event: Event, model: &mut Model) -> Command<Effect, Event> {
        if let (
            Some(ctx),
            Event::Select(_)
            | Event::OpenSettings(_)
            | Event::Back(_)
            | Event::Navigated(_)
            | Event::Page { .. },
        ) = (&mut model.ctx, &event)
        {
            ctx.notice = None;
        }
        let command = match event {
            Event::Start(start) => {
                let known = Api::new(&start.api_base);
                let native = start.shell.is_native();
                // A native shell may not know its server yet; signing in names one.
                let nowhere = native && known.is_none();
                let api = known.or_else(|| nowhere.then(Api::nowhere));
                let (Some(api), Ok(today)) = (api, start.clock.today.parse()) else {
                    model.start_error = Some(crate::api::ApiError::BadUrl);
                    return render();
                };
                let mut ctx = Ctx::new(api, start.language, start.clock, today, start.shell);
                ctx.store.rereads_days = native;
                ctx.widget = start.widget.then(Default::default);
                *model = Model {
                    ctx: Some(ctx),
                    admin_exists: native.then_some(true),
                    route: Some(Route::parse(&start.path)),
                    epoch: model.epoch + 1,
                    next_pane: model.next_pane,
                    ..Model::default()
                };
                if !nowhere {
                    return model.load_session().and(render());
                }
                model.sign_in(Session::SignedOut);
                Command::done()
            }
            Event::Select(path) => model.select(Route::parse(&path)),
            Event::OpenSettings(target) => model.resolve(target.route(), false),
            Event::Back(pane) => model.back(pane),
            Event::ChangeServer => {
                model.start_error = None;
                model.sign_in(Session::SignedOut);
                Command::done()
            }
            Event::Bootstrapped(Ok(status)) => {
                model.admin_exists = Some(status.admin_exists);
                if status.admin_exists {
                    return model.load_session().and(render());
                }
                model.sign_in(Session::SignedOut);
                Command::done()
            }
            Event::SessionLoaded(Ok(login)) => {
                model.sign_in(Session::SignedIn(login));
                Command::done()
            }
            Event::SessionLoaded(Err(error)) if error.is_unauthorized() => {
                model.sign_in(Session::SignedOut);
                Command::done()
            }
            Event::Bootstrapped(Err(error)) | Event::SessionLoaded(Err(error)) => {
                model.start_error = Some(error);
                return render();
            }
            Event::Navigated(path) => model.resolve(Route::parse(&path), false),
            Event::ClockChanged(clock) => {
                if let (Some(ctx), Ok(today)) = (&mut model.ctx, clock.today.parse()) {
                    let before = std::mem::replace(&mut ctx.today, today);
                    ctx.clock = clock;
                    model.day_turned(before, today);
                }
                Command::done()
            }
            Event::Foreground => {
                model.ctx.iter_mut().for_each(|c| c.store.refresh_all());
                Command::done()
            }
            Event::Retry if model.start_error.is_some() => {
                return model.load_session().and(render());
            }
            Event::Retry => {
                let epoch = model.epoch;
                let mut again = Command::done();
                if let Some(ctx) = &mut model.ctx {
                    ctx.store.clear_failed();
                    if let Some(Pane {
                        id,
                        page: Page::Search(search),
                        ..
                    }) = model.panes.last_mut()
                    {
                        again =
                            from_page(epoch, *id, search.retry(ctx).map_event(PageEvent::Search));
                    }
                }
                again
            }
            Event::DismissError => {
                model.start_error = None;
                Command::done()
            }
            Event::SetLanguage(language) => {
                model.ctx.iter_mut().for_each(|c| c.lang = language);
                shell(ShellOp::SetLanguage(language))
            }
            Event::Logout => match &model.ctx {
                Some(ctx) => ctx.api.logout(Event::LoggedOut),
                None => Command::done(),
            },
            Event::LoggedOut(Err(error)) if !error.is_unauthorized() => {
                // Signing out here while the cookie still works would only look signed out.
                model.start_error = Some(error);
                return render();
            }
            Event::LoggedOut(_) => {
                model.sign_in(Session::SignedOut);
                model.ctx.iter_mut().for_each(|c| c.replace(Route::Login));
                Command::done()
            }
            Event::Page { pane, event } => model.page(pane, event).unwrap_or_else(Command::done),
            Event::Answered { epoch, .. } | Event::Stored(epoch, _) if epoch != model.epoch => {
                return Command::done();
            }
            Event::Answered { pane, event, .. } => match model.page(pane, event) {
                Some(command) => command,
                None => {
                    // The page is gone, but its request may have changed something others show.
                    model.ctx.iter_mut().for_each(|c| c.store.refresh_all());
                    Command::done()
                }
            },
            Event::Stored(_, event) => {
                if let Some(ctx) = &mut model.ctx
                    && let Some(error) = ctx.store.settle(event)
                {
                    ctx.failed(error);
                }
                Command::done()
            }
        };
        command.and(model.settle()).and(render())
    }

    fn view(&self, model: &Model) -> ViewModel {
        let Some(ctx) = &model.ctx else {
            return ViewModel {
                loading: true,
                ..ViewModel::default()
            };
        };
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
        let side = model.side();
        ViewModel {
            loading: model.panes.is_empty() && model.start_error.is_none(),
            start_error: model.start_error.as_ref().map(|e| ctx.problem(e)),
            tab: if ctx.is_native() {
                model.panes.first()
            } else {
                model.panes.last()
            }
            .map(|p| p.route.tab()),
            tabs,
            user: login.map(name),
            username: login.map(|l| l.identity.username.clone()),
            unsupported: login.is_some_and(|l| l.identity.role == Role::Other),
            notice: ctx.notice.clone(),
            panes: model
                .panes
                .iter()
                .enumerate()
                .map(|(index, p)| PaneView {
                    id: p.id,
                    path: p.route.path(),
                    title: ctx.t(p.route.title_key()),
                    dirty: p.page.is_dirty(),
                    role: model.pane_role(index, side),
                    page: p.page.view(ctx),
                })
                .collect(),
            side: side.map(|i| model.panes[i].id),
        }
    }
}
