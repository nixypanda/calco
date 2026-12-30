use crate::{
    amount,
    api::{ApiError, Cmd, Reply},
    cache::Load,
    ctx::{Ctx, Problem, Shell, ShellOp, Status, after, shell},
    date::LocalDate,
    form::history,
    item_view::{ResultView, result_view},
    model::*,
    nutrition::Quantity,
    query::{Completion, SearchBox},
    route::Route,
    scanner::{Scanner, ScannerEvent},
    text::{dot_separated, non_blank, unique_by},
};
use facet::Facet;
use serde::{Deserialize, Serialize};

const ADDED_MS: u64 = 500;

#[derive(Facet, Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub enum SearchScope {
    All,
    History,
    MyFoods,
    MyMeals,
    Barcode,
}
pub type Scope = SearchScope;

impl Scope {
    const ALL: [Self; 5] = [
        Self::All,
        Self::History,
        Self::MyFoods,
        Self::MyMeals,
        Self::Barcode,
    ];

    fn code(self) -> &'static str {
        ["all", "history", "my_foods", "my_meals", ""][self as usize]
    }

    fn label_key(self) -> &'static str {
        [
            "FoodSearchScopeAll",
            "FoodSearchScopeHistory",
            "SearchScopeMyFoods",
            "SearchScopeMyMeals",
            "FoodSearchScopeBarcode",
        ][self as usize]
    }

    /// Lists everything before the user types.
    fn is_browsable(self) -> bool {
        matches!(self, Self::MyFoods | Self::MyMeals)
    }
}

#[derive(Clone, Debug, PartialEq)]
enum Results {
    Idle,
    Loading,
    Failed(ApiError),
    Ready {
        items: Vec<SearchItem>,
        next: Option<u32>,
        more: More,
        refreshing: bool,
    },
}

