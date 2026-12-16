# SQLite Switch — Phase 2 Test Plan

**Scope:** move Postgres migrations to `backend/migrations/postgres/`; add
`backend/migrations/sqlite/0001_baseline.sql`; add Python schema-parity check
and tests under `tools/sqlite_switch/`. No backend edits (Phase 3 owns them).

## Schema sources and guards

- **Postgres schema oracle:** read-only queries against `calco_validation`
  after `just validation-build` or `validation-load` (it carries every applied
  Postgres migration; its catalog is the final schema). Use
  `db_guard.require_validation_target` plus `pgtools.query_json_rows(...,
  readonly=True)` (`default_transaction_read_only=on`) and `psql` `ON_ERROR_STOP`.
  Never create a scratch Postgres database: `db_guard` allowlists only
  `calco_validation`, and a validation-load erases/recreates it on each run.
- **SQLite schema oracle:** fresh temp file, execute the baseline SQL via
  stdlib `sqlite3`; read `pragma_table_info`, `pragma_index_list`,
  `pragma_index_info`, `pragma_foreign_key_list`, `sqlite_master` (table SQL +
  CHECK text), and `pragma_table_list` (`strict` flag).
- **Seed ids:** SQLite `units` are keyed by `code` (no id). SQLite `nutrients`
  use fixed deterministic UUID BLOBs (e.g. UUIDv5 of `calco:nutrient:<code>`),
  not Postgres ids: Postgres ids are random per database
  (`gen_random_uuid()`), so they cannot match across dev/validation/prod or a
  rebuild. Fixed ids make the baseline stable and let the Phase 5 migrator map
  nutrients by `code`. Compare seed rows against `calco_validation` by `code`
  over `(name, unit, category)` and units `(code, name, kind, canonical_grams)`
  — exclude `id` and `created_at`.

## Tests

All Python tests run with:
`cd tools/sqlite_switch && uv run pytest -q tests`
Parity CLI (one-off gate): `cd tools/sqlite_switch && uv run python
checks/schema_parity.py --pg-url postgres://calco:calco@localhost:5432/calco_validation --sqlite <fresh.db>`
(or applied by the test fixture to a temp file).

### A. Parity check (`checks/schema_parity.py` + `tests/test_schema_parity.py`)

| Test | Proves |
|---|---|
| `test_parity_green_on_baseline` | Full schema diff against `calco_validation` passes with the explicit allowlist (expected deltas only: PG `pg_trgm`/GIN/trigram indexes, `gen_random_uuid()`/`now()` defaults, dropped legacy array columns/constraints, type encodings, `_sqlx_migrations` bookkeeping, `NOT VALID` artifacts, PG named check differences). |
| `test_missing_table_detected` | Drop a table from a copied baseline → parity fails naming it. |
| `test_missing_column_detected` | Drop one column (e.g. `food_logs.request_fingerprint`) → parity fails. |
| `test_nullable_mismatch_detected` | Make an optional column `NOT NULL` or a required one nullable in baseline copy → fails. |
| `test_missing_index_detected` | Drop `food_logs_user_idempotency_key_idx`, `identities_single_admin_idx`, or a child-table FK index → fails. |
| `test_partial_predicate_diff_detected` | Change partial index `WHERE` clause (e.g. drop `WHERE idempotency_key IS NOT NULL`) → fails; comparator compares normalized predicates/columns, not just names. |
| `test_fk_on_delete_mismatch_detected` | Change `ON DELETE CASCADE`→`NO ACTION` or `SET NULL`→`CASCADE` on any FK → fails. |
| `test_pk_and_unique_diff_detected` | Change a PK column list or drop `UNIQUE(user_id, effective_from)` / `product_servings` uniques → fails. |
| `test_check_presence_diff_detected` | Remove a named CHECK (e.g. `products_origin_consistent`, `food_logs_idempotency_fields`, `products_serving_size_g_positive`) from baseline copy → fails; compares normalized CHECK presence/expression per table, with allowlist only for intentional translations. |
| `test_allowlist_not_overbroad` | Unknown/unexpected extra diff (e.g. unexpected table, wrong type class) fails rather than being swallowed; allowlist entries match exact table/object/key, never wildcards. |
| `test_strict_detected` | Remove `STRICT` from one baseline table → fails; every app table (excluding `_sqlx_migrations` if created by sqlx) must be STRICT. |
| `test_extra_element_in_baseline_reported` | Add an unexpected column/table in SQLite → fails (diff is symmetric, not PG→SQLite only). |

### B. SQLite behavioral constraints (`tests/test_sqlite_baseline.py`)

Each test opens a fresh baseline DB with `PRAGMA foreign_keys=ON`; inserts
via helper rows with valid 16-byte BLOB ids and positive µs timestamps. "Insert
bad row" asserts `sqlite3.IntegrityError` (not SQL text matching).

