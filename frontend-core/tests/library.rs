mod support;
use calco_core::{
    app::PageEvent,
    ctx::Status,
    ctx::{ShellOp, ShellReply},
    form::FormEvent,
    model::KeyScope,
    model::MealSlot,
    page::{
        food_editor::{self, Event},
        goals,
        library::{FoodEvent, LibraryListEvent},
        meal, meal_editor,
        settings::{self, CopyState, KeysEvent, NewKeyEvent, SlotsEvent},
        users::{CreateUserEvent, EditUserEvent},
    },
};
use serde_json::{Value, json};
use support::*;

fn edit(shell: &mut Shell, event: Event) {
    shell.page(PageEvent::FoodEditor(event));
}

fn amounts(shell: &mut Shell, values: [&str; 4]) {
    for (index, amount) in values.into_iter().enumerate() {
        edit(
            shell,
            Event::NutrientAmount {
                index: index as u32,
                amount: amount.into(),
            },
        );
    }
}

fn editor(shell: &Shell) -> food_editor::View {
    shown!(shell, FoodEditor)
}

/// Submits a form that must be refused and returns why.
fn refusal(shell: &mut Shell) -> String {
    edit(shell, Event::Submit);
    assert!(shell.waiting().is_empty(), "{:?}", shell.waiting());
    editor(shell).error.expect("an error")
}

#[test]
fn a_new_food_needs_a_name_and_the_four_core_nutrients() {
    let mut shell = Shell::open_native("/foods/custom/new", |_| {});
    assert_eq!(refusal(&mut shell), "Food name is required.");
    edit(&mut shell, Event::Name(" Dal ".into()));
    assert_eq!(refusal(&mut shell), "Enter an amount for Energy.");
    amounts(&mut shell, ["120", "8", "0", "x"]);
    assert_eq!(refusal(&mut shell), "Enter a valid amount for Fat.");
    amounts(&mut shell, ["120", "8", "0", "1000000001"]);
    assert_eq!(refusal(&mut shell), "The amount for Fat is too large.");
    amounts(&mut shell, ["120", "8", "0", "0,5"]);
    edit(&mut shell, Event::AddCategory("Lentils, LENTILS , ".into()));
    edit(&mut shell, Event::Submit);
    edit(&mut shell, Event::Submit);
    assert_eq!(shell.waiting().len(), 1);
    let body = shell.body("POST /api/foods/custom");
    assert_eq!(
        (&body["name"], &body["categories"], &body["brand"]),
        (&json!("Dal"), &json!(["lentils"]), &json!(null))
    );
    assert_eq!(
        body["nutrients"][3],
        json!({ "code": "FAT_G", "amount_per_100g": 0.5 })
    );
    assert_eq!(body.get("expected_updated_at"), None);
    shell.serve("GET /api/foods/dal", food("dal"));
    shell.serve("GET /api/foods/custom", json!({ "items": [] }));
    shell.reply("POST /api/foods/custom", json!({ "id": "dal" }));
    assert_eq!(shell.path(), "/foods/custom/dal");
}

#[test]
fn servings_need_different_units_a_weight_and_a_portion_that_uses_one_of_them() {
    let mut shell = Shell::open_native("/foods/custom/new", |_| {});
    edit(&mut shell, Event::Name("Dal".into()));
    amounts(&mut shell, ["1", "1", "1", "1"]);
    let mut serving = |index: u32, unit: &str, grams: &str| {
        edit(&mut shell, Event::AddServing);
        edit(
            &mut shell,
            Event::ServingUnit {
                index,
                unit: unit.into(),
            },
        );
        edit(
            &mut shell,
            Event::ServingGrams {
                index,
                grams: grams.into(),
            },
        );
    };
    serving(0, "bowl", "0");
    serving(1, " bowl ", "150");
    assert!(refusal(&mut shell).contains("unique unit (duplicate: bowl)"));
    edit(&mut shell, Event::RemoveServing(1));
    assert!(refusal(&mut shell).contains("positive number (got: 0)"));
    edit(
        &mut shell,
        Event::ServingGrams {
            index: 0,
            grams: "150".into(),
        },
    );
    edit(&mut shell, Event::DefaultUnit("bowl".into()));
    edit(&mut shell, Event::DefaultQuantity("".into()));
    assert!(refusal(&mut shell).contains("Default portion"));
    edit(&mut shell, Event::DefaultQuantity("2".into()));
    edit(
        &mut shell,
        Event::ServingUnit {
            index: 0,
            unit: "katori".into(),
        },
    );
    assert_eq!(editor(&shell).default_unit, "katori");
    edit(&mut shell, Event::Submit);
    let body = shell.body("POST /api/foods/custom");
    assert_eq!(
        (&body["default_quantity"], &body["default_unit"]),
        (&json!("2"), &json!("katori"))
    );
}

#[test]
fn food_editor_view_mode_names_create_edit_and_log() {
    let create = Shell::open("/foods/custom/new");
    assert_eq!(
        shown!(create, FoodEditor).mode,
        food_editor::FoodEditorMode::Create
    );
    let edit = editing(food("oats"));
    assert_eq!(
        shown!(edit, FoodEditor).mode,
        food_editor::FoodEditorMode::Edit { id: "oats".into() }
    );
    let log = Shell::open("/logs/new/ad-hoc?date=2026-03-09&meal_slot=dinner");
    let view = shown!(log, FoodEditor);
    assert_eq!(view.mode, food_editor::FoodEditorMode::Log);
    let fields = view.log.expect("log fields");
    assert_eq!(
        (
            fields.date.as_str(),
            fields.slot,
            fields.amount.as_str(),
            fields.unit.as_str(),
            fields.keep_food,
        ),
        ("2026-03-09", Some(MealSlot::Dinner), "1", "serving", false)
    );
}

#[test]
fn removing_the_serving_a_portion_uses_clears_the_portion() {
    let mut shell = Shell::open("/foods/custom/new");
    edit(&mut shell, Event::AddServing);
    edit(
        &mut shell,
        Event::ServingUnit {
            index: 0,
            unit: "bowl".into(),
        },
    );
    edit(&mut shell, Event::DefaultUnit("bowl".into()));
    edit(&mut shell, Event::RemoveServing(0));
    assert_eq!(
        (editor(&shell).default_unit, editor(&shell).default_quantity),
        (String::new(), String::new())
    );
}

fn editing(saved: Value) -> Shell {
    Shell::open_with("/foods/custom/oats/edit", |s| {
        s.serve("GET /api/foods/oats", saved)
    })
}

