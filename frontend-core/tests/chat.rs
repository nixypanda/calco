mod support;
use calco_core::{
    app::PageEvent,
    ctx::{ShellOp, ShellReply},
    model::MealSlot,
    page::chat::attachments::Event as Attach,
    page::chat::editor::Event as Edit,
    page::chat::*,
    scanner::ScannerEvent,
};
use serde_json::{Value, json};
use support::*;

fn act(shell: &mut Shell, event: Event) {
    shell.page(PageEvent::Chat(event));
}

fn view(shell: &Shell) -> View {
    shown!(shell, Chat)
}

fn attach(shell: &mut Shell, event: Attach) {
    act(shell, Event::Attachments(event));
}

fn say(shell: &mut Shell, text: &str) {
    act(shell, Event::Composer(text.into()));
    act(shell, Event::Send);
    assert_eq!(shell.question(), Some(&ShellOp::ReadClock));
    shell.answer(ShellReply::Clock {
        clock: clock(TODAY),
        fresh_id: "chat-1".into(),
    });
}

fn sent(shell: &Shell) -> Value {
    match shell.question() {
        Some(ShellOp::SendChat { request, .. }) => serde_json::from_str(request).expect("json"),
        other => panic!("{other:?}"),
    }
}

fn http(shell: &mut Shell, status: u16, body: Value) {
    shell.answer(ShellReply::Http {
        status,
        retry_after: None,
        body: body.to_string().into_bytes(),
    });
}

fn hear(shell: &mut Shell, message: &str, card: Value) {
    http(
        shell,
        200,
        json!({ "message": message, "card": card, "web_searches": [] }),
    );
}

fn refuse(shell: &mut Shell, status: u16, code: &str) {
    http(
        shell,
        status,
        json!({ "error": { "code": code, "message": "no" } }),
    );
}

fn draft(name: &str, kcal: &str) -> Value {
    json!({
        "name": name, "brand": null, "categories": [], "default_quantity": null, "default_unit": null, "barcode": null,
        "nutrients": [
            { "code": "ENERGY_KCAL", "amount_per_100g": kcal }, { "code": "PROTEIN_G", "amount_per_100g": "3" },
            { "code": "CARBS_G", "amount_per_100g": "4" }, { "code": "FAT_G", "amount_per_100g": "5" },
        ],
        "servings": [{ "unit": "cup", "grams_per_unit": "200" }],
    })
}

fn new_food() -> Value {
    json!({ "id": "f1", "draft": draft("Curd", "60"), "changed_codes": [], "assumptions": ["full fat"], "edits": null,
        "source": { "kind": "web", "source_url": "https://www.dairy.example/curd", "warnings": ["energy_mismatch", "from_the_future"], "extra": { "kept": true } } })
}

fn edited_food() -> Value {
    with(
        new_food(),
        json!({ "edits": { "food_id": "curd", "updated_at": "v7", "before": draft("Curd", "50") } }),
    )
}

fn card_log(id: &str, item: Value) -> Value {
    json!({ "id": id, "log_date": TODAY, "meal_slot": "lunch", "item": item, "name": "Curd", "brand": null,
        "quantity": { "amount": "1", "unit": "cup" }, "nutrients": nutrients("120", "6", "8", "10"), "assumptions": [] })
}

fn of_new_food() -> Value {
    json!({ "type": "new_food", "food_id": "f1" })
}

fn one_off() -> Value {
    json!({ "type": "one_off" })
}

fn with_card(foods: Value, logs: Value) -> Shell {
    let mut shell = Shell::open("/ai");
    say(&mut shell, "curd for lunch");
    hear(
        &mut shell,
        "Here you go",
        json!({ "foods": foods, "logs": logs }),
    );
    shell
}

fn row(shell: &Shell, id: &RowId) -> RowView {
    let card = view(shell).card.expect("a card");
    card.groups
        .into_iter()
        .flat_map(|g| g.rows)
        .find(|r| r.id == *id)
        .expect("the row")
}

