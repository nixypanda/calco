mod support;
use calco_core::{
    Event as App,
    app::PageEvent,
    ctx::Status,
    model::MealSlot,
    page::{calendar, details, diary::*},
};
use serde_json::{Value, json};
use support::*;

const LOGS: &str = "GET /api/logs?log_date=2026-03-10";

fn diary(logs: Value) -> Shell {
    Shell::open_with("/home", |s| s.serve(LOGS, json!({ "items": logs })))
}

fn today(shell: &Shell) -> DayView {
    shown!(shell, Diary)
        .days
        .into_iter()
        .find(|d| d.date == TODAY)
        .expect("today")
}

fn rows(shell: &Shell) -> Vec<(String, Vec<String>)> {
    let ids = |s: &SectionView| {
        (
            s.title.clone(),
            s.rows.iter().map(|r| r.id.clone()).collect(),
        )
    };
    today(shell).sections.iter().map(ids).collect()
}

fn act(shell: &mut Shell, event: Event) {
    shell.page(PageEvent::Diary(event));
}

#[test]
fn the_day_totals_its_logs_and_groups_them_by_meal() {
    let shell = diary(json!([
        log("a", "breakfast", "400", "20"),
        log("b", "snack", "200.4", "10"),
        log("c", "brunch", "1", "0")
    ]));
    let day = today(&shell);
    let summary = day.summary.expect("a summary");
    assert_eq!(
        (summary.eaten.as_str(), summary.amount.as_str()),
        ("601", "1,399")
    );
    assert_eq!(summary.macros[0].value, "30 g");
    let titles: Vec<_> = day
        .sections
        .iter()
        .map(|s| (s.title.as_str(), s.rows.len()))
        .collect();
    // Snack is off but has a log; "brunch" comes from a newer server.
    assert_eq!(
        titles,
        [
            ("Breakfast", 1),
            ("Lunch", 0),
            ("Dinner", 0),
            ("Snack", 1),
            ("Other", 1)
        ]
    );
}

#[test]
fn neighbouring_days_load_ahead_but_never_the_future() {
    let shell = Shell::open_with("/home?date=2026-03-09", |s| s.hold("GET /api/logs?"));
    let mut waiting: Vec<_> = shell
        .waiting()
        .into_iter()
        .filter(|w| w.contains("log_date"))
        .collect();
    waiting.sort();
    assert_eq!(
        waiting,
        ["08", "09", "10"].map(|d| format!("GET /api/logs?log_date=2026-03-{d}"))
    );
    let shell = Shell::open_with("/home?date=2026-12-31", |s| s.hold("GET /api/logs?"));
    assert!(!shell.is_waiting("GET /api/logs?log_date=2026-03-11"));
    assert!(shown!(shell, Diary).is_today);
}

#[test]
fn a_reply_for_the_day_before_does_not_show_on_this_one() {
    let mut shell = Shell::open_with("/home", |s| s.hold("GET /api/logs?"));
    act(&mut shell, Event::PreviousDay);
    shell.reply(LOGS, json!({ "items": [log("a", "lunch", "100", "5")] }));
    let view = shown!(shell, Diary);
    let selected = view
        .days
        .iter()
        .find(|d| d.date == "2026-03-09")
        .expect("yesterday");
    assert_eq!(selected.status, Status::Loading);
    assert_eq!(shell.path(), "/home?date=2026-03-09");
}

#[test]
fn a_deleted_row_disappears_at_once_and_returns_if_that_fails() {
    let mut shell = diary(json!([log("a", "lunch", "100", "5")]));
    act(&mut shell, Event::DeleteLog("a".into()));
    act(&mut shell, Event::DeleteLog("a".into()));
    assert_eq!(rows(&shell)[1].1.len(), 0);
    assert_eq!(shell.waiting(), ["DELETE /api/logs/a"]);
    shell.fail("DELETE /api/logs/a", 500, "internal");
    assert_eq!(rows(&shell)[1].1, ["a"]);
    assert!(
        shown!(shell, Diary)
            .row_error
            .expect("an error")
            .contains("delete Oats")
    );
    act(&mut shell, Event::DeleteLog("a".into()));
    shell.fail("DELETE /api/logs/a", 404, "not_found");
    assert_eq!(rows(&shell)[1].1.len(), 0);
}

