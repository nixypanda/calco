use crate::db::DbPool;
use crate::shared::amount::Amount;
use chrono::{DateTime, TimeZone, Utc};
use uuid::Uuid;

use crate::catalog::domain::search_ranking::ProductSearchFields;
use crate::catalog::domain::*;
use crate::db::DbTimestamp;

use super::{PRODUCT_LOAD_BATCH_SIZE, SqliteProductRepo};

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
            id, source, source_id, user_id, visibility, barcode, name, brand,
            default_quantity, default_unit, created_at, updated_at
        )
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12)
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
    .bind(product.default_quantity)
    .bind(product.default_unit.as_ref().map(|unit| unit.0.as_str()))
    .bind(DbTimestamp::from_datetime(product.created_at))
    .bind(DbTimestamp::from_datetime(product.updated_at))
    .execute(pool)
    .await
    .expect("seed product");

    // Seed child category rows (distinct nonblank exact strings).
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

#[sqlx::test(migrations = "migrations/sqlite")]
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
    let repository = SqliteProductRepo::new(pool.clone());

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

    // Categories attach sorted in Rust byte order on both read paths.
    let sorted_categories = vec![
        Category("alpha-serving".into()),
        Category("zeta-serving".into()),
    ];
    assert_eq!(found.categories, sorted_categories);
    assert_eq!(custom_foods[0].categories, sorted_categories);
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn list_search_candidates_by_ids_returns_sorted_categories(pool: DbPool) {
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

    // The recency half of this test's old assertions (MAX(log_date) and
    // MAX(created_at) computed independently of updated_at) now lives in the
    // journal `list_product_recency_by_user` tests; catalog only attaches
    // categories to already-fetched ids.
    let candidates = SqliteProductRepo::new(pool)
        .list_search_candidates_by_ids(
            &ProductSearchSpec::parse("category:history-recency"),
            &[product.id],
        )
        .await
        .expect("list search candidates by ids");

    assert_eq!(candidates.len(), 1, "one product should match");
    assert_eq!(candidates[0].0.id(), product.id);
    assert_eq!(
        candidates[0].1,
        vec![
            Category("aaa-history".into()),
            Category("history-recency".into())
        ],
        "categories must attach sorted in Rust byte order"
    );
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn list_search_candidates_by_ids_applies_category_filters_and_skips_deleted_and_unknown(
    pool: DbPool,
) {
    let user_id = seed_identity_and_profile(&pool, "catalog-by-ids").await;
    let created_at = timestamp(4, 8);
    let repository = SqliteProductRepo::new(pool.clone());

    let fixture = |name: &str, categories: &[&str]| {
        product_fixture(
            Uuid::new_v4(),
            custom_origin(user_id),
            name,
            None,
            categories,
            None,
            None,
            vec![],
            vec![],
            created_at,
            created_at,
        )
    };
    let alpha_beta = fixture("Alpha Beta", &["alpha", "beta"]);
    let beta_only = fixture("Beta Only", &["beta"]);
    let gamma = fixture("Gamma", &["gamma"]);
    let deleted = fixture("Deleted Alpha", &["alpha"]);
    for product in [&alpha_beta, &beta_only, &gamma, &deleted] {
        seed_product(&pool, product).await;
    }
    sqlx::query("UPDATE products SET deleted_at = $1 WHERE id = $2")
        .bind(DbTimestamp::from_datetime(created_at))
        .bind(deleted.id.0)
        .execute(&pool)
        .await
        .expect("soft-delete product");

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
    let ids_for = |rows: &[(ProductSearchFields, Vec<Category>)]| {
        rows.iter()
            .map(|(fields, _)| fields.id())
            .collect::<std::collections::HashSet<_>>()
    };
    let ids = [
        alpha_beta.id,
        beta_only.id,
        gamma.id,
        deleted.id,
        ProductId(Uuid::new_v4()),
    ];

    let all = repository
        .list_search_candidates_by_ids(&spec(&[], &[]), &ids)
        .await
        .unwrap();
    assert_eq!(
        ids_for(&all),
        std::collections::HashSet::from([alpha_beta.id, beta_only.id, gamma.id]),
        "deleted and unknown ids must be dropped"
    );

    let included = repository
        .list_search_candidates_by_ids(&spec(&["alpha"], &[]), &ids)
        .await
        .unwrap();
    assert_eq!(
        ids_for(&included),
        std::collections::HashSet::from([alpha_beta.id]),
        "the deleted alpha product must stay excluded"
    );

    let excluded = repository
        .list_search_candidates_by_ids(&spec(&[], &["beta"]), &ids)
        .await
        .unwrap();
    assert_eq!(
        ids_for(&excluded),
        std::collections::HashSet::from([gamma.id])
    );

    let alpha_row = all
        .iter()
        .find(|(fields, _)| fields.id() == alpha_beta.id)
        .expect("alpha row present");
    assert_eq!(
        alpha_row.1,
        vec![Category("alpha".into()), Category("beta".into())],
        "categories must attach sorted in Rust byte order"
    );
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn list_search_candidates_by_ids_returns_empty_for_empty_ids(pool: DbPool) {
    let repository = SqliteProductRepo::new(pool.clone());
    pool.close().await;

    let rows = repository
        .list_search_candidates_by_ids(&ProductSearchSpec::parse(""), &[])
        .await
        .expect("empty ids must return an empty result");
    assert!(rows.is_empty());
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn list_search_candidates_by_ids_queries_every_chunk(pool: DbPool) {
    let user_id = seed_identity_and_profile(&pool, "catalog-by-ids-chunks").await;
    let created_at = timestamp(5, 8);
    let fixture = |name: &str| {
        product_fixture(
            Uuid::new_v4(),
            custom_origin(user_id),
            name,
            None,
            &["chunk-cat"],
            None,
            None,
            vec![],
            vec![],
            created_at,
            created_at,
        )
    };
    let p1 = fixture("Chunk One");
    let p2 = fixture("Chunk Two");
    for product in [&p1, &p2] {
        seed_product(&pool, product).await;
    }

    // p1 lands in the first chunk, p2 in the second, and p1 repeats across
    // chunks: this only returns both rows once when every chunk is queried
    // into one shared result and ids are deduped first.
    let mut ids = vec![p1.id];
    ids.extend((0..PRODUCT_LOAD_BATCH_SIZE).map(|_| ProductId(Uuid::new_v4())));
    ids.push(p2.id);
    ids.push(p1.id);

    let rows = SqliteProductRepo::new(pool)
        .list_search_candidates_by_ids(&ProductSearchSpec::parse(""), &ids)
        .await
        .unwrap();

    let returned: std::collections::HashSet<ProductId> =
        rows.iter().map(|(fields, _)| fields.id()).collect();
    assert_eq!(
        returned,
        std::collections::HashSet::from([p1.id, p2.id]),
        "both products must be found across chunks"
    );
    assert_eq!(rows.len(), 2, "each product must be returned exactly once");
}

/// Reads, search filters, history candidates and category counts follow
/// the child-table category set.
#[sqlx::test(migrations = "migrations/sqlite")]
async fn reads_search_and_counts_source_from_child_categories(pool: DbPool) {
    let user_id = seed_identity_and_profile(&pool, "child-categories").await;
    let created_at = timestamp(3, 8);
    let repository = SqliteProductRepo::new(pool.clone());

    let custom = product_fixture(
        Uuid::new_v4(),
        custom_origin(user_id),
        "Child-Cat Custom",
        None,
        &["child-cat"],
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
            source_id: ExternalProductId::new("child-cat-external").unwrap(),
            barcode: Some(Barcode("child-cat-barcode".into())),
        },
        "Child-Cat External",
        None,
        &["child-cat"],
        None,
        None,
        vec![],
        vec![],
        created_at,
        created_at,
    );
    seed_product(&pool, &external).await;

    let other = product_fixture(
        Uuid::new_v4(),
        ProductOrigin::External {
            source: ExternalSource::Off,
            source_id: ExternalProductId::new("other-cat-external").unwrap(),
            barcode: None,
        },
        "Other-Cat External",
        None,
        &["other-cat"],
        None,
        None,
        vec![],
        vec![],
        created_at,
        created_at,
    );
    seed_product(&pool, &other).await;

    // Blank-named product WITH child rows: counts must skip it on the
    // name filter, not because it lacks categories (non-vacuous).
    let blank_id = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO products (id, source, source_id, visibility, name, created_at, updated_at) \
         VALUES ($1, 'OFF', 'child-cat-blank', 'global', '   ', $2, $2)",
    )
    .bind(blank_id)
    .bind(DbTimestamp::from_datetime(created_at))
    .execute(&pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO product_categories (product_id, category) VALUES ($1, 'blank-child-cat')",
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
        .find_by_barcode("child-cat-barcode", None)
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
        "include child-cat must match both products"
    );

    let other_included = repository
        .search_catalog_candidates(&spec(&["other-cat"], &[]), CatalogSearchScope::All)
        .await
        .unwrap();
    assert_eq!(
        ids_of(&other_included)
            .into_iter()
            .collect::<std::collections::HashSet<_>>(),
        std::collections::HashSet::from([other.id]),
        "include other-cat must match exactly the other-cat product"
    );

    let excluded_child = repository
        .search_catalog_candidates(&spec(&[], &["child-cat"]), CatalogSearchScope::All)
        .await
        .unwrap();
    assert_eq!(
        ids_of(&excluded_child)
            .into_iter()
            .collect::<std::collections::HashSet<_>>(),
        std::collections::HashSet::from([other.id]),
        "exclude child-cat must remove both products"
    );

    let excluded_other = repository
        .search_catalog_candidates(&spec(&[], &["other-cat"]), CatalogSearchScope::All)
        .await
        .unwrap();
    assert_eq!(
        ids_of(&excluded_other)
            .into_iter()
            .collect::<std::collections::HashSet<_>>(),
        std::collections::HashSet::from([custom.id, external.id]),
        "exclude other-cat must drop exactly the other-cat product"
    );

    // History candidate rows follow the child set too (the caller supplies the
    // ids; recency itself comes from the journal port).
    let history_ids = [custom.id, other.id];
    let history_child = repository
        .list_search_candidates_by_ids(&spec(&["child-cat"], &[]), &history_ids)
        .await
        .unwrap();
    assert_eq!(history_child.len(), 1);
    assert_eq!(history_child[0].0.id(), custom.id);
    assert_eq!(history_child[0].1, vec![Category("child-cat".into())]);

    let history_other = repository
        .list_search_candidates_by_ids(&spec(&["other-cat"], &[]), &history_ids)
        .await
        .unwrap();
    assert_eq!(history_other.len(), 1);
    assert_eq!(history_other[0].0.id(), other.id);
    assert_eq!(history_other[0].1, vec![Category("other-cat".into())]);

    // Category counts follow the child set (and still skip blank names).
    let counts = repository.category_counts().await.unwrap();
    let by_value: std::collections::HashMap<String, i64> = counts
        .iter()
        .map(|count| (count.value().0.clone(), count.count()))
        .collect();
    assert_eq!(by_value.get("child-cat"), Some(&2));
    assert_eq!(by_value.get("other-cat"), Some(&1));
    assert!(
        !by_value.contains_key("blank-child-cat"),
        "blank-named product with child rows must not be counted"
    );
}

fn sentinel(year: i32, micros: i64) -> DateTime<Utc> {
    Utc.with_ymd_and_hms(year, 1, 2, 3, 4, 5).unwrap() + chrono::Duration::microseconds(micros)
}

#[sqlx::test(migrations = "migrations/sqlite")]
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

    let repository = SqliteProductRepo::new(pool.clone());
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
        "create must persist categories in the child table (read back sorted in Rust byte order)"
    );

    // Child rows carry the sorted category set.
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