fn failure(row: &RowView) -> (&str, bool) {
    match &row.state {
        RowState::Failed { message, uncertain } => (message, *uncertain),
        other => panic!("the row is not failed: {other:?}"),
    }
}

fn food_id() -> RowId {
    RowId::Food("f1".into())
}

fn log_id(id: &str) -> RowId {
    RowId::Log(id.into())
}

#[test]
fn the_view_owns_row_state_and_card_capabilities() {
    let mut shell = with_card(json!([new_food()]), json!([card_log("l1", of_new_food())]));
    let before = view(&shell);
    assert!(!before.sending && !before.saving && before.can_change_card && before.can_new_chat);
    let card = before.card.expect("a card");
    assert!(card.can_save && card.show_save && !card.saved_any);
    let food = row(&shell, &food_id());
    assert_eq!(food.state, RowState::Unsaved);
    assert!(food.editable && food.can_edit);

    say(&mut shell, "one more");
    let sending = view(&shell);
    assert!(sending.sending && !sending.can_change_card && sending.can_new_chat);
    let card = sending.card.expect("a card");
    assert!(!card.can_save && card.show_save);
    let food = row(&shell, &food_id());
    assert_eq!(food.state, RowState::Unsaved);
    assert!(food.editable && !food.can_edit);
    hear(&mut shell, "No", json!(null));

    act(&mut shell, Event::SaveAll);
    let saving = view(&shell);
    assert!(saving.saving && !saving.can_change_card && !saving.can_new_chat);
    let card = saving.card.expect("a card");
    assert!(!card.can_save && card.show_save);
    let food = row(&shell, &food_id());
    assert_eq!(food.state, RowState::Saving);
    assert!(!food.editable && !food.can_edit);
    shell.reply("POST /api/foods/custom", json!({ "id": "curd" }));
    shell.reply("POST /api/logs", log("a", "lunch", "120", "6"));
    let saved = view(&shell);
    assert!(!saved.saving && saved.can_change_card && saved.can_new_chat);
    let card = saved.card.expect("a card");
    assert!(!card.can_save && !card.show_save && card.saved_any);
    let saved_food = row(&shell, &food_id());
    assert_eq!(saved_food.state, RowState::Saved);
    assert!(!saved_food.editable && !saved_food.can_edit);
}

#[test]
fn a_message_sends_the_chat_and_the_card_comes_back_to_the_server_unchanged() {
    let mut shell = with_card(json!([new_food()]), json!([card_log("l1", of_new_food())]));
    say(&mut shell, "make it two");
    let request = sent(&shell);
    assert_eq!(
        (
            &request["conversation_id"],
            &request["country"],
            &request["local_time"]
        ),
        (&json!("chat-1"), &json!("IN"), &json!("12:30"))
    );
    assert_eq!(request["turns"].as_array().map(Vec::len), Some(3));
    assert_eq!(
        request["turns"][0],
        json!({ "role": "user", "text": "curd for lunch", "photos": 0, "barcode": null })
    );
    assert_eq!(request["card"]["foods"][0], new_food());
    hear(&mut shell, "Sure", json!(null));
    let food = row(&shell, &food_id());
    assert_eq!(
        (food.origin.as_deref(), food.notes.len()),
        (Some("Found online · dairy.example"), 2)
    );
}

#[test]
fn a_cancelled_message_returns_to_the_composer_and_ignores_its_late_reply() {
    let mut shell = Shell::open("/ai");
    say(&mut shell, "two rotis");
    act(&mut shell, Event::Composer("and dal".into()));
    act(&mut shell, Event::Cancel);
    assert!(shell.told.contains(&ShellOp::CancelChat));
    hear(&mut shell, "late", json!(null));
    assert_eq!(
        (view(&shell).composer.as_str(), view(&shell).messages.len()),
        ("two rotis\nand dal", 0)
    );
}

