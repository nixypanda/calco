//! Creating and editing a custom food, and logging a food by hand.
use crate::{
    amount::{self, AmountError, MAX_NUTRIENT, MAX_QUANTITY},
    api::{Cmd, Reply},
    cache::Load,
    ctx::{Ctx, Problem, Shell, Status, after},
    date::LocalDate,
    form::{Choice, UnitView, amount_error, slot_choices, unit_choices},
    model::*,
    nutrition::{self, CORE, Nutrient, Quantity},
    query::DEBOUNCE_MS,
    route::Route,
    store::nutrient_unit,
    text::{non_blank, unique_by},
};
use facet::Facet;
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize};

#[derive(Debug)]
pub struct Model {
    mode: Mode,
    form: Form,
    save: SaveState,
}

#[derive(Debug)]
enum Mode {
    Create,
    LoadingEdit(ProductId),
    Edit { id: ProductId, updated_at: String },
    Log(LogFields),
}

impl Mode {
    fn loaded(&self) -> bool {
        !matches!(self, Self::LoadingEdit(_))
    }
}

#[derive(Debug)]
enum SaveState {
    Ready {
        dirty: bool,
        conflict: bool,
    },
    Saving {
        dirty: bool,
        conflict: bool,
    },
    Failed {
        message: String,
        dirty: bool,
        conflict: bool,
    },
}

impl Default for SaveState {
    fn default() -> Self {
        Self::Ready {
            dirty: false,
            conflict: false,
        }
    }
}

impl SaveState {
    fn is_saving(&self) -> bool {
        matches!(self, Self::Saving { .. })
    }

    fn is_dirty(&self) -> bool {
        match self {
            Self::Ready { dirty, .. } | Self::Saving { dirty, .. } | Self::Failed { dirty, .. } => {
                *dirty
            }
        }
    }

    fn conflict(&self) -> bool {
        match self {
            Self::Ready { conflict, .. }
            | Self::Saving { conflict, .. }
            | Self::Failed { conflict, .. } => *conflict,
        }
    }

    fn error(&self) -> Option<&str> {
        match self {
            Self::Failed { message, .. } => Some(message),
            Self::Ready { .. } | Self::Saving { .. } => None,
        }
    }

    fn edit(&mut self) {
        if !self.is_saving() {
            let conflict = self.conflict();
            *self = Self::Ready {
                dirty: true,
                conflict,
            };
        }
    }

    fn begin(&mut self) {
        let (dirty, conflict) = (self.is_dirty(), self.conflict());
        *self = Self::Saving { dirty, conflict };
    }

    fn settle(&mut self) {
        let (dirty, conflict) = (self.is_dirty(), self.conflict());
        *self = Self::Ready { dirty, conflict };
    }

    fn fail(&mut self, message: String) {
        let (dirty, conflict) = (self.is_dirty(), self.conflict());
        *self = Self::Failed {
            message,
            dirty,
            conflict,
        };
    }

    fn fail_conflict(&mut self, message: String, conflict: bool) {
        let dirty = self.is_dirty();
        *self = Self::Failed {
            message,
            dirty,
            conflict,
        };
    }
}

#[derive(Clone, Debug)]
struct LogFields {
    date: String,
    slot: Option<MealSlot>,
    quantity: Quantity,
    notes: String,
    keep: KeepFood,
    portion_weight: String,
}

#[derive(Clone, Debug)]
enum KeepFood {
    AdHoc,
    SaveFood,
    FoodSaved(ProductId),
}

impl KeepFood {
    fn keeps(&self) -> bool {
        matches!(self, Self::SaveFood | Self::FoodSaved(_))
    }

    fn locked(&self) -> bool {
        matches!(self, Self::FoodSaved(_))
    }

    fn set(&mut self, keep: bool) {
        if self.locked() {
            return;
        }
        *self = if keep { Self::SaveFood } else { Self::AdHoc };
    }
}

#[derive(Clone, Debug, Default)]
struct Form {
    name: String,
    brand: String,
    categories: Vec<String>,
    category_query: String,
    suggestions: Vec<CategorySuggestion>,
    ticket: u32,
    default_quantity: String,
    default_unit: String,
    nutrients: Vec<Row>,
    servings: Vec<Row>,
    source_url: Option<String>,
    barcode: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq)]
