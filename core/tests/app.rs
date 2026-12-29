mod support;
use calco_core::{
    Event,
    app::{PageEvent, PageView},
    ctx::ShellOp,
    page::{diary, food, goals, log_form::FormEvent, search, users},
    route::Tab,
};
use serde_json::json;
use support::*;

fn navigated(shell: &Shell) -> Vec<(String, bool)> {
    let of = |op: &ShellOp| {
        if let ShellOp::Navigate { path, replace } = op {
            Some((path.clone(), *replace))
        } else {
            None
        }
    };
    shell.told.iter().filter_map(of).collect()
}

#[test]
fn a_new_server_only_offers_setup() {
    let mut shell = Shell::cold();
    shell.start("/library");
    assert!(shell.view().loading);
    shell.reply(
        "GET /api/auth/bootstrap/status",
        json!({ "admin_exists": false }),
    );
    assert_eq!(navigated(&shell), [("/setup".into(), true)]);
    shell.page(PageEvent::SignIn(users::SignInEvent::Username(
        " asha ".into(),
    )));
    shell.page(PageEvent::SignIn(users::SignInEvent::Password(
        "short".into(),
    )));
    shell.page(PageEvent::SignIn(users::SignInEvent::Submit));
    assert_eq!(
        shown!(shell, SignIn).error.as_deref(),
        Some("Password must be at least 8 characters")
    );
    shell.page(PageEvent::SignIn(users::SignInEvent::Password(
        "long enough".into(),
    )));
    shell.page(PageEvent::SignIn(users::SignInEvent::Submit));
    assert_eq!(
        shell.body("POST /api/auth/bootstrap/admin"),
        json!({ "username": "asha", "password": "long enough" })
    );
    shell.reply("POST /api/auth/bootstrap/admin", session("admin"));
    assert_eq!(shell.path(), "/home");
    assert!(shell.view().tabs.iter().any(|t| t.tab == Tab::Admin));
}

#[test]
fn signing_in_opens_the_diary_and_a_wrong_password_keeps_the_form() {
    let mut shell = Shell::cold();
    shell.serve(
        "GET /api/auth/bootstrap/status",
        json!({ "admin_exists": true }),
    );
    shell.start("/home");
    shell.fail("GET /api/auth/session", 401, "unauthorized");
    assert_eq!(shell.path(), "/login");
    assert_eq!(shown!(shell, SignIn).error, None);
    shell.page(PageEvent::SignIn(users::SignInEvent::Username(
        "asha".into(),
    )));
    shell.page(PageEvent::SignIn(users::SignInEvent::Password(
        "wrong".into(),
    )));
    shell.page(PageEvent::SignIn(users::SignInEvent::Submit));
    shell.page(PageEvent::SignIn(users::SignInEvent::Submit));
    assert_eq!(shell.waiting().len(), 1);
    shell.fail("POST /api/auth/login", 401, "invalid_credentials");
    let view = shown!(shell, SignIn);
    assert!(view.error.is_some() && !view.busy);
    assert_eq!(view.username, "asha");
    shell.page(PageEvent::SignIn(users::SignInEvent::Submit));
    shell.reply("POST /api/auth/login", session("user"));
    assert_eq!(shell.path(), "/home");
}

#[test]
fn an_unreachable_server_can_be_retried_from_the_start() {
    let mut shell = Shell::cold();
    shell.start("/library");
    shell.drop_connection("GET /api/auth/bootstrap/status");
    assert!(shell.view().start_error.is_some());
    shell.send(Event::Retry);
    shell.reply(
        "GET /api/auth/bootstrap/status",
        json!({ "admin_exists": true }),
    );
    shell.reply("GET /api/auth/session", session("user"));
    assert_eq!(shell.path(), "/library");
    assert_eq!(shell.view().start_error, None);
}

#[test]
fn admin_pages_are_closed_to_users_and_sign_in_pages_to_anyone_signed_in() {
    for path in ["/admin", "/admin/users/new", "/login", "/setup", "/"] {
        assert_eq!(Shell::open(path).path(), "/home", "{path}");
    }
    assert_eq!(Shell::open("/nowhere").shown(), PageView::Blank);
}

#[test]
fn an_expired_session_ends_everywhere_and_drops_replies_still_on_their_way() {
    let mut shell = Shell::open_with("/home", |s| {
        s.hold("GET /api/logs?log_date=2026-03-10");
        s.hold("GET /api/goal?date=2026-03-10");
    });
    shell.fail("GET /api/goal?date=2026-03-10", 401, "unauthorized");
    assert_eq!(shell.path(), "/login");
    assert!(shown!(shell, SignIn).expired);
    assert_eq!(
        navigated(&shell).last(),
        Some(&("/login".into(), true)),
        "the address must not stay on a page that needs a session"
    );
    shell.reply(
        "GET /api/logs?log_date=2026-03-10",
        json!({ "items": [log("a", "lunch", "100", "5")] }),
    );
    shell.page(PageEvent::SignIn(users::SignInEvent::Username(
        "ravi".into(),
    )));
    shell.page(PageEvent::SignIn(users::SignInEvent::Password(
        "secret".into(),
    )));
    shell.page(PageEvent::SignIn(users::SignInEvent::Submit));
    shell.reply("POST /api/auth/login", session("user"));
    assert!(
        shell.is_waiting("GET /api/logs?log_date=2026-03-10"),
        "the previous user's day must not be reused"
    );
}