#[test]
fn retrying_a_failed_move_resends_it_and_a_moving_row_stays_busy() {
    let mut shell = diary(json!([log("a", "lunch", "100", "5")]));
    act(
        &mut shell,
        Event::MoveLog {
            id: "a".into(),
            slot: MealSlot::Dinner,
        },
    );
    let moving = today(&shell)
        .sections
        .iter()
        .flat_map(|s| &s.rows)
        .find(|r| r.id == "a")
        .cloned()
        .expect("still shown while moving");
    assert!(moving.busy);
    shell.fail("PUT /api/logs/a", 500, "internal");
    assert!(!today(&shell).sections[1].rows[0].busy);
    assert_eq!(
        shown!(shell, Diary).row_error.as_deref(),
        Some("Couldn't move Oats.")
    );
    act(&mut shell, Event::RetryRow);
    assert!(shown!(shell, Diary).row_error.is_none());
    assert!(today(&shell).sections[1].rows[0].busy);
    assert_eq!(shell.waiting(), ["PUT /api/logs/a"]);
    assert_eq!(
        shell.body("PUT /api/logs/a"),
        json!({ "meal_slot": "dinner" })
    );
    shell.reply("PUT /api/logs/a", log("a", "dinner", "100", "5"));
    assert_eq!(
        rows(&shell)[1..],
        [
            ("Lunch".into(), vec![]),
            ("Dinner".into(), vec!["a".into()])
        ]
    );
}

#[test]
fn a_moved_row_changes_meal_and_rows_do_not_wait_for_each_other() {
    let mut shell = diary(json!([
        log("a", "lunch", "100", "5"),
        log("b", "lunch", "100", "5")
    ]));
    act(
        &mut shell,
        Event::MoveLog {
            id: "a".into(),
            slot: MealSlot::Lunch,
        },
    );
    assert!(shell.waiting().is_empty());
    act(
        &mut shell,
        Event::MoveLog {
            id: "a".into(),
            slot: MealSlot::Dinner,
        },
    );
    act(&mut shell, Event::DeleteLog("b".into()));
    assert_eq!(
        shell.body("PUT /api/logs/a"),
        json!({ "meal_slot": "dinner" })
    );
    shell.reply("DELETE /api/logs/b", json!(null));
    shell.reply("PUT /api/logs/a", log("a", "dinner", "100", "5"));
    assert_eq!(
        rows(&shell)[1..],
        [
            ("Lunch".into(), vec![]),
            ("Dinner".into(), vec!["a".into()])
        ]
    );
}

#[test]
fn a_change_wins_over_a_refresh_that_started_before_it() {
    let mut shell = diary(json!([log("a", "lunch", "100", "5")]));
    shell.hold(LOGS);
    shell.send(App::Foreground);
    act(&mut shell, Event::DeleteLog("a".into()));
    shell.reply("DELETE /api/logs/a", json!(null));
    shell.reply(LOGS, json!({ "items": [log("a", "lunch", "100", "5")] }));
    assert_eq!(rows(&shell)[1].1.len(), 0);
    shell.reply(LOGS, json!({ "items": [log("c", "lunch", "100", "5")] }));
    assert_eq!(rows(&shell)[1].1, ["c"]);
}

