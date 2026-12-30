use crate::{
    amount,
    ctx::Ctx,
    i18n::{Language, t},
    model::FoodLog,
    text::unique_by,
};
use facet::Facet;
use rust_decimal::{Decimal, prelude::ToPrimitive};
use serde::{Deserialize, Serialize};

pub const ENERGY: &str = "ENERGY_KCAL";
pub const PROTEIN: &str = "PROTEIN_G";
pub const CARBS: &str = "CARBS_G";
pub const FAT: &str = "FAT_G";
pub const CORE: [&str; 4] = [ENERGY, PROTEIN, CARBS, FAT];

pub const PROTEIN_KCAL: Decimal = Decimal::from_parts(4, 0, 0, false, 0);
pub const CARBS_KCAL: Decimal = Decimal::from_parts(4, 0, 0, false, 0);
pub const FAT_KCAL: Decimal = Decimal::from_parts(9, 0, 0, false, 0);

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Nutrient {
    pub code: String,
    #[serde(with = "amount::wire")]
    pub amount: Decimal,
    pub unit: String,
}

#[derive(Facet, Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Quantity {
    pub amount: String,
    pub unit: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Summary {
    #[serde(
        default,
        deserialize_with = "amount::wire::deserialize_option",
        serialize_with = "amount::wire::serialize_option"
    )]
    pub energy_kcal: Option<Decimal>,
    #[serde(
        default,
        deserialize_with = "amount::wire::deserialize_option",
        serialize_with = "amount::wire::serialize_option"
    )]
    pub protein_g: Option<Decimal>,
    #[serde(
        default,
        deserialize_with = "amount::wire::deserialize_option",
        serialize_with = "amount::wire::serialize_option"
    )]
    pub carbs_g: Option<Decimal>,
    #[serde(
        default,
        deserialize_with = "amount::wire::deserialize_option",
        serialize_with = "amount::wire::serialize_option"
    )]
    pub fat_g: Option<Decimal>,
    #[serde(
        default,
        deserialize_with = "amount::wire::deserialize_option",
        serialize_with = "amount::wire::serialize_option"
    )]
    pub fiber_g: Option<Decimal>,
}

#[derive(Facet, Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[repr(C)]
pub enum Macro {
    Protein,
    Carbs,
    Fat,
}

/// Whole percentages of macro calories. They add up to 100 unless there are none.
#[derive(Facet, Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct MacroPercents {
    protein: u8,
    carbs: u8,
    fat: u8,
}

impl MacroPercents {
    /// The only way to build a value: either the parts add up to 100, or all
    /// are zero for no macros.
    pub fn new(protein: u8, carbs: u8, fat: u8) -> Option<Self> {
        let sum = u16::from(protein) + u16::from(carbs) + u16::from(fat);
        (sum == 100 || sum == 0).then_some(Self {
            protein,
            carbs,
            fat,
        })
    }

    pub fn protein(&self) -> u8 {
        self.protein
    }

    pub fn carbs(&self) -> u8 {
        self.carbs
    }

    pub fn fat(&self) -> u8 {
        self.fat
    }
}

impl Default for MacroPercents {
    fn default() -> Self {
        Self::new(0, 0, 0).expect("no macros is the valid sentinel")
    }
}

impl<'de> Deserialize<'de> for MacroPercents {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            protein: u8,
            carbs: u8,
            fat: u8,
        }

        let raw = Raw::deserialize(deserializer)?;
        Self::new(raw.protein, raw.carbs, raw.fat)
            .ok_or_else(|| serde::de::Error::custom("macro percents must add up to 100"))
    }
}

/// Whole percentages of macro calories: protein rounded, carbs clamped to what
/// protein leaves, fat the remainder.
pub fn macro_percents(protein: Decimal, carbs: Decimal, fat: Decimal) -> MacroPercents {
    percents_of([
        protein.max(Decimal::ZERO).saturating_mul(PROTEIN_KCAL),
        carbs.max(Decimal::ZERO).saturating_mul(CARBS_KCAL),
        fat.max(Decimal::ZERO).saturating_mul(FAT_KCAL),
    ])
}

/// The same from three macro calorie shares.
pub fn macro_percents_of(
    protein_kcal: Decimal,
    carbs_kcal: Decimal,
    fat_kcal: Decimal,
) -> MacroPercents {
    percents_of([
        protein_kcal.max(Decimal::ZERO),
        carbs_kcal.max(Decimal::ZERO),
        fat_kcal.max(Decimal::ZERO),
    ])
}

