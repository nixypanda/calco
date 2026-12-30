use calco_core::{
    amount::{self, AmountError, MAX_QUANTITY},
    api::Api,
    chat::{ChatAvailability, Turn, TurnRole},
    ctx::{Clock, Ctx, Session, Shell, SignedOutReason},
    date::{LocalDate, Month},
    i18n::{self, Language},
    level::{CalorieStatus, Level, calorie_status, level},
    model::{
        Coverage, DetailNutrient, DiaryPrefs, Goal, GoalTargets, Guidance, LoginSession, MealSlot,
        MealSlotSet, NutrientStatus, ProductNutrient, Serving, Targets,
    },
    nutrition::{
        Macro, MacroPercents, Nutrient, Quantity, Summary, Totals, macro_percents, rescale,
    },
    nutrition_view::nutrition_view,
    route::{Access, AdminStatus, Route, RouteError, access},
};
use proptest::prelude::*;
use rust_decimal::{Decimal, dec};
use serde_json::json;
use std::{collections::BTreeSet, fs, path::Path};

fn date(raw: &str) -> LocalDate {
    raw.parse().expect("a date")
}

#[test]
fn typed_amounts_accept_a_decimal_comma_and_refuse_everything_that_is_not_a_plain_number() {
    for (raw, expected) in [
        ("1.5", Ok(dec!(1.5))),
        (" 1,5 ", Ok(dec!(1.5))),
        (".5", Ok(dec!(0.5))),
        ("5.", Ok(dec!(5))),
        ("0.123456", Ok(dec!(0.123456))),
        ("", Err(AmountError::Missing)),
        ("0", Err(AmountError::Invalid)),
        ("0.1234567", Err(AmountError::Invalid)),
        ("1,000.5", Err(AmountError::Invalid)),
        ("-1", Err(AmountError::Invalid)),
        ("1e3", Err(AmountError::Invalid)),
        ("NaN", Err(AmountError::Invalid)),
        ("1000000", Ok(dec!(1000000))),
        ("1000000.1", Err(AmountError::TooLarge)),
    ] {
        assert_eq!(amount::parse_positive(raw, MAX_QUANTITY), expected, "{raw}");
    }
}

#[test]
fn shown_amounts_round_half_up_and_group_thousands() {
    assert_eq!(amount::trimmed(dec!(2.005), 2), "2.01");
    assert_eq!(amount::trimmed(dec!(100), 2), "100");
    assert_eq!(amount::whole(dec!(1234567.5)), "1,234,568");
    assert_eq!(amount::compact(dec!(1250)), "1.25k");
    assert_eq!(amount::compact(dec!(999)), "999");
    assert_eq!(amount::fixed(dec!(2.5), 2), "2.50");
    assert_eq!(amount::fixed(dec!(2.345), 2), "2.35");
    assert_eq!(amount::fixed(dec!(-1.2), 2), "-1.20");
    assert_eq!(amount::fixed(dec!(-0.004), 2), "0.00");
}

#[test]
fn calories_count_as_on_target_within_a_tolerance_that_grows_with_the_goal() {
    let on = |eaten, target| calorie_status(eaten, target) == CalorieStatus::OnTarget;
    assert!(on(dec!(1950), dec!(2000)) && on(dec!(2050), dec!(2000)));
    assert!(!on(dec!(1949), dec!(2000)) && !on(dec!(2051), dec!(2000)));
    assert!(on(dec!(970), dec!(1000)) && !on(dec!(969), dec!(1000)));
    assert_eq!(
        calorie_status(dec!(2450), dec!(2000)),
        CalorieStatus::Over {
            band: 2,
            kcal: dec!(400)
        }
    );
    assert_eq!(
        calorie_status(dec!(500), dec!(0)),
        CalorieStatus::Under(Level::Far, dec!(0))
    );
}

#[test]
fn levels_change_at_half_ninety_percent_and_the_goal() {
    let of = |value| level(value, dec!(100));
    assert_eq!(
        [dec!(49), dec!(50), dec!(90), dec!(100)].map(of),
        [Level::Far, Level::Mid, Level::Almost, Level::Met]
    );
    assert_eq!(level(dec!(5), dec!(0)), Level::Far);
}

