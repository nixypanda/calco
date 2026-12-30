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
    /// The log as the form was filled from it. Its `updated_at` guards the save.
    opened: Option<FoodLog>,
    form: LogForm,
    history: Vec<Quantity>,
    conflict: bool,
    confirming: bool,
    deleting: bool,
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
    LogForm {
        notes: log.notes.clone().unwrap_or_default(),
        ..LogForm::new(log.quantity.clone(), log.meal_slot)
    }
}

impl Model {
    pub fn new(id: LogId) -> Self {
        Self {
            id,
            opened: None,
            form: LogForm::default(),
            history: Vec::new(),
            conflict: false,
            confirming: false,
            deleting: false,
        }
    }

    fn product<'a>(&self, ctx: &'a Ctx) -> Option<&'a Product> {
        match self.opened.as_ref()?.item.item_ref()? {
            ItemRef::Product(id) => ctx.store.foods.get(&id),
            ItemRef::Meal(_) => None,
        }
    }

    pub fn sync(&mut self, ctx: &mut Ctx) -> Cmd<Event> {
        ctx.need_log(self.id.clone());
        ctx.need_units(());
        if let Some(LogItem::Product { id, .. }) = self.opened.as_ref().map(|l| &l.item) {
            ctx.need_food(id.clone());
        }
        let Some(log) = ctx
            .store
            .logs
            .get(&self.id)
            .filter(|_| self.opened.is_none())
            .cloned()
        else {
            return Cmd::done();
        };
        self.form = form_of(&log);
        let slot = log.meal_slot.filter(|_| !ctx.is_native());
        let request = log
            .item
            .item_ref()
            .map(|item| last_used(ctx, item, log.log_date, slot, Event::LastUsed));
        self.opened = Some(log);
        request.unwrap_or_else(Cmd::done)
    }

    pub fn update(&mut self, event: Event, ctx: &mut Ctx) -> Cmd<Event> {
        if let Event::Reload = event {
            ctx.store.logs.remove(&self.id);
            *self = Self::new(self.id.clone());
        }
        let Some(log) = &self.opened else {
            return Cmd::done();
        };
        match event {
            Event::Form(event) => self.form.update(event),
            Event::Submit => {
                if let Some(quantity) = self.form.submit(ctx) {
                    let edit = LogEdit {
                        quantity,
                        meal_slot: self.form.slot,
                        notes: non_blank(&self.form.notes),
                        expected_updated_at: log.updated_at.clone(),
                    };
                    return ctx.api.update_log(self.id.clone(), &edit, Event::Saved);
                }
            }
            Event::Delete => self.confirming = !self.form.busy,
            Event::CancelDelete => self.confirming = false,
            Event::ConfirmDelete => {
                if std::mem::take(&mut self.confirming) && !self.form.busy {
                    (self.form.busy, self.deleting) = (true, true);
                    return ctx.api.delete_log(self.id.clone(), Event::Deleted);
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
                    self.form = form_of(&log);
                    self.conflict = false;
                    self.opened = Some(log);
                }
            }
            Event::Deleted(reply) if !matches!(&reply, Err(e) if e.status() != Some(404)) => {
                let date = log.log_date;
                let native = ctx.is_native();
                ctx.store.log_deleted(&self.id, date, native);
                self.finish(ctx, date);
            }
            Event::Saved(Err(error)) | Event::Deleted(Err(error)) => {
                self.deleting = false;
                self.conflict = ApiError::is_conflict(&error);
                self.form.fail(ctx.failed(error));
            }
            Event::Reload | Event::Deleted(Ok(())) => {}
        }
        Cmd::done()
    }

    pub fn is_dirty(&self) -> bool {
        let differs = |saved: LogForm| {
            (&saved.quantity, saved.slot, &saved.notes)
                != (&self.form.quantity, self.form.slot, &self.form.notes)
        };
        self.opened.as_ref().map(form_of).is_some_and(differs)
    }

    fn same_amount(&self, log: &FoodLog) -> bool {
        let amount = |q: &Quantity| crate::amount::parse(&q.amount);
        self.form.quantity.unit == log.quantity.unit
            && amount(&self.form.quantity) == amount(&log.quantity)
    }

    fn finish(&mut self, ctx: &mut Ctx, date: LocalDate) {
        ctx.replace(Route::Diary {
            date: Some(date),
            calendar: None,
        });
    }

    pub fn view(&self, ctx: &Ctx) -> View {
        let product = self.product(ctx);
        let log = self.opened.as_ref();
        let nutrients = log.and_then(|log| {
            let scaled = || nutrition::rescale(&log.quantity, &self.form.quantity, &log.nutrients);
            let current = || food_nutrients(product?, &self.form.quantity);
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
                        == nutrition::is_mass_unit(&self.form.quantity.unit)
                        && nutrition::is_mass_unit(&u.code)
                })
                .collect(),
            Some(LogItem::Meal { .. }) => ctx
                .units()
                .into_iter()
                .filter(|u| u.kind == "mass")
                .collect(),
            _ => product
                .map(|p| p.allowed_units.clone())
                .unwrap_or_else(|| ctx.units()),
        };
        View {
            status: match log {
                Some(_) => Status::Ready,
                None => match ctx.store.logs.load(&self.id) {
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
            deleting: self.deleting,
            form: log.map(|_| {
                self.form
                    .view(ctx, &units, quick_amounts(product, &self.history))
            }),
            nutrition: nutrients.map(|n| nutrition_view(ctx, &n)),
            conflict: self.conflict,
            confirming_delete: self.confirming,
        }
    }
}