#[sqlx::test(migrations = "migrations/sqlite")]
async fn create_with_unknown_nutrient_code_is_a_validation_error(pool: DbPool) {
    let user_id = seed_identity_and_profile(&pool, "catalog-unknown-nutrient").await;
    let product = product_fixture(
        Uuid::new_v4(),
        custom_origin(user_id),
        "Unknown nutrient product",
        None,
        &[],
        None,
        None,
        vec![ProductNutrient {
            nutrient_code: NutrientCode("NOT_A_CODE".to_owned()),
            amount_per_100g: AmountPer100g::new(Amount::ONE).unwrap(),
            unit: UnitCode("g".to_owned()),
            source: None,
            confidence: None,
        }],
        vec![],
        timestamp(1, 0),
        timestamp(1, 0),
    );

    let repository = SqliteProductRepo::new(pool.clone());
    let error = repository
        .create(&product)
        .await
        .expect_err("unknown nutrient code must be rejected");

    match error {
        CatalogError::Validation(message) => assert_eq!(
            message,
            "unknown nutrient code in product (expected 1 rows, inserted 0)"
        ),
        other => panic!("expected CatalogError::Validation, got {other:?}"),
    }
}

#[sqlx::test(migrations = "migrations/sqlite")]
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

    let repository = SqliteProductRepo::new(pool.clone());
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

