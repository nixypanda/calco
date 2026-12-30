use crate::{
    amount,
    api::{Cmd, Reply},
    cache::Load,
    ctx::{Ctx, Status, after},
    date::{LocalDate, Month},
    level::{self, CalorieStatus, Level, Pose},
    model::*,
    nutrition::{Macro, Nutrient, Totals, row_totals},
    route::Route,
};
use facet::Facet;
use rust_decimal::{Decimal, prelude::ToPrimitive};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

const CELEBRATION_MS: u64 = 2000;
const HIGHLIGHT_MS: u64 = 2500;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum RowBusy {
    Moving,
    Copying,
    Deleting,
}

#[derive(Debug, Default)]
enum Celebration {
    #[default]
    Idle,
    Running,
    Done,
}

#[derive(Debug, Default)]
enum CopyState {
    #[default]
    Idle,
    Copying(MealSlot),
    Failed(String),
}

#[derive(Clone, Debug)]
enum RowChange {
    Move { id: LogId, slot: MealSlot },
    CopyToToday(LogId),
    Delete(LogId),
}

impl RowChange {
    fn of(event: &Event) -> Option<Self> {
        match event {
            Event::MoveLog { id, slot } => Some(Self::Move {
                id: id.as_str().into(),
                slot: *slot,
            }),
            Event::CopyLogToToday(id) => Some(Self::CopyToToday(id.as_str().into())),
            Event::DeleteLog(id) => Some(Self::Delete(id.as_str().into())),
            _ => None,
        }
    }

    fn event(&self) -> Event {
        match self {
            Self::Move { id, slot } => Event::MoveLog {
                id: id.to_string(),
                slot: *slot,
            },
            Self::CopyToToday(id) => Event::CopyLogToToday(id.to_string()),
            Self::Delete(id) => Event::DeleteLog(id.to_string()),
        }
    }
}