#[test]
fn the_dominant_macro_is_by_calories_and_ties_go_to_protein() {
    let totals = |protein, carbs, fat| Totals {
        kcal: dec!(0),
        protein,
        carbs,
        fat,
    };
    assert_eq!(
        totals(dec!(10), dec!(12), dec!(6)).dominant(),
        Some(Macro::Fat)
    );
    assert_eq!(
        totals(dec!(10), dec!(10), dec!(0)).dominant(),
        Some(Macro::Protein)
    );
    assert_eq!(totals(dec!(0), dec!(0), dec!(0)).dominant(), None);
}

#[test]
fn macro_percents_round_protein_clamp_carbs_and_fill_fat() {
    let percents = macro_percents(dec!(10), dec!(10), dec!(10));
    assert_eq!(
        (percents.protein(), percents.carbs(), percents.fat()),
        (24, 24, 52)
    );
    let empty = macro_percents(dec!(0), dec!(0), dec!(0));
    assert_eq!((empty.protein(), empty.carbs(), empty.fat()), (0, 0, 0));
    let clamped = macro_percents(dec!(-10), dec!(10), dec!(-5));
    assert_eq!(
        (clamped.protein(), clamped.carbs(), clamped.fat()),
        (0, 100, 0)
    );
}

#[test]
fn macro_percents_only_accepts_whole_shares_that_add_up() {
    assert!(MacroPercents::new(20, 50, 30).is_some());
    assert!(MacroPercents::new(0, 0, 0).is_some());
    assert!(MacroPercents::new(20, 50, 31).is_none());
    let valid = MacroPercents::new(20, 50, 30).expect("valid shares");
    assert_eq!(
        serde_json::to_value(valid).expect("json"),
        json!({ "protein": 20, "carbs": 50, "fat": 30 })
    );
    assert!(
        serde_json::from_value::<MacroPercents>(json!({ "protein": 20, "carbs": 50, "fat": 31 }))
            .is_err()
    );
}

#[test]
fn targets_keep_macros_within_calories_and_legacy_goals_stay_explicit() {
    assert!(Targets::new(dec!(2000), dec!(100), dec!(250), dec!(66.6)).is_some());
    assert!(Targets::new(dec!(2000), dec!(100), dec!(-1), dec!(60)).is_none());
    assert!(Targets::new(dec!(2000), dec!(100), dec!(300), dec!(66.6)).is_none());
    assert!(Targets::new(dec!(0), dec!(0), dec!(0), dec!(0)).is_none());
    let goal: Goal = serde_json::from_value(json!({
        "requested_date": "2026-03-10",
        "effective_from": null,
        "source": "saved",
        "calorie_target": "2000",
        "protein_target_g": "100",
        "carbs_target_g": "-1",
        "fat_target_g": "60",
    }))
    .expect("a legacy goal still reads");
    assert!(matches!(goal.targets, GoalTargets::Legacy { .. }));
    assert_eq!(goal.targets.carbs_target_g(), dec!(-1));
}

#[test]
fn enabled_meal_slots_reject_an_empty_or_duplicate_set_and_keep_the_wire_shape() {
    assert!(MealSlotSet::new([]).is_none());
    assert!(MealSlotSet::new([MealSlot::Breakfast, MealSlot::Breakfast]).is_none());
    let prefs: DiaryPrefs =
        serde_json::from_value(json!({ "enabled_meal_slots": ["breakfast", "snack"] }))
            .expect("prefs");
    assert_eq!(
        serde_json::to_value(&prefs).expect("json"),
        json!({ "enabled_meal_slots": ["breakfast", "snack"] })
    );
    assert!(serde_json::from_value::<DiaryPrefs>(json!({ "enabled_meal_slots": [] })).is_err());
    assert!(
        serde_json::from_value::<DiaryPrefs>(
            json!({ "enabled_meal_slots": ["breakfast", "breakfast"] })
        )
        .is_err()
    );
}

fn core_ctx() -> Ctx {
    Ctx::new(
        Api::nowhere(),
        Language::English,
        Clock {
            today: "2026-10-27".into(),
            local_time: "12:00".into(),
            timezone: "UTC".into(),
            country: None,
        },
        date("2026-10-27"),
        Shell::Web,
    )
}