#[test]
fn a_failed_reply_is_retried_with_the_same_turns_and_a_refused_one_is_taken_back() {
    let mut shell = Shell::open("/ai");
    say(&mut shell, "two rotis");
    let first = sent(&shell);
    shell.answer(ShellReply::TimedOut);
    assert!(view(&shell).can_retry);
    act(&mut shell, Event::Retry);
    shell.answer(ShellReply::Clock {
        clock: clock(TODAY),
        fresh_id: "chat-2".into(),
    });
    assert_eq!(sent(&shell), first);
    refuse(&mut shell, 413, "payload_too_large");
    assert_eq!(
        (
            view(&shell).can_retry,
            view(&shell).composer.as_str(),
            view(&shell).messages.len()
        ),
        (false, "two rotis", 0)
    );
}

#[test]
fn a_retry_after_saving_still_ends_with_the_failed_message() {
    let mut shell = with_card(json!([]), json!([card_log("l1", one_off())]));
    say(&mut shell, "and tea");
    shell.answer(ShellReply::TimedOut);
    act(&mut shell, Event::SaveAll);
    shell.reply("POST /api/logs/ad-hoc", log("a", "lunch", "120", "6"));
    act(&mut shell, Event::Retry);
    shell.answer(ShellReply::Clock {
        clock: clock(TODAY),
        fresh_id: String::new(),
    });
    let turns = sent(&shell)["turns"].clone();
    assert_eq!(
        (&turns[2]["text"], &turns[3]["text"]),
        (&json!("Saved: Curd"), &json!("and tea"))
    );
    assert_eq!(sent(&shell)["card"], json!(null));
}

#[test]
fn a_long_chat_sends_its_newest_turns_starting_with_the_user() {
    let mut shell = Shell::open("/ai");
    for i in 0..11 {
        say(&mut shell, &format!("q{i}"));
        hear(&mut shell, &format!("a{i}"), json!(null));
    }
    say(&mut shell, "last");
    let turns = sent(&shell)["turns"].as_array().cloned().expect("turns");
    assert_eq!(
        (turns.len(), &turns[0]["text"], &turns[18]["text"]),
        (19, &json!("q2"), &json!("last"))
    );
    act(&mut shell, Event::Cancel);
    act(&mut shell, Event::Composer("x".repeat(4001)));
    act(&mut shell, Event::Send);
    assert!(view(&shell).composer_error.is_some());
}

#[test]
fn saving_writes_the_new_food_first_and_points_its_log_at_it() {
    let mut shell = with_card(
        json!([new_food()]),
        json!([card_log("l1", of_new_food()), card_log("l2", one_off())]),
    );
    act(&mut shell, Event::SaveAll);
    act(&mut shell, Event::SaveAll);
    assert_eq!(shell.waiting(), ["POST /api/foods/custom"]);
    assert_eq!(
        shell.body("POST /api/foods/custom")["source_url"],
        "https://www.dairy.example/curd"
    );
    shell.reply("POST /api/foods/custom", json!({ "id": "curd" }));
    assert_eq!(
        shell.body("POST /api/logs")["item"],
        json!({ "type": "product", "id": "curd" })
    );
    shell.reply("POST /api/logs", log("a", "lunch", "120", "6"));
    assert_eq!(
        shell.body("POST /api/logs/ad-hoc")["nutrients"],
        nutrients("120", "6", "8", "10")
    );
    shell.reply("POST /api/logs/ad-hoc", log("b", "lunch", "120", "6"));
    assert_eq!(
        view(&shell).card.expect("a card").saved_count,
        "3 of 3 saved"
    );
    assert_eq!(
        view(&shell)
            .messages
            .last()
            .map(|m| m.text.clone())
            .as_deref(),
        Some("Saved: Curd")
    );
}

