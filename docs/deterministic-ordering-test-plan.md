# Deterministic API Ordering — Test Plan

**Scope:** deterministic SQL-backed API list ordering, so API responses are
stable and byte-diffable. File paths and line numbers in the audit below
reflect the code when the plan was written (repositories have since moved from
`infra/pg` to `infra/db`). Decision: nutrient arrays use
the canonical guidance display order defined in
`backend/src/catalog/domain/nutrient_order.rs`: the order nutrients appear in
`backend/src/journal/guidance/infra/static_guidance.rs` (`ENERGY_KCAL`,
`PROTEIN_G`, `CARBS_G`, `FAT_G`, `FIBER_G`, `SUGAR_G`, `ADDED_SUGAR_G`,
`SATURATED_FAT_G`, `TRANS_FAT_G`, `MONOUNSATURATED_FAT_G`,
`POLYUNSATURATED_FAT_G`, `SODIUM_MG`, `CHOLESTEROL_MG`, `POTASSIUM_MG`,
`CALCIUM_MG`, `IRON_MG`, `MAGNESIUM_MG`, `VITAMIN_D_UG`, `VITAMIN_B12_UG`).
Any code not in that list comes after, ordered by code ascending. The guidance
list and API nutrient arrays share this one ranking so they cannot drift. SQL
nutrient loads also order by owning id (where batched) then `nutrients.code ASC`
so row assembly is deterministic, and the final API order is applied by the
Rust ranking. Every `created_at` ordering gets `, id <same direction>` as a
tie-break.

## 1. Query Audit (verified against current `main`)

### Queries to change

| Location | Query / API surface | Current order | Required order |
| --- | --- | --- | --- |
| `backend/src/catalog/infra/pg/product/statements.rs:266-282` | product nutrients for one product: `GET /api/foods/{id}`, `/foods/barcode/{b}`, log create/update calculation | none | SQL `nutrients.code ASC`; API Rust canonical display order |
| `.../statements.rs:293-315` | batched product nutrients: `GET /api/foods/custom`, custom foods after read | none | SQL `product_id ASC, nutrients.code ASC`; API Rust canonical display order |
| `.../statements.rs:333-359` | search-summary nutrients (`find_search_summaries`) | none | SQL `product_id ASC, nutrients.code ASC`; repository Rust canonical display order |
| `backend/src/journal/food_log/infra/pg.rs:76-92` | log snapshots for one log: `GET /api/logs/{id}`, update/get paths | none | SQL `nutrients.code ASC`; API Rust canonical display order |
| `.../food_log/infra/pg.rs:96-113` | batched log snapshots: `GET /api/logs`, latest-slots items | none | SQL `food_log_id ASC, nutrients.code ASC`; API Rust canonical display order |
| `.../food_log/infra/pg.rs:147-155` | day logs (`list_by_user_and_date`) | `slot_rank ASC, created_at DESC` | add `id DESC` |
| `backend/src/journal/meal/infra/pg.rs:53-66` | meal components (`find_by_id`, `list_all`) | `created_at ASC` | add `id ASC` |
| `.../meal/infra/pg.rs:76-82` | meals list (`GET /api/meals`) | `created_at DESC` | add `id DESC` |
| `backend/src/auth/infra/pg/api_key_repo.rs:103-110` | API key list (`GET /api/auth/api-keys`) | `created_at DESC` | add `id DESC` |
| `backend/src/auth/infra/pg/user_profile_repo.rs:69-75` | admin user list (`GET /api/admin/users`) | `created_at DESC` | add `id DESC` |
| `backend/src/import/infra/pg.rs:368-377` | import errors (`GET /api/imports/{id}/errors`) | `created_at ASC` | add `id ASC` |
| `backend/src/catalog/infra/pg/product/statements.rs:390-398` | custom products list (`GET /api/foods/custom`) | `created_at DESC` | add `id DESC` |

Rust nutrient ordering is applied wherever API nutrient arrays are assembled:
product domain construction/repository loads and product detail DTOs
(`GET /api/foods/{id}`, `/foods/barcode/{b}`, `/foods/custom`, MCP custom-food
create/update), food-log snapshot repository loads and the shared log DTO
(`GET /api/logs`, `/api/logs/{id}`, create/update/batch/latest-slots, MCP log
tools), and meal nutrient aggregation/response DTOs (`GET
/api/meals/{id}/nutrients`). Ad-hoc log POST responses are canonicalized by the
shared log DTO rather than echoing request order.

`product_search_summary_nutrients_statement` feeds only
`nutrition_summary.per_100g`, a fixed-key object assembled by code lookup; its
row order is not observable over HTTP, so it gets a repository-level test.

### Other queries checked (no change required)

- `food_log_list_by_filter_statement` (`food_log/infra/pg.rs:371-373`) already
  has `log_date DESC, created_at DESC, id DESC`.
- Servings (`statements.rs:284-291`, `317-331`): `position` is unique per
  product (`UNIQUE(product_id, position)` in the baseline schema), so
  `position ASC` / `product_id, position` is total.