#[test]
fn nutrient_wire_amounts_are_decimals_and_reject_invalid_text() {
    let nutrient: Nutrient = serde_json::from_value(json!({
        "code": "FAT_G", "amount": "2.50", "unit": "g"
    }))
    .expect("a nutrient");
    assert_eq!(nutrient.amount, dec!(2.50));
    assert_eq!(
        serde_json::to_value(&nutrient).expect("json"),
        json!({ "code": "FAT_G", "amount": "2.50", "unit": "g" })
    );
    let numeric: Nutrient = serde_json::from_value(json!({
        "code": "FAT_G", "amount": 2.5, "unit": "g"
    }))
    .expect("a numeric amount");
    assert_eq!(numeric.amount, dec!(2.5));
    for bad in [json!("not-a-number"), json!(""), json!(true), json!({})] {
        assert!(
            serde_json::from_value::<Nutrient>(json!({
                "code": "FAT_G", "amount": bad, "unit": "g"
            }))
            .is_err()
        );
    }
}

#[test]
fn summaries_read_server_decimals_and_reject_invalid_values() {
    let summary: Summary = serde_json::from_value(json!({
        "energy_kcal": "380.4", "protein_g": 13, "carbs_g": null
    }))
    .expect("a summary");
    assert_eq!(summary.energy_kcal, Some(dec!(380.4)));
    assert_eq!(summary.protein_g, Some(dec!(13)));
    assert_eq!(summary.carbs_g, None);
    assert_eq!(summary.fat_g, None);
    assert_eq!(
        serde_json::to_value(&summary).expect("json"),
        json!({
            "energy_kcal": "380.4",
            "protein_g": "13",
            "carbs_g": null,
            "fat_g": null,
            "fiber_g": null,
        })
    );
    assert!(serde_json::from_value::<Summary>(json!({ "energy_kcal": "nope" })).is_err());
    assert!(serde_json::from_value::<Summary>(json!({ "fiber_g": [] })).is_err());
    let totals = Totals::of_summary(&summary);
    assert_eq!(totals.kcal, dec!(380.4));
    assert_eq!(totals.protein, dec!(13));
}

#[test]
fn serving_and_product_nutrient_wire_amounts_are_string_decimals() {
    let serving: Serving = serde_json::from_value(json!({
        "unit": "cup", "grams_per_unit": "40.123456"
    }))
    .expect("a serving");
    assert_eq!(serving.grams_per_unit, dec!(40.123456));
    assert_eq!(
        serde_json::to_value(&serving).expect("json"),
        json!({ "unit": "cup", "grams_per_unit": "40.123456" })
    );
    let numeric: Serving = serde_json::from_value(json!({
        "unit": "serving", "grams_per_unit": 200.0
    }))
    .expect("a numeric serving");
    assert_eq!(numeric.grams_per_unit, dec!(200));
    assert!(
        serde_json::from_value::<Serving>(json!({
            "unit": "cup", "grams_per_unit": "heavy"
        }))
        .is_err()
    );
    let nutrient: ProductNutrient = serde_json::from_value(json!({
        "code": "PROTEIN_G", "amount_per_100g": "13.5", "unit": "g"
    }))
    .expect("a product nutrient");
    assert_eq!(nutrient.amount_per_100g, dec!(13.5));
    assert_eq!(
        serde_json::to_value(&nutrient).expect("json"),
        json!({ "code": "PROTEIN_G", "amount_per_100g": "13.5", "unit": "g" })
    );
    assert!(
        serde_json::from_value::<ProductNutrient>(json!({
            "code": "PROTEIN_G", "amount_per_100g": "nope", "unit": "g"
        }))
        .is_err()
    );
}

fn detail_nutrient(
    known: serde_json::Value,
    reference: serde_json::Value,
    guidance: &str,
    coverage: &str,
    status: &str,
) -> serde_json::Value {
    json!({
        "code": "FIBER_G",
        "name": "Dietary Fiber",
        "section": "carbohydrates",
        "known_amount": known,
        "unit": "g",
        "reference_amount": reference,
        "guidance_kind": guidance,
        "coverage": coverage,
        "status": status,
    })
}

