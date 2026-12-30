use crate::{
    ctx::Session,
    date::{LocalDate, Month},
    model::{LogId, MealId, MealSlot, ProductId, Role, UserId},
};
use url::{Url, form_urlencoded};

#[derive(Clone, Debug, PartialEq)]
pub enum Route {
    Root,
    Setup,
    Login,
    Admin,
    AdminCreateUser,
    AdminEditUser(UserId),
    Diary {
        date: Option<LocalDate>,
        calendar: Option<Month>,
    },
    Calendar(Option<Month>),
    Details(Option<LocalDate>),
    Goals {
        date: Option<LocalDate>,
        calendar: Option<Month>,
    },
    DiarySettings,
    Library,
    Settings,
    ApiKeys,
    ApiKeyCreate,
    LogEntry {
        id: LogId,
        date: Option<LocalDate>,
    },
    AdHocLog {
        date: Option<LocalDate>,
        slot: Option<MealSlot>,
        barcode: Option<String>,
    },
    Chat,
    Search {
        date: Option<LocalDate>,
        slot: Option<MealSlot>,
    },
    Food {
        id: ProductId,
        date: Option<LocalDate>,
        slot: Option<MealSlot>,
        note: Option<String>,
    },
    CustomFoods,
    CustomFoodCreate,
    CustomFoodEdit(ProductId),
    CustomFood(ProductId),
    Meals,
    MealCreate,
    MealEdit(MealId),
    Meal {
        id: MealId,
        date: Option<LocalDate>,
        slot: Option<MealSlot>,
    },
    NotFound,
}

impl Route {
    pub fn parse(raw: &str) -> Self {
        let base = Url::parse("https://calco.invalid").expect("constant url");
        let Ok(url) = base.join(raw) else {
            return Self::NotFound;
        };
        // `new` and `custom` are pages, so an id spelled that way arrives escaped and only the raw
        // segment can tell the two apart.
        let raw_segments: Vec<&str> = url.path().split('/').filter(|s| !s.is_empty()).collect();
        let decode = |s: &str| {
            let pair = format!("k={}", s.replace('+', "%2B"));
            form_urlencoded::parse(pair.as_bytes())
                .next()
                .map(|(_, v)| v.into_owned())
                .unwrap_or_default()
        };
        let query = |name: &str| {
            url.query_pairs()
                .find(|(k, _)| k == name)
                .map(|(_, v)| v.into_owned())
        };
        let date = || query("date").and_then(|d| d.parse().ok());
        let slot = || query("meal_slot").and_then(|s| MealSlot::parse(&s));
        let month = |name| query(name).and_then(|m| m.parse().ok());
        match raw_segments.as_slice() {
            [] => Self::Root,
            ["setup"] => Self::Setup,
            ["login"] => Self::Login,
            ["admin"] => Self::Admin,
            ["admin", "users", "new"] => Self::AdminCreateUser,
            ["admin", "users", id, "edit"] => Self::AdminEditUser(decode(id).into()),
            ["home"] => Self::Diary {
                date: date(),
                calendar: month("calendar_month"),
            },
            ["calendar"] => Self::Calendar(month("month")),
            ["details"] => Self::Details(date()),
            ["settings", "goals"] => Self::Goals {
                date: date(),
                calendar: month("calendar_month"),
            },
            ["settings", "diary"] => Self::DiarySettings,
            ["library"] => Self::Library,
            ["settings"] => Self::Settings,
            ["settings", "api-keys"] => Self::ApiKeys,
            ["settings", "api-keys", "new"] => Self::ApiKeyCreate,
            ["logs", "new", "ad-hoc"] => Self::AdHocLog {
                date: date(),
                slot: slot(),
                barcode: query("barcode"),
            },
            ["ai"] => Self::Chat,
            ["logs", id] => Self::LogEntry {
                id: decode(id).into(),
                date: date(),
            },
            ["search"] => Self::Search {
                date: date(),
                slot: slot(),
            },
            ["foods", "custom"] => Self::CustomFoods,
            ["foods", "custom", "new"] => Self::CustomFoodCreate,
            ["foods", "custom", id, "edit"] => Self::CustomFoodEdit(decode(id).into()),
            ["foods", "custom", id] => Self::CustomFood(decode(id).into()),
            ["foods", id] => Self::Food {
                id: decode(id).into(),
                date: date(),
                slot: slot(),
                note: query("lookup_note"),
            },
            ["meals"] => Self::Meals,
            ["meals", "new"] => Self::MealCreate,
            ["meals", id, "edit"] => Self::MealEdit(decode(id).into()),
            ["meals", id] => Self::Meal {
                id: decode(id).into(),
                date: date(),
                slot: slot(),
            },
            _ => Self::NotFound,
        }
    }

