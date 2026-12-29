use crate::db::{DbPool, DbTimestamp, QB};
use crate::shared::amount::Amount;
use async_trait::async_trait;
use chrono::Duration;
use sea_query::{
    DeleteStatement, Expr, ExprTrait, Iden, InsertStatement, Order, Query, SelectStatement,
    UpdateStatement,
};
use sea_query_sqlx::SqlxBinder;
use uuid::Uuid;

use crate::catalog::domain::*;
use crate::journal::meal::domain::*;

#[derive(Iden)]
enum Meals {
    Table,
    Id,
    UserId,
    Name,
    Notes,
    TotalQuantityAmount,
    TotalQuantityUnit,
    CreatedAt,
    UpdatedAt,
}

#[derive(Iden)]
enum MealComponents {
    Table,
    Id,
    MealId,
    ComponentProductId,
    ComponentMealId,
    Quantity,
    Unit,
    CreatedAt,
}

fn meal_columns() -> [Meals; 8] {
    [
        Meals::Id,
        Meals::UserId,
        Meals::Name,
        Meals::Notes,
        Meals::TotalQuantityAmount,
        Meals::TotalQuantityUnit,
        Meals::CreatedAt,
        Meals::UpdatedAt,
    ]
}

fn meal_component_load_by_meal_id_statement(meal_id: Uuid) -> SelectStatement {
    Query::select()
        .columns([
            MealComponents::Id,
            MealComponents::ComponentProductId,
            MealComponents::ComponentMealId,
            MealComponents::Quantity,
            MealComponents::Unit,
        ])
        .from(MealComponents::Table)
        .and_where(Expr::col(MealComponents::MealId).eq(meal_id))
        .order_by(MealComponents::CreatedAt, Order::Asc)
        .order_by(MealComponents::Id, Order::Asc)
        .to_owned()
}

fn meal_find_by_id_statement(id: Uuid) -> SelectStatement {
    Query::select()
        .columns(meal_columns())
        .from(Meals::Table)
        .and_where(Expr::col(Meals::Id).eq(id))
        .to_owned()
}

fn meal_list_all_statement() -> SelectStatement {
    Query::select()
        .columns(meal_columns())
        .from(Meals::Table)
        .order_by(Meals::CreatedAt, Order::Desc)
        .order_by(Meals::Id, Order::Desc)
        .to_owned()
}

/// Max meal ids per `IN (...)` batch-load statement; `is_in` binds one
/// parameter per id.
const MEAL_LOAD_BATCH_SIZE: usize = 64;

fn meal_list_all_names_statement() -> SelectStatement {
    Query::select()
        .columns([Meals::Id, Meals::Name])
        .from(Meals::Table)
        .order_by(Meals::CreatedAt, Order::Desc)
        .order_by(Meals::Id, Order::Desc)
        .to_owned()
}

fn meal_list_by_ids_statement(ids: &[Uuid]) -> SelectStatement {
    Query::select()
        .columns(meal_columns())
        .from(Meals::Table)
        .and_where(Expr::col(Meals::Id).is_in(ids.to_vec()))
        .to_owned()
}

fn meal_component_load_by_meal_ids_statement(ids: &[Uuid]) -> SelectStatement {
    Query::select()
        .columns([
            MealComponents::MealId,
            MealComponents::Id,
            MealComponents::ComponentProductId,
            MealComponents::ComponentMealId,
            MealComponents::Quantity,
            MealComponents::Unit,
        ])
        .from(MealComponents::Table)
        .and_where(Expr::col(MealComponents::MealId).is_in(ids.to_vec()))
        .order_by(MealComponents::MealId, Order::Asc)
        .order_by(MealComponents::CreatedAt, Order::Asc)
        .order_by(MealComponents::Id, Order::Asc)
        .to_owned()
}