| Test | Proves |
|---|---|
| `test_all_tables_strict_reject_text_in_integer_and_blob` | `STRICT` actually active: write TEXT into an INTEGER timestamp / BLOB id column → error; wrong-length blob accepted only if length check catches it. |
| `test_id_length_check_rejects_short_long_and_text` | `length(id)=16` on all id columns: 15/17-byte BLOB fails, TEXT fails; 16-byte succeeds. Tests a representative parent + FK child (e.g. `food_logs.user_id`). |
| `test_timestamp_must_be_positive_integer_micros` | `created_at <= 0` and NULL fail where NOT NULL; optional timestamp accepts NULL, rejects 0. Check a table with each timestamp shape (e.g. `sessions.expires_at`, `products.deleted_at`). |
| `test_date_glob_rejects_malformed_dates` | `log_date` GLOB check rejects `2026-1-1`, `2026-12-1`, `abcd-ef-gh`, prefixed/suffixed strings; accepts `2026-12-15`. Also `goal_target_versions.effective_from`. |
| `test_json_valid_check_rejects_invalid_json` | `raw_payload` / `auth_audit_events.metadata` rejects `not json`, `{`, trailing garbage; accepts valid JSON text. Note: `json_valid` accepts JSON scalars (e.g. `'1'`, `'"x"'`), so test parse validity, not object-only shape. |
| `test_fingerprint_check_enforces_64_lowercase_hex` | `request_fingerprint` CHECK rejects 63/65 chars, uppercase `A`, non-hex `g`, empty string, NULL ok where key rules allow; accepts 64 lowercase hex. Catches `GLOB '*[^0-9a-f]*'` case-sensitivity/anchoring mistakes. |
| `test_idempotency_fields_check_requires_key_when_fingerprint_present` | `request_fingerprint NOT NULL` with `idempotency_key NULL` fails; key-only ok; both NULL ok. |
| `test_idempotency_key_length_check` | Empty and 129-char key fail; 1 and 128 ok; NULL ok. |
| `test_partial_unique_index_allows_two_nulls_and_rejects_duplicate` | Two rows same `user_id` with NULL `idempotency_key` succeed; duplicate non-NULL `(user_id, idempotency_key)` fails with UNIQUE; another user same key ok. |
| `test_single_admin_partial_index` | Two `identities` with role `admin` fail; a disabled/admin? row still constrained; user roles unlimited. |
| `test_exactly_one_item_and_meal_component_item_checks` | `exactly_one_item` accepts 0 or 1 item (ad-hoc allowed) and rejects both product+meal; `meal_components` accepts exactly one of product/meal, rejects both/neither. Catches mistranslated `::INT`/boolean arithmetic. |
| `test_origin_consistent_check` | `USER` requires `user_id` and forbids `source_id`/barcode; external sources require non-blank `source_id` and no `user_id`; whitespace-only `source_id` rejected via translated `trim` check. |
| `test_enum_and_numeric_checks_enforced` | Spot-check `products.source`, `products.visibility = 'global'`, `api_keys.scope`, `diary_preference_meal_slots.meal_slot`, `product_nutrients.amount_per_100g >= 0`, positive servings/gram checks, `position >= 0`, `imports.* >= 0`, meal slots non-empty/known. |
| `test_fk_on_delete_cascade_and_set_null` | `PRAGMA foreign_key_list` matches expected actions AND behavior: delete user cascades meals/goal/diary prefs; delete product cascades `product_nutrients`/`product_categories` and sets `meal_components.component_product_id` NULL; delete meal sets component_meal_id NULL; delete identity with sessions fails (`NO ACTION`) unless handled. |
| `test_seed_units_and_nutrients_present` | Baseline inserts 12 units and 26 nutrients (incl. `ADDED_SUGAR_G`) with expected codes and fixed ids; unique code indexes present. |
| `test_fresh_baseline_has_no_pg_only_objects` | No `pg_trgm`/GIN/trigram indexes, no defaults on ids/timestamps (insert without id fails; `sqlite_master` shows no `DEFAULT` for id/`*_at`). |

### C. Seed parity (`tests/test_seed_parity.py`)

| Test | Proves |
|---|---|
| `test_sqlite_seed_matches_pg_by_code` | For every `units` row in `calco_validation`, SQLite has same `code,name,kind,canonical_grams` (NULL/float exact); for every `nutrients` row, SQLite has same `code,name,unit,category` and exactly the same code set (both directions). Skips clearly if `calco_validation` unreachable — gate the skip only when `CALCO_SKIP_PG_PARITY=1`, and record in output; CI/local Phase 2 requires it run. |
| `test_sqlite_nutrient_ids_are_fixed_and_16_bytes` | Baseline nutrient ids deterministic across two fresh DBs, distinct, 16-byte BLOBs; re-running baseline is not expected (migration once) but ids stable. |