#[test]
fn an_untouched_food_saves_back_exactly_even_above_the_limits() {
    let mut saved = food("oats");
    saved["nutrients"][0]["amount_per_100g"] = json!("2000000000");
    let mut shell = editing(saved);
    edit(&mut shell, Event::Submit);
    let body = shell.body("PUT /api/foods/custom/oats");
    assert_eq!(
        body["servings"],
        json!([{ "unit": "cup", "grams_per_unit": 40.123456 }])
    );
    assert_eq!(
        (&body["source_url"], &body["expected_updated_at"]),
        (&json!("https://www.mill.example/oats"), &json!("v1"))
    );
    shell.fail("PUT /api/foods/custom/oats", 500, "internal");
    edit(
        &mut shell,
        Event::NutrientAmount {
            index: 0,
            amount: "2000000001".into(),
        },
    );
    assert!(refusal(&mut shell).contains("too large"));
}

#[test]
fn a_food_changed_elsewhere_keeps_the_draft_until_reloaded() {
    let mut shell = editing(food("oats"));
    edit(&mut shell, Event::Name("Mine".into()));
    edit(&mut shell, Event::Submit);
    shell.fail("PUT /api/foods/custom/oats", 409, "conflict");
    assert_eq!(
        (editor(&shell).conflict, editor(&shell).name.as_str()),
        (true, "Mine")
    );
    edit(&mut shell, Event::Brand("Edited".into()));
    assert!(editor(&shell).conflict && editor(&shell).error.is_none());
    shell.serve(
        "GET /api/foods/oats",
        with(
            food("oats"),
            json!({ "name": "Theirs", "updated_at": "v2" }),
        ),
    );
    edit(&mut shell, Event::Reload);
    assert_eq!(
        (editor(&shell).conflict, editor(&shell).name.as_str()),
        (false, "Theirs")
    );
}

fn by_hand(path: &str) -> Shell {
    let mut shell = Shell::open(path);
    edit(&mut shell, Event::Name("Thali".into()));
    amounts(&mut shell, ["600", "20", "80", "15"]);
    shell
}

#[test]
fn a_food_logged_by_hand_sends_the_portion_totals() {
    let mut shell = by_hand("/logs/new/ad-hoc?date=2026-03-09&meal_slot=dinner");
    edit(&mut shell, Event::LogDate("soon".into()));
    assert!(refusal(&mut shell).contains("valid date"));
    edit(&mut shell, Event::LogDate("2026-03-08".into()));
    edit(&mut shell, Event::Submit);
    let body = shell.body("POST /api/logs/ad-hoc");
    assert_eq!(
        (&body["log_date"], &body["meal_slot"]),
        (&json!("2026-03-08"), &json!("dinner"))
    );
    assert_eq!(
        body["quantity"],
        json!({ "amount": "1", "unit": "serving" })
    );
    assert_eq!(body["nutrients"], nutrients("600", "20", "80", "15"));
}

#[test]
fn keeping_the_food_stores_it_per_100_g_and_a_failed_log_does_not_save_it_twice() {
    let mut shell = by_hand("/logs/new/ad-hoc?barcode=8901");
    assert!(editor(&shell).log.expect("log fields").keep_food);
    assert_eq!(
        refusal(&mut shell),
        "Weight of this logged portion is required."
    );
    edit(&mut shell, Event::PortionWeight("400".into()));
    edit(&mut shell, Event::LogAmount("2".into()));
    edit(&mut shell, Event::Submit);
    let body = shell.body("POST /api/foods/custom");
    assert_eq!(
        body["nutrients"][0],
        json!({ "code": "ENERGY_KCAL", "amount_per_100g": 150.0 })
    );
    assert_eq!(
        body["servings"],
        json!([{ "unit": "serving", "grams_per_unit": 200.0 }])
    );
    assert_eq!(
        (&body["barcode"], &body["default_quantity"]),
        (&json!("8901"), &json!("2"))
    );
    shell.reply("POST /api/foods/custom", json!({ "id": "thali" }));
    assert_eq!(
        shell.body("POST /api/logs")["item"],
        json!({ "type": "product", "id": "thali" })
    );
    shell.fail("POST /api/logs", 422, "invalid");
    let view = editor(&shell);
    assert!(view.food_locked && view.error.expect("an error").contains("saved"));
    assert!(view.log.expect("log fields").keep_food);
    edit(&mut shell, Event::KeepFood(false));
    edit(&mut shell, Event::PortionWeight("999".into()));
    assert_eq!(
        editor(&shell).log.expect("log fields").portion_weight,
        "400"
    );
    edit(&mut shell, Event::Name("Other".into()));
    assert_eq!(editor(&shell).name, "Thali");
    edit(&mut shell, Event::Submit);
    assert_eq!(shell.waiting(), ["POST /api/logs"]);
    shell.reply("POST /api/logs", log("a", "lunch", "600", "20"));
    assert_eq!(shell.path(), "/home?date=2026-03-10");
}

#[test]
fn turning_off_keeping_logs_by_hand_without_saving_a_food() {
    let mut shell = Shell::open("/logs/new/ad-hoc?barcode=8901");
    assert!(editor(&shell).log.expect("log fields").keep_food);
    edit(&mut shell, Event::KeepFood(false));
    assert!(!editor(&shell).log.expect("log fields").keep_food);
    edit(&mut shell, Event::Name("Thali".into()));
    amounts(&mut shell, ["600", "20", "80", "15"]);
    edit(&mut shell, Event::Submit);
    assert_eq!(shell.waiting(), ["POST /api/logs/ad-hoc"]);
    assert_eq!(shell.body("POST /api/logs/ad-hoc")["name"], "Thali");
    shell.reply("POST /api/logs/ad-hoc", log("a", "lunch", "600", "20"));
    assert_eq!(shell.path(), "/home?date=2026-03-10");
}

#[test]
fn keeping_a_food_without_a_barcode_saves_it_before_logging() {
    let mut shell = by_hand("/logs/new/ad-hoc?date=2026-03-09");
    assert!(!editor(&shell).log.expect("log fields").keep_food);
    edit(&mut shell, Event::KeepFood(true));
    assert!(editor(&shell).log.expect("log fields").keep_food);
    edit(&mut shell, Event::PortionWeight("400".into()));
    edit(&mut shell, Event::Submit);
    assert_eq!(shell.waiting().len(), 1);
    let body = shell.body("POST /api/foods/custom");
    assert_eq!(
        (&body["name"], &body["barcode"]),
        (&json!("Thali"), &json!(null))
    );
    shell.reply("POST /api/foods/custom", json!({ "id": "thali" }));
    assert_eq!(
        shell.body("POST /api/logs")["item"],
        json!({ "type": "product", "id": "thali" })
    );
    shell.reply("POST /api/logs", log("a", "lunch", "600", "20"));
    assert_eq!(shell.path(), "/home?date=2026-03-10");
}