    pub fn path(&self) -> String {
        let day = |d: &Option<LocalDate>| ("date", d.map(|d| d.to_string()));
        let meal = |s: &Option<MealSlot>| ("meal_slot", s.map(|s| s.code().to_owned()));
        match self {
            Self::Root | Self::NotFound => "/".into(),
            Self::Setup => "/setup".into(),
            Self::Login => "/login".into(),
            Self::Admin => "/admin".into(),
            Self::AdminCreateUser => "/admin/users/new".into(),
            Self::AdminEditUser(id) => format!("/admin/users/{}/edit", segment(id.as_str())),
            Self::Diary { date, calendar } => with_query(
                "/home",
                [
                    day(date),
                    ("calendar_month", calendar.map(|m| m.to_string())),
                ],
            ),
            Self::Calendar(month) => {
                with_query("/calendar", [("month", month.map(|m| m.to_string()))])
            }
            Self::Details(date) => with_query("/details", [day(date)]),
            Self::Goals { date, calendar } => with_query(
                "/settings/goals",
                [
                    day(date),
                    ("calendar_month", calendar.map(|m| m.to_string())),
                ],
            ),
            Self::DiarySettings => "/settings/diary".into(),
            Self::Library => "/library".into(),
            Self::Settings => "/settings".into(),
            Self::ApiKeys => "/settings/api-keys".into(),
            Self::ApiKeyCreate => "/settings/api-keys/new".into(),
            Self::LogEntry { id, date } => {
                with_query(&format!("/logs/{}", segment(id.as_str())), [day(date)])
            }
            Self::AdHocLog {
                date,
                slot,
                barcode,
            } => with_query(
                "/logs/new/ad-hoc",
                [day(date), meal(slot), ("barcode", barcode.clone())],
            ),
            Self::Chat => "/ai".into(),
            Self::Search { date, slot } => with_query("/search", [day(date), meal(slot)]),
            Self::Food {
                id,
                date,
                slot,
                note,
            } => with_query(
                &format!("/foods/{}", segment(id.as_str())),
                [day(date), meal(slot), ("lookup_note", note.clone())],
            ),
            Self::CustomFoods => "/foods/custom".into(),
            Self::CustomFoodCreate => "/foods/custom/new".into(),
            Self::CustomFoodEdit(id) => format!("/foods/custom/{}/edit", segment(id.as_str())),
            Self::CustomFood(id) => format!("/foods/custom/{}", segment(id.as_str())),
            Self::Meals => "/meals".into(),
            Self::MealCreate => "/meals/new".into(),
            Self::MealEdit(id) => format!("/meals/{}/edit", segment(id.as_str())),
            Self::Meal { id, date, slot } => with_query(
                &format!("/meals/{}", segment(id.as_str())),
                [day(date), meal(slot)],
            ),
        }
    }

    /// The top-level tab a page belongs to.
    pub fn tab(&self) -> Tab {
        match self {
            Self::Admin | Self::AdminCreateUser | Self::AdminEditUser(_) => Tab::Admin,
            Self::Library
            | Self::CustomFoods
            | Self::CustomFoodCreate
            | Self::CustomFoodEdit(_)
            | Self::CustomFood(_)
            | Self::Meals
            | Self::MealCreate
            | Self::MealEdit(_)
            | Self::Meal { .. } => Tab::Library,
            Self::Settings | Self::ApiKeys | Self::ApiKeyCreate => Tab::Settings,
            Self::Chat => Tab::Chat,
            Self::Setup | Self::Login | Self::NotFound => Tab::None,
            _ => Tab::Diary,
        }
    }

    /// A page nothing lies under, so opening it drops what was open.
    pub fn is_root(&self) -> bool {
        matches!(
            self,
            Self::Diary { calendar: None, .. }
                | Self::Library
                | Self::Settings
                | Self::Admin
                | Self::Chat
                | Self::Login
                | Self::Setup
        )
    }

