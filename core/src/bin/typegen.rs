//! Writes the Swift types a shell needs. `cargo run --features facet_typegen --bin typegen -- OUT`
use calco_core::CalCo;
use crux_core::type_generation::facet::{Config, TypeRegistry};

fn main() {
    let out = std::env::args().nth(1).expect("the output folder");
    let mut registry = TypeRegistry::new();
    registry.register_app::<CalCo>().expect("registered types");
    let config = Config::builder("CalCoCore", &out).build();
    let types = registry.build().expect("types");
    types.swift(&config).expect("Swift types");
}
