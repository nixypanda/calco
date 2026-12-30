use crate::{
    amount,
    api::{Cmd, Reply},
    cache::Load,
    ctx::{Ctx, Status},
    date::{LocalDate, Month},
    model::*,
    nutrition::{self, CARBS_KCAL, FAT_KCAL, PROTEIN_KCAL},
    route::Route,
};
use facet::Facet;
use rust_decimal::{Decimal, dec, prelude::ToPrimitive};
use serde::{Deserialize, Serialize};

const MAX_TYPED: Decimal = Decimal::from_parts(100_000_000, 0, 0, false, 0);

#[derive(Facet, Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub enum GoalField {
    Calories,
    Protein,
    Fat,
}
pub type Field = GoalField;

#[derive(Debug, Default)]
struct GoalFields {
    calories: String,
    protein: String,
    fat: String,
}

impl GoalFields {
    fn get(&self, field: Field) -> &str {
        match field {
            Field::Calories => &self.calories,
            Field::Protein => &self.protein,
            Field::Fat => &self.fat,
        }
    }

    fn set(&mut self, field: Field, value: String) {
        match field {
            Field::Calories => self.calories = value,
            Field::Protein => self.protein = value,
            Field::Fat => self.fat = value,
        }
    }
}

/// Target values before validation: the edit form's carbs can be negative when
/// overspent, and a legacy saved goal can break the target rules.
#[derive(Clone, Copy)]
struct TargetValues {
    calorie_target: Decimal,
    protein_target_g: Decimal,
    carbs_target_g: Decimal,
    fat_target_g: Decimal,
}

impl TargetValues {
    fn targets(self) -> Option<Targets> {
        Targets::new(
            self.calorie_target,
            self.protein_target_g,
            self.carbs_target_g,
            self.fat_target_g,
        )
    }
}

impl From<&GoalTargets> for TargetValues {
    fn from(targets: &GoalTargets) -> Self {
        Self {
            calorie_target: targets.calorie_target(),
            protein_target_g: targets.protein_target_g(),
            carbs_target_g: targets.carbs_target_g(),
            fat_target_g: targets.fat_target_g(),
        }
    }
}

