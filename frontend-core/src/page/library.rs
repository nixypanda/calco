//! The user's own foods and meals, and one custom food.
use crate::{
    amount,
    api::{Cmd, Reply},
    cache::Load,
    ctx::{Ctx, Status},
    food_view::{ServingView, serving_views},
    form::{LogForm, UnitView, unit_choices},
    meal_support::usual_portion,
    model::*,
    nutrition::{Macro, Quantity, Totals},
    nutrition_view::{NutritionView, nutrition_view},
    route::Route,
    store::per_100g,
    text::{dot_separated, non_blank},
};
use facet::Facet;
use serde::{Deserialize, Serialize};

#[derive(Facet, Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub enum LibraryKind {
    Foods,
    Meals,
}
pub type Kind = LibraryKind;

#[derive(Debug)]
pub struct List {
    kind: Kind,
    query: String,
    delete: ListDelete,
    action: Action,
    notice: Notice,
}

#[derive(Debug, Default)]
enum ListDelete {
    #[default]
    Idle,
    Confirming(String),
    Deleting(String),
}

#[derive(Debug, Default)]
enum Action {
    #[default]
    Idle,
    Logging(String),
}

#[derive(Debug, Default, PartialEq)]
enum Notice {
    #[default]
    None,
    Logged(String),
    Error {
        message: String,
        logged: Option<String>,
    },
}

impl Notice {
    fn logged(&self) -> Option<&str> {
        match self {
            Self::Logged(id) => Some(id),
            Self::Error {
                logged: Some(id), ..
            } => Some(id),
            Self::None | Self::Error { logged: None, .. } => None,
        }
    }