struct Row {
    key: String,
    amount: String,
    /// The amount as saved. Rows from before the limits may exceed them and must stay savable.
    saved: Option<String>,
}

impl Row {
    fn new(key: &str) -> Self {
        Self {
            key: key.into(),
            ..Self::default()
        }
    }

    fn is_blank(&self) -> bool {
        self.key.trim().is_empty() || self.amount.trim().is_empty()
    }

    fn read(&self, max: Decimal) -> Result<Decimal, AmountError> {
        let max = if self.saved.as_ref() == Some(&self.amount) {
            Decimal::MAX
        } else {
            max
        };
        amount::parse_input(&self.amount, max)
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum FoodEditorEvent {
    Name(String),
    Brand(String),
    CategoryQuery(String),
    /// Replaces them all, for a form with one text field.
    Categories(String),
    AddCategory(String),
    RemoveCategory(String),
    DefaultQuantity(String),
    DefaultUnit(String),
    NutrientCode {
        index: u32,
        code: String,
    },
    NutrientAmount {
        index: u32,
        amount: String,
    },
    AddNutrient,
    RemoveNutrient(u32),
    ServingUnit {
        index: u32,
        unit: String,
    },
    ServingGrams {
        index: u32,
        grams: String,
    },
    AddServing,
    RemoveServing(u32),
    LogDate(String),
    LogSlot(Option<MealSlot>),
    LogAmount(String),
    LogUnit(String),
    LogNotes(String),
    KeepFood(bool),
    PortionWeight(String),
    Submit,
    Reload,
    #[serde(skip)]
    #[facet(skip)]
    CategoryElapsed(u32),
    #[serde(skip)]
    #[facet(skip)]
    Suggested(u32, #[facet(opaque)] Reply<Items<CategorySuggestion>>),
    #[serde(skip)]
    #[facet(skip)]
    Saved(#[facet(opaque)] Reply<Created>),
    #[serde(skip)]
    #[facet(skip)]
    Logged(#[facet(opaque)] Reply<FoodLog>),
}
pub type Event = FoodEditorEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
#[repr(C)]
pub enum FoodEditorMode {
    Create,
    Edit { id: String },
    Log,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct FoodEditorView {
    pub status: Status,
    pub mode: FoodEditorMode,
    pub name: String,
    pub brand: String,
    pub categories: Vec<String>,
    pub category_query: String,
    pub category_suggestions: Vec<Choice>,
    pub default_quantity: String,
    pub default_unit: String,
    pub default_units: Vec<Choice>,
    pub nutrients: Vec<RowView>,
    pub nutrient_choices: Vec<Choice>,
    pub servings: Vec<RowView>,
    pub units: Vec<UnitView>,
    pub barcode: Option<String>,
    /// The nutrients or units to choose from did not load.
    pub catalog_problem: Option<Problem>,
    pub log: Option<LogView>,
    pub food_locked: bool,
    /// Whether everything typed is valid.
    pub complete: bool,
    pub busy: bool,
    pub error: Option<String>,
    pub conflict: bool,
}
pub type View = FoodEditorView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct FoodEditorRowView {
    pub key: String,
    pub label: String,
    pub amount: String,
    pub unit: String,
    pub required: bool,
}
pub type RowView = FoodEditorRowView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct LogView {
    pub date: String,
    pub slot: Option<MealSlot>,
    pub slots: Vec<Choice>,
    pub amount: String,
    pub unit: String,
    pub notes: String,
    pub keep_food: bool,
    pub portion_weight: String,
}

fn at(rows: &mut [Row], index: u32) -> Option<&mut Row> {
    rows.get_mut(index as usize)
}

fn remove(rows: &mut Vec<Row>, index: u32) {
    if (index as usize) < rows.len() {
        rows.remove(index as usize);
    }
}

type Checked<T> = Result<T, String>;

impl Form {
    /// The web starts a new food with one empty row, and lets a food leave the core nutrients out.
    fn new_food(shell: Shell) -> Self {
        if shell.is_native() {
            Self::blank()
        } else {
            Self {
                nutrients: vec![Row::default()],
                ..Self::default()
            }
        }
    }

    fn blank() -> Self {
        Self {
            nutrients: CORE.map(Row::new).into(),
            ..Self::default()
        }
    }

    fn of(food: &Product, shell: Shell) -> Self {
        let row = |key: &str, amount: String| Row {
            key: key.into(),
            saved: Some(amount.clone()),
            amount,
        };
        let mut nutrients: Vec<Row> = food
            .nutrients
            .iter()
            .map(|n| row(&n.code, n.amount_per_100g.to_string()))
            .collect();
        if shell.is_native() {
            nutrients.extend(
                CORE.into_iter()
                    .filter(|c| !food.nutrients.iter().any(|n| n.code == *c))
                    .map(Row::new),
            );
            nutrients.sort_by_key(|row| nutrition::rank(&row.key));
        } else if nutrients.is_empty() {
            nutrients.push(Row::default());
        }
        Self {
            name: food.name.clone(),
            brand: food.brand.clone().unwrap_or_default(),
            categories: food.categories.iter().map(|c| c.to_lowercase()).collect(),
            default_quantity: food
                .default_portion
                .as_ref()
                .map(|portion| portion.amount.to_string())
                .unwrap_or_default(),
            default_unit: food
                .default_portion
                .as_ref()
                .map(|portion| portion.unit.clone())
                .unwrap_or_default(),
            nutrients,
            servings: food
                .servings
                .iter()
                .map(|s| row(&s.unit, s.grams_per_unit.to_string()))
                .collect(),
            source_url: food.source_url.clone(),
            barcode: food.barcode.clone(),
            ..Self::default()
        }
    }

    fn checked_name(&self, ctx: &Ctx, missing: &str) -> Checked<String> {
        non_blank(&self.name).ok_or_else(|| ctx.t(missing))
    }

    fn checked_nutrients(&self, ctx: &Ctx, required: &[&str]) -> Checked<Vec<(String, Decimal)>> {
        if self
            .nutrients
            .iter()
            .any(|r| r.key.trim().is_empty() && !r.amount.trim().is_empty())
        {
            return Err(ctx.t("FoodEditorErrorSelectNutrient"));
        }
        let entered: Vec<&Row> = self.nutrients.iter().filter(|r| !r.is_blank()).collect();
        if unique_by(&entered, |r| r.key.clone()).len() < entered.len() {
            return Err(ctx.t("FoodEditorErrorDuplicateNutrient"));
        }
        if let Some(code) = required
            .iter()
            .find(|code| !entered.iter().any(|r| r.key == **code))
        {
            let message = if ctx.is_native() {
                "NutrientMissing"
            } else {
                "FoodEditorErrorNutrientRequired"
            };
            return Err(ctx.tf(message, &[&nutrition::label(ctx.lang, code)]));
        }
        entered
            .into_iter()
            .map(|row| {
                let label = nutrition::label(ctx.lang, &row.key);
                row.read(MAX_NUTRIENT)
                    .map(|v| (row.key.clone(), v))
                    .map_err(|e| {
                        ctx.tf(
                            if e == AmountError::TooLarge {
                                "NutrientTooLarge"
                            } else {
                                "NutrientInvalid"
                            },
                            &[&label],
                        )
                    })
            })
            .collect()
    }

    fn checked_servings(&self, ctx: &Ctx) -> Checked<Vec<ServingWrite>> {
        let entered: Vec<&Row> = self.servings.iter().filter(|r| !r.is_blank()).collect();
        for (i, row) in entered.iter().enumerate() {
            if entered[..i].iter().any(|r| r.key.trim() == row.key.trim()) {
                return Err(ctx.tf("CustomFoodDuplicateServingUnit", &[row.key.trim()]));
            }
        }
        entered
            .into_iter()
            .map(|row| match row.read(MAX_QUANTITY) {
                Ok(grams) if !grams.is_zero() => Ok(ServingWrite {
                    unit: row.key.trim().into(),
                    grams_per_unit: grams,
                }),
                _ => Err(ctx.tf("CustomFoodInvalidServingGrams", &[&row.amount])),
            })
            .collect()
    }

    fn checked_portion(
        &self,
        ctx: &Ctx,
        servings: &[ServingWrite],
    ) -> Checked<Option<DefaultPortion>> {
        match (
            non_blank(&self.default_quantity),
            non_blank(&self.default_unit),
        ) {
            (None, None) => Ok(None),
            (Some(quantity), Some(unit))
                if unit == "g" || servings.iter().any(|s| s.unit == unit) =>
            {
                amount::parse_positive(&quantity, MAX_QUANTITY)
                    .map(|v| Some(DefaultPortion::new(amount::canonical_decimal(v), unit)))
                    .map_err(|_| ctx.t("CustomFoodInvalidDefaultPortion"))
            }
            _ => Err(ctx.t("CustomFoodInvalidDefaultPortion")),
        }
    }

    fn food(&self, ctx: &Ctx, expected: Option<String>) -> Checked<FoodWrite> {
        let (missing_name, required): (_, &[&str]) = if ctx.is_native() {
            ("FoodEditorErrorFoodNameRequired", &CORE)
        } else {
            ("CustomFoodNameRequired", &[])
        };
        let name = self.checked_name(ctx, missing_name)?;
        let nutrients = self.checked_nutrients(ctx, required)?;
        let servings = self.checked_servings(ctx)?;
        let portion = self.checked_portion(ctx, &servings)?;
        Ok(self.write(name, nutrients, servings, portion, expected))
    }

    fn write(
        &self,
        name: String,
        nutrients: Vec<(String, Decimal)>,
        servings: Vec<ServingWrite>,
        default_portion: Option<DefaultPortion>,
        expected_updated_at: Option<String>,
    ) -> FoodWrite {
        FoodWrite {
            name,
            brand: non_blank(&self.brand),
            categories: self.categories.clone(),
            default_portion,
            nutrients: nutrients
                .into_iter()
                .map(|(code, amount_per_100g)| FoodNutrientWrite {
                    code,
                    amount_per_100g,
                })
                .collect(),
            servings,
            source_url: self.source_url.clone(),
            barcode: self.barcode.clone(),
            expected_updated_at,
        }
    }
}

impl LogFields {
    fn checked(&self, ctx: &Ctx) -> Checked<(LocalDate, Quantity, Decimal)> {
        let date = self
            .date
            .trim()
            .parse()
            .map_err(|_| ctx.t("FoodEditorErrorInvalidDate"))?;
        let unit = non_blank(&self.quantity.unit).ok_or_else(|| ctx.t("FoodLogAmountRequired"))?;
        let amount = amount::parse_positive(&self.quantity.amount, MAX_QUANTITY)
            .map_err(|e| ctx.t(amount_error(e)))?;
        Ok((date, Quantity::new(amount::canonical(amount), unit), amount))
    }

    /// The typed nutrients are totals for the logged portion, so its weight turns them into the
    /// per 100 g values a food stores.
    fn kept_food(&self, ctx: &Ctx, form: &Form) -> Checked<FoodWrite> {
        let (_, quantity, amount) = self.checked(ctx)?;
        let name = form.checked_name(ctx, "FoodEditorErrorFoodNameRequired")?;
        let nutrients = form.checked_nutrients(ctx, &CORE)?;
        let mut servings = form.checked_servings(ctx)?;
        // An amount in grams, or in a serving with a known weight, already says it.
        let known = nutrition::mass_grams(&quantity.unit)
            .or_else(|| {
                let serving = servings.iter().find(|s| s.unit == quantity.unit)?;
                Some(serving.grams_per_unit)
            })
            .and_then(|grams| grams.checked_mul(amount))
            .filter(|weight| !weight.is_zero());
        let weight = match amount::parse_positive(&self.portion_weight, MAX_QUANTITY) {
            Ok(weight) => weight,
            Err(AmountError::Missing) => {
                known.ok_or_else(|| ctx.t("FoodEditorErrorPortionWeightRequired"))?
            }
            Err(_) => {
                return Err(ctx.tf(
                    "FoodEditorErrorNumberGreaterThanZero",
                    &[&ctx.t("FoodEditorLabelPortionWeight")],
                ));
            }
        };
        let too_large = || ctx.t("FoodEditorErrorPortionTooLarge");
        let per_100g = |total: Decimal| {
            let value = total
                .checked_mul(Decimal::ONE_HUNDRED)?
                .checked_div(weight)?;
            Some(amount::round(value, amount::SCALE)).filter(|v| *v <= MAX_NUTRIENT)
        };
        let nutrients = nutrients
            .into_iter()
            .map(|(code, total)| Some((code, per_100g(total)?)))
            .collect::<Option<Vec<_>>>()
            .ok_or_else(too_large)?;
        if !nutrition::is_mass_unit(&quantity.unit)
            && !servings.iter().any(|s| s.unit == quantity.unit)
        {
            let grams = weight
                .checked_div(amount)
                .map(|g| amount::round(g, amount::SCALE));
            let grams_per_unit = grams
                .filter(|g| !g.is_zero() && *g <= MAX_QUANTITY)
                .ok_or_else(too_large)?;
            servings.push(ServingWrite {
                unit: quantity.unit.clone(),
                grams_per_unit,
            });
        }
        Ok(form.write(
            name,
            nutrients,
            servings,
            Some(DefaultPortion::new(
                amount::canonical_decimal(amount),
                quantity.unit.clone(),
            )),
            None,
        ))
    }

    fn ad_hoc(&self, ctx: &Ctx, form: &Form) -> Checked<NewAdHocLog> {
        let (log_date, quantity, _) = self.checked(ctx)?;
        let name = form.checked_name(ctx, "FoodEditorErrorFoodNameRequired")?;
        let nutrients = form.checked_nutrients(ctx, &CORE)?;
        Ok(NewAdHocLog {
            log_date,
            name,
            brand: non_blank(&form.brand),
            quantity,
            nutrients: nutrients
                .into_iter()
                .map(|(code, v)| Nutrient {
                    unit: nutrient_unit(&ctx.store.nutrients, &code),
                    amount: amount::canonical_decimal(v),
                    code,
                })
                .collect(),
            notes: non_blank(&self.notes),
            meal_slot: self.slot,
            device_timezone: ctx.timezone(),
        })
    }

    fn product_log(&self, ctx: &Ctx, id: ProductId) -> Checked<NewLog> {
        let (log_date, quantity, _) = self.checked(ctx)?;
        Ok(NewLog {
            log_date,
            item: ItemRef::Product(id),
            quantity,
            notes: non_blank(&self.notes),
            meal_slot: self.slot,
            device_timezone: ctx.timezone(),
        })
    }
}

impl Model {
    fn with(mode: Mode, form: Form) -> Self {
        Self {
            mode,
            form,
            save: SaveState::default(),
        }
    }

    pub fn create(shell: Shell) -> Self {
        Self::with(Mode::Create, Form::new_food(shell))
    }

    pub fn edit(id: ProductId) -> Self {
        Self::with(Mode::LoadingEdit(id), Form::default())
    }

    pub fn log(
        date: LocalDate,
        slot: Option<MealSlot>,
        barcode: Option<String>,
        quantity: Quantity,
    ) -> Self {
        let fields = LogFields {
            date: date.to_string(),
            slot,
            quantity,
            notes: String::new(),
            keep: if barcode.is_some() {
                KeepFood::SaveFood
            } else {
                KeepFood::AdHoc
            },
            portion_weight: String::new(),
        };
        Self::with(
            Mode::Log(fields),
            Form {
                barcode,
                ..Form::blank()
            },
        )
    }

    pub fn sync(&mut self, ctx: &mut Ctx) -> Cmd<Event> {
        ctx.need_units(());
        ctx.need_nutrients(());
        if let Mode::LoadingEdit(id) = &self.mode {
            let id = id.clone();
            ctx.need_food(id.clone());
            let filled = ctx
                .store
                .foods
                .get(&id)
                .map(|food| (Form::of(food, ctx.shell), food.updated_at.clone()));
            if let Some((form, updated_at)) = filled {
                self.form = form;
                self.mode = Mode::Edit { id, updated_at };
            }
        }
        Cmd::done()
    }

    pub fn is_dirty(&self) -> bool {
        self.save.is_dirty()
    }

    fn food_locked(&self) -> bool {
        matches!(&self.mode, Mode::Log(fields) if fields.keep.locked())
    }

    pub fn update(&mut self, event: Event, ctx: &mut Ctx) -> Cmd<Event> {
        match event {
            Event::Submit => return self.submit(ctx),
            Event::Reload => {
                let id = match &self.mode {
                    Mode::LoadingEdit(id) | Mode::Edit { id, .. } => Some(id.clone()),
                    Mode::Create | Mode::Log(_) => None,
                };
                if let Some(id) = id {
                    ctx.store.foods.remove(&id);
                    *self = Self::edit(id);
                }
            }
            Event::CategoryElapsed(ticket) => {
                if let Some(query) =
                    non_blank(&self.form.category_query).filter(|_| ticket == self.form.ticket)
                {
                    return ctx
                        .api
                        .categories(&query, move |r| Event::Suggested(ticket, r));
                }
            }
            Event::Suggested(ticket, reply) => {
                let items = reply
                    .map(|r| r.items)
                    .map_err(|e| ctx.failed(e))
                    .unwrap_or_default();
                if ticket == self.form.ticket {
                    self.form.suggestions = items;
                }
            }
            Event::Saved(reply) => return self.saved(reply, ctx),
            Event::Logged(reply) => match reply {
                Ok(log) => {
                    let native = ctx.is_native();
                    ctx.store.log_saved(&log, native);
                    ctx.replace(Route::Diary {
                        date: Some(log.log_date),
                        calendar: None,
                    });
                }
                Err(error) => {
                    let uncertain = error.may_have_saved();
                    let message = ctx.failed_create(error);
                    self.save.fail(if self.food_locked() && !uncertain {
                        ctx.t("FoodLogSavedNotLogged")
                    } else {
                        message
                    });
                }
            },
            _ if self.save.is_saving() => {}
            edit => return self.apply(edit),
        }
        Cmd::done()
    }

    fn apply(&mut self, event: Event) -> Cmd<Event> {
        self.save.edit();
        let locked = self.food_locked();
        if let Mode::Log(log) = &mut self.mode {
            match event {
                Event::LogDate(v) => log.date = v,
                Event::LogSlot(v) => log.slot = v,
                Event::LogAmount(v) => log.quantity.amount = v,
                Event::LogUnit(v) => log.quantity.unit = v,
                Event::LogNotes(v) => log.notes = v,
                Event::KeepFood(v) if !locked => log.keep.set(v),
                Event::PortionWeight(v) if !locked => log.portion_weight = v,
                event if !locked => return self.apply_food(event),
                _ => {}
            }
            return Cmd::done();
        }
        self.apply_food(event)
    }

    fn apply_food(&mut self, event: Event) -> Cmd<Event> {
        let form = &mut self.form;
        match event {
            Event::Name(v) => form.name = v,
            Event::Brand(v) => form.brand = v,
            Event::CategoryQuery(v) => {
                form.category_query = v;
                form.ticket += 1;
                form.suggestions.clear();
                let ticket = form.ticket;
                return after(DEBOUNCE_MS, move || Event::CategoryElapsed(ticket));
            }
            Event::AddCategory(v) => {
                let all = form.categories.drain(..).chain(crate::text::categories(&v));
                form.categories = unique_by(all.collect::<Vec<_>>(), Clone::clone);
                form.category_query.clear();
                form.suggestions.clear();
                form.ticket += 1;
            }
            Event::Categories(v) => {
                form.categories = unique_by(crate::text::categories(&v), Clone::clone);
            }
            Event::RemoveCategory(v) => form.categories.retain(|c| *c != v),
            Event::DefaultQuantity(v) if !form.default_unit.is_empty() => form.default_quantity = v,
            Event::DefaultUnit(unit) => {
                form.default_quantity = match unit.as_str() {
                    "" => String::new(),
                    "g" if form.default_unit == "g" && !form.default_quantity.is_empty() => {
                        form.default_quantity.clone()
                    }
                    "g" => "100".into(),
                    _ => "1".into(),
                };
                form.default_unit = unit;
            }
            Event::NutrientCode { index, code } => {
                at(&mut form.nutrients, index).into_iter().for_each(|r| {
                    *r = Row {
                        amount: r.amount.clone(),
                        ..Row::new(&code)
                    }
                })
            }
            Event::NutrientAmount { index, amount } => at(&mut form.nutrients, index)
                .into_iter()
                .for_each(|r| r.amount = amount.clone()),
            Event::AddNutrient => form.nutrients.push(Row::default()),
            Event::RemoveNutrient(index) => remove(&mut form.nutrients, index),
            Event::ServingUnit { index, unit } => {
                if let Some(row) = at(&mut form.servings, index) {
                    if !row.key.is_empty() && row.key == form.default_unit {
                        form.default_unit = unit.clone();
                    }
                    row.key = unit;
                }
            }
            Event::ServingGrams { index, grams } => at(&mut form.servings, index)
                .into_iter()
                .for_each(|r| r.amount = grams.clone()),
            Event::AddServing => form.servings.push(Row::default()),
            Event::RemoveServing(index) => {
                remove(&mut form.servings, index);
                if form.default_unit != "g"
                    && !form.servings.iter().any(|s| s.key == form.default_unit)
                {
                    (form.default_unit, form.default_quantity) = Default::default();
                }
            }
            _ => {}
        }
        Cmd::done()
    }

    fn is_complete(&self, ctx: &Ctx) -> bool {
        match &self.mode {
            Mode::Log(log) if log.keep.locked() => log.checked(ctx).is_ok(),
            Mode::Log(log) if log.keep.keeps() => log.kept_food(ctx, &self.form).is_ok(),
            Mode::Log(log) => log.ad_hoc(ctx, &self.form).is_ok(),
            Mode::Create | Mode::LoadingEdit(_) | Mode::Edit { .. } => {
                self.form.food(ctx, None).is_ok()
            }
        }
    }

    fn submit(&mut self, ctx: &mut Ctx) -> Cmd<Event> {
        if self.save.is_saving() || !self.mode.loaded() {
            return Cmd::done();
        }
        let request = match &self.mode {
            Mode::Create => self
                .form
                .food(ctx, None)
                .map(|food| ctx.api.create_food(&food, Event::Saved)),
            Mode::Edit { id, updated_at } => self
                .form
                .food(ctx, Some(updated_at.clone()))
                .map(|food| ctx.api.update_food(id.clone(), &food, Event::Saved)),
            Mode::LoadingEdit(_) => return Cmd::done(),
            Mode::Log(log) => match &log.keep {
                KeepFood::FoodSaved(id) => log
                    .product_log(ctx, id.clone())
                    .map(|log| ctx.api.create_log(&log, Event::Logged)),
                KeepFood::SaveFood => log
                    .kept_food(ctx, &self.form)
                    .map(|food| ctx.api.create_food(&food, Event::Saved)),
                KeepFood::AdHoc => log
                    .ad_hoc(ctx, &self.form)
                    .map(|log| ctx.api.create_ad_hoc_log(&log, Event::Logged)),
            },
        };
        match request {
            Ok(request) => {
                self.save.begin();
                request
            }
            Err(message) => {
                self.save.fail(message);
                Cmd::done()
            }
        }
    }

    fn saved(&mut self, reply: Reply<Created>, ctx: &mut Ctx) -> Cmd<Event> {
        let id = match reply {
            Ok(created) => created.id,
            Err(error) => {
                let conflict = error.is_conflict();
                let message = ctx.failed(error);
                self.save.fail_conflict(message, conflict);
                return Cmd::done();
            }
        };
        ctx.store.food_changed(&id);
        if let Mode::Log(log) = &mut self.mode {
            log.keep = KeepFood::FoodSaved(id);
            self.save.settle();
            return self.submit(ctx);
        }
        ctx.replace(Route::CustomFood(id));
        Cmd::done()
    }

    pub fn view(&self, ctx: &Ctx) -> View {
        let form = &self.form;
        let units = ctx.units();
        let status = match &self.mode {
            Mode::LoadingEdit(id) => match ctx.store.foods.load(id) {
                Load::Failed(error) => Status::Failed(ctx.problem(error)),
                _ => Status::Loading,
            },
            Mode::Create | Mode::Edit { .. } | Mode::Log(_) => Status::Ready,
        };
        let row = |row: &Row, label, unit: String| RowView {
            key: row.key.clone(),
            label,
            amount: row.amount.clone(),
            unit,
            required: CORE.contains(&row.key.as_str()),
        };
        let mut catalog: Vec<&NutrientDef> =
            ctx.store.nutrients.get(&()).into_iter().flatten().collect();
        if ctx.is_native() {
            catalog.sort_by_key(|d| nutrition::rank(&d.code));
        }
        let name = |code: &str| {
            let server_name = catalog.iter().find(|d| d.code == code);
            nutrition::name(ctx, code, server_name.map_or("", |d| &d.name))
        };
        let unit_label = |code: String| {
            let known = unit_choices(&units, "")
                .into_iter()
                .find(|u| u.code == code);
            let label = known.filter(|_| !ctx.is_native()).map(|u| u.label);
            (code.clone(), label.unwrap_or(code))
        };
        let default_units = [
            ("".to_owned(), ctx.t("FoodEditorNoDefault")),
            (
                "g".to_owned(),
                if ctx.is_native() {
                    "g".to_owned()
                } else {
                    ctx.t("FoodEditorGrams")
                },
            ),
        ]
        .into_iter()
        .chain(
            form.servings
                .iter()
                .filter_map(|s| non_blank(&s.key))
                .map(unit_label),
        )
        .map(|(code, label)| Choice { code, label });
        View {
            status,
            mode: match &self.mode {
                Mode::Create => FoodEditorMode::Create,
                Mode::LoadingEdit(id) | Mode::Edit { id, .. } => {
                    FoodEditorMode::Edit { id: id.to_string() }
                }
                Mode::Log(_) => FoodEditorMode::Log,
            },
            name: form.name.clone(),
            brand: form.brand.clone(),
            categories: form.categories.clone(),
            category_query: form.category_query.clone(),
            category_suggestions: form
                .suggestions
                .iter()
                .filter(|s| !form.categories.contains(&s.value))
                .map(|s| Choice {
                    code: s.value.clone(),
                    label: ctx.tf("FoodEditorUses", &[&s.count.to_string()]),
                })
                .collect(),
            default_quantity: form.default_quantity.clone(),
            default_unit: form.default_unit.clone(),
            default_units: unique_by(default_units, |c| c.code.clone()),
            nutrients: form
                .nutrients
                .iter()
                .map(|r| row(r, name(&r.key), nutrient_unit(&ctx.store.nutrients, &r.key)))
                .collect(),
            nutrient_choices: catalog
                .iter()
                .filter(|d| !form.nutrients.iter().any(|r| r.key == d.code))
                .map(|d| Choice {
                    code: d.code.clone(),
                    label: name(&d.code),
                })
                .collect(),
            servings: form
                .servings
                .iter()
                .map(|r| row(r, r.key.clone(), "g".into()))
                .collect(),
            units: unit_choices(&units, ""),
            barcode: form.barcode.clone(),
            catalog_problem: [
                ctx.store.nutrients.load(&()).error(),
                ctx.store.units.load(&()).error(),
            ]
            .into_iter()
            .flatten()
            .next()
            .map(|error| ctx.problem(error)),
            log: match &self.mode {
                Mode::Log(log) => Some(LogView {
                    date: log.date.clone(),
                    slot: log.slot,
                    slots: slot_choices(ctx),
                    amount: log.quantity.amount.clone(),
                    unit: log.quantity.unit.clone(),
                    notes: log.notes.clone(),
                    keep_food: log.keep.keeps(),
                    portion_weight: log.portion_weight.clone(),
                }),
                _ => None,
            },
            food_locked: self.food_locked(),
            complete: self.mode.loaded() && self.is_complete(ctx),
            busy: self.save.is_saving(),
            error: self.save.error().map(str::to_owned),
            conflict: self.save.conflict(),
        }
    }
}
