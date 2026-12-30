mod support;
use calco_core::{
    app::PageEvent,
    ctx::ShellOp,
    form::{FormEvent, FormView},
    model::MealSlot,
    nutrition::Quantity,
    nutrition_view::{NutritionCompositionView, NutritionView},
    page::{food, log_entry, search::*},
    scanner::{Scanner, ScannerEvent},
};
use serde_json::{Value, json};
use support::*;

fn food_page(food_json: Value, setup: impl FnOnce(&mut Shell)) -> Shell {
    Shell::open_with("/foods/oats?date=2026-03-09&meal_slot=lunch", |s| {
        s.serve("GET /api/foods/oats", food_json);
        setup(s);
    })
}

fn on_food(shell: &mut Shell, event: FormEvent) {
    shell.page(PageEvent::Food(food::Event::Form(event)));
}

fn form(shell: &Shell) -> FormView {
    shown!(shell, Food).form.expect("a form")
}

fn used(amount: &str, unit: &str) -> Value {
    json!({ "items": [{
        "item": { "type": "product", "id": "oats", "name": "Oats", "brand": null },
        "last_used_date": "2026-03-01", "quantity": { "amount": amount, "unit": unit },
        "top_quantities": [{ "quantity": { "amount": amount, "unit": unit } }, { "quantity": { "amount": "2", "unit": "slice" } }],
    }] })
}

#[test]
fn a_food_starts_at_its_own_portion() {
    let start = |changes| {
        let shell = food_page(with(food("oats"), changes), |_| {});
        (form(&shell).amount, form(&shell).unit)
    };
    assert_eq!(
        start(json!({ "default_quantity": "35.123456", "default_unit": "g" })),
        ("35.123456".into(), "g".into())
    );
    assert_eq!(start(json!({})), ("1".into(), "cup".into()));
    assert_eq!(start(json!({ "servings": [] })), ("100".into(), "g".into()));
}

#[test]
fn the_last_used_amount_replaces_the_portion_unless_the_user_typed() {
    let mut shell = food_page(food("oats"), |s| s.hold("POST /api/logs/last-used"));
    assert_eq!(
        shell.body("POST /api/logs/last-used")["from_date"],
        "2026-02-07"
    );
    shell.reply("POST /api/logs/last-used", used("62.5", "g"));
    assert_eq!(form(&shell).amount, "62.5");
    let quick: Vec<_> = form(&shell).quick.into_iter().map(|q| q.label).collect();
    assert_eq!(quick, ["62.5 g"], "the food no longer has slices");

    let mut shell = food_page(food("oats"), |s| s.hold("POST /api/logs/last-used"));
    on_food(&mut shell, FormEvent::Amount("80".into()));
    shell.reply("POST /api/logs/last-used", used("62.5", "g"));
    assert_eq!(form(&shell).amount, "80");

    let mut shell = food_page(food("oats"), |s| s.hold("POST /api/logs/last-used"));
    shell.fail("POST /api/logs/last-used", 500, "internal");
    assert_eq!(
        (form(&shell).amount.as_str(), form(&shell).error),
        ("1", None)
    );
}

#[test]
fn changing_notes_does_not_count_as_editing_the_amount() {
    let mut shell = food_page(food("oats"), |s| s.hold("POST /api/logs/last-used"));
    on_food(&mut shell, FormEvent::Notes("with milk".into()));
    shell.reply("POST /api/logs/last-used", used("62.5", "g"));
    assert_eq!(
        (form(&shell).amount.as_str(), form(&shell).notes.as_str()),
        ("62.5", "with milk")
    );
}

