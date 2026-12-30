use crate::{
    api::{Api, ApiError, Cmd, Reply},
    cache::Cache,
    chat::ChatAvailability,
    date::{LocalDate, Month},
    model::*,
    nutrition::{Nutrient, Totals},
};

/// Months the calendar loads at once.
pub const CALENDAR_CHUNK: i32 = 6;

macro_rules! resources {
    ($($field:ident / $variant:ident: $key:ty => $value:ty, |$api:ident, $k:ident, $done:ident| $request:expr;)+) => {
        #[derive(Debug, Default)]
        pub struct Store {
            $(pub $field: Cache<$key, $value>,)+
            /// For the diary to point out, once.
            pub just_saved: Option<(LogId, LocalDate)>,
        }

        #[derive(Clone, Debug)]
        pub enum StoreEvent {
            $($variant($key, u64, Reply<$value>),)+
        }

        impl Store {
            $(pub fn $field(&mut self, api: &Api, key: $key) -> Option<Cmd<StoreEvent>> {
                let ticket = self.$field.begin(&key)?;
                let $api = api;
                let $k = key.clone();
                let $done = move |reply| StoreEvent::$variant(key, ticket, reply);
                Some($request)
            })+

            /// Returns the error of a request that still mattered.
            pub fn settle(&mut self, event: StoreEvent) -> Option<ApiError> {
                match event {
                    $(StoreEvent::$variant(key, ticket, reply) => {
                        let error = reply.as_ref().err().cloned();
                        if self.$field.settle(&key, ticket, reply) { error } else { None }
                    })+
                }
            }

            pub fn clear_failed(&mut self) {
                $(self.$field.clear_failed();)+
            }

            pub fn refresh_all(&mut self) {
                $(self.$field.invalidate(|_| true);)+
            }
        }
    };
}

resources! {
    days / Day: LocalDate => Vec<FoodLog>, |api, k, done| api.logs(k, move |r| done(r.map(|i| i.items.into_iter().filter(|l| l.log_date == k).collect())));
    goals / Goal: LocalDate => Goal, |api, k, done| api.goal(k, done);
    latest / Latest: LocalDate => Vec<LatestSlot>, |api, k, done| api.latest_slots(k, move |r| done(r.map(|s| s.slots)));
    prefs / Prefs: () => DiaryPrefs, |api, _k, done| api.diary_prefs(done);
    calendar / Calendar: Month => Vec<DaySummary>, |api, k, done| api.summaries(k.first(), k.shift(CALENDAR_CHUNK - 1).last(), move |r| done(r.map(|s| s.days)));
    details / Details: LocalDate => Details, |api, k, done| api.details(k, done);
    logs / Log: LogId => FoodLog, |api, k, done| api.log(k, done);
    recents / Recents: (LocalDate, Option<MealSlot>) => Vec<RecentItem>, |api, k, done| {
        let done = move |r: Reply<Items<RecentItem>>| done(r.map(|i| i.items.into_iter().take(10).collect()));
        match k.1 {
            Some(slot) => api.recent_items_in(k.0.add_days(-30), k.0, slot, done),
            None => api.recent_items(k.0.add_days(-30), k.0, done),
        }
    };
    foods / Food: ProductId => Product, |api, k, done| api.food(k, done);
    custom_foods / CustomFoods: () => Vec<Product>, |api, _k, done| api.custom_foods(move |r| done(r.map(|i| i.items)));
    meals / Meals: () => Vec<Meal>, |api, _k, done| api.meals(move |r| done(r.map(|i| i.items)));
    meal / Meal: MealId => Meal, |api, k, done| api.meal(k, done);
    units / Units: () => Vec<Unit>, |api, _k, done| api.units(move |r| done(r.map(|i| i.items)));
    nutrients / Nutrients: () => Vec<NutrientDef>, |api, _k, done| api.nutrients(move |r| done(r.map(|i| i.items)));
    api_keys / ApiKeys: () => Vec<ApiKey>, |api, _k, done| api.api_keys(move |r| done(r.map(|i| i.items)));
    users / Users: () => Vec<User>, |api, _k, done| api.users(move |r| done(r.map(|u| u.users)));
    user / User: UserId => User, |api, k, done| api.user(k, done);
    chat / Chat: () => ChatAvailability, |api, _k, done| api.chat_status(done);
}