#[test]
fn an_amount_in_grams_needs_no_portion_weight() {
    let mut shell = by_hand("/logs/new/ad-hoc?barcode=8901");
    edit(&mut shell, Event::LogUnit("g".into()));
    edit(&mut shell, Event::LogAmount("200".into()));
    edit(&mut shell, Event::Submit);
    let body = shell.body("POST /api/foods/custom");
    assert_eq!(body["nutrients"][0]["amount_per_100g"], 300.0);
}

#[test]
fn a_portion_that_would_store_an_impossible_food_is_refused() {
    let mut shell = by_hand("/logs/new/ad-hoc?barcode=8901");
    edit(&mut shell, Event::PortionWeight("0.000001".into()));
    assert!(refusal(&mut shell).contains("too large"));
}

#[test]
fn the_library_filters_deletes_and_keeps_rows_it_could_not_delete() {
    let other = with(food("rice"), json!({ "name": "Rice", "brand": null }));
    let mut shell = Shell::open_with("/foods/custom", |s| {
        s.serve(
            "GET /api/foods/custom",
            json!({ "items": [food("oats"), other] }),
        )
    });
    let ids = |shell: &Shell| {
        shown!(shell, Library)
            .rows
            .into_iter()
            .map(|r| r.id)
            .collect::<Vec<_>>()
    };
    let act = |shell: &mut Shell, event| shell.page(PageEvent::Library(event));
    act(&mut shell, LibraryListEvent::Query(" MILL".into()));
    assert_eq!(ids(&shell), ["oats"]);
    act(&mut shell, LibraryListEvent::Query("zzz".into()));
    assert!(shown!(shell, Library).empty.is_some());
    act(&mut shell, LibraryListEvent::Query("".into()));
    act(&mut shell, LibraryListEvent::ConfirmDelete);
    assert!(shell.waiting().is_empty());
    act(&mut shell, LibraryListEvent::Delete("oats".into()));
    act(&mut shell, LibraryListEvent::ConfirmDelete);
    shell.fail("DELETE /api/foods/custom/oats", 500, "internal");
    assert_eq!(ids(&shell).len(), 2);
    act(&mut shell, LibraryListEvent::Delete("oats".into()));
    act(&mut shell, LibraryListEvent::ConfirmDelete);
    shell.hold("GET /api/foods/custom");
    shell.reply("DELETE /api/foods/custom/oats", json!(null));
    assert_eq!(ids(&shell), ["rice"]);
}

#[test]
fn custom_food_and_meal_views_carry_their_entity_ids() {
    let food_shell = Shell::open_with("/foods/custom/oats", |s| {
        s.serve("GET /api/foods/oats", food("oats"));
        s.serve("GET /api/foods/custom", json!({ "items": [] }));
    });
    assert_eq!(shown!(food_shell, CustomFood).id, "oats");
    let meal_shell = Shell::open_with("/meals/m1", meals);
    assert_eq!(shown!(meal_shell, Meal).id, "m1");
}

#[test]
fn only_a_secure_source_page_is_linked() {
    let link = |url: &str| {
        let shell = Shell::open_with("/foods/custom/oats", |s| {
            s.serve(
                "GET /api/foods/oats",
                with(food("oats"), json!({ "source_url": url })),
            );
            s.serve("GET /api/foods/custom", json!({ "items": [] }));
        });
        shown!(shell, CustomFood).source_label
    };
    assert_eq!(
        link("https://www.mill.example/oats").as_deref(),
        Some("mill.example")
    );
    assert_eq!(link("http://mill.example"), None);
    assert_eq!(link("javascript:alert(1)"), None);
}

#[test]
fn a_custom_food_is_deleted_only_after_confirming() {
    let mut shell = Shell::open_with("/foods/custom/oats", |s| {
        s.serve("GET /api/foods/oats", food("oats"));
        s.serve("GET /api/foods/custom", json!({ "items": [] }));
    });
    shell.page(PageEvent::CustomFood(FoodEvent::ConfirmDelete));
    shell.page(PageEvent::CustomFood(FoodEvent::Delete));
    assert!(shell.waiting().is_empty());
    shell.page(PageEvent::CustomFood(FoodEvent::ConfirmDelete));
    shell.reply("DELETE /api/foods/custom/oats", json!(null));
    assert_eq!(shell.path(), "/foods/custom");
}

fn meals(shell: &mut Shell) {
    shell.serve("GET /api/meals", json!({ "items": [meal("m1")] }));
    shell.serve("GET /api/meals/m1", meal("m1"));
    shell.serve(
        "GET /api/meals/m1/nutrients",
        json!({ "nutrients": nutrients("420", "14", "62", "9") }),
    );
    shell.serve("GET /api/foods/oats", food("oats"));
}

#[test]
fn a_meal_is_logged_by_weight_and_previews_the_newest_amount() {
    let mut shell = Shell::open_native("/meals/m1?date=2026-03-09", meals);
    let view = shown!(shell, Meal);
    assert_eq!(
        (
            view.components[0].name.as_str(),
            view.form.expect("a form").amount.as_str()
        ),
        ("Oats", "300")
    );
    shell.hold("GET /api/meals/m1/nutrients");
    for amount in ["1", "15", "150"] {
        shell.page(PageEvent::Meal(meal::Event::Form(FormEvent::Amount(
            amount.into(),
        ))));
    }
    shell.wait();
    assert_eq!(
        shell.waiting(),
        ["GET /api/meals/m1/nutrients?amount=150&unit=g"]
    );
    shell.reply(
        "GET /api/meals/m1/nutrients",
        json!({ "nutrients": nutrients("210", "7", "31", "4.5") }),
    );
    assert_eq!(
        shown!(shell, Meal).nutrition.expect("a preview").kcal,
        "210 kcal"
    );
    shell.page(PageEvent::Meal(meal::Event::Form(FormEvent::Unit(
        "cup".into(),
    ))));
    shell.page(PageEvent::Meal(meal::Event::Submit));
    assert!(
        shown!(shell, Meal)
            .form
            .expect("a form")
            .error
            .expect("an error")
            .contains("weight unit")
    );
    shell.page(PageEvent::Meal(meal::Event::Form(FormEvent::Unit(
        "g".into(),
    ))));
    shell.page(PageEvent::Meal(meal::Event::Submit));
    assert_eq!(
        shell.body("POST /api/logs")["item"],
        json!({ "type": "meal", "id": "m1" })
    );
}