#[test]
fn invalid_draft_numbers_fail_locally_and_do_not_block_valid_rows() {
    let bad_nutrient = with(new_food(), json!({ "draft": draft("Bad kcal", "-10") }));
    let bad_serving = with(
        with(new_food(), json!({ "id": "f2" })),
        json!({
            "draft": with(
                draft("Bad serving", "60"),
                json!({ "servings": [{ "unit": "cup", "grams_per_unit": "-200" }] }),
            ),
        }),
    );
    let zero = with(
        with(new_food(), json!({ "id": "f3" })),
        json!({
            "draft": with(
                draft("Zero", "0"),
                json!({ "servings": [{ "unit": "cup", "grams_per_unit": "0" }] }),
            ),
        }),
    );
    let mut shell = with_card(json!([bad_nutrient, bad_serving, zero]), json!([]));

    act(&mut shell, Event::SaveRow(RowId::Food("f1".into())));
    assert!(shell.waiting().is_empty());
    let f1 = row(&shell, &RowId::Food("f1".into()));
    let (message, uncertain) = failure(&f1);
    assert!(
        message.contains("Some of its numbers are not valid") && !uncertain,
        "{message}"
    );

    act(&mut shell, Event::SaveAll);
    assert_eq!(shell.waiting(), ["POST /api/foods/custom"]);
    let body = shell.body("POST /api/foods/custom");
    assert_eq!(body["name"], "Zero");
    assert_eq!(body["nutrients"][0]["amount_per_100g"].as_f64(), Some(0.0));
    assert_eq!(body["servings"][0]["grams_per_unit"].as_f64(), Some(0.0));
    for id in ["f1", "f2"] {
        let failed = row(&shell, &RowId::Food(id.into()));
        let (message, uncertain) = failure(&failed);
        assert!(
            message.contains("Some of its numbers are not valid") && !uncertain,
            "{message}"
        );
    }
    shell.reply("POST /api/foods/custom", json!({ "id": "zero" }));
    assert_eq!(
        row(&shell, &RowId::Food("f3".into())).state,
        RowState::Saved
    );
}

#[test]
fn reverting_an_edited_food_skips_invalid_draft_numbers_in_its_log_preview() {
    let before = with(
        draft("Curd", "-10"),
        json!({ "servings": [{ "unit": "cup", "grams_per_unit": "200" }] }),
    );
    let food = with(
        edited_food(),
        json!({ "edits": { "food_id": "curd", "updated_at": "v7", "before": before } }),
    );
    let mut shell = with_card(json!([food]), json!([card_log("l1", of_new_food())]));
    act(&mut shell, Event::RemoveRow(food_id()));
    let l1 = row(&shell, &log_id("l1"));
    assert_eq!(l1.kcal, "0 kcal");
    assert!(l1.nutrients.iter().all(|n| n.code != "ENERGY_KCAL"));

    let before = with(
        draft("Curd", "50"),
        json!({ "servings": [{ "unit": "cup", "grams_per_unit": "-200" }] }),
    );
    let food = with(
        edited_food(),
        json!({ "edits": { "food_id": "curd", "updated_at": "v7", "before": before } }),
    );
    let mut shell = with_card(json!([food]), json!([card_log("l1", of_new_food())]));
    act(&mut shell, Event::RemoveRow(food_id()));
    assert_eq!(row(&shell, &log_id("l1")).kcal, "120 kcal");
}

#[test]
fn a_food_that_fails_holds_back_its_log_and_the_rest_still_save() {
    let mut shell = with_card(
        json!([new_food()]),
        json!([card_log("l1", of_new_food()), card_log("l2", one_off())]),
    );
    act(&mut shell, Event::SaveAll);
    shell.fail("POST /api/foods/custom", 422, "invalid");
    assert_eq!(shell.waiting(), ["POST /api/logs/ad-hoc"]);
    shell.reply("POST /api/logs/ad-hoc", log("b", "lunch", "120", "6"));
    let l1 = row(&shell, &log_id("l1"));
    let (message, uncertain) = failure(&l1);
    assert!(message.contains("Save the new food first") && !uncertain);
    assert!(l1.editable && l1.can_edit);
    let card = view(&shell).card.expect("a card");
    assert!(card.saved_any && card.show_save && card.can_save);
    act(&mut shell, Event::SaveRow(log_id("l1")));
    assert_eq!(shell.waiting(), ["POST /api/foods/custom"]);
}