#[test]
fn a_food_is_logged_once_with_the_amount_as_typed() {
    let mut shell = food_page(food("oats"), |_| {});
    for wrong in ["", "0", "1.1234567", "1000001"] {
        on_food(&mut shell, FormEvent::Amount(wrong.into()));
        shell.page(PageEvent::Food(food::Event::Submit));
        assert!(
            form(&shell).error.is_some() && shell.waiting().is_empty(),
            "{wrong}"
        );
    }
    on_food(&mut shell, FormEvent::Amount("1,123456".into()));
    on_food(&mut shell, FormEvent::Notes("  ".into()));
    shell.page(PageEvent::Food(food::Event::Submit));
    shell.page(PageEvent::Food(food::Event::Submit));
    assert_eq!(shell.waiting().len(), 1);
    assert_eq!(
        shell.body("POST /api/logs"),
        json!({
            "log_date": "2026-03-09", "device_timezone": "Asia/Kolkata", "meal_slot": "lunch",
            "item": { "type": "product", "id": "oats" }, "quantity": { "amount": "1.123456", "unit": "cup" }, "notes": null,
        })
    );
    shell.reply(
        "POST /api/logs",
        with(
            log("a", "lunch", "100", "5"),
            json!({ "log_date": "2026-03-09" }),
        ),
    );
    assert_eq!(
        shell.paths().last().map(String::as_str),
        Some("/search?date=2026-03-09&meal_slot=lunch")
    );
}

#[test]
fn a_log_that_may_have_been_saved_says_so_and_one_that_was_refused_says_why() {
    let mut shell = food_page(food("oats"), |_| {});
    shell.page(PageEvent::Food(food::Event::Submit));
    shell.drop_connection("POST /api/logs");
    assert!(
        form(&shell)
            .error
            .expect("an error")
            .contains("Check the diary")
    );
    shell.page(PageEvent::Food(food::Event::Submit));
    shell.fail("POST /api/logs", 422, "invalid_quantity");
    assert_eq!(
        form(&shell).error.as_deref(),
        Some("server says invalid_quantity")
    );
    assert!(!form(&shell).busy);
}

#[test]
fn the_preview_follows_the_amount_and_the_serving_weight() {
    let mut shell = food_page(food("oats"), |_| {});
    let kcal = |shell: &Shell| shown!(shell, Food).nutrition.map(|n| n.kcal);
    assert_eq!(kcal(&shell).as_deref(), Some("152 kcal"));
    on_food(&mut shell, FormEvent::Quantity(Quantity::new("200", "g")));
    assert_eq!(kcal(&shell).as_deref(), Some("760 kcal"));
    on_food(&mut shell, FormEvent::Amount("abc".into()));
    assert_eq!(kcal(&shell), None);
}

fn nutrition_for(nutrients: Value) -> NutritionView {
    let shell = food_page(
        with(
            food("oats"),
            json!({
                "default_quantity": "100",
                "default_unit": "g",
                "nutrients": nutrients,
            }),
        ),
        |_| {},
    );
    shown!(shell, Food).nutrition.expect("a preview")
}

fn composition_for(nutrients: Value) -> NutritionCompositionView {
    nutrition_for(nutrients).composition
}

#[test]
fn the_composition_carries_core_formatted_values_and_the_unknown_state() {
    let shell = food_page(food("oats"), |_| {});
    let nutrition = shown!(shell, Food).nutrition.expect("a preview");
    let composition = nutrition.composition;
    assert!(composition.known);
    assert_eq!(composition.energy.as_deref(), Some("152"));
    assert_eq!(composition.protein.grams.as_deref(), Some("5.2"));
    assert_eq!(composition.protein.percent, Some(15));
    assert_eq!(composition.carbs.grams.as_deref(), Some("24.1"));
    assert_eq!(composition.carbs.percent, Some(68));
    assert_eq!(composition.fat.grams.as_deref(), Some("2.8"));
    assert_eq!(composition.fat.percent, Some(17));

    let empty = food_page(with(food("oats"), json!({ "nutrients": [] })), |_| {});
    let empty = shown!(empty, Food)
        .nutrition
        .expect("a preview")
        .composition;
    assert!(!empty.known);
    assert_eq!(empty.energy, None);
    assert_eq!((empty.protein.grams, empty.protein.percent), (None, None));
}

