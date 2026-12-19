use std::cmp::Ordering;

use chrono::{DateTime, NaiveDate, Utc};

use crate::catalog::domain::search_ranking::{SearchRank, SearchRecency};
use crate::catalog::domain::{ProductId, ProductSearchSpec};
use crate::journal::error::JournalError;
use crate::journal::meal::domain::MealId;

pub const DEFAULT_LIMIT: usize = 25;
pub const MAX_LIMIT: usize = 50;
/// Hard ceiling: rows past this index are never returned, however large the
/// result set is.
pub const MAX_RESULTS: usize = 200;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ItemSearchScope {
    All,
    History,
    MyFoods,
    MyMeals,
}

impl ItemSearchScope {
    /// None → All. Unknown values are a validation error.
    pub fn parse(input: Option<&str>) -> Result<Self, JournalError> {
        match input.unwrap_or("all") {
            "all" => Ok(Self::All),
            "history" => Ok(Self::History),
            "my_foods" => Ok(Self::MyFoods),
            "my_meals" => Ok(Self::MyMeals),
            other => Err(JournalError::Validation(format!(
                "unknown item search scope: {other}"
            ))),
        }
    }
}

/// Parsed paging parameters. `limit` is clamped to `1..=MAX_LIMIT` (default
/// `DEFAULT_LIMIT`); `offset` must be a non-negative integer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ItemSearchPaging {
    pub offset: usize,
    pub limit: usize,
}

