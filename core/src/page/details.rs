use crate::{
    amount,
    api::Cmd,
    cache::Load,
    ctx::{Ctx, Status},
    date::LocalDate,
    model::*,
    nutrition,
    route::Route,
};
use facet::Facet;
use serde::{Deserialize, Serialize};

const OVERVIEW: usize = 4;

#[derive(Debug)]
pub struct Model {
    date: LocalDate,
    open: Vec<String>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum DetailsEvent {
    PreviousDay,
    NextDay,
    ToggleAdvice(String),
}
pub type Event = DetailsEvent;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct DetailsView {
    pub status: Status,
    pub title: String,
    pub date: String,
    pub can_go_next: bool,
    pub included: String,
    pub notices: Vec<String>,
    pub overview: Vec<NutrientView>,
    pub sections: Vec<SectionView>,
    pub reference: String,
    pub reference_url: Option<String>,
}
pub type View = DetailsView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct DetailsSectionView {
    pub code: String,
    pub title: String,
    pub nutrients: Vec<NutrientView>,
}
pub type SectionView = DetailsSectionView;

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct DetailsNutrientView {
    pub code: String,
    pub label: String,
    pub amount: String,
    /// Without the reference.
    pub known: String,
    pub unit: String,
    pub summary: String,
    pub coverage: Option<String>,
    pub is_partial: bool,
    pub progress: Option<f64>,
    pub is_danger: bool,
    pub is_good: bool,
    /// What is known already meets the reference, whatever is missing.
    pub reached: bool,
    pub advice: Option<String>,
}
pub type NutrientView = DetailsNutrientView;

const ADVICE: [(&str, &str); 15] = [
    ("FIBER_G", "Fiber"),
    ("SUGAR_G", "Sugar"),
    ("ADDED_SUGAR_G", "AddedSugar"),
    ("SATURATED_FAT_G", "SaturatedFat"),
    ("TRANS_FAT_G", "TransFat"),
    ("MONOUNSATURATED_FAT_G", "UnsaturatedFats"),
    ("POLYUNSATURATED_FAT_G", "UnsaturatedFats"),
    ("SODIUM_MG", "Sodium"),
    ("CHOLESTEROL_MG", "Cholesterol"),
    ("POTASSIUM_MG", "Potassium"),
    ("CALCIUM_MG", "Calcium"),
    ("IRON_MG", "Iron"),
    ("MAGNESIUM_MG", "Magnesium"),
    ("VITAMIN_D_UG", "VitaminD"),
    ("VITAMIN_B12_UG", "VitaminB12"),
];

const SECTIONS: [(Section, &str, &str); 4] = [
    (
        Section::Carbohydrates,
        "carbohydrates",
        "NutrientCarbohydrates",
    ),
    (Section::Fats, "fats", "NutritionDetailsFats"),
    (
        Section::Limits,
        "limits",
        "NutritionDetailsNutrientsToLimit",
    ),
    (
        Section::VitaminsMinerals,
        "vitamins_minerals",
        "NutritionDetailsVitaminsMinerals",
    ),
];

fn amount(value: rust_decimal::Decimal, unit: &str) -> String {
    format!("{} {unit}", amount::trimmed(value, 2))
}

impl Model {
    pub fn new(date: LocalDate) -> Self {
        Self {
            date,
            open: Vec::new(),
        }
    }

    pub fn sync(&mut self, ctx: &mut Ctx) {
        ctx.need_details(self.date);
    }

    pub fn update(&mut self, event: Event, ctx: &mut Ctx) -> Cmd<Event> {
        match event {
            Event::PreviousDay => ctx.go(Route::Details(Some(self.date.add_days(-1)))),
            Event::NextDay if self.date < ctx.today => {
                ctx.go(Route::Details(Some(self.date.add_days(1))))
            }
            Event::NextDay => {}
            Event::ToggleAdvice(code) => match self.open.iter().position(|c| *c == code) {
                Some(index) => drop(self.open.remove(index)),
                None => self.open.push(code),
            },
        }
        Cmd::done()
    }