#[test]
fn the_composition_pins_zero_and_missing_values() {
    let zeros = composition_for(json!([
        { "code": "ENERGY_KCAL", "amount_per_100g": "0", "unit": "kcal" },
        { "code": "PROTEIN_G", "amount_per_100g": "0", "unit": "g" },
        { "code": "CARBS_G", "amount_per_100g": "0", "unit": "g" },
        { "code": "FAT_G", "amount_per_100g": "0", "unit": "g" },
    ]));
    assert!(zeros.known);
    assert_eq!(zeros.energy.as_deref(), Some("0"));
    assert_eq!(zeros.protein.grams.as_deref(), Some("0"));
    assert_eq!(zeros.carbs.grams.as_deref(), Some("0"));
    assert_eq!(zeros.fat.grams.as_deref(), Some("0"));
    assert_eq!(
        (
            zeros.protein.percent,
            zeros.carbs.percent,
            zeros.fat.percent
        ),
        (None, None, None)
    );

    let missing = composition_for(json!([
        { "code": "PROTEIN_G", "amount_per_100g": "13", "unit": "g" },
    ]));
    assert!(missing.known);
    assert_eq!(missing.energy, None);
    assert_eq!(missing.protein.grams.as_deref(), Some("13"));
}

#[test]
fn nutrient_rows_carry_two_decimal_display_values() {
    let view = nutrition_for(json!([
        { "code": "ENERGY_KCAL", "amount_per_100g": "100", "unit": "kcal" },
        { "code": "PROTEIN_G", "amount_per_100g": "2.345", "unit": "g" },
        { "code": "CARBS_G", "amount_per_100g": "2.5", "unit": "g" },
    ]));
    let row = |code: &str| {
        view.rows
            .iter()
            .find(|row| row.code == code)
            .expect("a row")
    };
    assert_eq!(row("ENERGY_KCAL").display_value, "100.00");
    assert_eq!(row("PROTEIN_G").display_value, "2.35");
    assert_eq!(row("CARBS_G").display_value, "2.50");
    assert_eq!(row("CARBS_G").value, "2.5");
}

fn entry(logged: Value) -> Shell {
    Shell::open_with("/logs/a", |s| {
        s.serve("GET /api/logs/a", logged);
        s.serve("GET /api/foods/oats", food("oats"));
    })
}

fn edit(shell: &mut Shell, event: FormEvent) {
    shell.page(PageEvent::LogEntry(log_entry::Event::Form(event)));
}

#[test]
fn a_log_entry_view_carries_its_log_id() {
    let shell = Shell::open_with("/logs/log-7", |s| {
        s.serve("GET /api/logs/log-7", log("log-7", "lunch", "200", "5"));
        s.serve("GET /api/foods/oats", food("oats"));
    });
    assert_eq!(shown!(shell, LogEntry).id, "log-7");
}

#[test]
fn editing_only_the_notes_keeps_the_exact_amount_and_version() {
    let exact = with(
        log("a", "lunch", "200", "5"),
        json!({ "quantity": { "amount": "50.123456", "unit": "g" }, "updated_at": "2026-03-10T01:02:03.000004Z" }),
    );
    let mut shell = entry(exact);
    assert!(!shell.view().panes[0].dirty);
    edit(&mut shell, FormEvent::Notes("late".into()));
    assert!(shell.view().panes[0].dirty);
    shell.page(PageEvent::LogEntry(log_entry::Event::Submit));
    assert_eq!(
        shell.body("PUT /api/logs/a"),
        json!({ "quantity": { "amount": "50.123456", "unit": "g" }, "meal_slot": "lunch", "notes": "late", "expected_updated_at": "2026-03-10T01:02:03.000004Z" })
    );
}

#[test]
fn on_the_web_a_saved_log_stays_open_ready_for_another_edit() {
    let mut shell = entry(log("a", "lunch", "200", "5"));
    edit(&mut shell, FormEvent::Amount("75".into()));
    shell.page(PageEvent::LogEntry(log_entry::Event::Submit));
    let saved = json!({ "quantity": { "amount": "75", "unit": "g" }, "updated_at": "v2" });
    shell.reply(
        "PUT /api/logs/a",
        with(log("a", "lunch", "150", "4"), saved),
    );
    assert!(!shell.view().panes.last().expect("a pane").dirty);
    shell.page(PageEvent::LogEntry(log_entry::Event::Submit));
    assert_eq!(shell.body("PUT /api/logs/a")["expected_updated_at"], "v2");
}

