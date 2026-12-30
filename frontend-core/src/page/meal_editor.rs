use crate::{
    amount::{self, MAX_QUANTITY},
    api::{Cmd, Reply},
    cache::Load,
    ctx::{Ctx, Status, after},
    form::{UnitView, amount_error, unit_choices},
    item_view::{ResultView, result_view},
    meal_support::{component_name, find, need},
    model::*,
    nutrition::{self, Quantity},
    nutrition_view::{NutritionView, Preview, nutrition_view, summary_view},
    query::{Completion, DEBOUNCE_MS, SearchBox},
    route::Route,
    text::non_blank,
};
use facet::Facet;
use serde::{Deserialize, Serialize};

const MIN_QUERY: usize = 2;

#[derive(Debug)]
pub struct Model {
    mode: Mode,
    name: String,
    notes: String,
    total: Quantity,
    rows: Vec<Row>,
    next_key: u32,
    dirty: bool,
    busy: bool,
    error: Option<String>,
    conflict: bool,
    /// The saved recipe per 100 g, which only the web shows.
    preview: Preview,
    preview_ticket: u32,
}

#[derive(Debug)]
enum Mode {
    Create,
    Loading(MealId),
    Edit { id: MealId, updated_at: String },
}

impl Mode {
    fn id(&self) -> Option<&MealId> {
        match self {
            Self::Create => None,
            Self::Loading(id) | Self::Edit { id, .. } => Some(id),
        }
    }

    fn loaded(&self) -> bool {
        !matches!(self, Self::Loading(_))
    }
}

#[derive(Debug)]
struct Row {
    key: u32,
    item: Option<(ItemRef, String)>,
    quantity: Quantity,
    search: SearchBox,
    search_state: SearchState,
}

#[derive(Debug)]
enum SearchState {
    Idle { ticket: u32 },
    Debouncing { ticket: u32 },
    Searching { ticket: u32 },
    Results { ticket: u32, items: Vec<SearchItem> },
    Failed { ticket: u32, message: String },
}

impl Default for SearchState {
    fn default() -> Self {
        Self::Idle { ticket: 0 }
    }
}

impl SearchState {
    fn ticket(&self) -> u32 {
        match self {
            Self::Idle { ticket }
            | Self::Debouncing { ticket }
            | Self::Searching { ticket }
            | Self::Results { ticket, .. }
            | Self::Failed { ticket, .. } => *ticket,
        }
    }

    fn begin(&mut self, wanted: bool) -> u32 {
        let ticket = self.ticket() + 1;
        *self = if wanted {
            Self::Debouncing { ticket }
        } else {
            Self::Idle { ticket }
        };
        ticket
    }

    fn reset(&mut self) {
        let ticket = self.ticket() + 1;
        *self = Self::Idle { ticket };
    }

    fn start(&mut self, ticket: u32) -> bool {
        if matches!(self, Self::Debouncing { ticket: current } if *current == ticket) {
            *self = Self::Searching { ticket };
            true
        } else {
            false
        }
    }

    fn is_searching(&self) -> bool {
        matches!(self, Self::Debouncing { .. } | Self::Searching { .. })
    }