impl Results {
    fn searching(&self) -> bool {
        match self {
            Self::Loading => true,
            Self::Ready { refreshing, .. } => *refreshing,
            Self::Idle | Self::Failed(_) => false,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
enum More {
    Idle,
    Loading,
    Failed(String),
}

#[derive(Debug, Default)]
enum BarcodeState {
    #[default]
    Idle,
    Entered(String),
    LookingUp(String),
    NotFound(String),
    Failed {
        code: String,
        error: ApiError,
    },
}

impl BarcodeState {
    fn code(&self) -> &str {
        match self {
            Self::Idle => "",
            Self::Entered(code)
            | Self::LookingUp(code)
            | Self::NotFound(code)
            | Self::Failed { code, .. } => code,
        }
    }

    fn entered(code: String) -> Self {
        if code.is_empty() {
            Self::Idle
        } else {
            Self::Entered(code)
        }
    }

    fn clear_lookup(&mut self) {
        let code = self.code().to_owned();
        *self = Self::entered(code);
    }

    fn is_looking_up(&self) -> bool {
        matches!(self, Self::LookingUp(_))
    }

    fn not_found(&self) -> bool {
        matches!(self, Self::NotFound(_))
    }

    fn failed(&self) -> Option<&ApiError> {
        match self {
            Self::Failed { error, .. } => Some(error),
            _ => None,
        }
    }
}

#[derive(Debug, Default)]
struct Barcode {
    state: BarcodeState,
    ticket: u32,
}

impl Barcode {
    fn bump_ticket(&mut self) -> u32 {
        self.ticket += 1;
        self.ticket
    }
}

#[derive(Debug, Default)]
enum ScannerMode {
    #[default]
    Closed,
    Inline(Scanner),
    Overlay(Scanner),
}

impl ScannerMode {
    fn scanner(&self) -> Scanner {
        match self {
            Self::Closed => Scanner::Idle,
            Self::Inline(scanner) | Self::Overlay(scanner) => scanner.clone(),
        }
    }

    fn is_overlay(&self) -> bool {
        matches!(self, Self::Overlay(_))
    }

    fn is_scanning(&self) -> bool {
        match self {
            Self::Inline(Scanner::Starting | Scanner::Scanning)
            | Self::Overlay(Scanner::Starting | Scanner::Scanning) => true,
            _ => false,
        }
    }

    fn set_scanner(&mut self, next: Scanner) {
        let current = std::mem::replace(self, Self::Closed);
        *self = match current {
            Self::Closed if matches!(&next, Scanner::Idle) => Self::Closed,
            Self::Closed => Self::Inline(next),
            Self::Inline(_) => Self::Inline(next),
            Self::Overlay(_) => Self::Overlay(next),
        };
    }

    /// Hides the overlay while keeping the scanner state.
    fn hide_overlay(&mut self) {
        let current = std::mem::replace(self, Self::Closed);
        *self = match current {
            Self::Overlay(scanner) => Self::Inline(scanner),
            other => other,
        };
    }

    fn close_overlay(&mut self) {
        if matches!(self, Self::Overlay(_)) {
            *self = Self::Closed;
        }
    }
}

#[derive(Clone, Debug)]
struct ChipKey {
    item: ItemRef,
    quantity: Quantity,
}

/// A chip is identified the way its label is shown: the raw amount still goes to the server.
impl PartialEq for ChipKey {
    fn eq(&self, other: &Self) -> bool {
        self.item == other.item && self.quantity.display() == other.quantity.display()
    }
}

impl Eq for ChipKey {}

#[derive(Debug, Default)]
enum AddState {
    #[default]
    Idle,
    Adding(ChipKey),
    Added(ChipKey),
    Failed(String),
}

#[derive(Debug)]
pub struct Model {
    date: Option<LocalDate>,
    slot: Option<MealSlot>,
    scope: Scope,
    search: SearchBox,
    results: Results,
    barcode: Barcode,
    scanner: ScannerMode,
    add: AddState,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum SearchEvent {
    Query(String),
    Submit,
    Complete(String),
    Scope(Scope),
    LoadMore,
    OpenProduct(String),
    OpenMeal(String),
    QuickAdd {
        key: String,
        quantity: Quantity,
    },
    CreateAdHoc,
    Barcode(String),
    LookUpBarcode,
    /// Opens the scanner over the results, and starts it.
    OpenScanner,
    CloseScanner,
    Scan,
    CancelScan,
    Scanner(ScannerEvent),
    #[serde(skip)]
    #[facet(skip)]
    Elapsed(u32),
    #[serde(skip)]
    #[facet(skip)]
    Suggested(u32, #[facet(opaque)] Reply<Items<CategorySuggestion>>),
    #[serde(skip)]
    #[facet(skip)]
    Found {
        ticket: u32,
        offset: u32,
        #[facet(opaque)]
        reply: Reply<SearchPage>,
    },
    #[serde(skip)]
    #[facet(skip)]
    BarcodeFound(u32, #[facet(opaque)] Reply<BarcodeLookup>),
    #[serde(skip)]
    #[facet(skip)]
    Added(#[facet(opaque)] Reply<FoodLog>),
    #[serde(skip)]
    #[facet(skip)]
    AddedShown,
}
pub type Event = SearchEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct SearchView {
    pub query: String,
    pub prompt: String,
    pub scope: Scope,
    pub scopes: Vec<ScopeView>,
    pub completions: Vec<Completion>,
    pub body: Body,
    pub offers_ad_hoc: bool,
    /// Newer results are on their way while these still show.
    pub searching: bool,
    /// The scanner over the page, on devices that show it there.
    pub overlay: Option<ScannerView>,
    pub add_error: Option<String>,
}
pub type View = SearchView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ScannerView {
    pub code: String,
    pub scanner: Scanner,
    pub looking_up: bool,
    pub not_found: bool,
    pub problem: Option<Problem>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ScopeView {
    pub scope: Scope,
    pub label: String,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
#[repr(C)]
pub enum SearchBody {
    Recents {
        status: Status,
        rows: Vec<RecentView>,
        empty: Option<String>,
    },
    Results {
        status: Status,
        rows: Vec<ResultView>,
        empty: Option<String>,
        has_more: bool,
        loading_more: bool,
        more_error: Option<String>,
    },
    Barcode {
        code: String,
        scanner: Scanner,
        looking_up: bool,
        message: Option<String>,
        not_found: bool,
        problem: Option<Problem>,
    },
}
pub type Body = SearchBody;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct RecentView {
    pub key: String,
    pub name: String,
    pub detail: String,
    pub brand: Option<String>,
    pub quantity: String,
    pub meal_id: Option<String>,
    pub product_id: Option<String>,
    pub chips: Vec<ChipView>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ChipView {
    pub label: String,
    pub quantity: Quantity,
    pub state: ChipState,
}

#[derive(Facet, Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub enum ChipState {
    Ready,
    Adding,
    Added,
    Blocked,
}

fn item_key(item: &LogItem) -> Option<String> {
    item.item_ref().map(|r| match r {
        ItemRef::Product(id) => format!("product:{id}"),
        ItemRef::Meal(id) => format!("meal:{id}"),
    })
}

impl Model {
    pub fn new(date: Option<LocalDate>, slot: Option<MealSlot>, shell: Shell) -> Self {
        Self {
            date,
            slot,
            scope: if shell.is_native() {
                Scope::All
            } else {
                Scope::History
            },
            search: SearchBox::default(),
            results: Results::Idle,
            barcode: Barcode::default(),
            scanner: ScannerMode::Closed,
            add: AddState::Idle,
        }
    }

    pub fn retarget(&mut self, date: Option<LocalDate>, slot: Option<MealSlot>) {
        if (self.date, self.slot) != (date, slot) {
            (self.date, self.slot) = (date, slot);
            self.add = AddState::Idle;
        }
    }

    fn recents_key(&self, ctx: &Ctx) -> (LocalDate, Option<MealSlot>) {
        (self.date.unwrap_or(ctx.today), self.slot)
    }

    pub fn sync(&mut self, ctx: &mut Ctx) -> Cmd<Event> {
        ctx.need_recents(self.recents_key(ctx));
        Cmd::done()
    }

    /// Leaving the page gives up the camera.
    pub fn leave(&mut self) -> bool {
        let scanning = self.scanner.is_scanning();
        self.scanner = ScannerMode::Closed;
        scanning
    }

    pub fn retry(&mut self, ctx: &Ctx) -> Cmd<Event> {
        match self.results {
            Results::Failed(_) => self.search_now(ctx),
            _ => Cmd::done(),
        }
    }

    fn set_query(&mut self, text: String, ctx: &Ctx) -> Cmd<Event> {
        self.search.set(text);
        if self.search.text.trim().is_empty() {
            return self.search_now(ctx);
        }
        if let Results::Ready { refreshing, .. } = &mut self.results {
            *refreshing = true;
        } else {
            self.results = Results::Loading;
        }
        self.search.debounce(Event::Elapsed)
    }

    fn search_now(&mut self, ctx: &Ctx) -> Cmd<Event> {
        self.search.bump_ticket();
        let wanted = self.scope != Scope::Barcode
            && (self.scope.is_browsable() || !self.search.text.trim().is_empty());
        self.results = if wanted {
            Results::Loading
        } else {
            Results::Idle
        };
        if wanted {
            self.request(ctx, 0)
        } else {
            Cmd::done()
        }
    }

    fn request(&self, ctx: &Ctx, offset: u32) -> Cmd<Event> {
        let ticket = self.search.ticket();
        ctx.api.search(
            self.search.text.trim(),
            self.scope.code(),
            offset,
            move |reply| Event::Found {
                ticket,
                offset,
                reply,
            },
        )
    }

    fn look_up(&mut self, ctx: &Ctx) -> Cmd<Event> {
        let ticket = self.barcode.bump_ticket();
        let raw = self.barcode.state.code().to_owned();
        match non_blank(&raw) {
            Some(code) => {
                self.barcode.state = BarcodeState::LookingUp(raw);
                ctx.api
                    .barcode(&code, move |r| Event::BarcodeFound(ticket, r))
            }
            None => {
                self.barcode.state = BarcodeState::entered(raw);
                Cmd::done()
            }
        }
    }

    fn set_scope(&mut self, scope: Scope, ctx: &Ctx) -> Cmd<Event> {
        if scope == self.scope {
            return Cmd::done();
        }
        let leaving_barcode = self.scope == Scope::Barcode;
        self.scope = scope;
        self.barcode.bump_ticket();
        self.barcode.state.clear_lookup();
        let search = self.search_now(ctx);
        if !leaving_barcode {
            return search;
        }
        self.scanner.set_scanner(Scanner::Idle);
        search.and(shell(ShellOp::StopScanner))
    }

    pub fn update(&mut self, event: Event, ctx: &mut Ctx) -> Cmd<Event> {
        match event {
            Event::Query(text) => return self.set_query(text, ctx),
            Event::Complete(completion) => {
                return self.set_query(self.search.completed(&completion), ctx);
            }
            Event::Submit => return self.search_now(ctx),
            Event::Elapsed(ticket) if ticket == self.search.ticket() => {
                return self
                    .request(ctx, 0)
                    .and(self.search.suggest(ctx, Event::Suggested));
            }
            Event::Elapsed(_) => {}
            Event::Suggested(ticket, reply) => self.search.suggested(ctx, ticket, reply),
            Event::Scope(scope) => return self.set_scope(scope, ctx),
            Event::Found { ticket, .. } if ticket != self.search.ticket() => {}
            Event::Found {
                offset: 0, reply, ..
            } => {
                self.results = match reply {
                    Ok(page) => Results::Ready {
                        items: unique_by(page.items, SearchItem::item_ref),
                        next: page.next_offset,
                        more: More::Idle,
                        refreshing: false,
                    },
                    Err(error) => {
                        ctx.failed(error.clone());
                        Results::Failed(error)
                    }
                }
            }
            Event::Found { reply, .. } => {
                if let Results::Ready {
                    items, next, more, ..
                } = &mut self.results
                {
                    match reply {
                        Ok(page) => {
                            *next = page.next_offset.filter(|_| !page.items.is_empty());
                            *items = unique_by(
                                std::mem::take(items).into_iter().chain(page.items),
                                SearchItem::item_ref,
                            );
                            *more = More::Idle;
                        }
                        Err(error) => *more = More::Failed(ctx.failed(error)),
                    }
                }
            }
            Event::LoadMore => {
                if let Results::Ready {
                    next: Some(offset),
                    more,
                    ..
                } = &mut self.results
                    && *more != More::Loading
                {
                    *more = More::Loading;
                    let offset = *offset;
                    return self.request(ctx, offset);
                }
            }
            Event::OpenProduct(id) => ctx.go(Route::Food {
                id: id.into(),
                date: self.date,
                slot: self.slot,
                note: None,
            }),
            Event::OpenMeal(id) => ctx.go(Route::Meal {
                id: id.into(),
                date: Some(self.date.unwrap_or(ctx.today)),
                slot: self.slot,
            }),
            Event::CreateAdHoc => {
                let barcode = non_blank(self.barcode.state.code())
                    .filter(|_| self.scanner.is_overlay() || self.scope == Scope::Barcode);
                self.scanner.hide_overlay();
                ctx.go(Route::AdHocLog {
                    date: self.date,
                    slot: self.slot,
                    barcode,
                });
            }
            Event::QuickAdd { key, quantity } => return self.quick_add(key, quantity, ctx),
            Event::Added(reply) => {
                let pending = std::mem::replace(&mut self.add, AddState::Idle);
                let key = match pending {
                    AddState::Adding(key) => Some(key),
                    AddState::Failed(message) => {
                        self.add = AddState::Failed(message);
                        None
                    }
                    AddState::Idle | AddState::Added(_) => None,
                };
                match reply {
                    Ok(log) => {
                        let native = ctx.is_native();
                        ctx.store.log_saved(&log, native);
                        if let Some(key) = key {
                            self.add = AddState::Added(key);
                        }
                        return after(ADDED_MS, || Event::AddedShown);
                    }
                    Err(error) => self.add = AddState::Failed(ctx.failed_create(error)),
                }
            }
            Event::AddedShown => {
                if matches!(self.add, AddState::Added(_)) {
                    self.add = AddState::Idle;
                }
            }
            Event::Barcode(code) => self.barcode.state = BarcodeState::entered(code),
            Event::LookUpBarcode => return self.look_up(ctx),
            Event::Scan => {
                if matches!(self.scanner.scanner(), Scanner::Idle | Scanner::Failed(_)) {
                    self.scanner.set_scanner(Scanner::Starting);
                    self.barcode.bump_ticket();
                    self.barcode.state.clear_lookup();
                    return shell(ShellOp::StartScanner);
                }
            }
            Event::OpenScanner => {
                self.barcode.state = BarcodeState::Idle;
                self.scanner = ScannerMode::Overlay(Scanner::Idle);
                return self.update(Event::Scan, ctx);
            }
            Event::CloseScanner => {
                self.scanner.close_overlay();
                self.barcode.bump_ticket();
                self.barcode.state.clear_lookup();
                return self.update(Event::CancelScan, ctx);
            }
            Event::CancelScan => {
                self.scanner.set_scanner(Scanner::Idle);
                return shell(ShellOp::StopScanner);
            }
            Event::Scanner(event) => return self.scanned(event, ctx),
            Event::BarcodeFound(ticket, reply) if ticket == self.barcode.ticket => match reply {
                Ok(found) => {
                    self.barcode.state.clear_lookup();
                    self.scanner.hide_overlay();
                    ctx.go(Route::Food {
                        id: found.product.id.clone(),
                        date: self.date,
                        slot: self.slot,
                        note: found.lookup.note,
                    });
                    ctx.store
                        .foods
                        .put(&found.product.id.clone(), found.product);
                }
                Err(error) => {
                    let code = self.barcode.state.code().to_owned();
                    let status = error.status();
                    ctx.failed(error.clone());
                    self.barcode.state = if status == Some(404) {
                        BarcodeState::NotFound(code)
                    } else {
                        BarcodeState::Failed { code, error }
                    };
                }
            },
            Event::BarcodeFound(..) => {}
        }
        Cmd::done()
    }

    fn scanned(&mut self, event: ScannerEvent, ctx: &Ctx) -> Cmd<Event> {
        match event {
            ScannerEvent::Started => self.scanner.set_scanner(Scanner::Scanning),
            ScannerEvent::Stopped => self.scanner.set_scanner(Scanner::Idle),
            ScannerEvent::Failed(message) => {
                self.scanner.set_scanner(Scanner::Failed(
                    message.unwrap_or_else(|| ctx.t("FoodSearchErrorScannerStart")),
                ));
            }
            ScannerEvent::Detected(code) => {
                let Some(code) = non_blank(&code) else {
                    return Cmd::done();
                };
                self.barcode.state = BarcodeState::entered(code);
                self.scanner.set_scanner(Scanner::Idle);
                return self.look_up(ctx);
            }
        }
        Cmd::done()
    }

    fn quick_add(&mut self, key: String, quantity: Quantity, ctx: &Ctx) -> Cmd<Event> {
        let recents = ctx.store.recents.get(&self.recents_key(ctx));
        let item =
            recents.and_then(|r| r.iter().find(|r| item_key(&r.item).as_ref() == Some(&key)));
        let Some(item) = item
            .and_then(|r| r.item.item_ref())
            .filter(|_| !matches!(self.add, AddState::Adding(_)))
        else {
            return Cmd::done();
        };
        self.add = AddState::Adding(ChipKey {
            item: item.clone(),
            quantity: quantity.clone(),
        });
        let log = NewLog {
            log_date: self.date.unwrap_or(ctx.today),
            device_timezone: ctx.timezone(),
            meal_slot: self.slot,
            item,
            quantity,
            notes: None,
        };
        ctx.api.create_log(&log, Event::Added)
    }

    pub fn view(&self, ctx: &Ctx) -> View {
        let body = self.body(ctx);
        let prompt = match self.scope {
            Scope::History => "FoodSearchPromptHistory",
            Scope::MyFoods => "FoodSearchPromptCustom",
            Scope::Barcode => "FoodSearchEnterBarcode",
            _ => "FoodSearchPromptAll",
        };
        let not_found = self.barcode.state.not_found();
        View {
            query: self.search.text.clone(),
            prompt: ctx.t(prompt),
            scope: self.scope,
            scopes: Scope::ALL
                .map(|scope| ScopeView {
                    scope,
                    label: ctx.t(scope.label_key()),
                })
                .into(),
            completions: self.search.completions(),
            offers_ad_hoc: self.scope != Scope::Barcode || not_found,
            body,
            searching: self.results.searching(),
            overlay: self.scanner.is_overlay().then(|| ScannerView {
                code: self.barcode.state.code().to_owned(),
                scanner: self.scanner.scanner(),
                looking_up: self.barcode.state.is_looking_up(),
                not_found,
                problem: self.barcode.state.failed().map(|e| ctx.problem(e)),
            }),
            add_error: match &self.add {
                AddState::Failed(message) => Some(message.clone()),
                _ => None,
            },
        }
    }

    fn body(&self, ctx: &Ctx) -> Body {
        let none = |rows: usize, key| (rows == 0).then(|| ctx.t(key));
        if self.scope == Scope::Barcode {
            let message = match &self.barcode.state {
                BarcodeState::NotFound(_) => Some(ctx.t("FoodSearchBarcodeNotFound")),
                BarcodeState::Failed { error, .. } => Some(error.text(ctx.lang)),
                BarcodeState::Idle | BarcodeState::Entered(_) | BarcodeState::LookingUp(_) => None,
            };
            return Body::Barcode {
                not_found: self.barcode.state.not_found(),
                problem: self.barcode.state.failed().map(|e| ctx.problem(e)),
                code: self.barcode.state.code().to_owned(),
                scanner: self.scanner.scanner(),
                looking_up: self.barcode.state.is_looking_up(),
                message,
            };
        }
        match &self.results {
            Results::Idle => {
                let load = ctx.store.recents.load(&self.recents_key(ctx));
                let rows: Vec<RecentView> = if let Load::Ready(items) = load {
                    items.iter().filter_map(|i| self.recent(ctx, i)).collect()
                } else {
                    Vec::new()
                };
                let status = ctx.status(&load);
                Body::Recents {
                    empty: none(rows.len(), "FoodSearchNoRecents")
                        .filter(|_| status == Status::Ready),
                    status,
                    rows,
                }
            }
            Results::Ready {
                items, next, more, ..
            } => Body::Results {
                status: Status::Ready,
                rows: items.iter().map(|i| result_view(ctx, i)).collect(),
                empty: none(
                    items.len(),
                    if self.scope == Scope::History {
                        "FoodSearchNoLoggedFoods"
                    } else {
                        "FoodSearchNoFoods"
                    },
                ),
                has_more: next.is_some(),
                loading_more: *more == More::Loading,
                more_error: if let More::Failed(message) = more {
                    Some(message.clone())
                } else {
                    None
                },
            },
            other => Body::Results {
                status: if let Results::Failed(e) = other {
                    Status::Failed(ctx.problem(e))
                } else {
                    Status::Loading
                },
                rows: Vec::new(),
                empty: None,
                has_more: false,
                loading_more: false,
                more_error: None,
            },
        }
    }

    fn recent(&self, ctx: &Ctx, recent: &RecentItem) -> Option<RecentView> {
        let key = item_key(&recent.item)?;
        let item = recent.item.item_ref()?;
        let chips = history(recent)
            .into_iter()
            .map(|quantity| {
                let id = ChipKey {
                    item: item.clone(),
                    quantity: quantity.clone(),
                };
                let state = match &self.add {
                    AddState::Adding(pending) if pending == &id => ChipState::Adding,
                    AddState::Adding(_) => ChipState::Blocked,
                    AddState::Added(done) if done == &id => ChipState::Added,
                    _ => ChipState::Ready,
                };
                ChipView {
                    label: quantity.display(),
                    quantity,
                    state,
                }
            })
            .collect();
        let kcal = recent
            .nutrition_summary
            .energy_kcal
            .as_deref()
            .map(|k| ctx.tf("DiaryKcal", &[&amount::trimmed_text(k, 0)]));
        let (product_id, meal_id) = match item {
            ItemRef::Product(id) => (Some(id.to_string()), None),
            ItemRef::Meal(id) => (None, Some(id.to_string())),
        };
        Some(RecentView {
            key,
            name: recent.item.name().into(),
            detail: dot_separated([recent.item.brand(), kcal]),
            brand: recent.item.brand(),
            quantity: recent.quantity.display(),
            product_id,
            meal_id,
            chips,
        })
    }
}
