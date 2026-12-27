use std::collections::{HashMap, HashSet};
use std::str::FromStr;

use chrono::NaiveDate;
use schemars::JsonSchema;
use schemars::generate::SchemaSettings;
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use uuid::Uuid;

use super::{
    ChatReply, ChatRequest, DiaryError, DiaryReader, FoodSource, PendingCard, PortionNutrient,
    PortionPreview, Proposal, ProposedFood, ProposedItem, ProposedLog, ToolSpec,
};
use crate::assistant::app::{
    AssistantError, FoodCandidate, FoodDraftAcceptancePort, FoodLookupService, LookupError,
    ModelUsage,
};
use crate::assistant::domain::food_lookup::LookupQuery;
use crate::assistant::domain::{
    DraftNutrient, DraftServing, DraftValidationError, FoodDraft, FoodDraftBuilder,
};
use crate::catalog::domain::calculation::Quantity;
use crate::catalog::domain::nutrient_codes::{
    CARBS_G, ENERGY_KCAL, FAT_G, FIBER_G, PROTEIN_G, SUMMARY_NUTRIENT_CODES,
};
use crate::catalog::domain::{ProductId, UnitCode};
use crate::journal::food_log::domain::{FoodLogItemRef, MealSlot};
use crate::journal::meal::domain::MealId;
use crate::shared::amount::Amount;

pub const MAX_CARD_FOODS: usize = 5;
pub const MAX_CARD_LOGS: usize = 20;
const MAX_WEB_SEARCHES: usize = 3;
const MAX_QUERY_CHARS: usize = 100;
const MAX_MESSAGE_CHARS: usize = 1_000;
const MAX_DAYS_FROM_TODAY: i64 = 366;
const SERVING_UNIT: &str = "serving";

