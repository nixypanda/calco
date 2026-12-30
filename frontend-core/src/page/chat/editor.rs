//! Edits one row of the assistant's card.
use crate::{
    amount,
    chat::{CardFood, CardItem, CardLog, Draft, DraftNutrient, draft_amount, unit_of},
    ctx::Ctx,
    form::{Choice, slot_choices},
    model::{DefaultPortion, MealSlot, Serving},
    nutrition::{self, CORE, Nutrient},
    scanner::{digits, is_barcode},
    text::{categories, non_blank, unique_by},
};
use facet::Facet;
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize};
use std::borrow::Cow;

const MAX_SERVING_GRAMS: Decimal = Decimal::from_parts(100_000, 0, 0, false, 0);

#[derive(Debug)]
pub struct Editor {
    subject: Subject,
    form: Form,
    error: Option<String>,
}

#[derive(Debug)]
enum Subject {
    Food(FoodEditor),
    Log(LogEditor),
}

#[derive(Debug)]
struct Form {
    name: String,
    brand: String,
    nutrients: Vec<Field>,
}

#[derive(Debug)]
struct FoodEditor {
    base: CardFood,
    servings: Vec<(String, String)>,
    categories: String,
    default_quantity: String,
    default_unit: String,
    barcode: String,
}

#[derive(Debug)]
struct LogEditor {
    base: CardLog,
    amount: String,
    /// The amount the nutrient values belong to. Typing "1" on the way to "150" must not lose it.
    scaled_for: Option<Decimal>,
    date: String,
    slot: Option<MealSlot>,
}

#[derive(Debug)]
struct Field {
    code: String,
    unit: String,
    value: FieldValue,
}

/// Either the exact value the server sent, whose text is rounded for display, or the raw text
/// the user typed, whose exact value is parsed from it.
#[derive(Debug)]
enum FieldValue {
    Exact(Option<Decimal>),
    Typed(String),
}

impl Field {
    fn new(code: impl Into<String>, unit: impl Into<String>, value: Option<Decimal>) -> Self {
        Self {
            code: code.into(),
            unit: unit.into(),
            value: FieldValue::Exact(value),
        }
    }

    fn code(&self) -> &str {
        &self.code
    }

    fn unit(&self) -> &str {
        &self.unit
    }

    fn exact(&self) -> Option<Decimal> {
        match &self.value {
            FieldValue::Exact(value) => value.and_then(draft_amount),
            FieldValue::Typed(text) => amount::parse(text),
        }
    }