async fn upsert_probe(
    pool: &DbPool,
    barcode: Option<&str>,
    brand: Option<&str>,
    qty: Option<i64>,
    unit: Option<&str>,
) -> ProductUpsertResult {
    let product = product_fixture(
        Uuid::new_v4(),
        ProductOrigin::External {
            source: ExternalSource::Off,
            source_id: ExternalProductId::new("null-probe").unwrap(),
            barcode: barcode.map(|value| Barcode(value.to_owned())),
        },
        "Null probe",
        brand,
        &[],
        qty,
        unit,
        vec![],
        vec![],
        sentinel(2019, 1),
        sentinel(2019, 1),
    );
    SqliteProductRepo::new(pool.clone())
        .upsert_external_many(&ExternalProductBatch::new(vec![product]).unwrap())
        .await
        .unwrap()
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn upsert_detects_null_transitions_on_nullable_scalars(pool: DbPool) {
    let initial = product_fixture(
        Uuid::new_v4(),
        ProductOrigin::External {
            source: ExternalSource::Off,
            source_id: ExternalProductId::new("null-probe").unwrap(),
            barcode: Some(Barcode("111".to_owned())),
        },
        "Null probe",
        Some("BrandCo"),
        &[],
        Some(100),
        Some("g"),
        vec![],
        vec![],
        sentinel(2020, 111_111),
        sentinel(2021, 222_222),
    );
    seed_product(&pool, &initial).await;

    type StoredRow = (Option<String>, Option<String>, Option<f64>, Option<String>);
    let read_row = || {
        let pool = pool.clone();
        async move {
            sqlx::query_as::<_, StoredRow>(
                "SELECT barcode, brand, default_quantity, default_unit FROM products \
                 WHERE source = 'OFF' AND source_id = 'null-probe'",
            )
            .fetch_one(&pool)
            .await
            .unwrap()
        }
    };

    type ProbeStep<'a> = (
        Option<&'a str>,
        Option<&'a str>,
        Option<i64>,
        Option<&'a str>,
        StoredRow,
    );
    let steps: [ProbeStep<'_>; 6] = [
        (
            None,
            Some("BrandCo"),
            Some(100),
            Some("g"),
            (None, Some("BrandCo".into()), Some(100.0), Some("g".into())),
        ),
        (
            Some("222"),
            Some("BrandCo"),
            Some(100),
            Some("g"),
            (
                Some("222".into()),
                Some("BrandCo".into()),
                Some(100.0),
                Some("g".into()),
            ),
        ),
        (
            Some("222"),
            None,
            Some(100),
            Some("g"),
            (Some("222".into()), None, Some(100.0), Some("g".into())),
        ),
        (
            Some("222"),
            Some("Brand2"),
            Some(100),
            Some("g"),
            (
                Some("222".into()),
                Some("Brand2".into()),
                Some(100.0),
                Some("g".into()),
            ),
        ),
        (
            Some("222"),
            Some("Brand2"),
            None,
            None,
            (Some("222".into()), Some("Brand2".into()), None, None),
        ),
        (
            Some("222"),
            Some("Brand2"),
            Some(50),
            Some("ml"),
            (
                Some("222".into()),
                Some("Brand2".into()),
                Some(50.0),
                Some("ml".into()),
            ),
        ),
    ];

    for (step, (barcode, brand, qty, unit, expected)) in steps.into_iter().enumerate() {
        let result = upsert_probe(&pool, barcode, brand, qty, unit).await;
        assert_eq!(result.created, 0, "step {}", step + 1);
        assert_eq!(result.updated, 1, "step {}", step + 1);
        assert_eq!(read_row().await, expected, "step {}", step + 1);
    }
}

