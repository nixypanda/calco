//! What the backend sends and accepts.
use crate::{
    amount,
    date::LocalDate,
    i18n::{Language, t},
    nutrition::{CARBS_KCAL, FAT_KCAL, Nutrient, PROTEIN_KCAL, Quantity, Summary},
};
use facet::Facet;
use rust_decimal::Decimal;
use serde::{Deserialize, Deserializer, Serialize, de::DeserializeOwned};
use serde_json::Value;

macro_rules! id {
    ($($(#[$doc:meta])* $name:ident),+ $(,)?) => {
        $(
            $(#[$doc])*
            #[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
            #[serde(transparent)]
            pub struct $name(String);

            impl $name {
                pub fn as_str(&self) -> &str {
                    &self.0
                }
            }

            impl std::fmt::Display for $name {
                fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                    f.write_str(&self.0)
                }
            }

            impl From<String> for $name {
                fn from(raw: String) -> Self {
                    Self(raw)
                }
            }

            impl From<&str> for $name {
                fn from(raw: &str) -> Self {
                    Self(raw.to_owned())
                }
            }

            impl From<$name> for String {
                fn from(id: $name) -> Self {
                    id.0
                }
            }

            impl AsRef<str> for $name {
                fn as_ref(&self) -> &str {
                    &self.0
                }
            }
        )+
    };
}

id! {
    /// A food's id.
    ProductId,
    /// A meal's id.
    MealId,
    /// A food log's id.
    LogId,
    /// A user's id.
    UserId,
    /// An account identity's id, distinct from a user profile's id.
    IdentityId,
    /// An API key's id.
    ApiKeyId,
}

#[derive(Facet, Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[repr(C)]
pub enum MealSlot {
    Breakfast,
    Lunch,
    Dinner,
    Snack,
    LateNightSnack,
}

impl MealSlot {
    pub const ALL: [Self; 5] = [
        Self::Breakfast,
        Self::Lunch,
        Self::Dinner,
        Self::Snack,
        Self::LateNightSnack,
    ];

    pub fn code(self) -> &'static str {
        ["breakfast", "lunch", "dinner", "snack", "late_night_snack"][self as usize]
    }

    pub fn parse(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|slot| slot.code() == raw)
    }

    pub fn label(self, lang: Language) -> String {
        let keys = [
            "MealSlotBreakfast",
            "MealSlotLunch",
            "MealSlotDinner",
            "MealSlotSnack",
            "MealSlotLateNightSnack",
        ];
        t(lang, keys[self as usize])
    }
}

macro_rules! string_enum {
    ($(#[$doc:meta])* $name:ident { $($variant:ident => $text:literal),+ $(,)? }) => {
        $(#[$doc])*
        #[derive(Clone, Debug, PartialEq, Eq, Hash)]
        pub enum $name {
            $($variant,)+
            /// A value from a newer server, kept as sent.
            Unknown(String),
        }

        impl $name {
            pub fn parse(raw: &str) -> Self {
                match raw {
                    $($text => Self::$variant,)+
                    other => Self::Unknown(other.to_owned()),
                }
            }

            pub fn as_str(&self) -> &str {
                match self {
                    $(Self::$variant => $text,)+
                    Self::Unknown(raw) => raw,
                }
            }
        }

        impl Default for $name {
            fn default() -> Self {
                Self::Unknown(String::new())
            }
        }

        impl Serialize for $name {
            fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.serialize_str(self.as_str())
            }
        }

        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                String::deserialize(deserializer).map(|raw| Self::parse(&raw))
            }
        }
    };
}

string_enum! {
    /// Where a product came from, or an unknown newer source.
    ProductSource {
        User => "USER",
        Off => "OFF",
        Usda => "USDA",
        Ifct => "IFCT",
        Indb => "INDB",
    }
}

string_enum! {
    /// What a unit measures.
    UnitKind {
        Mass => "mass",
        Volume => "volume",
        Count => "count",
        Serving => "serving",
    }
}

string_enum! {
    /// Whether an account can sign in.
    UserStatus {
        Active => "active",
        Disabled => "disabled",
    }
}

string_enum! {
    /// Who can see a product.
    ProductVisibility {
        Global => "global",
    }
}

