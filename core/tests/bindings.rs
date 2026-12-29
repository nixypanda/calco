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