#[test]
fn detail_nutrients_validate_relationships_and_derive_every_status() {
    let cases = [
        (
            json!(null),
            json!(null),
            "informational",
            "none",
            "no_data",
            Coverage::None,
            Guidance::Informational,
            NutrientStatus::NoData,
            None,
            None,
        ),
        (
            json!(null),
            json!("28"),
            "adequacy",
            "none",
            "no_data",
            Coverage::None,
            Guidance::Adequacy,
            NutrientStatus::NoData,
            None,
            Some(dec!(28)),
        ),
        (
            json!("5"),
            json!(null),
            "informational",
            "partial",
            "partial_data",
            Coverage::Partial,
            Guidance::Informational,
            NutrientStatus::PartialData,
            Some(dec!(5)),
            None,
        ),
        (
            json!("10"),
            json!("28"),
            "adequacy",
            "partial",
            "partial_data",
            Coverage::Partial,
            Guidance::Adequacy,
            NutrientStatus::PartialData,
            Some(dec!(10)),
            Some(dec!(28)),
        ),
        (
            json!("28"),
            json!("28"),
            "adequacy",
            "partial",
            "met_reference",
            Coverage::Partial,
            Guidance::Adequacy,
            NutrientStatus::MetReference,
            Some(dec!(28)),
            Some(dec!(28)),
        ),
        (
            json!("5"),
            json!(null),
            "informational",
            "complete",
            "available",
            Coverage::Complete,
            Guidance::Informational,
            NutrientStatus::Available,
            Some(dec!(5)),
            None,
        ),
        (
            json!("20"),
            json!("28"),
            "adequacy",
            "complete",
            "below_reference",
            Coverage::Complete,
            Guidance::Adequacy,
            NutrientStatus::BelowReference,
            Some(dec!(20)),
            Some(dec!(28)),
        ),
        (
            json!("28"),
            json!("28"),
            "adequacy",
            "complete",
            "met_reference",
            Coverage::Complete,
            Guidance::Adequacy,
            NutrientStatus::MetReference,
            Some(dec!(28)),
            Some(dec!(28)),
        ),
        (
            json!("10"),
            json!("50"),
            "maximum",
            "partial",
            "partial_data",
            Coverage::Partial,
            Guidance::Maximum,
            NutrientStatus::PartialData,
            Some(dec!(10)),
            Some(dec!(50)),
        ),
        (
            json!("50"),
            json!("50"),
            "maximum",
            "partial",
            "partial_data",
            Coverage::Partial,
            Guidance::Maximum,
            NutrientStatus::PartialData,
            Some(dec!(50)),
            Some(dec!(50)),
        ),
        (
            json!("51"),
            json!("50"),
            "maximum",
            "partial",
            "over_limit",
            Coverage::Partial,
            Guidance::Maximum,
            NutrientStatus::OverLimit,
            Some(dec!(51)),
            Some(dec!(50)),
        ),
        (
            json!("50"),
            json!("50"),
            "maximum",
            "complete",
            "within_limit",
            Coverage::Complete,
            Guidance::Maximum,
            NutrientStatus::WithinLimit,
            Some(dec!(50)),
            Some(dec!(50)),
        ),
        (
            json!("51"),
            json!("50"),
            "maximum",
            "complete",
            "over_limit",
            Coverage::Complete,
            Guidance::Maximum,
            NutrientStatus::OverLimit,
            Some(dec!(51)),
            Some(dec!(50)),
        ),
    ];
    for (
        known,
        reference,
        guidance_kind,
        coverage,
        status,
        want_coverage,
        want_guidance,
        want_status,
        want_known,
        want_reference,
    ) in cases
    {
        let raw = detail_nutrient(known, reference, guidance_kind, coverage, status);
        let nutrient: DetailNutrient =
            serde_json::from_value(raw).expect("a valid nutrient detail");
        assert_eq!(
            nutrient.coverage(),
            want_coverage,
            "{guidance_kind} {coverage}"
        );
        assert_eq!(nutrient.guidance_kind(), want_guidance);
        assert_eq!(nutrient.status(), want_status);
        assert_eq!(nutrient.known_amount(), want_known);
        assert_eq!(nutrient.reference_amount(), want_reference);
    }
}