fn meal_insert_statement(meal: &Meal) -> InsertStatement {
    Query::insert()
        .into_table(Meals::Table)
        .columns(meal_columns())
        .values_panic([
            meal.id.0.into(),
            meal.user_id.into(),
            meal.name.as_str().into(),
            meal.notes.as_ref().map(|notes| notes.0.as_str()).into(),
            meal.total_quantity_amount.into(),
            meal.total_quantity_unit
                .as_ref()
                .map(|unit| unit.0.as_str())
                .into(),
            DbTimestamp::from_datetime(meal.created_at).into(),
            DbTimestamp::from_datetime(meal.updated_at).into(),
        ])
        .to_owned()
}

fn meal_component_insert_statement(
    meal_id: Uuid,
    component: &MealComponent,
    created_at: DbTimestamp,
) -> InsertStatement {
    let (product_id, component_meal_id) = match &component.item {
        MealComponentItem::Product(pid) => (Some(pid.0), None::<Uuid>),
    };

    Query::insert()
        .into_table(MealComponents::Table)
        .columns([
            MealComponents::Id,
            MealComponents::MealId,
            MealComponents::ComponentProductId,
            MealComponents::ComponentMealId,
            MealComponents::Quantity,
            MealComponents::Unit,
            MealComponents::CreatedAt,
        ])
        .values_panic([
            component.id.into(),
            meal_id.into(),
            product_id.into(),
            component_meal_id.into(),
            component.quantity_amount.into(),
            component.quantity_unit.0.as_str().into(),
            created_at.into(),
        ])
        .to_owned()
}

fn meal_update_statement(meal: &Meal, replacing: &Meal) -> UpdateStatement {
    Query::update()
        .table(Meals::Table)
        .value(Meals::Name, meal.name.as_str())
        .value(
            Meals::Notes,
            meal.notes.as_ref().map(|notes| notes.0.as_str()),
        )
        .value(Meals::TotalQuantityAmount, meal.total_quantity_amount)
        .value(
            Meals::TotalQuantityUnit,
            meal.total_quantity_unit
                .as_ref()
                .map(|unit| unit.0.as_str()),
        )
        .value(
            Meals::UpdatedAt,
            DbTimestamp::from_datetime(meal.updated_at),
        )
        .and_where(Expr::col(Meals::Id).eq(meal.id.0))
        .and_where(Expr::col(Meals::UpdatedAt).eq(DbTimestamp::from_datetime(replacing.updated_at)))
        .to_owned()
}

fn meal_component_delete_by_meal_id_statement(meal_id: Uuid) -> DeleteStatement {
    Query::delete()
        .from_table(MealComponents::Table)
        .and_where(Expr::col(MealComponents::MealId).eq(meal_id))
        .to_owned()
}

fn meal_delete_statement(id: Uuid) -> DeleteStatement {
    Query::delete()
        .from_table(Meals::Table)
        .and_where(Expr::col(Meals::Id).eq(id))
        .to_owned()
}

#[derive(Clone)]
pub struct SqliteMealRepo {
    pool: DbPool,
}

impl SqliteMealRepo {
    pub fn new(pool: DbPool) -> Self {
        Self { pool }
    }

    async fn load_components(&self, meal_id: Uuid) -> Result<Vec<MealComponent>, JournalError> {
        let (sql, values) = meal_component_load_by_meal_id_statement(meal_id).build_sqlx(QB);
        let rows = sqlx::query_as_with::<_, MealComponentRow, _>(
            sqlx::AssertSqlSafe(sql.as_str()),
            values,
        )
        .fetch_all(&self.pool)
        .await?;

        rows.into_iter()
            .map(meal_component_row_to_component)
            .collect()
    }
}

fn meal_row_to_meal(row: MealRow, components: Vec<MealComponent>) -> Result<Meal, JournalError> {
    Ok(Meal {
        id: MealId(row.id),
        user_id: row.user_id,
        name: MealName::new(&row.name)?,
        notes: row.notes.map(MealNotes),
        total_quantity_amount: row.total_quantity_amount,
        total_quantity_unit: row.total_quantity_unit.map(UnitCode),
        components,
        created_at: row.created_at.into(),
        updated_at: row.updated_at.into(),
    })
}

