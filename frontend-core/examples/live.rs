//! Drives the core against a running, empty backend to check the wire format on both sides.
//! `cargo run --example live -- http://127.0.0.1:3999 2026-03-10`
use calco_core::{
    CalCo, Effect, Event, Model,
    app::{PageEvent, PageView, Start},
    ctx::{Clock, Shell as PlatformShell},
    form::FormEvent,
    i18n::Language,
    model::{KeyScope, MealSlot},
    page::{
        diary, food, food_editor, goals, library, log_entry, meal, meal_editor, search, settings,
        users,
    },
};
use crux_core::App;
use crux_http::{
    HttpError,
    protocol::{HttpRequest, HttpResponse, HttpResult},
};
use crux_time::{TimeRequest, TimeResponse};
use std::{io::Write, process::Command, process::Stdio};

struct Shell {
    model: Model,
    jar: String,
}

/// curl, because an HTTP client is a heavy dependency for one check.
fn curl(jar: &str, request: &HttpRequest) -> HttpResult {
    let mut args = vec![
        "-s",
        "-m",
        "20",
        "-b",
        jar,
        "-c",
        jar,
        "-X",
        &request.method,
        "-w",
        "\n%{http_code}",
        "--data-binary",
        "@-",
    ];
    let headers: Vec<String> = request
        .headers
        .iter()
        .map(|h| format!("{}: {}", h.name, h.value))
        .collect();
    for header in &headers {
        args.extend(["-H", header.as_str()]);
    }
    args.push(&request.url);
    let mut child = Command::new("curl")
        .args(&args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("curl");
    child
        .stdin
        .take()
        .expect("stdin")
        .write_all(&request.body)
        .expect("body");
    let out = child.wait_with_output().expect("output").stdout;
    let split = out
        .iter()
        .rposition(|b| *b == b'\n')
        .expect("a status line");
    let status = String::from_utf8_lossy(&out[split + 1..])
        .parse::<u16>()
        .expect("a status");
    println!("{status} {} {}", request.method, request.url);
    if status == 0 {
        return HttpResult::Err(HttpError::Io("no connection".into()));
    }
    if status >= 400 {
        println!("    {}", String::from_utf8_lossy(&out[..split]));
    }
    HttpResult::Ok(
        HttpResponse::status(status)
            .body(out[..split].to_vec())
            .build(),
    )
}

impl Shell {
    fn send(&mut self, event: Event) {
        let mut commands = vec![CalCo.update(event, &mut self.model)];
        while let Some(mut command) = commands.pop() {
            loop {
                let effects: Vec<Effect> = command.effects().collect();
                let events: Vec<Event> = command.events().collect();
                if effects.is_empty() && events.is_empty() {
                    break;
                }
                for effect in effects {
                    match effect {
                        Effect::Http(mut r) => {
                            let result = curl(&self.jar, &r.operation);
                            r.resolve(result).expect("one answer");
                        }
                        Effect::Time(mut r) => {
                            if let TimeRequest::NotifyAfter { id, .. } = r.operation {
                                r.resolve(TimeResponse::DurationElapsed { id })
                                    .expect("one answer");
                            }
                        }
                        Effect::Render(_) | Effect::Shell(_) => {}
                    }
                }
                commands.extend(events.into_iter().map(|e| CalCo.update(e, &mut self.model)));
            }
        }
    }

    fn page(&mut self, event: PageEvent) {
        let pane = CalCo.view(&self.model).panes.last().expect("a page").id;
        self.send(Event::Page { pane, event });
    }

    fn go(&mut self, path: &str) {
        self.send(Event::Navigated(path.into()));
        self.check();
    }

    /// Fails on any problem a page shows.
    fn check(&self) -> PageView {
        let pane = CalCo.view(&self.model).panes.pop().expect("a page");
        let text = format!("{:?}", pane.page);
        assert!(
            !text.contains("Failed(") && !text.contains("error: Some("),
            "{}: {text}",
            pane.path
        );
        assert!(
            !text.contains("status: Loading"),
            "{} is still loading",
            pane.path
        );
        println!("ok  {}", pane.path);
        pane.page
    }

    fn path(&self) -> String {
        CalCo
            .view(&self.model)
            .panes
            .last()
            .expect("a page")
            .path
            .clone()
    }
}

fn main() {
    let mut args = std::env::args().skip(1);
    let api_base = args.next().expect("the server's address");
    let today = args.next().expect("today's date");
    let jar = std::env::temp_dir().join(format!("calco-live-{}", std::process::id()));
    let mut shell = Shell {
        model: Model::default(),
        jar: jar.to_string_lossy().into_owned(),
    };
    let clock = Clock {
        today: today.clone(),
        local_time: "12:30".into(),
        timezone: "Asia/Kolkata".into(),
        country: Some("IN".into()),
    };
    shell.send(Event::Start(Start {
        api_base,
        language: Language::English,
        clock,
        path: "/home".into(),
        shell: PlatformShell::Web,
        widget: false,
    }));

    use users::SignInEvent as S;
    for event in [
        S::Username("asha".into()),
        S::Password("long enough".into()),
        S::Submit,
    ] {
        shell.page(PageEvent::SignIn(event));
    }
    assert_eq!(shell.path(), "/home");
    shell.check();

    shell.go("/settings/goals");
    shell.page(PageEvent::Goals(goals::Event::Set {
        field: goals::Field::Fat,
        value: "61.1234".into(),
    }));
    shell.page(PageEvent::Goals(goals::Event::Submit));
    shell.check();

    shell.go("/foods/custom/new");
    use food_editor::Event as F;
    shell.page(PageEvent::FoodEditor(F::Name("Curd".into())));
    for (index, amount) in ["60", "3.1", "4.7", "3,3"].into_iter().enumerate() {
        shell.page(PageEvent::FoodEditor(F::NutrientAmount {
            index: index as u32,
            amount: amount.into(),
        }));
    }
    for event in [
        F::AddCategory("Dairy".into()),
        F::AddServing,
        F::ServingUnit {
            index: 0,
            unit: "cup".into(),
        },
        F::ServingGrams {
            index: 0,
            grams: "245.5".into(),
        },
        F::DefaultUnit("cup".into()),
        F::Submit,
    ] {
        shell.page(PageEvent::FoodEditor(event));
    }
    shell.check();
    let food_id = shell.path().rsplit('/').next().expect("an id").to_owned();

    shell.go(&format!("/foods/{food_id}?meal_slot=lunch"));
    shell.page(PageEvent::Food(food::Event::Form(FormEvent::Notes(
        "cold".into(),
    ))));
    shell.page(PageEvent::Food(food::Event::Submit));
    let PageView::Diary(diary) = shell.check() else {
        panic!("not the diary")
    };
    let day = diary.days.iter().find(|d| d.date == today).expect("today");
    let row = day
        .sections
        .iter()
        .flat_map(|s| &s.rows)
        .next()
        .expect("the log")
        .clone();
    println!("    {} · {} · {}", row.name, row.detail, row.kcal);
    assert_eq!(row.kcal, "147 kcal");
    shell.page(PageEvent::Diary(diary::Event::MoveLog {
        id: row.id.clone(),
        slot: MealSlot::Dinner,
    }));
    shell.check();

    shell.go(&format!("/logs/{}", row.id));
    shell.page(PageEvent::LogEntry(log_entry::Event::Form(
        FormEvent::Amount("2".into()),
    )));
    shell.page(PageEvent::LogEntry(log_entry::Event::Submit));
    shell.check();

    shell.go("/search?meal_slot=lunch");
    for text in ["curd category:dai", "curd"] {
        shell.page(PageEvent::Search(search::Event::Query(text.into())));
        shell.check();
    }
    shell.page(PageEvent::Search(search::Event::Scope(
        search::Scope::MyFoods,
    )));
    let PageView::Search(found) = shell.check() else {
        panic!("not the search")
    };
    assert!(
        matches!(&found.body, search::Body::Results { rows, .. } if rows.len() == 1),
        "{found:?}"
    );

    shell.go("/meals/new");
    let PageView::MealEditor(editor) = shell.check() else {
        panic!("not the editor")
    };
    let key = editor.rows[0].key;
    use meal_editor::Event as M;
    for event in [
        M::Name("Raita".into()),
        M::Query {
            key,
            query: "curd".into(),
        },
        M::Pick {
            key,
            id: food_id.clone(),
        },
        M::TotalAmount("300".into()),
        M::Submit,
    ] {
        shell.page(PageEvent::MealEditor(event));
    }
    let PageView::Meal(raita) = shell.check() else {
        panic!("not the meal")
    };
    println!("    {:?}", raita.nutrition.map(|n| n.kcal));
    shell.page(PageEvent::Meal(meal::Event::Submit));
    shell.check();
    shell.go("/meals");
    let PageView::Library(meals) = shell.check() else {
        panic!("not the meals")
    };
    shell.page(PageEvent::Library(library::LibraryListEvent::QuickAdd(
        meals.rows[0].id.clone(),
    )));
    shell.check();

    shell.go("/logs/new/ad-hoc?barcode=89012345");
    shell.page(PageEvent::FoodEditor(F::Name("Thali".into())));
    for (index, amount) in ["600", "20", "80", "15"].into_iter().enumerate() {
        shell.page(PageEvent::FoodEditor(F::NutrientAmount {
            index: index as u32,
            amount: amount.into(),
        }));
    }
    shell.page(PageEvent::FoodEditor(F::PortionWeight("400".into())));
    shell.page(PageEvent::FoodEditor(F::Submit));
    shell.check();
    shell.go("/logs/new/ad-hoc");
    shell.page(PageEvent::FoodEditor(F::Name("Cake".into())));
    for (index, amount) in ["300", "4", "40", "15"].into_iter().enumerate() {
        shell.page(PageEvent::FoodEditor(F::NutrientAmount {
            index: index as u32,
            amount: amount.into(),
        }));
    }
    shell.page(PageEvent::FoodEditor(F::Submit));
    shell.check();

    for path in [
        "/details",
        "/calendar",
        "/foods/custom",
        "/settings/api-keys",
        "/ai",
        "/admin",
    ] {
        shell.go(path);
    }
    shell.go("/admin/users/new");
    use users::CreateUserEvent as U;
    for event in [
        U::Username("ravi".into()),
        U::DisplayName("Ravi".into()),
        U::Password("another one".into()),
        U::Submit,
    ] {
        shell.page(PageEvent::CreateUser(event));
    }
    let PageView::Users(all) = shell.check() else {
        panic!("not the users")
    };
    let ravi = all
        .users
        .iter()
        .find(|u| u.username == "ravi")
        .expect("ravi")
        .id
        .clone();
    shell.go(&format!("/admin/users/{ravi}/edit"));
    use users::EditUserEvent as E;
    for event in [
        E::Password("a new password".into()),
        E::ResetPassword,
        E::Disable,
        E::ConfirmDisable,
        E::Enable,
    ] {
        shell.page(PageEvent::EditUser(event));
        shell.check();
    }

    shell.go("/settings/diary");
    shell.page(PageEvent::MealSlots(settings::SlotsEvent::Toggle(
        MealSlot::Snack,
    )));
    shell.page(PageEvent::MealSlots(settings::SlotsEvent::Submit));
    shell.check();
    shell.go("/settings/api-keys/new");
    use settings::NewKeyEvent as K;
    for event in [
        K::Name("Script".into()),
        K::Scope(KeyScope::ReadWrite),
        K::Submit,
        K::Done,
    ] {
        shell.page(PageEvent::NewApiKey(event));
    }
    let PageView::ApiKeys(keys) = shell.check() else {
        panic!("not the keys")
    };
    shell.page(PageEvent::ApiKeys(settings::KeysEvent::Revoke(
        keys.keys[0].id.clone(),
    )));
    shell.page(PageEvent::ApiKeys(settings::KeysEvent::ConfirmRevoke));
    shell.check();

    shell.send(Event::Logout);
    assert_eq!(shell.path(), "/login");
    let _ = std::fs::remove_file(jar);
    println!("every page and write worked against the real server");
}
