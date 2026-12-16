use crate::db::DbPool;
use crate::shared::amount::Amount;
use chrono::{DateTime, TimeZone, Utc};
use uuid::Uuid;

use crate::catalog::domain::search_ranking::ProductSearchFields;
use crate::catalog::domain::*;
use crate::db::DbTimestamp;

use super::PgProductRepo;

fn timestamp(day: u32, hour: u32) -> DateTime<Utc> {
    Utc.with_ymd_and_hms(2026, 6, day, hour, 0, 0).unwrap()
}

fn custom_origin(user_id: Uuid) -> ProductOrigin {
    ProductOrigin::Custom { user_id }
}

fn serving(unit: &str, grams_per_unit: i64) -> ProductServing {
    ProductServing {
        unit: UnitCode(unit.to_owned()),
        grams_per_unit: Amount::from(grams_per_unit),
    }
}

#[allow(clippy::too_many_arguments)]
fn product_fixture(
    id: Uuid,
    origin: ProductOrigin,
    name: &str,
    brand: Option<&str>,
    categories: &[&str],
    default_quantity: Option<i64>,
    default_unit: Option<&str>,
    nutrients: Vec<ProductNutrient>,
    servings: Vec<ProductServing>,
    created_at: DateTime<Utc>,
    updated_at: DateTime<Utc>,
) -> Product {
    Product {
        id: ProductId(id),
        origin,
        visibility: ProductVisibility::Global,
        name: ProductName::new(name).expect("valid product name"),
        brand: brand.map(|brand| Brand(brand.to_owned())),
        categories: categories
            .iter()
            .map(|category| Category((*category).to_owned()))
            .collect(),
        default_quantity: default_quantity.map(Amount::from),
        default_unit: default_unit.map(|unit| UnitCode(unit.to_owned())),
        nutrients,
        servings,
        created_at,
        updated_at,
    }
}

async fn seed_identity_and_profile(pool: &DbPool, label: &str) -> Uuid {
    let identity_id = Uuid::new_v4();
    let user_id = Uuid::new_v4();

    sqlx::query(
        r#"
        INSERT INTO identities (
            id, username, password_hash, role, status, created_at, updated_at,
            session_security_stamp
        )
        VALUES ($1, $2, 'test-password-hash', 'user', 'active', $4, $4, $3)
        "#,
    )
    .bind(identity_id)
    .bind(format!("{label}-{identity_id}"))
    .bind(Uuid::new_v4())
    .bind(DbTimestamp::now())
    .execute(pool)
    .await
    .expect("seed identity");

    sqlx::query(
        r#"
        INSERT INTO user_profiles (id, identity_id, display_name, created_at, updated_at)
        VALUES ($1, $2, $3, $4, $4)
        "#,
    )
    .bind(user_id)
    .bind(identity_id)
    .bind(label)
    .bind(DbTimestamp::now())
    .execute(pool)
    .await
    .expect("seed user profile");

    user_id
}

