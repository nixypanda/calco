//! Edits one row of the assistant's card.
use super::{
    chat_attachments::{digits, is_barcode},
    log_form::{Choice, slot_choices},
};
use crate::{
    amount,
    chat::{CardFood, CardItem, CardLog, Draft, DraftNutrient, unit_of},
    ctx::Ctx,
    model::{MealSlot, Serving},
    nutrition::{self, CORE, Nutrient},
    text::{categories, non_blank, unique_by},
};
use facet::Facet;
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize};

const MAX_SERVING_GRAMS: Decimal = Decimal::from_parts(100_000, 0, 0, false, 0);

#[derive(Debug)]
pub struct Editor {
    subject: Subject,
    name: String,
    brand: String,
    nutrients: Vec<Field>,
    servings: Vec<(String, String)>,
    categories: String,
    default_quantity: String,
    default_unit: String,
    barcode: String,
    amount: String,
    /// The amount the nutrient values belong to. Typing "1" on the way to "150" must not lose it.
    scaled_for: Option<Decimal>,
    date: String,
    slot: Option<MealSlot>,
    error: Option<String>,
}

#[derive(Debug)]
enum Subject {
    Food(CardFood),
    Log(CardLog),
}

#[derive(Debug)]
struct Field {
    code: String,
    unit: String,
    /// Exact, while `text` is rounded for display.
    value: Option<Decimal>,
    text: String,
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

fn field(code: &str, unit: &str, value: Option<Decimal>) -> Field {
    Field {
        code: code.into(),
        unit: unit.into(),
        value,
        text: value.map(|v| amount::trimmed(v, 2)).unwrap_or_default(),
    }
}

fn positive(raw: &str) -> Option<Decimal> {
    amount::parse(raw).filter(|v| !v.is_zero())
}

impl Editor {
    fn new(subject: Subject, name: &str, brand: &Option<String>, nutrients: Vec<Field>) -> Self {
        Self {
            subject,
            name: name.into(),
            brand: brand.clone().unwrap_or_default(),
            nutrients,
            servings: Vec::new(),
            categories: String::new(),
            default_quantity: String::new(),
            default_unit: "g".into(),
            barcode: String::new(),
            amount: String::new(),
            scaled_for: None,
            date: String::new(),
            slot: None,
            error: None,
        }
    }

    pub fn food(food: &CardFood) -> Self {
        let draft = &food.draft;
        let mut nutrients: Vec<Field> = draft
            .nutrients
            .iter()
            .map(|n| {
                field(
                    &n.code,
                    &unit_of(&n.code),
                    amount::parse(&n.amount_per_100g),
                )
            })
            .collect();
        nutrients.extend(
            CORE.into_iter()
                .filter(|c| !draft.nutrients.iter().any(|n| n.code == *c))
                .map(|c| field(c, &unit_of(c), None)),
        );
        Self {
            servings: draft
                .servings
                .iter()
                .map(|s| (s.unit.clone(), s.grams_per_unit.clone()))
                .collect(),
            categories: draft.categories.join(", "),
            default_quantity: draft.default_quantity.clone().unwrap_or_default(),
            default_unit: draft.default_unit.clone().unwrap_or_else(|| "g".into()),
            barcode: draft.barcode.clone().unwrap_or_default(),
            ..Self::new(
                Subject::Food(food.clone()),
                &draft.name,
                &draft.brand,
                nutrients,
            )
        }
    }

    pub fn log(log: &CardLog) -> Self {
        let nutrients = log
            .nutrients
            .iter()
            .map(|n| field(&n.code, &n.unit, amount::parse(&n.amount)))
            .collect();
        Self {
            amount: log.quantity.amount.clone(),
            scaled_for: positive(&log.quantity.amount),
            date: log.log_date.to_string(),
            slot: log.meal_slot,
            ..Self::new(Subject::Log(log.clone()), &log.name, &log.brand, nutrients)
        }
    }

    fn can_edit_values(&self) -> bool {
        match &self.subject {
            Subject::Food(_) => true,
            Subject::Log(log) => log.item == CardItem::OneOff,
        }
    }

    fn portion_units(&self) -> Vec<String> {
        unique_by(
            ["g".to_owned()]
                .into_iter()
                .chain(self.servings.iter().filter_map(|(u, _)| non_blank(u))),
            Clone::clone,
        )
    }