- Product categories (`statements.rs` batch load): `(product_id, category)` is
  the primary key and rows are also sorted in Rust.
- Search/category candidate reads have no SQL order, but ranking sorts by total
  keys including `id`/`value` (`catalog/domain/search_ranking.rs:570-576`,
  `635-644`, `688-695`). `find_search_summaries` rows are reordered by the
  ranked id list in `catalog/app.rs::order_products_by_ids`.
- `nutrient_list_all` and `unit_list_all` sort by unique code ascending.
- Import staging selects (`import/infra/pg.rs:233-296`) sort by staging
  primary-key columns + nutrient/unit/row_number, which is total per import.
- Goal effective lookup (`goals/infra/pg.rs:40-59`) is `LIMIT 1` over
  `UNIQUE(user_id, effective_from)`.
- `DIARY_PREFS_LOAD_SQL` (`diary_prefs/infra/pg.rs:42-54`) now also orders by
  `s.meal_slot`; output still goes through a canonical `BTreeSet`
  (`EnabledMealSlots`). `identity_find_by_ids` is unordered but only feeds a map
  keyed by identity id; admin list order comes from `user_profiles`.
  `mass_factor_list_all` is internal map input, not an API list.
- History-derived lists have total Rust tie-breaks: latest-slots logs sort by
  `created_at DESC, id DESC`, and recent-items items break equal
  score/date/name ties by item identity (product before meal, then id).
- `product_find_by_barcode` returns one row without `ORDER BY`; it is a
  single-entity lookup, not a list (barcodes have no unique index, but that is
  outside this ordering change).

## 2. Frontend Reliance on Nutrient Array Order

**Web (Elm):** displays nutrients in API array order; no client-side sort on
read. `View/Nutrients.elm::nutrientsTableInner` iterates `nutrients` as given
into the table, used by Food/CustomFood/Meal show and food-log display
(`Page/Food/Show.elm`, `Page/CustomFood/Show.elm`, `Page/Meal/Show.elm`,
`Page/FoodLog/Entry.elm`). `Component/FoodEditor.elm::fromProductDetail` maps
`food.nutrients` array order into editable rows (custom-food edit); nutrient
dropdown definitions come from `GET /api/nutrients` (already code-sorted).
`Data/Nutrition` algorithms look up by code (`summaryValue`, `nutrientAmount`,
macro/calorie helpers), so they are order-insensitive. `Page/NutritionDetails`
renders the server's static-guidance order per section, unchanged.

**iOS (SwiftUI/TCA):** also renders in array order. `View/NutritionTable.swift`
`ForEach(rows)` preserves order; `Page/Food/FoodShow.swift`,
`Page/CustomFood/CustomFoodShow.swift`, `Page/Meal/MealShow.swift`, and
`Component/FoodAssistant.swift` map API nutrient arrays directly into rows.
Macro accessors look up by code. `Component/FoodEditorValidation.swift`
builds editor rows in canonical required-code order then definition order, so
the editor is mostly order-independent (unknown initial codes append last).
`Page/NutritionDetails`/`View/NutritionDetailsReport` use static guidance order,
unchanged. UI tests identify nutrient rows by code and do not assert order.

**Visible effect:** after the change, nutrient tables and custom-food editor
rows display in canonical display order (`ENERGY_KCAL`, `PROTEIN_G`, `CARBS_G`,
`FAT_G`, `FIBER_G`, ...), with unknown codes after by code ascending, instead
of current heap/insertion order. This is deterministic and no existing frontend
test assumes the old order. Ad-hoc log `POST` responses are canonicalized too
(they no longer echo request order); REST `POST`/`PUT /foods/custom` only return
an id, while MCP custom-food write responses return canonical product detail.
Product-log create/update responses derive from product reads and are
canonical as well.

## 3. Tests

Add one compact suite:
`backend/tests/suites/deterministic_ordering.rs`, registered as
`mod deterministic_ordering;` in `backend/tests/suites/mod.rs`. Use
`#[sqlx::test]` + the shared `common` harness. Helpers keep it small:

- `id(n) = Uuid::from_u128(n)` for visibly ordered ids.
- `same_ts = DbTimestamp::from_datetime(...)` bound to every tied row/column;
  insert tied rows in the order opposite the expected direction (so current
  missing tie-breaks return insertion/heap order and fail).
- `insert_product_nutrients(pool, product_id, codes)` and
  `insert_log_nutrients(...)`: execute separate inserts in the supplied order
  with codes reverse-sorted: `PROTEIN_G`, `FIBER_G`, `FAT_G`, `ENERGY_KCAL`,
  `CARBS_G`; expected response order is always canonical display order:
  `ENERGY_KCAL`, `PROTEIN_G`, `CARBS_G`, `FAT_G`, `FIBER_G`.
- `codes(response_nutrients) -> Vec<String>` and assertion helpers for exact
  id/code sequences.

