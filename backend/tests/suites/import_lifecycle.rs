use crate::common::*;
use axum::http::StatusCode;
use calco_backend::catalog::domain::{
    ExternalProductBatch, ExternalProductBuilder, ExternalSource, NutrientCatalog, Product,
    ProductRepo,
};
use calco_backend::catalog::infra::PgProductRepo;
use calco_backend::db::{DbPool, DbTimestamp};
use serde_json::{Value, json};

#[sqlx::test]
async fn import_lifecycle_happy_path(pool: DbPool) {
    let router = app(pool).await;
    let admin = bootstrap_admin(&router).await;
    // Need a user too so we can call /api/foods/search later to verify products surfaced.
    let user = create_user_session(&router, &admin, "tester", "testpassword").await;

    // ── 1. Create import job ────────────────────────────────────────────
    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap().to_string();
    assert_eq!(created["source"], "OFF");

    // ── 2. Stage foods ──────────────────────────────────────────────────
    let foods_payload = json!({
        "rows": [
            {
                "row_number": 1,
                "source": "OFF",
                "source_id": "111111",
                "barcode": "111111",
                "name": "Imported Yogurt",
                "brand": "ImportCo",
                "categories": ["dairy"],
            },
            {
                "row_number": 2,
                "source": "OFF",
                "source_id": "222222",
                "barcode": "222222",
                "name": "Imported Bar",
                "brand": "ImportCo",
                "categories": ["snacks"],
            }
        ]
    });
    let staged: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &foods_payload,
        StatusCode::OK,
    )
    .await;
    assert_eq!(staged["accepted"], 2);
    assert_eq!(staged["rejected"], 0);

    // ── 3. Stage nutrients ──────────────────────────────────────────────
    let nutrients_payload = json!({
        "rows": [
            {
                "row_number": 1,
                "source": "OFF",
                "source_id": "111111",
                "nutrient_code": "ENERGY_KCAL",
                "amount_per_100g": 90
            },
            {
                "row_number": 2,
                "source": "OFF",
                "source_id": "222222",
                "nutrient_code": "ENERGY_KCAL",
                "amount_per_100g": 480
            }
        ]
    });
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/nutrients"),
        &admin,
        &nutrients_payload,
        StatusCode::OK,
    )
    .await;

    // ── 4. Stage servings ───────────────────────────────────────────────
    let servings_payload = json!({
        "rows": [
            {
                "row_number": 1,
                "source": "OFF",
                "source_id": "111111",
                "unit": "cup",
                "grams_per_unit": 245
            }
        ]
    });
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/servings"),
        &admin,
        &servings_payload,
        StatusCode::OK,
    )
    .await;

    // ── 5. Commit ───────────────────────────────────────────────────────
    let commit: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(commit["status"], "committed");
    assert_eq!(commit["products_created"], 2);
    assert_eq!(commit["nutrients_written"], 2);
    assert_eq!(commit["servings_written"], 1);

    // A terminal import cannot be committed again, so the catalog is not invoked twice.
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::CONFLICT,
    )
    .await;

    // ── 6. Status reflects committed state ──────────────────────────────
    let status: Value = get_json(&router, &format!("/api/imports/{import_id}"), &admin).await;
    assert_eq!(status["status"], "committed");
    assert!(status["committed_at"].is_string());

    // ── 7. Imported products are surfaced via the catalog barcode lookup ─
    let yogurt: Value = get_json(&router, "/api/foods/barcode/111111", &user).await;
    assert_eq!(yogurt["name"], "Imported Yogurt");
    assert_eq!(yogurt["visibility"], "global");
}

