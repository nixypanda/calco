use std::collections::{BTreeMap, HashMap, HashSet};
use std::str::FromStr;
use std::time::Duration;

use chrono::NaiveDate;
use schemars::JsonSchema;
use schemars::generate::SchemaSettings;
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use uuid::Uuid;

use super::{
    ChatReply, ChatRequest, DiaryError, DiaryReader, FoodSource, PendingCard, PortionNutrient,
    PortionPreview, Proposal, ProposedFood, ProposedItem, ProposedLog, SavedFood, SavedFoodEdit,
    ToolSpec,
};
use crate::assistant::app::{
    AssistantError, FoodCandidate, FoodDraftAcceptancePort, FoodLookupService, FoodVocabulary,
    LookupError, ModelUsage,
};
use crate::assistant::domain::food_lookup::LookupQuery;
use crate::assistant::domain::{
    DraftNutrient, DraftServing, FoodDraft, FoodDraftBuilder, MAX_DRAFT_NAME_CHARS,
    maximum_nutrient,
};
use crate::catalog::domain::calculation::Quantity;
use crate::catalog::domain::limits::check_entered_quantity;
use crate::catalog::domain::nutrient_order::compare_nutrient_codes;
use crate::catalog::domain::{Barcode, ProductId, UnitCode};
use crate::journal::food_log::domain::{FoodLogItemRef, MealSlot};
use crate::journal::meal::domain::MealId;
use crate::shared::amount::{Amount, InvalidAmount};

pub const MAX_CARD_FOODS: usize = 10;
pub const MAX_CARD_LOGS: usize = 20;
pub const MAX_ASSUMPTIONS: usize = 6;
pub const MAX_ASSUMPTION_CHARS: usize = 300;
const MAX_WEB_SEARCHES: usize = 3;
const BARCODE_SEARCH_TIMEOUT: Duration = Duration::from_secs(60);
const MAX_QUERY_CHARS: usize = 100;
const MAX_MESSAGE_CHARS: usize = 1_000;
const MAX_DAYS_FROM_TODAY: i64 = 366;

type Nutrients = BTreeMap<String, Amount>;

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
struct FindByBarcodeArgs {
    /// Digits only.
    barcode: String,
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
    /// Foods to add, edit or change on the card. [] if none.
    foods: Vec<FoodArg>,
    /// Diary entries to add or change on the card. Everything they ate that isn't on the card yet
    /// needs an entry here, including one-offs and new foods. [] if none.
    logs: Vec<LogArg>,
    /// IDs of card rows to take off, such as "log_2". [] if none.
    remove: Vec<String>,
}

/// To change a food on the card, give its `id` and only the fields that change. To add one, give a
/// new `id` and at most one of `web_id`, `edit_food_id` and `copy_food_id` as the starting point,
/// plus the fields that differ from it. With no starting point, give `name`, `per_100g` and
/// `numbers_from`.
#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct FoodArg {
    /// ID of a food on the card, or a new one you choose, such as "bar". Logs refer to it.
    id: String,
    /// Add a web match, such as "web_1". Its numbers are filled in for you.
    web_id: Option<String>,
    /// Edit this saved food. Only for foods marked `yours`.
    edit_food_id: Option<Uuid>,
    /// Add the user's own copy of a saved food that isn't theirs.
    copy_food_id: Option<Uuid>,
    name: Option<String>,
    /// An empty string removes it.
    brand: Option<String>,
    /// Digits only. An empty string removes it.
    barcode: Option<String>,
    /// Replaces the whole list. Short lowercase words, such as "snack".
    categories: Option<Vec<String>>,
    /// Amounts per 100 g by nutrient code. Nutrients you leave out stay as they are.
    #[serde(default)]
    per_100g: Nutrients,
    /// Nutrient codes to take off the food.
    #[serde(default)]
    remove_nutrients: Vec<String>,
    /// Replaces the whole list.
    servings: Option<Vec<ServingArg>>,
    /// Amount filled in when the food is logged. The unit is "g" or one of its servings.
    default_portion: Option<PortionArg>,
    numbers_from: Option<NumbersFromArg>,
    /// Anything you assumed, read with doubt or converted, one short sentence each.
    assumptions: Option<Vec<String>>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct ServingArg {
    unit: String,
    /// Grams in one of this unit.
    grams: Amount,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct PortionArg {
    quantity: Amount,
    unit: String,
}

#[derive(Clone, Copy, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum NumbersFromArg {
    /// The user stated them.
    User,
    /// You read them from a label in a photo.
    Photo,
    /// You estimated any of them.
    Estimate,
}

