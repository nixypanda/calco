//! The amount, unit, meal and notes fields shared by logging a food, logging a meal and editing a log.
use crate::{
    amount::{self, AmountError, MAX_QUANTITY},
    api::{Cmd, Reply},
    ctx::Ctx,
    date::LocalDate,
    model::*,
    nutrition::{self, Macro, Nutrient, Quantity, Summary, Totals},
    text::{non_blank, unique_by},
};
use facet::Facet;
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Default, PartialEq)]
pub struct LogForm {
    pub quantity: Quantity,
    pub slot: Option<MealSlot>,
    pub notes: String,
    pub edited: bool,
    pub busy: bool,
    pub error: Option<String>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum FormEvent {
    Amount(String),
    Unit(String),
    Quantity(Quantity),
    Slot(Option<MealSlot>),
    Notes(String),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct FormView {
    pub amount: String,
    pub unit: String,
    pub units: Vec<UnitView>,
    pub slot: Option<MealSlot>,
    pub slots: Vec<Choice>,
    pub notes: String,
    pub quick: Vec<QuickAmount>,
    /// What is wrong with the amount as it is now, for forms that say so before saving.
    pub amount_error: Option<String>,
    pub error: Option<String>,
    pub busy: bool,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct UnitView {
    pub code: String,
    pub name: String,
    pub label: String,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Choice {
    pub code: String,
    pub label: String,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct QuickAmount {
    pub label: String,
    pub quantity: Quantity,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct NutritionView {
    pub kcal: String,
    pub dominant: Option<Macro>,
    pub macro_shares: Vec<f64>,
    pub rows: Vec<NutrientView>,
    /// Formatted composition for the shared macro breakdown.
    pub composition: NutritionCompositionView,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct NutritionMacroView {
    /// Grams rounded to one decimal, without the unit, or None when unknown.
    pub grams: Option<String>,
    /// Whole percent of macro calories, or None when there are none.
    pub percent: Option<u8>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct NutritionCompositionView {
    /// False when no nutrient rows are known.
    pub known: bool,
    /// Whole kcal without the unit, or None when the energy row is unknown.
    pub energy: Option<String>,
    pub protein: NutritionMacroView,
    pub carbs: NutritionMacroView,
    pub fat: NutritionMacroView,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct NutrientAmountView {
    pub code: String,
    pub label: String,
    pub amount: String,
    /// The amount without its unit, unrounded.
    pub value: String,
    /// Fixed to two decimals for the web table, or the raw text if unreadable.
    pub display_value: String,
    pub unit: String,
}
pub type NutrientView = NutrientAmountView;

impl LogForm {
    pub fn new(quantity: Quantity, slot: Option<MealSlot>) -> Self {
        Self {
            quantity,
            slot,
            ..Self::default()
        }
    }

    pub fn update(&mut self, event: FormEvent) {
        self.error = None;
        self.edited |= matches!(
            event,
            FormEvent::Amount(_) | FormEvent::Unit(_) | FormEvent::Quantity(_)
        );
        match event {
            FormEvent::Amount(value) => self.quantity.amount = value,
            FormEvent::Unit(value) => self.quantity.unit = value,
            FormEvent::Quantity(value) => self.quantity = value,
            FormEvent::Slot(value) => self.slot = value,
            FormEvent::Notes(value) => self.notes = value,
        }
    }

    /// Fills in the last used amount unless the user already typed one.
    pub fn suggest(&mut self, quantity: Quantity) {
        if !self.edited {
            self.quantity = quantity;
        }
    }

    pub fn checked_quantity(&self) -> Result<Quantity, &'static str> {
        amount::parse_positive(&self.quantity.amount, MAX_QUANTITY)
            .map(|v| Quantity::new(amount::canonical(v), self.quantity.unit.trim()))
            .map_err(amount_error)
    }

    /// Validates and marks the form busy, or shows what is wrong.
    pub fn submit(&mut self, ctx: &Ctx) -> Option<Quantity> {
        if self.busy {
            return None;
        }
        match self.checked_quantity() {
            Ok(quantity) => {
                (self.busy, self.error) = (true, None);
                Some(quantity)
            }
            Err(key) => {
                self.error = Some(ctx.t(key));
                None
            }
        }
    }

    pub fn fail(&mut self, message: String) {
        (self.busy, self.error) = (false, Some(message));
    }

    pub fn new_log(&self, ctx: &Ctx, date: LocalDate, item: ItemRef, quantity: Quantity) -> NewLog {
        NewLog {
            log_date: date,
            device_timezone: ctx.timezone(),
            meal_slot: self.slot,
            item,
            quantity,
            notes: non_blank(&self.notes),
        }
    }

    pub fn view(&self, ctx: &Ctx, units: &[Unit], quick: Vec<Quantity>) -> FormView {
        FormView {
            amount: self.quantity.amount.clone(),
            unit: self.quantity.unit.clone(),
            units: unit_choices(units, &self.quantity.unit),
            slot: self.slot,
            slots: slot_choices(ctx),
            notes: self.notes.clone(),
            quick: unique_by(quick, Quantity::display)
                .into_iter()
                .take(2)
                .map(|quantity| QuickAmount {
                    label: quantity.display(),
                    quantity,
                })
                .collect(),
            amount_error: self.checked_quantity().err().map(|key| ctx.t(key)),
            error: self.error.clone(),
            busy: self.busy,
        }
    }
}

pub fn amount_error(error: AmountError) -> &'static str {
    match error {
        AmountError::Missing => "FoodLogAmountRequired",
        AmountError::Invalid => "AmountInvalid",
        AmountError::TooLarge => "AmountTooLarge",
    }
}

pub fn slot_choices(ctx: &Ctx) -> Vec<Choice> {
    MealSlot::ALL
        .map(|s| Choice {
            code: s.code().into(),
            label: s.label(ctx.lang),
        })
        .into()
}

/// A saved unit the server no longer lists stays selectable, so an edit can't silently rewrite it.
pub fn unit_choices(units: &[Unit], current: &str) -> Vec<UnitView> {
    let missing = !current.is_empty() && !units.iter().any(|u| u.code == current);
    units
        .iter()
        .map(|u| UnitView {
            code: u.code.clone(),
            name: u.name.clone(),
            label: if u.name == u.code {
                u.code.clone()
            } else {
                format!("{} ({})", u.name, u.code)
            },
        })
        .chain(missing.then(|| UnitView {
            code: current.into(),
            name: current.into(),
            label: current.into(),
        }))
        .collect()
}

pub fn default_portion(food: &Product) -> Quantity {
    match (
        &food.default_quantity,
        &food.default_unit,
        food.servings.first(),
    ) {
        (Some(amount), Some(unit), _) => Quantity::new(amount, unit),
        (_, _, Some(serving)) => Quantity::new("1", &serving.unit),
        _ => Quantity::new("100", "g"),
    }
}

/// Amounts used before, or the food's own portions for one never logged.
pub fn quick_amounts(food: Option<&Product>, history: &[Quantity]) -> Vec<Quantity> {
    let allowed = |q: &&Quantity| {
        food.is_none_or(|f| {
            f.allowed_units.is_empty() || f.allowed_units.iter().any(|u| u.code == q.unit)
        })
    };
    let used: Vec<Quantity> = history.iter().filter(allowed).cloned().collect();
    match food {
        Some(food) if used.is_empty() => {
            let serving = food.servings.first().map(|s| Quantity::new("1", &s.unit));
            [Some(default_portion(food)), serving]
                .into_iter()
                .flatten()
                .collect()
        }
        _ => used,
    }
}

pub fn last_used<E: Send + 'static>(
    ctx: &Ctx,
    item: ItemRef,
    date: LocalDate,
    slot: Option<MealSlot>,
    done: impl FnOnce(Reply<Items<RecentItem>>) -> E + Send + 'static,
) -> Cmd<E> {
    ctx.api.last_used(
        &LastUsedRequest {
            from_date: date.add_days(-30),
            to_date: date,
            meal_slot: slot,
            items: vec![item],
        },
        done,
    )
}

pub fn history(item: &RecentItem) -> Vec<Quantity> {
    let top: Vec<Quantity> = item
        .top_quantities
        .iter()
        .map(|u| u.quantity.clone())
        .collect();
    if top.is_empty() {
        vec![item.quantity.clone()]
    } else {
        top
    }
}

pub fn food_nutrients(food: &Product, quantity: &Quantity) -> Option<Vec<Nutrient>> {
    let typed = amount::parse(&quantity.amount).filter(|v| !v.is_zero())?;
    let grams = if quantity.unit == "g" {
        typed
    } else {
        let serving = food.servings.iter().find(|s| s.unit == quantity.unit)?;
        typed.checked_mul(amount::stored_positive(&serving.grams_per_unit)?)?
    };
    Some(nutrition::scale(
        &crate::store::per_100g(food),
        grams / rust_decimal::Decimal::ONE_HUNDRED,
    ))
}

/// For a food or recipe known only by its summary.
pub fn summary_view(ctx: &Ctx, summary: &Summary) -> NutritionView {
    let known = [
        ("ENERGY_KCAL", "kcal", &summary.energy_kcal),
        ("PROTEIN_G", "g", &summary.protein_g),
        ("CARBS_G", "g", &summary.carbs_g),
        ("FAT_G", "g", &summary.fat_g),
    ];
    let nutrients: Vec<Nutrient> = known
        .into_iter()
        .filter_map(|(code, unit, amount)| {
            Some(Nutrient {
                code: code.into(),
                unit: unit.into(),
                amount: amount.clone()?,
            })
        })
        .collect();
    nutrition_view(ctx, &nutrients)
}

fn display_decimal(raw: &str) -> Option<Decimal> {
    let raw = raw.trim();
    raw.parse::<Decimal>()
        .or_else(|_| Decimal::from_scientific(raw))
        .ok()
}

fn display_value(nutrients: &[Nutrient], code: &str) -> Option<Decimal> {
    nutrients
        .iter()
        .find(|n| n.code == code)
        .and_then(|n| display_decimal(&n.amount))
}

pub(crate) fn fixed_display(raw: &str) -> String {
    display_decimal(raw).map_or_else(|| raw.to_owned(), |v| amount::fixed(v, 2))
}

fn display_nutrient(
    nutrients: &[Nutrient],
    code: &str,
    digits: u32,
    percent: Option<u8>,
) -> NutritionMacroView {
    NutritionMacroView {
        grams: display_value(nutrients, code).map(|v| amount::trimmed(v, digits)),
        percent,
    }
}

pub fn nutrition_view(ctx: &Ctx, nutrients: &[Nutrient]) -> NutritionView {
    let totals = Totals::of([nutrients]);
    let percents = nutrition::macro_percents(totals.protein, totals.carbs, totals.fat);
    let percent = |value: u8| (percents != nutrition::MacroPercents::default()).then_some(value);
    let mut sorted: Vec<&Nutrient> = nutrients.iter().collect();
    sorted.sort_by_key(|n| nutrition::rank(&n.code));
    NutritionView {
        kcal: ctx.tf("DiaryKcal", &[&amount::whole(totals.kcal)]),
        dominant: totals.dominant(),
        macro_shares: totals
            .percents()
            .map(|p| amount::fraction(p, rust_decimal::Decimal::ONE_HUNDRED))
            .into(),
        rows: sorted
            .into_iter()
            .map(|n| NutrientView {
                code: n.code.clone(),
                label: nutrition::label(ctx.lang, &n.code),
                amount: format!("{} {}", amount::trimmed_text(&n.amount, 2), n.unit),
                value: n.amount.clone(),
                display_value: fixed_display(&n.amount),
                unit: n.unit.clone(),
            })
            .collect(),
        composition: NutritionCompositionView {
            known: !nutrients.is_empty(),
            energy: display_value(nutrients, nutrition::ENERGY).map(|v| amount::trimmed(v, 0)),
            protein: display_nutrient(nutrients, nutrition::PROTEIN, 1, percent(percents.protein)),
            carbs: display_nutrient(nutrients, nutrition::CARBS, 1, percent(percents.carbs)),
            fat: display_nutrient(nutrients, nutrition::FAT, 1, percent(percents.fat)),
        },
    }
}