#[sqlx::test]
async fn import_commit_records_errors_for_unknown_nutrient(pool: DbPool) {
    let router = app(pool).await;
    let admin = bootstrap_admin(&router).await;

    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap().to_string();

    let foods_payload = json!({
        "rows": [{
            "row_number": 1,
            "source": "OFF",
            "source_id": "333333",
            "name": "Mystery Food",
            "categories": []
        }]
    });
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &foods_payload,
        StatusCode::OK,
    )
    .await;

    // Reference a nutrient code that doesn't exist in the catalog
    let bad_nutrients = json!({
        "rows": [{
            "row_number": 1,
            "source": "OFF",
            "source_id": "333333",
            "nutrient_code": "NOT_A_REAL_NUTRIENT",
            "amount_per_100g": 10
        }]
    });
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/nutrients"),
        &admin,
        &bad_nutrients,
        StatusCode::OK,
    )
    .await;

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::CONFLICT,
    )
    .await;

    let errors: Value =
        get_json(&router, &format!("/api/imports/{import_id}/errors"), &admin).await;
    let items = errors["items"].as_array().expect("errors items missing");
    assert_eq!(items.len(), 1, "retry must not duplicate the import error");
}

#[sqlx::test]
async fn running_import_can_be_committed(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "USDA" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap();
    let foods_payload = json!({
        "rows": [{
            "row_number": 1,
            "source": "USDA",
            "source_id": "resume-1",
            "name": "Resumable food",
            "categories": []
        }]
    });
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &foods_payload,
        StatusCode::OK,
    )
    .await;
    sqlx::query("UPDATE imports SET status = 'running' WHERE id = $1")
        .bind(uuid::Uuid::parse_str(import_id).unwrap())
        .execute(&pool)
        .await
        .unwrap();

    let committed: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(committed["status"], "committed");
}

#[sqlx::test]
async fn retrying_invalid_staging_does_not_duplicate_errors(pool: DbPool) {
    let router = app(pool).await;
    let admin = bootstrap_admin(&router).await;
    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "USDA" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap();
    let invalid_food = json!({
        "rows": [{
            "row_number": null,
            "source": "",
            "source_id": "",
            "name": "",
            "categories": []
        }]
    });

    for _ in 0..2 {
        let staged: Value = post_json(
            &router,
            &format!("/api/imports/{import_id}/foods"),
            &admin,
            &invalid_food,
            StatusCode::OK,
        )
        .await;
        assert_eq!(staged["accepted"], 0);
        assert_eq!(staged["rejected"], 1);
    }

    let errors: Value =
        get_json(&router, &format!("/api/imports/{import_id}/errors"), &admin).await;
    let items = errors["items"].as_array().expect("errors items missing");
    assert_eq!(items.len(), 1);
    assert!(items[0]["row_number"].is_null());
}

#[sqlx::test]
async fn validation_failure_marks_import_failed(pool: DbPool) {
    let router = app(pool).await;
    let admin = bootstrap_admin(&router).await;
    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap();
    let duplicate_after_normalization = json!({
        "rows": [
            {
                "row_number": 1,
                "source": "OFF",
                "source_id": "duplicate",
                "name": "First",
                "categories": []
            },
            {
                "row_number": 2,
                "source": "OFF",
                "source_id": " duplicate ",
                "name": "Second",
                "categories": []
            }
        ]
    });
    let staged: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &duplicate_after_normalization,
        StatusCode::OK,
    )
    .await;
    assert_eq!(staged["accepted"], 2);

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::BAD_REQUEST,
    )
    .await;
    let status: Value = get_json(&router, &format!("/api/imports/{import_id}"), &admin).await;
    assert_eq!(status["status"], "failed");
    assert!(status["failed_at"].is_string());

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::CONFLICT,
    )
    .await;
}

#[sqlx::test]
async fn committed_import_is_not_replayed(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap();
    sqlx::query("UPDATE imports SET status = 'committed', committed_at = $2 WHERE id = $1")
        .bind(uuid::Uuid::parse_str(import_id).unwrap())
        .bind(DbTimestamp::now())
        .execute(&pool)
        .await
        .unwrap();

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::CONFLICT,
    )
    .await;
}

async fn stage_import_food(
    router: &axum::Router,
    admin: &str,
    import_id: &str,
    categories: Vec<String>,
) {
    let payload = json!({
        "rows": [{
            "row_number": 1,
            "source": "OFF",
            "source_id": "stage-cats-1",
            "barcode": "stage-cats-barcode",
            "name": "Staged Cats Food",
            "categories": categories,
        }]
    });
    let staged: Value = post_json(
        router,
        &format!("/api/imports/{import_id}/foods"),
        admin,
        &payload,
        StatusCode::OK,
    )
    .await;
    assert_eq!(staged["accepted"], 1);
}