#[derive(Debug)]
pub struct Model {
    date: LocalDate,
    /// The diary date the user came from, for Back and native save returns.
    context_date: Option<LocalDate>,
    calendar: Option<Month>,
    fields: GoalFields,
    edited: bool,
    busy: bool,
    error: Option<String>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum GoalsEvent {
    Set {
        field: Field,
        value: String,
    },
    Step {
        field: Field,
        up: bool,
    },
    Submit,
    #[serde(skip)]
    #[facet(skip)]
    Saved(#[facet(opaque)] Reply<Goal>),
}
pub type Event = GoalsEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct GoalsView {
    pub status: Status,
    pub message: String,
    pub calories: String,
    pub protein: String,
    pub fat: String,
    pub carbs: String,
    /// Percent of the calories from protein, carbs and fat.
    pub shares: Vec<String>,
    /// The same shares as fractions, empty until every field is a number.
    pub macro_shares: Vec<f64>,
    /// Whole shares of the macro calories for the bar and labels.
    pub macro_percents: nutrition::MacroPercents,
    pub can_save: bool,
    /// Protein and fat already use more than the calories.
    pub overspent: bool,
    /// Where the Back control returns to, from the diary context in the route.
    pub back_path: String,
    pub error: Option<String>,
    pub busy: bool,
}
pub type View = GoalsView;

/// Keeps a typed number to four decimals without rewriting what the user is still typing.
fn limit_fraction(raw: String) -> String {
    match raw.split_once('.') {
        Some((whole, fraction)) => {
            format!("{whole}.{}", fraction.chars().take(4).collect::<String>())
        }
        None => raw,
    }
}

impl Model {
    pub fn new(context_date: Option<LocalDate>, calendar: Option<Month>, today: LocalDate) -> Self {
        Self {
            date: context_date.unwrap_or(today).min(today),
            context_date,
            calendar,
            fields: Default::default(),
            edited: false,
            busy: false,
            error: None,
        }
    }

    pub fn retarget(
        &mut self,
        context_date: Option<LocalDate>,
        calendar: Option<Month>,
        today: LocalDate,
    ) {
        let date = context_date.unwrap_or(today).min(today);
        if date != self.date {
            *self = Self::new(context_date, calendar, today);
        } else {
            self.context_date = context_date;
            self.calendar = calendar;
        }
    }

    pub fn sync(&mut self, ctx: &mut Ctx) {
        ctx.need_goal(self.date);
        if let Some(goal) = ctx.store.goals.get(&self.date).filter(|_| !self.edited) {
            let t = &goal.targets;
            self.fields = GoalFields {
                calories: amount::canonical(t.calorie_target()),
                protein: amount::canonical(t.protein_target_g()),
                fat: amount::canonical(t.fat_target_g()),
            };
        }
    }

    pub fn is_dirty(&self) -> bool {
        self.edited
    }

    fn value(&self, field: Field) -> Option<Decimal> {
        amount::parse(self.fields.get(field)).filter(|v| *v <= MAX_TYPED)
    }

    fn draft(&self) -> Option<TargetValues> {
        let calorie_target = self.value(Field::Calories)?;
        let protein_target_g = self.value(Field::Protein)?;
        let fat_target_g = self.value(Field::Fat)?;
        let left = calorie_target - protein_target_g * PROTEIN_KCAL - fat_target_g * FAT_KCAL;
        Some(TargetValues {
            calorie_target,
            protein_target_g,
            fat_target_g,
            carbs_target_g: left / CARBS_KCAL,
        })
    }

    fn targets(&self) -> Option<Targets> {
        self.draft()?.targets()
    }

    fn overspent(&self, ctx: &Ctx) -> Option<String> {
        let t = self
            .draft()
            .filter(|t| t.carbs_target_g < Decimal::ZERO && !t.calorie_target.is_zero())?;
        let used = t.calorie_target - t.carbs_target_g * CARBS_KCAL;
        Some(ctx.tf(
            "GoalSettingsErrorMacrosExceedCalories",
            &[&amount::trimmed(used, 0)],
        ))
    }

    pub fn update(&mut self, event: Event, ctx: &mut Ctx) -> Cmd<Event> {
        match event {
            Event::Saved(Ok(goal)) => {
                ctx.store.goal_saved(goal);
                (self.busy, self.edited) = (false, false);
                if ctx.is_native() {
                    ctx.notice = Some(ctx.t("DiarySettingsSaved"));
                    ctx.replace(Route::Diary {
                        date: Some(self.date),
                        calendar: self.calendar,
                    });
                }
            }
            Event::Saved(Err(error)) => (self.busy, self.error) = (false, Some(ctx.failed(error))),
            _ if self.busy => {}
            Event::Set { field, value } => self.set(field, limit_fraction(value)),
            Event::Step { field, up } => {
                let (step, min) = match field {
                    Field::Calories => (dec!(50), dec!(50)),
                    Field::Protein => (dec!(5), dec!(0)),
                    Field::Fat => (dec!(1), dec!(0)),
                };
                let next = self.value(field).unwrap_or_default() + if up { step } else { -step };
                self.set(field, amount::trimmed(next.clamp(min, MAX_TYPED), 4));
            }
            Event::Submit => return self.submit(ctx),
        }
        Cmd::done()
    }

    fn set(&mut self, field: Field, value: String) {
        self.fields.set(field, value);
        (self.edited, self.error) = (true, None);
    }

    fn submit(&mut self, ctx: &Ctx) -> Cmd<Event> {
        let targets = match self.draft() {
            None => {
                self.error = Some(ctx.t("GoalSettingsErrorInvalidNumbers"));
                return Cmd::done();
            }
            Some(t) if t.calorie_target.is_zero() => {
                self.error = Some(ctx.t("GoalSettingsErrorCaloriesPositive"));
                return Cmd::done();
            }
            // The form already says how far over the calories it is.
            Some(t) if t.carbs_target_g < Decimal::ZERO => return Cmd::done(),
            Some(t) => match t.targets() {
                Some(targets) => targets,
                None => {
                    self.error = Some(ctx.t("GoalSettingsErrorInvalidNumbers"));
                    return Cmd::done();
                }
            },
        };
        (self.busy, self.error) = (true, None);
        // A past day keeps the goal it had.
        let local_date = ctx.today;
        let device_timezone = ctx.clock.timezone.clone();
        ctx.api.save_goal(
            &GoalWrite {
                local_date,
                device_timezone,
                targets,
            },
            Event::Saved,
        )
    }

    pub fn view(&self, ctx: &Ctx) -> View {
        let load = ctx.store.goals.load(&self.date);
        // A goal saved elsewhere may not add up, so carbs fill the rest only once edited.
        let values = match &load {
            Load::Ready(goal) if !self.edited => Some(TargetValues::from(&goal.targets)),
            _ => self.draft(),
        };
        let share = |kcal: Decimal, total: Decimal| {
            amount::trimmed(
                kcal.checked_div(total)
                    .unwrap_or_default()
                    .max(Decimal::ZERO)
                    * Decimal::ONE_HUNDRED,
                0,
            )
        };
        let shares = values.map(|t| {
            let of = |g: Decimal, k: Decimal| share(g * k, t.calorie_target);
            vec![
                ctx.tf(
                    "GoalSettingsShare",
                    &[&of(t.protein_target_g, PROTEIN_KCAL)],
                ),
                ctx.tf(
                    "GoalSettingsShareFillsRest",
                    &[&of(t.carbs_target_g, CARBS_KCAL)],
                ),
                ctx.tf("GoalSettingsShare", &[&of(t.fat_target_g, FAT_KCAL)]),
            ]
        });
        let overspent = self.overspent(ctx);
        View {
            status: ctx.status(&load),
            message: if let Load::Ready(goal) = load {
                source_message(ctx, goal)
            } else {
                String::new()
            },
            calories: self.fields.calories.clone(),
            protein: self.fields.protein.clone(),
            fat: self.fields.fat.clone(),
            // Saved exactly, shown to the gram: nobody typed this one.
            carbs: values
                .map(|t| amount::trimmed(t.carbs_target_g.max(Decimal::ZERO), 0))
                .unwrap_or_default(),
            macro_shares: values.map(shares_of).unwrap_or_default(),
            macro_percents: match values {
                Some(t) if overspent.is_some() => {
                    nutrition::macro_percents(t.protein_target_g, Decimal::ZERO, t.fat_target_g)
                }
                Some(t) => goal_percents(t),
                None => nutrition::MacroPercents::default(),
            },
            can_save: self.edited && !self.busy && self.targets().is_some(),
            shares: shares.unwrap_or_default(),
            overspent: overspent.is_some(),
            back_path: Route::Diary {
                date: self.context_date,
                calendar: self.calendar,
            }
            .path(),
            error: overspent.or_else(|| self.error.clone()),
            busy: self.busy,
        }
    }
}

fn shares_of(targets: TargetValues) -> Vec<f64> {
    [
        targets.protein_target_g * PROTEIN_KCAL,
        targets.carbs_target_g * CARBS_KCAL,
        targets.fat_target_g * FAT_KCAL,
    ]
    .map(|kcal| {
        let share = kcal.checked_div(targets.calorie_target).unwrap_or_default();
        share
            .clamp(Decimal::ZERO, Decimal::ONE)
            .to_f64()
            .unwrap_or_default()
    })
    .into()
}

fn goal_percents(targets: TargetValues) -> nutrition::MacroPercents {
    let share = |g: Decimal, kcal: Decimal| {
        if targets.calorie_target > Decimal::ZERO {
            g.saturating_mul(kcal)
                .checked_div(targets.calorie_target)
                .unwrap_or_default()
                .clamp(Decimal::ZERO, Decimal::ONE)
        } else {
            Decimal::ZERO
        }
    };
    nutrition::macro_percents_of(
        share(targets.protein_target_g, PROTEIN_KCAL),
        share(targets.carbs_target_g, CARBS_KCAL),
        share(targets.fat_target_g, FAT_KCAL),
    )
}

fn source_message(ctx: &Ctx, goal: &Goal) -> String {
    match (goal.source, goal.effective_from) {
        (GoalSource::Default, None) => ctx.t("GoalSettingsStatusDefaultForDate"),
        (GoalSource::Default, Some(from)) => {
            ctx.tf("GoalSettingsStatusDefaultAfter", &[&from.display(ctx.lang)])
        }
        (GoalSource::Saved, None) => ctx.t("GoalSettingsStatusSavedActive"),
        (GoalSource::Saved, Some(from)) => {
            ctx.tf("GoalSettingsStatusSavedFrom", &[&from.display(ctx.lang)])
        }
    }
}
