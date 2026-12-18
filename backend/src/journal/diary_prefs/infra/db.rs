use crate::db::{DbPool, DbTimestamp, QB};
use async_trait::async_trait;
use sea_query::{Expr, ExprTrait, Iden, InsertStatement, OnConflict, Query};
use sea_query_sqlx::SqlxBinder;
use std::str::FromStr;
use uuid::Uuid;

use crate::journal::diary_prefs::domain::{
    DiaryPrefs as DomainDiaryPrefs, DiaryPrefsRepo, EnabledMealSlots,
};
use crate::journal::error::JournalError;
use crate::journal::food_log::domain::MealSlot;

#[derive(Iden)]
#[iden = "diary_preferences"]
enum DiaryPrefs {
    Table,
    UserId,
    CreatedAt,
    UpdatedAt,
}

#[derive(Iden)]
enum DiaryPreferenceMealSlots {
    Table,
    UserId,
    MealSlot,
}

#[derive(Clone)]
pub struct SqliteDiaryPrefsRepo {
    pool: DbPool,
}

impl SqliteDiaryPrefsRepo {
    pub fn new(pool: DbPool) -> Self {
        Self { pool }
    }
}

/// Parent + child slots in ONE query (LEFT JOIN), so a concurrent
/// `upsert` replace can never be observed half-applied (parent seen
/// with zero/stale slots). No parent row yields zero rows (`None`);
/// a parent with no slots yields exactly one row with a NULL slot,
/// which `row_to_domain` treats as corruption. The JOIN is plain
/// standard SQL and ports to SQLite unchanged.
const DIARY_PREFS_LOAD_SQL: &str = "\
    SELECT dp.user_id, s.meal_slot \
    FROM diary_preferences dp \
    LEFT JOIN diary_preference_meal_slots s ON s.user_id = dp.user_id \
    WHERE dp.user_id = $1 \
    ORDER BY s.meal_slot";

fn canonical_slots(prefs: &DomainDiaryPrefs) -> Vec<String> {
    prefs
        .enabled_meal_slots
        .canonical()
        .into_iter()
        .map(|slot| slot.as_str().to_owned())
        .collect()
}

fn diary_prefs_upsert_statement(prefs: &DomainDiaryPrefs, now: DbTimestamp) -> InsertStatement {
    // Parent rows carry only timestamps; enabled slots live in the child
    // table replaced in the same transaction by `upsert` below. On
    // conflict only `updated_at` changes.
    Query::insert()
        .into_table(DiaryPrefs::Table)
        .columns([
            DiaryPrefs::UserId,
            DiaryPrefs::CreatedAt,
            DiaryPrefs::UpdatedAt,
        ])
        .values_panic([prefs.user_id.into(), now.into(), now.into()])
        .on_conflict(
            OnConflict::column(DiaryPrefs::UserId)
                .update_columns([DiaryPrefs::UpdatedAt])
                .to_owned(),
        )
        .to_owned()
}

#[async_trait]
impl DiaryPrefsRepo for SqliteDiaryPrefsRepo {
    async fn find_by_user_id(
        &self,
        user_id: Uuid,
    ) -> Result<Option<DomainDiaryPrefs>, JournalError> {
        let rows: Vec<(Uuid, Option<String>)> = sqlx::query_as(DIARY_PREFS_LOAD_SQL)
            .bind(user_id)
            .fetch_all(&self.pool)
            .await?;

        let Some((owner_user_id, _)) = rows.first() else {
            return Ok(None);
        };
        let owner_user_id = *owner_user_id;
        let stored_slots: Vec<String> = rows.into_iter().filter_map(|(_, slot)| slot).collect();

        row_to_domain(owner_user_id, stored_slots).map(Some)
    }

    async fn upsert(&self, prefs: &DomainDiaryPrefs) -> Result<(), JournalError> {
        let now = DbTimestamp::now();
        let slots = canonical_slots(prefs);

        let mut tx = crate::db::begin_write(&self.pool).await?;

        let (sql, values) = diary_prefs_upsert_statement(prefs, now).build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut *tx)
            .await?;

        let mut delete = Query::delete();
        delete
            .from_table(DiaryPreferenceMealSlots::Table)
            .and_where(Expr::col(DiaryPreferenceMealSlots::UserId).eq(prefs.user_id));
        let (sql, values) = delete.build_sqlx(QB);
        sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
            .execute(&mut *tx)
            .await?;

        if !slots.is_empty() {
            let mut insert = Query::insert();
            insert.into_table(DiaryPreferenceMealSlots::Table).columns([
                DiaryPreferenceMealSlots::UserId,
                DiaryPreferenceMealSlots::MealSlot,
            ]);
            for slot in &slots {
                insert.values_panic([prefs.user_id.into(), slot.clone().into()]);
            }
            let (sql, values) = insert.build_sqlx(QB);
            sqlx::query_with::<_, _>(sqlx::AssertSqlSafe(sql.as_str()), values)
                .execute(&mut *tx)
                .await?;
        }

        tx.commit().await?;
        Ok(())
    }
}

fn row_to_domain(
    user_id: Uuid,
    stored_slots: Vec<String>,
) -> Result<DomainDiaryPrefs, JournalError> {
    // A parent row with no child slots is corruption: `upsert` always
    // writes the parent and its child rows together. Fail loudly with a
    // defined internal error instead of silently returning defaults or
    // constructing an empty EnabledMealSlots.
    if stored_slots.is_empty() {
        return Err(JournalError::Internal(format!(
            "corrupt diary_preferences row for user {user_id} has no meal slots"
        )));
    }
    let slots = stored_slots
        .iter()
        .map(|slot| MealSlot::from_str(slot).map_err(JournalError::Internal))
        .collect::<Result<Vec<_>, _>>()?;
    // EnabledMealSlots stores a BTreeSet ordered by MealSlot's derived
    // Ord, which is exactly canonical order (see MealSlot::ALL), and
    // `canonical()` re-sorts explicitly; duplicates collapse here.
    Ok(DomainDiaryPrefs::new(
        user_id,
        EnabledMealSlots::new(slots)?,
    ))
}