async fn staged_child_categories(pool: &DbPool, import_uuid: uuid::Uuid) -> Vec<String> {
    sqlx::query_scalar::<_, String>(
        "SELECT category FROM staging_product_categories \
         WHERE import_id = $1 AND source = 'OFF' AND source_id = 'stage-cats-1' \
         ORDER BY category",
    )
    .bind(import_uuid)
    .fetch_all(pool)
    .await
    .expect("staged child rows")
}

async fn staged_legacy_categories(pool: &DbPool, import_uuid: uuid::Uuid) -> Vec<String> {
    sqlx::query_scalar::<_, Vec<String>>(
        "SELECT categories FROM staging_products \
         WHERE import_id = $1 AND source = 'OFF' AND source_id = 'stage-cats-1'",
    )
    .bind(import_uuid)
    .fetch_one(pool)
    .await
    .expect("staged legacy array")
}

#[sqlx::test]
async fn import_staging_categories_roundtrip_and_restage_replaces(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let user = create_user_session(&router, &admin, "stage-cats-user", "testpassword").await;

    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap().to_string();
    let import_uuid = uuid::Uuid::parse_str(&import_id).unwrap();

    // First stage (mixed case + duplicate input): child rows are the
    // normalized set, and the legacy array is dual-written sorted.
    stage_import_food(
        &router,
        &admin,
        &import_id,
        vec!["Snacks".into(), "dairy".into(), "DAIRY".into()],
    )
    .await;
    assert_eq!(
        staged_child_categories(&pool, import_uuid).await,
        vec!["dairy", "snacks"]
    );
    assert_eq!(
        staged_legacy_categories(&pool, import_uuid).await,
        vec!["dairy", "snacks"]
    );

    // Re-staging different categories replaces stale child rows.
    stage_import_food(&router, &admin, &import_id, vec!["Replacement".into()]).await;
    assert_eq!(
        staged_child_categories(&pool, import_uuid).await,
        vec!["replacement"]
    );
    assert_eq!(
        staged_legacy_categories(&pool, import_uuid).await,
        vec!["replacement"]
    );

    // Re-staging identical categories is idempotent (no PK errors).
    stage_import_food(&router, &admin, &import_id, vec!["replacement".into()]).await;
    assert_eq!(
        staged_child_categories(&pool, import_uuid).await,
        vec!["replacement"]
    );

    // Re-staging an empty set leaves zero child rows.
    stage_import_food(&router, &admin, &import_id, vec![]).await;
    assert!(staged_child_categories(&pool, import_uuid).await.is_empty());
    assert!(
        staged_legacy_categories(&pool, import_uuid)
            .await
            .is_empty()
    );

    // Final categories, a nutrient, then commit.
    stage_import_food(&router, &admin, &import_id, vec!["final-cat".into()]).await;
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/nutrients"),
        &admin,
        &json!({
            "rows": [{
                "row_number": 1,
                "source": "OFF",
                "source_id": "stage-cats-1",
                "nutrient_code": "ENERGY_KCAL",
                "amount_per_100g": 90
            }]
        }),
        StatusCode::OK,
    )
    .await;
    let commit: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(commit["status"], "committed");
    assert_eq!(commit["products_created"], 1);

    // Committed product carries the staged categories in child rows,
    // the dual-written array matches, and API reads/search see them.
    let product: Value = get_json(&router, "/api/foods/barcode/stage-cats-barcode", &user).await;
    assert_eq!(product["categories"], json!(["final-cat"]));
    let product_uuid = uuid::Uuid::parse_str(product["id"].as_str().unwrap()).unwrap();
    let committed_child_rows: Vec<String> = sqlx::query_scalar(
        "SELECT category FROM product_categories WHERE product_id = $1 ORDER BY category",
    )
    .bind(product_uuid)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(committed_child_rows, vec!["final-cat"]);
    let committed_legacy: Vec<String> =
        sqlx::query_scalar("SELECT categories FROM products WHERE id = $1")
            .bind(product_uuid)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(committed_legacy, vec!["final-cat"]);

    let search: Value = get_json(
        &router,
        "/api/foods/search?q=category:final-cat&scope=all",
        &user,
    )
    .await;
    let ids: Vec<&str> = search["items"]
        .as_array()
        .expect("search items")
        .iter()
        .filter_map(|item| item["id"].as_str())
        .collect();
    assert!(
        ids.contains(&product["id"].as_str().unwrap()),
        "committed categories must be searchable; got {ids:?}"
    );
}