#[derive(Debug)]
pub struct Model {
    date: LocalDate,
    calendar: Option<Month>,
    percent: bool,
    copy: CopyState,
    row_error: Option<String>,
    busy: BTreeMap<LogId, RowBusy>,
    /// The row change to repeat if it failed.
    last_change: Option<RowChange>,
    highlighted: Option<LogId>,
    /// Whether protein was short of its goal the last time today was fully loaded.
    protein_short: bool,
    revisited: bool,
    celebration: Celebration,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum DiaryEvent {
    PreviousDay,
    NextDay,
    Today,
    PickDate(String),
    OpenCalendar,
    OpenDetails,
    OpenGoals,
    OpenMealSlots,
    ToggleMacroMode,
    AddFood(Option<MealSlot>),
    OpenLog(String),
    CopyLatest(MealSlot),
    MoveLog {
        id: String,
        slot: MealSlot,
    },
    CopyLogToToday(String),
    DeleteLog(String),
    RetryRow,
    DismissError,
    #[serde(skip)]
    #[facet(skip)]
    HighlightEnded(String),
    #[serde(skip)]
    #[facet(skip)]
    CelebrationEnded,
    #[serde(skip)]
    #[facet(skip)]
    LatestCopied(#[facet(opaque)] Reply<Items<FoodLog>>),
    #[serde(skip)]
    #[facet(skip)]
    RowSaved(String, #[facet(opaque)] Reply<FoodLog>),
    #[serde(skip)]
    #[facet(skip)]
    RowDeleted(
        String,
        #[facet(opaque)] LocalDate,
        #[facet(opaque)] Reply<()>,
    ),
}
pub type Event = DiaryEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct DiaryView {
    /// The day the page is about, one of `days`.
    pub date: String,
    pub days: Vec<DayView>,
    pub is_today: bool,
    pub percent: bool,
    pub celebrating: bool,
    /// The meals a row can move to.
    pub slots: Vec<SlotChoice>,
    /// A row that was just saved.
    pub highlighted: Option<String>,
    /// A change to a row failed, and `RetryRow` tries it again.
    pub row_error: Option<String>,
    pub error: Option<String>,
    /// The enabled meals did not load. On the web the day still shows what was logged.
    pub slots_error: Option<String>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct SlotChoice {
    pub slot: MealSlot,
    pub label: String,
}
pub type View = DiaryView;

/// The shown day and its neighbours, so a pager can swipe without waiting.
#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct DayView {
    pub date: String,
    pub title: String,
    pub short_title: String,
    pub long_title: String,
    pub is_today: bool,
    pub status: Status,
    pub summary: Option<SummaryView>,
    pub sections: Vec<SectionView>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
#[repr(C)]
pub enum CalorieTone {
    Under(Level),
    OnTarget,
    Over(u8),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct SummaryView {
    pub eaten: String,
    pub amount: String,
    pub unit: String,
    pub target: String,
    pub tone: CalorieTone,
    pub fraction: f64,
    /// Without the unit or "of". Empty when there is no goal.
    pub target_kcal: String,
    pub over_kcal: f64,
    pub pose: Pose,
    pub macros: Vec<MacroView>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct MacroView {
    pub kind: Macro,
    pub label: String,
    pub value: String,
    pub target: String,
    pub fraction: f64,
    pub grams: String,
    pub target_grams: Option<String>,
    /// Of the goal, not of the calories.
    pub percent: String,
    pub level: Level,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct DiarySectionView {
    pub slot: Option<MealSlot>,
    pub title: String,
    pub kcal: String,
    pub macro_line: String,
    /// Protein, carbs and fat, in grams or percent of the goal. Empty when there are none.
    pub macros: Vec<String>,
    pub rows: Vec<RowView>,
    pub copy_label: Option<String>,
    pub copying: bool,
    /// What `CopyLatest` would log.
    pub latest: Option<LatestView>,
}
pub type SectionView = DiarySectionView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct LatestView {
    pub source: String,
    pub items: Vec<LatestItem>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct LatestItem {
    pub id: String,
    pub name: String,
    pub detail: String,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct DiaryRowView {
    pub id: String,
    pub name: String,
    pub detail: String,
    pub quantity: String,
    pub kcal: String,
    pub dominant: Option<Macro>,
    pub busy: bool,
    pub can_copy: bool,
}
pub type RowView = DiaryRowView;

fn again(log: &FoodLog, date: LocalDate, slot: Option<MealSlot>) -> Option<NewLog> {
    Some(NewLog {
        log_date: date,
        device_timezone: log.device_timezone.clone(),
        meal_slot: slot,
        item: log.item.item_ref()?,
        quantity: log.quantity.clone(),
        notes: log.notes.clone(),
    })
}

impl Model {
    pub fn new(date: LocalDate, calendar: Option<Month>) -> Self {
        Self {
            date,
            calendar,
            percent: false,
            copy: CopyState::Idle,
            row_error: None,
            busy: BTreeMap::new(),
            last_change: None,
            highlighted: None,
            protein_short: false,
            revisited: false,
            celebration: Celebration::Idle,
        }
    }

    pub fn retarget(&mut self, date: LocalDate, calendar: Option<Month>) {
        let percent = self.percent;
        if self.date != date {
            *self = Self {
                percent,
                ..Self::new(date, calendar)
            };
        }
        self.calendar = calendar;
    }

    pub fn day_turned(&mut self, from: LocalDate, to: LocalDate) {
        if self.date == from {
            self.retarget(to, self.calendar);
        }
    }

    pub fn sync(&mut self, ctx: &mut Ctx) -> Cmd<Event> {
        ctx.need_prefs(());
        if ctx.is_native() {
            // Another device may have logged since this day was last on screen.
            if !std::mem::replace(&mut self.revisited, true) {
                ctx.store.days.invalidate(|d| *d == self.date);
                ctx.store.goals.invalidate(|d| *d == self.date);
            }
            ctx.need_day(self.date);
            ctx.need_goal(self.date);
        } else {
            let next = (self.date < ctx.today).then(|| self.date.add_days(1));
            for date in [Some(self.date), Some(self.date.add_days(-1)), next]
                .into_iter()
                .flatten()
            {
                ctx.need_day(date);
                ctx.need_goal(date);
            }
        }
        ctx.need_latest(self.date);
        let highlight = self.highlight(ctx);
        highlight.and(self.celebrate(ctx))
    }

    fn highlight(&mut self, ctx: &mut Ctx) -> Cmd<Event> {
        let shown = ctx.store.just_saved.take_if(|(_, date)| *date == self.date);
        let Some((id, _)) = shown else {
            return Cmd::done();
        };
        self.highlighted = Some(id.clone());
        after(HIGHLIGHT_MS, move || Event::HighlightEnded(id.to_string()))
    }

    fn celebrate(&mut self, ctx: &Ctx) -> Cmd<Event> {
        let (Some(logs), Some(goal)) = (
            ctx.store.days.get(&self.date),
            ctx.store.goals.get(&self.date),
        ) else {
            return Cmd::done();
        };
        let protein = row_totals(&logs.iter().collect::<Vec<_>>()).protein;
        let protein_target = goal.targets.protein_target_g();
        let met = level::level(protein, protein_target) == Level::Met;
        let crossed = met
            && self.protein_short
            && self.date == ctx.today
            && matches!(self.celebration, Celebration::Idle);
        self.protein_short = !met && !protein_target.is_zero();
        if !crossed {
            return Cmd::done();
        }
        self.celebration = Celebration::Running;
        after(CELEBRATION_MS, || Event::CelebrationEnded)
    }

    fn open(&self, ctx: &mut Ctx, date: LocalDate) {
        if date <= ctx.today {
            ctx.go(Route::Diary {
                date: Some(date),
                calendar: self.calendar,
            });
        }
    }

    fn log<'a>(&self, ctx: &'a Ctx, id: &LogId) -> Option<&'a FoodLog> {
        let free = !self.busy.contains_key(id);
        ctx.store
            .days
            .get(&self.date)
            .filter(|_| free)?
            .iter()
            .find(|l| l.id == *id)
    }

    pub fn update(&mut self, event: Event, ctx: &mut Ctx) -> Cmd<Event> {
        if let Some(change) = RowChange::of(&event) {
            self.last_change = Some(change);
            self.row_error = None;
        }
        match event {
            Event::PreviousDay => self.open(ctx, self.date.add_days(-1)),
            Event::NextDay => self.open(ctx, self.date.add_days(1)),
            Event::Today => self.open(ctx, ctx.today),
            Event::PickDate(raw) => {
                if let Ok(date) = raw.parse() {
                    self.open(ctx, date);
                }
            }
            Event::OpenCalendar => ctx.go(Route::Calendar(Some(self.date.month()))),
            Event::OpenDetails => ctx.go(Route::Details(Some(self.date))),
            Event::OpenGoals => ctx.go(Route::Goals {
                date: Some(self.date),
                calendar: self.calendar,
            }),
            Event::OpenMealSlots => ctx.go(Route::DiarySettings),
            Event::ToggleMacroMode => self.percent = !self.percent,
            Event::AddFood(slot) => ctx.go(Route::Search {
                date: Some(self.date),
                slot,
            }),
            Event::OpenLog(id) => ctx.go(Route::LogEntry {
                id: id.into(),
                date: Some(self.date),
            }),
            Event::RetryRow => {
                if let Some(change) = self.last_change.take() {
                    return self.update(change.event(), ctx);
                }
            }
            Event::HighlightEnded(id) => {
                self.highlighted = self
                    .highlighted
                    .take()
                    .filter(|h| h.as_str() != id.as_str())
            }
            Event::DismissError => {
                self.row_error = None;
                if matches!(self.copy, CopyState::Failed(_)) {
                    self.copy = CopyState::Idle;
                }
            }
            Event::CelebrationEnded => {
                if !matches!(self.celebration, Celebration::Idle) {
                    self.celebration = Celebration::Done;
                }
            }
            Event::CopyLatest(slot) => {
                let source = ctx
                    .store
                    .latest
                    .get(&self.date)
                    .and_then(|s| s.iter().find(|s| s.meal_slot == Some(slot)));
                let logs: Vec<NewLog> = source
                    .into_iter()
                    .flat_map(|s| &s.items)
                    .filter_map(|l| again(l, self.date, Some(slot)))
                    .collect();
                if !matches!(self.copy, CopyState::Copying(_)) && !logs.is_empty() {
                    self.copy = CopyState::Copying(slot);
                    return ctx.api.create_logs(&logs, Event::LatestCopied);
                }
            }
            Event::LatestCopied(reply) => {
                if matches!(self.copy, CopyState::Copying(_)) {
                    self.copy = CopyState::Idle;
                }
                match reply {
                    Ok(created) => {
                        let native = ctx.is_native();
                        created
                            .items
                            .iter()
                            .for_each(|log| ctx.store.log_saved(log, native));
                    }
                    Err(error) => self.copy = CopyState::Failed(ctx.failed_create(error)),
                }
            }
            Event::MoveLog { id, slot } => {
                let id = LogId::from(id);
                if self
                    .log(ctx, &id)
                    .is_some_and(|l| l.meal_slot != Some(slot))
                {
                    let key = id.to_string();
                    self.busy.insert(id.clone(), RowBusy::Moving);
                    return ctx.api.move_log(id, slot, move |r| Event::RowSaved(key, r));
                }
            }
            Event::CopyLogToToday(id) => {
                let id = LogId::from(id);
                if let Some(log) = self
                    .log(ctx, &id)
                    .and_then(|l| again(l, ctx.today, l.meal_slot))
                {
                    let key = id.to_string();
                    self.busy.insert(id, RowBusy::Copying);
                    return ctx.api.create_log(&log, move |r| Event::RowSaved(key, r));
                }
            }
            Event::DeleteLog(id) => {
                let id = LogId::from(id);
                if self.log(ctx, &id).is_some() {
                    let key = id.to_string();
                    self.busy.insert(id.clone(), RowBusy::Deleting);
                    let date = self.date;
                    return ctx
                        .api
                        .delete_log(id, move |r| Event::RowDeleted(key, date, r));
                }
            }
            Event::RowSaved(id, reply) => {
                let id = LogId::from(id);
                self.busy.remove(&id);
                match reply {
                    Ok(log) => {
                        let native = ctx.is_native();
                        ctx.store.log_saved(&log, native);
                    }
                    Err(error) => self.row_failed(ctx, &id, error),
                }
            }
            Event::RowDeleted(id, date, reply) => {
                let id = LogId::from(id);
                self.busy.remove(&id);
                match reply {
                    Err(error) if error.status() != Some(404) => self.row_failed(ctx, &id, error),
                    _ => {
                        let native = ctx.is_native();
                        ctx.store.log_deleted(&id, date, native);
                    }
                }
            }
        }
        Cmd::done()
    }

    fn row_failed(&mut self, ctx: &mut Ctx, id: &LogId, error: crate::api::ApiError) {
        let reason = ctx.failed(error);
        let key = match &self.last_change {
            Some(RowChange::Move { .. }) => "RowMoveFailed",
            Some(RowChange::CopyToToday(_)) => "RowCopyFailed",
            _ => "RowDeleteFailed",
        };
        let name = self.log(ctx, id).map(|log| log.item.name().to_owned());
        self.row_error = Some(name.map_or(reason, |name| ctx.tf(key, &[&name])));
    }

    pub fn view(&self, ctx: &Ctx) -> View {
        let days = [-1, 0, 1].map(|offset| self.date.add_days(offset));
        let prefs = ctx.store.prefs.load(&());
        View {
            date: self.date.to_string(),
            slots_error: match prefs {
                Load::Failed(error) => Some(error.text(ctx.lang)),
                _ => None,
            },
            days: days
                .into_iter()
                .filter(|d| *d <= ctx.today || *d == self.date)
                .map(|d| self.day(ctx, d))
                .collect(),
            is_today: self.date == ctx.today,
            percent: self.percent,
            celebrating: matches!(self.celebration, Celebration::Running),
            slots: ctx
                .store
                .prefs
                .get(&())
                .map(|p| p.enabled_meal_slots.as_slice())
                .unwrap_or(if ctx.is_native() { &MealSlot::ALL } else { &[] })
                .iter()
                .map(|slot| SlotChoice {
                    slot: *slot,
                    label: slot.label(ctx.lang),
                })
                .collect(),
            highlighted: self.highlighted.as_ref().map(ToString::to_string),
            row_error: self.row_error.clone(),
            error: match &self.copy {
                CopyState::Failed(message) => Some(message.clone()),
                _ => None,
            },
        }
    }

    fn day(&self, ctx: &Ctx, date: LocalDate) -> DayView {
        let logs = ctx.store.days.load(&date);
        let goal = ctx.store.goals.load(&date);
        let status = match (&logs, &goal) {
            (Load::Ready(_), Load::Ready(_)) => match ctx.status(&ctx.store.prefs.load(&())) {
                Status::Failed(_) if !ctx.is_native() => Status::Ready,
                status => status,
            },
            (Load::Failed(e), _) | (_, Load::Failed(e)) => Status::Failed(ctx.problem(e)),
            _ => Status::Loading,
        };
        let shown: Vec<&FoodLog> = match logs {
            Load::Ready(logs) => logs
                .iter()
                .filter(|l| !matches!(self.busy.get(&l.id), Some(RowBusy::Deleting)))
                .collect(),
            _ => Vec::new(),
        };
        let summary = match goal {
            Load::Ready(goal) if status == Status::Ready => {
                Some(self.summary(ctx, date, &shown, &goal.targets))
            }
            _ => None,
        };
        let title = if date == ctx.today {
            ctx.t("DiaryToday")
        } else {
            date.long(ctx.lang)
        };
        let sections = if status == Status::Ready {
            let targets = ctx.store.goals.get(&date).map(|g| g.targets);
            self.sections(ctx, date, &shown, targets.as_ref())
        } else {
            Vec::new()
        };
        DayView {
            date: date.to_string(),
            title,
            short_title: date.short(ctx.lang),
            long_title: date.long(ctx.lang),
            is_today: date == ctx.today,
            status,
            summary,
            sections,
        }
    }

    fn summary(
        &self,
        ctx: &Ctx,
        date: LocalDate,
        logs: &[&FoodLog],
        targets: &GoalTargets,
    ) -> SummaryView {
        let calorie_target = targets.calorie_target();
        let protein_target_g = targets.protein_target_g();
        let carbs_target_g = targets.carbs_target_g();
        let fat_target_g = targets.fat_target_g();
        let totals = row_totals(logs);
        let status = level::calorie_status(totals.kcal, calorie_target);
        let (left, unit, tone) = match status {
            CalorieStatus::Under(l, left) => (
                amount::whole(left),
                "DiaryKcalLeftUnit",
                CalorieTone::Under(l),
            ),
            CalorieStatus::OnTarget => (String::new(), "DiaryOnTarget", CalorieTone::OnTarget),
            CalorieStatus::Over { band, kcal } => (
                amount::whole(kcal),
                "DiaryKcalOverUnit",
                CalorieTone::Over(band),
            ),
        };
        let part = |kind, key, value: Decimal, target: Decimal| MacroView {
            kind,
            label: ctx.t(key),
            value: format!("{} g", amount::trimmed(value, 0)),
            target: format!("{} g", amount::trimmed(target, 0)),
            fraction: amount::fraction(value, target),
            grams: amount::whole(value),
            target_grams: (target > Decimal::ZERO).then(|| amount::whole(target)),
            percent: percent_of(value, target),
            level: level::level(value, target),
        };
        SummaryView {
            eaten: amount::whole(totals.kcal),
            amount: left,
            unit: ctx.t(unit),
            target: ctx.tf("DiaryOfKcal", &[&amount::whole(calorie_target)]),
            tone,
            target_kcal: if calorie_target > Decimal::ZERO {
                amount::whole(calorie_target)
            } else {
                String::new()
            },
            over_kcal: match status {
                CalorieStatus::Over { kcal, .. } => kcal.to_f64().unwrap_or_default(),
                _ => 0.0,
            },
            fraction: amount::fraction(totals.kcal, calorie_target),
            pose: level::pose(status, &totals, protein_target_g, date == ctx.today),
            macros: vec![
                part(
                    Macro::Protein,
                    "NutrientProtein",
                    totals.protein,
                    protein_target_g,
                ),
                part(Macro::Carbs, "NutrientCarbs", totals.carbs, carbs_target_g),
                part(Macro::Fat, "NutrientFat", totals.fat, fat_target_g),
            ],
        }
    }

    fn sections(
        &self,
        ctx: &Ctx,
        date: LocalDate,
        logs: &[&FoodLog],
        targets: Option<&GoalTargets>,
    ) -> Vec<SectionView> {
        let enabled = ctx
            .store
            .prefs
            .get(&())
            .map(|p| p.enabled_meal_slots.as_slice())
            .unwrap_or_default();
        let latest = ctx.store.latest.get(&date).filter(|_| date == self.date);
        let slots = MealSlot::ALL.into_iter().map(Some).chain([None]);
        slots
            .map(|slot| {
                (
                    slot,
                    logs.iter()
                        .copied()
                        .filter(|l| l.meal_slot == slot)
                        .collect::<Vec<_>>(),
                )
            })
            .filter(|(slot, logs)| !logs.is_empty() || slot.is_some_and(|s| enabled.contains(&s)))
            .map(|(slot, logs)| {
                let totals = row_totals(&logs);
                let source = latest
                    .filter(|_| logs.is_empty())
                    .and_then(|all| all.iter().find(|s| slot.is_some() && s.meal_slot == slot));
                SectionView {
                    slot,
                    title: slot.map_or_else(|| ctx.t("DiaryOther"), |s| s.label(ctx.lang)),
                    kcal: ctx.tf("DiaryKcal", &[&amount::whole(totals.kcal)]),
                    macro_line: macro_line(ctx, &totals, self.percent),
                    macros: macros(&totals, targets.filter(|_| self.percent)),
                    rows: logs.iter().map(|log| self.row(ctx, log)).collect(),
                    copy_label: source
                        .map(|s| ctx.tf("DiaryLogLatestFrom", &[&s.source_date.display(ctx.lang)])),
                    copying: slot.is_some_and(
                        |slot| matches!(&self.copy, CopyState::Copying(copy) if *copy == slot),
                    ),
                    latest: source.map(|s| latest_view(ctx, s)),
                }
            })
            .collect()
    }

    fn row(&self, ctx: &Ctx, log: &FoodLog) -> RowView {
        let nutrients: &[Nutrient] = &log.nutrients;
        let totals = Totals::of([nutrients]);
        RowView {
            id: log.id.to_string(),
            name: log.item.name().to_owned(),
            detail: crate::text::dot_separated([log.item.brand(), Some(log.quantity.display())]),
            quantity: log.quantity.display(),
            kcal: ctx.tf("DiaryKcal", &[&amount::whole(totals.kcal)]),
            dominant: totals.dominant(),
            busy: self.busy.contains_key(&log.id),
            can_copy: log.item.item_ref().is_some() && log.log_date != ctx.today,
        }
    }
}

fn percent_of(value: Decimal, target: Decimal) -> String {
    if target <= Decimal::ZERO {
        return "—".into();
    }
    let share = value.checked_div(target).unwrap_or_default();
    format!(
        "{}%",
        amount::trimmed(share.saturating_mul(Decimal::ONE_HUNDRED), 0)
    )
}

fn macros(totals: &Totals, goal: Option<&GoalTargets>) -> Vec<String> {
    let grams = [totals.protein, totals.carbs, totals.fat];
    if grams.iter().all(|g| amount::whole(*g) == "0") {
        return Vec::new();
    }
    match goal {
        None => grams.map(amount::whole).into(),
        Some(t) => [t.protein_target_g(), t.carbs_target_g(), t.fat_target_g()]
            .into_iter()
            .zip(grams)
            .map(|(target, value)| percent_of(value, target))
            .collect(),
    }
}

fn latest_view(ctx: &Ctx, slot: &LatestSlot) -> LatestView {
    LatestView {
        source: slot.source_date.display(ctx.lang),
        items: slot
            .items
            .iter()
            .map(|log| LatestItem {
                id: log.id.to_string(),
                name: log.item.name().to_owned(),
                detail: log.quantity.display(),
            })
            .collect(),
    }
}

pub fn macro_line(ctx: &Ctx, totals: &Totals, percent: bool) -> String {
    let (key, values, digits) = if percent {
        ("DiaryMacroLinePercent", totals.percents(), 0)
    } else {
        (
            "DiaryMacroLineGrams",
            [totals.protein, totals.carbs, totals.fat],
            2,
        )
    };
    let [p, c, f] = values.map(|v| amount::trimmed(v, digits));
    ctx.tf(key, &[&p, &c, &f])
}