async fn seed_product(pool: &DbPool, product: &Product) {
    sqlx::query(
        r#"
        INSERT INTO products (
            id, source, source_id, user_id, visibility, barcode, name, brand, categories,
            default_quantity, default_unit, created_at, updated_at
        )
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13)
        "#,
    )
    .bind(product.id.0)
    .bind(product.origin.source_code())
    .bind(product.origin.source_id())
    .bind(product.origin.owner_id())
    .bind(product.visibility.as_str())
    .bind(product.origin.barcode().map(|barcode| barcode.0.as_str()))
    .bind(product.name.as_str())
    .bind(product.brand.as_ref().map(|brand| brand.0.as_str()))
    .bind(
        product
            .categories
            .iter()
            .map(|category| category.0.clone())
            .collect::<Vec<_>>(),
    )
    .bind(product.default_quantity)
    .bind(product.default_unit.as_ref().map(|unit| unit.0.as_str()))
    .bind(DbTimestamp::from_datetime(product.created_at))
    .bind(DbTimestamp::from_datetime(product.updated_at))
    .execute(pool)
    .await
    .expect("seed product");

    // Child rows mirror the legacy array exactly (distinct nonblank),
    // as the Migration 1 backfill would produce.
    let mut seen_categories = std::collections::BTreeSet::new();
    for category in &product.categories {
        let value = &category.0;
        if value.trim().is_empty() || !seen_categories.insert(value.clone()) {
            continue;
        }
        sqlx::query("INSERT INTO product_categories (product_id, category) VALUES ($1, $2)")
            .bind(product.id.0)
            .bind(value.as_str())
            .execute(pool)
            .await
            .expect("seed product category");
    }

    for nutrient in &product.nutrients {
        let inserted = sqlx::query(
            r#"
            INSERT INTO product_nutrients (
                product_id, nutrient_id, amount_per_100g, source, confidence,
                created_at, updated_at
            )
            SELECT $1, id, $3, $4, $5, $6, $7
            FROM nutrients
            WHERE code = $2
            "#,
        )
        .bind(product.id.0)
        .bind(&nutrient.nutrient_code.0)
        .bind(nutrient.amount_per_100g.value())
        .bind(nutrient.source.as_deref())
        .bind(
            nutrient
                .confidence
                .as_ref()
                .map(|confidence| confidence.as_str()),
        )
        .bind(DbTimestamp::from_datetime(product.created_at))
        .bind(DbTimestamp::from_datetime(product.updated_at))
        .execute(pool)
        .await
        .expect("seed product nutrient");
        assert_eq!(
            inserted.rows_affected(),
            1,
            "seed nutrient code must exist: {}",
            nutrient.nutrient_code.0
        );
    }

    for (position, serving) in product.servings.iter().enumerate() {
        sqlx::query(
            r#"
            INSERT INTO product_servings (
                id, product_id, unit, grams_per_unit, position, created_at
            )
            VALUES ($1, $2, $3, $4, $5, $6)
            "#,
        )
        .bind(Uuid::new_v4())
        .bind(product.id.0)
        .bind(serving.unit.0.as_str())
        .bind(serving.grams_per_unit)
        .bind(position as i32)
        .bind(DbTimestamp::from_datetime(product.created_at))
        .execute(pool)
        .await
        .expect("seed product serving");
    }
}

async fn insert_serving_row(
    pool: &DbPool,
    product_id: Uuid,
    serving: &ProductServing,
    position: i32,
) {
    sqlx::query(
        r#"
        INSERT INTO product_servings (
            id, product_id, unit, grams_per_unit, position, created_at
        )
        VALUES ($1, $2, $3, $4, $5, $6)
        "#,
    )
    .bind(Uuid::new_v4())
    .bind(product_id)
    .bind(serving.unit.0.as_str())
    .bind(serving.grams_per_unit)
    .bind(position)
    .bind(DbTimestamp::now())
    .execute(pool)
    .await
    .expect("insert product serving row");
}

#[sqlx::test]
async fn serving_loads_return_position_order_without_normalizing(pool: DbPool) {
    let user_id = seed_identity_and_profile(&pool, "catalog-serving-order").await;
    let created_at = timestamp(2, 8);
    let product = product_fixture(
        Uuid::new_v4(),
        custom_origin(user_id),
        "Reversed serving product",
        None,
        &["zeta-serving", "alpha-serving"],
        None,
        None,
        vec![],
        vec![],
        created_at,
        created_at,
    );
    seed_product(&pool, &product).await;

    // Insert position 1 first so a query without ORDER BY returns the
    // physical insertion order and fails the position-order assertion.
    insert_serving_row(&pool, product.id.0, &serving("cup", 240), 1).await;
    insert_serving_row(&pool, product.id.0, &serving("slice", 30), 0).await;

    let expected_servings = vec![serving("slice", 30), serving("cup", 240)];
    let repository = PgProductRepo::new(pool.clone());

    let found = repository
        .find_by_id(product.id)
        .await
        .expect("find product by id")
        .expect("product exists");
    assert_eq!(
        found.servings, expected_servings,
        "find_by_id must return servings in position order without normalization"
    );

    let custom_foods = repository
        .list_custom_foods()
        .await
        .expect("list custom foods");
    assert_eq!(custom_foods.len(), 1, "one custom product is seeded");
    assert_eq!(
        custom_foods[0].servings, expected_servings,
        "list_custom_foods must return servings in position order without normalization"
    );

    // Categories attach sorted from the child table on both read paths.
    let sorted_categories = vec![
        Category("alpha-serving".into()),
        Category("zeta-serving".into()),
    ];
    assert_eq!(found.categories, sorted_categories);
    assert_eq!(custom_foods[0].categories, sorted_categories);
}

