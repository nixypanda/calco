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

fn meal_update_statement(meal: &Meal) -> UpdateStatement {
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
pub struct PgMealRepo {
    pool: DbPool,
}

impl PgMealRepo {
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
impl MealRepo for PgMealRepo {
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

    async fn update(&self, meal: &Meal) -> Result<(), JournalError> {
        let mut tx = crate::db::begin_write(&self.pool).await?;

        let (sql, values) = meal_update_statement(meal).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut *tx)
            .await?;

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
struct MealComponentRow {
    id: Uuid,
    component_product_id: Option<Uuid>,
    component_meal_id: Option<Uuid>,
    quantity: Amount,
    unit: String,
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

    #[cfg_attr(
        feature = "engine-postgres",
        sqlx::test(migrations = "migrations/postgres")
    )]
    #[cfg_attr(
        all(feature = "engine-sqlite", not(feature = "engine-postgres")),
        sqlx::test(migrations = "migrations/sqlite")
    )]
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

        let repository = PgMealRepo::new(pool.clone());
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
        repository.update(&updated).await.unwrap();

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
}
