//! Reading a meal and its components from the store, shared by the meal page, its editor and the library.
use crate::{
    cache::Load,
    ctx::Ctx,
    model::{ItemRef, Meal},
    nutrition::{Quantity, is_mass_unit},
};

/// The server refuses a meal whose food was deleted, but its list still has it.
pub fn find<'a>(ctx: &'a Ctx, id: &String) -> (Load<'a, Meal>, bool) {
    match ctx.store.meal.load(id) {
        Load::Failed(error) if error.is_missing_components() => match ctx.store.meals.load(&()) {
            Load::Ready(meals) => (
                meals
                    .iter()
                    .find(|m| m.id == *id)
                    .map_or(Load::Failed(error), Load::Ready),
                true,
            ),
            Load::Failed(error) => (Load::Failed(error), true),
            Load::Loading => (Load::Loading, true),
        },
        load => (load, false),
    }
}

pub fn need(ctx: &mut Ctx, id: &str) {
    ctx.need_meal(id.to_owned());
    if matches!(ctx.store.meal.load(&id.to_owned()), Load::Failed(e) if e.is_missing_components()) {
        ctx.need_meals(());
    }
    let (load, _) = find(ctx, &id.to_owned());
    let foods: Vec<String> = match load {
        Load::Ready(meal) => meal
            .components
            .iter()
            .filter_map(|c| {
                if let ItemRef::Product(id) = &c.item {
                    Some(id.clone())
                } else {
                    None
                }
            })
            .collect(),
        _ => Vec::new(),
    };
    foods.into_iter().for_each(|food| ctx.need_food(food));
}

pub fn component_name(ctx: &Ctx, item: &ItemRef) -> String {
    match item {
        ItemRef::Product(id) => match ctx.store.foods.load(id) {
            Load::Ready(food) => food.name.clone(),
            Load::Loading => String::new(),
            Load::Failed(_) => ctx.t("MealUnknownFood"),
        },
        ItemRef::Meal(_) => ctx.t("TitleMeal"),
    }
}

pub fn usual_portion(meal: &Meal) -> Quantity {
    let total = meal
        .total_quantity
        .clone()
        .filter(|q| is_mass_unit(&q.unit));
    total.unwrap_or_else(|| Quantity::new("100", "g"))
}