    fn error(&self) -> Option<&str> {
        match self {
            Self::Error { message, .. } => Some(message),
            Self::None | Self::Logged(_) => None,
        }
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum LibraryListEvent {
    Query(String),
    Open(String),
    Create,
    Delete(String),
    CancelDelete,
    ConfirmDelete,
    Edit(String),
    DismissMessage,
    /// Logs a meal's usual portion today.
    QuickAdd(String),
    #[serde(skip)]
    #[facet(skip)]
    Logged(String, #[facet(opaque)] Reply<FoodLog>),
    #[serde(skip)]
    #[facet(skip)]
    Deleted(String, #[facet(opaque)] Reply<()>),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct LibraryListView {
    pub kind: Kind,
    pub status: Status,
    pub query: String,
    pub rows: Vec<LibraryItemView>,
    pub empty: Option<String>,
    pub confirming: Option<String>,
    pub deleting: Option<String>,
    pub logging: Option<String>,
    pub logged: Option<String>,
    pub error: Option<String>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct LibraryItemView {
    pub id: String,
    pub name: String,
    pub detail: String,
    pub brand: Option<String>,
    /// A recipe's total and its calories.
    pub portion: String,
    pub kcal: Option<String>,
    pub tags: Vec<String>,
    /// How many foods a recipe has.
    pub ingredients: Option<String>,
    pub dominant: Option<Macro>,
}

impl List {
    pub fn new(kind: Kind) -> Self {
        Self {
            kind,
            query: String::new(),
            delete: ListDelete::Idle,
            action: Action::Idle,
            notice: Notice::None,
        }
    }

    fn is_free(&self) -> bool {
        matches!(self.delete, ListDelete::Idle | ListDelete::Confirming(_))
            && matches!(self.action, Action::Idle)
    }

    fn clear_error(&mut self) {
        let notice = std::mem::replace(&mut self.notice, Notice::None);
        self.notice = match notice {
            Notice::Error { logged, .. } => logged.map_or(Notice::None, Notice::Logged),
            other => other,
        };
    }

    pub fn sync(&mut self, ctx: &mut Ctx) {
        match self.kind {
            Kind::Foods => ctx.need_custom_foods(()),
            Kind::Meals => ctx.need_meals(()),
        }
    }

    pub fn update(&mut self, event: LibraryListEvent, ctx: &mut Ctx) -> Cmd<LibraryListEvent> {
        match (event, self.kind) {
            (LibraryListEvent::Query(query), _) => self.query = query,
            (LibraryListEvent::Open(id), Kind::Foods) => {
                ctx.go(Route::CustomFood(ProductId::from(id)))
            }
            (LibraryListEvent::Open(id), Kind::Meals) => ctx.go(Route::Meal {
                id: MealId::from(id),
                date: None,
                slot: None,
            }),
            (LibraryListEvent::Create, Kind::Foods) => ctx.go(Route::CustomFoodCreate),
            (LibraryListEvent::Create, Kind::Meals) => ctx.go(Route::MealCreate),
            (LibraryListEvent::Delete(id), _) if self.is_free() => {
                self.delete = ListDelete::Confirming(id);
                self.clear_error();
            }
            (LibraryListEvent::Edit(id), Kind::Foods) => {
                ctx.go(Route::CustomFoodEdit(ProductId::from(id)))
            }
            (LibraryListEvent::Edit(id), Kind::Meals) => ctx.go(Route::MealEdit(MealId::from(id))),
            (LibraryListEvent::DismissMessage, _) => self.notice = Notice::None,
            (LibraryListEvent::CancelDelete, _) => {
                if matches!(self.delete, ListDelete::Confirming(_)) {
                    self.delete = ListDelete::Idle;
                }
            }
            (LibraryListEvent::ConfirmDelete, kind) => {
                if let ListDelete::Confirming(id) = &self.delete {
                    let id = id.clone();
                    self.delete = ListDelete::Deleting(id.clone());
                    let target = id.clone();
                    let done = |r| LibraryListEvent::Deleted(id, r);
                    return match kind {
                        Kind::Foods => ctx.api.delete_food(ProductId::from(target), done),
                        Kind::Meals => ctx.api.delete_meal(MealId::from(target), done),
                    };
                }
            }
            (LibraryListEvent::QuickAdd(id), Kind::Meals) if self.is_free() => {
                let meal_id = MealId::from(id.clone());
                let meals = ctx.store.meals.get(&());
                if let Some(meal) = meals.and_then(|all| all.iter().find(|m| m.id == meal_id)) {
                    let form = LogForm::new(usual_portion(meal), None);
                    let log = form.new_log(
                        ctx,
                        ctx.today,
                        ItemRef::Meal(meal_id),
                        form.quantity.clone(),
                    );
                    self.action = Action::Logging(id.clone());
                    self.notice = Notice::None;
                    return ctx
                        .api
                        .create_log(&log, |r| LibraryListEvent::Logged(id, r));
                }
            }
            (LibraryListEvent::Logged(id, reply), _) => {
                self.action = Action::Idle;
                match reply {
                    Ok(log) => {
                        let native = ctx.is_native();
                        ctx.store.log_saved(&log, native);
                        self.notice = Notice::Logged(id);
                    }
                    Err(error) => {
                        self.notice = Notice::Error {
                            message: ctx.failed_create(error),
                            logged: None,
                        };
                    }
                }
            }
            (LibraryListEvent::Delete(_) | LibraryListEvent::QuickAdd(_), _) => {}
            (LibraryListEvent::Deleted(id, reply), kind) => {
                self.delete = ListDelete::Idle;
                match (reply, kind) {
                    (Err(error), _) if error.status() != Some(404) => {
                        let logged = self.notice.logged().map(str::to_owned);
                        self.notice = Notice::Error {
                            message: ctx.failed(error),
                            logged,
                        };
                    }
                    (_, Kind::Foods) => ctx.store.food_deleted(&ProductId::from(id)),
                    (_, Kind::Meals) => ctx.store.meal_deleted(&MealId::from(id)),
                }
            }
        }
        Cmd::done()
    }

    pub fn view(&self, ctx: &Ctx) -> LibraryListView {
        let (status, mut rows) = match self.kind {
            Kind::Foods => {
                let load = ctx.store.custom_foods.load(&());
                (
                    ctx.status(&load),
                    ready(load)
                        .iter()
                        .map(|f| food_row(ctx, f))
                        .collect::<Vec<_>>(),
                )
            }
            Kind::Meals => {
                let load = ctx.store.meals.load(&());
                (
                    ctx.status(&load),
                    ready(load).iter().map(|m| meal_row(ctx, m)).collect(),
                )
            }
        };
        let total = rows.len();
        let query = self.query.trim().to_lowercase();
        rows.retain(|r| {
            r.name.to_lowercase().contains(&query) || r.detail.to_lowercase().contains(&query)
        });
        let empty = match (total, rows.len()) {
            _ if status != Status::Ready => None,
            (0, _) => Some("CustomFoodListEmpty"),
            (_, 0) => Some("FoodSearchNoCustomFoods"),
            _ => None,
        };
        LibraryListView {
            kind: self.kind,
            status,
            query: self.query.clone(),
            rows,
            empty: empty.map(|k| ctx.t(k)),
            confirming: match &self.delete {
                ListDelete::Confirming(id) => Some(id.clone()),
                ListDelete::Idle | ListDelete::Deleting(_) => None,
            },
            deleting: match &self.delete {
                ListDelete::Deleting(id) => Some(id.clone()),
                ListDelete::Idle | ListDelete::Confirming(_) => None,
            },
            logging: match &self.action {
                Action::Logging(id) => Some(id.clone()),
                Action::Idle => None,
            },
            logged: self.notice.logged().map(str::to_owned),
            error: self.notice.error().map(str::to_owned),
        }
    }
}

fn ready<T>(load: Load<'_, Vec<T>>) -> &[T] {
    if let Load::Ready(items) = load {
        items
    } else {
        &[]
    }
}

fn food_row(ctx: &Ctx, food: &Product) -> LibraryItemView {
    let summary = &food.nutrition_summary.per_100g;
    let kcal = summary
        .energy_kcal
        .as_deref()
        .map(|k| ctx.tf("SearchKcalPer100g", &[&amount::trimmed_text(k, 0)]));
    LibraryItemView {
        id: food.id.to_string(),
        name: food.name.clone(),
        detail: dot_separated([
            food.brand.clone(),
            non_blank(&food.categories.join(", ")),
            kcal.clone(),
        ]),
        kcal,
        tags: food.categories.clone(),
        ingredients: None,
        brand: food.brand.as_deref().and_then(non_blank),
        portion: String::new(),
        dominant: Totals::of_summary(summary).dominant(),
    }
}

fn meal_row(ctx: &Ctx, meal: &Meal) -> LibraryItemView {
    let summary = meal.nutrition_summary.as_ref();
    let kcal = summary
        .and_then(|s| s.energy_kcal.as_deref())
        .map(|k| ctx.tf("DiaryKcal", &[&amount::trimmed_text(k, 0)]));
    LibraryItemView {
        id: meal.id.to_string(),
        name: meal.name.clone(),
        detail: dot_separated([
            Some(ctx.tf("MealComponentsCount", &[&meal.components.len().to_string()])),
            kcal.clone(),
        ]),
        brand: None,
        kcal: kcal.clone(),
        tags: Vec::new(),
        ingredients: Some(ctx.tf("MealComponentsCount", &[&meal.components.len().to_string()])),
        portion: dot_separated([meal.total_quantity.as_ref().map(Quantity::display), kcal]),
        dominant: summary.and_then(|s| Totals::of_summary(s).dominant()),
    }
}

#[derive(Debug)]
pub struct Food {
    id: ProductId,
    delete: FoodDelete,
}

#[derive(Debug, Default)]
enum FoodDelete {
    #[default]
    Idle,
    Confirm,
    Deleting,
    Failed(String),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum CustomFoodEvent {
    Edit,
    Log,
    Delete,
    CancelDelete,
    ConfirmDelete,
    #[serde(skip)]
    #[facet(skip)]
    Deleted(#[facet(opaque)] Reply<()>),
}
pub type FoodEvent = CustomFoodEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct CustomFoodView {
    pub status: Status,
    pub id: String,
    pub name: String,
    pub detail: String,
    pub servings: Vec<String>,
    pub brand: Option<String>,
    pub categories: Option<String>,
    pub tags: Vec<String>,
    pub serving_sizes: Vec<ServingView>,
    pub default_portion: Option<String>,
    pub units: Vec<UnitView>,
    pub nutrition: Option<NutritionView>,
    pub source_url: Option<String>,
    pub source_label: Option<String>,
    /// Only the user's own foods can change.
    pub editable: bool,
    pub confirming_delete: bool,
    pub deleting: bool,
    pub error: Option<String>,
}
pub type FoodView = CustomFoodView;

impl Food {
    pub fn new(id: ProductId) -> Self {
        Self {
            id,
            delete: FoodDelete::Idle,
        }
    }

    pub fn sync(&mut self, ctx: &mut Ctx) {
        ctx.need_food(self.id.clone());
    }

    pub fn update(&mut self, event: FoodEvent, ctx: &mut Ctx) -> Cmd<FoodEvent> {
        match event {
            FoodEvent::Edit => ctx.go(Route::CustomFoodEdit(self.id.clone())),
            FoodEvent::Log => ctx.go(Route::Food {
                id: self.id.clone(),
                date: None,
                slot: None,
                note: None,
            }),
            FoodEvent::Delete => {
                self.delete = match std::mem::replace(&mut self.delete, FoodDelete::Idle) {
                    FoodDelete::Deleting => FoodDelete::Deleting,
                    FoodDelete::Confirm | FoodDelete::Idle | FoodDelete::Failed(_) => {
                        FoodDelete::Confirm
                    }
                };
            }
            FoodEvent::CancelDelete => {
                if matches!(self.delete, FoodDelete::Confirm) {
                    self.delete = FoodDelete::Idle;
                }
            }
            FoodEvent::ConfirmDelete => {
                if matches!(self.delete, FoodDelete::Confirm) {
                    self.delete = FoodDelete::Deleting;
                    return ctx.api.delete_food(self.id.clone(), FoodEvent::Deleted);
                }
            }
            FoodEvent::Deleted(Err(error)) if error.status() != Some(404) => {
                self.delete = FoodDelete::Failed(ctx.failed(error));
            }
            FoodEvent::Deleted(_) => {
                self.delete = FoodDelete::Idle;
                ctx.store.food_deleted(&self.id);
                ctx.replace(Route::CustomFoods);
            }
        }
        Cmd::done()
    }

    pub fn view(&self, ctx: &Ctx) -> FoodView {
        let load = ctx.store.foods.load(&self.id);
        let status = ctx.status(&load);
        let food = if let Load::Ready(food) = load {
            Some(food)
        } else {
            None
        };
        let source = food
            .and_then(|f| f.source_url.as_deref())
            .and_then(source_page);
        let (source_url, source_label) = source.unzip();
        FoodView {
            status,
            id: self.id.to_string(),
            name: food.map(|f| f.name.clone()).unwrap_or_default(),
            detail: food
                .map(|f| dot_separated([f.brand.clone(), non_blank(&f.categories.join(", "))]))
                .unwrap_or_default(),
            servings: food
                .into_iter()
                .flat_map(|f| &f.servings)
                .map(|s| {
                    format!(
                        "1 {} = {} g",
                        s.unit,
                        amount::trimmed_text(&s.grams_per_unit, 2)
                    )
                })
                .collect(),
            brand: food.and_then(|f| non_blank(f.brand.as_deref()?)),
            categories: food.and_then(|f| non_blank(&f.categories.join(", "))),
            tags: food.map(|f| f.categories.clone()).unwrap_or_default(),
            serving_sizes: serving_views(food),
            default_portion: food
                .and_then(|f| f.default_quantity.as_ref().zip(f.default_unit.as_ref()))
                .map(|(amount, unit)| Quantity::new(amount, unit).display()),
            units: food
                .map(|f| unit_choices(&f.allowed_units, ""))
                .unwrap_or_default(),
            nutrition: food.map(|f| nutrition_view(ctx, &per_100g(f))),
            source_url,
            source_label,
            editable: food.is_some_and(|f| f.source == "USER"),
            confirming_delete: matches!(self.delete, FoodDelete::Confirm),
            deleting: matches!(self.delete, FoodDelete::Deleting),
            error: match &self.delete {
                FoodDelete::Failed(message) => Some(message.clone()),
                FoodDelete::Idle | FoodDelete::Confirm | FoodDelete::Deleting => None,
            },
        }
    }
}
