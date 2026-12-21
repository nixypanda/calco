use crate::db::batch::{insert_chunked, resolve_nutrient_ids};
use crate::db::{DbPool, DbTimestamp, DbTransaction, QB};
use crate::shared::amount::Amount;
use async_trait::async_trait;
use chrono::NaiveDate;
use sea_query::{
    Alias, CaseStatement, Condition, DeleteStatement, Expr, ExprTrait, Func, Iden, JoinType, Order,
    OverStatement, Query, SelectStatement, UpdateStatement, WindowStatement,
};
use sea_query_sqlx::SqlxBinder;
use std::ops::Bound;
use uuid::Uuid;

use crate::catalog::domain::*;
use crate::journal::food_log::domain::*;
use crate::journal::meal::domain::MealId;

#[derive(Iden)]
enum FoodLogs {
    Table,
    Id,
    UserId,
    LogDate,
    MealSlot,
    DeviceTimezone,
    ItemProductId,
    ItemMealId,
    ItemName,
    ItemBrand,
    Quantity,
    Unit,
    Notes,
    IdempotencyKey,
    RequestFingerprint,
    CreatedAt,
    UpdatedAt,
}

#[derive(Iden)]
enum FoodLogNutrients {
    Table,
    FoodLogId,
    NutrientId,
    Amount,
    Unit,
}

#[derive(Iden)]
enum Nutrients {
    Table,
    Id,
    Code,
}

#[derive(Iden)]
enum Meals {
    Table,
    Id,
}

fn food_log_columns() -> [FoodLogs; 16] {
    [
        FoodLogs::Id,
        FoodLogs::UserId,
        FoodLogs::LogDate,
        FoodLogs::MealSlot,
        FoodLogs::DeviceTimezone,
        FoodLogs::ItemProductId,
        FoodLogs::ItemMealId,
        FoodLogs::ItemName,
        FoodLogs::ItemBrand,
        FoodLogs::Quantity,
        FoodLogs::Unit,
        FoodLogs::Notes,
        FoodLogs::IdempotencyKey,
        FoodLogs::RequestFingerprint,
        FoodLogs::CreatedAt,
        FoodLogs::UpdatedAt,
    ]
}

fn food_log_load_snapshots_statement(food_log_id: Uuid) -> SelectStatement {
    Query::select()
        .column((FoodLogNutrients::Table, FoodLogNutrients::Amount))
        .column((FoodLogNutrients::Table, FoodLogNutrients::Unit))
        .column((Nutrients::Table, Nutrients::Code))
        .from(FoodLogNutrients::Table)
        .join(
            JoinType::InnerJoin,
            Nutrients::Table,
            Expr::col((Nutrients::Table, Nutrients::Id))
                .equals((FoodLogNutrients::Table, FoodLogNutrients::NutrientId)),
        )
        .and_where(
            Expr::col((FoodLogNutrients::Table, FoodLogNutrients::FoodLogId)).eq(food_log_id),
        )
        .order_by(Nutrients::Code, Order::Asc)
        .to_owned()
}

const FOOD_LOG_LOAD_BATCH_SIZE: usize = 500;

fn food_log_join_snapshots_statement(ids: &[Uuid]) -> SelectStatement {
    Query::select()
        .column((FoodLogNutrients::Table, FoodLogNutrients::FoodLogId))
        .column((FoodLogNutrients::Table, FoodLogNutrients::Amount))
        .column((FoodLogNutrients::Table, FoodLogNutrients::Unit))
        .column((Nutrients::Table, Nutrients::Code))
        .from(FoodLogNutrients::Table)
        .join(
            JoinType::InnerJoin,
            Nutrients::Table,
            Expr::col((Nutrients::Table, Nutrients::Id))
                .equals((FoodLogNutrients::Table, FoodLogNutrients::NutrientId)),
        )
        .and_where(
            Expr::col((FoodLogNutrients::Table, FoodLogNutrients::FoodLogId)).is_in(ids.to_vec()),
        )
        .order_by(FoodLogNutrients::FoodLogId, Order::Asc)
        .order_by(Nutrients::Code, Order::Asc)
        .to_owned()
}

fn food_log_find_by_id_statement(id: Uuid) -> SelectStatement {
    Query::select()
        .columns(food_log_columns())
        .from(FoodLogs::Table)
        .and_where(Expr::col(FoodLogs::Id).eq(id))
        .to_owned()
}

fn food_log_list_by_user_and_date_statement(user_id: Uuid, log_date: NaiveDate) -> SelectStatement {
    let slot_rank = CaseStatement::new()
        .case(
            Expr::col(FoodLogs::MealSlot).eq(MealSlot::Breakfast.as_str()),
            1_i32,
        )
        .case(
            Expr::col(FoodLogs::MealSlot).eq(MealSlot::Lunch.as_str()),
            2_i32,
        )
        .case(
            Expr::col(FoodLogs::MealSlot).eq(MealSlot::Dinner.as_str()),
            3_i32,
        )
        .case(
            Expr::col(FoodLogs::MealSlot).eq(MealSlot::Snack.as_str()),
            4_i32,
        )
        .case(
            Expr::col(FoodLogs::MealSlot).eq(MealSlot::LateNightSnack.as_str()),
            5_i32,
        )
        .finally(6_i32);

    Query::select()
        .columns(food_log_columns())
        .from(FoodLogs::Table)
        .and_where(Expr::col(FoodLogs::UserId).eq(user_id))
        .and_where(Expr::col(FoodLogs::LogDate).eq(log_date))
        .order_by_expr(slot_rank.into(), Order::Asc)
        .order_by(FoodLogs::CreatedAt, Order::Desc)
        .order_by(FoodLogs::Id, Order::Desc)
        .to_owned()
}

fn food_log_update_statement(log: &FoodLog) -> UpdateStatement {
    let (product_id, meal_id, item_name, item_brand) = item_to_columns(log.item());

    Query::update()
        .table(FoodLogs::Table)
        .value(FoodLogs::LogDate, log.log_date())
        .value(
            FoodLogs::MealSlot,
            log.meal_slot().map(|slot| slot.as_str()),
        )
        .value(FoodLogs::DeviceTimezone, log.device_timezone())
        .value(FoodLogs::ItemProductId, product_id)
        .value(FoodLogs::ItemMealId, meal_id)
        .value(FoodLogs::ItemName, item_name)
        .value(FoodLogs::ItemBrand, item_brand)
        .value(FoodLogs::Quantity, log.quantity_amount())
        .value(FoodLogs::Unit, log.quantity_unit().0.as_str())
        .value(FoodLogs::Notes, log.notes())
        .value(
            FoodLogs::UpdatedAt,
            DbTimestamp::from_datetime(log.updated_at()),
        )
        .and_where(Expr::col(FoodLogs::Id).eq(log.id().0))
        .to_owned()
}

fn food_log_delete_statement(id: Uuid) -> DeleteStatement {
    Query::delete()
        .from_table(FoodLogs::Table)
        .and_where(Expr::col(FoodLogs::Id).eq(id))
        .to_owned()
}

fn food_log_find_by_user_and_key_statement(
    user_id: Uuid,
    idempotency_key: &str,
) -> SelectStatement {
    Query::select()
        .columns(food_log_columns())
        .from(FoodLogs::Table)
        .and_where(Expr::col(FoodLogs::UserId).eq(user_id))
        .and_where(Expr::col(FoodLogs::IdempotencyKey).eq(idempotency_key))
        .to_owned()
}

fn food_log_nutrient_delete_by_food_log_id_statement(food_log_id: Uuid) -> DeleteStatement {
    Query::delete()
        .from_table(FoodLogNutrients::Table)
        .and_where(Expr::col(FoodLogNutrients::FoodLogId).eq(food_log_id))
        .to_owned()
}

#[derive(Clone)]
pub struct SqliteFoodLogRepo {
    pool: DbPool,
}

impl SqliteFoodLogRepo {
    pub fn new(pool: DbPool) -> Self {
        Self { pool }
    }

    async fn find_one(&self, statement: SelectStatement) -> Result<Option<FoodLog>, JournalError> {
        let mut tx = crate::db::begin_read_snapshot(&self.pool).await?;
        let (sql, values) = statement.build_sqlx(QB);
        let row =
            sqlx::query_as_with::<_, FoodLogRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_optional(&mut *tx)
                .await?;
        let result = match row {
            Some(row) => {
                let snapshots = load_snapshots(&mut tx, row.id).await?;
                Some(food_log_row_to_food_log(row, snapshots)?)
            }
            None => None,
        };
        tx.commit().await?;
        Ok(result)
    }
}

