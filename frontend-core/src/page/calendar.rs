use crate::{
    amount,
    api::Cmd,
    cache::Load,
    ctx::{Ctx, Status},
    date::{LocalDate, Month},
    level::{self, CalorieStatus},
    model::DaySummary,
    route::Route,
    store::CALENDAR_CHUNK,
};
use facet::Facet;
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize};

#[derive(Debug)]
pub struct Model {
    newest: Month,
    chunks: i32,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum CalendarEvent {
    LoadEarlier,
    OpenDay(String),
}
pub type Event = CalendarEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct CalendarView {
    pub status: Status,
    pub weekdays: Vec<String>,
    pub months: Vec<MonthView>,
    pub loading_earlier: bool,
    pub earlier_error: Option<String>,
}
pub type View = CalendarView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct MonthView {
    pub key: String,
    pub title: String,
    pub total: String,
    pub total_compact: String,
    pub cells: Vec<Option<CellView>>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct CellView {
    pub date: String,
    pub day: u32,
    pub is_today: bool,
    pub is_future: bool,
    pub kcal: Option<String>,
    pub kcal_short: Option<String>,
    pub macro_shares: Vec<f64>,
    pub on_target: Option<bool>,
    pub accessibility: String,
}

impl Model {
    pub fn new(month: Option<Month>, today: LocalDate) -> Self {
        Self {
            newest: month.map_or(today.month(), |m| m.min(today.month())),
            chunks: 1,
        }
    }

    /// Starts at today, and goes back far enough to show `month`.
    pub fn reaching(month: Option<Month>, today: LocalDate) -> Self {
        let mut page = Self::new(None, today);
        while month.is_some_and(|m| page.chunk(page.chunks - 1) > m) {
            page.chunks += 1;
        }
        page
    }

    fn chunk(&self, index: i32) -> Month {
        self.newest.shift(1 - CALENDAR_CHUNK * (index + 1))
    }

    pub fn sync(&mut self, ctx: &mut Ctx) -> Cmd<Event> {
        for index in 0..self.chunks {
            ctx.need_calendar(self.chunk(index));
        }
        ctx.need_goal(ctx.today);
        Cmd::done()
    }

    pub fn update(&mut self, event: Event, ctx: &mut Ctx) -> Cmd<Event> {
        match event {
            Event::LoadEarlier => match ctx.store.calendar.load(&self.chunk(self.chunks - 1)) {
                Load::Ready(_) => self.chunks += 1,
                Load::Failed(_) => {
                    let oldest = self.chunk(self.chunks - 1);
                    ctx.store.calendar.invalidate(|m| *m == oldest);
                }
                Load::Loading => {}
            },
            Event::OpenDay(raw) => {
                if let Some(date) = raw.parse::<LocalDate>().ok().filter(|d| *d <= ctx.today) {
                    ctx.go(Route::Diary {
                        date: Some(date),
                        calendar: Some(date.month()),
                    });
                }
            }
        }
        Cmd::done()
    }

    pub fn view(&self, ctx: &Ctx) -> View {
        let loads: Vec<_> = (0..self.chunks)
            .map(|i| ctx.store.calendar.load(&self.chunk(i)))
            .collect();
        let days: Vec<&DaySummary> = loads
            .iter()
            .filter_map(|l| {
                if let Load::Ready(d) = l {
                    Some(d.iter())
                } else {
                    None
                }
            })
            .flatten()
            .collect();
        let ready = loads.iter().filter(|l| matches!(l, Load::Ready(_))).count() as i32;
        // The web outlines the first months while they load.
        let shown = if ctx.is_native() { ready } else { ready.max(1) };
        let months = (0..shown * CALENDAR_CHUNK)
            .map(|back| self.month(ctx, self.newest.shift(-back), &days))
            .collect();
        let weekdays = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
            .map(|d| ctx.t(&format!("DiaryCalendarWeekday{d}")));
        let earlier_error = match loads.last() {
            Some(Load::Failed(error)) if self.chunks > 1 => Some(error.text(ctx.lang)),
            _ => None,
        };
        View {
            earlier_error,
            status: ctx.status(&loads[0]),
            weekdays: weekdays.into(),
            months,
            loading_earlier: matches!(loads.last(), Some(Load::Loading)) && self.chunks > 1,
        }
    }

    fn month(&self, ctx: &Ctx, month: Month, days: &[&DaySummary]) -> MonthView {
        let total = days
            .iter()
            .filter(|d| d.date.month() == month)
            .fold(Decimal::ZERO, |sum, d| sum.saturating_add(d.energy_kcal));
        let target = ctx
            .store
            .goals
            .get(&ctx.today)
            .map(|g| g.targets.calorie_target());
        MonthView {
            key: month.to_string(),
            title: month.label(ctx.lang),
            total_compact: amount::compact(total),
            total: ctx.tf("DiaryKcal", &[&amount::whole(total)]),
            cells: month
                .cells()
                .into_iter()
                .map(|cell| {
                    cell.map(|date| {
                        cell_view(
                            ctx,
                            date,
                            days.iter().find(|d| d.date == date).copied(),
                            target,
                        )
                    })
                })
                .collect(),
        }
    }
}

fn cell_view(
    ctx: &Ctx,
    date: LocalDate,
    summary: Option<&DaySummary>,
    target: Option<Decimal>,
) -> CellView {
    let label = date.display(ctx.lang);
    let kcal = summary.map(|s| s.energy_kcal);
    CellView {
        date: date.to_string(),
        day: date.day(),
        is_today: date == ctx.today,
        is_future: date > ctx.today,
        kcal: kcal.map(amount::compact),
        kcal_short: kcal.map(|k| amount::compact_to(k, 1)),
        macro_shares: summary.map(shares).unwrap_or_default(),
        on_target: kcal
            .zip(target)
            .map(|(k, t)| matches!(level::calorie_status(k, t), CalorieStatus::OnTarget)),
        accessibility: match kcal {
            Some(k) => ctx.tf("DiaryCalendarDayAriaLogged", &[&label, &amount::whole(k)]),
            None => ctx.tf("DiaryCalendarDayAriaNoFood", &[&label]),
        },
    }
}

fn shares(day: &DaySummary) -> Vec<f64> {
    let totals = crate::nutrition::Totals {
        kcal: day.energy_kcal,
        protein: day.protein_g,
        carbs: day.carbs_g,
        fat: day.fat_g,
    };
    totals
        .percents()
        .map(|p| amount::fraction(p, Decimal::ONE_HUNDRED))
        .into()
}