#[sqlx::test]
async fn history_candidates_use_latest_same_day_creation_time(pool: DbPool) {
    let user_id = seed_identity_and_profile(&pool, "catalog-history-recency").await;
    let created_at = timestamp(1, 8);
    let product = product_fixture(
        Uuid::new_v4(),
        custom_origin(user_id),
        "History Recency Product",
        None,
        &["history-recency", "aaa-history"],
        None,
        None,
        vec![],
        vec![],
        created_at,
        created_at,
    );
    seed_product(&pool, &product).await;

    let log_date = timestamp(10, 0).date_naive();
    let older = timestamp(10, 8);
    let newer = timestamp(10, 20);
    // Both updated_at values are earlier than the newest created_at, so a
    // MAX(updated_at) regression cannot pass this test.
    let updated_at = timestamp(10, 9);
    for (log_id, created_at) in [(Uuid::new_v4(), older), (Uuid::new_v4(), newer)] {
        sqlx::query(
            r#"
            INSERT INTO food_logs (
                id, user_id, log_date, meal_slot, device_timezone, item_product_id,
                item_name, quantity, unit, created_at, updated_at
            )
            VALUES ($1, $2, $3, 'breakfast', 'UTC', $4, $5, 100, 'g', $6, $7)
            "#,
        )
        .bind(log_id)
        .bind(user_id)
        .bind(log_date)
        .bind(product.id.0)
        .bind(product.name.as_str())
        .bind(DbTimestamp::from_datetime(created_at))
        .bind(DbTimestamp::from_datetime(updated_at))
        .execute(&pool)
        .await
        .expect("insert food log");
    }

    let candidates = PgProductRepo::new(pool)
        .search_history_candidates(
            &ProductSearchSpec::parse("category:history-recency"),
            user_id,
        )
        .await
        .expect("search history candidates");

    assert_eq!(candidates.len(), 1, "one product should have history");
    assert_eq!(
        candidates[0].categories(),
        &[
            Category("aaa-history".into()),
            Category("history-recency".into())
        ],
        "history candidate categories must attach sorted from the child table"
    );
    let recency = candidates[0].recency();
    assert_eq!(recency.last_log_date(), log_date);
    assert_eq!(recency.last_logged_at(), newer);
}

