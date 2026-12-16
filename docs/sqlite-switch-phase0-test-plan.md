# SQLite Switch Phase 0 Test Plan

**Scope:** validation dataset, frozen Postgres "before" oracle, and snapshot
diffing on current `main` (no engine changes). See
`docs/sqlite-switch-execution.md` Phase 0.

**Keep/delete bar:** every test below catches a plausible Phase 0/1/5/6
regression that matters to the Postgres→SQLite equivalence proof. Do not add
tests that only restate fixture literals or implementation constants.

## Test Seams and Layout

The tooling exposes these seams so the tests can run without a server or
database:

```text
tools/sqlite_switch/
  seed_fake_year.py       # build_plan(seed) -> deterministic request/SQL plan; execute
  canonical.py            # shared canonical rendering + table checksum
  api_snapshot.py         # capture + normalize; --diff mode
  tests/                  # pytest unit tests (no DB, no HTTP, no clock)
  checks/
    phase0_acceptance.py  # scripted integration acceptance checks
  pyproject.toml          # pytest dev dependency
```

- `build_plan(seed)` returns an ordered list of steps with `method`, `path`,
  ordered JSON body, auth role, and **logical** item references (for example
  `@product:custom-07`, not server-minted UUIDs). The execution layer resolves
  references from earlier responses. HTTP steps and SQL-only steps (backdating,
  audit events, `raw_payload` fixtures) are both represented in the plan.
- `canonical.py` is shared by the freeze manifest and the later migrator
  verification report: exact type-aware tagged full-row encoding (UUIDs
  lowercase hyphenated, timestamps RFC 3339 UTC, dates ISO, floats exact
  IEEE-754 bits via `float.hex`, ints/text/JSON with JSON object keys sorted and
  array order preserved). Table checksums hash all rows sorted by their full
  canonical encoding (row-order independent, not primary-key sorted), and the
  per-column `column_types` map is recorded in the manifest.
- Local-only artifacts (gitignored under `data/`):
  `data/validation/golden.dump`, `data/validation/manifest.json`,
  `data/validation/golden/`, plus `data/validation/credentials.json` (fixed
  passwords and API-key secrets produced by the seed; the dump stores only
  hashes, so snapshot runs need this file).

Run unit tests from `tools/sqlite_switch`:

```bash
cd tools/sqlite_switch
uv run pytest -q tests
```

Run integration checks from `tools/sqlite_switch` (script starts/restarts a
backend subprocess on `127.0.0.1:3101`, refuses port `3001`, and refuses any
write target whose database name is `calco`):

```bash
cd tools/sqlite_switch
uv run python checks/phase0_acceptance.py                 # all checks
uv run python checks/phase0_acceptance.py --only <name>   # one check
```

Environment defaults for acceptance:
`CALCO_VALIDATION_DB_URL=postgres://calco:calco@localhost:5432/calco_validation`,
`CALCO_DEV_DB_URL=postgres://calco:calco@localhost:5432/calco`,
backend `http://127.0.0.1:3101`, golden dir `data/validation/golden`, manifest
`data/validation/manifest.json`. Backend env:
`DATABASE_URL=<validation db>`, `APP_HOST=127.0.0.1`, `APP_PORT=3101`,
`SESSION_COOKIE_SECURE=false`,
`MCP_ALLOWED_HOSTS=127.0.0.1:3101,localhost:3101`.

## 1. Unit Tests (pytest)

All commands below are run from `tools/sqlite_switch` with `uv run`; the `Run`
column omits the repeated `uv run` prefix.

### 1.1 Generator plan determinism and coverage (`tests/test_seed_plan.py`)