#[test]
fn a_meal_with_a_deleted_food_can_be_repaired_but_not_logged() {
    let mut shell = Shell::open_with("/meals/m1", |s| {
        meals(s);
        s.hold("GET /api/meals/m1");
        s.hold("GET /api/foods/oats");
    });
    shell.fail("GET /api/meals/m1", 404, "missing_components");
    shell.fail("GET /api/foods/oats", 404, "not_found");
    let view = shown!(shell, Meal);
    assert!(view.degraded && view.form.is_none());
    assert_eq!(
        (view.name.as_str(), view.components[0].name.as_str()),
        ("Porridge", "Unknown food")
    );
    shell.page(PageEvent::Meal(meal::Event::Edit));
    let view = shown!(shell, MealEditor);
    assert_eq!((view.status, view.rows.len()), (Status::Ready, 1));
}

#[test]
fn a_failed_meal_delete_reports_it_and_can_be_confirmed_again() {
    let mut shell = Shell::open_with("/meals/m1", meals);
    let act = |shell: &mut Shell, event| shell.page(PageEvent::Meal(event));
    act(&mut shell, meal::Event::Delete);
    assert!(shown!(shell, Meal).confirming_delete);
    act(&mut shell, meal::Event::CancelDelete);
    assert!(!shown!(shell, Meal).confirming_delete);
    act(&mut shell, meal::Event::Delete);
    act(&mut shell, meal::Event::ConfirmDelete);
    assert!(shown!(shell, Meal).deleting);
    shell.fail("DELETE /api/meals/m1", 500, "internal");
    let view = shown!(shell, Meal);
    assert!(!view.deleting && !view.confirming_delete);
    assert_eq!(view.delete_error.as_deref(), Some("server says internal"));
    assert_eq!(shell.path(), "/meals/m1");
    act(&mut shell, meal::Event::Delete);
    let view = shown!(shell, Meal);
    assert!(view.confirming_delete && view.delete_error.is_none());
    act(&mut shell, meal::Event::ConfirmDelete);
    shell.reply("DELETE /api/meals/m1", json!(null));
    assert_eq!(shell.path(), "/meals");
}

#[test]
fn a_meal_quick_adds_its_whole_portion_and_a_deletion_waits_for_it() {
    let mut shell = Shell::open_with("/meals", meals);
    shell.page(PageEvent::Library(LibraryListEvent::QuickAdd("m1".into())));
    shell.page(PageEvent::Library(LibraryListEvent::QuickAdd("m1".into())));
    shell.page(PageEvent::Library(LibraryListEvent::Delete("m1".into())));
    assert_eq!(
        (shell.waiting().len(), shown!(shell, Library).confirming),
        (1, None)
    );
    assert_eq!(
        shell.body("POST /api/logs")["quantity"],
        json!({ "amount": "300", "unit": "g" })
    );
    shell.drop_connection("POST /api/logs");
    assert!(
        shown!(shell, Library)
            .error
            .expect("an error")
            .contains("Check the diary")
    );
}

fn on_meal(shell: &mut Shell, event: meal_editor::Event) {
    shell.page(PageEvent::MealEditor(event));
}

#[test]
fn meal_editor_view_id_names_new_and_existing_meals() {
    let new = Shell::open("/meals/new");
    assert_eq!(shown!(new, MealEditor).id, None);
    let edit = Shell::open_with("/meals/m1/edit", meals);
    assert_eq!(shown!(edit, MealEditor).id.as_deref(), Some("m1"));
}

#[test]
fn a_meal_is_built_by_searching_for_its_foods() {
    use meal_editor::MealEditorEvent::*;
    let mut shell = Shell::open("/meals/new");
    let key = shown!(shell, MealEditor).rows[0].key;
    on_meal(&mut shell, Name("Porridge".into()));
    on_meal(&mut shell, Submit);
    assert!(
        shown!(shell, MealEditor)
            .error
            .expect("an error")
            .contains("At least one component")
    );
    on_meal(
        &mut shell,
        Query {
            key,
            query: "o".into(),
        },
    );
    assert!(!shell.has_timer());
    on_meal(
        &mut shell,
        Query {
            key,
            query: "oa".into(),
        },
    );
    on_meal(
        &mut shell,
        Query {
            key,
            query: "oats".into(),
        },
    );
    shell.wait();
    let hit = json!({ "type": "product", "product": { "id": "oats", "name": "Oats", "brand": null, "nutrition_summary": { "per_100g": {} } },
        "last_used": { "quantity": { "amount": "40", "unit": "g" } } });
    shell.serve("GET /api/foods/oats", food("oats"));
    shell.reply(
        "GET /api/log-items/search?q=oats",
        json!({ "items": [hit] }),
    );
    // What a SwiftUI field does as the tap takes its focus away.
    on_meal(
        &mut shell,
        Query {
            key,
            query: "oats".into(),
        },
    );
    on_meal(
        &mut shell,
        Pick {
            key,
            id: "oats".into(),
        },
    );
    on_meal(&mut shell, AddRow);
    on_meal(&mut shell, TotalAmount("1.1234567".into()));
    on_meal(&mut shell, Submit);
    assert!(shown!(shell, MealEditor).error.is_some());
    on_meal(&mut shell, TotalAmount("250,5".into()));
    on_meal(&mut shell, Submit);
    assert_eq!(
        shell.body("POST /api/meals"),
        json!({ "name": "Porridge", "notes": null, "total_quantity": { "amount": "250.5", "unit": "g" },
            "components": [{ "item": { "type": "product", "id": "oats" }, "quantity": { "amount": "40", "unit": "g" } }] })
    );
}

#[test]
fn an_older_food_search_answer_does_not_replace_a_newer_one() {
    use meal_editor::MealEditorEvent::*;
    let mut shell = Shell::open("/meals/new");
    let key = shown!(shell, MealEditor).rows[0].key;
    on_meal(
        &mut shell,
        Query {
            key,
            query: "oa".into(),
        },
    );
    shell.wait();
    on_meal(
        &mut shell,
        Query {
            key,
            query: "oats".into(),
        },
    );
    shell.wait();
    let hit = |id: &str, name: &str| {
        json!({ "type": "product", "product": { "id": id, "name": name, "brand": null,
            "nutrition_summary": { "per_100g": {} } } })
    };
    shell.reply(
        "GET /api/log-items/search?q=oa&",
        json!({ "items": [hit("old", "Old")] }),
    );
    let row = &shown!(shell, MealEditor).rows[0];
    assert!(row.searching && row.results.is_empty(), "{row:?}");
    shell.reply(
        "GET /api/log-items/search?q=oats",
        json!({ "items": [hit("oats", "Oats")] }),
    );
    let row = &shown!(shell, MealEditor).rows[0];
    assert!(!row.searching);
    assert_eq!(
        row.results
            .iter()
            .map(|r| r.id.as_str())
            .collect::<Vec<_>>(),
        ["oats"]
    );
}

