//! Writes the Elm types the web shell needs, one module each, with decoders for what it shows and
//! encoders for what it sends.
//! `cargo run --features facet_typegen --bin elm_typegen -- OUT`
use calco_core::CalCo;
use crux_core::type_generation::facet::TypeRegistry;
use facet_generate::reflection::format::{ContainerFormat, Format, Named, VariantFormat};
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt::Write as _,
    fs,
    path::Path,
};

/// Reflection doesn't see serde's names. `tests/bindings.rs` keeps this list complete.
const SNAKE_CASE: [&str; 2] = ["KeyScope", "MealSlot"];

type Types = BTreeMap<String, ContainerFormat>;

fn main() {
    let out = std::env::args().nth(1).expect("the output folder");
    let folder = Path::new(&out).join("Core");
    let mut registry = TypeRegistry::new();
    registry.register_app::<CalCo>().expect("registered types");
    let types: Types = registry
        .build()
        .expect("types")
        .registry()
        .into_iter()
        .map(|(name, format)| (name.name, format))
        .collect();
    let shown = reachable(&types, "ViewModel");
    let sent = reachable(&types, "Event");

    let modules: BTreeMap<String, String> = shown
        .union(&sent)
        .map(|name| {
            let source = module(
                name,
                &types[name],
                shown.contains(name),
                sent.contains(name),
            );
            (format!("{name}.elm"), source)
        })
        .collect();
    fs::create_dir_all(&folder).expect("the output folder");
    for old in fs::read_dir(&folder).expect("the output folder").flatten() {
        if !modules.contains_key(&*old.file_name().to_string_lossy()) {
            fs::remove_file(old.path()).expect("an old module removed");
        }
    }
    for (file, source) in modules {
        let path = folder.join(file);
        // An unchanged file keeps its timestamp, so Elm and Vite don't rebuild it.
        if fs::read_to_string(&path).ok().as_ref() != Some(&source) {
            fs::write(path, source).expect("a module");
        }
    }
}

fn reachable(types: &Types, root: &str) -> BTreeSet<String> {
    let mut found = BTreeSet::new();
    let mut waiting = vec![root.to_owned()];
    while let Some(name) = waiting.pop() {
        if found.insert(name.clone()) {
            waiting.extend(uses(&types[&name]));
        }
    }
    found
}

fn uses(container: &ContainerFormat) -> BTreeSet<String> {
    let mut names = BTreeSet::new();
    let mut add = |format: &Format| collect(format, &mut names);
    match container {
        ContainerFormat::UnitStruct(_) => {}
        ContainerFormat::NewTypeStruct(format, _) => add(format.as_ref()),
        ContainerFormat::TupleStruct(formats, _) => formats.iter().for_each(add),
        ContainerFormat::Struct(fields, _) => fields.iter().for_each(|f| add(&f.value)),
        ContainerFormat::Enum(variants, ..) => {
            for variant in variants.values() {
                match &variant.value {
                    VariantFormat::NewType(format) => add(format.as_ref()),
                    VariantFormat::Struct(fields) => fields.iter().for_each(|f| add(&f.value)),
                    VariantFormat::Tuple(formats) => formats.iter().for_each(&mut add),
                    VariantFormat::Unit | VariantFormat::Variable(_) => {}
                }
            }
        }
    }
    names
}

fn collect(format: &Format, names: &mut BTreeSet<String>) {
    match format {
        Format::TypeName(name) => {
            names.insert(name.name.clone());
        }
        Format::Option(inner) | Format::Seq(inner) => collect(inner, names),
        _ => {}
    }
}