#[test]
fn detail_nutrients_reject_impossible_combinations() {
    for bad in [
        // No data cannot report an amount, and known coverage cannot omit one.
        detail_nutrient(json!("5"), json!(null), "informational", "none", "no_data"),
        detail_nutrient(json!("5"), json!("28"), "adequacy", "none", "no_data"),
        detail_nutrient(
            json!(null),
            json!(null),
            "informational",
            "complete",
            "available",
        ),
        detail_nutrient(
            json!(null),
            json!("28"),
            "adequacy",
            "partial",
            "partial_data",
        ),
        detail_nutrient(
            json!(null),
            json!("28"),
            "adequacy",
            "complete",
            "below_reference",
        ),
        // Reference guidance needs a positive reference; informational has none.
        detail_nutrient(
            json!("5"),
            json!(null),
            "adequacy",
            "complete",
            "below_reference",
        ),
        detail_nutrient(
            json!("5"),
            json!(null),
            "maximum",
            "complete",
            "within_limit",
        ),
        detail_nutrient(
            json!("5"),
            json!("0"),
            "maximum",
            "complete",
            "within_limit",
        ),
        detail_nutrient(
            json!("5"),
            json!("-1"),
            "adequacy",
            "complete",
            "below_reference",
        ),
        detail_nutrient(
            json!("-1"),
            json!("28"),
            "adequacy",
            "complete",
            "below_reference",
        ),
        // Status must agree with the guidance branch and coverage.
        detail_nutrient(
            json!("5"),
            json!(null),
            "informational",
            "complete",
            "over_limit",
        ),
        detail_nutrient(
            json!("5"),
            json!(null),
            "informational",
            "complete",
            "within_limit",
        ),
        detail_nutrient(
            json!("5"),
            json!(null),
            "informational",
            "complete",
            "met_reference",
        ),
        detail_nutrient(
            json!("5"),
            json!(null),
            "informational",
            "partial",
            "available",
        ),
        detail_nutrient(
            json!("5"),
            json!("28"),
            "adequacy",
            "complete",
            "partial_data",
        ),
        // Partial maximum coverage must derive partial_data, never within_limit.
        detail_nutrient(
            json!("10"),
            json!("50"),
            "maximum",
            "partial",
            "within_limit",
        ),
    ] {
        assert!(serde_json::from_value::<DetailNutrient>(bad).is_err());
    }
}

#[test]
fn detail_nutrients_use_canonical_precision_and_classify_legacy_payloads() {
    let rounded: DetailNutrient = serde_json::from_value(detail_nutrient(
        json!("27.999999999999996"),
        json!("28"),
        "adequacy",
        "complete",
        "met_reference",
    ))
    .expect("a rounded total still meets the reference");
    assert_eq!(rounded.status(), NutrientStatus::MetReference);

    let mut limit = detail_nutrient(
        json!("2300.0000004"),
        json!("2300"),
        "maximum",
        "complete",
        "within_limit",
    );
    assert_eq!(
        serde_json::from_value::<DetailNutrient>(limit.clone())
            .expect("a rounded total stays within the limit")
            .status(),
        NutrientStatus::WithinLimit
    );
    limit["status"] = json!("over_limit");
    assert!(serde_json::from_value::<DetailNutrient>(limit).is_err());

    let energy = serde_json::from_value::<DetailNutrient>(detail_nutrient(
        json!("800"),
        json!("2000"),
        "informational",
        "complete",
        "available",
    ))
    .expect("an informational reference is ignored");
    assert_eq!(energy.guidance_kind(), Guidance::Informational);
    assert_eq!(energy.reference_amount(), None);
    assert_eq!(energy.status(), NutrientStatus::Available);

    let protein = serde_json::from_value::<DetailNutrient>(detail_nutrient(
        json!("8"),
        json!("50"),
        "adequacy",
        "partial",
        "below_reference",
    ))
    .expect("a partial below-reference status classifies as partial data");
    assert_eq!(protein.status(), NutrientStatus::PartialData);

    let partial_within_limit = detail_nutrient(
        json!("10"),
        json!("50"),
        "maximum",
        "partial",
        "within_limit",
    );
    assert!(
        serde_json::from_value::<DetailNutrient>(partial_within_limit).is_err(),
        "partial maximum within_limit is impossible and must be rejected"
    );
}