    pub fn update(&mut self, event: Event, ctx: &Ctx) -> Outcome {
        self.error = None;
        match event {
            Event::Name(v) => self.name = v,
            Event::Brand(v) => self.brand = v,
            Event::Amount(v) => {
                self.amount = v;
                self.scale();
            }
            Event::Nutrient { code, text } => {
                if let Some(field) = self.nutrients.iter_mut().find(|f| f.code == code) {
                    (field.value, field.text) = (amount::parse(&text), text);
                }
            }
            Event::AddNutrient(code) if !self.nutrients.iter().any(|f| f.code == code) => {
                self.nutrients.push(field(&code, &unit_of(&code), None))
            }
            Event::AddNutrient(_) => {}
            Event::AddServing => self.servings.push(Default::default()),
            Event::ServingUnit { index, unit } => {
                if let Some(serving) = self.servings.get_mut(index as usize) {
                    if serving.0 == self.default_unit {
                        self.default_unit = unit.clone();
                    }
                    serving.0 = unit;
                }
            }
            Event::ServingGrams { index, grams } => {
                if let Some(serving) = self.servings.get_mut(index as usize) {
                    serving.1 = grams;
                }
            }
            Event::RemoveServing(index) => {
                if (index as usize) < self.servings.len() {
                    self.servings.remove(index as usize);
                }
                if !self.portion_units().contains(&self.default_unit) {
                    (self.default_unit, self.default_quantity) = ("g".into(), String::new());
                }
            }
            Event::Categories(v) => self.categories = v,
            Event::DefaultQuantity(v) => self.default_quantity = v,
            Event::DefaultUnit(v) => self.default_unit = v,
            Event::Barcode(v) => self.barcode = v,
            Event::Date(v) => self.date = v,
            Event::Slot(v) => self.slot = v,
            Event::Cancel => return Outcome::Cancel,
            Event::Remove => return Outcome::Remove,
            Event::Done => match self.edited(ctx) {
                Ok(outcome) => return outcome,
                Err(message) => self.error = Some(message),
            },
        }
        Outcome::Open
    }

    fn scale(&mut self) {
        if let (Some(now), Some(before)) = (positive(&self.amount), self.scaled_for) {
            for f in &mut self.nutrients {
                *f = field(
                    &f.code,
                    &f.unit,
                    f.value
                        .and_then(|v| v.checked_mul(now)?.checked_div(before)),
                );
            }
            self.scaled_for = Some(now);
        }
    }

    fn edited(&self, ctx: &Ctx) -> Result<Outcome, String> {
        let name = non_blank(&self.name).ok_or_else(|| ctx.t("FoodEditorErrorNameRequired"))?;
        let is_food = matches!(self.subject, Subject::Food(_));
        let invalid = |f: &&Field| {
            f.value.is_none()
                && (!f.text.trim().is_empty() || is_food && CORE.contains(&f.code.as_str()))
        };
        if let Some(f) = self.nutrients.iter().find(invalid) {
            return Err(ctx.tf(
                "ChatErrorInvalidAmount",
                &[&nutrition::label(ctx.lang, &f.code)],
            ));
        }
        let categories = categories(&self.categories);
        let long = |s: &str, max| s.chars().count() > max;
        if long(&name, 500)
            || long(&self.brand, 500)
            || categories.len() > 50
            || categories.iter().any(|c| long(c, 200))
            || self.servings.len() > 50
            || self.servings.iter().any(|(u, _)| long(u, 100))
        {
            return Err(ctx.t("ChatErrorTooMuchText"));
        }
        match &self.subject {
            Subject::Food(food) => self.edited_food(ctx, name, categories, food.clone()),
            Subject::Log(log) => self.edited_log(ctx, name, log.clone()),
        }
    }

