use crate::{
    api::{ApiError, Cmd, Reply},
    cache::Load,
    ctx::{Ctx, Status},
    date::LocalDate,
    form::{FormEvent, FormView, LogForm, food_nutrients, history, last_used, quick_amounts},
    model::*,
    nutrition::{self, Macro, Quantity, Totals},
    nutrition_view::{NutritionView, nutrition_view},
    route::Route,
    text::non_blank,
};
use facet::Facet;
use serde::{Deserialize, Serialize};

#[derive(Debug)]
pub struct Model {
    id: LogId,
    load: LoadState,
    history: Vec<Quantity>,
    action: Action,
}

#[derive(Debug)]
enum LoadState {
    Loading,
    Ready(LoadedLog),
}

#[derive(Debug)]
struct LoadedLog {
    /// The log as the form was filled from it. Its `updated_at` guards the save.
    log: FoodLog,
    form: LogForm,
}

#[derive(Debug)]
enum Action {
    Editing { conflict: bool },
    ConfirmDelete { conflict: bool },
    Deleting { conflict: bool },
}

impl Default for Action {
    fn default() -> Self {
        Self::Editing { conflict: false }
    }
}

impl Action {
    fn conflict(&self) -> bool {
        match self {
            Self::Editing { conflict }
            | Self::ConfirmDelete { conflict }
            | Self::Deleting { conflict } => *conflict,
        }
    }