    fn text(&self) -> Cow<'_, str> {
        match &self.value {
            FieldValue::Exact(Some(value)) => Cow::Owned(amount::trimmed(*value, 2)),
            FieldValue::Exact(None) => Cow::Borrowed(""),
            FieldValue::Typed(text) => Cow::Borrowed(text),
        }
    }

    fn type_text(&mut self, text: String) {
        self.value = FieldValue::Typed(text);
    }

    fn scale(&mut self, now: Decimal, before: Decimal) {
        let scaled = self
            .exact()
            .and_then(|value| value.checked_mul(now)?.checked_div(before));
        self.value = FieldValue::Exact(scaled);
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum ChatEditorEvent {
    Name(String),
    Brand(String),
    Amount(String),
    Nutrient { code: String, text: String },
    AddNutrient(String),
    AddServing,
    ServingUnit { index: u32, unit: String },
    ServingGrams { index: u32, grams: String },
    RemoveServing(u32),
    Categories(String),
    DefaultQuantity(String),
    DefaultUnit(String),
    Barcode(String),
    Date(String),
    Slot(Option<MealSlot>),
    Done,
    Cancel,
    Remove,
}
pub type Event = ChatEditorEvent;

pub enum Outcome {
    Open,
    Food(CardFood),
    Log(CardLog),
    Remove,
    Cancel,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ChatEditorView {
    pub is_food: bool,
    pub can_edit_values: bool,
    pub name: String,
    pub brand: String,
    pub nutrients: Vec<FieldView>,
    pub nutrient_choices: Vec<Choice>,
    pub servings: Vec<Choice>,
    pub categories: String,
    pub default_quantity: String,
    pub default_unit: String,
    pub portion_units: Vec<String>,
    pub barcode: String,
    pub amount: String,
    pub amount_unit: String,
    pub date: String,
    pub slot: Option<MealSlot>,
    pub slots: Vec<Choice>,
    pub error: Option<String>,
}
pub type View = ChatEditorView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct FieldView {
    pub code: String,
    pub label: String,
    pub unit: String,
    pub text: String,
}

fn positive(raw: &str) -> Option<Decimal> {
    amount::parse(raw).filter(|v| !v.is_zero())
}

impl FoodEditor {
    fn portion_units(&self) -> Vec<String> {
        unique_by(
            ["g".to_owned()]
                .into_iter()
                .chain(self.servings.iter().filter_map(|(u, _)| non_blank(u))),
            Clone::clone,
        )
    }
}

impl LogEditor {
    fn scale(&mut self, nutrients: &mut [Field]) {
        if let (Some(now), Some(before)) = (positive(&self.amount), self.scaled_for) {
            for field in nutrients {
                field.scale(now, before);
            }
            self.scaled_for = Some(now);
        }
    }
}

impl Editor {
    pub fn food(food: &CardFood) -> Self {
        let draft = &food.draft;
        let mut nutrients: Vec<Field> = draft
            .nutrients
            .iter()
            .map(|n| Field::new(&n.code, &unit_of(&n.code), draft_amount(n.amount_per_100g)))
            .collect();
        nutrients.extend(
            CORE.into_iter()
                .filter(|c| !draft.nutrients.iter().any(|n| n.code == *c))
                .map(|c| Field::new(c, &unit_of(c), None)),
        );
        Self {
            subject: Subject::Food(FoodEditor {
                base: food.clone(),
                servings: draft
                    .servings
                    .iter()
                    .map(|s| (s.unit.clone(), s.grams_per_unit.to_string()))
                    .collect(),
                categories: draft.categories.join(", "),
                default_quantity: draft
                    .default_portion
                    .as_ref()
                    .map(|portion| portion.amount.to_string())
                    .unwrap_or_default(),
                default_unit: draft
                    .default_portion
                    .as_ref()
                    .map(|portion| portion.unit.clone())
                    .unwrap_or_else(|| "g".into()),
                barcode: draft.barcode.clone().unwrap_or_default(),
            }),
            form: Form {
                name: draft.name.clone(),
                brand: draft.brand.clone().unwrap_or_default(),
                nutrients,
            },
            error: None,
        }
    }

    pub fn log(log: &CardLog) -> Self {
        let nutrients = log
            .nutrients
            .iter()
            .map(|n| Field::new(&n.code, &n.unit, draft_amount(n.amount)))
            .collect();
        Self {
            subject: Subject::Log(LogEditor {
                base: log.clone(),
                amount: log.quantity.amount.clone(),
                scaled_for: positive(&log.quantity.amount),
                date: log.log_date.to_string(),
                slot: log.meal_slot,
            }),
            form: Form {
                name: log.name.clone(),
                brand: log.brand.clone().unwrap_or_default(),
                nutrients,
            },
            error: None,
        }
    }

    fn can_edit_values(&self) -> bool {
        match &self.subject {
            Subject::Food(_) => true,
            Subject::Log(log) => log.base.item == CardItem::OneOff,
        }
    }

    fn portion_units(&self) -> Vec<String> {
        match &self.subject {
            Subject::Food(food) => food.portion_units(),
            Subject::Log(_) => vec!["g".into()],
        }
    }

    pub fn update(&mut self, event: Event, ctx: &Ctx) -> Outcome {
        self.error = None;
        match event {
            Event::Name(v) => self.form.name = v,
            Event::Brand(v) => self.form.brand = v,
            Event::Amount(v) => {
                if let Subject::Log(log) = &mut self.subject {
                    log.amount = v;
                    log.scale(&mut self.form.nutrients);
                }
            }
            Event::Nutrient { code, text } => {
                if let Some(field) = self.form.nutrients.iter_mut().find(|f| f.code() == code) {
                    field.type_text(text);
                }
            }
            Event::AddNutrient(code) if !self.form.nutrients.iter().any(|f| f.code() == code) => {
                self.form
                    .nutrients
                    .push(Field::new(&code, &unit_of(&code), None))
            }
            Event::AddNutrient(_) => {}
            Event::AddServing => {
                if let Subject::Food(food) = &mut self.subject {
                    food.servings.push(Default::default());
                }
            }
            Event::ServingUnit { index, unit } => {
                if let Subject::Food(food) = &mut self.subject
                    && let Some(serving) = food.servings.get_mut(index as usize)
                {
                    if serving.0 == food.default_unit {
                        food.default_unit = unit.clone();
                    }
                    serving.0 = unit;
                }
            }
            Event::ServingGrams { index, grams } => {
                if let Subject::Food(food) = &mut self.subject
                    && let Some(serving) = food.servings.get_mut(index as usize)
                {
                    serving.1 = grams;
                }
            }
            Event::RemoveServing(index) => {
                if let Subject::Food(food) = &mut self.subject {
                    if (index as usize) < food.servings.len() {
                        food.servings.remove(index as usize);
                    }
                    if !food.portion_units().contains(&food.default_unit) {
                        food.default_unit = "g".into();
                        food.default_quantity.clear();
                    }
                }
            }
            Event::Categories(v) => {
                if let Subject::Food(food) = &mut self.subject {
                    food.categories = v;
                }
            }
            Event::DefaultQuantity(v) => {
                if let Subject::Food(food) = &mut self.subject {
                    food.default_quantity = v;
                }
            }
            Event::DefaultUnit(v) => {
                if let Subject::Food(food) = &mut self.subject {
                    food.default_unit = v;
                }
            }
            Event::Barcode(v) => {
                if let Subject::Food(food) = &mut self.subject {
                    food.barcode = v;
                }
            }
            Event::Date(v) => {
                if let Subject::Log(log) = &mut self.subject {
                    log.date = v;
                }
            }
            Event::Slot(v) => {
                if let Subject::Log(log) = &mut self.subject {
                    log.slot = v;
                }
            }
            Event::Cancel => return Outcome::Cancel,
            Event::Remove => return Outcome::Remove,
            Event::Done => match self.edited(ctx) {
                Ok(outcome) => return outcome,
                Err(message) => self.error = Some(message),
            },
        }
        Outcome::Open
    }

    fn edited(&self, ctx: &Ctx) -> Result<Outcome, String> {
        let name =
            non_blank(&self.form.name).ok_or_else(|| ctx.t("FoodEditorErrorNameRequired"))?;
        let is_food = matches!(self.subject, Subject::Food(_));
        let invalid = |f: &&Field| {
            let text = f.text();
            f.exact().is_none() && (!text.trim().is_empty() || is_food && CORE.contains(&f.code()))
        };
        if let Some(f) = self.form.nutrients.iter().find(invalid) {
            return Err(ctx.tf(
                "ChatErrorInvalidAmount",
                &[&nutrition::label(ctx.lang, f.code())],
            ));
        }
        let long = |s: &str, max| s.chars().count() > max;
        match &self.subject {
            Subject::Food(food) => {
                let categories = categories(&food.categories);
                if long(&name, 500)
                    || long(&self.form.brand, 500)
                    || categories.len() > 50
                    || categories.iter().any(|c| long(c, 200))
                    || food.servings.len() > 50
                    || food.servings.iter().any(|(u, _)| long(u, 100))
                {
                    return Err(ctx.t("ChatErrorTooMuchText"));
                }
                self.edited_food(ctx, &name, categories, food.base.clone())
            }
            Subject::Log(log) => {
                if long(&name, 500) || long(&self.form.brand, 500) {
                    return Err(ctx.t("ChatErrorTooMuchText"));
                }
                self.edited_log(ctx, name, log.base.clone())
            }
        }
    }

    fn edited_food(
        &self,
        ctx: &Ctx,
        name: &str,
        categories: Vec<String>,
        mut food: CardFood,
    ) -> Result<Outcome, String> {
        let Subject::Food(form) = &self.subject else {
            unreachable!("edited_food is only called for a food editor");
        };
        let greater_than_zero =
            |what: &str| ctx.tf("FoodEditorErrorNumberGreaterThanZero", &[what]);
        let mut servings: Vec<Serving> = Vec::new();
        for (unit, grams) in &form.servings {
            let unit = non_blank(unit).ok_or_else(|| ctx.t("ChatErrorServingName"))?;
            if unit == "g" || servings.iter().any(|s| s.unit == unit) {
                return Err(ctx.tf("CustomFoodDuplicateServingUnit", &[&unit]));
            }
            let grams = positive(grams)
                .filter(|g| *g <= MAX_SERVING_GRAMS)
                .ok_or_else(|| greater_than_zero(&unit))?;
            servings.push(Serving {
                unit,
                grams_per_unit: amount::canonical_decimal(grams),
            });
        }
        let default_portion = match non_blank(&form.default_quantity) {
            Some(raw) => Some(DefaultPortion::new(
                positive(&raw)
                    .map(amount::canonical_decimal)
                    .ok_or_else(|| greater_than_zero(&ctx.t("FoodEditorDefaultPortion")))?,
                form.default_unit.trim().to_owned(),
            )),
            None => None,
        };
        let barcode = non_blank(&digits(&form.barcode));
        if barcode.as_deref().is_some_and(|code| !is_barcode(code)) {
            return Err(ctx.t("ChatErrorInvalidBarcode"));
        }
        let before = |code: &str| {
            food.draft
                .nutrients
                .iter()
                .find(|n| n.code == code)
                .and_then(|n| draft_amount(n.amount_per_100g))
        };
        let changed: Vec<String> = self
            .form
            .nutrients
            .iter()
            .filter(|f| f.exact() != before(f.code()))
            .map(|f| f.code().to_owned())
            .collect();
        food.changed_codes = unique_by(
            food.changed_codes
                .drain(..)
                .chain(changed)
                .collect::<Vec<_>>(),
            Clone::clone,
        );
        food.draft = Draft {
            name: name.to_owned(),
            brand: non_blank(&self.form.brand),
            categories,
            default_portion,
            barcode,
            nutrients: self
                .form
                .nutrients
                .iter()
                .filter_map(|f| {
                    Some(DraftNutrient {
                        code: f.code().to_owned(),
                        amount_per_100g: amount::canonical_decimal(f.exact()?),
                    })
                })
                .collect(),
            servings,
        };
        Ok(Outcome::Food(food))
    }

    fn edited_log(&self, ctx: &Ctx, name: String, mut log: CardLog) -> Result<Outcome, String> {
        let Subject::Log(form) = &self.subject else {
            unreachable!("edited_log is only called for a log editor");
        };
        let amount = positive(&form.amount).ok_or_else(|| {
            ctx.tf(
                "FoodEditorErrorNumberGreaterThanZero",
                &[&ctx.t("NutrientTableAmount")],
            )
        })?;
        log.log_date = form
            .date
            .trim()
            .parse()
            .map_err(|_| ctx.t("FoodEditorErrorInvalidDate"))?;
        log.meal_slot = form.slot;
        log.quantity.amount = amount::canonical(amount);
        log.nutrients = self
            .form
            .nutrients
            .iter()
            .filter_map(|f| {
                Some(Nutrient {
                    code: f.code().to_owned(),
                    amount: amount::canonical_decimal(f.exact()?),
                    unit: f.unit().to_owned(),
                })
            })
            .collect();
        if self.can_edit_values() {
            (log.name, log.brand) = (name, non_blank(&self.form.brand));
        }
        Ok(Outcome::Log(log))
    }

    pub fn view(&self, ctx: &Ctx) -> View {
        let catalog = ctx
            .store
            .nutrients
            .get(&())
            .map(Vec::as_slice)
            .unwrap_or_default();
        let mut view = View {
            is_food: matches!(self.subject, Subject::Food(_)),
            can_edit_values: self.can_edit_values(),
            name: self.form.name.clone(),
            brand: self.form.brand.clone(),
            nutrients: self
                .form
                .nutrients
                .iter()
                .map(|f| FieldView {
                    code: f.code().to_owned(),
                    label: nutrition::label(ctx.lang, f.code()),
                    unit: f.unit().to_owned(),
                    text: f.text().into_owned(),
                })
                .collect(),
            nutrient_choices: catalog
                .iter()
                .filter(|d| !self.form.nutrients.iter().any(|f| f.code() == d.code))
                .map(|d| Choice {
                    code: d.code.clone(),
                    label: nutrition::label(ctx.lang, &d.code),
                })
                .collect(),
            servings: Vec::new(),
            categories: String::new(),
            default_quantity: String::new(),
            default_unit: "g".into(),
            portion_units: vec!["g".into()],
            barcode: String::new(),
            amount: String::new(),
            amount_unit: String::new(),
            date: String::new(),
            slot: None,
            slots: slot_choices(ctx),
            error: self.error.clone(),
        };
        match &self.subject {
            Subject::Food(food) => {
                view.servings = food
                    .servings
                    .iter()
                    .map(|(unit, grams)| Choice {
                        code: unit.clone(),
                        label: grams.clone(),
                    })
                    .collect();
                view.categories = food.categories.clone();
                view.default_quantity = food.default_quantity.clone();
                view.default_unit = food.default_unit.clone();
                view.portion_units = self.portion_units();
                view.barcode = food.barcode.clone();
            }
            Subject::Log(log) => {
                view.amount = log.amount.clone();
                view.amount_unit = log.base.quantity.unit.clone();
                view.date = log.date.clone();
                view.slot = log.slot;
            }
        }
        view
    }
}