impl From<NumbersFromArg> for FoodSource {
    fn from(value: NumbersFromArg) -> Self {
        match value {
            NumbersFromArg::User => Self::User,
            NumbersFromArg::Photo => Self::Photo,
            NumbersFromArg::Estimate => Self::Estimate,
        }
    }
}

/// To change an entry on the card, give its `id` and only the fields that change. To add one, leave
/// `id` out and give `quantity`, `unit`, `meal_slot` and exactly one of `food_id`, `meal_id`,
/// `card_food` and `one_off`.
#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct LogArg {
    /// ID of an entry on the card, such as "log_1".
    id: Option<String>,
    /// Existing food.
    food_id: Option<Uuid>,
    /// Existing saved meal.
    meal_id: Option<Uuid>,
    /// `id` of a food in `foods` or on the card.
    card_food: Option<String>,
    /// Food that isn't added to the catalog.
    one_off: Option<OneOffArg>,
    /// One-off only: totals for the whole quantity by nutrient code, not per 100 g. When changing an
    /// entry, nutrients you leave out stay as they are, scaled to a new quantity.
    #[serde(default)]
    total: Nutrients,
    quantity: Option<Amount>,
    /// "g", or a unit the food allows. A one-off can use any unit, such as "bowl".
    unit: Option<String>,
    /// The meal they named, or the likeliest one for the time of day.
    meal_slot: Option<MealSlotArg>,
    /// Defaults to today.
    log_date: Option<NaiveDate>,
    /// Anything you assumed about the food or portion, one short sentence each.
    assumptions: Option<Vec<String>>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct OneOffArg {
    name: String,
    brand: Option<String>,
}