    pub fn view(&self, ctx: &Ctx) -> View {
        let load = ctx.store.details.load(&self.date);
        let status = ctx.status(&load);
        let report = if let Load::Ready(report) = load {
            Some(report)
        } else {
            None
        };
        let nutrients = report.map(|r| r.nutrients.as_slice()).unwrap_or_default();
        let section = |section: Section| {
            nutrients
                .iter()
                .filter(move |n| n.section == section)
                .map(|n| self.nutrient(ctx, n))
        };
        let has = |coverage| nutrients.iter().any(|n| n.coverage == coverage);
        let notices = [
            (
                has(Coverage::Partial),
                "NutritionDetailsPartialCoverageNotice",
            ),
            (has(Coverage::None), "NutritionDetailsMissingNutrientNotice"),
        ];
        let count = report.map(|r| r.logged_items).unwrap_or_default();
        let included = match count {
            0 => ctx.t("NutritionDetailsNoItemsLogged"),
            1 => ctx.tf("NutritionDetailsLoggedItemsIncludedOne", &["1"]),
            n => ctx.tf(
                "NutritionDetailsLoggedItemsIncludedOther",
                &[&n.to_string()],
            ),
        };
        let reference = report.map(|r| &r.reference);
        View {
            title: if self.date == ctx.today {
                ctx.t("DiaryToday")
            } else {
                self.date.long(ctx.lang)
            },
            date: self.date.display(ctx.lang),
            can_go_next: self.date < ctx.today,
            included: if status == Status::Ready {
                included
            } else {
                String::new()
            },
            status,
            notices: notices
                .into_iter()
                .filter(|(show, _)| *show && count > 0)
                .map(|(_, key)| ctx.t(key))
                .collect(),
            overview: section(Section::Overview).take(OVERVIEW).collect(),
            sections: SECTIONS
                .iter()
                .map(|(s, code, title)| SectionView {
                    code: (*code).into(),
                    title: ctx.t(title),
                    nutrients: section(*s).collect(),
                })
                .collect(),
            reference: reference
                .map(|r| {
                    ctx.tf(
                        "NutritionDetailsReferencesDescription",
                        &[&r.name, &r.authority, &r.jurisdiction, &r.population_label],
                    )
                })
                .unwrap_or_default(),
            reference_url: reference
                .and_then(|r| source_page(&r.source_url))
                .map(|(url, _)| url),
        }
    }

    fn nutrient(&self, ctx: &Ctx, n: &DetailNutrient) -> NutrientView {
        let known = n.known_amount.map(|a| amount(a, &n.unit));
        let shown = match (n.guidance_kind, n.known_amount, n.reference_amount) {
            (Guidance::Informational, ..) | (_, _, None) => {
                known.clone().unwrap_or_else(|| "—".into())
            }
            (_, Some(a), Some(r)) => format!("{} / {}", amount::trimmed(a, 2), amount(r, &n.unit)),
            (_, None, Some(r)) => ctx.tf("NutritionDetailsUnknownOfAmount", &[&amount(r, &n.unit)]),
        };
        let coverage = match n.coverage {
            Coverage::None => Some("NutritionDetailsNoData"),
            Coverage::Partial => Some("NutritionDetailsKnownMinimum"),
            Coverage::Complete => None,
        };
        let advice = ADVICE
            .iter()
            .find(|(code, _)| *code == n.code)
            .map_or("Default", |(_, key)| key);
        let progress = n
            .known_amount
            .zip(n.reference_amount)
            .filter(|_| n.guidance_kind != Guidance::Informational);
        let reached = matches!(
            n.status,
            NutrientStatus::MetReference | NutrientStatus::WithinLimit
        );
        NutrientView {
            code: n.code.clone(),
            label: nutrition::name(ctx, &n.code, &n.name),
            amount: shown,
            known: known.clone().unwrap_or_else(|| "—".into()),
            unit: n.unit.clone(),
            is_partial: n.coverage == Coverage::Partial,
            summary: summary(ctx, n, known),
            coverage: coverage.map(|key| ctx.t(key)),
            progress: progress.map(|(a, r)| amount::fraction(a, r)),
            is_danger: n.status == NutrientStatus::OverLimit,
            is_good: n.coverage == Coverage::Complete && reached,
            reached,
            advice: self
                .open
                .contains(&n.code)
                .then(|| ctx.t(&format!("NutritionDetailsAdvice{advice}"))),
        }
    }
}

fn summary(ctx: &Ctx, n: &DetailNutrient, known: Option<String>) -> String {
    let key = match (
        n.coverage,
        n.guidance_kind,
        n.known_amount,
        n.reference_amount,
    ) {
        (Coverage::None, ..) => "NutritionDetailsNoData",
        (Coverage::Partial, ..) => match known {
            Some(known) => return ctx.tf("NutritionDetailsKnownMinimumAmount", &[&known]),
            None => "NutritionDetailsNoKnownAmount",
        },
        (_, Guidance::Adequacy, Some(a), Some(r)) if a >= r => {
            "NutritionDetailsDailyReferenceReached"
        }
        (_, Guidance::Adequacy, Some(a), Some(r)) => {
            return ctx.tf(
                "NutritionDetailsToDailyReference",
                &[&amount(r - a, &n.unit)],
            );
        }
        (_, Guidance::Maximum, Some(a), Some(r)) if a > r => {
            return ctx.tf("NutritionDetailsOverDailyLimit", &[&amount(a - r, &n.unit)]);
        }
        (_, Guidance::Maximum, Some(a), Some(r)) => {
            return ctx.tf("NutritionDetailsRemaining", &[&amount(r - a, &n.unit)]);
        }
        _ => "NutritionDetailsNoDailyReference",
    };
    ctx.t(key)
}