async fn load_snapshots(
    tx: &mut DbTransaction<'_>,
    food_log_id: Uuid,
) -> Result<Vec<FoodLogNutrientSnapshot>, JournalError> {
    let (sql, values) = food_log_load_snapshots_statement(food_log_id).build_sqlx(QB);
    let rows =
        sqlx::query_as_with::<_, NutrientSnapshotRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .fetch_all(&mut **tx)
            .await?;

    let mut snapshots: Vec<FoodLogNutrientSnapshot> = rows
        .into_iter()
        .map(|r| FoodLogNutrientSnapshot {
            nutrient_code: NutrientCode(r.code),
            amount: r.amount,
            unit: UnitCode(r.unit),
        })
        .collect();
    snapshots.sort_by(|left, right| {
        compare_nutrient_codes(&left.nutrient_code.0, &right.nutrient_code.0)
    });
    Ok(snapshots)
}

async fn rows_to_food_logs(
    tx: &mut DbTransaction<'_>,
    rows: Vec<FoodLogRow>,
) -> Result<Vec<FoodLog>, JournalError> {
    if rows.is_empty() {
        return Ok(Vec::new());
    }

    let mut ids: Vec<Uuid> = rows.iter().map(|r| r.id).collect();
    ids.sort_unstable();
    ids.dedup();
    let mut snapshot_rows = Vec::new();
    for chunk in ids.chunks(FOOD_LOG_LOAD_BATCH_SIZE) {
        let (sql, values) = food_log_join_snapshots_statement(chunk).build_sqlx(QB);
        let chunk_rows = sqlx::query_as_with::<_, FoodLogSnapshotJoinRow, _>(
            sqlx::AssertSqlSafe(sql.as_str()),
            values,
        )
        .fetch_all(&mut **tx)
        .await?;
        snapshot_rows.extend(chunk_rows);
    }

    let mut snapshots_by_log: std::collections::HashMap<Uuid, Vec<FoodLogNutrientSnapshot>> =
        std::collections::HashMap::new();
    for s in snapshot_rows {
        snapshots_by_log
            .entry(s.food_log_id)
            .or_default()
            .push(FoodLogNutrientSnapshot {
                nutrient_code: NutrientCode(s.code),
                amount: s.amount,
                unit: UnitCode(s.unit),
            });
    }

    let mut results = Vec::with_capacity(rows.len());
    for r in rows {
        let mut snapshots = snapshots_by_log.remove(&r.id).unwrap_or_default();
        snapshots.sort_by(|left, right| {
            compare_nutrient_codes(&left.nutrient_code.0, &right.nutrient_code.0)
        });
        results.push(food_log_row_to_food_log(r, snapshots)?);
    }
    Ok(results)
}

fn food_log_list_meal_recency_by_user_statement(user_id: Uuid) -> SelectStatement {
    Query::select()
        .column((FoodLogs::Table, FoodLogs::ItemMealId))
        .expr_as(
            Func::max(Expr::col((FoodLogs::Table, FoodLogs::LogDate))),
            Alias::new("last_log_date"),
        )
        .expr_as(
            Func::max(Expr::col((FoodLogs::Table, FoodLogs::CreatedAt))),
            Alias::new("last_logged_at"),
        )
        .from(FoodLogs::Table)
        .join(
            JoinType::InnerJoin,
            Meals::Table,
            Expr::col((Meals::Table, Meals::Id)).equals((FoodLogs::Table, FoodLogs::ItemMealId)),
        )
        .and_where(Expr::col((FoodLogs::Table, FoodLogs::UserId)).eq(user_id))
        .and_where(Expr::col((FoodLogs::Table, FoodLogs::ItemMealId)).is_not_null())
        .group_by_col((FoodLogs::Table, FoodLogs::ItemMealId))
        .to_owned()
}

fn food_log_list_product_recency_by_user_statement(user_id: Uuid) -> SelectStatement {
    Query::select()
        .column((FoodLogs::Table, FoodLogs::ItemProductId))
        .expr_as(
            Func::max(Expr::col((FoodLogs::Table, FoodLogs::LogDate))),
            Alias::new("last_log_date"),
        )
        .expr_as(
            Func::max(Expr::col((FoodLogs::Table, FoodLogs::CreatedAt))),
            Alias::new("last_logged_at"),
        )
        .from(FoodLogs::Table)
        .and_where(Expr::col((FoodLogs::Table, FoodLogs::UserId)).eq(user_id))
        .and_where(Expr::col((FoodLogs::Table, FoodLogs::ItemProductId)).is_not_null())
        .group_by_col((FoodLogs::Table, FoodLogs::ItemProductId))
        .to_owned()
}

fn food_log_list_latest_by_user_and_items_statement(
    user_id: Uuid,
    items: &[FoodLogItemRef],
) -> SelectStatement {
    let product_ids: Vec<Uuid> = items
        .iter()
        .filter_map(|item| match item {
            FoodLogItemRef::Product(id) => Some(id.0),
            FoodLogItemRef::Meal(_) => None,
        })
        .collect();
    let meal_ids: Vec<Uuid> = items
        .iter()
        .filter_map(|item| match item {
            FoodLogItemRef::Product(_) => None,
            FoodLogItemRef::Meal(id) => Some(id.0),
        })
        .collect();

    let mut item_condition = Condition::any();
    if !product_ids.is_empty() {
        item_condition = item_condition.add(Expr::col(FoodLogs::ItemProductId).is_in(product_ids));
    }
    if !meal_ids.is_empty() {
        item_condition = item_condition.add(Expr::col(FoodLogs::ItemMealId).is_in(meal_ids));
    }

    // Rank each item's logs in SQL so only its latest row leaves the database:
    // the old fetch-everything-then-dedupe-in-Rust approach transferred every
    // historical log for every item on the page.
    let mut window = WindowStatement::partition_by(FoodLogs::ItemProductId);
    window.add_partition_by(Expr::col(FoodLogs::ItemMealId));
    window.order_by(FoodLogs::LogDate, Order::Desc);
    window.order_by(FoodLogs::CreatedAt, Order::Desc);
    window.order_by(FoodLogs::Id, Order::Desc);

    let ranked = Query::select()
        .columns(food_log_columns())
        .expr_window_as(
            Func::cust(Alias::new("ROW_NUMBER")),
            window,
            Alias::new("row_number"),
        )
        .from(FoodLogs::Table)
        .and_where(Expr::col(FoodLogs::UserId).eq(user_id))
        .cond_where(item_condition)
        .to_owned();

    Query::select()
        .columns(food_log_columns())
        .from_subquery(ranked, Alias::new("ranked"))
        .and_where(Expr::col(Alias::new("row_number")).eq(1))
        .order_by(FoodLogs::LogDate, Order::Desc)
        .order_by(FoodLogs::CreatedAt, Order::Desc)
        .order_by(FoodLogs::Id, Order::Desc)
        .to_owned()
}

fn food_log_list_by_filter_statement(filter: FoodLogListFilter) -> SelectStatement {
    let FoodLogListFilter {
        user_id,
        date_range,
        meal_slot,
        items,
    } = filter;

    let product_ids: Vec<Uuid> = items
        .iter()
        .filter_map(|item| match item {
            FoodLogItemRef::Product(id) => Some(id.0),
            FoodLogItemRef::Meal(_) => None,
        })
        .collect();
    let meal_ids: Vec<Uuid> = items
        .iter()
        .filter_map(|item| match item {
            FoodLogItemRef::Product(_) => None,
            FoodLogItemRef::Meal(id) => Some(id.0),
        })
        .collect();

    let mut query = Query::select();
    query
        .columns([
            FoodLogs::Id,
            FoodLogs::UserId,
            FoodLogs::LogDate,
            FoodLogs::MealSlot,
            FoodLogs::DeviceTimezone,
            FoodLogs::ItemProductId,
            FoodLogs::ItemMealId,
            FoodLogs::ItemName,
            FoodLogs::ItemBrand,
            FoodLogs::Quantity,
            FoodLogs::Unit,
            FoodLogs::Notes,
            FoodLogs::IdempotencyKey,
            FoodLogs::RequestFingerprint,
            FoodLogs::CreatedAt,
            FoodLogs::UpdatedAt,
        ])
        .from(FoodLogs::Table)
        .and_where(Expr::col(FoodLogs::UserId).eq(user_id));

    push_date_bound(&mut query, &date_range.start, true);
    push_date_bound(&mut query, &date_range.end, false);

    if let Some(slot) = meal_slot {
        query.and_where(Expr::col(FoodLogs::MealSlot).eq(slot.as_str()));
    }

    if !items.is_empty() {
        let mut item_condition = Condition::any();

        if !product_ids.is_empty() {
            item_condition =
                item_condition.add(Expr::col(FoodLogs::ItemProductId).is_in(product_ids));
        }

        if !meal_ids.is_empty() {
            item_condition = item_condition.add(Expr::col(FoodLogs::ItemMealId).is_in(meal_ids));
        }

        query.cond_where(item_condition);
    }

    query
        .order_by(FoodLogs::LogDate, Order::Desc)
        .order_by(FoodLogs::CreatedAt, Order::Desc)
        .order_by(FoodLogs::Id, Order::Desc);

    query
}