#[test]
fn editing_a_meal_clears_its_stale_preview_until_reloaded() {
    let mut shell = Shell::open_with("/meals/m1/edit", |s| {
        meals(s);
        s.hold("GET /api/meals/m1/nutrients");
    });
    let view = shown!(shell, MealEditor);
    assert!(view.nutrition_loading && view.nutrition.is_none());
    on_meal(
        &mut shell,
        meal_editor::MealEditorEvent::Name("Changed".into()),
    );
    let view = shown!(shell, MealEditor);
    assert!(!view.nutrition_loading && view.nutrition.is_none());
    assert!(view.nutrition_error.is_none());
    shell.reply(
        "GET /api/meals/m1/nutrients",
        json!({ "nutrients": nutrients("420", "14", "62", "9") }),
    );
    let view = shown!(shell, MealEditor);
    assert!(!view.nutrition_loading && view.nutrition.is_none());
    shell.serve(
        "GET /api/meals/m1/nutrients",
        json!({ "nutrients": nutrients("420", "14", "62", "9") }),
    );
    on_meal(&mut shell, meal_editor::MealEditorEvent::Reload);
    assert_eq!(
        shown!(shell, MealEditor).nutrition.expect("preview").kcal,
        "420 kcal"
    );
}

#[test]
fn an_older_meal_editor_preview_does_not_replace_a_reloaded_one() {
    let mut shell = Shell::open_with("/meals/m1/edit", |s| {
        meals(s);
        s.hold("GET /api/meals/m1/nutrients");
    });
    on_meal(&mut shell, meal_editor::MealEditorEvent::Reload);
    assert_eq!(
        shell
            .waiting()
            .iter()
            .filter(|line| line.starts_with("GET /api/meals/m1/nutrients"))
            .count(),
        2
    );
    shell.reply(
        "GET /api/meals/m1/nutrients",
        json!({ "nutrients": nutrients("420", "14", "62", "9") }),
    );
    let view = shown!(shell, MealEditor);
    assert!(
        view.nutrition_loading && view.nutrition.is_none(),
        "{view:?}"
    );
    shell.reply(
        "GET /api/meals/m1/nutrients",
        json!({ "nutrients": nutrients("500", "16", "70", "11") }),
    );
    assert_eq!(
        shown!(shell, MealEditor).nutrition.expect("preview").kcal,
        "500 kcal"
    );
}

#[test]
fn a_stale_meal_editor_preview_failure_still_ends_an_expired_session() {
    let mut shell = Shell::open_with("/meals/m1/edit", |s| {
        meals(s);
        s.hold("GET /api/meals/m1/nutrients");
    });
    on_meal(
        &mut shell,
        meal_editor::MealEditorEvent::Name("Changed".into()),
    );
    shell.fail("GET /api/meals/m1/nutrients", 401, "unauthorized");
    assert_eq!(shell.path(), "/login");
    assert!(shown!(shell, SignIn).expired);
}

#[test]
fn a_stale_meal_preview_failure_still_ends_an_expired_session() {
    let mut shell = Shell::open_native("/meals/m1?date=2026-03-09", |s| {
        meals(s);
        s.hold("GET /api/meals/m1/nutrients");
    });
    shell.page(PageEvent::Meal(meal::Event::Form(FormEvent::Amount(
        "150".into(),
    ))));
    shell.wait();
    assert_eq!(shell.waiting().len(), 2);
    shell.fail("GET /api/meals/m1/nutrients", 401, "unauthorized");
    assert_eq!(shell.path(), "/login");
    assert!(shown!(shell, SignIn).expired);
}

#[test]
fn renaming_a_meal_keeps_amounts_too_small_to_show_and_its_version() {
    use meal_editor::MealEditorEvent::*;
    let mut shell = Shell::open_with("/meals/m1/edit", meals);
    on_meal(&mut shell, Name("Breakfast".into()));
    on_meal(&mut shell, Submit);
    let body = shell.body("PUT /api/meals/m1");
    assert_eq!(
        (
            &body["components"][0]["quantity"]["amount"],
            &body["expected_updated_at"]
        ),
        (&json!("0.0004"), &json!("v1"))
    );
    shell.fail("PUT /api/meals/m1", 409, "conflict");
    assert!(shown!(shell, MealEditor).conflict);
    on_meal(&mut shell, Reload);
    assert_eq!(
        (
            shown!(shell, MealEditor).conflict,
            shown!(shell, MealEditor).name.as_str()
        ),
        (false, "Porridge")
    );
}

fn on_goals(shell: &mut Shell, event: goals::Event) {
    shell.page(PageEvent::Goals(event));
}

#[test]
fn carbs_fill_the_calories_that_protein_and_fat_leave() {
    use goals::{GoalField::*, GoalsEvent::*};
    let mut shell = Shell::open_with("/settings/goals", |s| {
        s.serve(
            "GET /api/goal",
            goal(TODAY, "2000", "100", "250", "66.666666"),
        )
    });
    on_goals(
        &mut shell,
        Set {
            field: Fat,
            value: "60.123456".into(),
        },
    );
    assert_eq!(
        (
            shown!(shell, Goals).fat.as_str(),
            shown!(shell, Goals).carbs.as_str()
        ),
        ("60.1234", "265")
    );
    on_goals(
        &mut shell,
        Step {
            field: Calories,
            up: false,
        },
    );
    assert_eq!(shown!(shell, Goals).calories, "1950");
    on_goals(&mut shell, Submit);
    on_goals(&mut shell, Submit);
    assert_eq!(shell.waiting().len(), 1);
    let body = shell.body("PUT /api/goal");
    let sum =
        ["protein_target_g", "carbs_target_g"].map(|k| body[k].as_f64().expect("a number") * 4.0);
    assert!(
        (sum[0] + sum[1] + body["fat_target_g"].as_f64().expect("a number") * 9.0 - 1950.0).abs()
            < 1e-6
    );
    shell.reply(
        "PUT /api/goal",
        goal(TODAY, "1950", "100", "252.22235", "60.1234"),
    );
    assert_eq!(shell.path(), "/settings/goals");
    assert!(!shown!(shell, Goals).busy && !shell.view().panes[0].dirty);
}