#[test]
fn an_edited_log_scales_what_was_eaten_not_the_food_of_today() {
    let mut shell = Shell::open_native("/logs/a", |s| {
        s.serve("GET /api/logs/a", log("a", "lunch", "200", "5"));
        s.serve("GET /api/foods/oats", food("oats"));
    });
    let kcal = |shell: &Shell| shown!(shell, LogEntry).nutrition.map(|n| n.kcal);
    edit(&mut shell, FormEvent::Amount("100".into()));
    assert_eq!(kcal(&shell).as_deref(), Some("400 kcal"));
    edit(&mut shell, FormEvent::Quantity(Quantity::new("1", "cup")));
    assert_eq!(kcal(&shell).as_deref(), Some("152 kcal"));
}

#[test]
fn on_the_web_a_new_amount_previews_the_food_of_today_as_the_server_will_save_it() {
    let mut shell = entry(log("a", "lunch", "200", "5"));
    let kcal = |shell: &Shell| shown!(shell, LogEntry).nutrition.map(|n| n.kcal);
    assert_eq!(kcal(&shell).as_deref(), Some("200 kcal"));
    edit(&mut shell, FormEvent::Amount("100".into()));
    assert_eq!(kcal(&shell).as_deref(), Some("380 kcal"));
}

#[test]
fn a_log_changed_elsewhere_keeps_the_draft_until_reloaded() {
    let mut shell = entry(log("a", "lunch", "200", "5"));
    edit(&mut shell, FormEvent::Amount("75".into()));
    shell.page(PageEvent::LogEntry(log_entry::Event::Submit));
    shell.fail("PUT /api/logs/a", 409, "conflict");
    let view = shown!(shell, LogEntry);
    assert!(view.conflict);
    assert_eq!(view.form.expect("a form").amount, "75");
    shell.serve(
        "GET /api/logs/a",
        with(
            log("a", "dinner", "200", "5"),
            json!({ "updated_at": "v2" }),
        ),
    );
    shell.page(PageEvent::LogEntry(log_entry::Event::Reload));
    let view = shown!(shell, LogEntry);
    assert_eq!(
        (view.conflict, view.form.expect("a form").slot),
        (false, Some(MealSlot::Dinner))
    );
}

#[test]
fn a_log_is_deleted_only_after_confirming() {
    let mut shell = entry(log("a", "lunch", "200", "5"));
    shell.page(PageEvent::LogEntry(log_entry::Event::ConfirmDelete));
    assert!(shell.waiting().is_empty());
    shell.page(PageEvent::LogEntry(log_entry::Event::Delete));
    shell.page(PageEvent::LogEntry(log_entry::Event::ConfirmDelete));
    shell.fail("DELETE /api/logs/a", 404, "not_found");
    assert_eq!(shell.path(), "/home?date=2026-03-10");
}

#[test]
fn a_failed_log_delete_keeps_the_log_until_a_retry_succeeds() {
    let mut shell = entry(log("a", "lunch", "200", "5"));
    let act = |shell: &mut Shell, event| shell.page(PageEvent::LogEntry(event));
    act(&mut shell, log_entry::Event::Delete);
    assert!(shown!(shell, LogEntry).confirming_delete);
    act(&mut shell, log_entry::Event::CancelDelete);
    assert!(!shown!(shell, LogEntry).confirming_delete);
    act(&mut shell, log_entry::Event::Delete);
    act(&mut shell, log_entry::Event::ConfirmDelete);
    assert!(shown!(shell, LogEntry).deleting);
    shell.fail("DELETE /api/logs/a", 500, "internal");
    let view = shown!(shell, LogEntry);
    assert!(!view.deleting && !view.confirming_delete && !view.conflict);
    assert_eq!(
        view.form.expect("a form").error.as_deref(),
        Some("server says internal")
    );
    assert_eq!(shell.path(), "/logs/a");
    act(&mut shell, log_entry::Event::ConfirmDelete);
    assert!(shell.waiting().is_empty());
    act(&mut shell, log_entry::Event::Delete);
    act(&mut shell, log_entry::Event::ConfirmDelete);
    shell.reply("DELETE /api/logs/a", json!(null));
    assert_eq!(shell.path(), "/home?date=2026-03-10");
}