| Test | Proves | Run |
| --- | --- | --- |
| `test_same_seed_produces_identical_plan` | Calling `build_plan(seed)` twice gives byte-identical canonical JSON of every step (method, path, ordered body, auth role, SQL steps), including all RNG choices. | `pytest -q tests/test_seed_plan.py::test_same_seed_produces_identical_plan` |
| `test_plan_ignores_ambient_clock_and_randomness` | With `datetime.now`/`utcnow`, `time.time`, `uuid.uuid4`, and global `random.*` monkeypatched to raise, `build_plan` still succeeds: determinism cannot depend on wall clock or unseeded randomness. Calendar dates are fixed to the validation window and server ids stay logical refs. | `pytest -q tests/test_seed_plan.py::test_plan_ignores_ambient_clock_and_randomness` |
| `test_different_seed_changes_plan` | A different seed changes at least one request/SQL payload. Guards against a seed argument that is accepted but ignored. | `pytest -q tests/test_seed_plan.py::test_different_seed_changes_plan` |
| `test_plan_covers_users_calendar_and_slots` | All HTTP log dates are within `2025-12-16..2026-12-15`; `alex` (heavy, ~12 logs/day, >=360 distinct dates, all five meal slots plus NULL slot, `Asia/Kolkata`), `sam` (sparse with >=14-day gaps, both `2026-03-08` and `2026-11-01`, `America/Los_Angeles`), one disabled user, admin bootstrap/users. | `pytest -q tests/test_seed_plan.py::test_plan_covers_users_calendar_and_slots` |
| `test_plan_covers_catalog_edge_cases` | ~60 custom products with categories/servings and nutrient amounts `0`, `1e-6`, `99999.123456`; unicode/emoji name; NULL brand; soft-deleted product; a meal created before that product is deleted; ~15 meals. Also asserts no HTTP step schedules an invalid `quantity`/`serving` `0` or a goal version that fails the macro formula. | `pytest -q tests/test_seed_plan.py::test_plan_covers_catalog_edge_cases` |
| `test_plan_covers_journal_auth_and_sql_fixtures` | Ad-hoc logs, notes, edited logs (`PUT`), idempotency-keyed log, 4–5 goal versions, diary prefs with a proper subset of slots; API keys active/revoked/expired; sessions active/revoked/expired; auth audit fixtures; two imports (staged-uncommitted with `staging_*` rows; committed with row errors plus two semantically equal, differently formatted `raw_payload` errors). | `pytest -q tests/test_seed_plan.py::test_plan_covers_journal_auth_and_sql_fixtures` |
| _(acceptance-layer backdating proof)_ | Backdating SQL behavior is verified against the seeded database instead of mirror-helper unit tests: unique `created_at` per table, strict `updated_at > created_at` for non-log tables, exact edited-log count, every non-expiry timestamp within window end + 1 day (un-backdated API `now()` values fall outside), `created_at` local date in `[log_date, log_date + 2]` with exact deterministic offset counts, goal `created_at` order matching `effective_from`, and session/API-key expiry coherence. | `checks/phase0_acceptance.py: created_at_uniqueness_and_timestamps, goal_versions_coherent, log_timezone_coherence, session_and_api_key_security_stamps` |

### 1.2 Canonical rendering and checksums (`tests/test_canonical.py`)

| Test | Proves | Run |
| --- | --- | --- |
| `test_canonical_amount_edges` | `-0.0 -> "0"`, `0.0 -> "0"`, `1e-6 -> "0.000001"`, `1e-7 -> "0"`, `1.5e-6 -> "0.000002"` (half-even), `1.2345625 -> "1.234562"` (half-even), `99999.123456 -> "99999.123456"`, `0.1+0.2 -> "0.3"`, `100.0 -> "100"`, large value renders without exponent; `NaN`/`±inf` raise. Matches the Rust `Amount::to_canonical_string` wire rule. | `pytest -q tests/test_canonical.py::test_canonical_amount_edges` |
| `test_canonical_timestamp_is_utc_rfc3339` | Offsets normalizes to UTC `YYYY-MM-DDTHH:MM:SS.ffffffZ`: `2026-03-08 09:30:05.123456+05:30 -> 2026-03-08T04:00:05.123456Z`; LA `-07:00` vs `-08:00` DST fold gives distinct instants; naive/invalid input raises instead of using local time. | `pytest -q tests/test_canonical.py::test_canonical_timestamp_is_utc_rfc3339` |
| `test_canonical_uuid` | Uppercase/raw-hex input canonicalizes to lowercase hyphenated `8-4-4-4-12`; malformed length/characters raise; NULL stays distinct from empty string. | `pytest -q tests/test_canonical.py::test_canonical_uuid` |
| `test_checksum_is_row_order_independent_and_content_sensitive` | Shuffling rows gives the same checksum; changing one value, null→empty string, adding a duplicate row, or altering a JSON array element changes it; JSON object key order is normalized while array order is preserved. Composite primary keys sort as a total order. | `pytest -q tests/test_canonical.py::test_checksum_is_row_order_independent_and_content_sensitive` |
| `test_canonical_row_encoding_has_no_delimiter_collisions` | Row encoding is unambiguous for values containing newlines, `|`, quotes and commas: two different row multisets cannot collide through delimiter injection. | `pytest -q tests/test_canonical.py::test_canonical_row_encoding_has_no_delimiter_collisions` |