#[test]
fn goal_macro_percents_round_to_whole_calories_and_overspent_uses_protein_and_fat() {
    use goals::{GoalField::*, GoalsEvent::*};
    let mut shell = Shell::open_with("/settings/goals", |s| {
        s.serve(
            "GET /api/goal",
            goal(TODAY, "2000", "100", "250", "66.666666"),
        )
    });
    assert!(!shown!(shell, Goals).can_save);
    let percents = shown!(shell, Goals).macro_percents;
    assert_eq!(
        (percents.protein(), percents.carbs(), percents.fat()),
        (20, 50, 30)
    );
    on_goals(
        &mut shell,
        Set {
            field: Protein,
            value: "300".into(),
        },
    );
    let view = shown!(shell, Goals);
    assert!(view.can_save);
    assert_eq!(
        (
            view.macro_percents.protein(),
            view.macro_percents.carbs(),
            view.macro_percents.fat(),
        ),
        (60, 10, 30)
    );
    on_goals(
        &mut shell,
        Set {
            field: Protein,
            value: "400".into(),
        },
    );
    let view = shown!(shell, Goals);
    assert!(view.overspent && !view.can_save);
    assert_eq!(
        (
            view.macro_percents.protein(),
            view.macro_percents.carbs(),
            view.macro_percents.fat(),
        ),
        (73, 0, 27)
    );
}

#[test]
fn a_goal_that_does_not_add_up_is_not_sent() {
    use goals::{GoalField::*, GoalsEvent::*};
    let mut shell = Shell::open("/settings/goals");
    for (field, value, reason) in [
        (Protein, "600", "Protein and fat already use 3000 kcal"),
        (Protein, "x", "valid numbers"),
    ] {
        on_goals(
            &mut shell,
            Set {
                field,
                value: value.into(),
            },
        );
        on_goals(&mut shell, Submit);
        assert!(
            shown!(shell, Goals)
                .error
                .expect("an error")
                .contains(reason)
        );
    }
    for field in [Protein, Fat, Calories] {
        on_goals(
            &mut shell,
            Set {
                field,
                value: "0".into(),
            },
        );
    }
    on_goals(&mut shell, Submit);
    assert!(
        shown!(shell, Goals)
            .error
            .expect("an error")
            .contains("greater than 0")
    );
    assert!(!shown!(shell, Goals).can_save);
    on_goals(
        &mut shell,
        Step {
            field: Calories,
            up: false,
        },
    );
    assert_eq!(shown!(shell, Goals).calories, "50");
    assert!(shell.waiting().is_empty());
}

#[test]
fn at_least_one_meal_slot_stays_on_and_a_save_reaches_the_diary() {
    let mut shell = Shell::open("/settings/diary");
    let act = |shell: &mut Shell, event| shell.page(PageEvent::MealSlots(event));
    for slot in [MealSlot::Breakfast, MealSlot::Lunch, MealSlot::Dinner] {
        act(&mut shell, SlotsEvent::Toggle(slot));
    }
    act(&mut shell, SlotsEvent::Submit);
    assert!(shown!(shell, MealSlots).error.is_some() && shell.waiting().is_empty());
    act(&mut shell, SlotsEvent::Toggle(MealSlot::Snack));
    act(&mut shell, SlotsEvent::Toggle(MealSlot::Breakfast));
    act(&mut shell, SlotsEvent::Submit);
    assert_eq!(
        shell.body("PUT /api/diary-preferences"),
        json!({ "enabled_meal_slots": ["breakfast", "snack"] })
    );
    shell.reply(
        "PUT /api/diary-preferences",
        json!({ "enabled_meal_slots": ["breakfast", "snack"] }),
    );
    shell.go("/home");
    let titles: Vec<_> = shown!(shell, Diary).days[1]
        .sections
        .iter()
        .map(|s| s.title.clone())
        .collect();
    assert_eq!(titles, ["Breakfast", "Snack"]);
}

fn api_key(id: &str) -> Value {
    json!({ "id": id, "name": "Script", "token_hint": "ab12", "scope": "future_scope", "created_at": "2026-01-02T03:04:05Z", "last_used_at": null, "expires_at": null })
}

#[test]
fn an_api_key_is_shown_once_and_can_be_copied() {
    let mut shell = Shell::open("/settings/api-keys/new");
    let act = |shell: &mut Shell, event| shell.page(PageEvent::NewApiKey(event));
    for (name, reason) in [
        ("  ", "required"),
        (&*"x".repeat(65), "64 characters"),
        ("a\u{202e}b", "unsupported"),
        ("\u{200d}", "unsupported"),
    ] {
        act(&mut shell, NewKeyEvent::Name(name.into()));
        act(&mut shell, NewKeyEvent::Submit);
        assert!(
            shown!(shell, NewApiKey)
                .error
                .expect("an error")
                .contains(reason),
            "{name:?}"
        );
    }
    act(&mut shell, NewKeyEvent::Name(" Script ".into()));
    act(&mut shell, NewKeyEvent::Scope(KeyScope::ReadWrite));
    act(&mut shell, NewKeyEvent::ExpiresInDays(None));
    act(&mut shell, NewKeyEvent::Submit);
    act(&mut shell, NewKeyEvent::Submit);
    assert_eq!(shell.waiting().len(), 1);
    assert_eq!(
        shell.body("POST /api/auth/api-keys"),
        json!({ "name": "Script", "scope": "read_write" })
    );
    shell.reply(
        "POST /api/auth/api-keys",
        with(api_key("k1"), json!({ "token": "secret-token" })),
    );
    act(&mut shell, NewKeyEvent::Copy);
    assert_eq!(
        shell.question(),
        Some(&ShellOp::CopyText("secret-token".into()))
    );
    shell.answer(ShellReply::Failed);
    assert_eq!(shown!(shell, NewApiKey).copy, CopyState::Failed);
    shell.serve(
        "GET /api/auth/api-keys",
        json!({ "items": [api_key("k1")] }),
    );
    act(&mut shell, NewKeyEvent::Done);
    assert_eq!(shown!(shell, ApiKeys).keys[0].scope, "Unknown scope");
}

