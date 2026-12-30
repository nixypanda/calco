use calco_core::{Event, app::Start, ctx::Shell};
use std::{collections::BTreeMap, fs, path::Path};

/// The Swift generator has one flat namespace and silently keeps a single type per name.
#[test]
fn every_type_a_shell_sees_has_its_own_name() {
    let mut names: BTreeMap<String, usize> = BTreeMap::new();
    let mut folders = vec![Path::new("src").to_path_buf()];
    while let Some(folder) = folders.pop() {
        for path in fs::read_dir(folder)
            .expect("sources")
            .flatten()
            .map(|e| e.path())
        {
            if path.is_dir() {
                folders.push(path);
                continue;
            }
            let source = fs::read_to_string(path).expect("source");
            // Macro bodies name their types elsewhere.
            let items = source
                .split("#[derive(Facet")
                .skip(1)
                .filter(|i| i.starts_with([',', ')']));
            for item in items {
                let line = item.lines().find(|l| {
                    l.trim_start().starts_with("pub struct ")
                        || l.trim_start().starts_with("pub enum ")
                });
                let name = line.and_then(|l| l.trim_start().split([' ', '(', ';']).nth(2));
                *names
                    .entry(name.expect("a public type").to_owned())
                    .or_default() += 1;
            }
        }
    }
    names.retain(|_, count| *count > 1);
    assert!(names.is_empty(), "{names:?}");
}

/// The web shell sends `Shell` as the Rust variant name, as `elm_typegen` writes it.
#[test]
fn shell_crosses_the_json_bridge_by_variant_name() {
    let event: Event = serde_json::from_value(serde_json::json!({
        "Start": {
            "api_base": "https://calco.test",
            "language": "English",
            "clock": {
                "today": "2026-03-10",
                "local_time": "12:30",
                "timezone": "Asia/Kolkata",
                "country": "IN",
            },
            "path": "/home",
            "shell": "Web",
            "widget": false,
        }
    }))
    .expect("the web starts the core");
    let Event::Start(Start { shell, .. }) = event else {
        panic!("not a start event");
    };
    assert_eq!(shell, Shell::Web);
    assert_eq!(serde_json::to_value(Shell::Web).unwrap(), "Web");
    assert_eq!(serde_json::to_value(Shell::Ios).unwrap(), "Ios");
}

/// The Elm generator can't see serde's renames, so it lists the types that have them.
#[test]
fn the_elm_generator_knows_every_enum_that_serde_renames() {
    let generator = fs::read_to_string("src/bin/elm_typegen.rs").expect("the generator");
    let listed = generator
        .lines()
        .find(|l| l.starts_with("const SNAKE_CASE"))
        .expect("the list");
    for path in [
        "src/model.rs",
        "src/ctx.rs",
        "src/amount.rs",
        "src/nutrition.rs",
    ] {
        let source = fs::read_to_string(path).expect("source");
        for item in source.split("#[derive(Facet").skip(1) {
            let head = item.split_once('{').map_or(item, |(head, _)| head);
            if head.contains("rename_all") && head.contains("pub enum ") {
                let name = head.split("pub enum ").nth(1).expect("a name").trim();
                assert!(listed.contains(&format!("\"{name}\"")), "{name} in {path}");
            }
        }
    }
}