    fn with_conflict(&self, conflict: bool) -> Self {
        match self {
            Self::Editing { .. } => Self::Editing { conflict },
            Self::ConfirmDelete { .. } => Self::ConfirmDelete { conflict },
            Self::Deleting { .. } => Self::Deleting { conflict },
        }
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum LogEntryEvent {
    Form(FormEvent),
    Submit,
    Reload,
    Delete,
    CancelDelete,
    ConfirmDelete,
    #[serde(skip)]
    #[facet(skip)]
    LastUsed(#[facet(opaque)] Reply<Items<RecentItem>>),
    #[serde(skip)]
    #[facet(skip)]
    Saved(#[facet(opaque)] Reply<FoodLog>),
    #[serde(skip)]
    #[facet(skip)]
    Deleted(#[facet(opaque)] Reply<()>),
}
pub type Event = LogEntryEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct LogEntryView {
    pub status: Status,
    pub id: String,
    pub name: String,
    pub detail: String,
    pub brand: Option<String>,
    pub dominant: Option<Macro>,
    pub changed: bool,
    pub date: String,
    pub deleting: bool,
    pub form: Option<FormView>,
    pub nutrition: Option<NutritionView>,
    pub conflict: bool,
    pub confirming_delete: bool,
}
pub type View = LogEntryView;

fn form_of(log: &FoodLog) -> LogForm {
    let mut form = LogForm::new(log.quantity.clone(), log.meal_slot);
    form.notes = log.notes.clone().unwrap_or_default();
    form
}

impl Model {
    pub fn new(id: LogId) -> Self {
        Self {
            id,
            load: LoadState::Loading,
            history: Vec::new(),
            action: Action::default(),
        }
    }

    fn loaded(&self) -> Option<&LoadedLog> {
        match &self.load {
            LoadState::Loading => None,
            LoadState::Ready(loaded) => Some(loaded),
        }
    }

    fn product<'a>(&self, ctx: &'a Ctx) -> Option<&'a Product> {
        match self.loaded()?.log.item.item_ref()? {
            ItemRef::Product(id) => ctx.store.foods.get(&id),
            ItemRef::Meal(_) => None,
        }
    }

    pub fn sync(&mut self, ctx: &mut Ctx) -> Cmd<Event> {
        ctx.need_log(self.id.clone());
        ctx.need_units(());
        if let Some(LogItem::Product { id, .. }) = self.loaded().map(|l| &l.log.item) {
            ctx.need_food(id.clone());
        }
        let Some(log) = ctx
            .store
            .logs
            .get(&self.id)
            .filter(|_| matches!(self.load, LoadState::Loading))
            .cloned()
        else {
            return Cmd::done();
        };
        let slot = log.meal_slot.filter(|_| !ctx.is_native());
        let request = log
            .item
            .item_ref()
            .map(|item| last_used(ctx, item, log.log_date, slot, Event::LastUsed));
        self.load = LoadState::Ready(LoadedLog {
            form: form_of(&log),
            log,
        });
        request.unwrap_or_else(Cmd::done)
    }

    pub fn update(&mut self, event: Event, ctx: &mut Ctx) -> Cmd<Event> {
        if let Event::Reload = event {
            ctx.store.logs.remove(&self.id);
            *self = Self::new(self.id.clone());
            return Cmd::done();
        }
        let LoadState::Ready(loaded) = &mut self.load else {
            return Cmd::done();
        };
        match event {
            Event::Form(event) => loaded.form.update(event),
            Event::Submit => {
                if matches!(self.action, Action::Deleting { .. }) {
                    return Cmd::done();
                }
                if let Some(quantity) = loaded.form.submit(ctx) {
                    let edit = LogEdit {
                        meal_slot: loaded.form.slot,
                        notes: non_blank(&loaded.form.notes),
                        expected_updated_at: loaded.log.updated_at.clone(),
                        quantity,
                    };
                    return ctx.api.update_log(self.id.clone(), &edit, Event::Saved);
                }
            }
            Event::Delete => {
                let conflict = self.action.conflict();
                self.action = if matches!(self.action, Action::Deleting { .. }) {
                    Action::Deleting { conflict }
                } else if loaded.form.is_submitting() {
                    Action::Editing { conflict }
                } else {
                    Action::ConfirmDelete { conflict }
                };
            }
            Event::CancelDelete => {
                if matches!(self.action, Action::ConfirmDelete { .. }) {
                    self.action = Action::Editing {
                        conflict: self.action.conflict(),
                    };
                }
            }
            Event::ConfirmDelete => {
                if matches!(self.action, Action::ConfirmDelete { .. }) {
                    let conflict = self.action.conflict();
                    if loaded.form.is_submitting() {
                        self.action = Action::Editing { conflict };
                    } else {
                        self.action = Action::Deleting { conflict };
                        return ctx.api.delete_log(self.id.clone(), Event::Deleted);
                    }
                }
            }
            Event::LastUsed(Ok(found)) => {
                self.history = found.items.first().map(history).unwrap_or_default()
            }
            Event::LastUsed(Err(error)) => drop(ctx.failed(error)),
            Event::Saved(Ok(log)) => {
                let native = ctx.is_native();
                ctx.store.log_saved(&log, native);
                if native {
                    self.finish(ctx, log.log_date);
                } else {
                    self.load = LoadState::Ready(LoadedLog {
                        form: form_of(&log),
                        log,
                    });
                    self.action = self.action.with_conflict(false);
                }
            }
            Event::Deleted(reply) if !matches!(&reply, Err(e) if e.status() != Some(404)) => {
                let date = loaded.log.log_date;
                let native = ctx.is_native();
                ctx.store.log_deleted(&self.id, date, native);
                self.finish(ctx, date);
            }
            Event::Saved(Err(error)) | Event::Deleted(Err(error)) => {
                let conflict = ApiError::is_conflict(&error);
                self.action = match self.action {
                    Action::Deleting { .. } | Action::Editing { .. } => {
                        Action::Editing { conflict }
                    }
                    Action::ConfirmDelete { .. } => Action::ConfirmDelete { conflict },
                };
                loaded.form.fail(ctx.failed(error));
            }
            Event::Reload | Event::Deleted(Ok(())) => {}
        }
        Cmd::done()
    }

    pub fn is_dirty(&self) -> bool {
        let Some(loaded) = self.loaded() else {
            return false;
        };
        let saved = form_of(&loaded.log);
        (&saved.quantity, saved.slot, &saved.notes)
            != (&loaded.form.quantity, loaded.form.slot, &loaded.form.notes)
    }

    fn same_amount(&self, log: &FoodLog) -> bool {
        let amount = |q: &Quantity| crate::amount::parse(&q.amount);
        let loaded = self.loaded();
        let Some(loaded) = loaded else {
            return false;
        };
        loaded.form.quantity.unit == log.quantity.unit
            && amount(&loaded.form.quantity) == amount(&log.quantity)
    }

    fn finish(&mut self, ctx: &mut Ctx, date: LocalDate) {
        ctx.replace(Route::Diary {
            date: Some(date),
            calendar: None,
        });
    }

    pub fn view(&self, ctx: &Ctx) -> View {
        let product = self.product(ctx);
        let loaded = self.loaded();
        let log = loaded.map(|l| &l.log);
        let nutrients = log.and_then(|log| {
            let form = &loaded.expect("a loaded log has a form").form;
            let scaled = || nutrition::rescale(&log.quantity, &form.quantity, &log.nutrients);
            let current = || food_nutrients(product?, &form.quantity);
            if ctx.is_native() {
                // The snapshot is what was eaten, so a new amount scales it. Only a unit it can't
                // convert needs the food's current nutrients.
                scaled().or_else(current)
            } else if self.same_amount(log) {
                Some(log.nutrients.clone())
            } else {
                // The server saves a new amount with the food's current nutrients.
                current().or_else(scaled)
            }
        });
        let units = match log.map(|l| &l.item) {
            Some(LogItem::AdHoc { .. }) => ctx
                .units()
                .into_iter()
                .filter(|u| {
                    nutrition::is_mass_unit(&u.code)
                        == nutrition::is_mass_unit(&loaded.expect("loaded").form.quantity.unit)
                        && nutrition::is_mass_unit(&u.code)
                })
                .collect(),
            Some(LogItem::Meal { .. }) => ctx
                .units()
                .into_iter()
                .filter(|u| u.kind == UnitKind::Mass)
                .collect(),
            _ => product
                .map(|p| p.allowed_units.clone())
                .unwrap_or_else(|| ctx.units()),
        };
        View {
            status: match &self.load {
                LoadState::Ready(_) => Status::Ready,
                LoadState::Loading => match ctx.store.logs.load(&self.id) {
                    Load::Failed(error) => Status::Failed(ctx.problem(error)),
                    _ => Status::Loading,
                },
            },
            id: self.id.to_string(),
            name: log.map(|l| l.item.name().to_owned()).unwrap_or_default(),
            detail: log
                .map(|l| {
                    crate::text::dot_separated([l.item.brand(), Some(l.log_date.display(ctx.lang))])
                })
                .unwrap_or_default(),
            brand: log.and_then(|l| l.item.brand()),
            dominant: log.and_then(|l| Totals::of([l.nutrients.as_slice()]).dominant()),
            changed: self.is_dirty(),
            date: log.map(|l| l.log_date.to_string()).unwrap_or_default(),
            deleting: matches!(self.action, Action::Deleting { .. }),
            form: loaded.map(|loaded| {
                let mut view = loaded
                    .form
                    .view(ctx, &units, quick_amounts(product, &self.history));
                if matches!(self.action, Action::Deleting { .. }) {
                    view.busy = true;
                }
                view
            }),
            nutrition: nutrients.map(|n| nutrition_view(ctx, &n)),
            conflict: self.action.conflict(),
            confirming_delete: matches!(self.action, Action::ConfirmDelete { .. }),
        }
    }
}