#[test]
fn an_old_log_copies_to_today() {
    let old = with(
        log("a", "lunch", "100", "5"),
        json!({ "log_date": "2026-03-09", "notes": "warm" }),
    );
    let mut shell = Shell::open_with("/home?date=2026-03-09", |s| {
        s.serve(
            "GET /api/logs?log_date=2026-03-09",
            json!({ "items": [old] }),
        )
    });
    act(&mut shell, Event::CopyLogToToday("a".into()));
    let body = shell.body("POST /api/logs");
    assert_eq!(
        (&body["log_date"], &body["notes"], &body["meal_slot"]),
        (&json!(TODAY), &json!("warm"), &json!("lunch"))
    );
    shell.reply("POST /api/logs", log("b", "lunch", "100", "5"));
    assert_eq!(rows(&shell)[1].1, ["b"]);
}

#[test]
fn an_empty_meal_offers_its_latest_items_without_one_off_foods() {
    let one_off = with(
        log("y", "lunch", "1", "0"),
        json!({ "item": { "type": "ad_hoc", "name": "Cake", "brand": null } }),
    );
    let slots = json!({ "slots": [{ "source_date": "2026-03-08", "meal_slot": "lunch", "items": [log("x", "lunch", "100", "5"), one_off] }] });
    let mut shell = Shell::open_with("/home", |s| {
        s.serve("GET /api/logs/latest-slots?before=2026-03-10", slots)
    });
    assert!(today(&shell).sections[1].copy_label.is_some());
    assert!(today(&shell).sections[0].copy_label.is_none());
    act(&mut shell, Event::CopyLatest(MealSlot::Lunch));
    act(&mut shell, Event::CopyLatest(MealSlot::Lunch));
    assert!(today(&shell).sections[1].copying);
    assert_eq!(shell.waiting().len(), 1);
    let items = shell.body("POST /api/logs/batch")["items"].clone();
    assert_eq!(items.as_array().map(Vec::len), Some(1));
    assert_eq!(
        (&items[0]["log_date"], &items[0]["item"]),
        (&json!(TODAY), &json!({ "type": "product", "id": "oats" }))
    );
    shell.drop_connection("POST /api/logs/batch");
    assert!(!today(&shell).sections[1].copying);
    assert!(
        shown!(shell, Diary)
            .error
            .expect("an error")
            .contains("couldn't confirm")
    );
    act(&mut shell, Event::DismissError);
    assert!(shown!(shell, Diary).error.is_none());
    act(&mut shell, Event::CopyLatest(MealSlot::Lunch));
    assert_eq!(shell.waiting().len(), 1);
}

#[test]
fn reaching_the_protein_goal_today_celebrates_once() {
    let mut shell = diary(json!([log("a", "lunch", "100", "60")]));
    let mut save = |id: &str, protein: &str| {
        act(
            &mut shell,
            Event::MoveLog {
                id: "a".into(),
                slot: if id == "1" {
                    MealSlot::Dinner
                } else {
                    MealSlot::Lunch
                },
            },
        );
        shell.reply(
            "PUT /api/logs/a",
            log(
                "a",
                if id == "1" { "dinner" } else { "lunch" },
                "100",
                protein,
            ),
        );
        let celebrating = shown!(shell, Diary).celebrating;
        shell.wait();
        (celebrating, shown!(shell, Diary).celebrating)
    };
    assert_eq!(save("1", "100"), (true, false));
    assert_eq!(save("2", "50"), (false, false));
    assert_eq!(save("1", "100"), (false, false));
}

#[test]
fn a_day_that_opens_at_its_goal_or_lies_in_the_past_does_not_celebrate() {
    let shell = diary(json!([log("a", "lunch", "100", "120")]));
    assert!(!shown!(shell, Diary).celebrating);
    let old = |protein| {
        with(
            log("a", "lunch", "100", protein),
            json!({ "log_date": "2026-03-09" }),
        )
    };
    let mut shell = Shell::open_with("/home?date=2026-03-09", |s| {
        s.serve(
            "GET /api/logs?log_date=2026-03-09",
            json!({ "items": [old("50")] }),
        )
    });
    act(
        &mut shell,
        Event::MoveLog {
            id: "a".into(),
            slot: MealSlot::Dinner,
        },
    );
    shell.reply("PUT /api/logs/a", old("120"));
    assert!(!shown!(shell, Diary).celebrating);
}