string_enum! {
    /// A nutrient's catalog category.
    NutrientCategory {
        Macro => "macro",
        Micro => "micro",
    }
}

/// A food's default portion. The amount and unit always travel together on the wire.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DefaultPortion {
    pub amount: Decimal,
    pub unit: String,
}

impl DefaultPortion {
    pub fn new(amount: Decimal, unit: impl Into<String>) -> Self {
        Self {
            amount,
            unit: unit.into(),
        }
    }

    pub fn display(&self) -> String {
        format!("{} {}", amount::trimmed(self.amount, 2), self.unit)
    }
}

/// The enabled meal slots: at least one, no duplicates.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MealSlotSet(Vec<MealSlot>);

impl MealSlotSet {
    pub fn new(slots: impl IntoIterator<Item = MealSlot>) -> Option<Self> {
        let mut out = Vec::new();
        for slot in slots {
            if out.contains(&slot) {
                return None;
            }
            out.push(slot);
        }
        (!out.is_empty()).then_some(Self(out))
    }

    pub fn as_slice(&self) -> &[MealSlot] {
        &self.0
    }

    pub fn contains(&self, slot: &MealSlot) -> bool {
        self.0.contains(slot)
    }
}

impl Serialize for MealSlotSet {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        self.0.serialize(serializer)
    }
}

/// An empty list is rejected: the settings page also treats it as invalid.
impl<'de> Deserialize<'de> for MealSlotSet {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let slots = Vec::<MealSlot>::deserialize(deserializer)?;
        Self::new(slots).ok_or_else(|| {
            serde::de::Error::custom("enabled meal slots must be non-empty and unique")
        })
    }
}

/// A slot added by a newer server shows under "Other" instead of failing the whole day.
pub(crate) fn known_slot<'de, D: Deserializer<'de>>(d: D) -> Result<Option<MealSlot>, D::Error> {
    Ok(Option::<String>::deserialize(d)?.and_then(|raw| MealSlot::parse(&raw)))
}

/// Drops items of a kind this version doesn't know.
fn lossy<'de, D: Deserializer<'de>, T: DeserializeOwned>(d: D) -> Result<Vec<T>, D::Error> {
    let raw = Vec::<Value>::deserialize(d)?;
    Ok(raw
        .into_iter()
        .filter_map(|v| serde_json::from_value(v).ok())
        .collect())
}

fn decimal<'de, D: Deserializer<'de>>(d: D) -> Result<Decimal, D::Error> {
    optional_decimal(d)?.ok_or_else(|| serde::de::Error::custom("missing decimal"))
}

fn optional_decimal<'de, D: Deserializer<'de>>(d: D) -> Result<Option<Decimal>, D::Error> {
    let raw = match Value::deserialize(d)? {
        Value::Null => return Ok(None),
        Value::String(text) => text,
        other => other.to_string(),
    };
    raw.parse()
        .map(Some)
        .map_err(|_| serde::de::Error::custom(format!("invalid decimal: {raw}")))
}