    fn edited_food(
        &self,
        ctx: &Ctx,
        name: String,
        categories: Vec<String>,
        mut food: CardFood,
    ) -> Result<Outcome, String> {
        let greater_than_zero =
            |what: &str| ctx.tf("FoodEditorErrorNumberGreaterThanZero", &[what]);
        let mut servings: Vec<Serving> = Vec::new();
        for (unit, grams) in &self.servings {
            let unit = non_blank(unit).ok_or_else(|| ctx.t("ChatErrorServingName"))?;
            if unit == "g" || servings.iter().any(|s| s.unit == unit) {
                return Err(ctx.tf("CustomFoodDuplicateServingUnit", &[&unit]));
            }
            let grams = positive(grams)
                .filter(|g| *g <= MAX_SERVING_GRAMS)
                .ok_or_else(|| greater_than_zero(&unit))?;
            servings.push(Serving {
                unit,
                grams_per_unit: amount::canonical(grams),
            });
        }
        let default_quantity = match non_blank(&self.default_quantity) {
            Some(raw) => Some(
                positive(&raw)
                    .map(amount::canonical)
                    .ok_or_else(|| greater_than_zero(&ctx.t("FoodEditorDefaultPortion")))?,
            ),
            None => None,
        };
        let barcode = non_blank(&digits(&self.barcode));
        if barcode.as_deref().is_some_and(|code| !is_barcode(code)) {
            return Err(ctx.t("ChatErrorInvalidBarcode"));
        }
        let before = |code: &str| {
            food.draft
                .nutrients
                .iter()
                .find(|n| n.code == code)
                .and_then(|n| amount::parse(&n.amount_per_100g))
        };
        let changed: Vec<String> = self
            .nutrients
            .iter()
            .filter(|f| f.value != before(&f.code))
            .map(|f| f.code.clone())
            .collect();
        food.changed_codes = unique_by(
            food.changed_codes
                .drain(..)
                .chain(changed)
                .collect::<Vec<_>>(),
            Clone::clone,
        );
        food.draft = Draft {
            name,
            brand: non_blank(&self.brand),
            categories,
            default_unit: default_quantity
                .as_ref()
                .map(|_| self.default_unit.trim().to_owned()),
            default_quantity,
            barcode,
            nutrients: self
                .nutrients
                .iter()
                .filter_map(|f| {
                    Some(DraftNutrient {
                        code: f.code.clone(),
                        amount_per_100g: amount::canonical(f.value?),
                    })
                })
                .collect(),
            servings,
        };
        Ok(Outcome::Food(food))
    }

    fn edited_log(&self, ctx: &Ctx, name: String, mut log: CardLog) -> Result<Outcome, String> {
        let amount = positive(&self.amount).ok_or_else(|| {
            ctx.tf(
                "FoodEditorErrorNumberGreaterThanZero",
                &[&ctx.t("NutrientTableAmount")],
            )
        })?;
        log.log_date = self
            .date
            .trim()
            .parse()
            .map_err(|_| ctx.t("FoodEditorErrorInvalidDate"))?;
        log.meal_slot = self.slot;
        log.quantity.amount = amount::canonical(amount);
        log.nutrients = self
            .nutrients
            .iter()
            .filter_map(|f| {
                Some(Nutrient {
                    code: f.code.clone(),
                    amount: amount::canonical(f.value?),
                    unit: f.unit.clone(),
                })
            })
            .collect();
        if self.can_edit_values() {
            (log.name, log.brand) = (name, non_blank(&self.brand));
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
        View {
            is_food: matches!(self.subject, Subject::Food(_)),
            can_edit_values: self.can_edit_values(),
            name: self.name.clone(),
            brand: self.brand.clone(),
            nutrients: self
                .nutrients
                .iter()
                .map(|f| FieldView {
                    code: f.code.clone(),
                    label: nutrition::label(ctx.lang, &f.code),
                    unit: f.unit.clone(),
                    text: f.text.clone(),
                })
                .collect(),
            nutrient_choices: catalog
                .iter()
                .filter(|d| !self.nutrients.iter().any(|f| f.code == d.code))
                .map(|d| Choice {
                    code: d.code.clone(),
                    label: nutrition::label(ctx.lang, &d.code),
                })
                .collect(),
            servings: self
                .servings
                .iter()
                .map(|(unit, grams)| Choice {
                    code: unit.clone(),
                    label: grams.clone(),
                })
                .collect(),
            categories: self.categories.clone(),
            default_quantity: self.default_quantity.clone(),
            default_unit: self.default_unit.clone(),
            portion_units: self.portion_units(),
            barcode: self.barcode.clone(),
            amount: self.amount.clone(),
            amount_unit: if let Subject::Log(log) = &self.subject {
                log.quantity.unit.clone()
            } else {
                String::new()
            },
            date: self.date.clone(),
            slot: self.slot,
            slots: slot_choices(ctx),
            error: self.error.clone(),
        }
    }
}