#[test]
fn nutrient_composition_handles_missing_and_negative_rows() {
    let partial = [Nutrient {
        code: "PROTEIN_G".into(),
        amount: dec!(13),
        unit: "g".into(),
    }];
    let composition = nutrition_view(&core_ctx(), &partial).composition;
    assert!(composition.known);
    assert_eq!(composition.energy, None);
    assert_eq!(composition.protein.grams.as_deref(), Some("13"));
    assert_eq!(composition.protein.percent, Some(100));
    assert_eq!(composition.carbs.grams, None);
    assert_eq!(composition.carbs.percent, Some(0));
    assert_eq!(composition.fat.grams, None);
    assert_eq!(composition.fat.percent, Some(0));

    let negative = [
        Nutrient {
            code: "ENERGY_KCAL".into(),
            amount: dec!(100),
            unit: "kcal".into(),
        },
        Nutrient {
            code: "PROTEIN_G".into(),
            amount: dec!(-10),
            unit: "g".into(),
        },
        Nutrient {
            code: "CARBS_G".into(),
            amount: dec!(20),
            unit: "g".into(),
        },
        Nutrient {
            code: "FAT_G".into(),
            amount: dec!(-5),
            unit: "g".into(),
        },
    ];
    let view = nutrition_view(&core_ctx(), &negative);
    let composition = view.composition;
    assert_eq!(composition.energy.as_deref(), Some("100"));
    assert_eq!(composition.protein.grams.as_deref(), Some("-10"));
    assert_eq!(composition.protein.percent, Some(0));
    assert_eq!(composition.carbs.grams.as_deref(), Some("20"));
    assert_eq!(composition.carbs.percent, Some(100));
    assert_eq!(composition.fat.grams.as_deref(), Some("-5"));
    assert_eq!(composition.fat.percent, Some(0));
    let row = |code: &str| {
        view.rows
            .iter()
            .find(|row| row.code == code)
            .expect("a row")
    };
    assert_eq!(row("PROTEIN_G").display_value, "-10.00");
    assert_eq!(row("CARBS_G").display_value, "20.00");
}

#[test]
fn a_snapshot_rescales_between_weights_but_not_into_a_serving() {
    let saved = [Nutrient {
        code: "ENERGY_KCAL".into(),
        amount: dec!(200),
        unit: "kcal".into(),
    }];
    let to = |amount: &str, unit: &str| {
        rescale(
            &Quantity::new("100", "g"),
            &Quantity::new(amount, unit),
            &saved,
        )
        .map(|n| n[0].amount)
    };
    assert_eq!(to("150", "g"), Some(dec!(300)));
    assert_eq!(to("0.2", "kg"), Some(dec!(400)));
    assert_eq!(to("1", "cup"), None);
    assert_eq!(to("", "g"), None);
}

#[test]
fn months_lay_out_whole_weeks_from_monday() {
    let march: Month = "2026-03".parse().expect("a month");
    let cells = march.cells();
    assert_eq!(cells.len() % 7, 0);
    assert_eq!(
        cells.iter().position(Option::is_some),
        Some(date("2026-03-01").weekday())
    );
    assert_eq!(cells.iter().flatten().count(), 31);
    assert_eq!(march.shift(-3).to_string(), "2025-12");
}

#[test]
fn impossible_dates_are_refused() {
    for raw in [
        "2026-02-29",
        "2026-13-01",
        "2026-3-1",
        "",
        "2026-03-10T00:00",
    ] {
        assert!(raw.parse::<LocalDate>().is_err(), "{raw}");
    }
    assert!("2024-02-29".parse::<LocalDate>().is_ok());
}

#[test]
fn ids_that_spell_a_page_name_still_open_the_item() {
    for id in ["new", "custom", "a/b c?d=é", "%6Eew"] {
        let route = Route::Food {
            id: id.into(),
            date: None,
            slot: None,
            note: None,
        };
        assert_eq!(Route::parse(&route.path()), route, "{}", route.path());
    }
    assert_eq!(Route::parse("/meals/new"), Route::MealCreate);
    assert_eq!(Route::parse("/nowhere"), Route::NotFound);
}