    /// The page a link to this one opens beside it.
    pub fn context(&self) -> Option<Self> {
        let diary = |date: &Option<LocalDate>| {
            date.map(|_| Self::Diary {
                date: *date,
                calendar: None,
            })
        };
        match self {
            Self::Details(date) => Some(Self::Diary {
                date: *date,
                calendar: None,
            }),
            Self::Diary {
                calendar: Some(month),
                ..
            } => Some(Self::Calendar(Some(*month))),
            Self::Search { date, .. } | Self::Food { date, .. } => diary(date),
            Self::CustomFood(_) => Some(Self::CustomFoods),
            Self::Meal { .. } => Some(Self::Meals),
            _ => None,
        }
    }

    /// Whether a wide layout shows this page beside the one it was opened from.
    pub fn is_detail(&self) -> bool {
        self.context().is_some() || matches!(self, Self::Food { .. })
    }

    /// Whether a wide layout can keep this page on the left.
    pub fn stays_beside(&self) -> bool {
        matches!(
            self,
            Self::Diary { .. }
                | Self::Calendar(_)
                | Self::Search { .. }
                | Self::CustomFoods
                | Self::Meals
        )
    }

    pub fn title_key(&self) -> &'static str {
        match self {
            Self::Root | Self::Diary { .. } => "TitleDiary",
            Self::Setup => "TitleSetup",
            Self::Login => "TitleLogin",
            Self::Admin => "TitleAdmin",
            Self::AdminCreateUser => "TitleCreateUser",
            Self::AdminEditUser(_) => "TitleEditUser",
            Self::Calendar(_) => "TitleCalendar",
            Self::Details(_) => "TitleNutritionDetails",
            Self::Goals { .. } => "TitleGoals",
            Self::DiarySettings => "TitleDiarySettings",
            Self::Library => "TitleLibrary",
            Self::Settings => "TitleSettings",
            Self::ApiKeys | Self::ApiKeyCreate => "TitleApiKeys",
            Self::LogEntry { .. } => "TitleEditLog",
            Self::AdHocLog { .. } => "TitleManualFoodLog",
            Self::Chat => "TitleAi",
            Self::Search { .. } => "TitleSearchFoods",
            Self::Food { .. } => "TitleLogFood",
            Self::CustomFoods => "TitleMyFoods",
            Self::CustomFoodCreate => "TitleCreateFood",
            Self::CustomFoodEdit(_) => "TitleEditFood",
            Self::CustomFood(_) => "TitleFood",
            Self::Meals => "TitleMyMeals",
            Self::MealCreate => "TitleCreateMeal",
            Self::MealEdit(_) => "TitleEditMeal",
            Self::Meal { .. } => "TitleMeal",
            Self::NotFound => "RingoTitleNotFound",
        }
    }
}

#[derive(facet::Facet, Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[repr(C)]
pub enum AppTab {
    None,
    Diary,
    Library,
    Chat,
    Settings,
    Admin,
}
/// Shells already have a `Tab`.
pub type Tab = AppTab;

fn segment(id: &str) -> String {
    let encoded = encode(id);
    match encoded.as_str() {
        "new" => "%6Eew".into(),
        "custom" => "%63ustom".into(),
        _ => encoded,
    }
}

fn encode(value: &str) -> String {
    form_urlencoded::byte_serialize(value.as_bytes())
        .collect::<String>()
        .replace('+', "%20")
}

fn with_query<const N: usize>(path: &str, params: [(&str, Option<String>); N]) -> String {
    let query: Vec<String> = params
        .into_iter()
        .filter_map(|(k, v)| Some(format!("{k}={}", encode(&v?))))
        .collect();
    if query.is_empty() {
        path.into()
    } else {
        format!("{path}?{}", query.join("&"))
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum Access {
    Render,
    Redirect(Route),
    Hold,
}

pub fn access(session: &Session, admin_exists: Option<bool>, route: &Route) -> Access {
    let go = |to: Route| {
        if *route == to {
            Access::Render
        } else {
            Access::Redirect(to)
        }
    };
    let home = Route::Diary {
        date: None,
        calendar: None,
    };
    match (session, admin_exists) {
        (Session::Loading, _) | (_, None) => Access::Hold,
        (_, Some(false)) => go(Route::Setup),
        (Session::SignedOut, _) => go(Route::Login),
        (Session::SignedIn(login), _) => match route {
            Route::Root | Route::Setup | Route::Login => Access::Redirect(home),
            _ if route.tab() == Tab::Admin && login.identity.role != Role::Admin => {
                Access::Redirect(home)
            }
            _ => Access::Render,
        },
    }
}