#[sqlx::test]
async fn import_staging_same_call_duplicate_identity_keeps_last_categories(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let user = create_user_session(&router, &admin, "dup-staging-user", "testpassword").await;

    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap().to_string();
    let import_uuid = uuid::Uuid::parse_str(&import_id).unwrap();

    // One call, same identity twice with different categories.
    let staged: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &json!({
            "rows": [
                {
                    "row_number": 1,
                    "source": "OFF",
                    "source_id": "dup-staging-1",
                    "barcode": "dup-staging-barcode",
                    "name": "First staging",
                    "categories": ["first-cat"],
                },
                {
                    "row_number": 2,
                    "source": "OFF",
                    "source_id": "dup-staging-1",
                    "barcode": "dup-staging-barcode",
                    "name": "Second staging",
                    "categories": [" Second-Cat ", "second-cat"],
                }
            ]
        }),
        StatusCode::OK,
    )
    .await;
    assert_eq!(staged["accepted"], 2);

    // Exactly one staging row, carrying the LAST category set in both
    // the child table and the dual-written legacy array.
    let parent_count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM staging_products WHERE import_id = $1 AND source_id = 'dup-staging-1'",
    )
    .bind(import_uuid)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(parent_count, 1);
    let child_rows: Vec<String> = sqlx::query_scalar(
        "SELECT category FROM staging_product_categories \
         WHERE import_id = $1 AND source_id = 'dup-staging-1' ORDER BY category",
    )
    .bind(import_uuid)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(child_rows, vec!["second-cat"]);
    let legacy: Vec<String> = sqlx::query_scalar(
        "SELECT categories FROM staging_products WHERE import_id = $1 AND source_id = 'dup-staging-1'",
    )
    .bind(import_uuid)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(legacy, vec!["second-cat"]);

    // Commit (with a nutrient so the catalog aggregate is complete)
    // surfaces only the last category set.
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/nutrients"),
        &admin,
        &json!({
            "rows": [{
                "row_number": 1,
                "source": "OFF",
                "source_id": "dup-staging-1",
                "nutrient_code": "ENERGY_KCAL",
                "amount_per_100g": 10
            }]
        }),
        StatusCode::OK,
    )
    .await;
    let commit: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(commit["status"], "committed");
    assert_eq!(commit["products_created"], 1);

    let product: Value = get_json(&router, "/api/foods/barcode/dup-staging-barcode", &user).await;
    assert_eq!(product["name"], "Second staging");
    assert_eq!(product["categories"], json!(["second-cat"]));
}

