use super::log_form::*;
use crate::{
    api::{Cmd, Reply},
    cache::Load,
    ctx::{Ctx, Status},
    date::LocalDate,
    model::*,
    nutrition::{Macro, Quantity, Totals},
    route::Route,
    store::per_100g,
};
use facet::Facet;
use serde::{Deserialize, Serialize};

#[derive(Debug)]
pub struct Model {
    id: String,
    date: Option<LocalDate>,
    slot: Option<MealSlot>,
    note: Option<String>,
    form: Option<LogForm>,
    history: Option<Vec<Quantity>>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum FoodEvent {
    Form(FormEvent),
    Submit,
    #[serde(skip)]
    #[facet(skip)]
    LastUsed(#[facet(opaque)] Reply<Items<RecentItem>>),
    #[serde(skip)]
    #[facet(skip)]
    Logged(#[facet(opaque)] Reply<FoodLog>),
}
pub type Event = FoodEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct FoodView {
    pub status: Status,
    pub name: String,
    pub detail: String,
    pub brand: Option<String>,
    /// Of the food itself, whatever amount is typed.
    pub dominant: Option<Macro>,
    pub date: String,
    pub day: String,
    pub servings: Vec<ServingView>,
    pub note: Option<String>,
    pub form: Option<FormView>,
    pub nutrition: Option<NutritionView>,
}
pub type View = FoodView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ServingView {
    pub unit: String,
    pub grams: String,
}

pub fn serving_views(food: Option<&Product>) -> Vec<ServingView> {
    food.iter()
        .flat_map(|f| &f.servings)
        .map(|s| ServingView {
            unit: s.unit.clone(),
            grams: s.grams_per_unit.clone(),
        })
        .collect()
}

impl Model {
    pub fn new(
        id: String,
        date: Option<LocalDate>,
        slot: Option<MealSlot>,
        note: Option<String>,
    ) -> Self {
        Self {
            id,
            date,
            slot,
            note,
            form: None,
            history: None,
        }
    }

    fn date(&self, ctx: &Ctx) -> LocalDate {
        self.date.unwrap_or(ctx.today)
    }

    pub fn sync(&mut self, ctx: &mut Ctx) -> Cmd<Event> {
        ctx.need_food(self.id.clone());
        ctx.need_units(());
        if let (None, Some(food)) = (&self.form, ctx.store.foods.get(&self.id)) {
            self.form = Some(LogForm::new(default_portion(food), self.slot));
            return last_used(
                ctx,
                ItemRef::Product(self.id.clone()),
                self.date(ctx),
                self.slot,
                Event::LastUsed,
            );
        }
        Cmd::done()
    }

    pub fn update(&mut self, event: Event, ctx: &mut Ctx) -> Cmd<Event> {
        let date = self.date(ctx);
        let Some(form) = &mut self.form else {
            return Cmd::done();
        };
        match event {
            Event::Form(event) => form.update(event),
            Event::Submit => {
                if let Some(quantity) = form.submit(ctx) {
                    let log = form.new_log(ctx, date, ItemRef::Product(self.id.clone()), quantity);
                    return ctx.api.create_log(&log, Event::Logged);
                }
            }
            Event::LastUsed(Ok(found)) => {
                if let Some(item) = found.items.first() {
                    let quantities = quick_amounts(ctx.store.foods.get(&self.id), &history(item));
                    if quantities.contains(&item.quantity) {
                        form.suggest(item.quantity.clone());
                    }
                    self.history = Some(quantities);
                }
            }
            // The portion is only a suggestion, so a failure needs no message.
            Event::LastUsed(Err(error)) => drop(ctx.failed(error)),
            Event::Logged(Ok(log)) => {
                ctx.store.log_saved(&log);
                ctx.replace(if ctx.native {
                    Route::Diary {
                        date: Some(log.log_date),
                        calendar: None,
                    }
                } else {
                    Route::Search {
                        date: self.date,
                        slot: self.slot,
                    }
                });
            }
            Event::Logged(Err(error)) => form.fail(ctx.failed_create(error)),
        }
        Cmd::done()
    }

    pub fn view(&self, ctx: &Ctx) -> View {
        let load = ctx.store.foods.load(&self.id);
        let status = ctx.status(&load);
        let food = if let Load::Ready(food) = load {
            Some(food)
        } else {
            None
        };
        let units = food
            .map(|f| f.allowed_units.clone())
            .filter(|u| !u.is_empty())
            .unwrap_or_else(|| ctx.units());
        let quick = quick_amounts(food, self.history.as_deref().unwrap_or_default());
        View {
            status,
            name: food.map(|f| f.name.clone()).unwrap_or_default(),
            detail: crate::text::dot_separated(food.map(|f| f.brand.clone())),
            brand: food.and_then(|f| f.brand.clone()),
            dominant: food.and_then(|f| Totals::of([per_100g(f).as_slice()]).dominant()),
            day: if self.date(ctx) == ctx.today {
                ctx.t("DiaryToday")
            } else {
                self.date(ctx).display(ctx.lang)
            },
            date: self.date(ctx).to_string(),
            servings: serving_views(food),
            note: self.note.clone(),
            form: self.form.as_ref().map(|f| f.view(ctx, &units, quick)),
            nutrition: food
                .zip(self.form.as_ref())
                .and_then(|(food, form)| food_nutrients(food, &form.quantity))
                .map(|n| nutrition_view(ctx, &n)),
        }
    }
}