fn module(name: &str, container: &ContainerFormat, shown: bool, sent: bool) -> String {
    let mut exposed = vec![match container {
        ContainerFormat::Enum(..) => format!("{name}(..)"),
        _ => name.to_owned(),
    }];
    exposed.extend(shown.then(|| "decoder".into()));
    exposed.extend(sent.then(|| "encode".into()));
    let mut out = format!("module Core.{name} exposing ({})\n\n", exposed.join(", "));
    out.push_str("-- Generated from the Rust core by `just build-web-core`.\n\n");
    for used in uses(container) {
        writeln!(out, "import Core.{used}").unwrap();
    }
    if shown {
        out.push_str("import Json.Decode as Decode exposing (Decoder)\n");
    }
    if sent {
        out.push_str("import Json.Encode as Encode\n");
    }
    out.push_str("\n\n");
    match container {
        ContainerFormat::Struct(fields, _) => record(&mut out, name, fields, shown, sent),
        ContainerFormat::Enum(variants, ..) => {
            let variants: Vec<_> = variants.values().collect();
            union(&mut out, name, &variants, shown, sent);
        }
        other => panic!("{name}: no Elm shape for {other:?}"),
    }
    out
}

fn record(out: &mut String, name: &str, fields: &[Named<Format>], shown: bool, sent: bool) {
    writeln!(out, "type alias {name} =\n    {}", record_type(fields)).unwrap();
    if shown {
        writeln!(
            out,
            "\n\ndecoder : Decoder {name}\ndecoder =\n    {}",
            record_decoder(fields)
        )
        .unwrap();
    }
    if sent {
        writeln!(
            out,
            "\n\nencode : {name} -> Encode.Value\nencode value =\n    {}",
            record_encoder(fields)
        )
        .unwrap();
    }
}

fn union(
    out: &mut String,
    name: &str,
    variants: &[&Named<VariantFormat>],
    shown: bool,
    sent: bool,
) {
    let tag = |variant: &str| {
        if SNAKE_CASE.contains(&name) {
            snake(variant)
        } else {
            variant.to_owned()
        }
    };
    let constructors: Vec<String> = variants
        .iter()
        .map(|v| match &v.value {
            VariantFormat::Unit => v.name.clone(),
            VariantFormat::NewType(format) => format!("{} {}", v.name, argument(&elm_type(format))),
            VariantFormat::Struct(fields) => format!("{} {}", v.name, record_type(fields)),
            other => panic!("{name}.{}: no Elm shape for {other:?}", v.name),
        })
        .collect();
    writeln!(out, "type {name}\n    = {}", constructors.join("\n    | ")).unwrap();
    if shown {
        let units: Vec<String> = variants
            .iter()
            .filter(|v| matches!(v.value, VariantFormat::Unit))
            .map(|v| format!("( \"{}\", {} )", tag(&v.name), v.name))
            .collect();
        let mut options: Vec<String> = variants
            .iter()
            .filter_map(|v| {
                let payload = match &v.value {
                    VariantFormat::NewType(format) => decode(format),
                    VariantFormat::Struct(fields) => record_decoder(fields),
                    _ => return None,
                };
                Some(format!(
                    "Decode.field \"{}\" (Decode.map {} ({payload}))",
                    tag(&v.name),
                    v.name
                ))
            })
            .collect();
        if !units.is_empty() {
            options.push(format!(
                "Decode.string |> Decode.andThen (\\tag -> List.filter (Tuple.first >> (==) tag) [ {} ] \
                 |> List.head |> Maybe.map (Tuple.second >> Decode.succeed) \
                 |> Maybe.withDefault (Decode.fail (\"Unknown {name}: \" ++ tag)))",
                units.join(", ")
            ));
        }
        writeln!(
            out,
            "\n\ndecoder : Decoder {name}\ndecoder =\n    Decode.oneOf\n        [ {}\n        ]",
            options.join("\n        , ")
        )
        .unwrap();
    }
    if sent {
        writeln!(
            out,
            "\n\nencode : {name} -> Encode.Value\nencode value =\n    case value of"
        )
        .unwrap();
        let branches: Vec<String> = variants
            .iter()
            .map(|v| {
                let tag = tag(&v.name);
                let payload = match &v.value {
                    VariantFormat::NewType(format) => encode(format, "value_"),
                    VariantFormat::Struct(fields) => record_encoder(fields).replace("value.", "value_."),
                    _ => {
                        return format!("        {} ->\n            Encode.string \"{tag}\"\n", v.name);
                    }
                };
                format!(
                    "        {} value_ ->\n            Encode.object [ ( \"{tag}\", {payload} ) ]\n",
                    v.name
                )
            })
            .collect();
        out.push_str(&branches.join("\n"));
    }
}

