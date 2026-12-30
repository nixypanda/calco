//! What differs on iOS: tabs that keep their place, the server field and the widget.
mod support;
use calco_core::{
    Event,
    app::PageEvent,
    ctx::ShellOp,
    page::{diary, food, goals, library, search, users::SignInEvent},
    route::Tab,
};
use serde_json::json;
use support::*;

fn library(shell: &mut Shell) {
    shell.serve("GET /api/foods/custom", json!({ "items": [food("oats")] }));
    shell.serve("GET /api/foods/oats", food("oats"));
}

#[test]
fn each_tab_keeps_its_place() {
    let mut shell = Shell::open_native("/home", library);
    shell.page(PageEvent::Diary(diary::Event::PreviousDay));
    shell.page(PageEvent::Diary(diary::Event::AddFood(None)));
    shell.page(PageEvent::Search(search::Event::Query("oats".into())));
    shell.send(Event::Select("/foods/custom".into()));
    assert_eq!(
        (shell.paths(), shell.view().tab),
        (vec!["/foods/custom".into()], Some(Tab::Library))
    );
    shell.send(Event::Select("/home".into()));
    assert_eq!(shell.view().tab, Some(Tab::Diary));
    assert_eq!(shown!(shell, Search).query, "oats");
    let root = shell.view().panes[0].id;
    shell.send(Event::Back(root));
    assert_eq!(shell.paths(), ["/home?date=2026-03-09"]);
}

#[test]
fn a_form_goes_back_to_the_tab_that_opened_it() {
    let mut shell = Shell::open_native("/home", library);
    shell.send(Event::Select("/foods/custom".into()));
    shell.page(PageEvent::Library(library::LibraryListEvent::Open(
        "oats".into(),
    )));
    shell.page(PageEvent::CustomFood(library::FoodEvent::Log));
    assert_eq!(shell.view().panes.len(), 3);
    shell.page(PageEvent::Food(food::Event::Submit));
    shell.reply("POST /api/logs", log("a", "lunch", "100", "5"));
    assert_eq!(shell.paths(), ["/foods/custom", "/foods/custom/oats"]);

    shell.send(Event::Select("/home".into()));
    shell.page(PageEvent::Diary(diary::Event::OpenGoals));
    shell.page(PageEvent::Goals(goals::Event::Submit));
    shell.reply(
        "PUT /api/goal",
        goal(TODAY, "2000", "100", "250", "66.666666"),
    );
    assert_eq!(shell.view().panes.len(), 1);
    assert_eq!(shell.view().tab, Some(Tab::Diary));
}

#[test]
fn a_save_that_ends_after_its_tab_was_left_still_closes_its_form() {
    let mut shell = Shell::open_native("/home", library);
    shell.send(Event::Select("/settings".into()));
    shell.go("/settings/goals");
    shell.page(PageEvent::Goals(goals::Event::Submit));
    shell.send(Event::Select("/home".into()));
    shell.reply(
        "PUT /api/goal",
        goal(TODAY, "2000", "100", "250", "66.666666"),
    );
    assert_eq!(shell.paths(), ["/home"], "the visible tab stays put");
    shell.send(Event::Select("/settings".into()));
    assert_eq!(shell.paths(), ["/settings"]);
}

#[test]
fn the_diary_follows_midnight_only_from_the_old_today() {
    let mut shell = Shell::open_native("/home", |_| {});
    shell.send(Event::ClockChanged(clock("2026-03-11")));
    assert!(shown!(shell, Diary).is_today);
    shell.page(PageEvent::Diary(diary::Event::PreviousDay));
    shell.page(PageEvent::Diary(diary::Event::PreviousDay));
    shell.send(Event::ClockChanged(clock("2026-03-12")));
    assert!(
        shown!(shell, Diary)
            .days
            .iter()
            .any(|d| d.date == "2026-03-09")
    );
    assert!(!shown!(shell, Diary).is_today);
}

#[test]
fn signing_in_names_the_server() {
    let mut shell = Shell::cold();
    shell.platform = PlatformShell::Ios;
    shell.start_at("", "/home");
    assert_eq!(
        (shell.path().as_str(), shell.waiting().len()),
        ("/login", 0)
    );
    for event in [
        SignInEvent::Username("asha".into()),
        SignInEvent::Password("secret".into()),
        SignInEvent::Server("https://calco.test".into()),
        SignInEvent::Submit,
    ] {
        shell.page(PageEvent::SignIn(event));
    }
    shell.reply("POST /api/auth/login", session("user"));
    assert_eq!(shell.path(), "/home");
}