fn meal_component_row_to_component(row: MealComponentRow) -> Result<MealComponent, JournalError> {
    let item = if let Some(pid) = row.component_product_id {
        MealComponentItem::Product(ProductId(pid))
    } else if let Some(_mid) = row.component_meal_id {
        return Err(JournalError::Internal(
            "meal components of type meal not yet supported".into(),
        ));
    } else {
        return Err(JournalError::Internal(
            "meal component has no item reference".into(),
        ));
    };

    Ok(MealComponent {
        id: row.id,
        item,
        quantity_amount: row.quantity,
        quantity_unit: UnitCode(row.unit),
    })
}

#[async_trait]
impl MealRepo for SqliteMealRepo {
    async fn create(&self, meal: &Meal) -> Result<(), JournalError> {
        let mut tx = crate::db::begin_write(&self.pool).await?;

        let (sql, values) = meal_insert_statement(meal).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut *tx)
            .await?;

        // Components load ordered by `created_at`, then `id`, so each
        // component gets a distinct timestamp (base + position microseconds)
        // rather than one shared value whose id tie-break would not preserve
        // the supplied order.
        for (index, component) in meal.components.iter().enumerate() {
            let created_at =
                meal.created_at + Duration::microseconds(i64::try_from(index).unwrap_or(i64::MAX));
            let (sql, values) = meal_component_insert_statement(
                meal.id.0,
                component,
                DbTimestamp::from_datetime(created_at),
            )
            .build_sqlx(QB);
            sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .execute(&mut *tx)
                .await?;
        }

        tx.commit().await?;
        Ok(())
    }

    async fn find_by_id(&self, id: MealId) -> Result<Option<Meal>, JournalError> {
        let (sql, values) = meal_find_by_id_statement(id.0).build_sqlx(QB);
        let row = sqlx::query_as_with::<_, MealRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .fetch_optional(&self.pool)
            .await?;

        match row {
            Some(r) => {
                let components = self.load_components(r.id).await?;
                Ok(Some(meal_row_to_meal(r, components)?))
            }
            None => Ok(None),
        }
    }

    async fn list_all(&self) -> Result<Vec<Meal>, JournalError> {
        let (sql, values) = meal_list_all_statement().build_sqlx(QB);
        let rows = sqlx::query_as_with::<_, MealRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .fetch_all(&self.pool)
            .await?;

        let mut results = Vec::new();
        for r in rows {
            let components = self.load_components(r.id).await?;
            results.push(meal_row_to_meal(r, components)?);
        }
        Ok(results)
    }

    async fn list_all_names(&self) -> Result<Vec<MealSearchFields>, JournalError> {
        let (sql, values) = meal_list_all_names_statement().build_sqlx(QB);
        let rows =
            sqlx::query_as_with::<_, MealNameRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .fetch_all(&self.pool)
                .await?;

        rows.into_iter()
            .map(meal_name_row_to_search_fields)
            .collect()
    }

    async fn list_by_ids(&self, ids: &[MealId]) -> Result<Vec<Meal>, JournalError> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }

        let mut unique: Vec<Uuid> = ids.iter().map(|id| id.0).collect();
        unique.sort_unstable();
        unique.dedup();

        let mut rows = Vec::new();
        for chunk in unique.chunks(MEAL_LOAD_BATCH_SIZE) {
            let (sql, values) = meal_list_by_ids_statement(chunk).build_sqlx(QB);
            let chunk_rows =
                sqlx::query_as_with::<_, MealRow, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                    .fetch_all(&self.pool)
                    .await?;
            rows.extend(chunk_rows);
        }

        if rows.is_empty() {
            return Ok(Vec::new());
        }

        let mut components_by_meal: std::collections::HashMap<Uuid, Vec<MealComponent>> =
            std::collections::HashMap::new();
        for chunk in unique.chunks(MEAL_LOAD_BATCH_SIZE) {
            let (sql, values) = meal_component_load_by_meal_ids_statement(chunk).build_sqlx(QB);
            let component_rows = sqlx::query_as_with::<_, MealComponentBatchRow, _>(
                sqlx::AssertSqlSafe(sql.as_str()),
                values,
            )
            .fetch_all(&self.pool)
            .await?;
            for row in component_rows {
                let (meal_id, component_row) = row.into_component_row();
                components_by_meal
                    .entry(meal_id)
                    .or_default()
                    .push(meal_component_row_to_component(component_row)?);
            }
        }

        rows.into_iter()
            .map(|row| {
                let components = components_by_meal.remove(&row.id).unwrap_or_default();
                meal_row_to_meal(row, components)
            })
            .collect()
    }

    async fn update(&self, meal: &Meal, replacing: &Meal) -> Result<(), JournalError> {
        let mut tx = crate::db::begin_write(&self.pool).await?;

        let (sql, values) = meal_update_statement(meal, replacing).build_sqlx(QB);
        let updated = sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut *tx)
            .await?;
        if updated.rows_affected() != 1 {
            return Err(JournalError::changed("meal"));
        }

        let (sql, values) = meal_component_delete_by_meal_id_statement(meal.id.0).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut *tx)
            .await?;

        for (index, component) in meal.components.iter().enumerate() {
            let created_at =
                meal.updated_at + Duration::microseconds(i64::try_from(index).unwrap_or(i64::MAX));
            let (sql, values) = meal_component_insert_statement(
                meal.id.0,
                component,
                DbTimestamp::from_datetime(created_at),
            )
            .build_sqlx(QB);
            sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .execute(&mut *tx)
                .await?;
        }

        tx.commit().await?;
        Ok(())
    }

    async fn delete(&self, id: MealId) -> Result<(), JournalError> {
        let (sql, values) = meal_delete_statement(id.0).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&self.pool)
            .await?;
        Ok(())
    }
}