fn percents_of(parts: [Decimal; 3]) -> MacroPercents {
    let total = parts
        .iter()
        .fold(Decimal::ZERO, |sum, part| sum.saturating_add(*part));
    if total.is_zero() {
        return MacroPercents::default();
    }
    let whole = |part: Decimal| {
        let percent = part
            .checked_div(total)
            .unwrap_or_default()
            .saturating_mul(Decimal::ONE_HUNDRED);
        amount::round(percent, 0)
            .to_u8()
            .unwrap_or_default()
            .min(100)
    };
    let protein = whole(parts[0]);
    let carbs = whole(parts[1]).min(100 - protein);
    MacroPercents::new(protein, carbs, 100 - protein - carbs)
        .expect("the parts sum to 100 when macros exist")
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Totals {
    pub kcal: Decimal,
    pub protein: Decimal,
    pub carbs: Decimal,
    pub fat: Decimal,
}

impl Quantity {
    pub fn new(amount: impl Into<String>, unit: impl Into<String>) -> Self {
        Self {
            amount: amount.into(),
            unit: unit.into(),
        }
    }

    pub fn display(&self) -> String {
        format!("{} {}", amount::trimmed_text(&self.amount, 2), self.unit)
    }
}

pub fn value_of(code: &str, nutrients: &[Nutrient]) -> Decimal {
    nutrients
        .iter()
        .find(|n| n.code == code)
        .map(|n| amount::stored_value(n.amount))
        .unwrap_or_default()
}

impl Totals {
    pub fn of<'a>(lists: impl IntoIterator<Item = &'a [Nutrient]>) -> Self {
        lists.into_iter().fold(Self::default(), |sum, list| Self {
            kcal: sum.kcal.saturating_add(value_of(ENERGY, list)),
            protein: sum.protein.saturating_add(value_of(PROTEIN, list)),
            carbs: sum.carbs.saturating_add(value_of(CARBS, list)),
            fat: sum.fat.saturating_add(value_of(FAT, list)),
        })
    }

    pub fn of_summary(summary: &Summary) -> Self {
        let read = |v: Option<Decimal>| amount::stored_value(v.unwrap_or_default());
        Self {
            kcal: read(summary.energy_kcal),
            protein: read(summary.protein_g),
            carbs: read(summary.carbs_g),
            fat: read(summary.fat_g),
        }
    }

    pub fn macro_kcal(&self) -> [Decimal; 3] {
        [
            (self.protein, PROTEIN_KCAL),
            (self.carbs, CARBS_KCAL),
            (self.fat, FAT_KCAL),
        ]
        .map(|(g, k)| g.saturating_mul(k))
    }

    /// Shares of the calories from protein, carbs and fat, in percent.
    pub fn percents(&self) -> [Decimal; 3] {
        let parts = self.macro_kcal();
        let total = parts
            .iter()
            .fold(Decimal::ZERO, |a, b| a.saturating_add(*b));
        parts.map(|p| {
            p.checked_div(total)
                .map(|f| f * Decimal::ONE_HUNDRED)
                .unwrap_or_default()
        })
    }

    /// Ties go to protein, then carbs.
    pub fn dominant(&self) -> Option<Macro> {
        let [protein, carbs, fat] = self.macro_kcal();
        let top = protein.max(carbs).max(fat);
        (!top.is_zero()).then_some(match top {
            _ if protein == top => Macro::Protein,
            _ if carbs == top => Macro::Carbs,
            _ => Macro::Fat,
        })
    }
}

pub fn row_totals(logs: &[&FoodLog]) -> Totals {
    Totals::of(logs.iter().map(|l| l.nutrients.as_slice()))
}

pub fn scale(nutrients: &[Nutrient], factor: Decimal) -> Vec<Nutrient> {
    nutrients
        .iter()
        .map(|n| Nutrient {
            amount: amount::canonical_decimal(
                amount::stored_value(n.amount).saturating_mul(factor),
            ),
            ..n.clone()
        })
        .collect()
}

pub fn mass_grams(unit: &str) -> Option<Decimal> {
    match unit {
        "g" => Some(Decimal::ONE),
        "kg" => Some(Decimal::ONE_THOUSAND),
        "mg" => Some(Decimal::new(1, 3)),
        "ug" => Some(Decimal::new(1, 6)),
        _ => None,
    }
}

pub fn is_mass_unit(unit: &str) -> bool {
    mass_grams(unit).is_some()
}