    fn results(&self) -> &[SearchItem] {
        match self {
            Self::Results { items, .. } => items,
            _ => &[],
        }
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum MealEditorEvent {
    Name(String),
    Notes(String),
    TotalAmount(String),
    TotalUnit(String),
    AddRow,
    RemoveRow(u32),
    Amount {
        key: u32,
        amount: String,
    },
    Unit {
        key: u32,
        unit: String,
    },
    Query {
        key: u32,
        query: String,
    },
    Pick {
        key: u32,
        id: String,
    },
    ClearPick(u32),
    Complete {
        key: u32,
        completion: String,
    },
    Submit,
    Reload,
    #[serde(skip)]
    #[facet(skip)]
    Elapsed {
        key: u32,
        ticket: u32,
    },
    #[serde(skip)]
    #[facet(skip)]
    Found {
        key: u32,
        ticket: u32,
        #[facet(opaque)]
        reply: Reply<SearchPage>,
    },
    #[serde(skip)]
    #[facet(skip)]
    Suggested {
        key: u32,
        ticket: u32,
        #[facet(opaque)]
        reply: Reply<Items<CategorySuggestion>>,
    },
    #[serde(skip)]
    #[facet(skip)]
    Previewed(u32, #[facet(opaque)] Reply<MealNutrition>),
    #[serde(skip)]
    #[facet(skip)]
    Saved(#[facet(opaque)] Reply<Meal>),
}
pub type Event = MealEditorEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct MealEditorView {
    pub status: Status,
    pub id: Option<String>,
    pub name: String,
    pub notes: String,
    pub total_amount: String,
    pub total_unit: String,
    pub total_units: Vec<UnitView>,
    pub rows: Vec<RowView>,
    /// As saved, until an edit makes it out of date.
    pub nutrition: Option<NutritionView>,
    pub nutrition_loading: bool,
    pub nutrition_error: Option<String>,
    /// What is wrong with the total as it is now.
    pub total_error: Option<String>,
    pub busy: bool,
    pub error: Option<String>,
    pub conflict: bool,
}
pub type View = MealEditorView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct MealEditorRowView {
    pub key: u32,
    pub picked: Option<String>,
    pub amount: String,
    pub unit: String,
    pub units: Vec<UnitView>,
    pub query: String,
    pub completions: Vec<Completion>,
    pub searching: bool,
    pub results: Vec<ResultView>,
    pub message: Option<String>,
    /// `message` is an error.
    pub failed: bool,
    pub can_remove: bool,
}
pub type RowView = MealEditorRowView;

impl Model {
    pub fn new(id: Option<MealId>) -> Self {
        let mut model = Self {
            mode: id.map_or(Mode::Create, Mode::Loading),
            name: String::new(),
            notes: String::new(),
            total: Quantity::new("", "g"),
            rows: Vec::new(),
            next_key: 0,
            dirty: false,
            busy: false,
            error: None,
            conflict: false,
            preview: Preview::None,
            preview_ticket: 0,
        };
        model.add_row(None, Quantity::new("100", "g"));
        model
    }

    fn add_row(&mut self, item: Option<(ItemRef, String)>, quantity: Quantity) {
        self.next_key += 1;
        self.rows.push(Row {
            key: self.next_key,
            item,
            quantity,
            search: SearchBox::default(),
            search_state: SearchState::default(),
        });
    }

    pub fn sync(&mut self, ctx: &mut Ctx) -> Cmd<Event> {
        ctx.need_units(());
        for row in &self.rows {
            if let Some((ItemRef::Product(id), _)) = &row.item {
                ctx.need_food(id.clone());
            }
        }
        let loading = match &self.mode {
            Mode::Loading(id) => Some(id.clone()),
            Mode::Create | Mode::Edit { .. } => None,
        };
        if let Some(id) = loading {
            need(ctx, &id);
            if let (Load::Ready(meal), _) = find(ctx, &id) {
                let meal = meal.clone();
                self.fill(id.clone(), meal);
                if !ctx.is_native() {
                    self.preview_ticket += 1;
                    let ticket = self.preview_ticket;
                    self.preview = Preview::Loading;
                    return ctx.api.meal_nutrients(id, "100", "g", move |reply| {
                        Event::Previewed(ticket, reply)
                    });
                }
            }
        }
        Cmd::done()
    }

    fn fill(&mut self, id: MealId, meal: Meal) {
        self.mode = Mode::Edit {
            id,
            updated_at: meal.updated_at,
        };
        self.name = meal.name;
        self.notes = meal.notes.unwrap_or_default();
        self.total = meal
            .total_quantity
            .unwrap_or_else(|| Quantity::new("", "g"));
        self.rows.clear();
        for component in meal.components {
            self.add_row(Some((component.item, String::new())), component.quantity);
        }
    }

    pub fn is_dirty(&self) -> bool {
        self.dirty
    }

    fn row(&mut self, key: u32) -> Option<&mut Row> {
        self.rows.iter_mut().find(|r| r.key == key)
    }

    pub fn update(&mut self, event: Event, ctx: &mut Ctx) -> Cmd<Event> {
        if let Event::Previewed(ticket, reply) = event {
            let current = ticket == self.preview_ticket
                && matches!(self.preview, Preview::Loading)
                && !self.dirty;
            match reply {
                Ok(found) if current => self.preview = Preview::Ready(found.nutrients),
                Ok(_) => {}
                Err(error) => {
                    let message = ctx.failed(error);
                    if current {
                        self.preview = Preview::Failed(message);
                    }
                }
            }
            return Cmd::done();
        }
        if self.busy && !matches!(event, Event::Saved(_)) {
            return Cmd::done();
        }
        if !matches!(
            event,
            Event::Elapsed { .. } | Event::Found { .. } | Event::Suggested { .. }
        ) {
            self.error = None;
            self.dirty = true;
            self.preview_ticket += 1;
            self.preview = Preview::None;
        }
        match event {
            Event::Name(v) => self.name = v,
            Event::Notes(v) => self.notes = v,
            Event::TotalAmount(v) => self.total.amount = v,
            Event::TotalUnit(v) => self.total.unit = v,
            Event::AddRow => self.add_row(None, Quantity::new("100", "g")),
            Event::RemoveRow(key) if self.rows.len() > 1 => self.rows.retain(|r| r.key != key),
            Event::RemoveRow(_) => {}
            Event::Amount { key, amount } => self
                .row(key)
                .into_iter()
                .for_each(|r| r.quantity.amount = amount.clone()),
            Event::Unit { key, unit } => self
                .row(key)
                .into_iter()
                .for_each(|r| r.quantity.unit = unit.clone()),
            Event::Query { key, query } => {
                let Some(row) = self.row(key) else {
                    return Cmd::done();
                };
                if !ctx.is_native() {
                    // One field shows the picked food and searches for another.
                    row.item = None;
                }
                // SwiftUI fields write their text back on losing focus, just before a pick.
                if row.search.text == query {
                    return Cmd::done();
                }
                let wanted = query.trim().chars().count() >= MIN_QUERY;
                row.search.set(query);
                let ticket = row.search_state.begin(wanted);
                if wanted {
                    return after(DEBOUNCE_MS, move || Event::Elapsed { key, ticket });
                }
            }
            Event::Elapsed { key, ticket } => {
                if let Some(row) = self.row(key) {
                    if row.search_state.start(ticket) {
                        let search =
                            ctx.api
                                .search(row.search.text.trim(), "all", 0, move |reply| {
                                    Event::Found { key, ticket, reply }
                                });
                        let suggest =
                            row.search
                                .suggest(ctx, move |ticket, reply| Event::Suggested {
                                    key,
                                    ticket,
                                    reply,
                                });
                        return search.and(suggest);
                    }
                }
            }
            Event::Found { key, ticket, reply } => {
                if let Some(row) = self.row(key) {
                    if matches!(
                        row.search_state,
                        SearchState::Searching { ticket: current } if current == ticket
                    ) {
                        row.search_state = match reply {
                            Ok(page) => SearchState::Results {
                                ticket,
                                items: page
                                    .items
                                    .into_iter()
                                    .filter(|i| matches!(i, SearchItem::Product { .. }))
                                    .collect(),
                            },
                            Err(error) => SearchState::Failed {
                                ticket,
                                message: ctx.failed(error),
                            },
                        };
                    }
                }
            }
            Event::Pick { key, id } => {
                let id = ProductId::from(id);
                if let Some(row) = self.row(key) {
                    let found = row
                        .search_state
                        .results()
                        .iter()
                        .find(|i| i.item_ref() == ItemRef::Product(id.clone()));
                    if let Some(SearchItem::Product { product, last_used }) = found {
                        let name = product.name.clone();
                        let quantity = last_used
                            .as_ref()
                            .map_or_else(|| Quantity::new("100", "g"), |l| l.quantity.clone());
                        row.item = Some((ItemRef::Product(id), name));
                        row.quantity = quantity;
                        row.search = SearchBox::default();
                        row.search_state.reset();
                    }
                }
            }
            Event::Complete { key, completion } => {
                if let Some(query) = self.row(key).map(|r| r.search.completed(&completion)) {
                    return self.update(Event::Query { key, query }, ctx);
                }
            }
            Event::Suggested { key, ticket, reply } => {
                if let Some(row) = self.row(key) {
                    row.search.suggested(ctx, ticket, reply);
                }
            }
            Event::Previewed(..) => {}
            Event::ClearPick(key) => {
                if let Some(row) = self.row(key) {
                    row.item = None;
                    row.search = SearchBox::default();
                    row.search_state.reset();
                }
            }
            Event::Reload => {
                if let Some(id) = self.mode.id().cloned() {
                    ctx.store.meal.remove(&id);
                    let ticket = self.preview_ticket;
                    *self = Self::new(Some(id));
                    self.preview_ticket = ticket;
                }
            }
            Event::Submit => return self.submit(ctx),
            Event::Saved(Ok(meal)) => {
                ctx.store.meal_saved(&meal);
                ctx.replace(Route::Meal {
                    id: meal.id,
                    date: None,
                    slot: None,
                });
            }
            Event::Saved(Err(error)) => {
                self.busy = false;
                self.conflict = error.is_conflict();
                self.error = Some(ctx.failed(error));
            }
        }
        Cmd::done()
    }

    fn checked(&self) -> Result<MealWrite, &'static str> {
        let name = non_blank(&self.name).ok_or("CustomFoodNameRequired")?;
        let quantity = |q: &Quantity| {
            amount::parse_positive(&q.amount, MAX_QUANTITY)
                .map(|v| Quantity::new(amount::canonical(v), &q.unit))
                .map_err(amount_error)
        };
        let picked = self
            .rows
            .iter()
            .filter_map(|r| Some((r.item.as_ref()?, &r.quantity)));
        let components = picked
            .map(|((item, _), q)| {
                Ok(ComponentWrite {
                    item: item.clone(),
                    quantity: quantity(q)?,
                })
            })
            .collect::<Result<Vec<_>, &'static str>>()?;
        if components.is_empty() {
            return Err("MealComponentRequired");
        }
        let total_quantity = if self.total.amount.trim().is_empty() {
            None
        } else {
            Some(quantity(&self.total)?)
        };
        Ok(MealWrite {
            name,
            notes: non_blank(&self.notes),
            total_quantity,
            components,
            expected_updated_at: match &self.mode {
                Mode::Edit { updated_at, .. } => Some(updated_at.clone()),
                Mode::Create | Mode::Loading(_) => None,
            },
        })
    }

    fn submit(&mut self, ctx: &Ctx) -> Cmd<Event> {
        if !self.mode.loaded() {
            return Cmd::done();
        }
        match self.checked() {
            Err(key) => {
                self.error = Some(ctx.t(key));
                Cmd::done()
            }
            Ok(meal) => {
                self.busy = true;
                match &self.mode {
                    Mode::Create => ctx.api.create_meal(&meal, Event::Saved),
                    Mode::Edit { id, .. } => ctx.api.update_meal(id.clone(), &meal, Event::Saved),
                    Mode::Loading(_) => Cmd::done(),
                }
            }
        }
    }

    pub fn view(&self, ctx: &Ctx) -> View {
        let units = ctx.units();
        let mass: Vec<Unit> = units
            .iter()
            .filter(|u| nutrition::is_mass_unit(&u.code))
            .cloned()
            .collect();
        let status = match &self.mode {
            Mode::Loading(id) => ctx.status(&find(ctx, id).0),
            Mode::Create | Mode::Edit { .. } => Status::Ready,
        };
        let saved = match &self.mode {
            Mode::Edit { id, .. } if ctx.is_native() && !self.dirty => match find(ctx, id).0 {
                Load::Ready(meal) => meal
                    .nutrition_summary
                    .as_ref()
                    .map(|summary| summary_view(ctx, summary)),
                _ => None,
            },
            _ => None,
        };
        let preview = match &self.preview {
            Preview::Ready(nutrients) if !self.dirty => Some(nutrition_view(ctx, nutrients)),
            _ => None,
        };
        View {
            status,
            id: self.mode.id().map(ToString::to_string),
            name: self.name.clone(),
            notes: self.notes.clone(),
            total_amount: self.total.amount.clone(),
            total_unit: self.total.unit.clone(),
            total_units: unit_choices(&mass, &self.total.unit),
            rows: self
                .rows
                .iter()
                .map(|row| self.row_view(ctx, row, &units))
                .collect(),
            nutrition_loading: matches!(self.preview, Preview::Loading),
            nutrition_error: match &self.preview {
                Preview::Failed(message) => Some(message.clone()),
                Preview::None | Preview::Loading | Preview::Ready(_) => None,
            },
            nutrition: saved.or(preview),
            total_error: non_blank(&self.total.amount)
                .and_then(|a| amount::parse_positive(&a, MAX_QUANTITY).err())
                .map(|e| ctx.t(amount_error(e))),
            busy: self.busy,
            error: self.error.clone(),
            conflict: self.conflict,
        }
    }

    fn row_view(&self, ctx: &Ctx, row: &Row, units: &[Unit]) -> RowView {
        let food = match &row.item {
            Some((ItemRef::Product(id), _)) => ctx.store.foods.get(id),
            _ => None,
        };
        let allowed = food
            .map(|f| f.allowed_units.as_slice())
            .filter(|u| !u.is_empty())
            .unwrap_or(units);
        let message = match &row.search_state {
            SearchState::Failed { message, .. } => Some(message.clone()),
            SearchState::Results { items, .. } if items.is_empty() => {
                Some(ctx.t("FoodSearchNoFoods"))
            }
            SearchState::Debouncing { .. } | SearchState::Searching { .. } => {
                Some(ctx.t("MealSearchingFoods"))
            }
            SearchState::Idle { .. } | SearchState::Results { .. } => None,
        };
        RowView {
            key: row.key,
            picked: row.item.as_ref().map(|(item, name)| {
                if name.is_empty() {
                    component_name(ctx, item)
                } else {
                    name.clone()
                }
            }),
            amount: row.quantity.amount.clone(),
            unit: row.quantity.unit.clone(),
            units: unit_choices(allowed, &row.quantity.unit),
            query: row.search.text.clone(),
            completions: row.search.completions(),
            searching: row.search_state.is_searching(),
            results: row
                .search_state
                .results()
                .iter()
                .map(|i| result_view(ctx, i))
                .collect(),
            message,
            failed: matches!(row.search_state, SearchState::Failed { .. }),
            can_remove: self.rows.len() > 1,
        }
    }
}