/// B1 divergence oracle: with the legacy array saying `legacy-cat`
/// and the child table saying `child-cat`, every read path (including
/// search filters, history candidates and category counts) must
/// follow the CHILD set. This catches any path still reading the
/// dual-written legacy array.
#[sqlx::test]
async fn reads_search_and_counts_source_from_child_categories_not_legacy_array(pool: DbPool) {
    let user_id = seed_identity_and_profile(&pool, "divergent-categories").await;
    let created_at = timestamp(3, 8);
    let repository = PgProductRepo::new(pool.clone());

    let custom = product_fixture(
        Uuid::new_v4(),
        custom_origin(user_id),
        "Divergent Custom",
        None,
        &["legacy-cat"],
        None,
        None,
        vec![],
        vec![],
        created_at,
        created_at,
    );
    seed_product(&pool, &custom).await;

    let external = product_fixture(
        Uuid::new_v4(),
        ProductOrigin::External {
            source: ExternalSource::Off,
            source_id: ExternalProductId::new("divergence-external").unwrap(),
            barcode: Some(Barcode("divergence-barcode".into())),
        },
        "Divergent External",
        None,
        &["legacy-cat"],
        None,
        None,
        vec![],
        vec![],
        created_at,
        created_at,
    );
    seed_product(&pool, &external).await;

    // Diverge: child rows say child-cat; legacy arrays still say legacy-cat.
    for product_id in [custom.id.0, external.id.0] {
        sqlx::query(
            "DELETE FROM product_categories WHERE product_id = $1 AND category = 'legacy-cat'",
        )
        .bind(product_id)
        .execute(&pool)
        .await
        .unwrap();
        sqlx::query(
            "INSERT INTO product_categories (product_id, category) VALUES ($1, 'child-cat')",
        )
        .bind(product_id)
        .execute(&pool)
        .await
        .unwrap();
    }
    let legacy: Vec<String> = sqlx::query_scalar("SELECT categories FROM products WHERE id = $1")
        .bind(custom.id.0)
        .fetch_one(&pool)
        .await
        .unwrap();
    assert_eq!(
        legacy,
        vec!["legacy-cat"],
        "fixture divergence precondition"
    );

    // Blank-named product WITH child rows: counts must skip it on the
    // name filter, not because it lacks categories (non-vacuous).
    let blank_id = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO products (id, source, source_id, visibility, name, categories, created_at, updated_at) \
         VALUES ($1, 'OFF', 'divergence-blank', 'global', '   ', ARRAY['blank-divergent-cat'], $2, $2)",
    )
    .bind(blank_id)
    .bind(DbTimestamp::from_datetime(created_at))
    .execute(&pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO product_categories (product_id, category) VALUES ($1, 'blank-divergent-cat')",
    )
    .bind(blank_id)
    .execute(&pool)
    .await
    .unwrap();

    // find_by_id / find_by_barcode / summaries / list_custom_foods.
    let by_id = repository
        .find_by_id(custom.id)
        .await
        .unwrap()
        .expect("custom exists");
    assert_eq!(by_id.categories, vec![Category("child-cat".into())]);

    let by_barcode = repository
        .find_by_barcode("divergence-barcode", None)
        .await
        .unwrap()
        .expect("external by barcode");
    assert_eq!(by_barcode.categories, vec![Category("child-cat".into())]);

    let summaries = repository
        .find_search_summaries(&[external.id, custom.id])
        .await
        .unwrap();
    assert_eq!(summaries.len(), 2);
    for summary in &summaries {
        assert_eq!(summary.categories, vec![Category("child-cat".into())]);
    }

    let custom_foods = repository.list_custom_foods().await.unwrap();
    let listed = custom_foods
        .iter()
        .find(|product| product.id == custom.id)
        .expect("custom in list_custom_foods");
    assert_eq!(listed.categories, vec![Category("child-cat".into())]);

    // Search include/exclude follow the child set.
    let spec = |include: &[&str], exclude: &[&str]| ProductSearchSpec {
        text: String::new(),
        include_categories: include
            .iter()
            .map(|value| Category((*value).to_owned()))
            .collect(),
        exclude_categories: exclude
            .iter()
            .map(|value| Category((*value).to_owned()))
            .collect(),
    };
    let ids_of =
        |candidates: &[ProductSearchFields]| candidates.iter().map(|c| c.id()).collect::<Vec<_>>();

    let included = repository
        .search_catalog_candidates(&spec(&["child-cat"], &[]), CatalogSearchScope::All)
        .await
        .unwrap();
    assert_eq!(
        ids_of(&included)
            .into_iter()
            .collect::<std::collections::HashSet<_>>(),
        std::collections::HashSet::from([custom.id, external.id]),
        "include child-cat must match both divergent products"
    );

    let legacy_included = repository
        .search_catalog_candidates(&spec(&["legacy-cat"], &[]), CatalogSearchScope::All)
        .await
        .unwrap();
    assert!(
        ids_of(&legacy_included)
            .iter()
            .all(|id| *id != custom.id && *id != external.id),
        "include legacy-cat must match neither divergent product"
    );

    let excluded_child = repository
        .search_catalog_candidates(&spec(&[], &["child-cat"]), CatalogSearchScope::All)
        .await
        .unwrap();
    assert!(
        ids_of(&excluded_child)
            .iter()
            .all(|id| *id != custom.id && *id != external.id),
        "exclude child-cat must remove both divergent products"
    );

    let excluded_legacy = repository
        .search_catalog_candidates(&spec(&[], &["legacy-cat"]), CatalogSearchScope::All)
        .await
        .unwrap();
    assert!(
        ids_of(&excluded_legacy).contains(&custom.id)
            && ids_of(&excluded_legacy).contains(&external.id),
        "exclude legacy-cat must keep both divergent products"
    );

    // History candidates follow the child set too.
    let log_date = timestamp(11, 0).date_naive();
    sqlx::query(
        "INSERT INTO food_logs (id, user_id, log_date, meal_slot, device_timezone, item_product_id, item_name, quantity, unit, created_at, updated_at) \
         VALUES ($1, $2, $3, 'breakfast', 'UTC', $4, $5, 100, 'g', $6, $6)",
    )
    .bind(Uuid::new_v4())
    .bind(user_id)
    .bind(log_date)
    .bind(custom.id.0)
    .bind(custom.name.as_str())
    .bind(DbTimestamp::from_datetime(timestamp(11, 9)))
    .execute(&pool)
    .await
    .unwrap();

    let history_child = repository
        .search_history_candidates(&spec(&["child-cat"], &[]), user_id)
        .await
        .unwrap();
    assert_eq!(history_child.len(), 1);
    assert_eq!(history_child[0].fields().id(), custom.id);
    assert_eq!(
        history_child[0].categories(),
        &[Category("child-cat".into())]
    );

    let history_legacy = repository
        .search_history_candidates(&spec(&["legacy-cat"], &[]), user_id)
        .await
        .unwrap();
    assert!(
        history_legacy.is_empty(),
        "history legacy-cat include must match nothing"
    );

    // Category counts follow the child set (and still skip blank names).
    let counts = repository.category_counts().await.unwrap();
    let by_value: std::collections::HashMap<String, i64> = counts
        .iter()
        .map(|count| (count.value().0.clone(), count.count()))
        .collect();
    assert_eq!(by_value.get("child-cat"), Some(&2));
    assert!(
        !by_value.contains_key("legacy-cat"),
        "counts must not see legacy arrays"
    );
    assert!(
        !by_value.contains_key("blank-divergent-cat"),
        "blank-named product with child rows must not be counted"
    );
}