#[test]
fn a_key_that_may_exist_can_be_edited_before_retrying() {
    let mut shell = Shell::open("/settings/api-keys/new");
    let act = |shell: &mut Shell, event| shell.page(PageEvent::NewApiKey(event));
    assert_eq!(shown!(shell, NewApiKey).copy, CopyState::Idle);
    act(&mut shell, NewKeyEvent::Copy);
    assert!(shell.question().is_none());
    act(&mut shell, NewKeyEvent::Name("Script".into()));
    act(&mut shell, NewKeyEvent::Submit);
    shell.drop_connection("POST /api/auth/api-keys");
    let view = shown!(shell, NewApiKey);
    assert!(view.uncertain && view.error.is_some() && view.token.is_none());
    act(&mut shell, NewKeyEvent::Name("Script 2".into()));
    let view = shown!(shell, NewApiKey);
    assert!(view.uncertain && view.error.is_none());
    act(&mut shell, NewKeyEvent::Submit);
    let view = shown!(shell, NewApiKey);
    assert!(view.busy && !view.uncertain && view.error.is_none());
    assert_eq!(shell.waiting(), ["POST /api/auth/api-keys"]);
}

#[test]
fn a_key_is_revoked_after_confirming_and_stays_if_that_fails() {
    let mut shell = Shell::open_with("/settings/api-keys", |s| {
        s.serve(
            "GET /api/auth/api-keys",
            json!({ "items": [api_key("k1")] }),
        )
    });
    let act = |shell: &mut Shell, event| shell.page(PageEvent::ApiKeys(event));
    act(&mut shell, KeysEvent::ConfirmRevoke);
    assert!(shell.waiting().is_empty());
    act(&mut shell, KeysEvent::Revoke("k1".into()));
    act(&mut shell, KeysEvent::ConfirmRevoke);
    shell.fail("DELETE /api/auth/api-keys/k1", 500, "internal");
    let view: settings::KeysView = shown!(shell, ApiKeys);
    assert!(view.keys.len() == 1 && view.error.is_some());
    act(&mut shell, KeysEvent::ConfirmRevoke);
    shell.reply("DELETE /api/auth/api-keys/k1", json!(null));
    assert!(shown!(shell, ApiKeys).keys.is_empty());
}

fn as_admin(shell: &mut Shell) {
    shell.serve("GET /api/auth/session", session("admin"));
    shell.serve("GET /api/admin/users", json!({ "users": [] }));
    let user = |status: &str| json!({ "id": "u2", "username": "ravi", "display_name": "Ravi", "role": "user", "status": status });
    shell.serve("GET /api/admin/users/u2", user("active"));
}

#[test]
fn a_second_delete_keeps_the_meal_delete_confirmation() {
    let mut shell = Shell::open_with("/meals/m1", meals);
    let act = |shell: &mut Shell, event| shell.page(PageEvent::Meal(event));
    act(&mut shell, meal::Event::Delete);
    act(&mut shell, meal::Event::Delete);
    assert!(shown!(shell, Meal).confirming_delete);
    act(&mut shell, meal::Event::CancelDelete);
    assert!(!shown!(shell, Meal).confirming_delete);
    act(&mut shell, meal::Event::Delete);
    act(&mut shell, meal::Event::Delete);
    assert!(shown!(shell, Meal).confirming_delete);
    act(&mut shell, meal::Event::ConfirmDelete);
    assert!(shown!(shell, Meal).deleting);
    shell.reply("DELETE /api/meals/m1", json!(null));
    assert_eq!(shell.path(), "/meals");
}

#[test]
fn a_second_delete_keeps_the_custom_food_delete_confirmation() {
    let mut shell = Shell::open_with("/foods/custom/oats", |s| {
        s.serve("GET /api/foods/oats", food("oats"));
        s.serve("GET /api/foods/custom", json!({ "items": [] }));
    });
    let act = |shell: &mut Shell, event| shell.page(PageEvent::CustomFood(event));
    act(&mut shell, FoodEvent::Delete);
    act(&mut shell, FoodEvent::Delete);
    assert!(shown!(shell, CustomFood).confirming_delete);
    act(&mut shell, FoodEvent::CancelDelete);
    assert!(!shown!(shell, CustomFood).confirming_delete);
    act(&mut shell, FoodEvent::Delete);
    act(&mut shell, FoodEvent::Delete);
    assert!(shown!(shell, CustomFood).confirming_delete);
    act(&mut shell, FoodEvent::ConfirmDelete);
    assert!(shown!(shell, CustomFood).deleting);
    shell.reply("DELETE /api/foods/custom/oats", json!(null));
    assert_eq!(shell.path(), "/foods/custom");
}

#[test]
fn confirming_a_list_delete_twice_keeps_it_and_confirms_once() {
    let mut shell = Shell::open_with("/meals", meals);
    let act = |shell: &mut Shell, event| shell.page(PageEvent::Library(event));
    for _ in 0..2 {
        act(&mut shell, LibraryListEvent::Delete("m1".into()));
        assert_eq!(shown!(shell, Library).confirming.as_deref(), Some("m1"));
    }
    act(&mut shell, LibraryListEvent::ConfirmDelete);
    let view = shown!(shell, Library);
    assert_eq!(view.deleting.as_deref(), Some("m1"));
    act(&mut shell, LibraryListEvent::ConfirmDelete);
    let deletes = shell
        .waiting()
        .into_iter()
        .filter(|line| line.starts_with("DELETE /api/meals/m1"))
        .count();
    assert_eq!(deletes, 1);
    assert_eq!(shown!(shell, Library).deleting.as_deref(), Some("m1"));
    shell.reply("DELETE /api/meals/m1", json!(null));
}

#[test]
fn logging_a_meal_preserves_delete_confirmation_progress_and_error() {
    let mut shell = Shell::open_native("/meals/m1", meals);
    let act = |shell: &mut Shell, event| shell.page(PageEvent::Meal(event));
    act(&mut shell, meal::Event::Delete);
    act(&mut shell, meal::Event::Submit);
    assert!(shell.is_waiting("POST /api/logs"));
    let view = shown!(shell, Meal);
    assert!(view.confirming_delete && view.form.expect("a form").busy);
    shell.reply("POST /api/logs", log("a", "lunch", "300", "5"));
    let view = shown!(shell, Meal);
    assert!(view.logged && view.confirming_delete && !view.form.expect("a form").busy);
    act(&mut shell, meal::Event::CancelDelete);
    act(&mut shell, meal::Event::Delete);
    act(&mut shell, meal::Event::ConfirmDelete);
    shell.fail("DELETE /api/meals/m1", 500, "internal");
    let view = shown!(shell, Meal);
    assert!(view.delete_error.is_some() && !view.confirming_delete);
    act(&mut shell, meal::Event::Submit);
    assert!(shell.is_waiting("POST /api/logs"));
    let view = shown!(shell, Meal);
    assert!(view.delete_error.is_some() && view.form.expect("a form").busy);
    shell.reply("POST /api/logs", log("b", "lunch", "300", "5"));
    let view = shown!(shell, Meal);
    assert!(view.logged && view.delete_error.is_some());
}