fn record_type(fields: &[Named<Format>]) -> String {
    let fields: Vec<String> = fields
        .iter()
        .map(|f| format!("{} : {}", camel(&f.name), elm_type(&f.value)))
        .collect();
    format!("{{ {} }}", fields.join(", "))
}

fn record_decoder(fields: &[Named<Format>]) -> String {
    let names: Vec<String> = fields.iter().map(|f| camel(&f.name)).collect();
    let record: Vec<String> = names.iter().map(|n| format!("{n} = {n}_")).collect();
    let arguments: Vec<String> = names.iter().map(|n| format!("{n}_")).collect();
    let mut out = format!(
        "Decode.succeed (\\{} -> {{ {} }})",
        arguments.join(" "),
        record.join(", ")
    );
    for field in fields {
        write!(
            out,
            "\n        |> Decode.map2 (|>) (Decode.field \"{}\" ({}))",
            field.name,
            decode(&field.value)
        )
        .unwrap();
    }
    out
}

fn record_encoder(fields: &[Named<Format>]) -> String {
    let fields: Vec<String> = fields
        .iter()
        .map(|f| {
            let value = format!("value.{}", camel(&f.name));
            format!("( \"{}\", {} )", f.name, encode(&f.value, &value))
        })
        .collect();
    format!("Encode.object [ {} ]", fields.join(", "))
}

fn elm_type(format: &Format) -> String {
    match format {
        Format::Bool => "Bool".into(),
        Format::U8 | Format::U16 | Format::U32 | Format::I32 => "Int".into(),
        Format::F32 | Format::F64 => "Float".into(),
        Format::Str => "String".into(),
        Format::TypeName(name) => format!("Core.{0}.{0}", name.name),
        Format::Option(inner) => format!("Maybe {}", argument(&elm_type(inner))),
        Format::Seq(inner) => format!("List {}", argument(&elm_type(inner))),
        other => panic!("no Elm type for {other:?}"),
    }
}

fn decode(format: &Format) -> String {
    match format {
        Format::Bool => "Decode.bool".into(),
        Format::U8 | Format::U16 | Format::U32 | Format::I32 => "Decode.int".into(),
        Format::F32 | Format::F64 => "Decode.float".into(),
        Format::Str => "Decode.string".into(),
        Format::TypeName(name) => format!("Core.{}.decoder", name.name),
        Format::Option(inner) => format!("Decode.nullable {}", argument(&decode(inner))),
        Format::Seq(inner) => format!("Decode.list {}", argument(&decode(inner))),
        other => panic!("no Elm decoder for {other:?}"),
    }
}

fn encoder(format: &Format) -> String {
    match format {
        Format::Bool => "Encode.bool".into(),
        Format::U8 | Format::U16 | Format::U32 | Format::I32 => "Encode.int".into(),
        Format::F32 | Format::F64 => "Encode.float".into(),
        Format::Str => "Encode.string".into(),
        Format::TypeName(name) => format!("Core.{}.encode", name.name),
        Format::Option(inner) => {
            format!(
                "(Maybe.map {} >> Maybe.withDefault Encode.null)",
                encoder(inner)
            )
        }
        Format::Seq(inner) => format!("Encode.list {}", argument(&encoder(inner))),
        other => panic!("no Elm encoder for {other:?}"),
    }
}

fn encode(format: &Format, value: &str) -> String {
    format!("{} {value}", encoder(format))
}

fn argument(text: &str) -> String {
    if text.contains(' ') && !text.starts_with(['(', '{']) {
        format!("({text})")
    } else {
        text.to_owned()
    }
}

fn camel(name: &str) -> String {
    let mut parts = name.split('_');
    let first = parts.next().unwrap_or_default().to_owned();
    parts.fold(first, |out, part| {
        let (head, tail) = part.split_at(1);
        out + &head.to_uppercase() + tail
    })
}

fn snake(name: &str) -> String {
    let mut out = String::new();
    for c in name.chars() {
        if c.is_uppercase() && !out.is_empty() {
            out.push('_');
        }
        out.extend(c.to_lowercase());
    }
    out
}
