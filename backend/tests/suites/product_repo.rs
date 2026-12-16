use calco_backend::catalog::domain::{
    CatalogError, CatalogSearchScope, Category, ExternalProductBatch, ExternalProductBuilder,
    ExternalSource, Nutrient, NutrientCatalog, NutrientCode, Product, ProductId,
    ProductNutrientInput, ProductRepo, ProductSearchSpec, ProductServingInput, UnitCode,
};
use calco_backend::catalog::infra::PgProductRepo;
use calco_backend::db::{DbPool, DbQueryBuilder, DbTimestamp};
use calco_backend::shared::amount::Amount;
use std::collections::HashSet;
use uuid::Uuid;

fn nutrient_catalog() -> NutrientCatalog {
    [
        Nutrient {
            code: NutrientCode("ENERGY_KCAL".into()),
            name: "Energy".into(),
            unit: UnitCode("kcal".into()),
            category: "macro".into(),
        },
        Nutrient {
            code: NutrientCode("PROTEIN_G".into()),
            name: "Protein".into(),
            unit: UnitCode("g".into()),
            category: "macro".into(),
        },
        Nutrient {
            code: NutrientCode("CARBS_G".into()),
            name: "Carbohydrates".into(),
            unit: UnitCode("g".into()),
            category: "macro".into(),
        },
        Nutrient {
            code: NutrientCode("FAT_G".into()),
            name: "Fat".into(),
            unit: UnitCode("g".into()),
            category: "macro".into(),
        },
        Nutrient {
            code: NutrientCode("FIBER_G".into()),
            name: "Fiber".into(),
            unit: UnitCode("g".into()),
            category: "macro".into(),
        },
        Nutrient {
            code: NutrientCode("SUGAR_G".into()),
            name: "Sugar".into(),
            unit: UnitCode("g".into()),
            category: "macro".into(),
        },
    ]
    .into_iter()
    .collect()
}

fn external_product(
    source_id: &str,
    barcode: Option<&str>,
    name: &str,
    nutrients: &[(&str, i64)],
    servings: &[(&str, i64)],
) -> Product {
    external_product_with_categories(source_id, barcode, name, &["test"], nutrients, servings)
}

fn external_product_with_categories(
    source_id: &str,
    barcode: Option<&str>,
    name: &str,
    categories: &[&str],
    nutrients: &[(&str, i64)],
    servings: &[(&str, i64)],
) -> Product {
    Product::new_external(
        ExternalSource::Off,
        ExternalProductBuilder::new(source_id, name)
            .barcode(barcode.map(str::to_owned))
            .brand(Some("Test brand".into()))
            .categories(
                categories
                    .iter()
                    .map(|category| (*category).to_owned())
                    .collect(),
            )
            .nutrients(
                nutrients
                    .iter()
                    .map(|(code, amount)| ProductNutrientInput {
                        code: (*code).into(),
                        amount_per_100g: Amount::from(*amount),
                        source: Some("OFF".into()),
                        confidence: Some("derived".into()),
                    })
                    .collect(),
            )
            .servings(
                servings
                    .iter()
                    .map(|(unit, grams)| ProductServingInput {
                        unit: (*unit).into(),
                        grams_per_unit: Amount::from(*grams),
                    })
                    .collect(),
            ),
        &nutrient_catalog(),
    )
    .expect("external product should be valid")
}

fn external_batch(products: Vec<Product>) -> ExternalProductBatch {
    ExternalProductBatch::new(products).expect("external product batch should be valid")
}

async fn stored_product_id(pool: &DbPool, source_id: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM products WHERE source = 'OFF' AND source_id = $1")
        .bind(source_id)
        .fetch_one(pool)
        .await
        .expect("stored product id")
}

async fn stored_updated_at(pool: &DbPool, product_id: Uuid) -> DbTimestamp {
    sqlx::query_scalar("SELECT updated_at FROM products WHERE id = $1")
        .bind(product_id)
        .fetch_one(pool)
        .await
        .expect("stored updated_at")
}

async fn count_off_products_with_source_ids(pool: &DbPool, source_ids: &[String]) -> i64 {
    let mut total = 0i64;
    for chunk in source_ids.chunks(500) {
        let mut query = DbQueryBuilder::new(
            "SELECT COUNT(*) FROM products WHERE source = 'OFF' AND source_id IN (",
        );
        let mut separated = query.separated(", ");
        for source_id in chunk {
            separated.push_bind(source_id.clone());
        }
        separated.push_unseparated(")");
        let count: i64 = query
            .build_query_scalar()
            .fetch_one(pool)
            .await
            .expect("count off products by source_id");
        total += count;
    }
    total
}

async fn stored_category_rows(pool: &DbPool, product_id: Uuid) -> Vec<String> {
    sqlx::query_scalar(
        "SELECT category FROM product_categories WHERE product_id = $1 ORDER BY category",
    )
    .bind(product_id)
    .fetch_all(pool)
    .await
    .expect("stored category rows")
}