/// Rescales a saved snapshot. Only weights convert into each other; a serving's weight isn't
/// in the snapshot, so any other unit change has no answer.
pub fn rescale(
    saved: &Quantity,
    current: &Quantity,
    nutrients: &[Nutrient],
) -> Option<Vec<Nutrient>> {
    let ratio = if saved.unit == current.unit {
        Decimal::ONE
    } else {
        mass_grams(&current.unit)?.checked_div(mass_grams(&saved.unit)?)?
    };
    let from = amount::stored_positive(&saved.amount)?;
    let to = amount::parse(&current.amount).filter(|v| !v.is_zero())?;
    Some(scale(nutrients, to.checked_mul(ratio)?.checked_div(from)?))
}

pub fn sum(lists: &[&[Nutrient]]) -> Vec<Nutrient> {
    let all: Vec<&Nutrient> = lists.iter().flat_map(|l| l.iter()).collect();
    unique_by(all.iter().copied(), |n| n.code.clone())
        .into_iter()
        .map(|first| {
            let total = all
                .iter()
                .filter(|n| n.code == first.code)
                .fold(Decimal::ZERO, |sum, n| {
                    sum.saturating_add(amount::stored_value(n.amount))
                });
            Nutrient {
                amount: amount::canonical_decimal(total),
                ..first.clone()
            }
        })
        .collect()
}

const LABELS: [(&str, &str); 27] = [
    (ENERGY, "NutrientEnergy"),
    (PROTEIN, "NutrientProtein"),
    (CARBS, "NutrientCarbohydrates"),
    (FAT, "NutrientFat"),
    ("FIBER_G", "NutrientFiber"),
    ("SUGAR_G", "NutrientSugar"),
    ("ADDED_SUGAR_G", "NutrientAddedSugars"),
    ("STARCH_G", "NutrientStarch"),
    ("SATURATED_FAT_G", "NutrientSaturatedFat"),
    ("TRANS_FAT_G", "NutrientTransFat"),
    ("MONOUNSATURATED_FAT_G", "NutrientMonounsaturatedFat"),
    ("POLYUNSATURATED_FAT_G", "NutrientPolyunsaturatedFat"),
    ("CHOLESTEROL_MG", "NutrientCholesterol"),
    ("SODIUM_MG", "NutrientSodium"),
    ("POTASSIUM_MG", "NutrientPotassium"),
    ("CALCIUM_MG", "NutrientCalcium"),
    ("IRON_MG", "NutrientIron"),
    ("MAGNESIUM_MG", "NutrientMagnesium"),
    ("PHOSPHORUS_MG", "NutrientPhosphorus"),
    ("ZINC_MG", "NutrientZinc"),
    ("VITAMIN_A_UG", "NutrientVitaminA"),
    ("VITAMIN_B6_MG", "NutrientVitaminB6"),
    ("VITAMIN_B12_UG", "NutrientVitaminB12"),
    ("VITAMIN_C_MG", "NutrientVitaminC"),
    ("VITAMIN_D_UG", "NutrientVitaminD"),
    ("VITAMIN_E_MG", "NutrientVitaminE"),
    ("FOLATE_UG", "NutrientFolate"),
];

pub fn label(lang: Language, code: &str) -> String {
    LABELS
        .iter()
        .find(|(c, _)| *c == code)
        .map_or_else(|| label_from_code(code), |(_, key)| t(lang, key))
}

/// `RIBOFLAVIN_MG` is "Riboflavin (mg)".
fn label_from_code(code: &str) -> String {
    let (name, unit) = match code.rsplit_once('_') {
        Some((name, "G" | "MG" | "UG" | "KCAL")) => (name, code.rsplit('_').next()),
        _ => (code, None),
    };
    let words: Vec<String> = name
        .split('_')
        .map(|word| {
            let (first, rest) = word.split_at(word.chars().next().map_or(0, char::len_utf8));
            format!("{}{}", first.to_uppercase(), rest.to_lowercase())
        })
        .collect();
    let suffix = unit.map(|u| format!(" ({})", u.to_lowercase()));
    format!("{}{}", words.join(" "), suffix.unwrap_or_default())
}

/// The web shows the server's own names, in English whatever the language.
pub fn name(ctx: &Ctx, code: &str, server_name: &str) -> String {
    if ctx.is_native() || server_name.is_empty() {
        label(ctx.lang, code)
    } else {
        server_name.to_owned()
    }
}

/// The table order: known nutrients as listed above, then the rest by code.
pub fn rank(code: &str) -> (usize, String) {
    let position = LABELS.iter().position(|(c, _)| *c == code);
    (
        position.unwrap_or(LABELS.len()),
        if position.is_some() {
            String::new()
        } else {
            code.to_owned()
        },
    )
}