#[derive(sqlx::FromRow)]
struct MealRow {
    id: Uuid,
    user_id: Uuid,
    name: String,
    notes: Option<String>,
    total_quantity_amount: Option<Amount>,
    total_quantity_unit: Option<String>,
    created_at: DbTimestamp,
    updated_at: DbTimestamp,
}

#[derive(sqlx::FromRow)]
struct MealNameRow {
    id: Uuid,
    name: String,
}

fn meal_name_row_to_search_fields(row: MealNameRow) -> Result<MealSearchFields, JournalError> {
    Ok(MealSearchFields {
        id: MealId(row.id),
        name: MealName::new(&row.name)?,
    })
}

#[derive(sqlx::FromRow)]
struct MealComponentRow {
    id: Uuid,
    component_product_id: Option<Uuid>,
    component_meal_id: Option<Uuid>,
    quantity: Amount,
    unit: String,
}

#[derive(sqlx::FromRow)]
struct MealComponentBatchRow {
    meal_id: Uuid,
    id: Uuid,
    component_product_id: Option<Uuid>,
    component_meal_id: Option<Uuid>,
    quantity: Amount,
    unit: String,
}

impl MealComponentBatchRow {
    fn into_component_row(self) -> (Uuid, MealComponentRow) {
        (
            self.meal_id,
            MealComponentRow {
                id: self.id,
                component_product_id: self.component_product_id,
                component_meal_id: self.component_meal_id,
                quantity: self.quantity,
                unit: self.unit,
            },
        )
    }
}

#[cfg(test)]
mod tests {
    use chrono::{DateTime, Duration, TimeZone, Utc};

    use super::*;
    use crate::catalog::domain::calculation::Quantity;
    use crate::db::DbTimestamp;

    fn sentinel(year: i32, micros: i64) -> DateTime<Utc> {
        Utc.with_ymd_and_hms(year, 1, 2, 3, 4, 5).unwrap() + Duration::microseconds(micros)
    }