fn sentinel(year: i32, micros: i64) -> DateTime<Utc> {
    Utc.with_ymd_and_hms(year, 1, 2, 3, 4, 5).unwrap() + chrono::Duration::microseconds(micros)
}

#[sqlx::test]
async fn create_persists_supplied_timestamps_exactly(pool: DbPool) {
    let user_id = seed_identity_and_profile(&pool, "catalog-sentinel-create").await;
    let created_at = sentinel(2020, 123_456);
    let updated_at = sentinel(2021, 654_321);
    let product = product_fixture(
        Uuid::new_v4(),
        custom_origin(user_id),
        "Sentinel create product",
        Some("SentinelCo"),
        &["zeta-sentinel", "alpha-sentinel"],
        Some(100),
        Some("g"),
        vec![ProductNutrient {
            nutrient_code: NutrientCode("ENERGY_KCAL".to_owned()),
            amount_per_100g: AmountPer100g::new(Amount::from(100)).unwrap(),
            unit: UnitCode("kcal".to_owned()),
            source: None,
            confidence: None,
        }],
        vec![serving("serving", 50)],
        created_at,
        updated_at,
    );

    let repository = PgProductRepo::new(pool.clone());
    repository.create(&product).await.expect("create product");

    let found = repository
        .find_by_id(product.id)
        .await
        .expect("find product by id")
        .expect("product exists");
    assert_eq!(
        found.created_at, created_at,
        "created_at must be the supplied value"
    );
    assert_eq!(
        found.updated_at, updated_at,
        "updated_at must be the supplied value"
    );
    assert_eq!(
        found.categories,
        vec![
            Category("alpha-sentinel".into()),
            Category("zeta-sentinel".into())
        ],
        "create must persist categories in the child table (read back sorted)"
    );

    // The legacy array is dual-written to the same sorted set.
    let legacy_categories: Vec<String> =
        sqlx::query_scalar("SELECT categories FROM products WHERE id = $1")
            .bind(product.id.0)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(legacy_categories, vec!["alpha-sentinel", "zeta-sentinel"]);
    let child_categories: Vec<String> = sqlx::query_scalar(
        "SELECT category FROM product_categories WHERE product_id = $1 ORDER BY category",
    )
    .bind(product.id.0)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(child_categories, vec!["alpha-sentinel", "zeta-sentinel"]);

    // Child rows supplied through the same call carry the product's
    // timestamps instead of a database clock/default.
    let nutrient_stamps: (DbTimestamp, DbTimestamp) = sqlx::query_as(
        "SELECT created_at, updated_at FROM product_nutrients WHERE product_id = $1",
    )
    .bind(product.id.0)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(nutrient_stamps.0, DbTimestamp::from_datetime(created_at));
    assert_eq!(nutrient_stamps.1, DbTimestamp::from_datetime(created_at));

    // The domain serving carries no id, so the app-minted id cannot be
    // known in advance; assert exactly one persisted row with a non-nil
    // id here, and rely on `db_seams` (defaults dropped) to prove the id
    // is app-supplied rather than database-generated. The update test
    // below additionally proves a fresh id is minted on reinsert.
    let serving_row: (Uuid, DbTimestamp) =
        sqlx::query_as("SELECT id, created_at FROM product_servings WHERE product_id = $1")
            .bind(product.id.0)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_ne!(
        serving_row.0,
        Uuid::nil(),
        "serving id must be supplied by the app"
    );
    let serving_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM product_servings WHERE product_id = $1")
            .bind(product.id.0)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(serving_count, 1);
    assert_eq!(serving_row.1, DbTimestamp::from_datetime(created_at));
}