#[test]
fn a_log_that_may_be_saved_is_sent_again_only_by_its_own_retry() {
    let mut shell = with_card(json!([]), json!([card_log("l1", one_off())]));
    act(&mut shell, Event::SaveAll);
    shell.drop_connection("POST /api/logs/ad-hoc");
    let l1 = row(&shell, &log_id("l1"));
    let (message, uncertain) = failure(&l1);
    assert!(message.contains("may have been saved") && uncertain);
    assert!(l1.editable && l1.can_edit);
    let card = view(&shell).card.expect("a card");
    assert!(!card.show_save && !card.can_save && !card.saved_any);
    act(&mut shell, Event::SaveAll);
    say(&mut shell, "anything else?");
    act(&mut shell, Event::SaveRow(log_id("l1")));
    assert!(
        shell.waiting().is_empty(),
        "the card is locked while a reply is on its way"
    );
    hear(
        &mut shell,
        "No",
        json!({ "foods": [], "logs": [card_log("l1", one_off())] }),
    );
    act(&mut shell, Event::SaveAll);
    assert!(shell.waiting().is_empty());
    act(&mut shell, Event::SaveRow(log_id("l1")));
    assert_eq!(shell.waiting(), ["POST /api/logs/ad-hoc"]);
}

#[test]
fn an_edit_saves_over_the_version_the_chat_read_and_never_over_a_newer_one() {
    let mut shell = with_card(
        json!([edited_food()]),
        json!([card_log("l1", of_new_food())]),
    );
    let changes: Vec<_> = row(&shell, &food_id())
        .changes
        .into_iter()
        .map(|c| (c.label, c.before, c.after))
        .collect();
    assert_eq!(
        changes,
        [(
            "Energy".into(),
            Some("50 kcal".into()),
            Some("60 kcal".into())
        )]
    );
    act(&mut shell, Event::SaveAll);
    assert_eq!(
        shell.body("PUT /api/foods/custom/curd")["expected_updated_at"],
        "v7"
    );
    shell.fail("PUT /api/foods/custom/curd", 409, "conflict");
    assert!(shell.waiting().is_empty());
    let food = row(&shell, &food_id());
    let (message, uncertain) = failure(&food);
    assert!(message.contains("changed since") && !uncertain);
}

#[test]
fn editing_a_food_updates_the_logs_that_use_it() {
    let mut shell = with_card(
        json!([new_food()]),
        json!([card_log("l1", of_new_food()), card_log("l2", one_off())]),
    );
    act(&mut shell, Event::EditRow(food_id()));
    act(
        &mut shell,
        Event::Editor(Edit::Nutrient {
            code: "ENERGY_KCAL".into(),
            text: "".into(),
        }),
    );
    act(&mut shell, Event::Editor(Edit::Done));
    assert!(view(&shell).editor.expect("still open").error.is_some());
    act(
        &mut shell,
        Event::Editor(Edit::Nutrient {
            code: "ENERGY_KCAL".into(),
            text: "80".into(),
        }),
    );
    act(&mut shell, Event::Editor(Edit::Name("Dahi".into())));
    act(&mut shell, Event::Editor(Edit::Done));
    let followed = row(&shell, &log_id("l1"));
    assert_eq!(
        (followed.name.as_str(), followed.kcal.as_str()),
        ("Dahi", "160 kcal")
    );
    assert_eq!(row(&shell, &log_id("l2")).name, "Curd");
    assert!(
        row(&shell, &food_id())
            .notes
            .iter()
            .any(|n| n.contains("Energy"))
    );
}

#[test]
fn removing_a_food_logs_a_one_off_or_the_saved_food_it_would_have_changed() {
    let remove = |food: Value| {
        let mut shell = with_card(json!([food]), json!([card_log("l1", of_new_food())]));
        act(&mut shell, Event::EditRow(food_id()));
        act(&mut shell, Event::Editor(Edit::Remove));
        act(&mut shell, Event::SaveAll);
        shell
    };
    assert_eq!(remove(new_food()).waiting(), ["POST /api/logs/ad-hoc"]);
    let shell = remove(edited_food());
    assert_eq!(shell.body("POST /api/logs")["item"]["id"], "curd");
    assert_eq!(row(&shell, &log_id("l1")).kcal, "100 kcal");
}