impl ItemSearchPaging {
    pub fn parse(limit: Option<&str>, offset: Option<&str>) -> Result<Self, JournalError> {
        let limit = match limit {
            None => DEFAULT_LIMIT,
            Some(raw) => raw
                .trim()
                .parse::<i64>()
                .map_err(|_| JournalError::Validation("limit must be an integer".into()))?
                .clamp(1, MAX_LIMIT as i64) as usize,
        };
        let offset = match offset {
            None => 0,
            Some(raw) => {
                let parsed = raw.trim().parse::<i64>().map_err(|_| {
                    JournalError::Validation("offset must be a non-negative integer".into())
                })?;
                if parsed < 0 {
                    return Err(JournalError::Validation(
                        "offset must be a non-negative integer".into(),
                    ));
                }
                parsed as usize
            }
        };
        Ok(Self { offset, limit })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SearchHit {
    Product(ProductId),
    Meal(MealId),
}

pub fn has_filters(spec: &ProductSearchSpec) -> bool {
    !spec.include_categories.is_empty() || !spec.exclude_categories.is_empty()
}

/// Empty text, no filters, in a scope whose empty query lists everything.
pub fn is_browse(spec: &ProductSearchSpec, scope: ItemSearchScope) -> bool {
    matches!(scope, ItemSearchScope::MyFoods | ItemSearchScope::MyMeals)
        && spec.text.trim().is_empty()
        && !has_filters(spec)
}

/// Empty text and no filters in a scope that shows recents instead of a list.
pub fn is_empty_text_page(spec: &ProductSearchSpec, scope: ItemSearchScope) -> bool {
    matches!(scope, ItemSearchScope::All | ItemSearchScope::History)
        && spec.text.trim().is_empty()
        && !has_filters(spec)
}

/// Meals participate unless an include category filter is present (they have no
/// categories), and never in My Foods.
pub fn meals_included(spec: &ProductSearchSpec, scope: ItemSearchScope) -> bool {
    scope != ItemSearchScope::MyFoods && spec.include_categories.is_empty()
}

struct RankedHit {
    hit: SearchHit,
    rank: SearchRank,
    recency: Option<(NaiveDate, DateTime<Utc>)>,
    /// 0 for Meal, 1 for Product: meals sort first on an otherwise equal rank.
    kind_order: u8,
    id_bytes: [u8; 16],
}

impl RankedHit {
    fn new(hit: SearchHit, rank: SearchRank, recency: Option<(NaiveDate, DateTime<Utc>)>) -> Self {
        let (kind_order, id) = match hit {
            SearchHit::Meal(id) => (0, id.0),
            SearchHit::Product(id) => (1, id.0),
        };
        Self {
            hit,
            rank,
            recency,
            kind_order,
            id_bytes: *id.as_bytes(),
        }
    }

    /// (tier, similarity desc, kind, normalized name, id bytes).
    fn cmp_rank(&self, other: &Self) -> Ordering {
        self.rank
            .tier
            .cmp(&other.rank.tier)
            .then_with(|| other.rank.similarity.total_cmp(&self.rank.similarity))
            .then_with(|| self.kind_order.cmp(&other.kind_order))
            .then_with(|| self.rank.normalized_name.cmp(&other.rank.normalized_name))
            .then_with(|| self.id_bytes.cmp(&other.id_bytes))
    }

    /// (last log date desc, last logged at desc), then the rank order.
    fn cmp_history(&self, other: &Self) -> Ordering {
        other
            .recency
            .cmp(&self.recency)
            .then_with(|| self.cmp_rank(other))
    }
}

/// All-scope merge order: (tier, similarity desc, kind [Meal before Product],
/// normalized name, id bytes).
pub fn merge_ranked(
    products: Vec<(ProductId, SearchRank)>,
    meals: Vec<(MealId, SearchRank)>,
) -> Vec<SearchHit> {
    let mut entries = Vec::with_capacity(products.len() + meals.len());
    entries.extend(
        products
            .into_iter()
            .map(|(id, rank)| RankedHit::new(SearchHit::Product(id), rank, None)),
    );
    entries.extend(
        meals
            .into_iter()
            .map(|(id, rank)| RankedHit::new(SearchHit::Meal(id), rank, None)),
    );
    entries.sort_by(RankedHit::cmp_rank);
    entries.into_iter().map(|entry| entry.hit).collect()
}

/// History merge order: (last log date desc, last logged at desc, tier,
/// similarity desc, kind [Meal before Product], normalized name, id bytes).
pub fn merge_history(
    products: Vec<(ProductId, SearchRank, SearchRecency)>,
    meals: Vec<(MealId, SearchRank, NaiveDate, DateTime<Utc>)>,
) -> Vec<SearchHit> {
    let mut entries = Vec::with_capacity(products.len() + meals.len());
    entries.extend(products.into_iter().map(|(id, rank, recency)| {
        RankedHit::new(
            SearchHit::Product(id),
            rank,
            Some((recency.last_log_date(), recency.last_logged_at())),
        )
    }));
    entries.extend(meals.into_iter().map(|(id, rank, log_date, logged_at)| {
        RankedHit::new(SearchHit::Meal(id), rank, Some((log_date, logged_at)))
    }));
    entries.sort_by(RankedHit::cmp_history);
    entries.into_iter().map(|entry| entry.hit).collect()
}

/// Slice `[offset, offset + limit)` of `hits`, never past [`MAX_RESULTS`].
/// `next_offset` is `Some(offset + limit)` only while more rows remain inside
/// the ceiling.
pub fn page(hits: Vec<SearchHit>, offset: usize, limit: usize) -> (Vec<SearchHit>, Option<usize>) {
    let bounded_len = hits.len().min(MAX_RESULTS);
    let requested_end = offset.saturating_add(limit);
    let end = requested_end.min(bounded_len);
    let start = offset.min(end);
    let next_offset = (requested_end < bounded_len).then_some(requested_end);
    (hits[start..end].to_vec(), next_offset)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::domain::ProductName;
    use crate::catalog::domain::search_ranking::{
        HistorySearchCandidate, ProductSearchFields, ProductTier, SearchRank, SearchRecency,
        Similarity, TextMatcher, rank_catalog_scored, rank_history_scored, rank_names,
    };
    use uuid::Uuid;

    /// A rank with explicit tier/similarity so a tie-break test can make exactly
    /// one comparator key decide the order.
    fn rank(tier: ProductTier, similarity: f64, name: &str) -> SearchRank {
        SearchRank {
            tier,
            similarity: Similarity::new(similarity),
            normalized_name: TextMatcher::default().normalize(name),
        }
    }

    fn product_id(id: u128) -> ProductId {
        ProductId(Uuid::from_u128(id))
    }

    fn meal_id(id: u128) -> MealId {
        MealId(Uuid::from_u128(id))
    }

    fn product_hit(
        id: u128,
        name: &str,
        brand: Option<&str>,
        barcode: Option<&str>,
        query: &str,
    ) -> (SearchHit, SearchRank) {
        let fields = ProductSearchFields::new(
            product_id(id),
            ProductName::new(name).unwrap(),
            brand.map(str::to_owned),
            barcode.map(str::to_owned),
        );
        let mut ranked = rank_catalog_scored(query, vec![fields]);
        let (_, rank) = ranked.pop().expect("product should match query");
        (SearchHit::Product(product_id(id)), rank)
    }

    fn meal_hit(id: u128, name: &str, query: &str) -> (SearchHit, SearchRank) {
        let mut ranked = rank_names(query, vec![(meal_id(id), name.to_owned())]);
        let (_, rank) = ranked.pop().expect("meal should match query");
        (SearchHit::Meal(meal_id(id)), rank)
    }

    fn history_product_hit(
        id: u128,
        name: &str,
        query: &str,
        date: (i32, u32, u32),
        hour: u32,
    ) -> (SearchHit, SearchRank, SearchRecency) {
        let fields =
            ProductSearchFields::new(product_id(id), ProductName::new(name).unwrap(), None, None);
        let recency = SearchRecency::new(
            NaiveDate::from_ymd_opt(date.0, date.1, date.2).unwrap(),
            NaiveDate::from_ymd_opt(date.0, date.1, date.2)
                .unwrap()
                .and_hms_opt(hour, 0, 0)
                .unwrap()
                .and_utc(),
        );
        let candidate = HistorySearchCandidate::new(fields, vec![], recency);
        let mut ranked = rank_history_scored(query, vec![candidate]);
        let (_, rank, recency) = ranked.pop().expect("history product should match");
        (SearchHit::Product(product_id(id)), rank, recency)
    }

    fn history_meal_hit(
        id: u128,
        name: &str,
        query: &str,
        date: (i32, u32, u32),
        hour: u32,
    ) -> (SearchHit, SearchRank, NaiveDate, DateTime<Utc>) {
        let mut ranked = rank_names(query, vec![(meal_id(id), name.to_owned())]);
        let (_, rank) = ranked.pop().expect("history meal should match");
        let log_date = NaiveDate::from_ymd_opt(date.0, date.1, date.2).unwrap();
        let logged_at = log_date.and_hms_opt(hour, 0, 0).unwrap().and_utc();
        (SearchHit::Meal(meal_id(id)), rank, log_date, logged_at)
    }

    fn hits(count: usize) -> Vec<SearchHit> {
        (0..count)
            .map(|index| SearchHit::Product(product_id(index as u128 + 1)))
            .collect()
    }

    #[test]
    fn item_search_scope_parses_known_values_and_rejects_unknown() {
        assert_eq!(ItemSearchScope::parse(None).unwrap(), ItemSearchScope::All);
        assert_eq!(
            ItemSearchScope::parse(Some("all")).unwrap(),
            ItemSearchScope::All
        );
        assert_eq!(
            ItemSearchScope::parse(Some("history")).unwrap(),
            ItemSearchScope::History
        );
        assert_eq!(
            ItemSearchScope::parse(Some("my_foods")).unwrap(),
            ItemSearchScope::MyFoods
        );
        assert_eq!(
            ItemSearchScope::parse(Some("my_meals")).unwrap(),
            ItemSearchScope::MyMeals
        );
        for unknown in ["custom", "barcode", "bogus"] {
            assert!(matches!(
                ItemSearchScope::parse(Some(unknown)),
                Err(JournalError::Validation(_))
            ));
        }
    }

    #[test]
    fn has_filters_detects_include_and_exclude_categories() {
        assert!(!has_filters(&ProductSearchSpec::parse("")));
        assert!(!has_filters(&ProductSearchSpec::parse("milk")));
        assert!(has_filters(&ProductSearchSpec::parse("category:dairy")));
        assert!(has_filters(&ProductSearchSpec::parse("-category:dairy")));
        assert!(has_filters(&ProductSearchSpec::parse(
            "category:dairy milk"
        )));
    }

    #[test]
    fn browse_is_only_empty_text_without_filters_in_my_foods_and_my_meals() {
        for scope in [ItemSearchScope::MyFoods, ItemSearchScope::MyMeals] {
            assert!(is_browse(&ProductSearchSpec::parse(""), scope));
            assert!(is_browse(&ProductSearchSpec::parse("   "), scope));
            assert!(!is_browse(&ProductSearchSpec::parse("apple"), scope));
            assert!(!is_browse(
                &ProductSearchSpec::parse("category:dairy"),
                scope
            ));
            assert!(!is_browse(
                &ProductSearchSpec::parse("-category:dairy"),
                scope
            ));
        }
        for scope in [ItemSearchScope::All, ItemSearchScope::History] {
            assert!(!is_browse(&ProductSearchSpec::parse(""), scope));
        }
    }

    #[test]
    fn empty_text_without_filters_is_empty_page_only_in_all_and_history() {
        assert!(is_empty_text_page(
            &ProductSearchSpec::parse(""),
            ItemSearchScope::All
        ));
        assert!(is_empty_text_page(
            &ProductSearchSpec::parse(""),
            ItemSearchScope::History
        ));
        assert!(!is_empty_text_page(
            &ProductSearchSpec::parse("category:dairy"),
            ItemSearchScope::All
        ));
        assert!(!is_empty_text_page(
            &ProductSearchSpec::parse("-category:dairy"),
            ItemSearchScope::All
        ));
        for scope in [ItemSearchScope::MyFoods, ItemSearchScope::MyMeals] {
            assert!(!is_empty_text_page(&ProductSearchSpec::parse(""), scope));
        }
    }

    #[test]
    fn meals_included_follows_include_and_exclude_filter_rules() {
        for scope in [ItemSearchScope::All, ItemSearchScope::History] {
            assert!(meals_included(&ProductSearchSpec::parse("milk"), scope));
            assert!(meals_included(
                &ProductSearchSpec::parse("-category:dairy"),
                scope
            ));
            assert!(!meals_included(
                &ProductSearchSpec::parse("category:dairy"),
                scope
            ));
            assert!(!meals_included(
                &ProductSearchSpec::parse("milk category:dairy"),
                scope
            ));
        }
        assert!(meals_included(
            &ProductSearchSpec::parse(""),
            ItemSearchScope::MyMeals
        ));
        assert!(meals_included(
            &ProductSearchSpec::parse("porridge"),
            ItemSearchScope::MyMeals
        ));
        assert!(meals_included(
            &ProductSearchSpec::parse("-category:dairy"),
            ItemSearchScope::MyMeals
        ));
        assert!(!meals_included(
            &ProductSearchSpec::parse("category:dairy"),
            ItemSearchScope::MyMeals
        ));
        assert!(!meals_included(
            &ProductSearchSpec::parse("porridge category:dairy"),
            ItemSearchScope::MyMeals
        ));
        for input in ["", "milk", "category:dairy", "-category:dairy"] {
            assert!(!meals_included(
                &ProductSearchSpec::parse(input),
                ItemSearchScope::MyFoods
            ));
        }
    }

    #[test]
    fn parse_limit_defaults_to_25_and_clamps_to_1_through_50() {
        assert_eq!(ItemSearchPaging::parse(None, None).unwrap().limit, 25);
        assert_eq!(ItemSearchPaging::parse(Some("0"), None).unwrap().limit, 1);
        assert_eq!(ItemSearchPaging::parse(Some("1"), None).unwrap().limit, 1);
        assert_eq!(ItemSearchPaging::parse(Some("25"), None).unwrap().limit, 25);
        assert_eq!(ItemSearchPaging::parse(Some("50"), None).unwrap().limit, 50);
        assert_eq!(
            ItemSearchPaging::parse(Some("500"), None).unwrap().limit,
            50
        );
        assert_eq!(ItemSearchPaging::parse(Some("-5"), None).unwrap().limit, 1);
    }

    #[test]
    fn parse_offset_accepts_zero_and_rejects_negative_or_non_numeric() {
        assert_eq!(ItemSearchPaging::parse(None, None).unwrap().offset, 0);
        assert_eq!(ItemSearchPaging::parse(None, Some("0")).unwrap().offset, 0);
        assert_eq!(
            ItemSearchPaging::parse(None, Some("40")).unwrap().offset,
            40
        );
        for bad in ["-1", "abc", "1.5"] {
            assert!(matches!(
                ItemSearchPaging::parse(None, Some(bad)),
                Err(JournalError::Validation(_))
            ));
        }
        for bad in ["abc", "1.5"] {
            assert!(matches!(
                ItemSearchPaging::parse(Some(bad), None),
                Err(JournalError::Validation(_))
            ));
        }
    }

    #[test]
    fn merge_all_orders_equal_tier_meal_before_product() {
        let (product, product_rank) = product_hit(1, "Milk", None, None, "milk");
        let (meal, meal_rank) = meal_hit(2, "Milk", "milk");
        assert_eq!(
            merge_ranked(
                vec![(product_id(1), product_rank)],
                vec![(meal_id(2), meal_rank)]
            ),
            vec![meal, product]
        );
    }

    #[test]
    fn merge_all_orders_stronger_product_above_weaker_meal() {
        let (product, product_rank) = product_hit(1, "Milk", None, None, "milk");
        let (meal, meal_rank) = meal_hit(2, "Chocolate Milk", "milk");
        assert_eq!(
            merge_ranked(
                vec![(product_id(1), product_rank)],
                vec![(meal_id(2), meal_rank)]
            ),
            vec![product, meal]
        );
    }

    #[test]
    fn merge_all_orders_by_tier_before_similarity_and_kind() {
        // The product is the weaker text match but the stronger tier; the meal
        // wins on similarity and kind, so only the tier comparison can put the
        // product first.
        let product_rank = rank(ProductTier::NamePrefix, 0.4, "milk");
        let meal_rank = rank(ProductTier::NameSubstring, 0.9, "milk");
        assert_eq!(
            merge_ranked(
                vec![(product_id(1), product_rank)],
                vec![(meal_id(2), meal_rank)]
            ),
            vec![
                SearchHit::Product(product_id(1)),
                SearchHit::Meal(meal_id(2))
            ]
        );
    }

    #[test]
    fn merge_all_orders_by_similarity_before_kind_within_one_tier() {
        let product_rank = rank(ProductTier::NamePrefix, 0.9, "milk");
        let meal_rank = rank(ProductTier::NamePrefix, 0.4, "milk");
        assert_eq!(
            merge_ranked(
                vec![(product_id(1), product_rank)],
                vec![(meal_id(2), meal_rank)]
            ),
            vec![
                SearchHit::Product(product_id(1)),
                SearchHit::Meal(meal_id(2))
            ]
        );
    }

    #[test]
    fn merge_all_breaks_ties_by_similarity_then_normalized_name_then_id() {
        // Same tier and similarity: normalized name ascending.
        let (_, oat_a) = product_hit(1, "Oat A", None, None, "oat");
        let (_, oat_b) = product_hit(2, "Oat B", None, None, "oat");
        let merged = merge_ranked(
            vec![
                (product_id(2), oat_b.clone()),
                (product_id(1), oat_a.clone()),
            ],
            vec![],
        );
        assert_eq!(
            merged,
            vec![
                SearchHit::Product(product_id(1)),
                SearchHit::Product(product_id(2))
            ]
        );

        // Same tier, similarity and name: id ascending.
        let (_, high_id) = product_hit(10, "Oat", None, None, "oat");
        let (_, low_id) = product_hit(2, "Oat", None, None, "oat");
        let merged = merge_ranked(
            vec![(product_id(10), high_id), (product_id(2), low_id)],
            vec![],
        );
        assert_eq!(
            merged,
            vec![
                SearchHit::Product(product_id(2)),
                SearchHit::Product(product_id(10))
            ]
        );

        // Equal tier/similarity/name across kinds: meal first.
        let (meal, meal_rank) = meal_hit(3, "Oat", "oat");
        let (product, product_rank) = product_hit(4, "Oat", None, None, "oat");
        assert_eq!(
            merge_ranked(
                vec![(product_id(4), product_rank)],
                vec![(meal_id(3), meal_rank)]
            ),
            vec![meal, product]
        );
    }

    #[test]
    fn merge_history_orders_by_recency_across_both_kinds() {
        let (product, product_rank, product_recency) =
            history_product_hit(1, "Porridge", "porridge", (2026, 6, 1), 8);
        let (meal, meal_rank, log_date, logged_at) =
            history_meal_hit(2, "Chocolate Porridge", "porridge", (2026, 6, 2), 8);
        assert_eq!(
            merge_history(
                vec![(product_id(1), product_rank, product_recency)],
                vec![(meal_id(2), meal_rank, log_date, logged_at)],
            ),
            vec![meal, product]
        );
    }

    #[test]
    fn merge_history_orders_same_day_by_logged_at_before_rank_and_kind() {
        // The product is logged later on the same day even though the meal has
        // the stronger rank and kind.
        let log_date = NaiveDate::from_ymd_opt(2026, 6, 3).unwrap();
        let product_rank = rank(ProductTier::NameSubstring, 0.2, "milk");
        let meal_rank = rank(ProductTier::NamePrefix, 0.9, "milk");
        let product_recency =
            SearchRecency::new(log_date, log_date.and_hms_opt(20, 0, 0).unwrap().and_utc());
        let meal_logged_at = log_date.and_hms_opt(8, 0, 0).unwrap().and_utc();
        assert_eq!(
            merge_history(
                vec![(product_id(1), product_rank, product_recency)],
                vec![(meal_id(2), meal_rank, log_date, meal_logged_at)],
            ),
            vec![
                SearchHit::Product(product_id(1)),
                SearchHit::Meal(meal_id(2))
            ]
        );
    }

    #[test]
    fn merge_history_orders_equal_recency_by_tier_before_similarity_and_kind() {
        // Same date and time: the product's stronger tier beats the meal's
        // higher similarity and kind.
        let log_date = NaiveDate::from_ymd_opt(2026, 6, 3).unwrap();
        let logged_at = log_date.and_hms_opt(8, 0, 0).unwrap().and_utc();
        let product_rank = rank(ProductTier::NamePrefix, 0.4, "milk");
        let meal_rank = rank(ProductTier::NameSubstring, 0.9, "milk");
        assert_eq!(
            merge_history(
                vec![(
                    product_id(1),
                    product_rank,
                    SearchRecency::new(log_date, logged_at),
                )],
                vec![(meal_id(2), meal_rank, log_date, logged_at)],
            ),
            vec![
                SearchHit::Product(product_id(1)),
                SearchHit::Meal(meal_id(2))
            ]
        );
    }

    #[test]
    fn merge_history_orders_equal_recency_and_rank_by_kind() {
        // Same date, time, tier and similarity: meal before product.
        let log_date = NaiveDate::from_ymd_opt(2026, 6, 3).unwrap();
        let logged_at = log_date.and_hms_opt(8, 0, 0).unwrap().and_utc();
        let product_rank = rank(ProductTier::NamePrefix, 0.5, "milk");
        let meal_rank = rank(ProductTier::NamePrefix, 0.5, "milk");
        assert_eq!(
            merge_history(
                vec![(
                    product_id(1),
                    product_rank,
                    SearchRecency::new(log_date, logged_at),
                )],
                vec![(meal_id(2), meal_rank, log_date, logged_at)],
            ),
            vec![
                SearchHit::Meal(meal_id(2)),
                SearchHit::Product(product_id(1))
            ]
        );
    }

    #[test]
    fn merge_history_breaks_remaining_ties_by_id() {
        // Equal everything but ids: smaller id first.
        let log_date = NaiveDate::from_ymd_opt(2026, 6, 3).unwrap();
        let logged_at = log_date.and_hms_opt(8, 0, 0).unwrap().and_utc();
        let low_rank = rank(ProductTier::NamePrefix, 0.5, "milk");
        let high_rank = rank(ProductTier::NamePrefix, 0.5, "milk");
        assert_eq!(
            merge_history(
                vec![
                    (
                        product_id(9),
                        high_rank,
                        SearchRecency::new(log_date, logged_at),
                    ),
                    (
                        product_id(1),
                        low_rank,
                        SearchRecency::new(log_date, logged_at),
                    ),
                ],
                vec![],
            ),
            vec![
                SearchHit::Product(product_id(1)),
                SearchHit::Product(product_id(9))
            ]
        );
    }

    #[test]
    fn page_slice_returns_window_and_next_offset() {
        let all = hits(60);
        let (first, next) = page(all.clone(), 0, 25);
        assert_eq!(first, all[0..25]);
        assert_eq!(next, Some(25));

        let (second, next) = page(all.clone(), 25, 25);
        assert_eq!(second, all[25..50]);
        assert_eq!(next, Some(50));

        let (last, next) = page(all.clone(), 50, 25);
        assert_eq!(last, all[50..60]);
        assert_eq!(next, None);
    }

    #[test]
    fn page_slice_enforces_200_row_ceiling() {
        let all = hits(250);

        let (window, next) = page(all.clone(), 150, 50);
        assert_eq!(window, all[150..200]);
        assert_eq!(next, None);

        let (window, next) = page(all.clone(), 175, 25);
        assert_eq!(window, all[175..200]);
        assert_eq!(next, None);

        let (window, next) = page(all.clone(), 190, 25);
        assert_eq!(window, all[190..200]);
        assert_eq!(next, None);

        let (window, next) = page(all.clone(), 199, 25);
        assert_eq!(window, all[199..200]);
        assert_eq!(next, None);

        let (window, next) = page(all.clone(), 200, 25);
        assert!(window.is_empty());
        assert_eq!(next, None);

        let (window, next) = page(all.clone(), 175, 24);
        assert_eq!(window, all[175..199]);
        assert_eq!(next, Some(199));

        let (window, next) = page(all.clone(), 0, 50);
        assert_eq!(window.len(), 50);
        assert_eq!(next, Some(50));

        let (window, next) = page(all[0..10].to_vec(), 0, 25);
        assert_eq!(window.len(), 10);
        assert_eq!(next, None);
    }

    /// Counterpart of `benchmark_rank_catalog_13k_candidates` in
    /// `catalog/domain/search_ranking.rs` for the merged all-scope path.
    /// Run with:
    /// `cargo test --release item_search::domain -- --ignored --nocapture`.
    #[test]
    #[ignore = "manual performance check for merged all search (13k products + 2k meals)"]
    fn benchmark_item_search_all_13k_products_2k_meals() {
        use std::time::Instant;

        let products: Vec<ProductSearchFields> = (0..13_057)
            .map(|index| {
                ProductSearchFields::new(
                    product_id(index as u128 + 1),
                    ProductName::new(&format!("Catalog product {index}")).unwrap(),
                    None,
                    None,
                )
            })
            .collect();
        let meals: Vec<(MealId, String)> = (0..2_000)
            .map(|index| (meal_id(index as u128 + 1), format!("Meal {index}")))
            .collect();
        let query = "catalog product 9000";

        let started = Instant::now();
        let _ranked_products = rank_catalog_scored(query, products.clone());
        let product_only_elapsed = started.elapsed();

        let started = Instant::now();
        let ranked_products = rank_catalog_scored(query, products);
        let ranked_meals = rank_names(query, meals);
        let merged_hits = merge_ranked(ranked_products, ranked_meals);
        let merged_elapsed = started.elapsed();

        eprintln!("product-only: {product_only_elapsed:?}");
        eprintln!("merged all: {merged_elapsed:?}");

        for offset in [0, 50, 100, 150] {
            let started = Instant::now();
            let (page_hits, next_offset) = page(merged_hits.clone(), offset, 50);
            eprintln!("page offset {offset}: {:?}", started.elapsed());
            assert_eq!(page_hits.len(), 50);
            let expected_next = (offset + 50 < MAX_RESULTS).then_some(offset + 50);
            assert_eq!(next_offset, expected_next);
        }
    }
}