#[test]
fn the_calendar_loads_six_months_at_a_time_and_keeps_them_if_older_ones_fail() {
    let day = json!({ "date": "2026-03-09", "energy_kcal": "1250", "protein_g": "50", "carbs_g": "100", "fat_g": "20" });
    let mut shell = Shell::open_with("/calendar", |s| {
        s.serve(
            "GET /api/logs/summary?from_date=2025-10-01&to_date=2026-03-31",
            json!({ "days": [day] }),
        );
        s.hold("GET /api/logs/summary?from_date=2025-04-01&to_date=2025-09-30");
    });
    let view = shown!(shell, Calendar);
    assert_eq!(view.months.len(), 6);
    let cell = view.months[0]
        .cells
        .iter()
        .flatten()
        .find(|c| c.day == 9)
        .expect("the ninth");
    assert_eq!(
        (cell.kcal.as_deref(), cell.on_target),
        (Some("1.25k"), Some(false))
    );
    shell.page(PageEvent::Calendar(calendar::Event::LoadEarlier));
    shell.page(PageEvent::Calendar(calendar::Event::LoadEarlier));
    assert!(shown!(shell, Calendar).loading_earlier);
    shell.fail("GET /api/logs/summary", 500, "internal");
    assert_eq!(shown!(shell, Calendar).months.len(), 6);
    assert!(shown!(shell, Calendar).earlier_error.is_some());
    shell.page(PageEvent::Calendar(calendar::Event::LoadEarlier));
    shell.reply("GET /api/logs/summary", json!({ "days": [] }));
    assert_eq!(shown!(shell, Calendar).months.len(), 12);
}

#[test]
fn the_calendar_opens_past_days_only() {
    let mut shell = Shell::open("/calendar");
    shell.page(PageEvent::Calendar(calendar::Event::OpenDay(
        "2026-03-11".into(),
    )));
    assert_eq!(shell.path(), "/calendar");
    shell.page(PageEvent::Calendar(calendar::Event::OpenDay(
        "2026-03-02".into(),
    )));
    assert_eq!(shell.path(), "/home?date=2026-03-02&calendar_month=2026-03");
    assert_eq!(shell.view().panes.len(), 2);
}

fn nutrient(
    code: &str,
    section: &str,
    known: Value,
    reference: Value,
    kind: &str,
    coverage: &str,
    status: &str,
) -> Value {
    json!({ "code": code, "section": section, "known_amount": known, "unit": "g", "reference_amount": reference,
        "guidance_kind": kind, "coverage": coverage, "status": status })
}

#[test]
fn nutrition_details_say_how_each_amount_compares() {
    let report = json!({
        "reference": { "name": "DV", "authority": "FDA", "jurisdiction": "US", "population_label": "adults", "source_url": "http://plain.example" },
        "logged_items": 2,
        "nutrients": [
            nutrient("FIBER_G", "overview", json!("20"), json!("28"), "adequacy", "complete", "below_reference"),
            nutrient("SODIUM_MG", "limits", json!("30"), json!("23"), "maximum", "complete", "over_limit"),
            nutrient("IRON_MG", "vitamins_minerals", json!("3"), json!("18"), "adequacy", "partial", "partial_data"),
            nutrient("ZINC_MG", "vitamins_minerals", json!(null), json!("11"), "adequacy", "none", "no_data"),
        ],
    });
    let mut shell = Shell::open_with("/details", |s| {
        s.serve("GET /api/nutrition/details?date=2026-03-10", report)
    });
    let view = shown!(shell, Details);
    let fiber = &view.overview[0];
    assert_eq!(
        (fiber.amount.as_str(), fiber.summary.as_str()),
        ("20 / 28 g", "8 g to daily reference")
    );
    let sodium = &view.sections[2].nutrients[0];
    assert_eq!(
        (sodium.summary.as_str(), sodium.is_danger),
        ("7 g over daily limit", true)
    );
    let minerals: Vec<_> = view.sections[3]
        .nutrients
        .iter()
        .map(|n| n.summary.as_str())
        .collect();
    assert_eq!(minerals, ["3 g is a known minimum", "No data"]);
    assert_eq!((view.notices.len(), view.reference_url), (2, None));
    shell.page(PageEvent::Details(details::Event::NextDay));
    assert_eq!(shell.path(), "/details");
}