fn as_number<S: serde::Serializer>(value: &Decimal, s: S) -> Result<S::Ok, S::Error> {
    rust_decimal::serde::float::serialize(value, s)
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Items<T> {
    #[serde(bound(deserialize = "T: Deserialize<'de>"))]
    pub items: Vec<T>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum LogItem {
    Product {
        id: ProductId,
        name: String,
        #[serde(default)]
        brand: Option<String>,
    },
    Meal {
        id: MealId,
        name: String,
    },
    AdHoc {
        name: String,
        #[serde(default)]
        brand: Option<String>,
    },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", content = "id", rename_all = "snake_case")]
enum RefTag {
    Product(ProductId),
    Meal(MealId),
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(from = "RefTag", into = "RefTag")]
pub enum ItemRef {
    Product(ProductId),
    Meal(MealId),
}

impl From<RefTag> for ItemRef {
    fn from(tag: RefTag) -> Self {
        match tag {
            RefTag::Product(id) => Self::Product(id),
            RefTag::Meal(id) => Self::Meal(id),
        }
    }
}

impl From<ItemRef> for RefTag {
    fn from(item: ItemRef) -> Self {
        match item {
            ItemRef::Product(id) => Self::Product(id),
            ItemRef::Meal(id) => Self::Meal(id),
        }
    }
}

impl LogItem {
    pub fn name(&self) -> &str {
        match self {
            Self::Product { name, .. } | Self::Meal { name, .. } | Self::AdHoc { name, .. } => name,
        }
    }

    pub fn brand(&self) -> Option<String> {
        match self {
            Self::Product { brand, .. } | Self::AdHoc { brand, .. } => brand.clone(),
            Self::Meal { .. } => None,
        }
    }

    pub fn item_ref(&self) -> Option<ItemRef> {
        match self {
            Self::Product { id, .. } => Some(ItemRef::Product(id.clone())),
            Self::Meal { id, .. } => Some(ItemRef::Meal(id.clone())),
            Self::AdHoc { .. } => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct FoodLog {
    pub id: LogId,
    pub log_date: LocalDate,
    pub device_timezone: Option<String>,
    #[serde(deserialize_with = "known_slot")]
    pub meal_slot: Option<MealSlot>,
    pub item: LogItem,
    pub quantity: Quantity,
    pub nutrients: Vec<Nutrient>,
    pub notes: Option<String>,
    pub updated_at: String,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct NewLog {
    pub log_date: LocalDate,
    pub item: ItemRef,
    pub quantity: Quantity,
    pub notes: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub meal_slot: Option<MealSlot>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device_timezone: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct NewAdHocLog {
    pub log_date: LocalDate,
    pub name: String,
    pub brand: Option<String>,
    pub quantity: Quantity,
    pub nutrients: Vec<Nutrient>,
    pub notes: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub meal_slot: Option<MealSlot>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device_timezone: Option<String>,
}

/// `meal_slot: null` clears the slot, so a full edit always sends it.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct LogEdit {
    pub quantity: Quantity,
    pub meal_slot: Option<MealSlot>,
    pub notes: Option<String>,
    pub expected_updated_at: String,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct LatestSlot {
    pub source_date: LocalDate,
    #[serde(deserialize_with = "known_slot")]
    pub meal_slot: Option<MealSlot>,
    pub items: Vec<FoodLog>,
}

#[derive(Deserialize)]
pub struct LatestSlots {
    pub slots: Vec<LatestSlot>,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct QuantityUsage {
    pub quantity: Quantity,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct RecentItem {
    pub item: LogItem,
    pub last_used_date: LocalDate,
    pub quantity: Quantity,
    #[serde(default)]
    pub nutrition_summary: Summary,
    #[serde(default)]
    pub top_quantities: Vec<QuantityUsage>,
}

#[derive(Serialize)]
pub struct LastUsedRequest {
    pub from_date: LocalDate,
    pub to_date: LocalDate,
    pub meal_slot: Option<MealSlot>,
    pub items: Vec<ItemRef>,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct DaySummary {
    pub date: LocalDate,
    #[serde(deserialize_with = "decimal")]
    pub energy_kcal: Decimal,
    #[serde(deserialize_with = "decimal")]
    pub protein_g: Decimal,
    #[serde(deserialize_with = "decimal")]
    pub carbs_g: Decimal,
    #[serde(deserialize_with = "decimal")]
    pub fat_g: Decimal,
}

#[derive(Deserialize)]
pub struct DaySummaries {
    pub days: Vec<DaySummary>,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Per100g {
    pub per_100g: Summary,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProductNutrient {
    pub code: String,
    #[serde(with = "amount::wire")]
    pub amount_per_100g: Decimal,
    pub unit: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Serving {
    pub unit: String,
    #[serde(with = "amount::wire")]
    pub grams_per_unit: Decimal,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Unit {
    pub code: String,
    pub name: String,
    pub kind: UnitKind,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct NutrientDef {
    pub code: String,
    #[serde(default)]
    pub name: String,
    pub unit: String,
    pub category: NutrientCategory,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(from = "ProductWire")]
pub struct Product {
    pub id: ProductId,
    pub source: ProductSource,
    pub visibility: ProductVisibility,
    pub barcode: Option<String>,
    pub name: String,
    pub brand: Option<String>,
    pub categories: Vec<String>,
    pub default_portion: Option<DefaultPortion>,
    pub nutrition_summary: Per100g,
    pub nutrients: Vec<ProductNutrient>,
    pub servings: Vec<Serving>,
    pub allowed_units: Vec<Unit>,
    pub source_url: Option<String>,
    pub updated_at: String,
}

#[derive(Deserialize)]
struct ProductWire {
    id: ProductId,
    #[serde(default)]
    source: ProductSource,
    visibility: ProductVisibility,
    barcode: Option<String>,
    name: String,
    brand: Option<String>,
    categories: Vec<String>,
    #[serde(default, deserialize_with = "amount::wire::deserialize_option")]
    default_quantity: Option<Decimal>,
    #[serde(default)]
    default_unit: Option<String>,
    nutrition_summary: Per100g,
    nutrients: Vec<ProductNutrient>,
    servings: Vec<Serving>,
    allowed_units: Vec<Unit>,
    source_url: Option<String>,
    updated_at: String,
}

impl From<ProductWire> for Product {
    fn from(wire: ProductWire) -> Self {
        let default_portion = wire
            .default_quantity
            .zip(wire.default_unit)
            .map(|(amount, unit)| DefaultPortion::new(amount, unit));
        Self {
            id: wire.id,
            source: wire.source,
            visibility: wire.visibility,
            barcode: wire.barcode,
            name: wire.name,
            brand: wire.brand,
            categories: wire.categories,
            default_portion,
            nutrition_summary: wire.nutrition_summary,
            nutrients: wire.nutrients,
            servings: wire.servings,
            allowed_units: wire.allowed_units,
            source_url: wire.source_url,
            updated_at: wire.updated_at,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct BarcodeLookup {
    #[serde(flatten)]
    pub product: Product,
    pub lookup: LookupMeta,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct LookupMeta {
    pub note: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct SearchProduct {
    pub id: ProductId,
    pub name: String,
    pub brand: Option<String>,
    #[serde(default)]
    pub categories: Vec<String>,
    #[serde(default)]
    pub barcode: Option<String>,
    pub nutrition_summary: Per100g,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct SearchMeal {
    pub id: MealId,
    pub name: String,
    pub component_count: u32,
    pub nutrition_summary: Option<Summary>,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct LastUsed {
    pub quantity: Quantity,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum SearchItem {
    Product {
        product: SearchProduct,
        #[serde(default)]
        last_used: Option<LastUsed>,
    },
    Meal {
        meal: SearchMeal,
        #[serde(default)]
        last_used: Option<LastUsed>,
    },
}

impl SearchItem {
    pub fn item_ref(&self) -> ItemRef {
        match self {
            Self::Product { product, .. } => ItemRef::Product(product.id.clone()),
            Self::Meal { meal, .. } => ItemRef::Meal(meal.id.clone()),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct SearchPage {
    #[serde(deserialize_with = "lossy")]
    pub items: Vec<SearchItem>,
    #[serde(default)]
    pub next_offset: Option<u32>,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct CategorySuggestion {
    pub value: String,
    pub count: u32,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct FoodNutrientWrite {
    pub code: String,
    #[serde(serialize_with = "as_number")]
    pub amount_per_100g: Decimal,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct ServingWrite {
    pub unit: String,
    #[serde(serialize_with = "as_number")]
    pub grams_per_unit: Decimal,
}

#[derive(Clone, Debug, PartialEq)]
pub struct FoodWrite {
    pub name: String,
    pub brand: Option<String>,
    pub categories: Vec<String>,
    pub default_portion: Option<DefaultPortion>,
    pub nutrients: Vec<FoodNutrientWrite>,
    pub servings: Vec<ServingWrite>,
    pub source_url: Option<String>,
    pub barcode: Option<String>,
    pub expected_updated_at: Option<String>,
}

#[derive(Serialize)]
struct FoodWriteWire<'a> {
    name: &'a str,
    brand: &'a Option<String>,
    categories: &'a [String],
    #[serde(serialize_with = "amount::wire::serialize_option")]
    default_quantity: Option<Decimal>,
    default_unit: Option<&'a str>,
    nutrients: &'a [FoodNutrientWrite],
    servings: &'a [ServingWrite],
    source_url: &'a Option<String>,
    barcode: &'a Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    expected_updated_at: &'a Option<String>,
}

impl Serialize for FoodWrite {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        FoodWriteWire {
            name: &self.name,
            brand: &self.brand,
            categories: &self.categories,
            default_quantity: self.default_portion.as_ref().map(|portion| portion.amount),
            default_unit: self
                .default_portion
                .as_ref()
                .map(|portion| portion.unit.as_str()),
            nutrients: &self.nutrients,
            servings: &self.servings,
            source_url: &self.source_url,
            barcode: &self.barcode,
            expected_updated_at: &self.expected_updated_at,
        }
        .serialize(serializer)
    }
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Created {
    pub id: ProductId,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct MealComponent {
    pub item: ItemRef,
    pub quantity: Quantity,
    #[serde(default)]
    pub nutrition_summary: Option<Summary>,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Meal {
    pub id: MealId,
    pub name: String,
    pub notes: Option<String>,
    pub total_quantity: Option<Quantity>,
    pub nutrition_summary: Option<Summary>,
    pub components: Vec<MealComponent>,
    pub updated_at: String,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct ComponentWrite {
    pub item: ItemRef,
    pub quantity: Quantity,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct MealWrite {
    pub name: String,
    pub notes: Option<String>,
    pub total_quantity: Option<Quantity>,
    pub components: Vec<ComponentWrite>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected_updated_at: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct MealNutrition {
    pub nutrients: Vec<Nutrient>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GoalSource {
    Default,
    Saved,
}

/// Validated goal targets: macros never spend more than the calorie target.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
pub struct Targets {
    #[serde(serialize_with = "as_number")]
    calorie_target: Decimal,
    #[serde(serialize_with = "as_number")]
    protein_target_g: Decimal,
    #[serde(serialize_with = "as_number")]
    carbs_target_g: Decimal,
    #[serde(serialize_with = "as_number")]
    fat_target_g: Decimal,
}

impl Targets {
    /// Fails for a non-positive calorie target, a negative macro, or macros
    /// that spend more calories than the target.
    pub fn new(
        calorie_target: Decimal,
        protein_target_g: Decimal,
        carbs_target_g: Decimal,
        fat_target_g: Decimal,
    ) -> Option<Self> {
        if calorie_target <= Decimal::ZERO
            || protein_target_g < Decimal::ZERO
            || carbs_target_g < Decimal::ZERO
            || fat_target_g < Decimal::ZERO
        {
            return None;
        }
        let kcal = protein_target_g
            .checked_mul(PROTEIN_KCAL)?
            .checked_add(carbs_target_g.checked_mul(CARBS_KCAL)?)?
            .checked_add(fat_target_g.checked_mul(FAT_KCAL)?)?;
        if kcal > calorie_target {
            return None;
        }
        Some(Self {
            calorie_target,
            protein_target_g,
            carbs_target_g,
            fat_target_g,
        })
    }

    pub fn calorie_target(&self) -> Decimal {
        self.calorie_target
    }

    pub fn protein_target_g(&self) -> Decimal {
        self.protein_target_g
    }

    pub fn carbs_target_g(&self) -> Decimal {
        self.carbs_target_g
    }

    pub fn fat_target_g(&self) -> Decimal {
        self.fat_target_g
    }
}

impl<'de> Deserialize<'de> for Targets {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            #[serde(deserialize_with = "decimal")]
            calorie_target: Decimal,
            #[serde(deserialize_with = "decimal")]
            protein_target_g: Decimal,
            #[serde(deserialize_with = "decimal")]
            carbs_target_g: Decimal,
            #[serde(deserialize_with = "decimal")]
            fat_target_g: Decimal,
        }

        let raw = Raw::deserialize(deserializer)?;
        Self::new(
            raw.calorie_target,
            raw.protein_target_g,
            raw.carbs_target_g,
            raw.fat_target_g,
        )
        .ok_or_else(|| serde::de::Error::custom("invalid goal targets"))
    }
}

/// The targets of a saved goal. A legacy goal that breaks the target rules
/// stays explicit as the server sent it instead of pretending to be valid.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum GoalTargets {
    Valid(Targets),
    Legacy {
        calorie_target: Decimal,
        protein_target_g: Decimal,
        carbs_target_g: Decimal,
        fat_target_g: Decimal,
    },
}

impl GoalTargets {
    fn from_raw(
        calorie_target: Decimal,
        protein_target_g: Decimal,
        carbs_target_g: Decimal,
        fat_target_g: Decimal,
    ) -> Self {
        match Targets::new(
            calorie_target,
            protein_target_g,
            carbs_target_g,
            fat_target_g,
        ) {
            Some(targets) => Self::Valid(targets),
            None => Self::Legacy {
                calorie_target,
                protein_target_g,
                carbs_target_g,
                fat_target_g,
            },
        }
    }

    pub fn calorie_target(&self) -> Decimal {
        match self {
            Self::Valid(targets) => targets.calorie_target(),
            Self::Legacy { calorie_target, .. } => *calorie_target,
        }
    }

    pub fn protein_target_g(&self) -> Decimal {
        match self {
            Self::Valid(targets) => targets.protein_target_g(),
            Self::Legacy {
                protein_target_g, ..
            } => *protein_target_g,
        }
    }

    pub fn carbs_target_g(&self) -> Decimal {
        match self {
            Self::Valid(targets) => targets.carbs_target_g(),
            Self::Legacy { carbs_target_g, .. } => *carbs_target_g,
        }
    }

    pub fn fat_target_g(&self) -> Decimal {
        match self {
            Self::Valid(targets) => targets.fat_target_g(),
            Self::Legacy { fat_target_g, .. } => *fat_target_g,
        }
    }
}

#[derive(Deserialize)]
struct GoalWire {
    requested_date: LocalDate,
    effective_from: Option<LocalDate>,
    source: GoalSource,
    #[serde(deserialize_with = "decimal")]
    calorie_target: Decimal,
    #[serde(deserialize_with = "decimal")]
    protein_target_g: Decimal,
    #[serde(deserialize_with = "decimal")]
    carbs_target_g: Decimal,
    #[serde(deserialize_with = "decimal")]
    fat_target_g: Decimal,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Goal {
    pub requested_date: LocalDate,
    pub effective_from: Option<LocalDate>,
    pub source: GoalSource,
    pub targets: GoalTargets,
}

impl<'de> Deserialize<'de> for Goal {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let wire = GoalWire::deserialize(deserializer)?;
        Ok(Self::from(wire))
    }
}

impl From<GoalWire> for Goal {
    fn from(wire: GoalWire) -> Self {
        Self {
            requested_date: wire.requested_date,
            effective_from: wire.effective_from,
            source: wire.source,
            targets: GoalTargets::from_raw(
                wire.calorie_target,
                wire.protein_target_g,
                wire.carbs_target_g,
                wire.fat_target_g,
            ),
        }
    }
}

#[derive(Serialize)]
pub struct GoalWrite {
    pub local_date: LocalDate,
    pub device_timezone: String,
    #[serde(flatten)]
    pub targets: Targets,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiaryPrefs {
    pub enabled_meal_slots: MealSlotSet,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Role {
    Admin,
    User,
    #[serde(other)]
    Other,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct Identity {
    pub id: IdentityId,
    pub username: String,
    pub role: Role,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct Profile {
    pub display_name: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct LoginSession {
    pub identity: Identity,
    pub profile: Option<Profile>,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct BootstrapStatus {
    pub admin_exists: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Credentials {
    pub username: String,
    pub password: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct User {
    pub id: UserId,
    pub username: String,
    pub display_name: String,
    pub role: Role,
    pub status: UserStatus,
    #[serde(default)]
    pub created_at: String,
}

#[derive(Deserialize)]
pub struct Users {
    pub users: Vec<User>,
}

#[derive(Serialize)]
pub struct NewUser {
    pub username: String,
    pub display_name: String,
    pub initial_password: String,
}

#[derive(Facet, Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[repr(C)]
pub enum KeyScope {
    Read,
    ReadWrite,
    #[serde(other)]
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct ApiKey {
    pub id: ApiKeyId,
    pub name: String,
    pub token_hint: String,
    pub scope: KeyScope,
    pub created_at: String,
    pub last_used_at: Option<String>,
    pub expires_at: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct CreatedApiKey {
    #[serde(flatten)]
    pub key: ApiKey,
    pub token: String,
}

#[derive(Serialize)]
pub struct NewApiKey {
    pub name: String,
    pub scope: KeyScope,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_in_days: Option<u32>,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Details {
    pub reference: Reference,
    pub logged_items: u32,
    pub nutrients: Vec<DetailNutrient>,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Reference {
    pub name: String,
    pub authority: String,
    pub jurisdiction: String,
    pub population_label: String,
    pub source_url: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Section {
    Overview,
    Carbohydrates,
    Fats,
    Limits,
    VitaminsMinerals,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Guidance {
    Informational,
    Adequacy,
    Maximum,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Coverage {
    None,
    Partial,
    Complete,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NutrientStatus {
    NoData,
    PartialData,
    Available,
    BelowReference,
    MetReference,
    WithinLimit,
    OverLimit,
}

/// A nutrient's guidance and the reference amount it compares against. The
/// reference exists only for guidance kinds that use it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DetailGuidance {
    Informational,
    Adequacy(Decimal),
    Maximum(Decimal),
}

impl DetailGuidance {
    pub fn kind(self) -> Guidance {
        match self {
            Self::Informational => Guidance::Informational,
            Self::Adequacy(_) => Guidance::Adequacy,
            Self::Maximum(_) => Guidance::Maximum,
        }
    }

    pub fn reference_amount(self) -> Option<Decimal> {
        match self {
            Self::Informational => None,
            Self::Adequacy(reference) | Self::Maximum(reference) => Some(reference),
        }
    }
}

/// How much of the logged day reported a nutrient. A known amount exists
/// exactly for partial and complete coverage.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DetailNutrientState {
    NoData(DetailGuidance),
    Partial {
        known: Decimal,
        guidance: DetailGuidance,
    },
    Complete {
        known: Decimal,
        guidance: DetailGuidance,
    },
}

impl DetailNutrientState {
    pub fn coverage(&self) -> Coverage {
        match self {
            Self::NoData(_) => Coverage::None,
            Self::Partial { .. } => Coverage::Partial,
            Self::Complete { .. } => Coverage::Complete,
        }
    }

    pub fn known_amount(&self) -> Option<Decimal> {
        match self {
            Self::NoData(_) => None,
            Self::Partial { known, .. } | Self::Complete { known, .. } => Some(*known),
        }
    }

    pub fn guidance(&self) -> DetailGuidance {
        match self {
            Self::NoData(guidance)
            | Self::Partial { guidance, .. }
            | Self::Complete { guidance, .. } => *guidance,
        }
    }

    pub fn reference_amount(&self) -> Option<Decimal> {
        self.guidance().reference_amount()
    }

    /// Mirrors the backend status rules, including its canonical 6dp
    /// threshold comparisons.
    pub fn status(&self) -> NutrientStatus {
        match self {
            Self::NoData(_) => NutrientStatus::NoData,
            Self::Partial { known, guidance } => match guidance {
                DetailGuidance::Informational => NutrientStatus::PartialData,
                DetailGuidance::Adequacy(reference) if meets_reference(*known, *reference) => {
                    NutrientStatus::MetReference
                }
                DetailGuidance::Adequacy(_) => NutrientStatus::PartialData,
                DetailGuidance::Maximum(reference) if over_limit(*known, *reference) => {
                    NutrientStatus::OverLimit
                }
                DetailGuidance::Maximum(_) => NutrientStatus::PartialData,
            },
            Self::Complete { known, guidance } => match guidance {
                DetailGuidance::Informational => NutrientStatus::Available,
                DetailGuidance::Adequacy(reference) if meets_reference(*known, *reference) => {
                    NutrientStatus::MetReference
                }
                DetailGuidance::Adequacy(_) => NutrientStatus::BelowReference,
                DetailGuidance::Maximum(reference) if over_limit(*known, *reference) => {
                    NutrientStatus::OverLimit
                }
                DetailGuidance::Maximum(_) => NutrientStatus::WithinLimit,
            },
        }
    }
}

fn meets_reference(known: Decimal, reference: Decimal) -> bool {
    known.round_dp(6) >= reference.round_dp(6)
}

fn over_limit(known: Decimal, reference: Decimal) -> bool {
    known.round_dp(6) > reference.round_dp(6)
}

#[derive(Clone, Debug, PartialEq)]
pub struct DetailNutrient {
    pub code: String,
    pub name: String,
    pub section: Section,
    pub unit: String,
    state: DetailNutrientState,
}

impl DetailNutrient {
    pub fn state(&self) -> &DetailNutrientState {
        &self.state
    }

    pub fn coverage(&self) -> Coverage {
        self.state.coverage()
    }

    pub fn known_amount(&self) -> Option<Decimal> {
        self.state.known_amount()
    }

    pub fn reference_amount(&self) -> Option<Decimal> {
        self.state.reference_amount()
    }

    pub fn guidance_kind(&self) -> Guidance {
        self.state.guidance().kind()
    }

    pub fn status(&self) -> NutrientStatus {
        self.state.status()
    }
}

#[derive(Deserialize)]
struct DetailNutrientWire {
    code: String,
    #[serde(default)]
    name: String,
    section: Section,
    #[serde(deserialize_with = "optional_decimal")]
    known_amount: Option<Decimal>,
    unit: String,
    #[serde(deserialize_with = "optional_decimal")]
    reference_amount: Option<Decimal>,
    guidance_kind: Guidance,
    coverage: Coverage,
    status: NutrientStatus,
}

impl DetailNutrient {
    fn from_wire(wire: DetailNutrientWire) -> Result<Self, String> {
        let guidance = match (wire.guidance_kind, wire.reference_amount) {
            // Informational guidance never compares against a reference. Older
            // payloads that sent one were always displayed without it.
            (Guidance::Informational, _) => DetailGuidance::Informational,
            (Guidance::Adequacy, Some(reference)) if reference > Decimal::ZERO => {
                DetailGuidance::Adequacy(reference)
            }
            (Guidance::Maximum, Some(reference)) if reference > Decimal::ZERO => {
                DetailGuidance::Maximum(reference)
            }
            (Guidance::Adequacy, _) => {
                return Err("adequacy guidance requires a positive reference amount".into());
            }
            (Guidance::Maximum, _) => {
                return Err("maximum guidance requires a positive reference amount".into());
            }
        };
        let state = match (wire.coverage, wire.known_amount) {
            (Coverage::None, None) => DetailNutrientState::NoData(guidance),
            (Coverage::None, Some(_)) => {
                return Err("no-data coverage cannot have a known amount".into());
            }
            (Coverage::Partial, Some(known)) if known >= Decimal::ZERO => {
                DetailNutrientState::Partial { known, guidance }
            }
            (Coverage::Partial, None) => {
                return Err("partial coverage requires a known amount".into());
            }
            (Coverage::Partial, Some(_)) => {
                return Err("known amount cannot be negative".into());
            }
            (Coverage::Complete, Some(known)) if known >= Decimal::ZERO => {
                DetailNutrientState::Complete { known, guidance }
            }
            (Coverage::Complete, None) => {
                return Err("complete coverage requires a known amount".into());
            }
            (Coverage::Complete, Some(_)) => {
                return Err("known amount cannot be negative".into());
            }
        };
        if !status_matches(wire.status, &state) {
            return Err("status is inconsistent with nutrient guidance and coverage".into());
        }
        Ok(Self {
            code: wire.code,
            name: wire.name,
            section: wire.section,
            unit: wire.unit,
            state,
        })
    }
}

/// Older payloads sometimes paired partial adequacy coverage with the
/// complete-coverage below-reference status; both mean not reached and not
/// dangerous in the view, so normalise to the derived partial status. Any
/// other mismatch is rejected.
fn status_matches(status: NutrientStatus, state: &DetailNutrientState) -> bool {
    let derived = state.status();
    status == derived
        || matches!(
            (state, status, derived),
            (
                DetailNutrientState::Partial {
                    guidance: DetailGuidance::Adequacy(_),
                    ..
                },
                NutrientStatus::BelowReference,
                NutrientStatus::PartialData,
            )
        )
}

impl<'de> Deserialize<'de> for DetailNutrient {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Self::from_wire(DetailNutrientWire::deserialize(deserializer)?)
            .map_err(serde::de::Error::custom)
    }
}

/// Only an https page is shown as a source, by its host without `www.`.
pub fn source_page(raw: &str) -> Option<(String, String)> {
    let url = url::Url::parse(raw)
        .ok()
        .filter(|u| u.scheme() == "https")?;
    let host = url.host_str()?.trim_start_matches("www.").to_owned();
    Some((url.to_string(), host))
}