async fn fetch_food_log_filter_rows(
    tx: &mut DbTransaction<'_>,
    filter: FoodLogListFilter,
) -> Result<Vec<FoodLogRow>, JournalError> {
    let statement = food_log_list_by_filter_statement(filter);
    let (sql, values) = statement.build_sqlx(QB);
    let rows = sqlx::query_as_with::<_, FoodLogRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
        .fetch_all(&mut **tx)
        .await?;
    Ok(rows)
}

async fn fetch_food_log_item_rows(
    tx: &mut DbTransaction<'_>,
    user_id: Uuid,
    items: &[FoodLogItemRef],
) -> Result<Vec<FoodLogRow>, JournalError> {
    let statement = food_log_list_latest_by_user_and_items_statement(user_id, items);
    let (sql, values) = statement.build_sqlx(QB);
    let rows = sqlx::query_as_with::<_, FoodLogRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
        .fetch_all(&mut **tx)
        .await?;
    Ok(rows)
}

fn push_date_bound(query: &mut SelectStatement, bound: &Bound<NaiveDate>, is_start: bool) {
    match bound {
        Bound::Included(date) => {
            let expression = if is_start {
                Expr::col(FoodLogs::LogDate).gte(*date)
            } else {
                Expr::col(FoodLogs::LogDate).lte(*date)
            };
            query.and_where(expression);
        }
        Bound::Excluded(date) => {
            let expression = if is_start {
                Expr::col(FoodLogs::LogDate).gt(*date)
            } else {
                Expr::col(FoodLogs::LogDate).lt(*date)
            };
            query.and_where(expression);
        }
        Bound::Unbounded => {}
    }
}

fn food_log_row_to_food_log(
    row: FoodLogRow,
    snapshots: Vec<FoodLogNutrientSnapshot>,
) -> Result<FoodLog, JournalError> {
    let item = match (row.item_product_id, row.item_meal_id) {
        (Some(_), Some(_)) => {
            return Err(JournalError::Internal(
                "food log has both item references".into(),
            ));
        }
        (Some(pid), None) => FoodLogItemSnapshot::Product {
            id: ProductId(pid),
            name: row.item_name,
            brand: row.item_brand,
        },
        (None, Some(mid)) => FoodLogItemSnapshot::Meal {
            id: MealId(mid),
            name: row.item_name,
        },
        (None, None) => FoodLogItemSnapshot::AdHoc {
            name: row.item_name,
            brand: row.item_brand,
        },
    };

    Ok(FoodLog::restore(
        FoodLogId(row.id),
        row.user_id,
        row.log_date,
        row.meal_slot.and_then(|s| s.parse().ok()),
        row.device_timezone,
        item,
        row.quantity,
        UnitCode(row.unit),
        snapshots,
        row.notes,
        row.idempotency_key,
        row.request_fingerprint,
        row.created_at.into(),
        row.updated_at.into(),
    ))
}

#[async_trait]
impl FoodLogRepo for SqliteFoodLogRepo {
    async fn create(&self, log: &FoodLog) -> Result<(), JournalError> {
        self.create_many(std::slice::from_ref(log)).await
    }

    async fn create_many(&self, logs: &[FoodLog]) -> Result<(), JournalError> {
        let mut tx = crate::db::begin_write(&self.pool).await?;

        for log in logs {
            insert_food_log(&mut tx, log).await?;
        }

        tx.commit().await?;
        Ok(())
    }

    async fn find_by_id(&self, id: FoodLogId) -> Result<Option<FoodLog>, JournalError> {
        self.find_one(food_log_find_by_id_statement(id.0)).await
    }

    async fn find_by_user_and_key(
        &self,
        user_id: Uuid,
        idempotency_key: &IdempotencyKey,
    ) -> Result<Option<FoodLog>, JournalError> {
        self.find_one(food_log_find_by_user_and_key_statement(
            user_id,
            idempotency_key.as_str(),
        ))
        .await
    }

    async fn list_by_user_and_date(
        &self,
        user_id: Uuid,
        log_date: NaiveDate,
    ) -> Result<Vec<FoodLog>, JournalError> {
        let mut tx = crate::db::begin_read_snapshot(&self.pool).await?;
        let (sql, values) =
            food_log_list_by_user_and_date_statement(user_id, log_date).build_sqlx(QB);
        let rows =
            sqlx::query_as_with::<_, FoodLogRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_all(&mut *tx)
                .await?;

        let result = rows_to_food_logs(&mut tx, rows).await?;
        tx.commit().await?;
        Ok(result)
    }

    async fn list_by_filter(
        &self,
        filter: FoodLogListFilter,
    ) -> Result<Vec<FoodLog>, JournalError> {
        let mut tx = crate::db::begin_read_snapshot(&self.pool).await?;
        let rows = if filter.items.len() <= FOOD_LOG_LOAD_BATCH_SIZE {
            fetch_food_log_filter_rows(&mut tx, filter).await?
        } else {
            let FoodLogListFilter {
                user_id,
                date_range,
                meal_slot,
                items,
            } = filter;
            let mut seen_ids = std::collections::HashSet::new();
            let mut rows = Vec::new();
            for item_batch in items.chunks(FOOD_LOG_LOAD_BATCH_SIZE) {
                let chunk_filter = FoodLogListFilter {
                    user_id,
                    date_range: date_range.clone(),
                    meal_slot,
                    items: item_batch.to_vec(),
                };
                for row in fetch_food_log_filter_rows(&mut tx, chunk_filter).await? {
                    if seen_ids.insert(row.id) {
                        rows.push(row);
                    }
                }
            }
            rows.sort_by_key(|row| {
                (
                    std::cmp::Reverse(row.log_date),
                    std::cmp::Reverse(row.created_at),
                    std::cmp::Reverse(row.id),
                )
            });
            rows
        };
        let result = rows_to_food_logs(&mut tx, rows).await?;
        tx.commit().await?;
        Ok(result)
    }

    async fn list_meal_recency_by_user(
        &self,
        user_id: Uuid,
    ) -> Result<Vec<MealLogRecency>, JournalError> {
        let statement = food_log_list_meal_recency_by_user_statement(user_id);
        let (sql, values) = statement.build_sqlx(QB);
        let rows = sqlx::query_as_with::<_, MealLogRecencyRow, _>(
            sqlx::AssertSqlSafe(sql.as_str()),
            values,
        )
        .fetch_all(&self.pool)
        .await?;

        Ok(rows
            .into_iter()
            .map(|row| MealLogRecency {
                meal_id: MealId(row.item_meal_id),
                last_log_date: row.last_log_date,
                last_logged_at: row.last_logged_at.into(),
            })
            .collect())
    }

    async fn list_product_recency_by_user(
        &self,
        user_id: Uuid,
    ) -> Result<Vec<ProductLogRecency>, JournalError> {
        let statement = food_log_list_product_recency_by_user_statement(user_id);
        let (sql, values) = statement.build_sqlx(QB);
        let rows = sqlx::query_as_with::<_, ProductLogRecencyRow, _>(
            sqlx::AssertSqlSafe(sql.as_str()),
            values,
        )
        .fetch_all(&self.pool)
        .await?;

        Ok(rows
            .into_iter()
            .map(|row| ProductLogRecency {
                product_id: ProductId(row.item_product_id),
                last_log_date: row.last_log_date,
                last_logged_at: row.last_logged_at.into(),
            })
            .collect())
    }

    async fn list_latest_by_user_and_items(
        &self,
        user_id: Uuid,
        items: &[FoodLogItemRef],
    ) -> Result<Vec<FoodLog>, JournalError> {
        if items.is_empty() {
            return Ok(Vec::new());
        }

        let mut tx = crate::db::begin_read_snapshot(&self.pool).await?;
        // Each statement already returns at most one row per item, so batching
        // only has to drop rows fetched twice for a duplicated item reference.
        let rows = if items.len() <= FOOD_LOG_LOAD_BATCH_SIZE {
            fetch_food_log_item_rows(&mut tx, user_id, items).await?
        } else {
            let mut seen_ids = std::collections::HashSet::new();
            let mut rows = Vec::new();
            for batch in items.chunks(FOOD_LOG_LOAD_BATCH_SIZE) {
                for row in fetch_food_log_item_rows(&mut tx, user_id, batch).await? {
                    if seen_ids.insert(row.id) {
                        rows.push(row);
                    }
                }
            }
            rows
        };
        let logs = rows_to_food_logs(&mut tx, rows).await?;
        tx.commit().await?;
        Ok(logs)
    }