| Test (`--test all deterministic_ordering`) | Seeds and assertions | Why it fails today |
| --- | --- | --- |
| `catalog_nutrient_and_custom_food_orders` | Direct-SQL external `OFF` product with barcode + reverse product nutrients: assert `GET /api/foods/{id}` and `/foods/barcode/{barcode}` `nutrients` codes equal canonical display order. Direct-SQL 4 `USER` products same `created_at`, ids ascending insertion, each with reverse nutrients: assert `GET /api/foods/custom` item ids are descending and each nutrient array is canonical display order. Also call `SqliteProductRepo::find_search_summaries` on one product and assert summary nutrient codes are canonical display order (repository-level for the HTTP-invisible summary query). | No `ORDER BY` returns heap/insertion order (or random `nutrient_id` index order) for nutrients; `created_at` ties return insertion-ascending ids instead of descending. Exercises single, batch, and summary nutrient queries plus custom-list tie-break. |
| `food_log_list_detail_and_create_nutrient_order` | Direct-SQL 4 `food_logs` for tester on one date/slot with same `created_at`, ids ascending insertion; insert 5 `food_log_nutrients` per log in reverse code order. `GET /api/logs?log_date=...` asserts item ids descending and every `nutrients` array in canonical display order (batched join query). `GET /api/logs/{id}` asserts canonical order (single snapshot query). Seed/create a product via API with reverse-order nutrient payload, `POST /api/logs` it, and assert the created response's `nutrients` are in canonical display order (same product-read path used for update/batch). | No nutrient `ORDER BY`; day-log `created_at` ties return insertion-ascending ids instead of descending. |
| `ad_hoc_log_create_response_nutrients_use_canonical_order` | `POST /api/logs/ad-hoc` with the five nutrient snapshots listed in reverse canonical order; assert the created response's `nutrients` codes equal canonical display order. | The response echoes request snapshot order instead of canonicalizing in the log DTO. |
| `meal_list_component_and_nutrient_order` | Direct-SQL 4 meals for tester same `created_at`, ids ascending insertion: `GET /api/meals` ids descending. One meal has 4 components with same `created_at`, inserted with ids descending; `GET /api/meals/{id}` component ids ascending. Give a component a product with reverse nutrients; `GET /api/meals/{id}/nutrients?amount=...` codes in canonical display order. | Meal/components `created_at` ties return insertion order (wrong direction); component nutrient aggregation inherits product nutrient order. |
| `auth_list_tie_breaks` | Bootstrap admin + tester. Query tester identity id/stamp; direct-SQL 4 active `api_keys` same `created_at`, ids ascending insertion: `GET /api/auth/api-keys` ids descending. Direct-SQL 4 identities + profiles same `created_at`, ids ascending insertion: `GET /api/admin/users` filtered to seeded profile ids is descending. | Both lists order only by `created_at`; tied rows return insertion order. |
| `import_errors_created_at_then_id` | Direct-SQL import + 4 `import_errors` with same `created_at`, ids ascending (`id(i)` ↔ `row_number = i`) but inserted in descending id order. `GET /api/imports/{id}/errors` (admin) asserts row numbers `[1,2,3,4]` (id ASC; response omits id). | `ORDER BY created_at` returns reverse insertion order on ties instead of id ASC. |

Additional unit-level guards:

- `catalog/domain/nutrient_order.rs` pins the hardcoded 19-code canonical
  sequence for `NUTRIENT_DISPLAY_ORDER` and proves the comparator total with
  unranked codes after canonical codes by code ascending.
- `journal/guidance/infra/static_guidance.rs` pins the same hardcoded 19-code
  sequence for guidance output, asserts every guidance code is ranked, and
  checks comparator totality.
- `food_log/app/history.rs` has mutation tests for latest-slots equal
  `created_at` ordering by id descending and recent-items equal
  score/date/name ordering by identity.

Keep fixtures minimal (5 nutrient codes, 4 tied rows); fresh `#[sqlx::test]`
databases make insertion/heap order reliably differ from the asserted order.
MCP `get_food`, `get_log`, `list_custom_foods`, and `list_logs` reuse the same
services/repositories and DTO mappings; existing `mcp_tools` parity tests
cover transport/schema but normalize nutrient arrays by code, so no duplicate
MCP ordering test is needed under the keep/delete bar. Nutrition-details
output uses static guidance order (the same canonical sequence) and
order-insensitive summation, so no test change there.

Run:

```bash
cd backend && cargo test --test all deterministic_ordering
```

## 4. Existing Tests Checked

No existing test asserts the old nutrient order or old tie order:
`diary_lifecycle::log_list_orders_by_meal_slot_then_created_at` uses distinct
timestamps; `meal/infra/pg.rs` and `db_seams.rs` meal component tests use
distinct per-component `created_at` (still pass); `meal_lifecycle`,
`nutrition_details_lifecycle`, `cross_entity` find nutrients by code;
`mcp_tools::canonical` and `product_repo.rs` sort nutrient codes before
comparing (unaffected, and new suite supplies the exact-order assertions);
`is_in_batching`, `product_lifecycle`, `api_key_lifecycle`, `auth_lifecycle`,
and `import_lifecycle` assert counts/lookup, not tied-row order. The
food-log domain ad-hoc builder still preserves supplied snapshot order
internally; the API DTO canonicalizes every logs response.