#[test]
fn a_second_delete_keeps_the_log_delete_confirmation() {
    let mut shell = entry(log("a", "lunch", "200", "5"));
    let act = |shell: &mut Shell, event| shell.page(PageEvent::LogEntry(event));
    act(&mut shell, log_entry::Event::Delete);
    act(&mut shell, log_entry::Event::Delete);
    assert!(shown!(shell, LogEntry).confirming_delete);
    act(&mut shell, log_entry::Event::CancelDelete);
    assert!(!shown!(shell, LogEntry).confirming_delete);
    act(&mut shell, log_entry::Event::Delete);
    act(&mut shell, log_entry::Event::Delete);
    assert!(shown!(shell, LogEntry).confirming_delete);
    act(&mut shell, log_entry::Event::ConfirmDelete);
    assert!(shown!(shell, LogEntry).deleting);
    shell.reply("DELETE /api/logs/a", json!(null));
    assert_eq!(shell.path(), "/home?date=2026-03-10");
}

#[test]
fn saving_a_log_keeps_its_delete_confirmation_and_conflict() {
    let mut shell = entry(log("a", "lunch", "200", "5"));
    let act = |shell: &mut Shell, event| shell.page(PageEvent::LogEntry(event));
    edit(&mut shell, FormEvent::Amount("75".into()));
    act(&mut shell, log_entry::Event::Delete);
    act(&mut shell, log_entry::Event::Submit);
    assert!(shell.is_waiting("PUT /api/logs/a"));
    let view = shown!(shell, LogEntry);
    assert!(view.confirming_delete && view.form.expect("a form").busy);
    shell.fail("PUT /api/logs/a", 409, "conflict");
    let view = shown!(shell, LogEntry);
    assert!(view.confirming_delete && view.conflict);
    assert!(view.form.expect("a form").error.is_some());
    act(&mut shell, log_entry::Event::Delete);
    assert!(shown!(shell, LogEntry).confirming_delete);
}

fn act(shell: &mut Shell, event: Event) {
    shell.page(PageEvent::Search(event));
}

fn hit(id: &str) -> Value {
    json!({ "type": "product", "product": { "id": id, "name": id, "brand": null, "categories": [],
        "nutrition_summary": { "per_100g": { "energy_kcal": "380.4" } } } })
}

fn results(shell: &Shell) -> (Vec<String>, bool, Option<String>) {
    match shown!(shell, Search).body {
        Body::Results {
            rows,
            has_more,
            more_error,
            ..
        } => (
            rows.into_iter().map(|r| r.id).collect(),
            has_more,
            more_error,
        ),
        other => panic!("{other:?}"),
    }
}

#[test]
fn typing_searches_once_it_pauses_and_only_the_newest_answer_counts() {
    let mut shell = Shell::open_native("/search", |_| {});
    for text in ["o", "oa", " oats "] {
        act(&mut shell, Event::Query(text.into()));
    }
    assert!(shell.waiting().is_empty());
    shell.wait();
    assert_eq!(
        shell.waiting(),
        ["GET /api/log-items/search?q=oats&scope=all&offset=0&limit=25"]
    );
    act(&mut shell, Event::Query("milk".into()));
    shell.wait();
    shell.reply(
        "GET /api/log-items/search?q=oats",
        json!({ "items": [hit("oats")] }),
    );
    assert!(shell.is_waiting("GET /api/log-items/search?q=milk"));
    let unknown = json!({ "type": "recipe", "recipe": {} });
    shell.reply(
        "GET /api/log-items/search?q=milk",
        json!({ "items": [hit("milk"), unknown, hit("milk")] }),
    );
    assert_eq!(results(&shell).0, ["milk"]);
    act(&mut shell, Event::Query(" ".into()));
    assert!(matches!(shown!(shell, Search).body, Body::Recents { .. }));
}