#[test]
fn retyping_an_amount_scales_its_totals_without_drift() {
    let mut shell = with_card(json!([]), json!([card_log("l1", one_off())]));
    act(&mut shell, Event::EditRow(log_id("l1")));
    for text in ["", "3", "", "7", "1"] {
        act(&mut shell, Event::Editor(Edit::Amount(text.into())));
    }
    act(&mut shell, Event::Editor(Edit::Done));
    act(&mut shell, Event::SaveAll);
    assert_eq!(
        shell.body("POST /api/logs/ad-hoc")["nutrients"],
        nutrients("120", "6", "8", "10")
    );
}

#[test]
fn a_new_chat_asks_only_over_an_unsaved_card_and_lets_its_photos_go() {
    let mut shell = with_card(json!([]), json!([card_log("l1", one_off())]));
    act(&mut shell, Event::NewChat);
    assert!(view(&shell).confirming_new_chat);
    act(&mut shell, Event::ConfirmNewChat);
    assert!(view(&shell).messages.is_empty() && view(&shell).card.is_none());
    add_photos(&mut shell, &["p1"]);
    act(&mut shell, Event::NewChat);
    assert!(!view(&shell).confirming_new_chat);
    assert!(
        shell
            .told
            .contains(&ShellOp::ForgetPhotos(vec!["p1".into()]))
    );
}

fn add_photos(shell: &mut Shell, ids: &[&str]) {
    attach(
        shell,
        Attach::PhotosChosen {
            count: ids.len() as u32,
        },
    );
    let ids = ids.iter().map(|id| (*id).to_owned()).collect();
    shell.answer(ShellReply::Photos { ids, unreadable: 0 });
}

#[test]
fn photos_go_with_every_later_message_and_stop_at_the_limits() {
    let mut shell = Shell::open("/ai");
    attach(&mut shell, Attach::PhotosChosen { count: 5 });
    assert!(view(&shell).attachments.problem.is_some() && shell.question().is_none());
    add_photos(&mut shell, &["a", "b", "c", "d"]);
    assert!(!view(&shell).attachments.can_add_photos);
    say(&mut shell, "");
    hear(&mut shell, "Nice", json!(null));
    add_photos(&mut shell, &["e", "f", "g", "h"]);
    say(&mut shell, "these too");
    let Some(ShellOp::SendChat { photos, .. }) = shell.question() else {
        panic!("not sent")
    };
    assert_eq!(photos.len(), 8);
    assert_eq!(
        (
            &sent(&shell)["turns"][0]["photos"],
            &sent(&shell)["turns"][2]["photos"]
        ),
        (&json!(4), &json!(4))
    );
    refuse(&mut shell, 400, "photo_unreadable");
    assert_eq!(
        (
            view(&shell).attachments.photos.len(),
            view(&shell).messages.len()
        ),
        (4, 2)
    );
}

#[test]
fn a_photo_that_cannot_be_read_keeps_the_others() {
    let mut shell = Shell::open("/ai");
    attach(&mut shell, Attach::PhotosChosen { count: 2 });
    act(&mut shell, Event::Composer("lunch".into()));
    assert!(!view(&shell).can_send);
    shell.answer(ShellReply::Photos {
        ids: vec!["a".into()],
        unreadable: 1,
    });
    let view = view(&shell);
    assert_eq!(view.attachments.photos, ["a"]);
    assert!(view.attachments.problem.is_some() && view.can_send);
}

