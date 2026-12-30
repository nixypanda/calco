//! What the home-screen widget shows. The shell only stores it.
use crate::{
    api::Cmd,
    ctx::{Ctx, Session, ShellOp, shell},
    nutrition::{Totals, row_totals},
    store::CALENDAR_CHUNK,
};
use crux_core::Command;
use facet::Facet;
use rust_decimal::{Decimal, prelude::ToPrimitive};
use serde::{Deserialize, Serialize};

/// Days before today that the widget draws.
const PAST_DAYS: i64 = 6;

#[derive(Debug, Default)]
pub enum Widget {
    #[default]
    Unknown,
    Cleared,
    Shows(WidgetDay),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct WidgetDay {
    pub date: String,
    pub eaten: WidgetMacros,
    pub target: WidgetMacros,
    /// Days with nothing logged are missing.
    pub past: Vec<WidgetPastDay>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct WidgetMacros {
    pub kcal: f64,
    pub protein: f64,
    pub carbs: f64,
    pub fat: f64,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct WidgetPastDay {
    pub date: String,
    pub kcal: f64,
}

fn number(value: Decimal) -> f64 {
    value.to_f64().unwrap_or_default()
}

impl WidgetMacros {
    fn new(totals: &Totals) -> Self {
        Self {
            kcal: number(totals.kcal),
            protein: number(totals.protein),
            carbs: number(totals.carbs),
            fat: number(totals.fat),
        }
    }
}

impl Ctx {
    /// Follows every change to the days it shows, and never outlives the session.
    pub(crate) fn widget<E: Send + 'static>(&mut self) -> Cmd<E> {
        if self.widget.is_none() || self.session == Session::Loading {
            return Command::done();
        }
        if matches!(self.session, Session::SignedOut(_)) {
            return if matches!(self.widget, Some(Widget::Cleared)) {
                Command::done()
            } else {
                self.widget = Some(Widget::Cleared);
                shell(ShellOp::ClearWidget)
            };
        }
        let months = self.today.month().shift(1 - CALENDAR_CHUNK);
        self.need_day(self.today);
        self.need_goal(self.today);
        self.need_calendar(months);
        let (Some(logs), Some(goal)) = (
            self.store.days.get(&self.today),
            self.store.goals.get(&self.today),
        ) else {
            return Command::done();
        };
        let targets = &goal.targets;
        let first = self.today.add_days(-PAST_DAYS);
        let past = self.store.calendar.get(&months).into_iter().flatten();
        let mut past: Vec<_> = past
            .filter(|d| (first..self.today).contains(&d.date))
            .map(|d| WidgetPastDay {
                date: d.date.to_string(),
                kcal: number(d.energy_kcal),
            })
            .collect();
        past.sort_by(|a, b| a.date.cmp(&b.date));
        let day = WidgetDay {
            date: self.today.to_string(),
            eaten: WidgetMacros::new(&row_totals(&logs.iter().collect::<Vec<_>>())),
            target: WidgetMacros {
                kcal: number(targets.calorie_target()),
                protein: number(targets.protein_target_g()),
                carbs: number(targets.carbs_target_g()),
                fat: number(targets.fat_target_g()),
            },
            past,
        };
        if matches!(&self.widget, Some(Widget::Shows(shown)) if *shown == day) {
            return Command::done();
        }
        self.widget = Some(Widget::Shows(day.clone()));
        shell(ShellOp::SaveWidget(day))
    }
}