#[test]
fn more_results_append_once_and_a_failed_page_can_be_retried() {
    let mut shell = Shell::open_native("/search", |_| {});
    act(&mut shell, Event::Query("oats".into()));
    act(&mut shell, Event::Submit);
    shell.reply(
        "GET /api/log-items/search",
        json!({ "items": [hit("a")], "next_offset": 25 }),
    );
    act(&mut shell, Event::LoadMore);
    act(&mut shell, Event::LoadMore);
    assert_eq!(shell.waiting().len(), 1);
    shell.fail(
        "GET /api/log-items/search?q=oats&scope=all&offset=25",
        500,
        "internal",
    );
    assert_eq!(
        (results(&shell).0, results(&shell).2.is_some()),
        (vec!["a".to_owned()], true)
    );
    act(&mut shell, Event::LoadMore);
    shell.reply(
        "GET /api/log-items/search",
        json!({ "items": [hit("a"), hit("b")] }),
    );
    assert_eq!(results(&shell), (vec!["a".into(), "b".into()], false, None));
    act(&mut shell, Event::LoadMore);
    assert!(shell.waiting().is_empty());
}

#[test]
fn the_users_own_foods_list_without_a_query_and_a_new_scope_drops_the_old_answer() {
    let mut shell = Shell::open("/search");
    act(&mut shell, Event::Scope(Scope::MyFoods));
    act(&mut shell, Event::Scope(Scope::MyMeals));
    shell.reply(
        "GET /api/log-items/search?q=&scope=my_foods",
        json!({ "items": [hit("a")] }),
    );
    assert!(shell.is_waiting("GET /api/log-items/search?q=&scope=my_meals"));
    act(&mut shell, Event::Scope(Scope::History));
    assert!(matches!(shown!(shell, Search).body, Body::Recents { .. }));
}

#[test]
fn category_operators_complete_from_the_server() {
    let mut shell = Shell::open_with("/search", |s| {
        s.serve("GET /api/log-items/search", json!({ "items": [] }))
    });
    act(&mut shell, Event::Query("oats cat".into()));
    let texts = |shell: &Shell| {
        shown!(shell, Search)
            .completions
            .into_iter()
            .map(|c| c.text)
            .collect::<Vec<_>>()
    };
    assert_eq!(texts(&shell), ["category:"]);
    act(&mut shell, Event::Complete("category:".into()));
    act(&mut shell, Event::Query("oats category:break".into()));
    shell.wait();
    shell.reply(
        "GET /api/foods/categories?q=break&limit=8",
        json!({ "items": [{ "value": "breakfast cereals", "count": 3 }] }),
    );
    assert_eq!(texts(&shell), ["category:\"breakfast cereals\""]);
    act(
        &mut shell,
        Event::Complete("category:\"breakfast cereals\"".into()),
    );
    assert_eq!(
        shown!(shell, Search).query,
        "oats category:\"breakfast cereals\""
    );
}

#[test]
fn a_recent_amount_logs_in_one_tap() {
    let mut shell = Shell::open_with("/search?meal_slot=lunch", |s| {
        s.serve("GET /api/logs/recent-items", used("62.5", "g"))
    });
    let chips = |shell: &Shell| match shown!(shell, Search).body {
        Body::Recents { rows, .. } => rows[0].chips.iter().map(|c| c.state).collect::<Vec<_>>(),
        other => panic!("{other:?}"),
    };
    let add = Event::QuickAdd {
        key: "product:oats".into(),
        quantity: Quantity::new("62.5", "g"),
    };
    act(&mut shell, add.clone());
    act(&mut shell, add);
    assert_eq!(chips(&shell), [ChipState::Adding, ChipState::Blocked]);
    assert_eq!(shell.waiting().len(), 1);
    assert_eq!(shell.body("POST /api/logs")["meal_slot"], "lunch");
    shell.reply("POST /api/logs", log("a", "lunch", "100", "5"));
    assert_eq!(chips(&shell), [ChipState::Added, ChipState::Ready]);
    shell.wait();
    assert_eq!(chips(&shell), [ChipState::Ready, ChipState::Ready]);
}