// Unknown fields are refused so a misplaced row comes back as an error instead
// of silently missing from the card.
#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct SearchFoodsArgs {
    /// Food or saved meal name, such as "roti".
    query: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct GetFoodArgs {
    food_id: Uuid,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct ListLogsArgs {
    date: NaiveDate,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct ListRecentItemsArgs {
    /// Limit to one meal.
    meal_slot: Option<MealSlotArg>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct FindFoodOnlineArgs {
    /// Product name only, without amounts or personal details.
    name: String,
    brand: Option<String>,
}

#[derive(Clone, Copy, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum MealSlotArg {
    Breakfast,
    Lunch,
    Dinner,
    Snack,
    LateNightSnack,
}

impl From<MealSlotArg> for MealSlot {
    fn from(value: MealSlotArg) -> Self {
        match value {
            MealSlotArg::Breakfast => Self::Breakfast,
            MealSlotArg::Lunch => Self::Lunch,
            MealSlotArg::Dinner => Self::Dinner,
            MealSlotArg::Snack => Self::Snack,
            MealSlotArg::LateNightSnack => Self::LateNightSnack,
        }
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct ProposeChangesArgs {
    /// Short message shown above the card.
    message: String,
    /// Foods to add to the catalog, or an empty list.
    new_foods: Vec<NewFoodArg>,
    /// Every diary row to add, or an empty list. A new food is only logged if it has a row here.
    logs: Vec<LogArg>,
}

/// Give either `use_id`, or `name`, `per_100g` and `numbers_from`.
#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct NewFoodArg {
    /// An ID you choose, such as "bar". Logs use it as `new_food_id`.
    id: String,
    /// ID of a web match or of a food on the pending card. Its name and numbers are used as they are.
    use_id: Option<String>,
    name: Option<String>,
    brand: Option<String>,
    per_100g: Option<NutritionArg>,
    /// Grams in one serving, if known.
    serving_grams: Option<Amount>,
    numbers_from: Option<NumbersFromArg>,
}

#[derive(Clone, Copy, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum NumbersFromArg {
    /// The user stated them.
    User,
    /// You estimated any of them.
    Estimate,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct NutritionArg {
    kcal: Amount,
    protein_g: Amount,
    carbs_g: Amount,
    fat_g: Amount,
    fiber_g: Option<Amount>,
}

/// Give exactly one of `food_id`, `meal_id`, `new_food_id` and `one_off`.
#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct LogArg {
    /// Existing food.
    food_id: Option<Uuid>,
    /// Existing saved meal.
    meal_id: Option<Uuid>,
    /// `id` of an entry in `new_foods`.
    new_food_id: Option<String>,
    /// Estimated food that isn't added to the catalog.
    one_off: Option<OneOffArg>,
    quantity: Amount,
    /// "g", or a unit the food allows. A new food allows "g", and "serving" if it has serving grams.
    unit: String,
    /// The meal they named, or the likeliest one for the time of day.
    meal_slot: MealSlotArg,
    /// Defaults to today.
    log_date: Option<NaiveDate>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct OneOffArg {
    name: String,
    brand: Option<String>,
    /// Totals for the whole quantity, not per 100 g.
    total: NutritionArg,
}

pub(super) fn tool_specs(has_lookup: bool) -> Vec<ToolSpec> {
    let mut specs = vec![
        spec::<SearchFoodsArgs>(
            "search_foods",
            "Search the user's foods, the food catalog and saved meals by name. Shows the last portion used.",
        ),
        spec::<GetFoodArgs>(
            "get_food",
            "Read a food's nutrition per 100 g, allowed units and serving weights.",
        ),
        spec::<ListLogsArgs>("list_logs", "List what the user logged on one date."),
        spec::<ListRecentItemsArgs>(
            "list_recent_items",
            "List what the user logged most in the last 30 days, with the portion last used.",
        ),
    ];
    if has_lookup {
        specs.push(spec::<FindFoodOnlineArgs>(
            "find_food_online",
            "Look up a packaged or branded food's nutrition label on the web. Slow and limited, so search_foods first.",
        ));
    }
    specs.push(spec::<ProposeChangesArgs>(
        "propose_changes",
        "Show the user a card of changes to review and save. Ends your turn.",
    ));
    specs
}

fn spec<T: JsonSchema>(name: &'static str, description: &'static str) -> ToolSpec {
    // Several OpenAI-compatible providers ignore or reject `$ref`.
    let settings = SchemaSettings::draft2020_12().with(|settings| {
        settings.inline_subschemas = true;
        settings.meta_schema = None;
    });
    ToolSpec {
        name,
        description,
        parameters: settings.into_generator().into_root_schema_for::<T>().into(),
    }
}

pub(super) enum ToolOutcome {
    Data(Value),
    /// Shown to the model so it can correct itself.
    Error(String),
    Proposed(Proposal),
}

/// `Err(Ok(reason))` goes back to the model; `Err(Err(error))` ends the turn.
type ToolResult<T> = Result<T, Result<String, AssistantError>>;

fn refuse<T>(reason: impl Into<String>) -> ToolResult<T> {
    Err(Ok(reason.into()))
}

impl From<DiaryError> for Result<String, AssistantError> {
    fn from(error: DiaryError) -> Self {
        match error {
            DiaryError::Rejected(reason) => Ok(reason),
            DiaryError::Internal => Err(AssistantError::Internal),
        }
    }
}

pub(super) struct TurnTools<'a> {
    request: &'a ChatRequest,
    diary: &'a dyn DiaryReader,
    acceptance: &'a dyn FoodDraftAcceptancePort,
    lookup: Option<&'a FoodLookupService>,
    web_matches: Vec<FoodCandidate>,
    web_searches: Vec<String>,
    lookup_usage: ModelUsage,
}

impl<'a> TurnTools<'a> {
    pub(super) fn new(
        request: &'a ChatRequest,
        diary: &'a dyn DiaryReader,
        acceptance: &'a dyn FoodDraftAcceptancePort,
        lookup: Option<&'a FoodLookupService>,
    ) -> Self {
        Self {
            request,
            diary,
            acceptance,
            lookup,
            web_matches: Vec::new(),
            web_searches: Vec::new(),
            lookup_usage: ModelUsage {
                input_tokens: None,
                output_tokens: None,
            },
        }
    }

    pub(super) fn lookup_usage(&self) -> ModelUsage {
        self.lookup_usage
    }

    pub(super) fn finish(
        self,
        message: String,
        card: Option<PendingCard>,
        usage: ModelUsage,
    ) -> ChatReply {
        ChatReply {
            message: message.trim().chars().take(MAX_MESSAGE_CHARS).collect(),
            card,
            web_searches: self.web_searches,
            usage: usage.plus(Some(self.lookup_usage)),
        }
    }

    pub(super) async fn run(
        &mut self,
        name: &str,
        arguments: Result<Value, String>,
    ) -> Result<ToolOutcome, AssistantError> {
        let result = match arguments {
            Err(reason) => refuse(reason),
            Ok(arguments) => self.dispatch(name, arguments).await,
        };
        match result {
            Ok(outcome) => Ok(outcome),
            Err(Ok(reason)) => Ok(ToolOutcome::Error(reason)),
            Err(Err(error)) => Err(error),
        }
    }

    async fn dispatch(&mut self, name: &str, arguments: Value) -> ToolResult<ToolOutcome> {
        let user_id = self.request.user_id;
        let data = match name {
            "search_foods" => {
                let args: SearchFoodsArgs = parse(arguments)?;
                if args.query.trim().is_empty() || args.query.chars().count() > MAX_QUERY_CHARS {
                    return refuse("query must have 1 to 100 characters");
                }
                json!(self.diary.search(user_id, &args.query).await?)
            }
            "get_food" => {
                let args: GetFoodArgs = parse(arguments)?;
                json!(self.diary.food(user_id, args.food_id).await?)
            }
            "list_logs" => {
                let args: ListLogsArgs = parse(arguments)?;
                json!(self.diary.logs(user_id, args.date).await?)
            }
            "list_recent_items" => {
                let args: ListRecentItemsArgs = parse(arguments)?;
                json!(
                    self.diary
                        .recent(user_id, self.request.today, args.meal_slot.map(Into::into))
                        .await?
                )
            }
            "find_food_online" => self.find_food_online(parse(arguments)?).await?,
            "propose_changes" => {
                return self
                    .propose(parse(arguments)?)
                    .await
                    .map(ToolOutcome::Proposed);
            }
            _ => return refuse("unknown tool"),
        };
        Ok(ToolOutcome::Data(data))
    }

    async fn find_food_online(&mut self, args: FindFoodOnlineArgs) -> ToolResult<Value> {
        let Some(lookup) = self.lookup else {
            return refuse("unknown tool");
        };
        if self.web_searches.len() >= MAX_WEB_SEARCHES {
            return refuse("no web searches left for this message");
        }
        let query = LookupQuery::new(&args.name, args.brand.as_deref(), self.request.country)
            .map_err(|error| Ok(error.to_string()))?;
        self.web_searches.push(query.search_text());
        let result = match lookup.lookup(&query).await {
            Ok(result) => result,
            Err(LookupError::DailyLimitReached) => {
                self.web_searches.pop();
                return refuse("today's web searches are used up");
            }
            Err(LookupError::Assistant(AssistantError::Internal)) => {
                return Err(Err(AssistantError::Internal));
            }
            Err(_) => return refuse("web search is unavailable right now"),
        };
        self.lookup_usage = self.lookup_usage.plus(Some(result.usage));
        // Page text stops here: the model sees numbers and warning codes, never
        // a page's words, link or product name.
        let matches: Vec<Value> = result
            .candidates
            .into_iter()
            .map(|candidate| {
                self.web_matches.push(candidate);
                let candidate = &self.web_matches[self.web_matches.len() - 1];
                json!({
                    "id": format!("web_{}", self.web_matches.len()),
                    "per_100g": macros(&candidate.draft),
                    "serving_grams": candidate.evidence.serving_grams,
                    "warnings": candidate
                        .evidence
                        .warnings
                        .iter()
                        .map(|warning| warning.as_str())
                        .collect::<Vec<_>>(),
                })
            })
            .collect();
        Ok(json!({ "matches": matches }))
    }

    async fn propose(&self, args: ProposeChangesArgs) -> ToolResult<Proposal> {
        if args.message.trim().is_empty() {
            return refuse("message must not be empty");
        }
        if args.new_foods.is_empty() && args.logs.is_empty() {
            return refuse("propose at least one change, or reply with text instead");
        }
        if args.new_foods.len() > MAX_CARD_FOODS || args.logs.len() > MAX_CARD_LOGS {
            return refuse(format!(
                "at most {MAX_CARD_FOODS} new foods and {MAX_CARD_LOGS} logs fit on a card"
            ));
        }

        let mut foods = Vec::with_capacity(args.new_foods.len());
        let mut food_indexes = HashMap::new();
        for (index, food) in args.new_foods.into_iter().enumerate() {
            let alias = food.id.trim().to_owned();
            if alias.is_empty() || food_indexes.insert(alias, index).is_some() {
                return refuse("each new food needs its own id");
            }
            let (draft, source) = self
                .new_food(food)
                .await
                .map_err(|error| error.map(|reason| format!("new_foods[{index}]: {reason}")))?;
            foods.push(ProposedFood {
                id: format!("food_{}", index + 1),
                draft,
                source,
            });
        }

        let mut logs = Vec::with_capacity(args.logs.len());
        for (index, log) in args.logs.into_iter().enumerate() {
            logs.push(
                self.log(log, &foods, &food_indexes)
                    .await
                    .map_err(|error| error.map(|reason| format!("logs[{index}]: {reason}")))?,
            );
        }
        Ok(Proposal {
            message: args.message,
            card: PendingCard { foods, logs },
        })
    }

    async fn new_food(&self, food: NewFoodArg) -> ToolResult<(FoodDraft, FoodSource)> {
        if let Some(id) = food.use_id.as_deref() {
            return self.known_food(id);
        }
        let (Some(name), Some(nutrition), Some(numbers_from)) =
            (food.name, food.per_100g, food.numbers_from)
        else {
            return refuse("give use_id, or name, per_100g and numbers_from");
        };
        let draft = build_draft(name, food.brand, nutrition, food.serving_grams)
            .map_err(|_| Ok("the name or a number is out of range".to_owned()))?;
        self.accept(&draft).await?;
        let source = match numbers_from {
            NumbersFromArg::User => FoodSource::User,
            NumbersFromArg::Estimate => FoodSource::Estimate,
        };
        Ok((draft, source))
    }

    fn known_food(&self, id: &str) -> ToolResult<(FoodDraft, FoodSource)> {
        let web_match = id
            .strip_prefix("web_")
            .and_then(|number| usize::from_str(number).ok())
            .and_then(|number| self.web_matches.get(number.checked_sub(1)?));
        if let Some(found) = web_match {
            return Ok((
                found.draft.clone(),
                FoodSource::Web(Box::new(found.evidence.clone())),
            ));
        }
        self.request
            .card
            .iter()
            .flat_map(|card| &card.foods)
            .find(|food| food.id == id)
            .map(|food| (food.draft.clone(), food.source.clone()))
            .ok_or_else(|| Ok("use_id is not a web match or a food on the card".to_owned()))
    }

    async fn accept(&self, draft: &FoodDraft) -> ToolResult<()> {
        match self.acceptance.validate_draft(draft).await {
            Ok(()) => Ok(()),
            Err(AssistantError::InvalidModelResponse) => {
                refuse("CalCo would not accept this food's numbers")
            }
            Err(error) => Err(Err(error)),
        }
    }

    async fn log(
        &self,
        log: LogArg,
        foods: &[ProposedFood],
        food_indexes: &HashMap<String, usize>,
    ) -> ToolResult<ProposedLog> {
        let log_date = log.log_date.unwrap_or(self.request.today);
        if (log_date - self.request.today).num_days().abs() > MAX_DAYS_FROM_TODAY {
            return refuse("log_date must be within a year of today");
        }
        let unit = log.unit.trim().to_owned();
        let quantity = Quantity::new(log.quantity, UnitCode(unit.clone()))
            .map_err(|error| Ok(error.to_string()))?;
        let user_id = self.request.user_id;

        let (item, preview) = match (log.food_id, log.meal_id, log.new_food_id, log.one_off) {
            (Some(id), None, None, None) => {
                let item = FoodLogItemRef::Product(ProductId(id));
                let preview = self
                    .diary
                    .preview(user_id, log_date, item.clone(), quantity)
                    .await?;
                (ProposedItem::Existing(item), preview)
            }
            (None, Some(id), None, None) => {
                let item = FoodLogItemRef::Meal(MealId(id));
                let preview = self
                    .diary
                    .preview(user_id, log_date, item.clone(), quantity)
                    .await?;
                (ProposedItem::Existing(item), preview)
            }
            (None, None, Some(alias), None) => {
                let Some(food) = food_indexes
                    .get(alias.trim())
                    .and_then(|index| foods.get(*index))
                else {
                    return refuse("new_food_id does not match an id in new_foods");
                };
                let preview = new_food_portion(&food.draft, log.quantity, &unit)?;
                (ProposedItem::NewFood(food.id.clone()), preview)
            }
            (None, None, None, Some(one_off)) => {
                let portion = PortionPreview {
                    name: one_off.name,
                    brand: one_off.brand,
                    nutrients: one_off
                        .total
                        .by_code()
                        .map(|(code, amount)| PortionNutrient {
                            code: code.to_owned(),
                            amount,
                            unit: macro_unit(code).to_owned(),
                        })
                        .collect(),
                };
                let preview = self
                    .diary
                    .preview_one_off(user_id, log_date, portion, quantity)
                    .await?;
                (ProposedItem::OneOff, preview)
            }
            _ => return refuse("give exactly one of food_id, meal_id, new_food_id and one_off"),
        };
        Ok(ProposedLog {
            log_date,
            meal_slot: Some(log.meal_slot.into()),
            item,
            name: preview.name,
            brand: preview.brand,
            quantity: log.quantity,
            unit,
            nutrients: preview.nutrients,
        })
    }
}

fn parse<T: DeserializeOwned>(arguments: Value) -> ToolResult<T> {
    serde_json::from_value(arguments).map_err(|error| Ok(format!("invalid arguments: {error}")))
}

impl NutritionArg {
    fn by_code(&self) -> impl Iterator<Item = (&'static str, Amount)> + use<> {
        [
            (ENERGY_KCAL, Some(self.kcal)),
            (PROTEIN_G, Some(self.protein_g)),
            (CARBS_G, Some(self.carbs_g)),
            (FAT_G, Some(self.fat_g)),
            (FIBER_G, self.fiber_g),
        ]
        .into_iter()
        .filter_map(|(code, amount)| Some((code, amount?)))
    }
}

fn macro_unit(code: &str) -> &'static str {
    if code == ENERGY_KCAL { "kcal" } else { "g" }
}

fn build_draft(
    name: String,
    brand: Option<String>,
    nutrition: NutritionArg,
    serving_grams: Option<Amount>,
) -> Result<FoodDraft, DraftValidationError> {
    let nutrients = nutrition
        .by_code()
        .map(|(code, amount)| DraftNutrient::new(code.to_owned(), amount))
        .collect::<Result<Vec<_>, _>>()?;
    let mut draft = FoodDraftBuilder::new(name)
        .optional_brand(brand.filter(|brand| !brand.trim().is_empty()))
        .nutrients(nutrients);
    if let Some(grams) = serving_grams {
        draft = draft
            .servings([DraftServing::new(SERVING_UNIT.to_owned(), grams)?])
            .default_quantity(Amount::ONE, SERVING_UNIT);
    }
    draft.build()
}

fn new_food_portion(draft: &FoodDraft, quantity: Amount, unit: &str) -> ToolResult<PortionPreview> {
    let grams = if unit == "g" {
        quantity
    } else {
        match draft.servings().iter().find(|value| value.unit() == unit) {
            Some(serving) => quantity * serving.grams_per_unit(),
            None => return refuse("this new food can only be logged in g or its serving units"),
        }
    };
    let known: HashSet<&str> = SUMMARY_NUTRIENT_CODES.into();
    Ok(PortionPreview {
        name: draft.name().to_owned(),
        brand: draft.brand().map(str::to_owned),
        nutrients: draft
            .nutrients()
            .iter()
            .filter(|value| known.contains(value.code()))
            .map(|value| PortionNutrient {
                code: value.code().to_owned(),
                amount: (value.amount_per_100g() * grams / Amount::from_i64(100)).round_dp(3),
                unit: macro_unit(value.code()).to_owned(),
            })
            .collect(),
    })
}

fn macros(draft: &FoodDraft) -> Value {
    draft
        .nutrients()
        .iter()
        .filter(|value| SUMMARY_NUTRIENT_CODES.contains(&value.code()))
        .map(|value| (value.code().to_owned(), json!(value.amount_per_100g())))
        .collect::<serde_json::Map<_, _>>()
        .into()
}

pub(super) fn card_for_model(card: &PendingCard) -> Value {
    json!({
        "new_foods": card.foods.iter().map(|food| json!({
            "id": food.id,
            "name": food.draft.name(),
            "brand": food.draft.brand(),
            "per_100g": macros(&food.draft),
            "servings": food.draft.servings().iter().map(|serving| json!({
                "unit": serving.unit(),
                "grams": serving.grams_per_unit(),
            })).collect::<Vec<_>>(),
        })).collect::<Vec<_>>(),
        "logs": card.logs.iter().map(|log| {
            let (kind, id) = match &log.item {
                ProposedItem::Existing(FoodLogItemRef::Product(id)) => ("food_id", json!(id.0)),
                ProposedItem::Existing(FoodLogItemRef::Meal(id)) => ("meal_id", json!(id.0)),
                ProposedItem::NewFood(id) => ("new_food_id", json!(id)),
                ProposedItem::OneOff => ("one_off", json!(true)),
            };
            json!({
                kind: id,
                "name": log.name,
                "brand": log.brand,
                "log_date": log.log_date,
                "meal_slot": log.meal_slot.map(|slot| slot.as_str()),
                "quantity": log.quantity,
                "unit": log.unit,
                "total": log.nutrients.iter()
                    .filter(|value| SUMMARY_NUTRIENT_CODES.contains(&value.code.as_str()))
                    .map(|value| (value.code.clone(), json!(value.amount)))
                    .collect::<serde_json::Map<_, _>>(),
            })
        }).collect::<Vec<_>>(),
    })
}