#[test]
fn a_barcode_goes_without_words_and_is_named_only_while_attached() {
    let mut shell = Shell::open("/ai");
    attach(&mut shell, Attach::TypeBarcode);
    attach(&mut shell, Attach::Entry("12".into()));
    attach(&mut shell, Attach::SubmitEntry);
    assert!(
        view(&shell)
            .attachments
            .entry
            .expect("still open")
            .error
            .is_some()
    );
    attach(&mut shell, Attach::ScanBarcode);
    attach(
        &mut shell,
        Attach::Scanner(ScannerEvent::Detected("89 01-23".into())),
    );
    attach(&mut shell, Attach::RemoveBarcode);
    shell.reply(
        "GET /api/foods/barcode/890123",
        with(food("oats"), json!({ "lookup": { "note": null } })),
    );
    assert_eq!(view(&shell).attachments.barcode, None);
    attach(&mut shell, Attach::ScanBarcode);
    attach(
        &mut shell,
        Attach::Scanner(ScannerEvent::Detected("890123".into())),
    );
    shell.reply(
        "GET /api/foods/barcode/890123",
        with(food("oats"), json!({ "lookup": { "note": null } })),
    );
    assert_eq!(
        view(&shell)
            .attachments
            .barcode
            .and_then(|b| b.name)
            .as_deref(),
        Some("Oats")
    );
    say(&mut shell, "");
    assert_eq!(sent(&shell)["turns"][0]["barcode"], "890123");
    hear(&mut shell, "What is it?", json!(null));
    assert!(view(&shell).offers_photo);
}

#[test]
fn leaving_the_chat_closes_the_camera_and_a_server_without_chat_says_so() {
    let mut shell = Shell::open("/ai");
    attach(&mut shell, Attach::ScanBarcode);
    shell.go("/home");
    assert!(shell.told.contains(&ShellOp::StopScanner));
    let mut shell = Shell::open("/ai");
    say(&mut shell, "hello");
    refuse(&mut shell, 503, "assistant_disabled");
    assert!(!view(&shell).available && !view(&shell).can_retry);
}

#[test]
fn food_and_log_editors_only_carry_their_own_fields() {
    let mut shell = with_card(
        json!([new_food()]),
        json!([card_log("l1", of_new_food()), card_log("l2", one_off())]),
    );
    act(&mut shell, Event::EditRow(food_id()));
    let food = view(&shell).editor.expect("food editor");
    assert!(food.is_food && food.can_edit_values);
    assert_eq!(
        (
            food.amount.as_str(),
            food.amount_unit.as_str(),
            food.date.as_str(),
            food.slot
        ),
        ("", "", "", None)
    );
    act(&mut shell, Event::Editor(Edit::Amount("2".into())));
    act(&mut shell, Event::Editor(Edit::Date("2026-03-11".into())));
    act(
        &mut shell,
        Event::Editor(Edit::Slot(Some(MealSlot::Dinner))),
    );
    let unchanged = view(&shell).editor.expect("still open");
    assert_eq!(
        (
            unchanged.amount.as_str(),
            unchanged.date.as_str(),
            unchanged.slot
        ),
        ("", "", None)
    );
    act(&mut shell, Event::Editor(Edit::Cancel));

    act(&mut shell, Event::EditRow(log_id("l1")));
    assert!(!view(&shell).editor.expect("log editor").can_edit_values);
    act(&mut shell, Event::Editor(Edit::Cancel));

    act(&mut shell, Event::EditRow(log_id("l2")));
    let log = view(&shell).editor.expect("log editor");
    assert!(!log.is_food && log.can_edit_values);
    assert_eq!(
        (
            log.servings.len(),
            log.categories.as_str(),
            log.default_quantity.as_str(),
            log.default_unit.as_str(),
            log.barcode.as_str()
        ),
        (0, "", "", "g", "")
    );
    assert_eq!(log.portion_units, ["g"]);
    assert_eq!(
        (
            log.amount.as_str(),
            log.amount_unit.as_str(),
            log.date.as_str(),
            log.slot
        ),
        ("1", "cup", TODAY, Some(MealSlot::Lunch))
    );
    act(&mut shell, Event::Editor(Edit::AddServing));
    act(
        &mut shell,
        Event::Editor(Edit::ServingUnit {
            index: 0,
            unit: "bowl".into(),
        }),
    );
    act(&mut shell, Event::Editor(Edit::Categories("Dairy".into())));
    act(&mut shell, Event::Editor(Edit::Barcode("123456".into())));
    let unchanged = view(&shell).editor.expect("still open");
    assert_eq!(
        (
            unchanged.servings.len(),
            unchanged.categories.as_str(),
            unchanged.default_unit.as_str(),
            unchanged.barcode.as_str()
        ),
        (0, "", "g", "")
    );
}