#[test]
fn a_quick_add_matches_a_chip_by_its_displayed_amount_and_keeps_the_typed_amount() {
    let mut shell = Shell::open_with("/search?meal_slot=lunch", |s| {
        s.serve("GET /api/logs/recent-items", used("62.5", "g"))
    });
    let chips = |shell: &Shell| match shown!(shell, Search).body {
        Body::Recents { rows, .. } => rows[0].chips.iter().map(|c| c.state).collect::<Vec<_>>(),
        other => panic!("{other:?}"),
    };
    act(
        &mut shell,
        Event::QuickAdd {
            key: "product:oats".into(),
            quantity: Quantity::new("62.501", "g"),
        },
    );
    assert_eq!(chips(&shell), [ChipState::Adding, ChipState::Blocked]);
    assert_eq!(shell.body("POST /api/logs")["quantity"]["amount"], "62.501");
    shell.reply("POST /api/logs", log("a", "lunch", "100", "5"));
    assert_eq!(chips(&shell), [ChipState::Added, ChipState::Ready]);
    shell.wait();
    assert_eq!(chips(&shell), [ChipState::Ready, ChipState::Ready]);
}

#[test]
fn a_failed_quick_add_clears_the_chip_and_can_be_retried() {
    let mut shell = Shell::open_with("/search?meal_slot=lunch", |s| {
        s.serve("GET /api/logs/recent-items", used("62.5", "g"))
    });
    let chips = |shell: &Shell| match shown!(shell, Search).body {
        Body::Recents { rows, .. } => rows[0].chips.iter().map(|c| c.state).collect::<Vec<_>>(),
        other => panic!("{other:?}"),
    };
    let add = Event::QuickAdd {
        key: "product:oats".into(),
        quantity: Quantity::new("62.5", "g"),
    };
    act(&mut shell, add.clone());
    shell.fail("POST /api/logs", 500, "internal");
    assert_eq!(chips(&shell), [ChipState::Ready, ChipState::Ready]);
    assert_eq!(
        shown!(shell, Search).add_error.as_deref(),
        Some("server says internal")
    );
    act(&mut shell, add);
    assert_eq!(chips(&shell), [ChipState::Adding, ChipState::Blocked]);
    assert!(shown!(shell, Search).add_error.is_none());
    shell.reply("POST /api/logs", log("a", "lunch", "100", "5"));
    assert_eq!(chips(&shell), [ChipState::Added, ChipState::Ready]);
    shell.wait();
    assert_eq!(chips(&shell), [ChipState::Ready, ChipState::Ready]);
}

#[test]
fn a_barcode_problem_is_not_not_found_and_keeps_the_typed_code() {
    let mut shell = Shell::open_with("/search", |s| s.hold("GET /api/foods/barcode"));
    act(&mut shell, Event::Scope(Scope::Barcode));
    act(&mut shell, Event::Barcode(" 123 ".into()));
    act(&mut shell, Event::LookUpBarcode);
    match shown!(shell, Search).body {
        Body::Barcode {
            code,
            looking_up,
            message,
            not_found,
            problem,
            ..
        } => {
            assert_eq!(code, " 123 ");
            assert!(looking_up && !not_found && message.is_none() && problem.is_none());
        }
        other => panic!("{other:?}"),
    }
    shell.fail("GET /api/foods/barcode/123", 500, "internal");
    let view = shown!(shell, Search);
    assert!(!view.offers_ad_hoc);
    match view.body {
        Body::Barcode {
            code,
            looking_up,
            message,
            not_found,
            problem,
            ..
        } => {
            assert_eq!(code, " 123 ");
            assert!(!looking_up && !not_found);
            assert!(message.is_some() && problem.is_some());
        }
        other => panic!("{other:?}"),
    }
    act(&mut shell, Event::Barcode("456".into()));
    match shown!(shell, Search).body {
        Body::Barcode {
            code,
            message,
            problem,
            ..
        } => {
            assert_eq!(code, "456");
            assert!(message.is_none() && problem.is_none());
        }
        other => panic!("{other:?}"),
    }
}