### D. Postgres migration move and continuity

| Test / check | Proves |
|---|---|
| `test_moved_files_byte_identical` (`tests/test_migration_layout.py`) | Every `backend/migrations/postgres/*.sql` has no content change vs `git show HEAD:<old path>` / expected checksums; only `git mv`; no duplicate `.sql` left at `backend/migrations/*.sql`. Expected version list unchanged (including `20261216000000` and `20261217000000`). |
| `test_all_references_updated` | `rg`/test scans `backend`, `justfile`, `nix`, `tools`, `docs`: no stale `migrations/` path without `postgres/` or `sqlite/`; `sqlx::migrate!()` in `backend/tests/suites/migration2_guard.rs` resolves under `engine-postgres`; `#[sqlx::test(migrations = false)]` unaffected; `seed_fake_year.py::run_migrations` passes `--source .../postgres`; `checks/phase0_acceptance.py` expected migration glob updated; `nix/backend.nix` ships both `postgres/` and `sqlite/` trees under `share/calco/migrations` (or chosen layout) and builds. |
| `sqlx migrate info` continuity (manual/recipe, read-only) | On existing `calco_validation` and dev `calco` (read-only command only): `sqlx migrate info --source backend/migrations/postgres --database-url ...` shows all applied, zero pending, no checksum mismatch. Existing DBs must not re-run or fail with VersionMismatch/ChecksumMismatch. Do not run `migrate run` against prod/dev; test only `info` or a restored copy. |
| `test_backend_migration2_guard_still_passes` | Run existing PG integration test after move (`cd backend && cargo test --test all migration2_guard`), plus `just validation-build` smoke (migrations apply to fresh validation DB via moved path). |

### E. Mutation sanity (do before declaring done)

- Delete a column / table / index / FK / CHECK from a copied baseline → parity fails.
- Change an FK action or partial-index predicate → fails.
- Remove `STRICT` from a table → parity fails and wrong-type inserts succeed (behavioral test catches).
- Break `json_valid` / date GLOB / id length / timestamp>0 check → behavioral test fails.
- Change a seeded nutrient's unit or omit `ADDED_SUGAR_G` → seed parity fails.
- Point `sqlx::migrate!` or `nix/backend.nix` glob at the wrong dir → build/migration test fails.

## Adversarial hazards to cover in review

- **GLOB case sensitivity:** `GLOB` is case-sensitive (unlike `LIKE`); `NOT GLOB '*[^0-9a-f]*'` must reject uppercase; also GLOB has no regex anchoring — anchor via `length=64` + char class, not `*` alone. SQLite `length()` on TEXT counts characters (ASCII here), on BLOB counts bytes.
- **NULL semantics:** SQLite CHECK passes on NULL result; use `IS NULL OR ...` / `IS NOT NULL` carefully, and `IS` vs `=` for NULL comparisons (e.g. expiry/fields checks). `x IS NULL OR x > 0` matches PG.
- **REAL/INTEGER affinity in STRICT:** `STRICT` rejects TEXT in REAL, but INTEGER column accepts 1.0? (STRICT converts integer-safe REAL to INTEGER); avoid tests/schema relying on PG numeric typmod; `NUMERIC(28,12)` scale rounding is gone (REAL).
- **`::INT` translation:** `(a IS NOT NULL)::INT + ... = 1` must become equivalent boolean/`CASE` expression; SQLite booleans are 0/1; verify both-null/both-set cases.
- **CHECK translation drift:** `btrim`→`trim` (SQLite trim only strips spaces by default, not tabs/newlines — consider explicit `trim(x, char(9)||char(10)||char(13)||' ')` if PG btrim semantics matter), `char_length`→`length`, `cardinality`/`<@` replaced by child-table/empty-slot rules.
- **Partial index predicates:** `WHERE role = 'admin'` and `WHERE idempotency_key IS NOT NULL`; SQLite unique conflict targets need the predicate repeat (Phase 3), test behavior now.
- **sqlx checksum breakage:** any byte edit (including newline/whitespace) to moved PG files causes checksum mismatch on existing DBs; verify via `sqlx migrate info`, not just tests. `--ignore-missing` in `migrate-backend` hides removed files, not changed checksums.
- **Nix packaging:** `cp -r backend/migrations` preserves nested dirs; stale glob or filter could omit `sqlite/` or old path; check `nix build .#backend` or eval.
- **Allowlist rot:** allowlist must key exact object + reason, no regex/prefix swallowing; mutation tests guard it.
