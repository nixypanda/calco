use crate::common;
use crate::common::*;
use axum::http::StatusCode;
use calco_backend::db::DbPool;
use chrono_tz::Tz;
use serde_json::{Value, json};

fn today_in_timezone(timezone: &str) -> String {
    let tz: Tz = timezone.parse().unwrap();
    chrono::Utc::now()
        .with_timezone(&tz)
        .date_naive()
        .format("%Y-%m-%d")
        .to_string()
}

#[sqlx::test]
async fn goal_defaults_and_save_flow(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let timezone = "Asia/Kolkata";
    let today = today_in_timezone(timezone);

    let unauthenticated =
        common::empty_request(axum::http::Method::GET, "/api/goal?date=2026-05-01", None);
    let (status, _headers, _body) = common::send(&router, unauthenticated).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);

    let defaults: Value = get_json(&router, "/api/goal?date=2026-05-01", &user).await;
    assert_eq!(defaults["source"], "default");
    assert!(defaults["effective_from"].is_null());
    assert_eq!(defaults["calorie_target"], "2100");
    assert_eq!(defaults["protein_target_g"], "150");
    assert_eq!(defaults["carbs_target_g"], "240");
    assert_eq!(defaults["fat_target_g"], "60");

    let create_payload = json!({
        "local_date": today,
        "device_timezone": timezone,
        "calorie_target": 2100,
        "protein_target_g": 150,
        "carbs_target_g": 240,
        "fat_target_g": 60
    });
    let saved: Value = put_json(&router, "/api/goal", &user, &create_payload, StatusCode::OK).await;
    assert_eq!(saved["source"], "saved");
    assert_eq!(saved["effective_from"], today);
    assert_eq!(saved["calorie_target"], "2100");

    let fetched: Value = get_json(&router, &format!("/api/goal?date={today}"), &user).await;
    assert_eq!(fetched["source"], "saved");
    assert_eq!(fetched["effective_from"], today);
    assert_eq!(fetched["protein_target_g"], "150");

    let overwrite_payload = json!({
        "local_date": today,
        "device_timezone": timezone,
        "calorie_target": 2290,
        "protein_target_g": 160,
        "carbs_target_g": 255,
        "fat_target_g": 70
    });
    let overwritten: Value = put_json(
        &router,
        "/api/goal",
        &user,
        &overwrite_payload,
        StatusCode::OK,
    )
    .await;
    assert_eq!(overwritten["calorie_target"], "2290");
    assert_eq!(overwritten["protein_target_g"], "160");
}

#[sqlx::test]
async fn goals_too_large_to_add_up_are_rejected(pool: DbPool) {
    let router = app(pool).await;
    let (_admin, user) = bootstrap_and_user(&router).await;
    let body = json!({
        "local_date": today_in_timezone("UTC"),
        "device_timezone": "UTC",
        "calorie_target": "7e28",
        "protein_target_g": "5e28",
        "carbs_target_g": "5e28",
        "fat_target_g": 0
    });
    let _: Value = put_json(&router, "/api/goal", &user, &body, StatusCode::BAD_REQUEST).await;
}