#[test]
fn closing_the_overlay_scanner_stops_the_camera_and_ignores_its_lookup() {
    let mut shell = Shell::open_with("/search", |s| s.hold("GET /api/foods/barcode"));
    act(&mut shell, Event::OpenScanner);
    assert!(shell.told.contains(&ShellOp::StartScanner));
    assert!(shown!(shell, Search).overlay.is_some());
    act(&mut shell, Event::Scanner(ScannerEvent::Started));
    let overlay = shown!(shell, Search).overlay.expect("overlay");
    assert_eq!(overlay.scanner, Scanner::Scanning);
    act(
        &mut shell,
        Event::Scanner(ScannerEvent::Detected(" 123 ".into())),
    );
    let overlay = shown!(shell, Search).overlay.expect("overlay");
    assert_eq!(overlay.code, "123");
    assert!(overlay.looking_up);
    assert!(shell.is_waiting("GET /api/foods/barcode/123"));
    shell.told.clear();
    act(&mut shell, Event::CloseScanner);
    let view = shown!(shell, Search);
    assert!(view.overlay.is_none());
    assert!(shell.told.contains(&ShellOp::StopScanner));
    shell.fail("GET /api/foods/barcode/123", 404, "not_found");
    assert_eq!(shell.path(), "/search");
    assert!(shown!(shell, Search).overlay.is_none());
    act(&mut shell, Event::Scope(Scope::Barcode));
    match shown!(shell, Search).body {
        Body::Barcode {
            code, not_found, ..
        } => {
            assert_eq!(code, "123");
            assert!(!not_found);
        }
        other => panic!("{other:?}"),
    }
}

#[test]
fn a_scanned_barcode_opens_its_food_with_the_lookup_note() {
    let mut shell = Shell::open_with("/search?date=2026-03-09", |s| {
        s.hold("GET /api/foods/barcode")
    });
    act(&mut shell, Event::Scope(Scope::Barcode));
    act(&mut shell, Event::Scan);
    act(
        &mut shell,
        Event::Scanner(ScannerEvent::Detected(" 8901 ".into())),
    );
    shell.reply(
        "GET /api/foods/barcode/8901",
        with(food("oats"), json!({ "lookup": { "note": "from cache" } })),
    );
    assert_eq!(
        shell.path(),
        "/foods/oats?date=2026-03-09&lookup_note=from%20cache"
    );
    assert_eq!(shown!(shell, Food).name, "Oats");
}

#[test]
fn an_unknown_barcode_offers_to_log_by_hand_and_a_late_answer_is_ignored() {
    let mut shell = Shell::open("/search");
    act(&mut shell, Event::Scope(Scope::Barcode));
    assert!(!shown!(shell, Search).offers_ad_hoc);
    act(&mut shell, Event::Barcode("123".into()));
    act(&mut shell, Event::LookUpBarcode);
    act(&mut shell, Event::Scope(Scope::All));
    act(&mut shell, Event::Scope(Scope::Barcode));
    shell.reply(
        "GET /api/foods/barcode/123",
        with(food("oats"), json!({ "lookup": { "note": null } })),
    );
    assert_eq!(shell.path(), "/search");
    act(&mut shell, Event::LookUpBarcode);
    shell.fail("GET /api/foods/barcode/123", 404, "not_found");
    assert!(shown!(shell, Search).offers_ad_hoc);
    act(&mut shell, Event::CreateAdHoc);
    assert_eq!(shell.path(), "/logs/new/ad-hoc?barcode=123");
}