fn category_strings(product: &Product) -> Vec<String> {
    product
        .categories
        .iter()
        .map(|category| category.0.clone())
        .collect()
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn external_upsert_applies_each_authoritative_payload_and_accepts_missing_barcode(
    pool: DbPool,
) {
    let repository = PgProductRepo::new(pool.clone());
    let product = external_product(
        "authoritative-replacement",
        None,
        "State idempotent food",
        &[("ENERGY_KCAL", 100), ("PROTEIN_G", 10)],
        &[("cup", 240), ("slice", 30)],
    );

    let first_batch = external_batch(vec![product.clone()]);
    let first = repository.upsert_external_many(&first_batch).await.unwrap();
    assert_eq!(first.created, 1);
    assert_eq!(first.updated, 0);
    assert_eq!(first.nutrients_written, 2);
    assert_eq!(first.servings_written, 2);

    let parent_before: (Uuid, Option<String>) =
        sqlx::query_as("SELECT id, barcode FROM products WHERE source = 'OFF' AND source_id = $1")
            .bind("authoritative-replacement")
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(parent_before.0, product.id.0);
    assert_eq!(parent_before.1, None);

    let replacement = external_product(
        "authoritative-replacement",
        Some("replacement-barcode"),
        "Replacement food",
        &[],
        &[],
    );
    let replacement_batch = external_batch(vec![replacement]);
    let replaced = repository
        .upsert_external_many(&replacement_batch)
        .await
        .unwrap();
    assert_eq!(replaced.created, 0);
    assert_eq!(replaced.updated, 1);
    assert_eq!(replaced.nutrients_written, 0);
    assert_eq!(replaced.servings_written, 0);

    let parent_after: (Uuid, String, Option<String>) = sqlx::query_as(
        "SELECT id, name, barcode FROM products WHERE source = 'OFF' AND source_id = $1",
    )
    .bind("authoritative-replacement")
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(parent_after.0, parent_before.0);
    assert_eq!(parent_after.1, "Replacement food");
    assert_eq!(parent_after.2.as_deref(), Some("replacement-barcode"));
    let remaining_children: (i64, i64) = sqlx::query_as(
        r#"SELECT
               (SELECT COUNT(*) FROM product_nutrients WHERE product_id = $1),
               (SELECT COUNT(*) FROM product_servings WHERE product_id = $1)"#,
    )
    .bind(parent_before.0)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(remaining_children, (0, 0));
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn external_upsert_replaces_children_in_incoming_order(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());
    let original = external_product(
        "authoritative-children",
        Some("123456"),
        "Original food",
        &[("ENERGY_KCAL", 100), ("PROTEIN_G", 10)],
        &[("cup", 240), ("slice", 30)],
    );
    let original_batch = external_batch(vec![original]);
    repository
        .upsert_external_many(&original_batch)
        .await
        .unwrap();

    let original_parent_id: Uuid =
        sqlx::query_scalar("SELECT id FROM products WHERE source = 'OFF' AND source_id = $1")
            .bind("authoritative-children")
            .fetch_one(&pool)
            .await
            .unwrap();
    let replacement = external_product(
        "authoritative-children",
        Some("654321"),
        "Updated food",
        &[("ENERGY_KCAL", 120)],
        &[("slice", 30), ("cup", 250)],
    );
    let replacement_batch = external_batch(vec![replacement]);
    let changed = repository
        .upsert_external_many(&replacement_batch)
        .await
        .unwrap();

    assert_eq!(changed.created, 0);
    assert_eq!(changed.updated, 1);
    assert_eq!(changed.nutrients_written, 1);
    assert_eq!(changed.servings_written, 2);

    let parent_after: (Uuid, String, Option<String>) = sqlx::query_as(
        "SELECT id, name, barcode FROM products WHERE source = 'OFF' AND source_id = $1",
    )
    .bind("authoritative-children")
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(parent_after.0, original_parent_id);
    assert_eq!(parent_after.1, "Updated food");
    assert_eq!(parent_after.2.as_deref(), Some("654321"));

    let nutrients: Vec<(String, Amount)> = sqlx::query_as(
        r#"SELECT nutrient.code, product_nutrient.amount_per_100g
           FROM product_nutrients AS product_nutrient
           JOIN nutrients AS nutrient ON nutrient.id = product_nutrient.nutrient_id
           WHERE product_nutrient.product_id = $1"#,
    )
    .bind(original_parent_id)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(nutrients, vec![("ENERGY_KCAL".into(), Amount::from(120))]);

    let servings_after: Vec<(Uuid, String, Amount, i32)> = sqlx::query_as(
        "SELECT id, unit, grams_per_unit, position FROM product_servings WHERE product_id = $1 ORDER BY position",
    )
    .bind(original_parent_id)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(servings_after[0].1, "slice");
    assert_eq!(servings_after[0].2, Amount::from(30));
    assert_eq!(servings_after[0].3, 0);
    assert_eq!(servings_after[1].1, "cup");
    assert_eq!(servings_after[1].2, Amount::from(250));
    assert_eq!(servings_after[1].3, 1);
    let empty_children = external_product(
        "authoritative-children",
        Some("654321"),
        "Updated food",
        &[],
        &[],
    );
    let empty_batch = external_batch(vec![empty_children]);
    let cleared = repository.upsert_external_many(&empty_batch).await.unwrap();
    assert_eq!(cleared.updated, 0);
    assert_eq!(cleared.nutrients_written, 0);
    assert_eq!(cleared.servings_written, 0);
    let remaining_children: (i64, i64) = sqlx::query_as(
        r#"SELECT
               (SELECT COUNT(*) FROM product_nutrients WHERE product_id = $1),
               (SELECT COUNT(*) FROM product_servings WHERE product_id = $1)"#,
    )
    .bind(original_parent_id)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(remaining_children, (0, 0));
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn external_upsert_rolls_back_all_parent_writes_on_persistence_errors(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());

    let mut valid = external_product("rolled-back-first", None, "Valid", &[], &[]);
    let mut primary_key_collision =
        external_product("rolled-back-second", None, "Collision", &[], &[]);
    primary_key_collision.id = valid.id;
    let colliding_batch = external_batch(vec![valid.clone(), primary_key_collision]);
    let failed = repository.upsert_external_many(&colliding_batch).await;
    assert!(matches!(failed, Err(CatalogError::Database(_))));

    let parent_count = count_off_products_with_source_ids(
        &pool,
        &[
            "rolled-back-first".to_owned(),
            "rolled-back-second".to_owned(),
        ],
    )
    .await;
    assert_eq!(parent_count, 0);

    valid.nutrients = vec![];
    let mut unknown = external_product("unknown-nutrient", None, "Unknown", &[], &[]);
    unknown
        .nutrients
        .push(calco_backend::catalog::domain::ProductNutrient {
            nutrient_code: NutrientCode("DOES_NOT_EXIST".into()),
            amount_per_100g: calco_backend::catalog::domain::AmountPer100g::new(Amount::ONE)
                .unwrap(),
            unit: UnitCode("g".into()),
            source: None,
            confidence: None,
        });
    let unknown_batch = external_batch(vec![valid, unknown]);
    let unknown_result = repository.upsert_external_many(&unknown_batch).await;
    assert!(matches!(unknown_result, Err(CatalogError::Validation(_))));
    let parent_count = count_off_products_with_source_ids(
        &pool,
        &[
            "rolled-back-first".to_owned(),
            "unknown-nutrient".to_owned(),
        ],
    )
    .await;
    assert_eq!(parent_count, 0);

    // The category child writes from both failed batches rolled back too.
    let category_row_count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM product_categories")
        .fetch_one(&pool)
        .await
        .unwrap();
    assert_eq!(category_row_count, 0);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn external_upsert_serializes_with_competing_writer_and_allows_reads(pool: DbPool) {
    // Postgres: the upsert takes SHARE ROW EXCLUSIVE on the products tables,
    // which conflicts with the blocker's ROW EXCLUSIVE insert lock.
    // SQLite: `begin_write` is BEGIN IMMEDIATE and takes the single-writer
    // lock up front. Either way ordinary reads continue while the upsert waits.
    let mut blocker = calco_backend::db::begin_write(&pool).await.unwrap();
    let blocker_id = Uuid::new_v4();
    let now = DbTimestamp::now();
    sqlx::query(
        "INSERT INTO products (id, source, source_id, visibility, name, created_at, updated_at) \
         VALUES ($1, 'OFF', 'competing-writer-blocker', 'global', 'Blocker', $2, $2)",
    )
    .bind(blocker_id)
    .bind(now)
    .execute(&mut *blocker)
    .await
    .expect("blocker writes products");

    let repository = PgProductRepo::new(pool.clone());
    let product = external_product(
        "blocked-by-competing-writer",
        None,
        "Lock probe",
        &[("ENERGY_KCAL", 100)],
        &[("cup", 200)],
    );
    let batch = external_batch(vec![product]);
    let write = tokio::spawn(async move { repository.upsert_external_many(&batch).await });

    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    assert!(
        !write.is_finished(),
        "upsert must wait for the competing writer"
    );

    let read = tokio::time::timeout(
        std::time::Duration::from_secs(1),
        sqlx::query_scalar::<_, i64>("SELECT COUNT(*) FROM products").fetch_one(&pool),
    )
    .await
    .expect("ordinary reads must not be blocked by the competing writer")
    .unwrap();
    assert_eq!(
        read, 0,
        "the blocker's uncommitted product row must stay invisible"
    );

    blocker.rollback().await.unwrap();
    let result = tokio::time::timeout(std::time::Duration::from_secs(5), write)
        .await
        .expect("upsert should continue once the competing writer releases its lock")
        .unwrap()
        .unwrap();
    assert_eq!(result.created, 1);
    assert_eq!(result.updated, 0);
    assert_eq!(result.nutrients_written, 1);
    assert_eq!(result.servings_written, 1);
    let stored_count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM products")
        .fetch_one(&pool)
        .await
        .unwrap();
    assert_eq!(stored_count, 1, "only the completed upsert row persists");
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn concurrent_same_payload_upserts_serialize_complete_aggregate(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());
    let product = external_product(
        "concurrent-same-payload",
        None,
        "Concurrent replay",
        &[("ENERGY_KCAL", 100)],
        &[("cup", 200)],
    );
    let first_batch = external_batch(vec![product.clone()]);
    let second_batch = external_batch(vec![product]);

    let (first, second) = tokio::join!(
        repository.upsert_external_many(&first_batch),
        repository.upsert_external_many(&second_batch),
    );
    let first = first.unwrap();
    let second = second.unwrap();

    assert_eq!(first.created + second.created, 1);
    assert_eq!(first.updated + second.updated, 0);
    assert_eq!(first.nutrients_written, 1);
    assert_eq!(first.servings_written, 1);
    assert_eq!(second.nutrients_written, 1);
    assert_eq!(second.servings_written, 1);
    let product_count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM products WHERE source = 'OFF' AND source_id = 'concurrent-same-payload'",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(product_count, 1);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn concurrent_overlapping_upserts_leave_one_complete_aggregate(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());
    let original = external_product(
        "concurrent-overlap",
        None,
        "Original",
        &[("ENERGY_KCAL", 100)],
        &[("cup", 200)],
    );
    let original_batch = external_batch(vec![original]);
    repository
        .upsert_external_many(&original_batch)
        .await
        .unwrap();

    let version_a = external_product(
        "concurrent-overlap",
        None,
        "Version A",
        &[("ENERGY_KCAL", 110)],
        &[("cup", 210)],
    );
    let version_b = external_product(
        "concurrent-overlap",
        None,
        "Version B",
        &[("ENERGY_KCAL", 120), ("PROTEIN_G", 12)],
        &[("slice", 30)],
    );
    let batch_a = external_batch(vec![version_a]);
    let batch_b = external_batch(vec![version_b]);

    let (result_a, result_b) = tokio::time::timeout(std::time::Duration::from_secs(5), async {
        tokio::join!(
            repository.upsert_external_many(&batch_a),
            repository.upsert_external_many(&batch_b),
        )
    })
    .await
    .expect("overlapping upserts must not deadlock");
    result_a.unwrap();
    result_b.unwrap();

    let product_id: Uuid = sqlx::query_scalar(
        "SELECT id FROM products WHERE source = 'OFF' AND source_id = 'concurrent-overlap'",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    let name: String = sqlx::query_scalar("SELECT name FROM products WHERE id = $1")
        .bind(product_id)
        .fetch_one(&pool)
        .await
        .unwrap();
    let nutrients: Vec<(String, Amount)> = sqlx::query_as(
        r#"SELECT nutrient.code, product_nutrient.amount_per_100g
           FROM product_nutrients AS product_nutrient
           JOIN nutrients AS nutrient ON nutrient.id = product_nutrient.nutrient_id
           WHERE product_nutrient.product_id = $1
           ORDER BY nutrient.code"#,
    )
    .bind(product_id)
    .fetch_all(&pool)
    .await
    .unwrap();
    let servings: Vec<(String, Amount)> = sqlx::query_as(
        "SELECT unit, grams_per_unit FROM product_servings WHERE product_id = $1 ORDER BY position",
    )
    .bind(product_id)
    .fetch_all(&pool)
    .await
    .unwrap();

    match name.as_str() {
        "Version A" => {
            assert_eq!(nutrients, vec![("ENERGY_KCAL".into(), Amount::from(110))]);
            assert_eq!(servings, vec![("cup".into(), Amount::from(210))]);
        }
        "Version B" => {
            assert_eq!(
                nutrients,
                vec![
                    ("ENERGY_KCAL".into(), Amount::from(120)),
                    ("PROTEIN_G".into(), Amount::from(12)),
                ]
            );
            assert_eq!(servings, vec![("slice".into(), Amount::from(30))]);
        }
        other => panic!("unexpected final product version: {other}"),
    }
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn external_upsert_handles_more_than_one_chunk(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());
    let source_ids: Vec<String> = (0..=1_000)
        .map(|index| format!("chunk-{index:04}"))
        .collect();

    let first_batch = external_batch(
        source_ids
            .iter()
            .map(|source_id| external_product(source_id, None, "Chunk product", &[], &[]))
            .collect(),
    );
    let first = repository
        .upsert_external_many(&first_batch)
        .await
        .expect("first chunked upsert");
    assert_eq!(first.created, 1_001);
    assert_eq!(first.updated, 0);

    let stored_count = count_off_products_with_source_ids(&pool, &source_ids).await;
    assert_eq!(stored_count, 1_001, "every product must be persisted");

    let replacement_batch = external_batch(
        source_ids
            .iter()
            .enumerate()
            .map(|(index, source_id)| {
                let name = if index == 0 {
                    "Renamed first chunk product"
                } else if index == source_ids.len() - 1 {
                    "Renamed last chunk product"
                } else {
                    "Chunk product"
                };
                external_product(source_id, None, name, &[], &[])
            })
            .collect(),
    );
    let replacement = repository
        .upsert_external_many(&replacement_batch)
        .await
        .expect("second chunked upsert");
    assert_eq!(replacement.created, 0);
    assert_eq!(replacement.updated, 2);

    let first_name: String =
        sqlx::query_scalar("SELECT name FROM products WHERE source = 'OFF' AND source_id = $1")
            .bind(&source_ids[0])
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(first_name, "Renamed first chunk product");

    let last_name: String =
        sqlx::query_scalar("SELECT name FROM products WHERE source = 'OFF' AND source_id = $1")
            .bind(source_ids.last().unwrap())
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(last_name, "Renamed last chunk product");
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn find_search_summaries_returns_requested_set_with_summary_children(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());

    assert!(
        repository
            .find_search_summaries(&[])
            .await
            .unwrap()
            .is_empty()
    );

    let first = external_product_with_categories(
        "search-summary-first",
        None,
        "Search summary first",
        &["zeta-summary", "alpha-summary", "mid-summary"],
        &[
            ("ENERGY_KCAL", 100),
            ("PROTEIN_G", 10),
            ("CARBS_G", 20),
            ("FAT_G", 5),
            ("FIBER_G", 3),
            ("SUGAR_G", 7),
        ],
        &[("cup", 200)],
    );
    let second = external_product_with_categories(
        "search-summary-second",
        None,
        "Search summary second",
        &[],
        &[("ENERGY_KCAL", 250)],
        &[],
    );
    let deleted = external_product(
        "search-summary-deleted",
        None,
        "Search summary deleted",
        &[],
        &[],
    );
    let batch = external_batch(vec![first.clone(), second.clone(), deleted.clone()]);
    repository.upsert_external_many(&batch).await.unwrap();
    repository.delete(deleted.id).await.unwrap();

    let products = repository
        .find_search_summaries(&[second.id, first.id, deleted.id])
        .await
        .unwrap();

    let returned_ids: HashSet<ProductId> = products.iter().map(|product| product.id).collect();
    assert_eq!(returned_ids, HashSet::from([first.id, second.id]));

    let first_product = products
        .iter()
        .find(|product| product.id == first.id)
        .expect("first product missing");
    let mut nutrient_codes: Vec<&str> = first_product
        .nutrients
        .iter()
        .map(|nutrient| nutrient.nutrient_code.0.as_str())
        .collect();
    nutrient_codes.sort();
    assert_eq!(
        nutrient_codes,
        vec!["CARBS_G", "ENERGY_KCAL", "FAT_G", "FIBER_G", "PROTEIN_G"]
    );
    assert!(
        first_product.servings.is_empty(),
        "search summaries must not load servings"
    );
    assert_eq!(
        category_strings(first_product),
        vec!["alpha-summary", "mid-summary", "zeta-summary"],
        "summary categories must attach sorted in Rust byte order"
    );

    let second_product = products
        .iter()
        .find(|product| product.id == second.id)
        .expect("second product missing");
    assert!(
        second_product.categories.is_empty(),
        "a product with no categories must read back an empty list"
    );
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn external_upsert_category_only_change_counts_updated_and_syncs_children(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());

    let initial = external_product_with_categories(
        "category-sync",
        None,
        "Category sync food",
        &["beta", "alpha"],
        &[],
        &[],
    );
    let first = repository
        .upsert_external_many(&external_batch(vec![initial.clone()]))
        .await
        .unwrap();
    assert_eq!(first.created, 1);
    assert_eq!(first.updated, 0);

    let stored_id = stored_product_id(&pool, "category-sync").await;
    assert_eq!(stored_id, initial.id.0);
    assert_eq!(
        stored_category_rows(&pool, stored_id).await,
        vec!["alpha", "beta"]
    );
    let created_stamp = stored_updated_at(&pool, stored_id).await;

    // Identical replay (fresh incoming UUID, same identity/scalars/cats):
    // nothing counts, updated_at untouched, no child writes.
    let replay = external_product_with_categories(
        "category-sync",
        None,
        "Category sync food",
        &["alpha", "beta"],
        &[],
        &[],
    );
    assert_ne!(replay.id.0, stored_id);
    let replay_result = repository
        .upsert_external_many(&external_batch(vec![replay]))
        .await
        .unwrap();
    assert_eq!(replay_result.created, 0);
    assert_eq!(
        replay_result.updated, 0,
        "no-op replay must not count as updated"
    );
    assert_eq!(
        stored_updated_at(&pool, stored_id).await,
        created_stamp,
        "no-op replay must not bump updated_at"
    );
    assert_eq!(
        stored_category_rows(&pool, stored_id).await,
        vec!["alpha", "beta"]
    );

    // Category-only change: counts updated, bumps updated_at, syncs
    // add/remove child rows.
    let changed = external_product_with_categories(
        "category-sync",
        None,
        "Category sync food",
        &["beta", "gamma"],
        &[],
        &[],
    );
    let changed_result = repository
        .upsert_external_many(&external_batch(vec![changed]))
        .await
        .unwrap();
    assert_eq!(changed_result.created, 0);
    assert_eq!(changed_result.updated, 1);
    let changed_stamp = stored_updated_at(&pool, stored_id).await;
    assert!(
        changed_stamp > created_stamp,
        "category-only change must bump updated_at"
    );
    assert_eq!(
        stored_category_rows(&pool, stored_id).await,
        vec!["beta", "gamma"]
    );

    // Removal to empty clears child rows.
    let cleared = external_product_with_categories(
        "category-sync",
        None,
        "Category sync food",
        &[],
        &[],
        &[],
    );
    let cleared_result = repository
        .upsert_external_many(&external_batch(vec![cleared]))
        .await
        .unwrap();
    assert_eq!(cleared_result.updated, 1);
    assert!(stored_category_rows(&pool, stored_id).await.is_empty());
    let cleared_stamp = stored_updated_at(&pool, stored_id).await;
    assert!(cleared_stamp > changed_stamp);

    // Replaying the empty set is a no-op again.
    let cleared_replay = external_product_with_categories(
        "category-sync",
        None,
        "Category sync food",
        &[],
        &[],
        &[],
    );
    let noop_result = repository
        .upsert_external_many(&external_batch(vec![cleared_replay]))
        .await
        .unwrap();
    assert_eq!(noop_result.updated, 0);
    assert_eq!(stored_updated_at(&pool, stored_id).await, cleared_stamp);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn external_upsert_scalar_and_category_change_counts_once(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());

    let initial = external_product_with_categories(
        "scalar-and-category",
        None,
        "Original name",
        &["alpha"],
        &[],
        &[],
    );
    repository
        .upsert_external_many(&external_batch(vec![initial]))
        .await
        .unwrap();
    let stored_id = stored_product_id(&pool, "scalar-and-category").await;
    let stamp_before = stored_updated_at(&pool, stored_id).await;

    let both_changed = external_product_with_categories(
        "scalar-and-category",
        None,
        "Renamed food",
        &["beta"],
        &[],
        &[],
    );
    let result = repository
        .upsert_external_many(&external_batch(vec![both_changed]))
        .await
        .unwrap();
    assert_eq!(result.created, 0);
    assert_eq!(result.updated, 1, "scalar + category change counts once");
    assert!(
        stored_updated_at(&pool, stored_id).await > stamp_before,
        "scalar+category change must bump updated_at (stored-stamp comparison, no wall clock)"
    );
    assert_eq!(stored_category_rows(&pool, stored_id).await, vec!["beta"]);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn external_upsert_soft_deleted_restore_counts_updated(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());

    let initial = external_product_with_categories(
        "restore-probe",
        None,
        "Restore probe",
        &["alpha"],
        &[],
        &[],
    );
    repository
        .upsert_external_many(&external_batch(vec![initial.clone()]))
        .await
        .unwrap();
    let stored_id = stored_product_id(&pool, "restore-probe").await;
    let before_delete_stamp = stored_updated_at(&pool, stored_id).await;

    repository.delete(ProductId(stored_id)).await.unwrap();
    let deleted_at: Option<DbTimestamp> =
        sqlx::query_scalar("SELECT deleted_at FROM products WHERE id = $1")
            .bind(stored_id)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert!(deleted_at.is_some());

    // Restore with an identical payload: only deleted_at changes, but
    // the row still counts as updated.
    let restore = external_product_with_categories(
        "restore-probe",
        None,
        "Restore probe",
        &["alpha"],
        &[],
        &[],
    );
    let restored = repository
        .upsert_external_many(&external_batch(vec![restore]))
        .await
        .unwrap();
    assert_eq!(restored.created, 0);
    assert_eq!(
        restored.updated, 1,
        "soft-delete restore must count as updated"
    );

    let deleted_at_after: Option<DbTimestamp> =
        sqlx::query_scalar("SELECT deleted_at FROM products WHERE id = $1")
            .bind(stored_id)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(deleted_at_after, None);
    assert!(
        stored_updated_at(&pool, stored_id).await > before_delete_stamp,
        "restore must advance updated_at"
    );
    assert_eq!(stored_category_rows(&pool, stored_id).await, vec!["alpha"]);

    // Restore with a category change also counts exactly once.
    repository.delete(ProductId(stored_id)).await.unwrap();
    let restore_changed = external_product_with_categories(
        "restore-probe",
        None,
        "Restore probe",
        &["beta"],
        &[],
        &[],
    );
    let restored_changed = repository
        .upsert_external_many(&external_batch(vec![restore_changed]))
        .await
        .unwrap();
    assert_eq!(restored_changed.updated, 1);
    assert_eq!(stored_category_rows(&pool, stored_id).await, vec!["beta"]);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn external_upsert_keys_categories_to_stored_id_not_incoming_uuid(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());

    let initial = external_product_with_categories(
        "stored-id-probe",
        None,
        "Stored id probe",
        &["alpha"],
        &[],
        &[],
    );
    repository
        .upsert_external_many(&external_batch(vec![initial]))
        .await
        .unwrap();
    let stored_id = stored_product_id(&pool, "stored-id-probe").await;

    let replacement = external_product_with_categories(
        "stored-id-probe",
        None,
        "Stored id probe",
        &["beta", "gamma"],
        &[],
        &[],
    );
    let incoming_id = replacement.id.0;
    assert_ne!(incoming_id, stored_id);
    repository
        .upsert_external_many(&external_batch(vec![replacement]))
        .await
        .unwrap();

    assert_eq!(stored_product_id(&pool, "stored-id-probe").await, stored_id);
    assert_eq!(
        stored_category_rows(&pool, stored_id).await,
        vec!["beta", "gamma"],
        "categories must key to the stored id"
    );
    assert!(
        stored_category_rows(&pool, incoming_id).await.is_empty(),
        "no category rows may key to the incoming replacement UUID"
    );

    let found = repository
        .find_by_id(ProductId(stored_id))
        .await
        .unwrap()
        .expect("stored product exists");
    assert_eq!(category_strings(&found), vec!["beta", "gamma"]);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn external_upsert_multi_chunk_category_only_changes_on_first_and_last(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());
    let source_ids: Vec<String> = (0..=1_000)
        .map(|index| format!("chunk-cats-{index:04}"))
        .collect();

    let first_batch = external_batch(
        source_ids
            .iter()
            .map(|source_id| {
                external_product_with_categories(
                    source_id,
                    None,
                    "Chunk cat product",
                    &["chunkcat"],
                    &[],
                    &[],
                )
            })
            .collect(),
    );
    let first = repository
        .upsert_external_many(&first_batch)
        .await
        .expect("first chunked upsert");
    assert_eq!(first.created, 1_001);
    assert_eq!(first.updated, 0);

    // Identical replay across both chunks is a complete no-op.
    let replay_batch = external_batch(
        source_ids
            .iter()
            .map(|source_id| {
                external_product_with_categories(
                    source_id,
                    None,
                    "Chunk cat product",
                    &["chunkcat"],
                    &[],
                    &[],
                )
            })
            .collect(),
    );
    let replay = repository
        .upsert_external_many(&replay_batch)
        .await
        .expect("no-op chunked replay");
    assert_eq!(replay.created, 0);
    assert_eq!(replay.updated, 0);

    let changed_batch = external_batch(
        source_ids
            .iter()
            .enumerate()
            .map(|(index, source_id)| {
                let categories: &[&str] = if index == 0 || index == source_ids.len() - 1 {
                    &["changedcat"]
                } else {
                    &["chunkcat"]
                };
                external_product_with_categories(
                    source_id,
                    None,
                    "Chunk cat product",
                    categories,
                    &[],
                    &[],
                )
            })
            .collect(),
    );
    let changed = repository
        .upsert_external_many(&changed_batch)
        .await
        .expect("category-only chunked upsert");
    assert_eq!(changed.created, 0);
    assert_eq!(changed.updated, 2);

    for (label, source_id) in [
        ("first", &source_ids[0]),
        ("last", source_ids.last().unwrap()),
    ] {
        let id = stored_product_id(&pool, source_id).await;
        assert_eq!(
            stored_category_rows(&pool, id).await,
            vec!["changedcat"],
            "{label} chunk product categories must be replaced"
        );
    }
    let middle_id = stored_product_id(&pool, &source_ids[500]).await;
    assert_eq!(
        stored_category_rows(&pool, middle_id).await,
        vec!["chunkcat"]
    );
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn product_reads_attach_categories_sorted_by_id_barcode_and_summaries(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());

    let multi = external_product_with_categories(
        "read-multi",
        Some("read-barcode-multi"),
        "Read multi",
        &["zeta", "alpha", "mid"],
        &[],
        &[],
    );
    let empty = external_product_with_categories(
        "read-empty",
        Some("read-barcode-empty"),
        "Read empty",
        &[],
        &[],
        &[],
    );
    repository
        .upsert_external_many(&external_batch(vec![multi.clone(), empty.clone()]))
        .await
        .unwrap();

    let by_id = repository
        .find_by_id(multi.id)
        .await
        .unwrap()
        .expect("product by id");
    assert_eq!(category_strings(&by_id), vec!["alpha", "mid", "zeta"]);

    let by_barcode = repository
        .find_by_barcode("read-barcode-multi", None)
        .await
        .unwrap()
        .expect("product by barcode");
    assert_eq!(category_strings(&by_barcode), vec!["alpha", "mid", "zeta"]);

    let empty_by_barcode = repository
        .find_by_barcode("read-barcode-empty", None)
        .await
        .unwrap()
        .expect("empty-category product by barcode");
    assert!(empty_by_barcode.categories.is_empty());

    let summaries = repository
        .find_search_summaries(&[empty.id, multi.id])
        .await
        .unwrap();
    let multi_summary = summaries
        .iter()
        .find(|product| product.id == multi.id)
        .expect("multi summary");
    assert_eq!(
        category_strings(multi_summary),
        vec!["alpha", "mid", "zeta"]
    );
    let empty_summary = summaries
        .iter()
        .find(|product| product.id == empty.id)
        .expect("empty summary");
    assert!(empty_summary.categories.is_empty());
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn search_candidate_filters_normalize_and_dedupe_categories(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());

    let probe =
        external_product_with_categories("filter-probe", None, "Filter probe", &["test"], &[], &[]);
    repository
        .upsert_external_many(&external_batch(vec![probe.clone()]))
        .await
        .unwrap();

    let spec_with = |include: &[&str], exclude: &[&str]| ProductSearchSpec {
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

    // Duplicate + case/whitespace variants dedupe to a single has-all
    // requirement, so the product still matches.
    let candidates = repository
        .search_catalog_candidates(
            &spec_with(&[" TEST ", "Test", "test"], &[]),
            CatalogSearchScope::All,
        )
        .await
        .unwrap();
    assert!(
        candidates
            .iter()
            .any(|candidate| candidate.id() == probe.id),
        "deduped include must match; got {} candidates",
        candidates.len()
    );

    // Has-all with an unknown category matches nothing.
    let candidates = repository
        .search_catalog_candidates(
            &spec_with(&["test", "unknown-cat"], &[]),
            CatalogSearchScope::All,
        )
        .await
        .unwrap();
    assert!(
        candidates
            .iter()
            .all(|candidate| candidate.id() != probe.id),
        "unknown include category must exclude the probe"
    );

    // Exclude variants dedupe and still exclude.
    let candidates = repository
        .search_catalog_candidates(
            &spec_with(&[], &["TEST", " test "]),
            CatalogSearchScope::All,
        )
        .await
        .unwrap();
    assert!(
        candidates
            .iter()
            .all(|candidate| candidate.id() != probe.id),
        "deduped exclude must remove the probe"
    );

    // Blank-only include normalizes to no predicate.
    let candidates = repository
        .search_catalog_candidates(&spec_with(&["   "], &[]), CatalogSearchScope::All)
        .await
        .unwrap();
    assert!(
        candidates
            .iter()
            .any(|candidate| candidate.id() == probe.id),
        "blank include must behave like no filter"
    );
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn category_counts_count_shared_and_skip_deleted_and_blank_names(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());

    let first = external_product_with_categories(
        "count-first",
        None,
        "Count first",
        &["sharedcat"],
        &[],
        &[],
    );
    let second = external_product_with_categories(
        "count-second",
        None,
        "Count second",
        &["sharedcat", "secondonly"],
        &[],
        &[],
    );
    let doomed = external_product_with_categories(
        "count-doomed",
        None,
        "Count doomed",
        &["deletedcat"],
        &[],
        &[],
    );
    repository
        .upsert_external_many(&external_batch(vec![
            first.clone(),
            second.clone(),
            doomed.clone(),
        ]))
        .await
        .unwrap();
    repository.delete(doomed.id).await.unwrap();

    // Blank-named product with a child category row (raw SQL; such rows
    // cannot be created through the domain).
    let blank_id = Uuid::new_v4();
    let now = DbTimestamp::now();
    sqlx::query(
        "INSERT INTO products (id, source, source_id, visibility, name, created_at, updated_at) \
         VALUES ($1, 'OFF', 'count-blank', 'global', '   ', $2, $2)",
    )
    .bind(blank_id)
    .bind(now)
    .execute(&pool)
    .await
    .unwrap();
    sqlx::query("INSERT INTO product_categories (product_id, category) VALUES ($1, 'blankcat')")
        .bind(blank_id)
        .execute(&pool)
        .await
        .unwrap();

    let counts = repository.category_counts().await.unwrap();
    let by_value: std::collections::HashMap<String, i64> = counts
        .iter()
        .map(|count| (count.value().0.clone(), count.count()))
        .collect();
    assert_eq!(by_value.get("sharedcat"), Some(&2));
    assert_eq!(by_value.get("secondonly"), Some(&1));
    assert!(
        !by_value.contains_key("deletedcat"),
        "soft-deleted products must not be counted"
    );
    assert!(
        !by_value.contains_key("blankcat"),
        "blank-named products must not be counted"
    );
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn concurrent_overlapping_upserts_keep_categories_with_final_aggregate(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());

    let base =
        external_product_with_categories("concurrent-cats", None, "Base", &["base-cat"], &[], &[]);
    repository
        .upsert_external_many(&external_batch(vec![base]))
        .await
        .unwrap();

    let version_a = external_product_with_categories(
        "concurrent-cats",
        None,
        "Version A",
        &["alpha-cat"],
        &[],
        &[],
    );
    let version_b = external_product_with_categories(
        "concurrent-cats",
        None,
        "Version B",
        &["beta-cat"],
        &[],
        &[],
    );
    let batch_a = external_batch(vec![version_a]);
    let batch_b = external_batch(vec![version_b]);

    let (result_a, result_b) = tokio::time::timeout(std::time::Duration::from_secs(5), async {
        tokio::join!(
            repository.upsert_external_many(&batch_a),
            repository.upsert_external_many(&batch_b),
        )
    })
    .await
    .expect("overlapping category upserts must not deadlock");
    result_a.unwrap();
    result_b.unwrap();

    let stored_id = stored_product_id(&pool, "concurrent-cats").await;
    let found = repository
        .find_by_id(ProductId(stored_id))
        .await
        .unwrap()
        .expect("product exists");
    let categories = category_strings(&found);
    match found.name.as_str() {
        "Version A" => assert_eq!(categories, vec!["alpha-cat"]),
        "Version B" => assert_eq!(categories, vec!["beta-cat"]),
        other => panic!("unexpected final product version: {other}"),
    }
    assert_eq!(
        stored_category_rows(&pool, stored_id).await,
        categories,
        "child rows must match the winning aggregate's categories"
    );
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn external_upsert_failure_in_later_chunk_rolls_back_earlier_category_writes(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());

    // Pre-existing product whose categories chunk 1 will try to change.
    let existing = external_product_with_categories(
        "a-rollback-victim",
        None,
        "Rollback victim",
        &["alpha"],
        &[],
        &[],
    );
    repository
        .upsert_external_many(&external_batch(vec![existing]))
        .await
        .unwrap();
    let victim_id = stored_product_id(&pool, "a-rollback-victim").await;

    // >1000 products so the batch spans chunks (upsert sorts by
    // (source, source_id)): the victim sorts into chunk 1, fillers
    // follow, and a PK-colliding pair sorts into chunk 2. The chunk-2
    // INSERT fails, so the whole transaction — including chunk 1's
    // category rewrites — must roll back.
    let mut batch_products = vec![external_product_with_categories(
        "a-rollback-victim",
        None,
        "Rollback victim",
        &["beta"],
        &[],
        &[],
    )];
    for index in 0..1_000 {
        batch_products.push(external_product_with_categories(
            &format!("m-filler-{index:04}"),
            None,
            "Filler",
            &["fillercat"],
            &[],
            &[],
        ));
    }
    let mut collider_a = external_product_with_categories(
        "z-collider-a",
        None,
        "Collider A",
        &["collidercat"],
        &[],
        &[],
    );
    let mut collider_b = external_product_with_categories(
        "z-collider-b",
        None,
        "Collider B",
        &["collidercat"],
        &[],
        &[],
    );
    collider_b.id = collider_a.id;
    collider_a.id = collider_b.id; // shared UUID for both (PK collision)
    batch_products.push(collider_a);
    batch_products.push(collider_b);

    let failed = repository
        .upsert_external_many(&external_batch(batch_products))
        .await;
    assert!(
        matches!(failed, Err(CatalogError::Database(_))),
        "colliding chunk must fail the whole upsert, got {failed:?}"
    );

    // Chunk 1's category change never landed: child rows still hold the
    // pre-batch set.
    assert_eq!(
        stored_category_rows(&pool, victim_id).await,
        vec!["alpha"],
        "chunk-1 category rewrite must roll back"
    );

    // No filler/collider product or category row survived either.
    let stored_source_ids: Vec<String> =
        sqlx::query_scalar("SELECT source_id FROM products WHERE source = 'OFF'")
            .fetch_all(&pool)
            .await
            .unwrap();
    let stray_source_ids: Vec<&String> = stored_source_ids
        .iter()
        .filter(|source_id| {
            source_id.starts_with("m-filler-") || source_id.starts_with("z-collider-")
        })
        .collect();
    assert!(
        stray_source_ids.is_empty(),
        "stray filler/collider products survived: {stray_source_ids:?}"
    );
    let stray_categories: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM product_categories WHERE category IN ('fillercat', 'collidercat', 'beta')",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(stray_categories, 0);
}

#[cfg_attr(
    feature = "engine-postgres",
    sqlx::test(migrations = "migrations/postgres")
)]
#[cfg_attr(
    all(feature = "engine-sqlite", not(feature = "engine-postgres")),
    sqlx::test(migrations = "migrations/sqlite")
)]
async fn external_upsert_clearing_over_500_category_pairs_in_batches(pool: DbPool) {
    let repository = PgProductRepo::new(pool.clone());

    // Two products with 501 categories each: clearing them removes
    // 1,002 pairs, exercising multi-batch delete (and insert) paths.
    let many_categories: Vec<String> = (0..501)
        .map(|index| format!("bulk-cat-{index:03}"))
        .collect();
    let make = |source_id: &str, categories: Vec<String>| {
        Product::new_external(
            ExternalSource::Off,
            ExternalProductBuilder::new(source_id, "Bulk cats").categories(categories),
            &nutrient_catalog(),
        )
        .expect("bulk product")
    };
    let first = make("bulk-first", many_categories.clone());
    let second = make("bulk-second", many_categories);
    let created = repository
        .upsert_external_many(&external_batch(vec![first, second]))
        .await
        .unwrap();
    assert_eq!(created.created, 2);

    let cleared_first = make("bulk-first", vec![]);
    let cleared_second = make("bulk-second", vec![]);
    let cleared = repository
        .upsert_external_many(&external_batch(vec![cleared_first, cleared_second]))
        .await
        .unwrap();
    assert_eq!(cleared.created, 0);
    assert_eq!(
        cleared.updated, 2,
        "both products changed (categories cleared)"
    );

    for source_id in ["bulk-first", "bulk-second"] {
        let id = stored_product_id(&pool, source_id).await;
        assert!(
            stored_category_rows(&pool, id).await.is_empty(),
            "{source_id} child rows must be fully cleared across delete batches"
        );
    }
}