### 1.3 Snapshot normalization and diff (`tests/test_api_snapshot.py`)

| Test | Proves | Run |
| --- | --- | --- |
| `test_normalizer_masks_only_listed_volatile_fields` | Only an explicitly allowlisted pointer for that request (for example `GET /auth/api-keys` → `items[*].last_used_at`) is replaced; ids, `created_at`, `expires_at`, `scope`, and unrelated keys stay byte-exact. The same key name in another response is not masked unless listed there. | `pytest -q tests/test_api_snapshot.py::test_normalizer_masks_only_listed_volatile_fields` |
| `test_normalizer_fails_loudly_on_unexpected_volatile_field` | An unlisted volatile-looking key (`token`, `*_hash`, `password*`, `secret`, `cookie`, `session*`, `last_seen_at`, `last_used_at`) raises naming the JSON path; a stale allowlist pointer that matches no field also raises. Never silently masks or drops unknown fields. | `pytest -q tests/test_api_snapshot.py::test_normalizer_fails_loudly_on_unexpected_volatile_field` |
| `test_diff_detects_value_and_type_changes` | Diff of two snapshot dirs reports nested value/type changes (for example amount `"12.5"` vs `"12.50"`, `null` vs missing, number vs string) with request id and JSON path, and exits nonzero; identical dirs exit zero. Object key order differences in input JSON do not count as diffs. | `pytest -q tests/test_api_snapshot.py::test_diff_detects_value_and_type_changes` |
| `test_diff_detects_array_order_change` | Swapping two elements in an ordered array (logs, search results, meal nutrients) is a diff. Arrays are never sorted before comparing, while object keys are normalized. | `pytest -q tests/test_api_snapshot.py::test_diff_detects_array_order_change` |
| `test_diff_detects_missing_and_extra_files` | A request file only in the old dir is reported missing; only in the new dir is reported extra; both fail the diff. One file per request keyed by stable request id. | `pytest -q tests/test_api_snapshot.py::test_diff_detects_missing_and_extra_files` |
| `test_masking_does_not_hide_real_changes` | Changing only a masked field diffs clean; changing the masked field and a sibling real field still fails on the sibling path. | `pytest -q tests/test_api_snapshot.py::test_masking_does_not_hide_real_changes` |

## 2. Integration Acceptance Checks

All checks run via `checks/phase0_acceptance.py`; the `Run` column gives the
`--only` argument (full form:
`cd tools/sqlite_switch && uv run python checks/phase0_acceptance.py --only <name>`).
The script never writes to `calco`; it snapshots row counts for every table in
`calco` before and after any invocation.

**Actual table count:** migration `20261217000000` and the live `calco` schema
define **24** application tables in `public` (plus `_sqlx_migrations`), not 26,
as of this plan. `schema_table_coverage` asserts the exact explicit 24-table
set below so any table added/removed later fails loudly rather than being
silently skipped: `identities`, `user_profiles`, `sessions`,
`auth_audit_events`, `nutrients`, `units`, `products`, `product_nutrients`,
`product_servings`, `food_logs`, `food_log_nutrients`, `meals`,
`meal_components`, `imports`, `staging_products`,
`staging_product_nutrients`, `staging_product_servings`, `import_errors`,
`goal_target_versions`, `diary_preferences`, `diary_preference_meal_slots`,
`api_keys`, `product_categories`, `staging_product_categories`.

