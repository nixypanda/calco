use chrono::{DateTime, SubsecRound, Utc};

/// Source of the current time, injectable so time-dependent rules stay testable.
pub trait Clock: Send + Sync {
    fn now(&self) -> DateTime<Utc>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct SystemClock;

impl Clock for SystemClock {
    fn now(&self) -> DateTime<Utc> {
        Utc::now()
    }
}

/// The database keeps microseconds. Without this, `updated_at` from a write's own
/// response would not match the stored one, and the next edit would conflict.
pub fn stored_now() -> DateTime<Utc> {
    Utc::now().trunc_subsecs(6)
}
