use crate::{
    amount,
    api::{ApiError, Cmd, Reply},
    cache::Load,
    ctx::{Ctx, Status, after},
    date::LocalDate,
    form::{FormEvent, FormView, LogForm, history, last_used, quick_amounts},
    meal_support::{component_name, find, need, usual_portion},
    model::*,
    nutrition::{Macro, Nutrient, Quantity, Totals, is_mass_unit},
    nutrition_view::{NutritionView, nutrition_view, summary_view},
    query::DEBOUNCE_MS,
    route::Route,
};
use facet::Facet;
use serde::{Deserialize, Serialize};

#[derive(Debug)]
pub struct Model {
    id: MealId,
    date: Option<LocalDate>,
    form: LogForm,
    history: Vec<Quantity>,
    init: Init,
    preview: Preview,
    ticket: u32,
    delete: DeleteState,
    outcome: Outcome,
}

#[derive(Debug, Default)]
enum Init {
    #[default]
    Pending,
    Done,
}

#[derive(Debug, Default)]
enum DeleteState {
    #[default]
    Idle,
    Confirming,
    Deleting,
    Failed(String),
}

#[derive(Debug, Default)]
enum Outcome {
    #[default]
    None,
    Logged,
}

#[derive(Debug)]
enum Preview {
    None,
    Loading,
    Failed(String),
    Ready(Vec<Nutrient>),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum MealEvent {
    Form(FormEvent),
    Submit,
    Edit,
    Delete,
    CancelDelete,
    ConfirmDelete,
    #[serde(skip)]
    #[facet(skip)]
    Elapsed(u32),
    #[serde(skip)]
    #[facet(skip)]
    LastUsed(#[facet(opaque)] Reply<Items<RecentItem>>),
    #[serde(skip)]
    #[facet(skip)]
    Previewed(u32, #[facet(opaque)] Reply<MealNutrition>),
    #[serde(skip)]
    #[facet(skip)]
    Logged(#[facet(opaque)] Reply<FoodLog>),
    #[serde(skip)]
    #[facet(skip)]
    Deleted(#[facet(opaque)] Reply<()>),
}
pub type Event = MealEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct MealView {
    pub status: Status,
    pub id: String,
    pub name: String,
    pub notes: Option<String>,
    pub total: Option<String>,
    pub components: Vec<ComponentView>,
    /// A component food is gone, so the meal can't be logged or priced.
    pub degraded: bool,
    pub date: String,
    /// Of the whole recipe.
    pub recipe: Option<NutritionView>,
    /// The portion went to the diary, and the page stays for the next one.
    pub logged: bool,
    pub delete_error: Option<String>,
    pub form: Option<FormView>,
    pub nutrition: Option<NutritionView>,
    pub nutrition_loading: bool,
    pub nutrition_error: Option<String>,
    pub confirming_delete: bool,
    pub deleting: bool,
}
pub type View = MealView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ComponentView {
    pub name: String,
    pub quantity: String,
    pub kcal: Option<String>,
    pub dominant: Option<Macro>,
    pub missing: bool,
}

impl Model {
    pub fn new(id: MealId, date: Option<LocalDate>, slot: Option<MealSlot>) -> Self {
        Self {
            id,
            date,
            form: LogForm::new(Quantity::new("100", "g"), slot),
            history: Vec::new(),
            init: Init::Pending,
            preview: Preview::None,
            ticket: 0,
            delete: DeleteState::Idle,
            outcome: Outcome::None,
        }
    }

    pub fn sync(&mut self, ctx: &mut Ctx) -> Cmd<Event> {
        need(ctx, &self.id);
        ctx.need_units(());
        let (load, degraded) = find(ctx, &self.id);
        let Load::Ready(meal) = load else {
            return Cmd::done();
        };
        if matches!(self.init, Init::Done) || degraded {
            return Cmd::done();
        }
        self.init = Init::Done;
        // The web page only previews the recipe, per 100 g until the user asks for another amount.
        if !ctx.is_native() {
            return self.request_preview(ctx);
        }
        self.form.suggest(usual_portion(meal));
        let date = self.date.unwrap_or(ctx.today);
        last_used(
            ctx,
            ItemRef::Meal(self.id.clone()),
            date,
            self.form.slot,
            Event::LastUsed,
        )
        .and(self.request_preview(ctx))
    }

    fn request_preview(&mut self, ctx: &Ctx) -> Cmd<Event> {
        self.ticket += 1;
        let ticket = self.ticket;
        match self.form.checked_quantity() {
            Ok(q) => {
                self.preview = Preview::Loading;
                ctx.api
                    .meal_nutrients(self.id.clone(), &q.amount, &q.unit, move |r| {
                        Event::Previewed(ticket, r)
                    })
            }
            Err(_) => {
                self.preview = Preview::None;
                Cmd::done()
            }
        }
    }

    pub fn update(&mut self, event: Event, ctx: &mut Ctx) -> Cmd<Event> {
        match event {
            Event::Form(event) => {
                self.outcome = Outcome::None;
                let before = self.form.quantity.clone();
                self.form.update(event);
                if self.form.quantity != before {
                    self.ticket += 1;
                    self.preview = Preview::Loading;
                    let ticket = self.ticket;
                    return after(DEBOUNCE_MS, move || Event::Elapsed(ticket));
                }
            }
            Event::Elapsed(ticket) if ticket == self.ticket => return self.request_preview(ctx),
            Event::Previewed(ticket, reply) if ticket == self.ticket => {
                self.preview = match reply {
                    Ok(found) => Preview::Ready(found.nutrients),
                    Err(error) => Preview::Failed(ctx.failed(error)),
                }
            }
            Event::Elapsed(_) | Event::Previewed(..) => {}
            Event::LastUsed(Err(error)) => drop(ctx.failed(error)),
            Event::LastUsed(Ok(found)) => {
                if let Some(item) = found.items.first() {
                    self.history = history(item);
                    let before = self.form.quantity.clone();
                    self.form.suggest(item.quantity.clone());
                    if self.form.quantity != before {
                        return self.request_preview(ctx);
                    }
                }
            }
            Event::Submit if !find(ctx, &self.id).1 => {
                self.outcome = Outcome::None;
                if let Some(quantity) = self.form.submit(ctx) {
                    if !is_mass_unit(&quantity.unit) {
                        self.form.fail(ctx.t("MealPortionUnit"));
                        return Cmd::done();
                    }
                    let date = self.date.unwrap_or(ctx.today);
                    let log =
                        self.form
                            .new_log(ctx, date, ItemRef::Meal(self.id.clone()), quantity);
                    return ctx.api.create_log(&log, Event::Logged);
                }
            }
            Event::Submit => {}
            Event::Logged(Ok(log)) => {
                let native = ctx.is_native();
                ctx.store.log_saved(&log, native);
                // The library's page is about the recipe, not only the form over it.
                if native && self.date.is_none() {
                    self.form.succeeded();
                    self.outcome = Outcome::Logged;
                    self.form.notes.clear();
                    return Cmd::done();
                }
                ctx.replace(Route::Diary {
                    date: Some(log.log_date),
                    calendar: None,
                });
            }
            Event::Logged(Err(error)) => {
                let message = ctx.failed_create(error);
                self.form.fail(message);
            }
            Event::Edit => ctx.go(Route::MealEdit(self.id.clone())),
            Event::Delete => {
                self.delete = match self.delete {
                    DeleteState::Deleting => DeleteState::Deleting,
                    DeleteState::Idle | DeleteState::Confirming | DeleteState::Failed(_) => {
                        DeleteState::Confirming
                    }
                };
            }
            Event::CancelDelete => {
                if matches!(self.delete, DeleteState::Confirming) {
                    self.delete = DeleteState::Idle;
                }
            }
            Event::ConfirmDelete => {
                if matches!(self.delete, DeleteState::Confirming) {
                    self.delete = DeleteState::Deleting;
                    return ctx.api.delete_meal(self.id.clone(), Event::Deleted);
                }
            }
            Event::Deleted(reply) => match reply {
                Err(error) if ApiError::status(&error) != Some(404) => {
                    self.delete = DeleteState::Failed(ctx.failed(error));
                }
                _ => {
                    self.delete = DeleteState::Idle;
                    ctx.store.meal_deleted(&self.id);
                    ctx.replace(Route::Meals);
                }
            },
        }
        Cmd::done()
    }

    pub fn view(&self, ctx: &Ctx) -> View {
        let (load, degraded) = find(ctx, &self.id);
        let status = ctx.status(&load);
        let meal = if let Load::Ready(meal) = load {
            Some(meal)
        } else {
            None
        };
        let units: Vec<Unit> = ctx
            .units()
            .into_iter()
            .filter(|u| is_mass_unit(&u.code))
            .collect();
        View {
            status,
            id: self.id.to_string(),
            name: meal.map(|m| m.name.clone()).unwrap_or_default(),
            notes: meal.and_then(|m| m.notes.clone()),
            total: meal
                .and_then(|m| m.total_quantity.as_ref())
                .map(Quantity::display),
            components: meal
                .into_iter()
                .flat_map(|m| &m.components)
                .map(|c| ComponentView {
                    name: component_name(ctx, &c.item),
                    quantity: c.quantity.display(),
                    kcal: c
                        .nutrition_summary
                        .as_ref()
                        .and_then(|s| s.energy_kcal.as_deref())
                        .map(|k| ctx.tf("DiaryKcal", &[&amount::trimmed_text(k, 0)])),
                    dominant: c
                        .nutrition_summary
                        .as_ref()
                        .and_then(|s| Totals::of_summary(s).dominant()),
                    missing: matches!(&c.item, ItemRef::Product(id)
                        if matches!(ctx.store.foods.load(id), Load::Failed(e) if e.status() == Some(404))),
                })
                .collect(),
            degraded,
            date: self.date.unwrap_or(ctx.today).to_string(),
            recipe: meal
                .and_then(|m| m.nutrition_summary.as_ref())
                .map(|s| summary_view(ctx, s)),
            logged: matches!(self.outcome, Outcome::Logged),
            delete_error: match &self.delete {
                DeleteState::Failed(message) => Some(message.clone()),
                _ => None,
            },
            form: meal.filter(|_| !degraded).map(|_| {
                self.form
                    .view(ctx, &units, quick_amounts(None, &self.history))
            }),
            nutrition: if let Preview::Ready(nutrients) = &self.preview {
                Some(nutrition_view(ctx, nutrients))
            } else {
                None
            },
            nutrition_loading: matches!(self.preview, Preview::Loading),
            nutrition_error: if let Preview::Failed(message) = &self.preview {
                Some(message.clone())
            } else {
                None
            },
            confirming_delete: matches!(self.delete, DeleteState::Confirming),
            deleting: matches!(self.delete, DeleteState::Deleting),
        }
    }
}