| Check (`--only`) | Proves | Key assertions |
| --- | --- | --- |
| `dev_db_write_guard` | No Phase 0 tool can be pointed at the dev DB. | Invoking build/seed/`validation-load` with target URL `.../calco` exits nonzero before connecting/writing and names the forbidden DB; `calco` counts unchanged. |
| `dev_db_row_counts_unchanged` | Dev database `calco` is never written by Phase 0 work or an acceptance run. | Exact `count(*)` of every `public` table in `calco` (including `_sqlx_migrations`) equal before/after the acceptance invocation; check itself uses read-only SELECTs. |
| `schema_table_coverage` | Every real table is populated and catalog import is complete. | `public` tables excluding `_sqlx_migrations` equal the explicit 24-table set; every one of the 24 has `count(*) > 0` (no exceptions); `_sqlx_migrations` has all migration versions; public-source products (`user_id IS NULL`) > 9000 with `USDA`, `OFF`, `IFCT` present; `nutrients >= 26`, `units` = 12; `product_nutrients`, `product_servings`, `product_categories` all > 0; live counts equal `manifest.json` counts. |
| `seed_catalog_and_journal_coverage` | Every catalog/journal edge case actually exists after seed + backdate. | 55–65 `USER` custom products; product nutrients contain exact `0`, `1e-6`, `99999.123456`; non-ASCII/emoji product name; a `brand IS NULL` product; a soft-deleted product (`deleted_at IS NOT NULL`); a `meal_components` row whose `component_product_id` is soft-deleted; 12–18 meals; meal slots used include all five + NULL; ad-hoc logs exist; notes non-null somewhere; edited logs (`updated_at > created_at`); idempotency-keyed logs exist; diary prefs have non-empty proper subset of slots in `diary_preference_meal_slots`; 4–5 goal rows; volume floors: `food_logs >= 4000`, `food_log_nutrients >= 40000`. |
| `seed_auth_and_import_coverage` | Auth/import fixtures exist with the required edge shapes. | Identities include active `alex`, active `sam`, disabled user, admin; API keys include active (`revoked_at IS NULL` and not expired), revoked, expired; sessions include active, revoked, expired; `auth_audit_events > 0`; one `imports` row `status='pending'` with staging products/nutrients/servings/categories all > 0; one committed import with persisted counters and `import_errors >= 2`; for the committed import, two error rows have non-null `raw_payload` with equal values (`a.raw_payload = b.raw_payload`) inserted from differently formatted JSON literals. |
| `alex_date_and_slot_coverage` | Heavy-user coverage across a full year and every meal-slot shape. | `alex` has logs on >= 360 distinct `log_date`s, all in `2025-12-16..2026-12-15`; all five slots plus NULL present; `device_timezone='Asia/Kolkata'`; total `alex` logs >= 4000; per-day count is dense (>= 360 days with logs, max not absurd). |
| `sam_gaps_and_dst_coverage` | Sparse-user gaps and LA DST transitions are covered. | `sam` has logs on both `2026-03-08` and `2026-11-01` with `device_timezone='America/Los_Angeles'`; distinct `log_date` count is sparse and there is at least one consecutive-log-date gap >= 14 days inside the window; no sam log outside the window. |
| `log_timezone_coherence` | Backdating deliberately models realistic backfilled logs while keeping `log_date` as the user's calendar day rather than deriving it from UTC. | Policy: for every `food_logs` row, the local date of `created_at` in `device_timezone` (`UTC` when null) must be in `[log_date, log_date + 2 days]`: ~85% same day, 10% +1 day, and 5% +2 days (exact counts derived from the deterministic plan, not a loose ratio). Backfilled logs are realistic and exercise ordering by `created_at` versus `log_date`; `created_at` must remain unique. |
| `created_at_uniqueness_and_timestamps` | Backdating leaves deterministic ordering with no ties and coherent timestamp columns. | For every table with a `created_at` column (all 24-table subset that has one, including `nutrients`, platform/catalog rows and `import_errors`): `count(*) = count(DISTINCT created_at)`. Every table with both columns has `updated_at >= created_at`. Every timestamp is non-null where required, finite, and the backdated range spans the validation year (min near start, max near end; no timestamp outside year ± 1 day). Sessions: `expires_at > created_at`, `last_seen_at >= created_at`, `revoked_at IS NULL OR revoked_at >= created_at`; API keys: `expires_at IS NULL OR expires_at > created_at`. |
| `goal_versions_coherent` | Goal versions and backdating preserve API semantics. | 4–5 distinct `goal_target_versions` (unique `(user_id, effective_from)`), targets satisfy the macro formula at 6 dp; for each user, ordering by `effective_from` matches ordering by `created_at` (strictly increasing); `updated_at >= created_at`; a date before the earliest version returns default (verified via snapshot too). |
| `session_and_api_key_security_stamps` | Security-stamp columns are populated and rows reflect invalidation rather than placeholders. | No identity has nil `session_security_stamp`; no session has the `ffff...` placeholder; no API key has nil stamp; valid active session/API-key rows match their identity's current stamp; deliberately invalidated rows (revoked/expired/password-reset/disabled) exist and are distinguishable; active rows are not accidentally stamped stale. |
| `idempotency_fingerprints` | Idempotency constraint and fingerprint format survive the fixture. | Non-null `request_fingerprint` rows match `^[0-9a-f]{64}$` and have non-null `idempotency_key`; `idempotency_key` length 1–128; no duplicate `(user_id, idempotency_key)`; at least one seeded keyed log present; fingerprint computed from the stored log fields equals the stored value for one known seeded log (canonical JSON + SHA-256). |
| `foreign_key_integrity` | The restored fixture has no orphaned rows and no unvalidated FKs. | Every declared FK in `pg_constraint` (`contype='f'`) is validated and has zero violations via generated anti-join SQL; all CHECK constraints validated; `json_valid` equivalent for all jsonb columns; `food_log_nutrients`/`food_logs` item consistency (`exactly_one_item`, i.e. at most one of product/meal/ad-hoc) holds; `products_origin_consistent` holds. |
| `snapshot_request_list_coverage` | The golden snapshot covers the required surface and expectations. | Snapshot `index.json` includes per-user requests for search text/category/barcode, `/foods/{id}` (global, custom, soft-deleted 404), `/logs` on sample days including both LA DST dates and a zero-log day, `/logs/summary`, recent-items, latest-slots, last-used, `/goal` before/between/after versions, meals + nutrients (including deleted-product meal), `/nutrition/details`, admin import status/errors for both imports, MCP `tools/list` and read-only `tools/call` tools; expected 401/403/404 statuses are recorded explicitly, never 5xx; every response normalized with only the documented mask list. |
| `restore_snapshot_idempotence` | `validation-load` + snapshot is repeatable and matches the frozen before-oracle. | Two consecutive cycles: stop backend, `just validation-load`, start backend on `127.0.0.1:3101`, run `api_snapshot.py` to dir A then repeat to dir B; file lists and bytes are identical (`diff` exit 0), manifest row counts/checksums recomputed from restored DB equal `manifest.json`, and both snapshots equal `data/validation/golden/`. Also fails if `validation-load` restores over an existing DB without replacing it (duplicate/unique errors) or if snapshot silently records backend failures. |