#[test]
fn a_field_shows_its_rounded_amount_but_saves_the_exact_one() {
    let food = with(
        new_food(),
        json!({
            "draft": draft("Curd", "0.005"),
        }),
    );
    let mut shell = with_card(json!([food]), json!([]));
    act(&mut shell, Event::EditRow(food_id()));
    let editor = view(&shell).editor.expect("editor");
    let energy = editor
        .nutrients
        .iter()
        .find(|n| n.code == "ENERGY_KCAL")
        .expect("energy");
    assert_eq!(energy.text, "0.01");
    act(&mut shell, Event::Editor(Edit::Done));
    act(&mut shell, Event::SaveAll);
    assert_eq!(
        shell.body("POST /api/foods/custom")["nutrients"][0]["amount_per_100g"],
        json!(0.005)
    );
}

#[test]
fn typing_a_nutrient_shows_its_text_and_saves_its_value() {
    let mut shell = with_card(json!([new_food()]), json!([]));
    act(&mut shell, Event::EditRow(food_id()));
    act(
        &mut shell,
        Event::Editor(Edit::Nutrient {
            code: "ENERGY_KCAL".into(),
            text: "80.50".into(),
        }),
    );
    let editor = view(&shell).editor.expect("editor");
    let energy = editor
        .nutrients
        .iter()
        .find(|n| n.code == "ENERGY_KCAL")
        .expect("energy");
    assert_eq!(energy.text, "80.50");
    act(&mut shell, Event::Editor(Edit::Done));
    act(&mut shell, Event::SaveAll);
    assert_eq!(
        shell.body("POST /api/foods/custom")["nutrients"][0]["amount_per_100g"],
        json!(80.5)
    );
}

#[test]
fn removing_a_row_closes_its_editor_and_forgets_its_expanded_state() {
    let mut shell = with_card(json!([new_food()]), json!([card_log("l1", of_new_food())]));
    act(&mut shell, Event::ToggleRow(food_id()));
    assert!(row(&shell, &food_id()).expanded);
    act(&mut shell, Event::EditRow(food_id()));
    assert!(view(&shell).editor.is_some());
    act(&mut shell, Event::RemoveRow(food_id()));
    let shown = view(&shell);
    assert!(shown.editor.is_none());
    let card = shown.card.expect("the log remains");
    assert!(
        card.groups
            .iter()
            .flat_map(|g| g.rows.iter())
            .all(|r| r.id != food_id())
    );
    assert_eq!(row(&shell, &log_id("l1")).name, "Curd");
    say(&mut shell, "again");
    hear(
        &mut shell,
        "Here",
        json!({ "foods": [new_food()], "logs": [] }),
    );
    assert!(!row(&shell, &food_id()).expanded);
}

#[test]
fn a_new_chat_forgets_photos_prepared_after_it_started() {
    let mut shell = Shell::open("/ai");
    attach(&mut shell, Attach::PhotosChosen { count: 1 });
    assert!(view(&shell).attachments.preparing);
    act(&mut shell, Event::NewChat);
    assert!(!view(&shell).attachments.preparing);
    shell.answer(ShellReply::Photos {
        ids: vec!["p1".into()],
        unreadable: 0,
    });
    assert_eq!(view(&shell).attachments.photos.len(), 0);
    assert!(
        shell
            .told
            .contains(&ShellOp::ForgetPhotos(vec!["p1".into()]))
    );
}

#[test]
fn an_unauthorized_save_drops_the_rest_of_the_queue() {
    let mut shell = with_card(
        json!([]),
        json!([card_log("l1", one_off()), card_log("l2", one_off())]),
    );
    act(&mut shell, Event::SaveAll);
    assert_eq!(shell.waiting(), ["POST /api/logs/ad-hoc"]);
    shell.fail("POST /api/logs/ad-hoc", 401, "unauthorized");
    assert!(shell.waiting().is_empty());
}