#[sqlx::test(migrations = "migrations/sqlite")]
async fn category_only_change_stamps_transaction_time_and_leaves_new_rows_alone(pool: DbPool) {
    let repository = SqliteProductRepo::new(pool.clone());
    let external_origin = |source_id: &str| ProductOrigin::External {
        source: ExternalSource::Off,
        source_id: ExternalProductId::new(source_id).unwrap(),
        barcode: None,
    };
    let existing = product_fixture(
        Uuid::new_v4(),
        external_origin("stamp-probe"),
        "Stamp probe",
        None,
        &["alpha"],
        None,
        None,
        vec![],
        vec![],
        sentinel(2020, 111_111),
        sentinel(2021, 222_222),
    );
    let existing_id = existing.id.0;
    seed_product(&pool, &existing).await;

    let changed = product_fixture(
        Uuid::new_v4(),
        external_origin("stamp-probe"),
        "Stamp probe",
        None,
        &["beta"],
        None,
        None,
        vec![],
        vec![],
        sentinel(2019, 1),
        sentinel(2019, 1),
    );
    let new_product = product_fixture(
        Uuid::new_v4(),
        external_origin("stamp-new"),
        "Stamp new",
        None,
        &["newcat"],
        None,
        None,
        vec![],
        vec![],
        sentinel(2018, 1),
        sentinel(2018, 2),
    );
    let new_id = new_product.id.0;

    let result = repository
        .upsert_external_many(&ExternalProductBatch::new(vec![changed, new_product]).unwrap())
        .await
        .unwrap();
    assert_eq!(result.created, 1);
    assert_eq!(result.updated, 1);

    let existing_updated_at: DbTimestamp =
        sqlx::query_scalar("SELECT updated_at FROM products WHERE id = $1")
            .bind(existing_id)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert!(
        existing_updated_at > DbTimestamp::from_datetime(sentinel(2025, 0)),
        "category-only change must stamp the hoisted transaction clock, not the incoming timestamp"
    );
    let existing_categories: Vec<String> = sqlx::query_scalar(
        "SELECT category FROM product_categories WHERE product_id = $1 ORDER BY category",
    )
    .bind(existing_id)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(existing_categories, vec!["beta"]);

    let new_updated_at: DbTimestamp =
        sqlx::query_scalar("SELECT updated_at FROM products WHERE id = $1")
            .bind(new_id)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(
        new_updated_at,
        DbTimestamp::from_datetime(sentinel(2018, 2)),
        "new rows must keep their INSERT timestamp"
    );
}