impl Store {
    /// `rereads_days` reads a day again after a change to it, as the iOS app always has.
    pub fn log_saved(&mut self, log: &FoodLog, rereads_days: bool) {
        for date in self.days.keys().copied().collect::<Vec<_>>() {
            if date == log.log_date {
                self.days.patch(&date, |logs| {
                    match logs.iter_mut().find(|l| l.id == log.id) {
                        Some(existing) => *existing = log.clone(),
                        None => logs.push(log.clone()),
                    }
                });
            } else {
                self.days
                    .patch(&date, |logs| logs.retain(|l| l.id != log.id));
            }
        }
        self.logs.put(&log.id, log.clone());
        self.just_saved = Some((log.id.clone(), log.log_date));
        self.day_changed(log.log_date, rereads_days);
    }

    pub fn log_deleted(&mut self, id: &LogId, date: LocalDate, rereads_days: bool) {
        self.days.patch(&date, |logs| logs.retain(|l| l.id != *id));
        self.logs.remove(id);
        self.day_changed(date, rereads_days);
    }

    fn day_changed(&mut self, date: LocalDate, rereads_days: bool) {
        self.latest.invalidate(|_| true);
        self.recents.invalidate(|_| true);
        self.details.invalidate(|d| *d == date);
        let logs = self.days.get(&date).map(|logs| {
            (
                logs.is_empty(),
                Totals::of(logs.iter().map(|l| l.nutrients.as_slice())),
            )
        });
        for chunk in self
            .calendar
            .keys()
            .copied()
            .filter(|m| chunk_holds(*m, date))
            .collect::<Vec<_>>()
        {
            match logs {
                Some((empty, totals)) => self.calendar.patch(&chunk, |days| {
                    days.retain(|d| d.date != date);
                    if !empty {
                        days.push(DaySummary {
                            date,
                            energy_kcal: totals.kcal,
                            protein_g: totals.protein,
                            carbs_g: totals.carbs,
                            fat_g: totals.fat,
                        });
                    }
                }),
                None => self.calendar.invalidate(|m| *m == chunk),
            }
        }
        if rereads_days {
            self.days.invalidate(|d| *d == date);
        }
    }

    pub fn goal_saved(&mut self, goal: Goal) {
        self.goals.invalidate(|_| true);
        self.goals.put(&goal.requested_date.clone(), goal);
    }

    pub fn food_changed(&mut self, id: &ProductId) {
        self.foods.invalidate(|k| k == id);
        self.custom_foods.invalidate(|_| true);
        self.recents.invalidate(|_| true);
        self.meals.invalidate(|_| true);
        self.meal.invalidate(|_| true);
    }

    pub fn food_deleted(&mut self, id: &ProductId) {
        self.food_changed(id);
        self.foods.remove(id);
        self.custom_foods
            .patch(&(), |foods| foods.retain(|f| f.id != *id));
    }

    pub fn meal_saved(&mut self, meal: &Meal) {
        self.meals.patch(&(), |meals| {
            match meals.iter_mut().find(|m| m.id == meal.id) {
                Some(existing) => *existing = meal.clone(),
                None => meals.push(meal.clone()),
            }
        });
        self.meal.put(&meal.id, meal.clone());
        self.recents.invalidate(|_| true);
    }

    pub fn meal_deleted(&mut self, id: &MealId) {
        self.meals.patch(&(), |meals| meals.retain(|m| m.id != *id));
        self.meal.remove(id);
        self.recents.invalidate(|_| true);
    }
}

pub fn chunk_holds(first: Month, date: LocalDate) -> bool {
    (first.first()..=first.shift(CALENDAR_CHUNK - 1).last()).contains(&date)
}

pub fn nutrient_unit(defs: &Cache<(), Vec<NutrientDef>>, code: &str) -> String {
    let known = defs
        .get(&())
        .and_then(|defs| defs.iter().find(|d| d.code == code))
        .map(|d| d.unit.clone());
    known.unwrap_or_else(|| code.rsplit('_').next().unwrap_or_default().to_lowercase())
}

pub fn per_100g(product: &Product) -> Vec<Nutrient> {
    product
        .nutrients
        .iter()
        .map(|n| Nutrient {
            code: n.code.clone(),
            amount: n.amount_per_100g.clone(),
            unit: n.unit.clone(),
        })
        .collect()
}