    async fn seed_identity_and_profile(pool: &DbPool, label: &str) -> Uuid {
        let identity_id = Uuid::new_v4();
        let user_id = Uuid::new_v4();
        let now = DbTimestamp::now();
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
        .bind(now)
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
        .bind(now)
        .execute(pool)
        .await
        .expect("seed user profile");
        user_id
    }

    async fn seed_product(pool: &DbPool, user_id: Uuid, name: &str) -> Uuid {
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

    fn component(product_id: Uuid, grams: i64) -> MealComponent {
        MealComponent::new(
            MealComponentItem::Product(ProductId(product_id)),
            Quantity::new(Amount::from(grams), UnitCode("g".to_owned())).unwrap(),
        )
    }

    #[sqlx::test]
    async fn create_and_update_persist_supplied_timestamps_and_component_order(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "meal-sentinel").await;
        let first_product = seed_product(&pool, user_id, "First").await;
        let second_product = seed_product(&pool, user_id, "Second").await;

        let created_at = sentinel(2020, 123_456);
        let updated_at = sentinel(2021, 234_567);
        let mut meal = Meal::create(
            user_id,
            "Sentinel meal".to_owned(),
            None,
            None,
            None,
            vec![component(first_product, 50), component(second_product, 200)],
            created_at,
        )
        .unwrap();
        meal.updated_at = updated_at;

        let repository = SqliteMealRepo::new(pool.clone());
        repository.create(&meal).await.unwrap();

        let found = repository.find_by_id(meal.id).await.unwrap().unwrap();
        assert_eq!(found.created_at, created_at);
        assert_eq!(found.updated_at, updated_at);
        let order: Vec<Uuid> = found
            .components
            .iter()
            .map(|c| match c.item {
                MealComponentItem::Product(id) => id.0,
            })
            .collect();
        assert_eq!(order, vec![first_product, second_product]);

        // Update binds the domain `updated_at` (not a database clock) and
        // reinserted components keep their new order via distinct stamps.
        let update_at = sentinel(2022, 345_678);
        let reversed = vec![found.components[1].clone(), found.components[0].clone()];
        let updated = found
            .update(None, None, None, None, Some(reversed), update_at)
            .unwrap();
        repository.update(&updated, &found).await.unwrap();
        assert!(matches!(
            repository.update(&updated, &found).await,
            Err(JournalError::Conflict(_))
        ));

        let found = repository.find_by_id(meal.id).await.unwrap().unwrap();
        assert_eq!(found.created_at, created_at, "created_at must be preserved");
        assert_eq!(
            found.updated_at, update_at,
            "updated_at must be the supplied value"
        );
        let order: Vec<Uuid> = found
            .components
            .iter()
            .map(|c| match c.item {
                MealComponentItem::Product(id) => id.0,
            })
            .collect();
        assert_eq!(order, vec![second_product, first_product]);

        let stamps: Vec<DbTimestamp> = sqlx::query_scalar(
            "SELECT created_at FROM meal_components WHERE meal_id = $1 ORDER BY created_at",
        )
        .bind(meal.id.0)
        .fetch_all(&pool)
        .await
        .unwrap();
        assert_eq!(stamps.len(), 2);
        assert_eq!(stamps[0], DbTimestamp::from_datetime(update_at));
        assert_eq!(
            stamps[1],
            DbTimestamp::from_datetime(update_at + Duration::microseconds(1))
        );
    }

    async fn create_meal(repository: &SqliteMealRepo, meal: &Meal) {
        repository.create(meal).await.expect("create meal");
    }

    fn meal_with_components(
        user_id: Uuid,
        name: &str,
        first_product: Uuid,
        second_product: Option<Uuid>,
    ) -> Meal {
        let mut components = vec![component(first_product, 50)];
        if let Some(second_product) = second_product {
            components.push(component(second_product, 200));
        }
        Meal::create(
            user_id,
            name.to_owned(),
            None,
            None,
            None,
            components,
            Utc::now(),
        )
        .expect("valid meal")
    }

