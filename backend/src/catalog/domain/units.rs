use std::collections::HashMap;

use crate::shared::amount::{Amount, InvalidAmount};

use super::UnitCode;

#[derive(Debug, Clone)]
pub struct UnitConverter {
    mass_factors: HashMap<String, Amount>,
}

impl UnitConverter {
    pub fn new(mass_factors: HashMap<String, Amount>) -> Self {
        Self { mass_factors }
    }

    pub fn from_entries<I>(entries: I) -> Self
    where
        I: IntoIterator<Item = (String, Amount)>,
    {
        Self::new(entries.into_iter().collect())
    }

    /// `None` when `unit` isn't a mass.
    pub fn mass_to_grams(
        &self,
        amount: Amount,
        unit: &UnitCode,
    ) -> Option<Result<Amount, InvalidAmount>> {
        self.mass_factors
            .get(&unit.0)
            .map(|factor| amount.checked_mul(*factor))
    }

    pub fn mass_unit_codes(&self) -> impl Iterator<Item = &str> {
        self.mass_factors.keys().map(|s| s.as_str())
    }
}