#[test]
fn signing_out_needs_the_server_to_agree() {
    let mut shell = Shell::open("/settings");
    shell.send(Event::Logout);
    shell.drop_connection("POST /api/auth/logout");
    assert!(shell.view().user.is_some());
    assert!(shell.view().start_error.is_some());
    shell.send(Event::Logout);
    shell.reply("POST /api/auth/logout", json!(null));
    assert_eq!(shell.path(), "/login");
    assert_eq!(shown!(shell, SignIn).error, None);
}

#[test]
fn back_returns_to_the_search_as_it_was_left() {
    let mut shell = Shell::open_with("/search?date=2026-03-09", |s| {
        s.serve("GET /api/log-items/search", json!({ "items": [] }));
        s.serve("GET /api/foods/oats", food("oats"));
    });
    shell.page(PageEvent::Search(search::Event::Query("oats".into())));
    shell.wait();
    shell.page(PageEvent::Search(search::Event::OpenProduct("oats".into())));
    assert_eq!(
        shell.paths(),
        [
            "/home?date=2026-03-09",
            "/search?date=2026-03-09",
            "/foods/oats?date=2026-03-09"
        ]
    );
    assert_eq!(shell.view().side, Some(shell.view().panes[0].id));
    shell.go("/search?date=2026-03-09");
    assert_eq!(shown!(shell, Search).query, "oats");
}

#[test]
fn a_link_to_a_detail_page_opens_its_list_beside_it() {
    let shell = Shell::open_with("/meals/m1", |s| {
        s.serve("GET /api/meals", json!({ "items": [] }));
        s.serve("GET /api/meals/m1", meal("m1"));
        s.serve("GET /api/meals/m1/nutrients", json!({ "nutrients": [] }));
        s.serve("GET /api/foods/oats", food("oats"));
    });
    assert_eq!(shell.paths(), ["/meals", "/meals/m1"]);
}

#[test]
fn leaving_the_search_while_scanning_gives_up_the_camera() {
    let mut shell = Shell::open("/search");
    shell.page(PageEvent::Search(search::Event::Scope(
        search::Scope::Barcode,
    )));
    shell.page(PageEvent::Search(search::Event::Scan));
    shell.told.clear();
    shell.go("/home");
    assert!(shell.told.contains(&ShellOp::StopScanner));
}

#[test]
fn midnight_moves_today_without_touching_a_draft() {
    let mut shell = Shell::open("/settings/goals");
    shell.page(PageEvent::Goals(goals::Event::Set {
        field: goals::Field::Calories,
        value: "1800".into(),
    }));
    shell.send(Event::ClockChanged(clock("2026-03-11")));
    assert_eq!(shown!(shell, Goals).calories, "1800");
    assert!(shell.view().panes[0].dirty);
    shell.page(PageEvent::Goals(goals::Event::Submit));
    assert_eq!(shell.body("PUT /api/goal")["local_date"], "2026-03-11");
}

#[test]
fn a_log_saved_after_leaving_its_page_still_reaches_the_diary() {
    let mut shell = Shell::open_with("/home", |s| s.serve("GET /api/foods/oats", food("oats")));
    shell.go("/foods/oats");
    shell.page(PageEvent::Food(food::Event::Form(FormEvent::Amount(
        "80".into(),
    ))));
    shell.page(PageEvent::Food(food::Event::Submit));
    shell.go("/home");
    shell.serve(
        "GET /api/logs?log_date=2026-03-10",
        json!({ "items": [log("a", "lunch", "100", "5")] }),
    );
    shell.reply("POST /api/logs", log("a", "lunch", "100", "5"));
    let rows: usize = shown!(shell, Diary).days[1]
        .sections
        .iter()
        .map(|s| s.rows.len())
        .sum();
    assert_eq!(rows, 1);
}

#[test]
fn a_failed_load_waits_for_retry_instead_of_looping() {
    let mut shell = Shell::open_with("/home", |s| s.hold("GET /api/logs?log_date=2026-03-10"));
    shell.fail("GET /api/logs?log_date=2026-03-10", 500, "internal");
    let day = |shell: &Shell| shown!(shell, Diary).days[1].clone();
    assert!(message(&day(&shell).status).contains("server says internal"));
    shell.page(PageEvent::Diary(diary::Event::ToggleMacroMode));
    assert!(!shell.is_waiting("GET /api/logs?"));
    shell.send(Event::Retry);
    shell.reply("GET /api/logs?log_date=2026-03-10", json!({ "items": [] }));
    assert!(day(&shell).summary.is_some());
}
