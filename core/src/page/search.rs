use super::log_form::history;
use crate::{
    amount,
    api::{Cmd, Reply},
    cache::Load,
    ctx::{Ctx, Problem, ShellOp, Status, after, shell},
    date::LocalDate,
    model::*,
    nutrition::{Macro, Quantity, Summary, Totals},
    query::{Completion, SearchBox},
    route::Route,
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

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
#[repr(C)]
pub enum BarcodeScanner {
    Idle,
    Starting,
    Scanning,
    Failed(String),
}

/// Swift's Foundation already has a `Scanner`.
pub type Scanner = BarcodeScanner;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
#[repr(C)]
pub enum ScannerEvent {
    Started,
    Stopped,
    Detected(String),
    Failed(Option<String>),
}

#[derive(Clone, Debug, PartialEq)]
enum Results {
    Idle,
    Loading,
    Failed(crate::api::ApiError),
    Ready {
        items: Vec<SearchItem>,
        next: Option<u32>,
        more: More,
    },
}

#[derive(Clone, Debug, PartialEq)]
enum More {
    Idle,
    Loading,
    Failed(String),
}

#[derive(Debug)]
pub struct Model {
    date: Option<LocalDate>,
    slot: Option<MealSlot>,
    scope: Scope,
    search: SearchBox,
    results: Results,
    barcode: String,
    barcode_ticket: u32,
    lookup: Option<Reply<()>>,
    looking_up: bool,
    scanner: Scanner,
    overlay: bool,
    searching: bool,
    adding: Option<String>,
    added: Option<String>,
    add_error: Option<String>,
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

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ResultView {
    pub id: String,
    pub is_meal: bool,
    pub name: String,
    pub detail: String,
    pub brand: Option<String>,
    pub categories: Option<String>,
    pub tags: Vec<String>,
    pub barcode: Option<String>,
    pub ingredients: Option<String>,
    pub last_quantity: Option<String>,
    pub kcal: Option<String>,
    pub dominant: Option<Macro>,
}

fn item_key(item: &LogItem) -> Option<String> {
    item.item_ref().map(|r| match r {
        ItemRef::Product(id) => format!("product:{id}"),
        ItemRef::Meal(id) => format!("meal:{id}"),
    })
}

impl Model {
    pub fn new(date: Option<LocalDate>, slot: Option<MealSlot>, native: bool) -> Self {
        Self {
            date,
            slot,
            scope: if native { Scope::All } else { Scope::History },
            search: SearchBox::default(),
            results: Results::Idle,
            barcode: String::new(),
            barcode_ticket: 0,
            lookup: None,
            looking_up: false,
            scanner: Scanner::Idle,
            overlay: false,
            searching: false,
            adding: None,
            added: None,
            add_error: None,
        }
    }

    pub fn retarget(&mut self, date: Option<LocalDate>, slot: Option<MealSlot>) {
        if (self.date, self.slot) != (date, slot) {
            (
                self.date,
                self.slot,
                self.adding,
                self.added,
                self.add_error,
            ) = (date, slot, None, None, None);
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
        let scanning = matches!(self.scanner, Scanner::Starting | Scanner::Scanning);
        (self.scanner, self.overlay) = (Scanner::Idle, false);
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
        self.searching = true;
        if !matches!(self.results, Results::Ready { .. }) {
            self.results = Results::Loading;
        }
        self.search.debounce(Event::Elapsed)
    }

    fn search_now(&mut self, ctx: &Ctx) -> Cmd<Event> {
        self.search.ticket += 1;
        let wanted = self.scope != Scope::Barcode
            && (self.scope.is_browsable() || !self.search.text.trim().is_empty());
        self.searching = wanted;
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
        let ticket = self.search.ticket;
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
        self.barcode_ticket += 1;
        self.lookup = None;
        let ticket = self.barcode_ticket;
        match non_blank(&self.barcode) {
            Some(code) => {
                self.looking_up = true;
                ctx.api
                    .barcode(&code, move |r| Event::BarcodeFound(ticket, r))
            }
            None => Cmd::done(),
        }
    }

    fn set_scope(&mut self, scope: Scope, ctx: &Ctx) -> Cmd<Event> {
        if scope == self.scope {
            return Cmd::done();
        }
        let leaving_barcode = self.scope == Scope::Barcode;
        self.scope = scope;
        self.barcode_ticket += 1;
        (self.lookup, self.looking_up) = (None, false);
        let search = self.search_now(ctx);
        if !leaving_barcode {
            return search;
        }
        self.scanner = Scanner::Idle;
        search.and(shell(ShellOp::StopScanner))
    }

    pub fn update(&mut self, event: Event, ctx: &mut Ctx) -> Cmd<Event> {
        match event {
            Event::Query(text) => return self.set_query(text, ctx),
            Event::Complete(completion) => {
                return self.set_query(self.search.completed(&completion), ctx);
            }
            Event::Submit => return self.search_now(ctx),
            Event::Elapsed(ticket) if ticket == self.search.ticket => {
                return self
                    .request(ctx, 0)
                    .and(self.search.suggest(ctx, Event::Suggested));
            }
            Event::Elapsed(_) => {}
            Event::Suggested(ticket, reply) => self.search.suggested(ctx, ticket, reply),
            Event::Scope(scope) => return self.set_scope(scope, ctx),
            Event::Found { ticket, .. } if ticket != self.search.ticket => {}
            Event::Found {
                offset: 0, reply, ..
            } => {
                self.searching = false;
                self.results = match reply {
                    Ok(page) => Results::Ready {
                        items: unique_by(page.items, SearchItem::item_ref),
                        next: page.next_offset,
                        more: More::Idle,
                    },
                    Err(error) => {
                        ctx.failed(error.clone());
                        Results::Failed(error)
                    }
                }
            }
            Event::Found { reply, .. } => {
                if let Results::Ready { items, next, more } = &mut self.results {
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
                id,
                date: self.date,
                slot: self.slot,
                note: None,
            }),
            Event::OpenMeal(id) => ctx.go(Route::Meal {
                id,
                date: Some(self.date.unwrap_or(ctx.today)),
                slot: self.slot,
            }),
            Event::CreateAdHoc => {
                let barcode = non_blank(&self.barcode)
                    .filter(|_| self.overlay || self.scope == Scope::Barcode);
                self.overlay = false;
                ctx.go(Route::AdHocLog {
                    date: self.date,
                    slot: self.slot,
                    barcode,
                });
            }
            Event::QuickAdd { key, quantity } => return self.quick_add(key, quantity, ctx),
            Event::Added(reply) => {
                let key = self.adding.take();
                match reply {
                    Ok(log) => {
                        ctx.store.log_saved(&log);
                        self.added = key;
                        return after(ADDED_MS, || Event::AddedShown);
                    }
                    Err(error) => self.add_error = Some(ctx.failed_create(error)),
                }
            }
            Event::AddedShown => self.added = None,
            Event::Barcode(code) => (self.barcode, self.lookup) = (code, None),
            Event::LookUpBarcode => return self.look_up(ctx),
            Event::Scan => {
                if matches!(self.scanner, Scanner::Idle | Scanner::Failed(_)) {
                    self.scanner = Scanner::Starting;
                    self.barcode_ticket += 1;
                    (self.lookup, self.looking_up) = (None, false);
                    return shell(ShellOp::StartScanner);
                }
            }
            Event::OpenScanner => {
                (self.overlay, self.barcode, self.scanner) = (true, String::new(), Scanner::Idle);
                return self.update(Event::Scan, ctx);
            }
            Event::CloseScanner => {
                self.overlay = false;
                self.barcode_ticket += 1;
                (self.lookup, self.looking_up) = (None, false);
                return self.update(Event::CancelScan, ctx);
            }
            Event::CancelScan => {
                self.scanner = Scanner::Idle;
                return shell(ShellOp::StopScanner);
            }
            Event::Scanner(event) => return self.scanned(event, ctx),
            Event::BarcodeFound(ticket, reply) if ticket == self.barcode_ticket => {
                self.looking_up = false;
                match reply {
                    Ok(found) => {
                        self.overlay = false;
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
                        ctx.failed(error.clone());
                        self.lookup = Some(Err(error));
                    }
                }
            }
            Event::BarcodeFound(..) => {}
        }
        Cmd::done()
    }

    fn scanned(&mut self, event: ScannerEvent, ctx: &Ctx) -> Cmd<Event> {
        self.scanner = match event {
            ScannerEvent::Started => Scanner::Scanning,
            ScannerEvent::Stopped => Scanner::Idle,
            ScannerEvent::Failed(message) => {
                Scanner::Failed(message.unwrap_or_else(|| ctx.t("FoodSearchErrorScannerStart")))
            }
            ScannerEvent::Detected(code) => {
                let Some(code) = non_blank(&code) else {
                    return Cmd::done();
                };
                (self.barcode, self.scanner) = (code, Scanner::Idle);
                return self.look_up(ctx);
            }
        };
        Cmd::done()
    }

    fn quick_add(&mut self, key: String, quantity: Quantity, ctx: &Ctx) -> Cmd<Event> {
        let recents = ctx.store.recents.get(&self.recents_key(ctx));
        let item =
            recents.and_then(|r| r.iter().find(|r| item_key(&r.item).as_ref() == Some(&key)));
        let Some(item) = item
            .and_then(|r| r.item.item_ref())
            .filter(|_| self.adding.is_none())
        else {
            return Cmd::done();
        };
        self.add_error = None;
        self.adding = Some(format!("{key}:{}", quantity.display()));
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
        let not_found = matches!(&self.lookup, Some(Err(e)) if e.status() == Some(404));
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
            searching: self.searching,
            overlay: self.overlay.then(|| ScannerView {
                code: self.barcode.clone(),
                scanner: self.scanner.clone(),
                looking_up: self.looking_up,
                not_found,
                problem: match &self.lookup {
                    Some(Err(e)) if !not_found => Some(ctx.problem(e)),
                    _ => None,
                },
            }),
            add_error: self.add_error.clone(),
        }
    }

    fn body(&self, ctx: &Ctx) -> Body {
        let none = |rows: usize, key| (rows == 0).then(|| ctx.t(key));
        if self.scope == Scope::Barcode {
            let message = match &self.lookup {
                Some(Err(e)) if e.status() == Some(404) => Some(ctx.t("FoodSearchBarcodeNotFound")),
                Some(Err(e)) => Some(e.text(ctx.lang)),
                _ => None,
            };
            let not_found = matches!(&self.lookup, Some(Err(e)) if e.status() == Some(404));
            return Body::Barcode {
                not_found,
                problem: match &self.lookup {
                    Some(Err(e)) if !not_found => Some(ctx.problem(e)),
                    _ => None,
                },
                code: self.barcode.clone(),
                scanner: self.scanner.clone(),
                looking_up: self.looking_up,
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
            Results::Ready { items, next, more } => Body::Results {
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
        let chips = history(recent)
            .into_iter()
            .map(|quantity| {
                let id = Some(format!("{key}:{}", quantity.display()));
                let state = match () {
                    _ if self.adding == id => ChipState::Adding,
                    _ if self.adding.is_some() => ChipState::Blocked,
                    _ if self.added == id => ChipState::Added,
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
        let (product_id, meal_id) = match recent.item.item_ref()? {
            ItemRef::Product(id) => (Some(id), None),
            ItemRef::Meal(id) => (None, Some(id)),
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

pub fn result_view(ctx: &Ctx, item: &SearchItem) -> ResultView {
    let per_100g = |s: &Summary| {
        s.energy_kcal
            .as_deref()
            .map(|k| ctx.tf("SearchKcalPer100g", &[&amount::trimmed_text(k, 0)]))
    };
    let used = |last: &Option<LastUsed>| last.as_ref().map(|l| l.quantity.display());
    match item {
        SearchItem::Product { product, last_used } => ResultView {
            id: product.id.clone(),
            is_meal: false,
            name: product.name.clone(),
            detail: dot_separated([
                product.brand.clone(),
                non_blank(&product.categories.join(", ")),
                used(last_used),
            ]),
            brand: product.brand.as_deref().and_then(non_blank),
            categories: non_blank(&product.categories.join(", ")),
            tags: product.categories.clone(),
            barcode: product.barcode.clone(),
            ingredients: None,
            last_quantity: used(last_used),
            kcal: per_100g(&product.nutrition_summary.per_100g),
            dominant: Totals::of_summary(&product.nutrition_summary.per_100g).dominant(),
        },
        SearchItem::Meal { meal, last_used } => ResultView {
            id: meal.id.clone(),
            is_meal: true,
            name: meal.name.clone(),
            detail: dot_separated([
                Some(ctx.tf("MealComponentsCount", &[&meal.component_count.to_string()])),
                used(last_used),
            ]),
            brand: None,
            categories: None,
            tags: Vec::new(),
            barcode: None,
            ingredients: Some(ctx.tf("MealComponentsCount", &[&meal.component_count.to_string()])),
            last_quantity: used(last_used),
            kcal: meal
                .nutrition_summary
                .as_ref()
                .and_then(|s| s.energy_kcal.as_deref())
                .map(|k| ctx.tf("DiaryKcal", &[&amount::trimmed_text(k, 0)])),
            dominant: meal
                .nutrition_summary
                .as_ref()
                .and_then(|s| Totals::of_summary(s).dominant()),
        },
    }
}