#[sqlx::test]
async fn import_staging_commit_reads_child_categories_not_legacy_array(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let user = create_user_session(&router, &admin, "stage-div-user", "testpassword").await;

    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "OFF" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap().to_string();
    let import_uuid = uuid::Uuid::parse_str(&import_id).unwrap();

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &json!({
            "rows": [{
                "row_number": 1,
                "source": "OFF",
                "source_id": "stage-divergence-1",
                "barcode": "staging-divergence-barcode",
                "name": "Staging Divergence Food",
                "categories": ["child-cat"],
            }]
        }),
        StatusCode::OK,
    )
    .await;

    // Diverge: legacy staging array says legacy-cat; child rows still
    // say child-cat. prepare_commit must read the child table.
    sqlx::query(
        "UPDATE staging_products SET categories = ARRAY['legacy-cat'] \
         WHERE import_id = $1 AND source_id = 'stage-divergence-1'",
    )
    .bind(import_uuid)
    .execute(&pool)
    .await
    .unwrap();

    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/nutrients"),
        &admin,
        &json!({
            "rows": [{
                "row_number": 1,
                "source": "OFF",
                "source_id": "stage-divergence-1",
                "nutrient_code": "ENERGY_KCAL",
                "amount_per_100g": 10
            }]
        }),
        StatusCode::OK,
    )
    .await;
    let commit: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(commit["status"], "committed");

    let product: Value = get_json(
        &router,
        "/api/foods/barcode/staging-divergence-barcode",
        &user,
    )
    .await;
    assert_eq!(
        product["categories"],
        json!(["child-cat"]),
        "committed product must carry the staged CHILD category, not the tampered legacy array"
    );
    let product_uuid = uuid::Uuid::parse_str(product["id"].as_str().unwrap()).unwrap();
    let legacy: Vec<String> = sqlx::query_scalar("SELECT categories FROM products WHERE id = $1")
        .bind(product_uuid)
        .fetch_one(&pool)
        .await
        .unwrap();
    assert_eq!(
        legacy,
        vec!["child-cat"],
        "upsert dual-write must overwrite the product legacy array from the child-sourced set"
    );
}

#[sqlx::test]
async fn running_import_reapplies_catalog_after_pre_finalize_crash(pool: DbPool) {
    let router = app(pool.clone()).await;
    let admin = bootstrap_admin(&router).await;
    let created: Value = post_json(
        &router,
        "/api/imports",
        &admin,
        &json!({ "source": "USDA" }),
        StatusCode::CREATED,
    )
    .await;
    let import_id = created["id"].as_str().unwrap();
    let import_uuid = uuid::Uuid::parse_str(import_id).unwrap();
    let _: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/foods"),
        &admin,
        &json!({
            "rows": [{
                "row_number": 1,
                "source": "USDA",
                "source_id": "crash-window",
                "barcode": "crash-window-barcode",
                "name": "Crash window food",
                "categories": ["crashcat"]
            }]
        }),
        StatusCode::OK,
    )
    .await;
    sqlx::query("UPDATE imports SET status = 'running' WHERE id = $1")
        .bind(import_uuid)
        .execute(&pool)
        .await
        .unwrap();

    // Simulate the pre-crash catalog write (with a stale category);
    // the replayed commit must converge to the staged categories.
    let product = Product::new_external(
        ExternalSource::Usda,
        ExternalProductBuilder::new("crash-window", "Crash window food")
            .barcode(Some("crash-window-barcode".into()))
            .categories(vec!["stale-cat".into()]),
        &NutrientCatalog::default(),
    )
    .unwrap();
    let batch = ExternalProductBatch::new(vec![product]).unwrap();
    let catalog_result = PgProductRepo::new(pool.clone())
        .upsert_external_many(&batch)
        .await
        .unwrap();
    assert_eq!(catalog_result.created, 1);

    let committed: Value = post_json(
        &router,
        &format!("/api/imports/{import_id}/commit"),
        &admin,
        &json!({}),
        StatusCode::OK,
    )
    .await;
    assert_eq!(committed["products_created"], 0);
    assert_eq!(committed["status"], "committed");

    let found = PgProductRepo::new(pool.clone())
        .find_by_barcode("crash-window-barcode", None)
        .await
        .unwrap()
        .expect("replayed product exists");
    let categories: Vec<String> = found
        .categories
        .iter()
        .map(|category| category.0.clone())
        .collect();
    assert_eq!(
        categories,
        vec!["crashcat"],
        "crash replay must replace the stale category with the staged one"
    );
    let child_rows: Vec<String> = sqlx::query_scalar(
        "SELECT category FROM product_categories WHERE product_id = $1 ORDER BY category",
    )
    .bind(found.id.0)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(
        child_rows,
        vec!["crashcat"],
        "no stale category rows after replay"
    );
    let legacy: Vec<String> = sqlx::query_scalar("SELECT categories FROM products WHERE id = $1")
        .bind(found.id.0)
        .fetch_one(&pool)
        .await
        .unwrap();
    assert_eq!(
        legacy,
        vec!["crashcat"],
        "dual-written legacy array must match the replayed child set"
    );
}
