use super::{
    log_form::{NutritionView, UnitView, amount_error, summary_view, unit_choices},
    meal::{component_name, find, need},
    search::{ResultView, result_view},
};
use crate::{
    amount::{self, MAX_QUANTITY},
    api::{Cmd, Reply},
    cache::Load,
    ctx::{Ctx, Status, after},
    model::*,
    nutrition::{self, Quantity},
    query::DEBOUNCE_MS,
    route::Route,
    text::non_blank,
};
use facet::Facet;
use serde::{Deserialize, Serialize};

const MIN_QUERY: usize = 2;

#[derive(Debug)]
pub struct Model {
    id: Option<String>,
    updated_at: Option<String>,
    loaded: bool,
    name: String,
    notes: String,
    total: Quantity,
    rows: Vec<Row>,
    next_key: u32,
    ticket: u32,
    dirty: bool,
    busy: bool,
    error: Option<String>,
    conflict: bool,
}

#[derive(Debug)]
struct Row {
    key: u32,
    item: Option<(ItemRef, String)>,
    quantity: Quantity,
    query: String,
    results: Option<Result<Vec<SearchItem>, String>>,
    searching: bool,
    ticket: u32,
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
    Saved(#[facet(opaque)] Reply<Meal>),
}
pub type Event = MealEditorEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct MealEditorView {
    pub status: Status,
    pub is_new: bool,
    pub name: String,
    pub notes: String,
    pub total_amount: String,
    pub total_unit: String,
    pub total_units: Vec<UnitView>,
    pub rows: Vec<RowView>,
    /// As saved, until an edit makes it out of date.
    pub nutrition: Option<NutritionView>,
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
    pub searching: bool,
    pub results: Vec<ResultView>,
    pub message: Option<String>,
    pub can_remove: bool,
}
pub type RowView = MealEditorRowView;

impl Model {
    pub fn new(id: Option<String>) -> Self {
        let mut model = Self {
            loaded: id.is_none(),
            id,
            updated_at: None,
            name: String::new(),
            notes: String::new(),
            total: Quantity::new("", "g"),
            rows: Vec::new(),
            next_key: 0,
            ticket: 0,
            dirty: false,
            busy: false,
            error: None,
            conflict: false,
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
            query: String::new(),
            results: None,
            searching: false,
            ticket: 0,
        });
    }

    pub fn sync(&mut self, ctx: &mut Ctx) -> Cmd<Event> {
        ctx.need_units(());
        for row in &self.rows {
            if let Some((ItemRef::Product(id), _)) = &row.item {
                ctx.need_food(id.clone());
            }
        }
        if let (Some(id), false) = (&self.id, self.loaded) {
            need(ctx, id);
            if let (Load::Ready(meal), _) = find(ctx, id) {
                let meal = meal.clone();
                self.fill(meal);
            }
        }
        Cmd::done()
    }

    fn fill(&mut self, meal: Meal) {
        self.loaded = true;
        self.updated_at = Some(meal.updated_at);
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
        if self.busy && !matches!(event, Event::Saved(_)) {
            return Cmd::done();
        }
        if !matches!(event, Event::Elapsed { .. } | Event::Found { .. }) {
            self.error = None;
            self.dirty = true;
        }
        self.ticket += 1;
        let next_ticket = self.ticket;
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
                // SwiftUI fields write their text back on losing focus, just before a pick.
                if row.query == query {
                    return Cmd::done();
                }
                let wanted = query.trim().chars().count() >= MIN_QUERY;
                (row.query, row.results, row.searching, row.ticket) =
                    (query, None, wanted, next_ticket);
                if wanted {
                    return after(DEBOUNCE_MS, move || Event::Elapsed {
                        key,
                        ticket: next_ticket,
                    });
                }
            }
            Event::Elapsed { key, ticket } => {
                if let Some(row) = self.row(key).filter(|r| r.ticket == ticket) {
                    return ctx
                        .api
                        .search(row.query.trim(), "all", 0, move |reply| Event::Found {
                            key,
                            ticket,
                            reply,
                        });
                }
            }
            Event::Found { key, ticket, reply } => {
                if let Some(row) = self.row(key).filter(|r| r.ticket == ticket) {
                    row.searching = false;
                    row.results = Some(match reply {
                        Ok(page) => Ok(page
                            .items
                            .into_iter()
                            .filter(|i| matches!(i, SearchItem::Product { .. }))
                            .collect()),
                        Err(error) => Err(ctx.failed(error)),
                    });
                }
            }
            Event::Pick { key, id } => {
                if let Some(row) = self.row(key) {
                    let found = row
                        .results
                        .iter()
                        .flatten()
                        .flatten()
                        .find(|i| i.item_ref() == ItemRef::Product(id.clone()));
                    if let Some(SearchItem::Product { product, last_used }) = found {
                        let quantity = last_used
                            .as_ref()
                            .map_or_else(|| Quantity::new("100", "g"), |l| l.quantity.clone());
                        (row.item, row.quantity) =
                            (Some((ItemRef::Product(id), product.name.clone())), quantity);
                        (row.query, row.results, row.ticket) = (String::new(), None, next_ticket);
                    }
                }
            }
            Event::ClearPick(key) => {
                if let Some(row) = self.row(key) {
                    (row.item, row.query, row.results, row.ticket) =
                        (None, String::new(), None, next_ticket);
                }
            }
            Event::Reload => {
                if let Some(id) = self.id.clone() {
                    ctx.store.meal.remove(&id);
                    *self = Self::new(Some(id));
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
            expected_updated_at: self.updated_at.clone(),
        })
    }

    fn submit(&mut self, ctx: &Ctx) -> Cmd<Event> {
        match self.checked() {
            _ if !self.loaded => Cmd::done(),
            Err(key) => {
                self.error = Some(ctx.t(key));
                Cmd::done()
            }
            Ok(meal) => {
                self.busy = true;
                match &self.id {
                    Some(id) => ctx.api.update_meal(id, &meal, Event::Saved),
                    None => ctx.api.create_meal(&meal, Event::Saved),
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
        let status = match &self.id {
            Some(id) if !self.loaded => ctx.status(&find(ctx, id).0),
            _ => Status::Ready,
        };
        View {
            status,
            is_new: self.id.is_none(),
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
            nutrition: self
                .id
                .as_ref()
                .filter(|_| self.loaded && !self.dirty)
                .and_then(|id| match find(ctx, id).0 {
                    Load::Ready(meal) => meal.nutrition_summary.as_ref(),
                    _ => None,
                })
                .map(|s| summary_view(ctx, s)),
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
        let message = match &row.results {
            Some(Err(message)) => Some(message.clone()),
            Some(Ok(items)) if items.is_empty() => Some(ctx.t("FoodSearchNoFoods")),
            _ if row.searching => Some(ctx.t("MealSearchingFoods")),
            _ => None,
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
            query: row.query.clone(),
            searching: row.searching,
            results: row
                .results
                .iter()
                .flatten()
                .flatten()
                .map(|i| result_view(ctx, i))
                .collect(),
            message,
            can_remove: self.rows.len() > 1,
        }
    }
}