    async fn update(&self, log: &FoodLog) -> Result<(), JournalError> {
        let mut tx = crate::db::begin_write(&self.pool).await?;

        let (sql, values) = food_log_update_statement(log).build_sqlx(QB);
        let updated = sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut *tx)
            .await?;
        if updated.rows_affected() != 1 {
            return Err(JournalError::NotFound("food log not found".into()));
        }

        let (sql, values) =
            food_log_nutrient_delete_by_food_log_id_statement(log.id().0).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut *tx)
            .await?;

        insert_food_log_nutrients(&mut tx, log.id().0, log.nutrient_snapshots()).await?;

        tx.commit().await?;
        Ok(())
    }

    async fn delete(&self, id: FoodLogId) -> Result<(), JournalError> {
        let (sql, values) = food_log_delete_statement(id.0).build_sqlx(QB);
        let deleted = sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&self.pool)
            .await?;
        if deleted.rows_affected() != 1 {
            return Err(JournalError::NotFound("food log not found".into()));
        }
        Ok(())
    }
}

#[derive(sqlx::FromRow)]
struct FoodLogRow {
    id: Uuid,
    user_id: Uuid,
    log_date: NaiveDate,
    meal_slot: Option<String>,
    device_timezone: Option<String>,
    item_product_id: Option<Uuid>,
    item_meal_id: Option<Uuid>,
    item_name: String,
    item_brand: Option<String>,
    quantity: Amount,
    unit: String,
    notes: Option<String>,
    idempotency_key: Option<String>,
    request_fingerprint: Option<String>,
    created_at: DbTimestamp,
    updated_at: DbTimestamp,
}

#[derive(sqlx::FromRow)]
struct NutrientSnapshotRow {
    amount: Amount,
    unit: String,
    code: String,
}

#[derive(sqlx::FromRow)]
struct MealLogRecencyRow {
    item_meal_id: Uuid,
    last_log_date: NaiveDate,
    last_logged_at: DbTimestamp,
}

#[derive(sqlx::FromRow)]
struct ProductLogRecencyRow {
    item_product_id: Uuid,
    last_log_date: NaiveDate,
    last_logged_at: DbTimestamp,
}

#[derive(sqlx::FromRow)]
struct FoodLogSnapshotJoinRow {
    food_log_id: Uuid,
    amount: Amount,
    unit: String,
    code: String,
}

fn item_to_columns(item: &FoodLogItemSnapshot) -> (Option<Uuid>, Option<Uuid>, &str, Option<&str>) {
    match item {
        FoodLogItemSnapshot::Product { id, name, brand } => {
            (Some(id.0), None, name.as_str(), brand.as_deref())
        }
        FoodLogItemSnapshot::Meal { id, name } => (None, Some(id.0), name.as_str(), None),
        FoodLogItemSnapshot::AdHoc { name, brand } => (None, None, name.as_str(), brand.as_deref()),
    }
}

async fn insert_food_log(tx: &mut DbTransaction<'_>, log: &FoodLog) -> Result<(), JournalError> {
    let (product_id, meal_id, item_name, item_brand) = item_to_columns(log.item());

    // Raw SQL on purpose: the partial unique index on
    // `(user_id, idempotency_key) WHERE idempotency_key IS NOT NULL` is the
    // arbiter. `DO NOTHING` + `RETURNING id` turns a duplicate key into
    // "no row returned" instead of discrimination by constraint name
    // (SQLite does not report one). Other database errors (for example a foreign-key
    // violation for an unknown user) still surface as `Database`.
    let inserted_id: Option<Uuid> = sqlx::query_scalar(
        r#"INSERT INTO food_logs (
               id, user_id, log_date, meal_slot, device_timezone,
               item_product_id, item_meal_id, item_name, item_brand,
               quantity, unit, notes, idempotency_key, request_fingerprint,
               created_at, updated_at
           )
           VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16)
           ON CONFLICT (user_id, idempotency_key)
               WHERE idempotency_key IS NOT NULL
           DO NOTHING
           RETURNING id"#,
    )
    .bind(log.id().0)
    .bind(log.user_id())
    .bind(log.log_date())
    .bind(log.meal_slot().map(|slot| slot.as_str()))
    .bind(log.device_timezone())
    .bind(product_id)
    .bind(meal_id)
    .bind(item_name)
    .bind(item_brand)
    .bind(log.quantity_amount())
    .bind(log.quantity_unit().0.as_str())
    .bind(log.notes())
    .bind(log.idempotency_key())
    .bind(log.request_fingerprint())
    .bind(DbTimestamp::from_datetime(log.created_at()))
    .bind(DbTimestamp::from_datetime(log.updated_at()))
    .fetch_optional(&mut **tx)
    .await?;

    match inserted_id {
        None => {
            // Duplicate idempotency key: write no nutrient snapshots for a
            // row this call did not insert.
            return Err(JournalError::DuplicateIdempotencyKey);
        }
        Some(id) if id != log.id().0 => {
            return Err(JournalError::Internal(
                "food log insert returned an unexpected id".into(),
            ));
        }
        Some(_) => {}
    }

    insert_food_log_nutrients(tx, log.id().0, log.nutrient_snapshots()).await
}