pub(super) fn tool_specs(has_lookup: bool) -> Vec<ToolSpec> {
    let mut specs = vec![
        spec::<SearchFoodsArgs>(
            "search_foods",
            "Search the user's foods, the food catalog and saved meals by name. Shows the last portion used.",
        ),
        spec::<GetFoodArgs>(
            "get_food",
            "Read everything about a food: all nutrients per 100 g, categories, servings, default portion, barcode and whether it is the user's own.",
        ),
        spec::<FindByBarcodeArgs>(
            "find_by_barcode",
            "Find the product with this barcode in CalCo, then Open Food Facts, then on the web.",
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
        "Put changes on the user's card to review and save. Card rows you don't mention stay as they are. Ends your turn.",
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

trait InRow<T> {
    fn in_row(self, row: impl FnOnce() -> String) -> ToolResult<T>;
}

impl<T> InRow<T> for ToolResult<T> {
    fn in_row(self, row: impl FnOnce() -> String) -> ToolResult<T> {
        self.map_err(|error| error.map(|reason| format!("{}: {reason}", row())))
    }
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
    nutrient_units: HashMap<String, String>,
    serving_units: HashSet<String>,
    required_nutrients: Vec<String>,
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
        vocabulary: &FoodVocabulary,
    ) -> Self {
        Self {
            request,
            diary,
            acceptance,
            lookup,
            nutrient_units: vocabulary.nutrient_units(),
            serving_units: vocabulary
                .serving_units
                .iter()
                .map(|unit| unit.code.clone())
                .collect(),
            required_nutrients: vocabulary.required_nutrient_codes.clone(),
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
                saved_food_for_model(&self.diary.food(user_id, args.food_id).await?)
            }
            "find_by_barcode" => self.find_by_barcode(parse(arguments)?).await?,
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

    async fn find_by_barcode(&mut self, args: FindByBarcodeArgs) -> ToolResult<Value> {
        let barcode = Barcode::new(&args.barcode).map_err(|error| Ok(error.to_string()))?;
        if let Some(food) = self
            .diary
            .food_by_barcode(self.request.user_id, &barcode)
            .await?
        {
            return Ok(json!({ "found_in": "calco", "food": saved_food_for_model(&food) }));
        }
        let not_found = json!({
            "found_in": null,
            "next": "Ask for a photo of the nutrition label. Put this barcode on the food you add from it.",
        });
        let Some(lookup) = self.lookup else {
            return Ok(not_found);
        };
        // A barcode can take two searches: one for the code, one for the name.
        if self.web_searches.len() + 2 > MAX_WEB_SEARCHES {
            return refuse("no web searches left for this message; ask for a photo of the label");
        }
        let searching =
            lookup.lookup_barcode(&barcode, self.request.country, &mut self.web_searches);
        let result = match tokio::time::timeout(BARCODE_SEARCH_TIMEOUT, searching).await {
            Ok(Ok(result)) => result,
            Ok(Err(LookupError::Assistant(AssistantError::Internal))) => {
                return Err(Err(AssistantError::Internal));
            }
            Ok(Err(_)) | Err(_) => return Ok(not_found),
        };
        self.lookup_usage = self.lookup_usage.plus(Some(result.usage));
        if result.candidates.is_empty() {
            return Ok(not_found);
        }
        // The page's product name is shown here because a barcode gives no other
        // way to know what was found. It is short, checked and marked as a claim.
        let matches: Vec<Value> = result
            .candidates
            .into_iter()
            .map(|candidate| {
                let name = candidate.draft.name().to_owned();
                let mut value = self.add_web_match(candidate);
                value["name_claimed_by_page"] = json!(name);
                value
            })
            .collect();
        Ok(json!({ "found_in": "web", "matches": matches }))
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
            .map(|candidate| self.add_web_match(candidate))
            .collect();
        Ok(json!({ "matches": matches }))
    }

    fn add_web_match(&mut self, candidate: FoodCandidate) -> Value {
        let value = json!({
            "id": format!("web_{}", self.web_matches.len() + 1),
            "per_100g": per_100g(&candidate.draft),
            "serving_grams": candidate.evidence.serving_grams,
            "warnings": candidate
                .evidence
                .warnings
                .iter()
                .map(|warning| warning.as_str())
                .collect::<Vec<_>>(),
        });
        self.web_matches.push(candidate);
        value
    }

    async fn propose(&self, args: ProposeChangesArgs) -> ToolResult<Proposal> {
        if args.message.trim().is_empty() {
            return refuse("message must not be empty");
        }
        if args.foods.is_empty() && args.logs.is_empty() && args.remove.is_empty() {
            return refuse(
                "foods, logs and remove are all empty, so nothing would change; put at least one change in them, such as a new entry in logs, or reply with text instead",
            );
        }
        let mut card = self.request.card.clone().unwrap_or_default();
        for id in &args.remove {
            let before = card.foods.len() + card.logs.len();
            card.foods.retain(|food| food.id != *id);
            card.logs.retain(|log| log.id != *id);
            if card.foods.len() + card.logs.len() == before {
                return refuse(format!("remove: {id} is not on the card"));
            }
        }

        // Foods added below get IDs that can equal one the model picked for another.
        let on_card: HashSet<String> = card.foods.iter().map(|food| food.id.clone()).collect();
        let mut aliases = HashMap::new();
        let mut changed_foods = HashSet::new();
        for (index, food) in args.foods.into_iter().enumerate() {
            let alias = food.id.trim().to_owned();
            if alias.is_empty() || aliases.contains_key(&alias) {
                return refuse(format!("foods[{index}]: each food needs its own id"));
            }
            let id = self
                .change_food(&mut card.foods, on_card.get(&alias), food)
                .await
                .in_row(|| format!("foods[{index}]"))?;
            changed_foods.insert(id.clone());
            aliases.insert(alias, id);
        }

        let mut settled = HashSet::new();
        for (index, log) in args.logs.into_iter().enumerate() {
            let id = self
                .change_log(&mut card, &aliases, log)
                .await
                .in_row(|| format!("logs[{index}]"))?;
            settled.insert(id);
        }
        self.follow_foods(&mut card, &changed_foods, &settled)?;

        if card.foods.len() > MAX_CARD_FOODS || card.logs.len() > MAX_CARD_LOGS {
            return refuse(format!(
                "at most {MAX_CARD_FOODS} foods and {MAX_CARD_LOGS} logs fit on a card"
            ));
        }
        Ok(Proposal {
            message: args.message,
            card,
        })
    }

    /// Saving an edit fails once the food has changed elsewhere, so each turn moves
    /// the card's edits onto the food as it is now. `None` when nothing moved.
    pub(super) async fn refreshed_card(&self) -> Result<Option<PendingCard>, AssistantError> {
        let Some(mut card) = self.request.card.clone() else {
            return Ok(None);
        };
        let mut refreshed = HashSet::new();
        for food in &mut card.foods {
            let Some(edit) = &mut food.edits else {
                continue;
            };
            // A deleted food stays on the card, and saving it says what is wrong.
            let Ok(saved) = self.diary.food(self.request.user_id, edit.food_id).await else {
                continue;
            };
            if saved.updated_at == edit.updated_at {
                continue;
            }
            food.draft = food.draft.rebased(&edit.before, &saved.draft);
            food.source = FoodSource::Saved {
                source_url: saved.source_url,
            };
            edit.updated_at = saved.updated_at;
            edit.before = saved.draft;
            refreshed.insert(food.id.clone());
        }
        if refreshed.is_empty() {
            return Ok(None);
        }
        for log in &mut card.logs {
            // An entry whose serving is gone keeps its old numbers until it is changed.
            if let Err(Err(error)) = self.follow_food(&card.foods, log, &refreshed) {
                return Err(error);
            }
        }
        Ok(Some(card))
    }

    /// Entries the model didn't mention still have to match a food it changed.
    fn follow_foods(
        &self,
        card: &mut PendingCard,
        changed_foods: &HashSet<String>,
        settled: &HashSet<String>,
    ) -> ToolResult<()> {
        for log in &mut card.logs {
            if !settled.contains(&log.id) {
                self.follow_food(&card.foods, log, changed_foods)?;
            }
        }
        Ok(())
    }

    fn follow_food(
        &self,
        foods: &[ProposedFood],
        log: &mut ProposedLog,
        changed_foods: &HashSet<String>,
    ) -> ToolResult<()> {
        if let ProposedItem::Existing(FoodLogItemRef::Product(id)) = &log.item
            && let Some(food) = edited_food(foods, *id)
        {
            log.item = ProposedItem::NewFood(food.id.clone());
        }
        let ProposedItem::NewFood(food_id) = &log.item else {
            return Ok(());
        };
        let Some(food) = foods.iter().find(|food| food.id == *food_id) else {
            return refuse(format!(
                "{} logs {food_id}, which you removed; remove it too or change its food",
                log.id
            ));
        };
        if changed_foods.contains(food_id) {
            let preview = self
                .card_food_portion(&food.draft, log.quantity, &log.unit)
                .in_row(|| log.id.clone())?;
            log.name = preview.name;
            log.brand = preview.brand;
            log.nutrients = preview.nutrients;
        }
        Ok(())
    }

    /// Adds or changes one food and returns its ID on the card.
    async fn change_food(
        &self,
        foods: &mut Vec<ProposedFood>,
        card_id: Option<&String>,
        change: FoodArg,
    ) -> ToolResult<String> {
        let starts = [
            change.web_id.is_some(),
            change.edit_food_id.is_some(),
            change.copy_food_id.is_some(),
        ];
        if starts.into_iter().filter(|given| *given).count() > 1 {
            return refuse("give at most one of web_id, edit_food_id and copy_food_id");
        }
        let named = card_id.and_then(|id| foods.iter().position(|food| food.id == *id));
        if let (Some(position), Some(id)) = (named, change.edit_food_id)
            && !foods[position]
                .edits
                .as_ref()
                .is_some_and(|edit| edit.food_id == id)
        {
            return refuse("that id is another food on the card; choose a new one");
        }
        let position = named.or_else(|| {
            let id = change.edit_food_id?;
            foods
                .iter()
                .position(|food| food.edits.as_ref().is_some_and(|edit| edit.food_id == id))
        });
        if position.is_some() && (change.web_id.is_some() || change.copy_food_id.is_some()) {
            return refuse("that id is already on the card; choose a new one");
        }

        let mut food = match position {
            Some(position) => foods[position].clone(),
            None => ProposedFood {
                id: next_id("food", foods.iter().map(|food| food.id.as_str())),
                ..self.starting_food(&change).await?
            },
        };
        self.apply_food_change(&mut food, change)?;
        if food
            .edits
            .as_ref()
            .is_some_and(|edit| edit.before == food.draft)
        {
            return refuse("this changes nothing about the saved food");
        }
        match self.acceptance.validate_draft(&food.draft).await {
            Ok(()) => {}
            Err(AssistantError::InvalidModelResponse) => {
                return refuse("CalCo would not accept this food");
            }
            Err(error) => return Err(Err(error)),
        }
        let id = food.id.clone();
        match position {
            Some(position) => foods[position] = food,
            None => foods.push(food),
        }
        Ok(id)
    }

    async fn starting_food(&self, change: &FoodArg) -> ToolResult<ProposedFood> {
        let food = |draft, source, edits| ProposedFood {
            id: String::new(),
            draft,
            source,
            changed_codes: Vec::new(),
            assumptions: Vec::new(),
            edits,
        };
        if let Some(id) = &change.web_id {
            let found = id
                .strip_prefix("web_")
                .and_then(|number| usize::from_str(number).ok())
                .and_then(|number| self.web_matches.get(number.checked_sub(1)?));
            let Some(found) = found else {
                return refuse("web_id is not a web match from this message");
            };
            return Ok(food(
                found.draft.clone(),
                FoodSource::Web(Box::new(found.evidence.clone())),
                None,
            ));
        }
        if let Some(id) = change.edit_food_id {
            let saved = self.diary.food(self.request.user_id, id).await?;
            if !saved.yours {
                return refuse(
                    "this food isn't the user's, so it can't be edited; use copy_food_id and tell them it becomes their own copy",
                );
            }
            return Ok(food(
                saved.draft.clone(),
                FoodSource::Saved {
                    source_url: saved.source_url,
                },
                Some(SavedFoodEdit {
                    food_id: saved.id,
                    updated_at: saved.updated_at,
                    before: saved.draft,
                }),
            ));
        }
        if let Some(id) = change.copy_food_id {
            let saved = self.diary.food(self.request.user_id, id).await?;
            return Ok(food(
                saved.draft,
                FoodSource::Copy {
                    source_url: saved.source_url,
                },
                None,
            ));
        }

        let (Some(name), Some(numbers_from)) = (&change.name, change.numbers_from) else {
            return refuse("a new food needs name, per_100g and numbers_from");
        };
        self.require_nutrients(&change.per_100g)?;
        let draft = FoodDraftBuilder::new(name.as_str())
            .build()
            .map_err(|_| Ok("name is empty or too long".to_owned()))?;
        Ok(food(draft, numbers_from.into(), None))
    }

    fn require_nutrients(&self, amounts: &Nutrients) -> ToolResult<()> {
        let missing: Vec<&str> = self
            .required_nutrients
            .iter()
            .filter(|code| !amounts.contains_key(*code))
            .map(String::as_str)
            .collect();
        if missing.is_empty() {
            Ok(())
        } else {
            refuse(format!("missing {}", missing.join(", ")))
        }
    }

    fn nutrient_unit(&self, code: &str) -> ToolResult<&str> {
        match self.nutrient_units.get(code) {
            Some(unit) => Ok(unit),
            None => refuse(format!("{code} is not a nutrient code")),
        }
    }

    fn apply_food_change(&self, food: &mut ProposedFood, change: FoodArg) -> ToolResult<()> {
        let draft = &food.draft;
        let mut nutrients: Vec<(String, Amount)> = draft
            .nutrients()
            .iter()
            .map(|value| (value.code().to_owned(), value.amount_per_100g()))
            .collect();
        let mut changed = Vec::new();
        for code in &change.remove_nutrients {
            self.nutrient_unit(code)?;
            if let Some(index) = nutrients.iter().position(|(existing, _)| existing == code) {
                nutrients.remove(index);
                changed.push(code.clone());
            }
        }
        for (code, amount) in &change.per_100g {
            let unit = self.nutrient_unit(code)?;
            if *amount < Amount::ZERO || *amount > maximum_nutrient(unit) {
                return refuse(format!("{code} can't be {amount} {unit} per 100 g"));
            }
            match nutrients.iter_mut().find(|(existing, _)| existing == code) {
                Some((_, existing)) if *existing == *amount => continue,
                Some((_, existing)) => *existing = *amount,
                None => nutrients.push((code.clone(), *amount)),
            }
            changed.push(code.clone());
        }
        nutrients.sort_by(|(left, _), (right, _)| compare_nutrient_codes(left, right));

        let text = |value: String| Some(value).filter(|value| !value.trim().is_empty());
        let mut builder = draft.to_builder().nutrients(
            nutrients
                .into_iter()
                .map(|(code, amount)| DraftNutrient::new(code, amount))
                .collect::<Result<Vec<_>, _>>()
                .map_err(|_| Ok("a nutrient is out of range".to_owned()))?,
        );
        if let Some(name) = change.name {
            builder = builder.name(name);
        }
        if let Some(brand) = change.brand {
            builder = builder.optional_brand(text(brand));
        }
        if let Some(barcode) = change.barcode {
            if let Some(barcode) = text(barcode.clone()) {
                Barcode::new(&barcode).map_err(|error| Ok(error.to_string()))?;
            }
            builder = builder.barcode(text(barcode));
        }
        if let Some(categories) = change.categories {
            builder = builder.categories(categories);
        }
        let default_unit = change
            .default_portion
            .as_ref()
            .map(|portion| portion.unit.as_str())
            .or(draft.default_unit());
        if let Some(servings) = change.servings {
            for serving in &servings {
                let kept = draft
                    .servings()
                    .iter()
                    .any(|value| value.unit() == serving.unit);
                if !kept && !self.serving_units.contains(&serving.unit) {
                    return refuse(format!("{} is not a serving unit", serving.unit));
                }
            }
            let default_survives = default_unit.is_none_or(|unit| {
                unit == "g" || servings.iter().any(|serving| serving.unit == unit)
            });
            if !default_survives && change.default_portion.is_none() {
                builder = builder.optional_default_quantity(None, None);
            }
            builder = builder.servings(
                servings
                    .into_iter()
                    .map(|serving| DraftServing::new(serving.unit, serving.grams))
                    .collect::<Result<Vec<_>, _>>()
                    .map_err(|_| Ok("a serving is out of range".to_owned()))?,
            );
        }
        if let Some(portion) = change.default_portion {
            builder = builder.default_quantity(portion.quantity, portion.unit);
        }
        food.draft = builder.build().map_err(|_| {
            Ok(
                "a field is out of range, or default_portion uses a unit that isn't a serving"
                    .into(),
            )
        })?;

        let replaces_label = self.require_nutrients(&change.per_100g).is_ok();
        match change.numbers_from {
            Some(from) if food.edits.is_none() && replaces_label => {
                food.source = from.into();
                food.changed_codes.clear();
            }
            _ => {
                changed.retain(|code| !food.changed_codes.contains(code));
                food.changed_codes.append(&mut changed);
            }
        }
        if let Some(assumptions) = change.assumptions {
            food.assumptions = checked_assumptions(assumptions)?;
        }
        Ok(())
    }

    /// Adds or changes one entry and returns its ID on the card.
    async fn change_log(
        &self,
        card: &mut PendingCard,
        aliases: &HashMap<String, String>,
        change: LogArg,
    ) -> ToolResult<String> {
        let position = match &change.id {
            None => None,
            Some(id) => match card.logs.iter().position(|log| log.id == *id) {
                Some(position) => Some(position),
                None => {
                    return refuse(format!("{id} is not on the card; leave id out to add"));
                }
            },
        };
        let base = position.map(|position| card.logs[position].clone());

        let log_date = change
            .log_date
            .or(base.as_ref().map(|log| log.log_date))
            .unwrap_or(self.request.today);
        if (log_date - self.request.today).num_days().abs() > MAX_DAYS_FROM_TODAY {
            return refuse("log_date must be within a year of today");
        }
        let (Some(amount), Some(unit)) = (
            change.quantity.or(base.as_ref().map(|log| log.quantity)),
            change.unit.or(base.as_ref().map(|log| log.unit.clone())),
        ) else {
            return refuse("give quantity and unit");
        };
        let unit = unit.trim().to_owned();
        let quantity =
            Quantity::new(amount, UnitCode(unit.clone())).map_err(|error| Ok(error.to_string()))?;
        if base.as_ref().is_none_or(|log| log.quantity != amount) {
            check_entered_quantity("quantity", amount).map_err(|error| Ok(error.to_string()))?;
        }
        let meal_slot = match change.meal_slot {
            Some(slot) => Some(slot.into()),
            None => match &base {
                Some(log) => log.meal_slot,
                None => return refuse("give meal_slot"),
            },
        };

        let item = match (
            change.food_id,
            change.meal_id,
            change.card_food,
            &change.one_off,
        ) {
            (Some(id), None, None, None) => {
                ProposedItem::Existing(FoodLogItemRef::Product(ProductId(id)))
            }
            (None, Some(id), None, None) => {
                ProposedItem::Existing(FoodLogItemRef::Meal(MealId(id)))
            }
            (None, None, Some(name), None) => {
                let id = aliases.get(name.trim()).cloned().unwrap_or(name);
                if !card.foods.iter().any(|food| food.id == id) {
                    return refuse("card_food does not match a food in foods or on the card");
                }
                ProposedItem::NewFood(id)
            }
            (None, None, None, Some(_)) => ProposedItem::OneOff,
            (None, None, None, None) if base.is_some() => base
                .as_ref()
                .map_or(ProposedItem::OneOff, |log| log.item.clone()),
            _ => return refuse("give exactly one of food_id, meal_id, card_food and one_off"),
        };
        // Logging a food that the card edits means logging the edited food.
        let item = match item {
            ProposedItem::Existing(FoodLogItemRef::Product(id)) => {
                match edited_food(&card.foods, id) {
                    Some(food) => ProposedItem::NewFood(food.id.clone()),
                    None => ProposedItem::Existing(FoodLogItemRef::Product(id)),
                }
            }
            item => item,
        };
        if item != ProposedItem::OneOff && !change.total.is_empty() {
            return refuse("total is only for one-off foods; change the food instead");
        }

        let user_id = self.request.user_id;
        let preview = match &item {
            ProposedItem::Existing(item) => {
                self.diary
                    .preview(user_id, log_date, item.clone(), quantity)
                    .await?
            }
            ProposedItem::NewFood(id) => {
                let Some(food) = card.foods.iter().find(|food| food.id == *id) else {
                    return refuse("the food this logs was removed");
                };
                self.card_food_portion(&food.draft, amount, &unit)?
            }
            ProposedItem::OneOff => {
                let base = base.as_ref().filter(|log| log.item == ProposedItem::OneOff);
                let wanted =
                    self.one_off_portion(base, change.one_off, change.total, amount, &unit)?;
                self.diary
                    .preview_one_off(user_id, log_date, wanted, quantity)
                    .await?
            }
        };

        if [Some(&preview.name), preview.brand.as_ref()]
            .into_iter()
            .flatten()
            .any(|text| text.chars().count() > MAX_DRAFT_NAME_CHARS)
        {
            return refuse("the name or brand is too long for the card");
        }
        let id = match &base {
            Some(log) => log.id.clone(),
            None => next_id("log", card.logs.iter().map(|log| log.id.as_str())),
        };
        let log = ProposedLog {
            id: id.clone(),
            log_date,
            meal_slot,
            item,
            name: preview.name,
            brand: preview.brand,
            quantity: amount,
            unit,
            nutrients: preview.nutrients,
            assumptions: match change.assumptions {
                Some(assumptions) => checked_assumptions(assumptions)?,
                None => base.map(|log| log.assumptions).unwrap_or_default(),
            },
        };
        match position {
            Some(position) => card.logs[position] = log,
            None => card.logs.push(log),
        }
        Ok(id)
    }

    fn one_off_portion(
        &self,
        base: Option<&ProposedLog>,
        named: Option<OneOffArg>,
        total: Nutrients,
        quantity: Amount,
        unit: &str,
    ) -> ToolResult<PortionPreview> {
        let mut nutrients = Vec::new();
        match base {
            None => self.require_nutrients(&total)?,
            Some(log) if log.unit == unit => {
                let factor = quantity.as_f64() / log.quantity.as_f64();
                for value in &log.nutrients {
                    let amount = if log.quantity == quantity {
                        value.amount
                    } else {
                        Amount::new(value.amount.as_f64() * factor)
                            .map_err(|_| Ok("quantity is out of range".to_owned()))?
                            .round_dp(3)
                    };
                    nutrients.push(PortionNutrient {
                        amount,
                        ..value.clone()
                    });
                }
            }
            Some(log) => {
                let missing: Vec<&str> = log
                    .nutrients
                    .iter()
                    .map(|value| value.code.as_str())
                    .filter(|code| !total.contains_key(*code))
                    .collect();
                if !missing.is_empty() {
                    return refuse(format!(
                        "a new unit needs new totals; missing {}",
                        missing.join(", ")
                    ));
                }
            }
        }
        for (code, amount) in total {
            let unit = self.nutrient_unit(&code)?.to_owned();
            if amount < Amount::ZERO {
                return refuse(format!("{code} can't be negative"));
            }
            nutrients.retain(|value| value.code != code);
            nutrients.push(PortionNutrient { code, amount, unit });
        }
        nutrients.sort_by(|left, right| compare_nutrient_codes(&left.code, &right.code));
        let (name, brand) = match (named, base) {
            (Some(named), _) => (
                named.name,
                named.brand.filter(|brand| !brand.trim().is_empty()),
            ),
            (None, Some(log)) => (log.name.clone(), log.brand.clone()),
            (None, None) => return refuse("give one_off"),
        };
        Ok(PortionPreview {
            name,
            brand,
            nutrients,
        })
    }

    fn card_food_portion(
        &self,
        draft: &FoodDraft,
        quantity: Amount,
        unit: &str,
    ) -> ToolResult<PortionPreview> {
        let Some(grams) = draft.grams(quantity, unit) else {
            return refuse("this food can only be logged by weight or in its serving units");
        };
        let out_of_range = |_: InvalidAmount| Ok("quantity is out of range".to_owned());
        let grams = grams.map_err(out_of_range)?;
        Ok(PortionPreview {
            name: draft.name().to_owned(),
            brand: draft.brand().map(str::to_owned),
            nutrients: draft
                .nutrients()
                .iter()
                .map(|value| {
                    Ok(PortionNutrient {
                        code: value.code().to_owned(),
                        amount: value
                            .amount_per_100g()
                            .checked_mul(grams)
                            .and_then(|amount| amount.checked_div(Amount::from_i64(100)))
                            .map_err(out_of_range)?
                            .round_dp(3),
                        unit: self.nutrient_unit(value.code())?.to_owned(),
                    })
                })
                .collect::<ToolResult<Vec<_>>>()?,
        })
    }
}

fn parse<T: DeserializeOwned>(arguments: Value) -> ToolResult<T> {
    serde_json::from_value(arguments).map_err(|error| Ok(format!("invalid arguments: {error}")))
}

fn next_id<'a>(kind: &str, taken: impl Iterator<Item = &'a str>) -> String {
    let highest = taken
        .filter_map(|id| {
            id.strip_prefix(kind)?
                .strip_prefix('_')?
                .parse::<u32>()
                .ok()
        })
        .max()
        .unwrap_or(0);
    format!("{kind}_{}", highest.saturating_add(1))
}

fn edited_food(foods: &[ProposedFood], id: ProductId) -> Option<&ProposedFood> {
    foods
        .iter()
        .find(|food| food.edits.as_ref().is_some_and(|edit| edit.food_id == id.0))
}

fn checked_assumptions(values: Vec<String>) -> ToolResult<Vec<String>> {
    let values: Vec<String> = values
        .into_iter()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
        .collect();
    if values.len() > MAX_ASSUMPTIONS
        || values
            .iter()
            .any(|value| value.chars().count() > MAX_ASSUMPTION_CHARS)
    {
        return refuse(format!(
            "give at most {MAX_ASSUMPTIONS} assumptions of up to {MAX_ASSUMPTION_CHARS} characters"
        ));
    }
    Ok(values)
}

fn per_100g(draft: &FoodDraft) -> Value {
    draft
        .nutrients()
        .iter()
        .map(|value| (value.code().to_owned(), json!(value.amount_per_100g())))
        .collect::<serde_json::Map<_, _>>()
        .into()
}

fn draft_for_model(draft: &FoodDraft) -> Value {
    json!({
        "name": draft.name(),
        "brand": draft.brand(),
        "barcode": draft.barcode(),
        "categories": draft.categories(),
        "per_100g": per_100g(draft),
        "servings": draft.servings().iter().map(|serving| json!({
            "unit": serving.unit(),
            "grams": serving.grams_per_unit(),
        })).collect::<Vec<_>>(),
        "default_portion": draft.default_quantity().zip(draft.default_unit()).map(
            |(quantity, unit)| json!({ "quantity": quantity, "unit": unit }),
        ),
    })
}

fn saved_food_for_model(food: &SavedFood) -> Value {
    let mut value = draft_for_model(&food.draft);
    value["id"] = json!(food.id);
    value["yours"] = json!(food.yours);
    value["allowed_units"] = json!(food.allowed_units);
    value
}

pub(super) fn card_for_model(card: &PendingCard) -> Value {
    json!({
        "foods": card.foods.iter().map(|food| {
            let mut value = draft_for_model(&food.draft);
            value["id"] = json!(food.id);
            value["edits_food_id"] = json!(food.edits.as_ref().map(|edit| edit.food_id));
            value["assumptions"] = json!(food.assumptions);
            value
        }).collect::<Vec<_>>(),
        "logs": card.logs.iter().map(|log| {
            let (kind, item) = match &log.item {
                ProposedItem::Existing(FoodLogItemRef::Product(id)) => ("food_id", json!(id.0)),
                ProposedItem::Existing(FoodLogItemRef::Meal(id)) => ("meal_id", json!(id.0)),
                ProposedItem::NewFood(id) => ("card_food", json!(id)),
                ProposedItem::OneOff => ("one_off", json!(true)),
            };
            json!({
                "id": log.id,
                kind: item,
                "name": log.name,
                "brand": log.brand,
                "log_date": log.log_date,
                "meal_slot": log.meal_slot.map(|slot| slot.as_str()),
                "quantity": log.quantity,
                "unit": log.unit,
                "total": log.nutrients.iter()
                    .map(|value| (value.code.clone(), json!(value.amount)))
                    .collect::<serde_json::Map<_, _>>(),
                "assumptions": log.assumptions,
            })
        }).collect::<Vec<_>>(),
    })
}