#[test]
fn an_unreadable_query_value_is_refused() {
    assert_eq!(
        Route::try_parse("/home?date=tomorrow"),
        Err(RouteError::InvalidQuery)
    );
    assert_eq!(
        Route::try_parse("/search?meal_slot=brunch"),
        Err(RouteError::InvalidQuery)
    );
    assert_eq!(
        Route::try_parse("/calendar?month=2026-13"),
        Err(RouteError::InvalidQuery)
    );
    assert_eq!(Route::parse("/home?date=tomorrow"), Route::NotFound);
    assert_eq!(
        Route::try_parse("/home?date=2026-03-10"),
        Ok(Route::Diary {
            date: Some(date("2026-03-10")),
            calendar: None,
        })
    );
}

#[test]
fn a_log_entry_route_keeps_its_diary_date_in_the_address() {
    let route = Route::LogEntry {
        id: "a".into(),
        date: Some(date("2026-03-10")),
    };
    assert_eq!(route.path(), "/logs/a?date=2026-03-10");
    assert_eq!(Route::try_parse(&route.path()), Ok(route));
}

#[test]
fn access_holds_until_the_session_and_admin_state_are_known() {
    let home = Route::Diary {
        date: None,
        calendar: None,
    };
    assert_eq!(
        access(&Session::Loading, AdminStatus::Unknown, &home),
        Access::Hold
    );
    assert_eq!(
        access(&Session::Loading, AdminStatus::Present, &home),
        Access::Hold
    );
    assert_eq!(
        access(
            &Session::SignedOut(SignedOutReason::User),
            AdminStatus::Unknown,
            &home
        ),
        Access::Hold
    );
    assert_eq!(
        access(
            &Session::SignedOut(SignedOutReason::User),
            AdminStatus::Absent,
            &home
        ),
        Access::Redirect(Route::Setup)
    );
    assert_eq!(
        access(
            &Session::SignedOut(SignedOutReason::Expired),
            AdminStatus::Present,
            &Route::Login
        ),
        Access::Render
    );
    assert_eq!(
        access(
            &Session::SignedOut(SignedOutReason::Expired),
            AdminStatus::Present,
            &home
        ),
        Access::Redirect(Route::Login)
    );
    let user: LoginSession = serde_json::from_value(json!({
        "identity": { "id": "u1", "username": "asha", "role": "user" },
        "profile": null,
    }))
    .expect("a session");
    assert_eq!(
        access(&Session::SignedIn(user), AdminStatus::Present, &home),
        Access::Render
    );
    let user: LoginSession = serde_json::from_value(json!({
        "identity": { "id": "u1", "username": "asha", "role": "user" },
        "profile": null,
    }))
    .expect("a session");
    assert_eq!(
        access(
            &Session::SignedIn(user),
            AdminStatus::Present,
            &Route::Admin
        ),
        Access::Redirect(home)
    );
}

fn keys_in(dir: &Path, found: &mut BTreeSet<String>) {
    for entry in fs::read_dir(dir).expect("sources").flatten() {
        let path = entry.path();
        if path.is_dir() {
            keys_in(&path, found);
        } else {
            let source = fs::read_to_string(&path).expect("source");
            let words = source.split('"').skip(1).step_by(2);
            let is_key = |w: &&str| {
                w.len() > 5
                    && w.starts_with(char::is_uppercase)
                    && w.chars().all(char::is_alphanumeric)
            };
            found.extend(words.filter(is_key).map(str::to_owned));
        }
    }
}

/// Keys are plain strings, so a typo would show its own name to the user.
#[test]
fn every_translation_key_in_the_sources_exists() {
    let mut keys = BTreeSet::new();
    keys_in(Path::new("src"), &mut keys);
    let not_keys = [
        "RefTag",
        "String",
        "CalCoCore",
        "Vitamin",
        "AddedSugar",
        "SaturatedFat",
        "TransFat",
        "UnsaturatedFats",
        "Cholesterol",
        "Potassium",
        "Calcium",
        "Magnesium",
        "VitaminD",
        "VitaminB12",
        "Sodium",
        "Default",
        // Types named in the Elm generator.
        "KeyScope",
        "MealSlot",
        "ViewModel",
        // Wire helpers named in serde attributes.
        "DraftWire",
        "ProductWire",
    ];
    let missing: Vec<_> = keys
        .iter()
        .filter(|k| !not_keys.contains(&k.as_str()) && !i18n::has(k))
        .collect();
    assert!(missing.is_empty(), "{missing:?}");
    assert!(keys.len() > 200, "the scan found only {}", keys.len());
}