async fn insert_food_log_nutrients(
    tx: &mut DbTransaction<'_>,
    food_log_id: Uuid,
    snapshots: &[FoodLogNutrientSnapshot],
) -> Result<(), JournalError> {
    if snapshots.is_empty() {
        return Ok(());
    }

    // Resolve nutrient IDs in Rust instead of relying on a JOIN/UNNEST.
    let codes: Vec<String> = snapshots
        .iter()
        .map(|s| s.nutrient_code.0.clone())
        .collect();
    let nutrient_ids = resolve_nutrient_ids(tx, &codes, "food log snapshot").await?;

    let n = snapshots.len();
    let written = insert_chunked(tx, n, 100, |start, end| {
        let mut statement = Query::insert();
        statement.into_table(FoodLogNutrients::Table).columns([
            FoodLogNutrients::FoodLogId,
            FoodLogNutrients::NutrientId,
            FoodLogNutrients::Amount,
            FoodLogNutrients::Unit,
        ]);
        for snapshot in &snapshots[start..end] {
            let nutrient_id = nutrient_ids
                .get(&snapshot.nutrient_code.0)
                .expect("validated nutrient identity missing during insert");
            statement.values_panic([
                food_log_id.into(),
                (*nutrient_id).into(),
                snapshot.amount.into(),
                snapshot.unit.0.clone().into(),
            ]);
        }
        statement
    })
    .await?;

    if written != snapshots.len() {
        return Err(JournalError::Validation(format!(
            "unknown nutrient code in food log snapshot (expected {} rows, inserted {})",
            snapshots.len(),
            written
        )));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use chrono::{DateTime, Duration, TimeZone, Utc};

    use super::*;
    use crate::journal::error::JournalError;
    use std::collections::HashSet;

    fn date(year: i32, month: u32, day: u32) -> NaiveDate {
        NaiveDate::from_ymd_opt(year, month, day).unwrap()
    }

    fn timestamp(day: NaiveDate, hour: u32) -> DateTime<Utc> {
        day.and_hms_opt(hour, 0, 0).unwrap().and_utc()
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

    async fn seed_product_row(pool: &DbPool, user_id: Uuid, name: &str) -> Uuid {
        let product_id = Uuid::new_v4();
        sqlx::query(
            r#"
            INSERT INTO products (
                id, source, user_id, visibility, name, created_at, updated_at
            )
            VALUES ($1, 'USER', $2, 'global', $3, $4, $4)
            "#,
        )
        .bind(product_id)
        .bind(user_id)
        .bind(name)
        .bind(DbTimestamp::now())
        .execute(pool)
        .await
        .expect("seed product");
        product_id
    }

    async fn seed_meal_row(pool: &DbPool, user_id: Uuid, name: &str) -> Uuid {
        let meal_id = Uuid::new_v4();
        sqlx::query(
            r#"
            INSERT INTO meals (id, user_id, name, created_at, updated_at)
            VALUES ($1, $2, $3, $4, $4)
            "#,
        )
        .bind(meal_id)
        .bind(user_id)
        .bind(name)
        .bind(DbTimestamp::now())
        .execute(pool)
        .await
        .expect("seed meal");
        meal_id
    }

    fn log_with_item(
        id: Uuid,
        user_id: Uuid,
        log_date: NaiveDate,
        meal_slot: Option<MealSlot>,
        item: FoodLogItemSnapshot,
    ) -> FoodLog {
        let created_at = timestamp(log_date, 8);
        FoodLog::restore(
            FoodLogId(id),
            user_id,
            log_date,
            meal_slot,
            Some("UTC".to_owned()),
            item,
            Amount::from(100),
            UnitCode("g".to_owned()),
            Vec::new(),
            None,
            None,
            None,
            created_at,
            created_at,
        )
    }

    fn ad_hoc_log(
        id: Uuid,
        user_id: Uuid,
        log_date: NaiveDate,
        meal_slot: Option<MealSlot>,
    ) -> FoodLog {
        log_with_item(
            id,
            user_id,
            log_date,
            meal_slot,
            FoodLogItemSnapshot::AdHoc {
                name: format!("ad-hoc-{id}"),
                brand: None,
            },
        )
    }

    fn filter(
        user_id: Uuid,
        date_range: DateRange,
        meal_slot: Option<MealSlot>,
        items: Vec<FoodLogItemRef>,
    ) -> FoodLogListFilter {
        FoodLogListFilter {
            user_id,
            date_range,
            meal_slot,
            items,
        }
    }

    fn ids(logs: &[FoodLog]) -> HashSet<FoodLogId> {
        logs.iter().map(FoodLog::id).collect()
    }

    fn expected_ids(ids: &[Uuid]) -> HashSet<FoodLogId> {
        ids.iter().copied().map(FoodLogId).collect()
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_by_filter_applies_date_bounds_and_meal_slot(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-filter-dates").await;
        let other_user_id = seed_identity_and_profile(&pool, "food-log-filter-dates-other").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());

        let before_start = Uuid::new_v4();
        let on_start = Uuid::new_v4();
        let in_middle = Uuid::new_v4();
        let on_end = Uuid::new_v4();
        let after_end = Uuid::new_v4();
        let other_user_log = Uuid::new_v4();

        repository
            .create_many(&[
                ad_hoc_log(
                    before_start,
                    user_id,
                    date(2026, 5, 31),
                    Some(MealSlot::Breakfast),
                ),
                ad_hoc_log(
                    on_start,
                    user_id,
                    date(2026, 6, 1),
                    Some(MealSlot::Breakfast),
                ),
                ad_hoc_log(in_middle, user_id, date(2026, 6, 2), Some(MealSlot::Lunch)),
                ad_hoc_log(on_end, user_id, date(2026, 6, 3), Some(MealSlot::Breakfast)),
                ad_hoc_log(
                    after_end,
                    user_id,
                    date(2026, 6, 4),
                    Some(MealSlot::Breakfast),
                ),
                ad_hoc_log(
                    other_user_log,
                    other_user_id,
                    date(2026, 6, 2),
                    Some(MealSlot::Breakfast),
                ),
            ])
            .await
            .expect("create food logs");

        let inclusive = repository
            .list_by_filter(filter(
                user_id,
                DateRange::inclusive(date(2026, 6, 1), date(2026, 6, 3)).unwrap(),
                None,
                Vec::new(),
            ))
            .await
            .expect("list inclusive date range");
        assert_eq!(
            ids(&inclusive),
            expected_ids(&[on_start, in_middle, on_end]),
            "inclusive bounds must include both endpoints and exclude adjacent dates and other users"
        );

        let exclusive_end = repository
            .list_by_filter(filter(
                user_id,
                DateRange::inclusive_to_exclusive(date(2026, 6, 1), date(2026, 6, 3)).unwrap(),
                None,
                Vec::new(),
            ))
            .await
            .expect("list exclusive end date range");
        assert_eq!(
            ids(&exclusive_end),
            expected_ids(&[on_start, in_middle]),
            "exclusive end bound must exclude the end date"
        );

        let breakfast_only = repository
            .list_by_filter(filter(
                user_id,
                DateRange::inclusive(date(2026, 6, 1), date(2026, 6, 3)).unwrap(),
                Some(MealSlot::Breakfast),
                Vec::new(),
            ))
            .await
            .expect("list breakfast logs");
        assert_eq!(
            ids(&breakfast_only),
            expected_ids(&[on_start, on_end]),
            "meal slot filter must exclude logs in other slots"
        );
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_by_filter_matches_product_or_meal_items(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-filter-items").await;
        let product_a = seed_product_row(&pool, user_id, "Product A").await;
        let product_c = seed_product_row(&pool, user_id, "Product C").await;
        let meal_b = seed_meal_row(&pool, user_id, "Meal B").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());

        let product_a_log = Uuid::new_v4();
        let meal_b_log = Uuid::new_v4();
        let product_c_log = Uuid::new_v4();
        let log_date = date(2026, 6, 2);

        repository
            .create_many(&[
                log_with_item(
                    product_a_log,
                    user_id,
                    log_date,
                    Some(MealSlot::Breakfast),
                    FoodLogItemSnapshot::Product {
                        id: ProductId(product_a),
                        name: "Product A".to_owned(),
                        brand: None,
                    },
                ),
                log_with_item(
                    meal_b_log,
                    user_id,
                    log_date,
                    Some(MealSlot::Lunch),
                    FoodLogItemSnapshot::Meal {
                        id: MealId(meal_b),
                        name: "Meal B".to_owned(),
                    },
                ),
                log_with_item(
                    product_c_log,
                    user_id,
                    log_date,
                    Some(MealSlot::Dinner),
                    FoodLogItemSnapshot::Product {
                        id: ProductId(product_c),
                        name: "Product C".to_owned(),
                        brand: None,
                    },
                ),
            ])
            .await
            .expect("create item food logs");

        let range = DateRange::inclusive(date(2026, 6, 1), date(2026, 6, 3)).unwrap();
        let mixed = repository
            .list_by_filter(filter(
                user_id,
                range.clone(),
                None,
                vec![
                    FoodLogItemRef::Product(ProductId(product_a)),
                    FoodLogItemRef::Meal(MealId(meal_b)),
                ],
            ))
            .await
            .expect("list mixed item filters");
        assert_eq!(
            ids(&mixed),
            expected_ids(&[product_a_log, meal_b_log]),
            "product and meal item filters must be OR-ed"
        );

        let meal_only = repository
            .list_by_filter(filter(
                user_id,
                range,
                None,
                vec![FoodLogItemRef::Meal(MealId(meal_b))],
            ))
            .await
            .expect("list meal item filter");
        assert_eq!(
            ids(&meal_only),
            expected_ids(&[meal_b_log]),
            "meal item filter must not require a matching product filter"
        );
    }

    fn sentinel_dt(year: i32, micros: i64) -> DateTime<Utc> {
        Utc.with_ymd_and_hms(year, 1, 2, 3, 4, 5).unwrap() + chrono::Duration::microseconds(micros)
    }

    fn log_with_details(
        id: Uuid,
        user_id: Uuid,
        created_at: DateTime<Utc>,
        updated_at: DateTime<Utc>,
        snapshots: Vec<FoodLogNutrientSnapshot>,
        idempotency_key: Option<&str>,
    ) -> FoodLog {
        FoodLog::restore(
            FoodLogId(id),
            user_id,
            date(2026, 6, 2),
            Some(MealSlot::Breakfast),
            Some("UTC".to_owned()),
            FoodLogItemSnapshot::AdHoc {
                name: format!("ad-hoc-{id}"),
                brand: None,
            },
            Amount::from(100),
            UnitCode("g".to_owned()),
            snapshots,
            None,
            idempotency_key.map(str::to_owned),
            idempotency_key.map(|_| "a".repeat(64)),
            created_at,
            updated_at,
        )
    }

    fn energy_snapshot() -> Vec<FoodLogNutrientSnapshot> {
        vec![FoodLogNutrientSnapshot {
            nutrient_code: NutrientCode("ENERGY_KCAL".to_owned()),
            amount: Amount::from(100),
            unit: UnitCode("kcal".to_owned()),
        }]
    }

    async fn count_for_user(pool: &DbPool, user_id: Uuid) -> i64 {
        sqlx::query_scalar("SELECT COUNT(*) FROM food_logs WHERE user_id = $1")
            .bind(user_id)
            .fetch_one(pool)
            .await
            .unwrap()
    }

    async fn nutrient_count(pool: &DbPool, food_log_id: Uuid) -> i64 {
        sqlx::query_scalar("SELECT COUNT(*) FROM food_log_nutrients WHERE food_log_id = $1")
            .bind(food_log_id)
            .fetch_one(pool)
            .await
            .unwrap()
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn create_and_update_persist_supplied_timestamps(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-sentinel").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let created_at = sentinel_dt(2020, 123_456);
        let updated_at = sentinel_dt(2021, 234_567);
        let log_id = Uuid::new_v4();
        let log = log_with_details(log_id, user_id, created_at, updated_at, vec![], None);
        repository.create(&log).await.unwrap();

        let found = repository
            .find_by_id(FoodLogId(log_id))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(found.created_at(), created_at);
        assert_eq!(found.updated_at(), updated_at);

        let later = sentinel_dt(2022, 345_678);
        let updated_log = FoodLog::restore(
            FoodLogId(log_id),
            user_id,
            found.log_date(),
            found.meal_slot(),
            found.device_timezone().map(str::to_owned),
            found.item().clone(),
            found.quantity_amount(),
            found.quantity_unit().clone(),
            found.nutrient_snapshots().to_vec(),
            Some("changed".to_owned()),
            found.idempotency_key().map(str::to_owned),
            found.request_fingerprint().map(str::to_owned),
            found.created_at(),
            later,
        );
        repository.update(&updated_log).await.unwrap();

        let found = repository
            .find_by_id(FoodLogId(log_id))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            found.created_at(),
            created_at,
            "created_at must be preserved"
        );
        assert_eq!(
            found.updated_at(),
            later,
            "updated_at must be the supplied value"
        );
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn create_with_unknown_nutrient_code_is_a_validation_error(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-unknown-nutrient").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let stamp = sentinel_dt(2026, 0);
        let log = log_with_details(
            Uuid::new_v4(),
            user_id,
            stamp,
            stamp,
            vec![FoodLogNutrientSnapshot {
                nutrient_code: NutrientCode("NOT_A_CODE".to_owned()),
                amount: Amount::from(100),
                unit: UnitCode("g".to_owned()),
            }],
            None,
        );

        let error = repository
            .create(&log)
            .await
            .expect_err("unknown nutrient code must be rejected");

        match error {
            JournalError::Validation(message) => assert_eq!(
                message,
                "unknown nutrient code in food log snapshot (expected 1 rows, inserted 0)"
            ),
            other => panic!("expected JournalError::Validation, got {other:?}"),
        }
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn duplicate_key_maps_to_duplicate_and_writes_no_nutrients(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-duplicate").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let stamp = sentinel_dt(2026, 0);
        let first_id = Uuid::new_v4();
        let first = log_with_details(
            first_id,
            user_id,
            stamp,
            stamp,
            energy_snapshot(),
            Some("key-1"),
        );
        repository.create(&first).await.unwrap();
        assert_eq!(nutrient_count(&pool, first_id).await, 1);

        let second_id = Uuid::new_v4();
        let second = log_with_details(
            second_id,
            user_id,
            stamp,
            stamp,
            energy_snapshot(),
            Some("key-1"),
        );
        let err = repository
            .create(&second)
            .await
            .expect_err("duplicate idempotency key must be rejected");
        assert!(
            matches!(err, JournalError::DuplicateIdempotencyKey),
            "expected DuplicateIdempotencyKey, got {err:?}"
        );
        assert_eq!(
            nutrient_count(&pool, second_id).await,
            0,
            "a conflicting insert must not write nutrient snapshots"
        );
        assert_eq!(count_for_user(&pool, user_id).await, 1);

        // The surviving row must be exactly the first insert, untouched by
        // the conflicting attempt.
        let survivor = repository
            .find_by_id(FoodLogId(first_id))
            .await
            .unwrap()
            .expect("first log survives");
        assert_eq!(survivor.created_at(), stamp);
        assert_eq!(survivor.updated_at(), stamp);
        assert_eq!(survivor.nutrient_snapshots().len(), 1);
        assert_eq!(
            survivor.nutrient_snapshots()[0].nutrient_code.0,
            "ENERGY_KCAL"
        );
        assert_eq!(survivor.nutrient_snapshots()[0].amount, Amount::from(100));
        assert_eq!(survivor.idempotency_key(), Some("key-1"));
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn same_primary_key_with_different_key_is_a_database_error(pool: DbPool) {
        // Non-arbiter unique violation: the primary key collides while the
        // idempotency key is new, so this must NOT map to
        // DuplicateIdempotencyKey.
        let user_id = seed_identity_and_profile(&pool, "food-log-pk-collision").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let stamp = sentinel_dt(2026, 0);
        let log_id = Uuid::new_v4();
        repository
            .create(&log_with_details(
                log_id,
                user_id,
                stamp,
                stamp,
                vec![],
                Some("key-original"),
            ))
            .await
            .unwrap();

        let colliding =
            log_with_details(log_id, user_id, stamp, stamp, vec![], Some("key-different"));
        let err = repository
            .create(&colliding)
            .await
            .expect_err("primary-key collision must be rejected");
        assert!(
            matches!(err, JournalError::Database(_)),
            "expected Database error for PK collision, got {err:?}"
        );
        assert_eq!(count_for_user(&pool, user_id).await, 1);
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn unkeyed_logs_never_duplicate(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-unkeyed").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let stamp = sentinel_dt(2026, 0);
        repository
            .create(&log_with_details(
                Uuid::new_v4(),
                user_id,
                stamp,
                stamp,
                vec![],
                None,
            ))
            .await
            .unwrap();
        repository
            .create(&log_with_details(
                Uuid::new_v4(),
                user_id,
                stamp,
                stamp,
                vec![],
                None,
            ))
            .await
            .unwrap();
        assert_eq!(count_for_user(&pool, user_id).await, 2);
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn create_many_duplicate_rolls_back_entire_transaction(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-batch-rollback").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let stamp = sentinel_dt(2026, 0);

        // Duplicate within the batch itself.
        let first_id = Uuid::new_v4();
        let batch = vec![
            log_with_details(
                first_id,
                user_id,
                stamp,
                stamp,
                energy_snapshot(),
                Some("key-a"),
            ),
            log_with_details(Uuid::new_v4(), user_id, stamp, stamp, vec![], Some("key-a")),
        ];
        let err = repository
            .create_many(&batch)
            .await
            .expect_err("batch with a duplicate key must be rejected");
        assert!(matches!(err, JournalError::DuplicateIdempotencyKey));
        assert_eq!(
            count_for_user(&pool, user_id).await,
            0,
            "the whole batch transaction must roll back"
        );
        assert_eq!(nutrient_count(&pool, first_id).await, 0);

        // Duplicate against an already-committed log: the new log in the
        // same batch must not survive either.
        repository
            .create(&log_with_details(
                Uuid::new_v4(),
                user_id,
                stamp,
                stamp,
                vec![],
                Some("key-b"),
            ))
            .await
            .unwrap();
        let fresh_id = Uuid::new_v4();
        let batch = vec![
            log_with_details(fresh_id, user_id, stamp, stamp, energy_snapshot(), None),
            log_with_details(Uuid::new_v4(), user_id, stamp, stamp, vec![], Some("key-b")),
        ];
        let err = repository
            .create_many(&batch)
            .await
            .expect_err("batch duplicating a committed key must be rejected");
        assert!(matches!(err, JournalError::DuplicateIdempotencyKey));
        assert_eq!(count_for_user(&pool, user_id).await, 1);
        assert_eq!(nutrient_count(&pool, fresh_id).await, 0);
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn unknown_user_remains_a_database_error(pool: DbPool) {
        let repository = SqliteFoodLogRepo::new(pool);
        let stamp = sentinel_dt(2026, 0);
        let log = log_with_details(
            Uuid::new_v4(),
            Uuid::new_v4(),
            stamp,
            stamp,
            vec![],
            Some("key-unknown-user"),
        );
        let err = repository
            .create(&log)
            .await
            .expect_err("unknown user must fail the foreign key");
        assert!(
            matches!(err, JournalError::Database(_)),
            "expected Database error, got {err:?}"
        );
    }

    fn item_log(
        id: Uuid,
        user_id: Uuid,
        log_date: NaiveDate,
        created_at: DateTime<Utc>,
        item: FoodLogItemSnapshot,
        snapshots: Vec<FoodLogNutrientSnapshot>,
    ) -> FoodLog {
        FoodLog::restore(
            FoodLogId(id),
            user_id,
            log_date,
            Some(MealSlot::Breakfast),
            Some("UTC".to_owned()),
            item,
            Amount::from(100),
            UnitCode("g".to_owned()),
            snapshots,
            None,
            None,
            None,
            created_at,
            created_at,
        )
    }

    fn product_item_log(
        id: Uuid,
        user_id: Uuid,
        log_date: NaiveDate,
        created_at: DateTime<Utc>,
        product_id: Uuid,
    ) -> FoodLog {
        item_log(
            id,
            user_id,
            log_date,
            created_at,
            FoodLogItemSnapshot::Product {
                id: ProductId(product_id),
                name: "Logged Product".to_owned(),
                brand: None,
            },
            Vec::new(),
        )
    }

    fn meal_item_log(
        id: Uuid,
        user_id: Uuid,
        log_date: NaiveDate,
        created_at: DateTime<Utc>,
        meal_id: Uuid,
    ) -> FoodLog {
        item_log(
            id,
            user_id,
            log_date,
            created_at,
            FoodLogItemSnapshot::Meal {
                id: MealId(meal_id),
                name: "Logged Meal".to_owned(),
            },
            Vec::new(),
        )
    }

    fn product_item_log_with_times(
        id: Uuid,
        user_id: Uuid,
        log_date: NaiveDate,
        created_at: DateTime<Utc>,
        updated_at: DateTime<Utc>,
        product_id: Uuid,
    ) -> FoodLog {
        FoodLog::restore(
            FoodLogId(id),
            user_id,
            log_date,
            Some(MealSlot::Breakfast),
            Some("UTC".to_owned()),
            FoodLogItemSnapshot::Product {
                id: ProductId(product_id),
                name: "Logged Product".to_owned(),
                brand: None,
            },
            Amount::from(100),
            UnitCode("g".to_owned()),
            Vec::new(),
            None,
            None,
            None,
            created_at,
            updated_at,
        )
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_meal_recency_by_user_is_empty_without_logs(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-recency-empty").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());

        assert!(
            repository
                .list_meal_recency_by_user(user_id)
                .await
                .unwrap()
                .is_empty(),
            "a user with no meal logs has no meal recency"
        );
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_meal_recency_by_user_returns_the_max_log_date(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-recency-dates").await;
        let meal_id = seed_meal_row(&pool, user_id, "Recency Meal").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let created_at = timestamp(date(2026, 12, 5), 8);
        repository
            .create_many(&[
                meal_item_log(
                    Uuid::new_v4(),
                    user_id,
                    date(2026, 12, 1),
                    created_at,
                    meal_id,
                ),
                meal_item_log(
                    Uuid::new_v4(),
                    user_id,
                    date(2026, 12, 10),
                    created_at,
                    meal_id,
                ),
            ])
            .await
            .unwrap();

        let recency = repository.list_meal_recency_by_user(user_id).await.unwrap();
        assert_eq!(recency.len(), 1);
        assert_eq!(recency[0].meal_id, MealId(meal_id));
        assert_eq!(recency[0].last_log_date, date(2026, 12, 10));
        assert_eq!(recency[0].last_logged_at, created_at);
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_meal_recency_by_user_computes_backdated_maxima_independently(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-recency-backdated").await;
        let meal_id = seed_meal_row(&pool, user_id, "Backdated Meal").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let earlier_created = timestamp(date(2026, 12, 1), 8);
        let later_created = timestamp(date(2026, 12, 10), 8);

        // Log A carries the newer log_date but the older creation time; log B is
        // backdated to an earlier day yet created later.
        repository
            .create_many(&[
                meal_item_log(
                    Uuid::new_v4(),
                    user_id,
                    date(2026, 12, 10),
                    earlier_created,
                    meal_id,
                ),
                meal_item_log(
                    Uuid::new_v4(),
                    user_id,
                    date(2026, 12, 1),
                    later_created,
                    meal_id,
                ),
            ])
            .await
            .unwrap();

        let recency = repository.list_meal_recency_by_user(user_id).await.unwrap();
        assert_eq!(recency.len(), 1);
        assert_eq!(
            recency[0].last_log_date,
            date(2026, 12, 10),
            "MAX(log_date) must come from log A"
        );
        assert_eq!(
            recency[0].last_logged_at, later_created,
            "MAX(created_at) must come from log B"
        );
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_meal_recency_by_user_excludes_other_users_and_products(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-recency-owner").await;
        let other_user_id = seed_identity_and_profile(&pool, "food-log-recency-other").await;
        let meal_id = seed_meal_row(&pool, user_id, "Own Meal").await;
        let other_meal_id = seed_meal_row(&pool, other_user_id, "Other Meal").await;
        let product_id = seed_product_row(&pool, user_id, "Product").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let created_at = timestamp(date(2026, 12, 5), 8);
        let owned_log = Uuid::new_v4();

        repository
            .create_many(&[
                meal_item_log(owned_log, user_id, date(2026, 12, 2), created_at, meal_id),
                meal_item_log(
                    Uuid::new_v4(),
                    other_user_id,
                    date(2026, 12, 9),
                    created_at,
                    other_meal_id,
                ),
                product_item_log(
                    Uuid::new_v4(),
                    user_id,
                    date(2026, 12, 9),
                    created_at,
                    product_id,
                ),
            ])
            .await
            .unwrap();

        let recency = repository.list_meal_recency_by_user(user_id).await.unwrap();
        assert_eq!(
            recency.len(),
            1,
            "only this user's meal logs count as recency"
        );
        assert_eq!(recency[0].meal_id, MealId(meal_id));
        assert_eq!(recency[0].last_log_date, date(2026, 12, 2));
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_meal_recency_by_user_omits_deleted_meals(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-recency-deleted").await;
        let deleted_meal_id = seed_meal_row(&pool, user_id, "Deleted Meal").await;
        let kept_meal_id = seed_meal_row(&pool, user_id, "Kept Meal").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let created_at = timestamp(date(2026, 12, 5), 8);
        repository
            .create_many(&[
                meal_item_log(
                    Uuid::new_v4(),
                    user_id,
                    date(2026, 12, 2),
                    created_at,
                    deleted_meal_id,
                ),
                meal_item_log(
                    Uuid::new_v4(),
                    user_id,
                    date(2026, 12, 3),
                    created_at,
                    kept_meal_id,
                ),
            ])
            .await
            .unwrap();

        sqlx::query("DELETE FROM meals WHERE id = $1")
            .bind(deleted_meal_id)
            .execute(&pool)
            .await
            .unwrap();

        let recency = repository.list_meal_recency_by_user(user_id).await.unwrap();
        assert_eq!(
            recency.iter().map(|r| r.meal_id).collect::<Vec<_>>(),
            vec![MealId(kept_meal_id)],
            "logs of a hard-deleted meal must not surface recency"
        );
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_product_recency_by_user_is_empty_without_logs(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-product-recency-empty").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());

        assert!(
            repository
                .list_product_recency_by_user(user_id)
                .await
                .unwrap()
                .is_empty(),
            "a user with no product logs has no product recency"
        );
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_product_recency_by_user_returns_max_log_date(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-product-recency-dates").await;
        let product_id = seed_product_row(&pool, user_id, "Recency Product").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let earlier_date = date(2026, 12, 1);
        let later_date = date(2026, 12, 10);
        let earlier_created = timestamp(earlier_date, 8);
        let later_created = timestamp(later_date, 8);
        repository
            .create_many(&[
                product_item_log_with_times(
                    Uuid::new_v4(),
                    user_id,
                    earlier_date,
                    earlier_created,
                    earlier_created,
                    product_id,
                ),
                product_item_log_with_times(
                    Uuid::new_v4(),
                    user_id,
                    later_date,
                    later_created,
                    later_created,
                    product_id,
                ),
            ])
            .await
            .unwrap();

        let recency = repository
            .list_product_recency_by_user(user_id)
            .await
            .unwrap();
        assert_eq!(recency.len(), 1);
        assert_eq!(recency[0].product_id, ProductId(product_id));
        assert_eq!(recency[0].last_log_date, later_date);
        assert_eq!(recency[0].last_logged_at, later_created);
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_product_recency_by_user_computes_backdated_maxima_independently(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-product-recency-backdated").await;
        let product_id = seed_product_row(&pool, user_id, "Backdated Product").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let earlier_created = timestamp(date(2026, 12, 1), 8);
        let later_created = timestamp(date(2026, 12, 10), 8);
        // Both updated_at values are earlier than the newest created_at, so a
        // MAX(updated_at) regression cannot pass this test.
        let updated_at = timestamp(date(2026, 12, 1), 9);

        // Log A carries the newer log_date but the older creation time; log B is
        // backdated to an earlier day yet created later.
        repository
            .create_many(&[
                product_item_log_with_times(
                    Uuid::new_v4(),
                    user_id,
                    date(2026, 12, 10),
                    earlier_created,
                    updated_at,
                    product_id,
                ),
                product_item_log_with_times(
                    Uuid::new_v4(),
                    user_id,
                    date(2026, 12, 1),
                    later_created,
                    updated_at,
                    product_id,
                ),
            ])
            .await
            .unwrap();

        let recency = repository
            .list_product_recency_by_user(user_id)
            .await
            .unwrap();
        assert_eq!(recency.len(), 1);
        assert_eq!(
            recency[0].last_log_date,
            date(2026, 12, 10),
            "MAX(log_date) must come from log A"
        );
        assert_eq!(
            recency[0].last_logged_at, later_created,
            "MAX(created_at) must come from log B, not from updated_at"
        );
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_product_recency_by_user_excludes_other_users_meals_and_ad_hoc(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-product-recency-owner").await;
        let other_user_id =
            seed_identity_and_profile(&pool, "food-log-product-recency-other").await;
        let product_id = seed_product_row(&pool, user_id, "Own Product").await;
        let other_product_id = seed_product_row(&pool, other_user_id, "Other Product").await;
        let meal_id = seed_meal_row(&pool, user_id, "Own Meal").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let log_date = date(2026, 12, 2);
        let created_at = timestamp(log_date, 8);

        repository
            .create_many(&[
                product_item_log(Uuid::new_v4(), user_id, log_date, created_at, product_id),
                product_item_log(
                    Uuid::new_v4(),
                    other_user_id,
                    date(2026, 12, 9),
                    created_at,
                    other_product_id,
                ),
                meal_item_log(
                    Uuid::new_v4(),
                    user_id,
                    date(2026, 12, 9),
                    created_at,
                    meal_id,
                ),
                ad_hoc_log(
                    Uuid::new_v4(),
                    user_id,
                    date(2026, 12, 9),
                    Some(MealSlot::Breakfast),
                ),
            ])
            .await
            .unwrap();

        let recency = repository
            .list_product_recency_by_user(user_id)
            .await
            .unwrap();
        assert_eq!(
            recency.len(),
            1,
            "only this user's product logs count as recency"
        );
        assert_eq!(recency[0].product_id, ProductId(product_id));
        assert_eq!(recency[0].last_log_date, log_date);
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_product_recency_by_user_keeps_deleted_products(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-product-recency-deleted").await;
        let product_id = seed_product_row(&pool, user_id, "Deleted Product").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let log_date = date(2026, 12, 2);
        let created_at = timestamp(log_date, 8);
        repository
            .create(&product_item_log(
                Uuid::new_v4(),
                user_id,
                log_date,
                created_at,
                product_id,
            ))
            .await
            .unwrap();

        sqlx::query("UPDATE products SET deleted_at = $1 WHERE id = $2")
            .bind(DbTimestamp::from_datetime(created_at))
            .bind(product_id)
            .execute(&pool)
            .await
            .unwrap();

        let recency = repository
            .list_product_recency_by_user(user_id)
            .await
            .unwrap();
        assert_eq!(
            recency.len(),
            1,
            "the journal query does not join products; the catalog layer drops deleted ones"
        );
        assert_eq!(recency[0].product_id, ProductId(product_id));
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_latest_by_user_and_items_returns_latest_log_per_item(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-latest-items").await;
        let product_id = seed_product_row(&pool, user_id, "Latest Product").await;
        let meal_id = seed_meal_row(&pool, user_id, "Latest Meal").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());

        let latest_product_log = Uuid::new_v4();
        let latest_meal_log = Uuid::new_v4();
        let meal_log = item_log(
            latest_meal_log,
            user_id,
            date(2026, 12, 7),
            timestamp(date(2026, 12, 7), 9),
            FoodLogItemSnapshot::Meal {
                id: MealId(meal_id),
                name: "Logged Meal".to_owned(),
            },
            energy_snapshot(),
        );
        repository
            .create_many(&[
                product_item_log(
                    Uuid::new_v4(),
                    user_id,
                    date(2026, 12, 1),
                    timestamp(date(2026, 12, 1), 8),
                    product_id,
                ),
                product_item_log(
                    latest_product_log,
                    user_id,
                    date(2026, 12, 5),
                    timestamp(date(2026, 12, 5), 8),
                    product_id,
                ),
                meal_item_log(
                    Uuid::new_v4(),
                    user_id,
                    date(2026, 12, 2),
                    timestamp(date(2026, 12, 2), 8),
                    meal_id,
                ),
                meal_log,
            ])
            .await
            .unwrap();

        let latest = repository
            .list_latest_by_user_and_items(
                user_id,
                &[
                    FoodLogItemRef::Product(ProductId(product_id)),
                    FoodLogItemRef::Meal(MealId(meal_id)),
                ],
            )
            .await
            .unwrap();
        assert_eq!(
            ids(&latest),
            expected_ids(&[latest_product_log, latest_meal_log]),
            "each requested item must resolve to its single latest log"
        );
        let found_meal = latest
            .iter()
            .find(|log| log.id() == FoodLogId(latest_meal_log))
            .unwrap();
        assert_eq!(found_meal.nutrient_snapshots().len(), 1);
        assert_eq!(
            found_meal.nutrient_snapshots()[0].nutrient_code.0,
            "ENERGY_KCAL"
        );
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_latest_by_user_and_items_breaks_date_ties_with_created_at(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-latest-ties").await;
        let product_id = seed_product_row(&pool, user_id, "Tied Product").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let log_date = date(2026, 12, 5);
        let earlier = Uuid::new_v4();
        let later = Uuid::new_v4();

        repository
            .create_many(&[
                product_item_log(later, user_id, log_date, timestamp(log_date, 9), product_id),
                product_item_log(
                    earlier,
                    user_id,
                    log_date,
                    timestamp(log_date, 8),
                    product_id,
                ),
            ])
            .await
            .unwrap();

        let latest = repository
            .list_latest_by_user_and_items(
                user_id,
                &[FoodLogItemRef::Product(ProductId(product_id))],
            )
            .await
            .unwrap();
        assert_eq!(ids(&latest), expected_ids(&[later]));
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_latest_by_user_and_items_orders_timestamps_by_microsecond(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-latest-micros").await;
        let product_id = seed_product_row(&pool, user_id, "Microsecond Product").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let log_date = date(2026, 12, 5);
        let earlier = Uuid::new_v4();
        let later = Uuid::new_v4();
        let earlier_at = timestamp(log_date, 8);
        let later_at = earlier_at + Duration::microseconds(1);

        repository
            .create_many(&[
                product_item_log(later, user_id, log_date, later_at, product_id),
                product_item_log(earlier, user_id, log_date, earlier_at, product_id),
            ])
            .await
            .unwrap();

        let latest = repository
            .list_latest_by_user_and_items(
                user_id,
                &[FoodLogItemRef::Product(ProductId(product_id))],
            )
            .await
            .unwrap();
        assert_eq!(
            ids(&latest),
            expected_ids(&[later]),
            "created_at must be compared at its full microsecond precision"
        );
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_latest_by_user_and_items_omits_never_logged_items(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-latest-absent").await;
        let logged_product = seed_product_row(&pool, user_id, "Logged").await;
        let unlogged_product = seed_product_row(&pool, user_id, "Unlogged").await;
        let unlogged_meal = seed_meal_row(&pool, user_id, "Unlogged Meal").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let log_id = Uuid::new_v4();
        repository
            .create(&product_item_log(
                log_id,
                user_id,
                date(2026, 12, 5),
                timestamp(date(2026, 12, 5), 8),
                logged_product,
            ))
            .await
            .unwrap();

        let latest = repository
            .list_latest_by_user_and_items(
                user_id,
                &[
                    FoodLogItemRef::Product(ProductId(logged_product)),
                    FoodLogItemRef::Product(ProductId(unlogged_product)),
                    FoodLogItemRef::Meal(MealId(unlogged_meal)),
                ],
            )
            .await
            .unwrap();
        assert_eq!(ids(&latest), expected_ids(&[log_id]));
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_latest_by_user_and_items_excludes_other_users(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-latest-owner").await;
        let other_user_id = seed_identity_and_profile(&pool, "food-log-latest-other").await;
        let product_id = seed_product_row(&pool, user_id, "Shared Product").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());
        let owned_log = Uuid::new_v4();
        repository
            .create_many(&[
                product_item_log(
                    owned_log,
                    user_id,
                    date(2026, 12, 1),
                    timestamp(date(2026, 12, 1), 8),
                    product_id,
                ),
                product_item_log(
                    Uuid::new_v4(),
                    other_user_id,
                    date(2026, 12, 9),
                    timestamp(date(2026, 12, 9), 8),
                    product_id,
                ),
            ])
            .await
            .unwrap();

        let latest = repository
            .list_latest_by_user_and_items(
                user_id,
                &[FoodLogItemRef::Product(ProductId(product_id))],
            )
            .await
            .unwrap();
        assert_eq!(ids(&latest), expected_ids(&[owned_log]));
    }

    #[sqlx::test(migrations = "migrations/sqlite")]
    async fn list_latest_by_user_and_items_returns_empty_for_empty_input(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "food-log-latest-empty").await;
        let repository = SqliteFoodLogRepo::new(pool.clone());

        assert!(
            repository
                .list_latest_by_user_and_items(user_id, &[])
                .await
                .unwrap()
                .is_empty()
        );
    }
}