#[test]
fn logging_a_meal_does_not_drop_a_delete_in_progress() {
    let mut shell = Shell::open_native("/meals/m1", meals);
    let act = |shell: &mut Shell, event| shell.page(PageEvent::Meal(event));
    act(&mut shell, meal::Event::Delete);
    act(&mut shell, meal::Event::ConfirmDelete);
    assert!(shown!(shell, Meal).deleting);
    act(&mut shell, meal::Event::Submit);
    assert!(shell.is_waiting("POST /api/logs"));
    let view = shown!(shell, Meal);
    assert!(view.deleting && view.form.expect("a form").busy);
    shell.reply("POST /api/logs", log("a", "lunch", "300", "5"));
    let view = shown!(shell, Meal);
    assert!(view.logged && view.deleting && !view.form.expect("a form").busy);
}

#[test]
fn clearing_a_list_error_keeps_the_logged_notice() {
    let mut shell = Shell::open_with("/meals", meals);
    let act = |shell: &mut Shell, event| shell.page(PageEvent::Library(event));
    act(&mut shell, LibraryListEvent::QuickAdd("m1".into()));
    shell.reply("POST /api/logs", log("a", "lunch", "300", "5"));
    assert!(shown!(shell, Library).logged.is_some());
    act(&mut shell, LibraryListEvent::Delete("m1".into()));
    let view = shown!(shell, Library);
    assert!(view.confirming.is_some() && view.logged.is_some());
    act(&mut shell, LibraryListEvent::CancelDelete);
    act(&mut shell, LibraryListEvent::Delete("m1".into()));
    act(&mut shell, LibraryListEvent::ConfirmDelete);
    shell.fail("DELETE /api/meals/m1", 500, "internal");
    let view = shown!(shell, Library);
    assert!(view.error.is_some() && view.logged.is_some());
    act(&mut shell, LibraryListEvent::Delete("m1".into()));
    let view = shown!(shell, Library);
    assert!(
        view.error.is_none() && view.logged.is_some() && view.confirming.as_deref() == Some("m1")
    );
}

#[test]
fn a_user_error_survives_opening_and_cancelling_disable() {
    let mut shell = Shell::open_native("/admin/users/u2/edit", as_admin);
    let act = |shell: &mut Shell, event| shell.page(PageEvent::EditUser(event));
    act(&mut shell, EditUserEvent::ResetPassword);
    assert!(shown!(shell, EditUser).error.is_some());
    act(&mut shell, EditUserEvent::Disable);
    let view = shown!(shell, EditUser);
    assert!(view.confirming_disable && view.error.is_some());
    act(&mut shell, EditUserEvent::CancelDisable);
    let view = shown!(shell, EditUser);
    assert!(!view.confirming_disable && view.error.is_some());
    act(&mut shell, EditUserEvent::Disable);
    let view = shown!(shell, EditUser);
    assert!(view.confirming_disable && view.error.is_some());
    act(&mut shell, EditUserEvent::Password("newpass".into()));
    let view = shown!(shell, EditUser);
    assert!(view.confirming_disable && view.error.is_none());
}

#[test]
fn an_admin_creates_a_user_with_every_field_filled() {
    let mut shell = Shell::open_with("/admin/users/new", as_admin);
    let act = |shell: &mut Shell, event| shell.page(PageEvent::CreateUser(event));
    act(&mut shell, CreateUserEvent::Username("ravi".into()));
    act(&mut shell, CreateUserEvent::Submit);
    assert_eq!(
        shown!(shell, CreateUser).error.as_deref(),
        Some("Display name is required")
    );
    act(&mut shell, CreateUserEvent::DisplayName("Ravi".into()));
    act(&mut shell, CreateUserEvent::Password("secret".into()));
    act(&mut shell, CreateUserEvent::Submit);
    shell.fail("POST /api/admin/users", 409, "username_taken");
    assert_eq!(
        shown!(shell, CreateUser).error.as_deref(),
        Some("That username is already taken.")
    );
    act(&mut shell, CreateUserEvent::Submit);
    shell.reply("POST /api/admin/users", session("user"));
    assert_eq!(shell.path(), "/admin");
}

#[test]
fn disabling_a_user_asks_first_and_reloads_them() {
    let mut shell = Shell::open_native("/admin/users/u2/edit", as_admin);
    let act = |shell: &mut Shell, event| shell.page(PageEvent::EditUser(event));
    act(&mut shell, EditUserEvent::ConfirmDisable);
    assert!(shell.waiting().is_empty());
    act(&mut shell, EditUserEvent::Disable);
    act(&mut shell, EditUserEvent::CancelDisable);
    assert!(!shown!(shell, EditUser).confirming_disable);
    act(&mut shell, EditUserEvent::Disable);
    act(&mut shell, EditUserEvent::ConfirmDisable);
    act(&mut shell, EditUserEvent::Enable);
    assert_eq!(shell.waiting(), ["POST /api/admin/users/u2/disable"]);
    shell.hold("GET /api/admin/users/u2");
    shell.reply("POST /api/admin/users/u2/disable", json!(null));
    assert!(shell.is_waiting("GET /api/admin/users/u2"));
}

#[test]
fn a_failed_user_action_can_be_fixed_and_retried() {
    let mut shell = Shell::open_native("/admin/users/u2/edit", as_admin);
    let act = |shell: &mut Shell, event| shell.page(PageEvent::EditUser(event));
    act(&mut shell, EditUserEvent::Disable);
    act(&mut shell, EditUserEvent::ConfirmDisable);
    shell.fail("POST /api/admin/users/u2/disable", 500, "internal");
    let view = shown!(shell, EditUser);
    assert!(view.error.is_some() && view.busy.is_none() && !view.confirming_disable);
    act(&mut shell, EditUserEvent::Password("".into()));
    assert!(shown!(shell, EditUser).error.is_none());
    act(&mut shell, EditUserEvent::ResetPassword);
    assert_eq!(
        shown!(shell, EditUser).error.as_deref(),
        Some("New password is required")
    );
    assert!(shell.waiting().is_empty());
}