#[test]
fn hindi_falls_back_to_english_and_arguments_fill_in_order() {
    assert_eq!(i18n::t(Language::Hindi, "SearchScopeMyFoods"), "My Foods");
    assert_eq!(
        i18n::tf(Language::English, "ChatSavedCount", &["1", "3"]),
        "1 of 3 saved"
    );
}

proptest! {
    #[test]
    fn a_date_survives_text_and_day_arithmetic(year in 1900i32..2200, month in 1u32..=12, day in 1u32..=28, days in -5000i64..5000) {
        let start = LocalDate::new(year, month, day).expect("valid");
        prop_assert_eq!(date(&start.to_string()), start);
        prop_assert_eq!(start.add_days(days).add_days(-days), start);
        prop_assert_eq!(start.add_days(7).weekday(), start.weekday());
    }

    #[test]
    fn a_canonical_amount_reads_back_unchanged(units in 0i64..1_000_000_000_000) {
        let value = Decimal::new(units, 6);
        prop_assert_eq!(amount::parse(&amount::canonical(value)), Some(value.normalize()));
    }

    #[test]
    fn typing_never_panics(raw in "\\PC{0,40}") {
        let _ = amount::parse_input(&raw, MAX_QUANTITY);
        let _ = Route::parse(&raw);
        let _ = amount::stored(&raw);
    }

    #[test]
    fn macro_percents_add_up_to_100_unless_there_are_no_macros(
        protein in 0i64..50_001,
        carbs in 0i64..50_001,
        fat in 0i64..50_001,
    ) {
        let protein = Decimal::new(protein, 2);
        let carbs = Decimal::new(carbs, 2);
        let fat = Decimal::new(fat, 2);
        let percents = macro_percents(protein, carbs, fat);
        let values = [percents.protein(), percents.carbs(), percents.fat()];
        let total: u16 = values.iter().map(|v| u16::from(*v)).sum();
        prop_assert_eq!(total, if protein + carbs + fat > Decimal::ZERO { 100 } else { 0 });
        prop_assert!(values.into_iter().all(|v| v <= 100));
    }
}

#[test]
fn chat_availability_and_turn_roles_keep_their_wire_shapes() {
    let enabled: ChatAvailability =
        serde_json::from_value(json!({ "enabled": true, "supports_images": true }))
            .expect("status");
    assert_eq!(
        enabled,
        ChatAvailability::Enabled {
            supports_images: true
        }
    );
    assert_eq!(
        serde_json::to_value(&enabled).expect("json"),
        json!({ "enabled": true, "supports_images": true })
    );
    let disabled: ChatAvailability =
        serde_json::from_value(json!({ "enabled": false, "supports_images": true }))
            .expect("status");
    assert_eq!(disabled, ChatAvailability::Disabled);
    assert_eq!(
        serde_json::to_value(&disabled).expect("json"),
        json!({ "enabled": false, "supports_images": false })
    );
    let turns = [
        Turn {
            role: TurnRole::User,
            text: "hi".into(),
            photos: 0,
            barcode: None,
        },
        Turn {
            role: TurnRole::Assistant,
            text: "hello".into(),
            photos: 0,
            barcode: None,
        },
    ];
    assert_eq!(
        serde_json::to_value(&turns).expect("json"),
        json!([
            { "role": "user", "text": "hi", "photos": 0, "barcode": null },
            { "role": "assistant", "text": "hello", "photos": 0, "barcode": null }
        ])
    );
}

#[test]
fn a_nutrient_without_a_translation_is_named_after_its_code() {
    for (code, name) in [
        ("RIBOFLAVIN_MG", "Riboflavin (mg)"),
        ("PANTOTHENIC_ACID_UG", "Pantothenic Acid (ug)"),
        ("OMEGA_3", "Omega 3"),
    ] {
        assert_eq!(
            calco_core::nutrition::label(calco_core::i18n::Language::English, code),
            name
        );
    }
}
