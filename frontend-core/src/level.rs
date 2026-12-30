use crate::nutrition::Totals;
use facet::Facet;
use rust_decimal::{Decimal, dec};
use serde::{Deserialize, Serialize};

#[derive(Facet, Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[repr(C)]
pub enum Level {
    Far,
    Mid,
    Almost,
    Met,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum CalorieStatus {
    Under(Level, Decimal),
    OnTarget,
    Over { band: u8, kcal: Decimal },
}

#[derive(Facet, Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[repr(C)]
pub enum Pose {
    Idle,
    Hungry,
    Eating,
    Strong,
    Stuffed,
}

pub fn level(value: Decimal, target: Decimal) -> Level {
    let share =
        |percent| value.saturating_mul(Decimal::ONE_HUNDRED) < target.saturating_mul(percent);
    match () {
        _ if target <= Decimal::ZERO || share(dec!(50)) => Level::Far,
        _ if share(dec!(90)) => Level::Mid,
        _ if value < target => Level::Almost,
        _ => Level::Met,
    }
}

pub fn calorie_status(eaten: Decimal, target: Decimal) -> CalorieStatus {
    if target <= Decimal::ZERO {
        return CalorieStatus::Under(Level::Far, Decimal::ZERO);
    }
    let tolerance = target.saturating_mul(dec!(0.025)).clamp(dec!(30), dec!(75));
    if eaten < target - tolerance {
        return CalorieStatus::Under(level(eaten, target), target - eaten);
    }
    let over = eaten - (target + tolerance);
    if over <= Decimal::ZERO {
        return CalorieStatus::OnTarget;
    }
    let band = if over < dec!(400) {
        1
    } else if over < dec!(800) {
        2
    } else {
        3
    };
    CalorieStatus::Over { band, kcal: over }
}

pub fn pose(
    status: CalorieStatus,
    totals: &Totals,
    protein_target: Decimal,
    is_today: bool,
) -> Pose {
    match status {
        CalorieStatus::Over { kcal, .. } if kcal >= dec!(1000) => Pose::Stuffed,
        CalorieStatus::Over { .. } => Pose::Idle,
        _ if !is_today => Pose::Idle,
        CalorieStatus::Under(_, left) if left.is_zero() => Pose::Idle,
        CalorieStatus::Under(Level::Far, _) => Pose::Hungry,
        _ if level(totals.protein, protein_target) == Level::Met => Pose::Strong,
        _ => Pose::Eating,
    }
}
