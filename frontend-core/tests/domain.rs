use calco_core::{
    amount::{self, AmountError, MAX_QUANTITY},
    date::{LocalDate, Month},
    i18n::{self, Language},
    level::{CalorieStatus, Level, calorie_status, level},
    nutrition::{Macro, Nutrient, Quantity, Totals, rescale},
    route::Route,
};
use proptest::prelude::*;
use rust_decimal::{Decimal, dec};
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
fn a_snapshot_rescales_between_weights_but_not_into_a_serving() {
    let saved = [Nutrient {
        code: "ENERGY_KCAL".into(),
        amount: "200".into(),
        unit: "kcal".into(),
    }];
    let to = |amount: &str, unit: &str| {
        rescale(
            &Quantity::new("100", "g"),
            &Quantity::new(amount, unit),
            &saved,
        )
        .map(|n| n[0].amount.clone())
    };
    assert_eq!(to("150", "g").as_deref(), Some("300"));
    assert_eq!(to("0.2", "kg").as_deref(), Some("400"));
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
fn an_unreadable_query_value_is_ignored() {
    assert_eq!(
        Route::parse("/home?date=tomorrow"),
        Route::Diary {
            date: None,
            calendar: None
        }
    );
    assert_eq!(
        Route::parse("/search?meal_slot=brunch"),
        Route::Search {
            date: None,
            slot: None
        }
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