    #[sqlx::test]
    async fn list_all_names_is_empty_for_empty_table(pool: DbPool) {
        let repository = SqliteMealRepo::new(pool.clone());
        assert!(
            repository.list_all_names().await.unwrap().is_empty(),
            "an empty meals table must return no names"
        );
    }

    #[sqlx::test]
    async fn list_all_names_returns_every_meal_id_and_name(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "meal-list-names").await;
        let first_product = seed_product(&pool, user_id, "First").await;
        let second_product = seed_product(&pool, user_id, "Second").await;
        let repository = SqliteMealRepo::new(pool.clone());

        let first = meal_with_components(user_id, "Breakfast Bowl", first_product, None);
        let second =
            meal_with_components(user_id, "Dinner Plate", first_product, Some(second_product));
        create_meal(&repository, &first).await;
        create_meal(&repository, &second).await;

        let mut found: Vec<(Uuid, String)> = repository
            .list_all_names()
            .await
            .unwrap()
            .into_iter()
            .map(|fields| (fields.id.0, fields.name.into_inner()))
            .collect();
        found.sort();

        let mut expected = vec![
            (first.id.0, "Breakfast Bowl".to_owned()),
            (second.id.0, "Dinner Plate".to_owned()),
        ];
        expected.sort();
        assert_eq!(found, expected);
    }

    #[sqlx::test]
    async fn list_by_ids_loads_components(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "meal-list-by-ids").await;
        let first_product = seed_product(&pool, user_id, "First").await;
        let second_product = seed_product(&pool, user_id, "Second").await;
        let repository = SqliteMealRepo::new(pool.clone());

        let meal =
            meal_with_components(user_id, "Loaded Meal", first_product, Some(second_product));
        create_meal(&repository, &meal).await;

        let found = repository.list_by_ids(&[meal.id]).await.unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].id, meal.id);
        let order: Vec<Uuid> = found[0]
            .components
            .iter()
            .map(|c| match c.item {
                MealComponentItem::Product(id) => id.0,
            })
            .collect();
        assert_eq!(
            order,
            vec![first_product, second_product],
            "components must keep their created_at order"
        );
    }

    #[sqlx::test]
    async fn list_by_ids_omits_missing_ids(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "meal-list-missing").await;
        let product = seed_product(&pool, user_id, "Product").await;
        let repository = SqliteMealRepo::new(pool.clone());

        let meal = meal_with_components(user_id, "Present Meal", product, None);
        create_meal(&repository, &meal).await;

        let found = repository
            .list_by_ids(&[meal.id, MealId(Uuid::new_v4())])
            .await
            .unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].id, meal.id);
    }

    #[sqlx::test]
    async fn list_by_ids_returns_empty_for_empty_input(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "meal-list-empty").await;
        let product = seed_product(&pool, user_id, "Product").await;
        let repository = SqliteMealRepo::new(pool.clone());

        let meal = meal_with_components(user_id, "Ignored Meal", product, None);
        create_meal(&repository, &meal).await;

        // Closing the pool makes every query fail, so an Ok(empty) result
        // proves the empty input short-circuits before touching the database.
        pool.close().await;

        assert!(
            repository.list_by_ids(&[]).await.unwrap().is_empty(),
            "an empty id list must return no meals"
        );
    }

    #[sqlx::test]
    async fn list_by_ids_omits_deleted_meals(pool: DbPool) {
        let user_id = seed_identity_and_profile(&pool, "meal-list-deleted").await;
        let product = seed_product(&pool, user_id, "Product").await;
        let repository = SqliteMealRepo::new(pool.clone());

        let meal = meal_with_components(user_id, "Deleted Meal", product, None);
        create_meal(&repository, &meal).await;
        repository.delete(meal.id).await.unwrap();

        assert!(
            repository.list_by_ids(&[meal.id]).await.unwrap().is_empty(),
            "a deleted meal must not be returned"
        );
    }
}