#[test]
fn an_unreachable_server_can_be_left_for_another() {
    let mut shell = Shell::cold();
    shell.platform = PlatformShell::Ios;
    shell.start("/home");
    shell.drop_connection("GET /api/auth/session");
    assert!(shell.view().start_error.is_some());
    shell.send(Event::ChangeServer);
    assert_eq!(
        (shell.path().as_str(), shell.view().start_error),
        ("/login", None)
    );
}

#[test]
fn the_widget_follows_the_day_and_never_outlives_the_session() {
    let past = json!({ "days": [
        { "date": "2026-03-09", "energy_kcal": "1800", "protein_g": "1", "carbs_g": "1", "fat_g": "1" },
        { "date": "2026-03-03", "energy_kcal": "900", "protein_g": "1", "carbs_g": "1", "fat_g": "1" },
    ] });
    let mut shell = Shell::open_native("/home", |s| {
        s.serve("GET /api/logs/summary", past);
        s.serve(
            "GET /api/logs?log_date=2026-03-10",
            json!({ "items": [log("a", "lunch", "100", "5")] }),
        );
    });
    let saved = |shell: &mut Shell| {
        let told = std::mem::take(&mut shell.told);
        told.into_iter()
            .filter_map(|op| {
                if let ShellOp::SaveWidget(day) = op {
                    Some(day)
                } else {
                    None
                }
            })
            .next_back()
    };
    let day = saved(&mut shell).expect("a snapshot");
    assert_eq!(
        (day.date.as_str(), day.eaten.kcal, day.target.protein),
        (TODAY, 100.0, 100.0)
    );
    assert_eq!(
        day.past
            .iter()
            .map(|d| (d.date.as_str(), d.kcal))
            .collect::<Vec<_>>(),
        [("2026-03-09", 1800.0)]
    );
    shell.page(PageEvent::Diary(diary::Event::ToggleMacroMode));
    assert_eq!(saved(&mut shell), None);
    shell.hold("GET /api/logs?log_date=2026-03-10");
    shell.page(PageEvent::Diary(diary::Event::DeleteLog("a".into())));
    shell.reply("DELETE /api/logs/a", json!(null));
    assert_eq!(saved(&mut shell).expect("a snapshot").eaten.kcal, 0.0);
    shell.send(Event::Logout);
    shell.reply("POST /api/auth/logout", json!(null));
    assert!(shell.told.contains(&ShellOp::ClearWidget));
}

#[test]
fn the_library_segments_switch_after_a_page_was_closed() {
    let mut shell = Shell::open_native("/home", |shell| {
        library(shell);
        shell.serve("GET /api/meals", json!({ "items": [] }));
    });
    shell.send(Event::Select("/foods/custom".into()));
    shell.send(Event::Select("/meals".into()));
    shell.page(PageEvent::Library(library::LibraryListEvent::Create));
    assert_eq!(shell.paths(), ["/meals", "/meals/new"]);
    shell.send(Event::Select("/home".into()));
    shell.send(Event::Select("/meals".into()));
    let root = shell.view().panes[0].id;
    shell.send(Event::Back(root));
    assert_eq!(shell.paths(), ["/meals"]);
    shell.send(Event::Select("/foods/custom".into()));
    assert_eq!(shell.paths(), ["/foods/custom"]);
}

#[test]
fn a_day_is_read_again_on_every_visit_and_no_other_day_with_it() {
    let mut shell = Shell::open_native("/home", |_| {});
    let reads = |shell: &Shell| {
        let days = shell.waiting().into_iter();
        days.filter(|w| w.contains("/api/logs?log_date"))
            .collect::<Vec<_>>()
    };
    shell.hold("GET /api/logs?");
    for (event, date) in [
        (diary::Event::PreviousDay, "2026-03-09"),
        (diary::Event::Today, TODAY),
        (diary::Event::PreviousDay, "2026-03-09"),
    ] {
        shell.page(PageEvent::Diary(event));
        assert_eq!(reads(&shell), [format!("GET /api/logs?log_date={date}")]);
        shell.reply("GET /api/logs?", json!({ "items": [] }));
    }
}