## 3. Adversarial Cases the Implementation Is Likely to Miss

| Case | Why it breaks the oracle | Caught by |
| --- | --- | --- |
| Ordering ties | `/logs` day list, `/meals`, meal components and `import_errors` order by `created_at` with no id tie-break. Equal timestamps let PostgreSQL/SQLite return different order (and hide it in snapshots). | `created_at_uniqueness_and_timestamps`, `diff_detects_array_order_change` |
| `log_date` vs UTC `created_at` | `log_date` is the user's calendar day in `device_timezone`; deriving it from UTC breaks Kolkata late-night and LA DST-fold logs. Backdating `created_at` must keep the local date in `[log_date, log_date + 2 days]` (~85% same day; remainder are realistic backfilled logs that exercise ordering by `created_at` vs `log_date`), with exact counts checked against the deterministic plan. | `log_timezone_coherence`, `sam_gaps_and_dst_coverage`, `test_canonical_timestamp_is_utc_rfc3339` |
| Backdating only `created_at` | Edited logs, products, meals, goals, prefs and keys can get `updated_at < created_at`; API keys have `CHECK (expires_at > created_at)` and sessions must keep expiry/last-seen/revoked coherent; moving `created_at` without moving them can fail or create nonsense states. | `created_at_uniqueness_and_timestamps`, `goal_versions_coherent`, `log_timezone_coherence` |
| Goal `effective_from` vs `created_at` | `PUT /goal` only accepts today's local date, so multiple versions require SQL/backdated `effective_from`; random backdating can invert version chronology or produce invalid macro totals. | `goal_versions_coherent`, `test_plan_covers_journal_auth_and_sql_fixtures` |
| Sessions/API keys vs security stamps | Migration default stamps (`0000...`/`ffff...`) are not valid current stamps; password reset/disable rotates identity stamps and invalidates old sessions/keys. Backdating must not accidentally make invalid rows look valid. | `session_and_api_key_security_stamps`, `seed_auth_and_import_coverage` |
| Idempotency fingerprint format | `request_fingerprint` needs lowercase 64-hex SHA-256 of the canonical request JSON (shortest float spelling), not a UUID/placeholder; unique partial index is per user; deleting a log frees the key. | `idempotency_fingerprints`, `test_plan_covers_journal_auth_and_sql_fixtures` |
| Masking hiding real diffs | Masking timestamps/ids/whole responses globally, or normalizing arrays by sorting, hides real differences; missing a new volatile field makes snapshots flaky. Fail loudly on unknown volatile-looking keys and stale pointers; mask only exact pointers. | `test_normalizer_masks_only_listed_volatile_fields`, `test_normalizer_fails_loudly_on_unexpected_volatile_field`, `test_masking_does_not_hide_real_changes`, `test_diff_detects_array_order_change` |
| `raw_payload` JSON and imports | HTTP import staging sets `raw_payload=None`; `auth_audit_events` is not written by any HTTP route. Both need SQL fixture rows. PostgreSQL `jsonb` normalizes whitespace/key order at rest, so "differently formatted" literals become identical stored values — do not assert differing `::text` in Postgres; seed two rows from differently formatted equivalent literals, assert semantic equality, and rely on migrator re-serialization for SQLite canonical TEXT. | `seed_auth_and_import_coverage`, `seed_catalog_and_journal_coverage` |
| API-only impossible states | Expired keys/sessions, disabled users, multi-version goals, audit events and soft-delete-plus-meal reference ordering cannot all be produced by successful API calls in one run; use API where possible, SQL for clock/security/JSON fixture fields, and create meal before deleting its product (deleted products cannot be fetched/logged or meals edited against them). | `test_plan_covers_catalog_edge_cases`, `test_plan_covers_journal_auth_and_sql_fixtures`, `seed_auth_and_import_coverage` |
| Domain validation traps | Log quantity, product default quantity and serving grams must be `> 0`; nutrient per-100g is `>= 0`; goal calories must equal `4p+4c+9f` rounded at 6 dp; API key expiry 1–3650 days. A plan step that returns 400/409 aborts the seed and breaks reproducibility. | `test_plan_covers_catalog_edge_cases`, `test_plan_covers_journal_auth_and_sql_fixtures` |
| Stale catalog input | Repo-root `data/processed/merged.jsonl` uses old `category`/no `categories` fields; uploading it silently drops categories. Use the data-sources pipeline output (`categories`) or copy global rows from `calco`; categories must be non-empty. | `schema_table_coverage` |
| Snapshot auth/volatile writes | The dump stores only session/api-key hashes, so snapshot needs `credentials.json` and logs in (creating sessions). API-key auth may refresh `last_used_at`; mask only that field. MCP needs API-key Bearer (cookies rejected), exact `/api/mcp`, `Accept: application/json, text/event-stream`, and the non-default Host authority allowed. Do not snapshot an unknown barcode (would trigger an OFF write). | `snapshot_request_list_coverage`, `test_normalizer_masks_only_listed_volatile_fields`, `restore_snapshot_idempotence` |
| Restore while backend is live | `validation-load` must drop/recreate `calco_validation` and restore the dump; active backend connections prevent drop or leave stale caches; backend must restart between load and snapshot. Running it without replacing the DB fails on duplicate PKs. | `restore_snapshot_idempotence` |
| Table-count drift | The brief says 26 public tables, but the schema has 24 app tables plus `_sqlx_migrations`; a hardcoded wrong list would skip checks or invent tables. Assert the explicit actual set. | `schema_table_coverage` |
| Canonicalization gaps | SQLite vs PostgreSQL can differ in `numeric`/float text, timestamp offsets, UUID case, JSON key order and row order; render from parsed values with the shared canonical functions, sort only rows (never JSON arrays), and make row encoding delimiter-safe. | `test_canonical_amount_edges`, `test_canonical_timestamp_is_utc_rfc3339`, `test_canonical_uuid`, `test_checksum_is_row_order_independent_and_content_sensitive`, `test_canonical_row_encoding_has_no_delimiter_collisions` |