#[test]
fn nutrition_details_show_available_met_and_within_limit_nutrients_and_advice() {
    let report = json!({
        "reference": { "name": "DV", "authority": "FDA", "jurisdiction": "US", "population_label": "adults", "source_url": "http://plain.example" },
        "logged_items": 1,
        "nutrients": [
            nutrient("ENERGY_KCAL", "overview", json!("800"), json!("2000"), "informational", "complete", "available"),
            nutrient("FIBER_G", "carbohydrates", json!("28"), json!("28"), "adequacy", "complete", "met_reference"),
            nutrient("ADDED_SUGAR_G", "carbohydrates", json!("25"), json!("50"), "maximum", "complete", "within_limit"),
            nutrient("SUGAR_G", "carbohydrates", json!("5"), json!(null), "informational", "partial", "partial_data"),
            nutrient("IRON_MG", "vitamins_minerals", json!(null), json!("18"), "adequacy", "none", "no_data"),
            nutrient("SODIUM_MG", "limits", json!("3000"), json!("2300"), "maximum", "complete", "over_limit"),
        ],
    });
    let mut shell = Shell::open_with("/details", |s| {
        s.serve("GET /api/nutrition/details?date=2026-03-10", report)
    });
    let view = shown!(shell, Details);
    let energy = &view.overview[0];
    assert_eq!(
        (
            energy.amount.as_str(),
            energy.known.as_str(),
            energy.summary.as_str(),
            energy.coverage.as_deref(),
            energy.progress,
            energy.reached,
            energy.is_good,
        ),
        (
            "800 g",
            "800 g",
            "No daily reference",
            None,
            None,
            false,
            false,
        )
    );
    let carbs = &view.sections[0].nutrients;
    let fiber = &carbs[0];
    assert_eq!(
        (
            fiber.amount.as_str(),
            fiber.summary.as_str(),
            fiber.progress,
            fiber.reached,
            fiber.is_good,
            fiber.is_danger,
        ),
        (
            "28 / 28 g",
            "Daily reference reached",
            Some(1.0),
            true,
            true,
            false,
        )
    );
    let added_sugar = &carbs[1];
    assert_eq!(
        (
            added_sugar.summary.as_str(),
            added_sugar.progress,
            added_sugar.reached,
            added_sugar.is_good,
        ),
        ("25 g remaining", Some(0.5), true, true)
    );
    let sugar = &carbs[2];
    assert_eq!(
        (
            sugar.amount.as_str(),
            sugar.summary.as_str(),
            sugar.coverage.as_deref(),
            sugar.is_partial,
            sugar.progress,
        ),
        (
            "5 g",
            "5 g is a known minimum",
            Some("Known minimum"),
            true,
            None,
        )
    );
    let sodium = &view.sections[2].nutrients[0];
    assert_eq!(
        (sodium.summary.as_str(), sodium.is_danger, sodium.is_good),
        ("700 g over daily limit", true, false)
    );
    let iron = &view.sections[3].nutrients[0];
    assert_eq!(
        (
            iron.amount.as_str(),
            iron.known.as_str(),
            iron.summary.as_str(),
            iron.coverage.as_deref(),
        ),
        ("— of 18 g", "—", "No data", Some("No data"))
    );
    assert_eq!(view.notices.len(), 2);

    shell.page(PageEvent::Details(details::Event::ToggleAdvice(
        "FIBER_G".into(),
    )));
    let opened = shown!(shell, Details);
    assert!(
        opened.sections[0].nutrients[0]
            .advice
            .as_deref()
            .is_some_and(|advice| advice.contains("Fiber supports"))
    );
}