#[sqlx::test(migrations = "migrations/sqlite")]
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
    let repository = SqliteProductRepo::new(pool.clone());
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
        "update must replace child category rows (read back sorted in Rust byte order)"
    );

    // Child rows carry exactly the new sorted set; the previously stored
    // "sentinel" category is gone.
    let child_categories: Vec<String> = sqlx::query_scalar(
        "SELECT category FROM product_categories WHERE product_id = $1 ORDER BY category",
    )
    .bind(product.id.0)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(child_categories, vec!["alpha-cat", "updated-cat"]);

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

#[sqlx::test(migrations = "migrations/sqlite")]
async fn list_by_ids_loads_full_aggregates_and_omits_missing_and_deleted(pool: DbPool) {
    let user_id = seed_identity_and_profile(&pool, "catalog-list-by-ids").await;
    let repository = SqliteProductRepo::new(pool.clone());
    let created_at = timestamp(5, 8);

    let present = product_fixture(
        Uuid::new_v4(),
        custom_origin(user_id),
        "Present product",
        None,
        &["zeta-cat", "alpha-cat"],
        None,
        None,
        vec![],
        vec![serving("cup", 240)],
        created_at,
        created_at,
    );
    repository.create(&present).await.unwrap();

    let deleted = product_fixture(
        Uuid::new_v4(),
        custom_origin(user_id),
        "Deleted product",
        None,
        &["deleted-cat"],
        None,
        None,
        vec![],
        vec![],
        created_at,
        created_at,
    );
    repository.create(&deleted).await.unwrap();
    repository.delete(deleted.id).await.unwrap();

    let missing = ProductId::new();
    let found = repository
        .list_by_ids(&[present.id, missing, deleted.id])
        .await
        .unwrap();

    assert_eq!(found.len(), 1);
    let product = &found[0];
    assert_eq!(product.id, present.id);
    assert_eq!(product.servings, vec![serving("cup", 240)]);
    assert_eq!(
        product.categories,
        vec![Category("alpha-cat".into()), Category("zeta-cat".into())]
    );
}