#[sqlx::test]
async fn external_upsert_preserves_created_at_and_advances_updated_at_only_when_changed(
    pool: DbPool,
) {
    let stored_created = sentinel(2020, 111_111);
    let stored_updated = sentinel(2021, 222_222);
    let external_origin = || ProductOrigin::External {
        source: ExternalSource::Off,
        source_id: ExternalProductId::new("sentinel-upsert").unwrap(),
        barcode: Some(Barcode("424242".to_owned())),
    };
    let existing = product_fixture(
        Uuid::new_v4(),
        external_origin(),
        "Sentinel upsert food",
        Some("SentinelCo"),
        &["sentinel"],
        Some(100),
        Some("g"),
        vec![],
        vec![],
        stored_created,
        stored_updated,
    );
    seed_product(&pool, &existing).await;

    let repository = PgProductRepo::new(pool.clone());
    let read_stamps = |pool: &DbPool| {
        let pool = pool.clone();
        async move {
            sqlx::query_as::<_, (DbTimestamp, DbTimestamp)>(
                "SELECT created_at, updated_at FROM products WHERE source = 'OFF' AND source_id = 'sentinel-upsert'",
            )
            .fetch_one(&pool)
            .await
            .unwrap()
        }
    };

    // Identical payload with far-future incoming timestamps: nothing is
    // deemed changed, so both stored timestamps must be untouched. This
    // also proves the update path does not copy incoming timestamps.
    let future = sentinel(2999, 333_333);
    let identical = product_fixture(
        Uuid::new_v4(),
        external_origin(),
        "Sentinel upsert food",
        Some("SentinelCo"),
        &["sentinel"],
        Some(100),
        Some("g"),
        vec![],
        vec![],
        future,
        future,
    );
    let identical_result = repository
        .upsert_external_many(&ExternalProductBatch::new(vec![identical]).unwrap())
        .await
        .unwrap();
    assert_eq!(identical_result.created, 0);
    assert_eq!(
        identical_result.updated, 0,
        "unchanged payload must not count as updated"
    );
    let stamps = read_stamps(&pool).await;
    assert_eq!(stamps.0, DbTimestamp::from_datetime(stored_created));
    assert_eq!(stamps.1, DbTimestamp::from_datetime(stored_updated));

    // Changed payload: created_at is preserved, updated_at advances to the
    // upsert's hoisted transaction timestamp (real now, well before 2999).
    let changed = product_fixture(
        Uuid::new_v4(),
        external_origin(),
        "Sentinel upsert food v2",
        Some("SentinelCo"),
        &["sentinel"],
        Some(100),
        Some("g"),
        vec![ProductNutrient {
            nutrient_code: NutrientCode("ENERGY_KCAL".to_owned()),
            amount_per_100g: AmountPer100g::new(Amount::from(120)).unwrap(),
            unit: UnitCode("kcal".to_owned()),
            source: None,
            confidence: None,
        }],
        vec![serving("cup", 200)],
        future,
        future,
    );
    let changed_result = repository
        .upsert_external_many(&ExternalProductBatch::new(vec![changed]).unwrap())
        .await
        .unwrap();
    assert_eq!(changed_result.created, 0);
    assert_eq!(changed_result.updated, 1);
    let stamps = read_stamps(&pool).await;
    assert_eq!(
        stamps.0,
        DbTimestamp::from_datetime(stored_created),
        "upsert must preserve the stored created_at"
    );
    assert!(
        stamps.1 > DbTimestamp::from_datetime(stored_updated),
        "changed upsert must advance updated_at past the stored value"
    );
    assert!(
        stamps.1 < DbTimestamp::from_datetime(future),
        "updated_at must be the bound transaction timestamp, not the incoming product timestamp"
    );

    // Coherence: replaced child rows carry that same transaction
    // timestamp as the parent's new updated_at.
    let product_id: Uuid = sqlx::query_scalar(
        "SELECT id FROM products WHERE source = 'OFF' AND source_id = 'sentinel-upsert'",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    let child_nutrient_stamps: (DbTimestamp, DbTimestamp) = sqlx::query_as(
        "SELECT created_at, updated_at FROM product_nutrients WHERE product_id = $1",
    )
    .bind(product_id)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(child_nutrient_stamps.0, stamps.1);
    assert_eq!(child_nutrient_stamps.1, stamps.1);
    let serving_created: DbTimestamp =
        sqlx::query_scalar("SELECT created_at FROM product_servings WHERE product_id = $1")
            .bind(product_id)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(serving_created, stamps.1);
}

#[sqlx::test]
async fn update_persists_supplied_updated_at_and_preserves_created_at(pool: DbPool) {
    let user_id = seed_identity_and_profile(&pool, "catalog-sentinel-update").await;
    let created_at = sentinel(2020, 111_222);
    let first_updated_at = sentinel(2021, 333_444);
    let product = product_fixture(
        Uuid::new_v4(),
        custom_origin(user_id),
        "Sentinel update product",
        Some("SentinelCo"),
        &["sentinel"],
        Some(100),
        Some("g"),
        vec![ProductNutrient {
            nutrient_code: NutrientCode("ENERGY_KCAL".to_owned()),
            amount_per_100g: AmountPer100g::new(Amount::from(100)).unwrap(),
            unit: UnitCode("kcal".to_owned()),
            source: None,
            confidence: None,
        }],
        vec![serving("serving", 50)],
        created_at,
        first_updated_at,
    );
    let repository = PgProductRepo::new(pool.clone());
    repository.create(&product).await.unwrap();
    let serving_id_before: Uuid =
        sqlx::query_scalar("SELECT id FROM product_servings WHERE product_id = $1")
            .bind(product.id.0)
            .fetch_one(&pool)
            .await
            .unwrap();

    let second_updated_at = sentinel(2022, 555_666);
    let mut updated = product.clone();
    updated.name = ProductName::new("Sentinel update product v2").unwrap();
    updated.updated_at = second_updated_at;
    updated.categories = vec![Category("updated-cat".into()), Category("alpha-cat".into())];
    repository.update(&updated).await.unwrap();

    let found = repository
        .find_by_id(product.id)
        .await
        .unwrap()
        .expect("product exists");
    assert_eq!(
        found.created_at, created_at,
        "update must not change created_at"
    );
    assert_eq!(
        found.updated_at, second_updated_at,
        "update must persist the supplied updated_at exactly"
    );
    assert_eq!(
        found.categories,
        vec![Category("alpha-cat".into()), Category("updated-cat".into())],
        "update must replace child category rows (read back sorted)"
    );

    // Child rows and the dual-written legacy array carry exactly the
    // new sorted set; the previously stored "sentinel" category is gone.
    let child_categories: Vec<String> = sqlx::query_scalar(
        "SELECT category FROM product_categories WHERE product_id = $1 ORDER BY category",
    )
    .bind(product.id.0)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(child_categories, vec!["alpha-cat", "updated-cat"]);
    let legacy_categories: Vec<String> =
        sqlx::query_scalar("SELECT categories FROM products WHERE id = $1")
            .bind(product.id.0)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(legacy_categories, vec!["alpha-cat", "updated-cat"]);

    // Reinserted children carry the supplied updated_at, and the serving
    // gets a freshly minted id (the old row is gone).
    let nutrient_stamps: (DbTimestamp, DbTimestamp) = sqlx::query_as(
        "SELECT created_at, updated_at FROM product_nutrients WHERE product_id = $1",
    )
    .bind(product.id.0)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(
        nutrient_stamps.0,
        DbTimestamp::from_datetime(second_updated_at)
    );
    assert_eq!(
        nutrient_stamps.1,
        DbTimestamp::from_datetime(second_updated_at)
    );
    let serving_after: (Uuid, DbTimestamp) =
        sqlx::query_as("SELECT id, created_at FROM product_servings WHERE product_id = $1")
            .bind(product.id.0)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(
        serving_after.1,
        DbTimestamp::from_datetime(second_updated_at)
    );
    assert_ne!(
        serving_after.0, serving_id_before,
        "update must mint a fresh serving id for the reinserted row"
    );
}
