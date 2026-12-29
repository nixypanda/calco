# Backend

Layers, repositories, naming, SQLite rules, identity, API keys and the error
envelope are the [family backend conventions](../../co-design/backend.md).
Contexts and consistency decisions are in [architecture.md](architecture.md).
This document has CalCo's routes and rules.

```text
backend/src/
  lib.rs       # AppState, build_app_state, build_router
  config/      # env/TOML loading
  auth/        # domain.rs, app/, infra/{argon2_credentials.rs, db/}, api/, module.rs
  catalog/     # domain/ (kernel + search_ranking), app.rs,
               # infra/{open_food_facts.rs, db/}, api/{http,mcp,shared}.rs
  journal/     # api/http.rs, plus meal/, food_log/, goals/, guidance/, diary_prefs/
  import/      # domain.rs, app.rs, infra/db.rs, api/http.rs
  assistant/   # domain.rs, app/, api/,
               # infra/{admission,catalog,diary,fact_extractor,images,tavily}.rs, infra/llm/
  mcp/         # transport only
```

## CalCo's rules

- **Validation errors are `400`**, with code and message only.
- **Entered amounts are limited** in `catalog/domain/limits.rs`, whatever
  the unit. Older rows and external catalog data may break the limits: they must
  still load, and an edit may resend a stored amount unchanged.
- `Amount`'s operators panic out of range. Use the `checked_*` methods on
  anything from a request, an import or the database. A meal whose nutrition
  overflows has none, and day totals stop at the maximum.
- Aggregates: `Identity`, `UserProfile`, `Session`, `ApiKey`, `Product`,
  `FoodLog`, `Meal`, `GoalTarget`, `DiaryPrefs`, `ImportJob`. Their children
  (nutrients, servings, snapshots, components, staged rows) change only through
  the parent, so they get no routes of their own.
- Editing a food or importing new catalog data never rewrites old logs.
- Repeat logging is a fetch plus a batch create: `GET /logs/latest-slots`
  returns each slot's latest earlier day, leaving out slots with nothing in the
  lookback window, and `POST /logs/batch` writes the copies as new logs with
  fresh snapshots. There is no repeat-one-item endpoint.
- Nutrient arrays follow `catalog/domain/nutrient_order.rs`, which the guidance
  list must match (a test enforces it). Any ordering by a timestamp breaks ties
  by `id`, so results are stable.
- The import repository doesn't follow the repository rules. Don't copy it.
- Not built: exports (`POST /exports`, `GET /exports/{id}`,
  `GET /exports/{id}/download`). Out of scope: OAuth, OIDC and Tailscale auth.

## Personal API Keys

The model and extractors are [shared](../../co-design/backend.md#identity-and-api-keys);
user-facing docs are in [api-access.md](api-access.md). Tokens start with
`calco_pat_`. The assistant, imports, admin and key management take no keys.

Create fields:

- `name`: trimmed, 1–64 characters with visible text. Control and invisible
  formatting characters are rejected; ZWNJ/ZWJ are allowed inside text.
- `scope`: `read` (default) or `read_write`.
- `expires_in_days`: 1–3650. Omitted means never; the web's 90 days is a UI
  default.

The list returns unrevoked keys that match the current security stamp, newest
first, expired ones included.

| Status | Code | When |
| --- | --- | --- |
| `401` | `invalid_api_key` | Bearer token is malformed, missing a matching key, expired, revoked, or invalidated by a security-stamp change. |
| `403` | `insufficient_scope` | Valid key scope does not permit the route. |
| `404` | `api_key_not_found` | Key-management route referenced a key that is absent or owned by another identity. |
| `409` | `api_key_limit_reached` | The identity has at least 10 active keys according to the best-effort application check. |
| `400` | `invalid_api_key_name` | Name is empty, whitespace-only/invisible-only, longer than 64 characters, or contains a forbidden control/invisible formatting character. |
| `400` | `invalid_api_key_scope` | Scope is not `read` or `read_write`. |
| `400` | `invalid_api_key_expiry` | `expires_in_days` is outside 1 to 3650. |

## MCP Transport

`/api/mcp` mounts the in-process `rmcp` Streamable HTTP service inside the
existing `/api` router (`backend/src/mcp/http.rs`, merged in
`build_router_from_state` in `lib.rs`). The transport is stateless: it uses
`NeverSessionManager`, disables legacy session mode, and enables JSON
responses, so no `Mcp-Session-Id` is issued and `tools/list`/`tools/call`
work without `initialize`. Only the exact `/api/mcp` path is mounted;
subpaths return `404` without MCP dispatch, and `GET`/`DELETE` return `405`.

A bearer-auth middleware runs before MCP dispatch on every matched request.
Exactly one `Authorization: Bearer <api key>` header is required; cookies
never authenticate this endpoint, and missing, malformed, duplicate,
invalid, expired, or revoked keys return `401 invalid_api_key` with
`WWW-Authenticate: Bearer`. Internal authentication failures return `500`.
Authentication goes through the same `ApiKeyService`, so the throttled
`last_used_at` refresh applies. The resolved profile ID and key scope are
passed to tool handlers as `McpUser` request extensions; a missing context
is a tool error, never a default user.

The tool list and per-tool arguments are documented in
[api-access.md](api-access.md#mcp-access). Catalog tools live in
`catalog/api/mcp.rs` and food-log tools in `journal/food_log/api/mcp.rs`. Tool
output reuses the shared REST response DTOs, custom-food tools share
`CreateCustomFoodRequest`/`custom_food_request_to_input`, and log tools build
the same `LogFoodInput`, `LogAdHocFoodInput`, and `UpdateFoodInput` values as
REST, so MCP and REST shapes stay in sync. Only the `{"deleted": true}` delete
result is MCP-local.

`tools/list` visibility is derived from each tool's `read_only_hint`
annotation: a `read` key sees only the nine read tools, a `read_write` key
sees all seventeen, and a tool without `read_only_hint = true` is hidden from
`read` keys. Write safety is enforced per tool inside the handler body:
`read_user` accepts either scope, while `write_user` (used by every write
tool) returns the tool error `read_write API key scope required` for a `read`
key. That is a tool error (`isError: true`) after dispatch, not HTTP `403`.
Because argument deserialization happens before the handler body, malformed
arguments surface a deserialize tool error instead of the scope text. No tool
schema accepts ownership arguments; foreign
`user_id`/`profile_id`/`owner_id` fields are ignored, and every operation
acts on the key owner's profile.

`create_log` calls the same `FoodLogService` path as REST `POST /logs`,
including the legacy `idempotency_key`; a mismatched reuse becomes the tool
error `idempotency_key was already used with a different request`. Custom-food
tools call the REST service paths, so creator-only rules and catalog removal on
delete are identical. `create_logs_batch` enforces the REST 1 to 50 item bound.

`update_log` uses the `Patch<T>` type: an omitted field is `Unchanged`, JSON
`null` is `Clear`, and a value is `Set`. `Patch<T>` has a custom
`Deserialize` because serde cannot distinguish an omitted field from an
explicit `null` in `Option<Option<T>>`; its `JsonSchema` mirrors `Option<T>`,
so `meal_slot`, `device_timezone`, and `notes` appear nullable in the tool
schema. `log_date`, `item`, and `quantity` are plain `Option<T>` values and
can only be set, not cleared. The mapping builds `UpdateFoodInput` exactly
like the REST `PUT /logs/{id}` handler, including its optional
`expected_updated_at`. `get_latest_slots.lookback_days` is
validated by the service to 1 through 90 and defaults to 30.

Tool failures are MCP tool errors, not the REST error envelope or JSON-RPC
errors: validation and conflict messages pass through, missing or foreign
resources collapse to `food not found` (catalog) or `resource not found`
(journal), and unexpected internal errors are logged server-side while the
caller receives `internal service error`. Dates must be strict
`YYYY-MM-DD`. Protocol errors (unknown method/tool, malformed envelopes)
remain JSON-RPC errors from the transport.

Clients must POST JSON with `Content-Type: application/json` and an `Accept`
header containing both `application/json` and `text/event-stream`
(`406` for other `Accept` values, `415` for other content types). The
request body is capped at
64 KiB (65,536 bytes). The outer CORS layer additionally allows the MCP
request headers (`mcp-protocol-version`, `mcp-session-id`, `mcp-method`,
`mcp-name`, `last-event-id`) alongside `Authorization`.

Host and Origin validation are enforced by the MCP transport, separately
from the CORS layer. Allowed `Host` authorities come from
`MCP_ALLOWED_HOSTS` (see [deployment.md](deployment.md)); a present `Origin`
must be listed in `CORS_ALLOWED_ORIGINS`, while a request without an
`Origin` header passes. Disallowed hosts and origins return `403`.

## HTTP Routes

Under `/api`. Unless noted, reads use `ReadUser` and writes `WriteUser`.

### Health

```text
GET /health
GET /version
```

### Auth

```text
GET  /auth/bootstrap/status
POST /auth/bootstrap/admin
POST /auth/login
GET  /auth/session
POST /auth/logout
```

Personal API key management (browser session only):

```text
GET    /auth/api-keys
POST   /auth/api-keys
DELETE /auth/api-keys/{id}
```

Admin user management:

```text
GET  /admin/users
POST /admin/users
GET  /admin/users/{id}
POST /admin/users/{id}/reset-password
POST /admin/users/{id}/disable
POST /admin/users/{id}/enable
```

Disabling the admin returns `409 cannot_disable_admin`. Creating a user with an
unusable username returns `400 invalid_username`; it must not be a `401`, which
clients read as an expired session.

A login for an unknown username still does one password check, so timing doesn't
show which usernames exist. For the same reason, a disabled account is only
reported as disabled after a correct password.

Planned:

```text
POST /me/change-password
```

### Catalog

```text
GET    /foods/search?q=
GET    /foods/categories
GET    /foods/barcode/{barcode}
GET    /foods/{id}
GET    /foods/custom
POST   /foods/custom
PUT    /foods/custom/{id}
DELETE /foods/custom/{id}
GET    /nutrients
GET    /units
```

Food detail includes nutrients and servings. `source_url` is the web page a custom food's numbers came from: optional, `http(s)` only, and cleared when a `PUT` leaves it out. A custom food's `barcode` works the same way: 4 to 24 digits, or cleared when left out. A barcode lookup can save an Open Food Facts product even with a `read` key.

`PUT /foods/custom/{id}` takes an optional `expected_updated_at`, the exact
`updated_at` string of the version the change was made from. If the food has
changed since, it returns `409 conflict` and changes nothing.

`GET /foods/barcode/{barcode}` trims the path value and uses local-first lookup.
The caller's own food comes first, the last updated one if several share the
barcode, then the catalog. Another user's custom food is never returned. The 12-
and 13-digit forms of a code are the same barcode.
Locally cached values are returned without an external request. Only an
uncached barcode is validated as 4 to 24 ASCII digits and sent to the Open Food
Facts v3 product API. The response has the same top-level food-detail fields as
`GET /foods/{id}`, plus lookup metadata. Abbreviated example:

```json
{
  "id": "product-uuid",
  "source": "OFF",
  "name": "Example food",
  "nutrients": [],
  "servings": [],
  "allowed_units": [],
  "lookup": {
    "origin": "open_food_facts",
    "note": "Food was not found locally and was imported from Open Food Facts."
  }
}
```

`lookup.origin` is `local` or `open_food_facts`; `lookup.note` is `null` for a
local match. An OFF match is stored as a globally visible `OFF` product using
the returned code as source ID and barcode. The adapter imports the name,
optional brand, up to 30 normalized categories, supported per-100 g nutrients,
and a gram-based `serving` conversion when one can be parsed. Nutrient amounts
are converted into the units of CalCo's nutrient catalog; unsupported units and
invalid or negative values are skipped.

Barcode-specific failures use the normal error envelope:

- `400 validation`: an uncached barcode is not 4 to 24 digits.
- `404 not_found`: neither the local catalog nor OFF contains the barcode.
- `502 external_invalid_response`: OFF returned malformed or unusable data,
  or a product with a different code.
- `503 external_unavailable`: the OFF request timed out or returned another
  unsuccessful status.

### Logs And Summaries

```text
POST   /logs
POST   /logs/ad-hoc
POST   /logs/batch
POST   /logs/last-used
GET    /logs/recent-items?from_date=&to_date=&meal_slot=
GET    /logs/latest-slots?before=&lookback_days=
GET    /logs/{id}
GET    /logs?log_date=YYYY-MM-DD
PUT    /logs/{id}
DELETE /logs/{id}
GET    /logs/summary?from_date=YYYY-MM-DD&to_date=YYYY-MM-DD
```

For one day, pass the same `from_date` and `to_date`. `POST /logs/last-used` is a read (`ReadUser`), because it only returns prefill data.

`GET /logs/recent-items` dedups logs to one entry per item and orders both the
items and each item's `top_quantities` by time-decayed usage frequency. Log age
is measured against the requested `to_date`, not today, so browsing a past day
returns the ordering that applied then. `quantity` stays the item's most
recently logged quantity, which `POST /logs/last-used` relies on for prefill.

`POST /logs` accepts:

```text
item.type = product
item.type = meal
```

Dates must be `YYYY-MM-DD` with a year from 0000 to 9999.

`PUT /logs/{id}` recalculates the saved nutrition only when the item or quantity
changes. Editing the notes, slot or date keeps the snapshot, even if the food was
since edited or deleted. It takes the same optional `expected_updated_at` as
custom foods. Two overlapping edits can't both succeed, even without it: the
later write returns `409 conflict`.

#### Legacy Single-Log Idempotency

CalCo has no replay protection for log creation
([decision](decisions/2026-11-20-no-replay-protection.md)). Don't add operation
journals or request fingerprints to new write paths.

`POST /logs` keeps an optional `idempotency_key` (1 to 128 characters, not
blank, no control characters) for compatibility. It is scoped to the user
profile and never returned. The same key and input returns `200` with the
existing log; a different input returns `409 conflict`; deleting the log frees
the key. `food_logs.idempotency_key` and `request_fingerprint` (SHA-256 of the
validated create input) are written atomically with the log, and a partial
unique index on `(user_id, idempotency_key)` resolves concurrent retries.
`POST /logs/ad-hoc` and `POST /logs/batch` are not retry-safe; a batch item
carrying `idempotency_key` (even `null`) is a validation error.

### Nutrition Details

```text
GET /nutrition/details?date=YYYY-MM-DD
```

Returns per-nutrient known amounts, reference guidance, item counts, coverage,
and status for the requested day.

### Meals

```text
POST   /meals
GET    /meals
GET    /meals/{id}
PUT    /meals/{id}
DELETE /meals/{id}
GET    /meals/{id}/nutrients?amount=&unit=
```

Components are changed only through the meal.

`PUT /meals/{id}` leaves out what doesn't change; `null` clears `notes` or
`total_quantity`. The total must be a positive amount in a known unit. The
version check works as it does for logs.

### Item Search

```text
GET /log-items/search?q=&scope=all&limit=25&offset=0
```

Combined food and meal search for the Search page. `scope` is `all`, `history`,
`my_foods` or `my_meals` (default `all`); `q` accepts the same text and
`category:` / `-category:` tokens as food search. `limit` is clamped to 1..=50
(default 25) and `offset` must be non-negative. Results stop at offset 200 and
`next_offset` is returned while more rows remain. History scope adds `last_used`
to each row.

### Goals

```text
GET /goal?date=YYYY-MM-DD
PUT /goal
```

`GET /goal` resolves the targets effective on the requested local date.

`PUT /goal` saves the current day's target values using:

```text
local_date
device_timezone
calorie_target
protein_target_g
carbs_target_g
fat_target_g
```

The backend validates that `local_date` matches today's date in `device_timezone` and that calories equal `protein*4 + carbs*4 + fat*9`. The service reads the current time from an injected `shared::clock::Clock` (`SystemClock` in production), once per save.

The last save wins: it also deletes the user's later-dated goals. Those exist only
when an earlier save was made further east, and would otherwise come back the
next day.

### Diary Preferences

```text
GET /diary-preferences
PUT /diary-preferences
```

The update replaces the authenticated user's enabled meal slots. At least one
known slot must remain enabled.

### Imports

Admin session only:

```text
POST /imports
POST /imports/{id}/foods
POST /imports/{id}/nutrients
POST /imports/{id}/servings
POST /imports/{id}/commit
GET  /imports/{id}
GET  /imports/{id}/errors
```

### Assistant

Browser session only:

```text
GET  /ai/status
POST /ai/chat
```

`GET /ai/status` returns `enabled` and `supports_images` from the configured
provider. Chat has a per-user rate limit and a global in-flight limit, which
return `429` with `Retry-After`. Disabled AI returns `503`, and provider failures
are mapped to opaque `502` responses.

`POST /ai/chat` runs one chat turn and saves nothing. The client keeps the
conversation, the photos and the card, and sends them each time as
`multipart/form-data`: one JSON field called `request`, then a `photos` file for
every photo in the chat, oldest first.

| `request` field | Meaning |
| --- | --- |
| `conversation_id` | random UUID, the same for every turn of a conversation |
| `turns` | at most 20 `{ role, text, photos, barcode }` turns, the last from the user |
| `today`, `local_time` | the user's date and optional `HH:MM` time |
| `country` | optional, from a fixed list of ISO codes; web search favours local pages |
| `card` | the unsaved card on screen with the user's edits, if any |

A turn's `photos` is how many photos came with it, and `barcode` is a scanned
number. A user turn needs text, a photo or a barcode. Up to 8 JPEG, PNG or WebP
photos fit in a chat, each up to 15 MiB and 50 megapixels, 40 MiB together. They
are downscaled to a 1,600-pixel edge and re-encoded to remove metadata. Bad photos
return `400` with a `photo_*`, `photos_not_supported` or `too_many_photos` code,
and an oversized body returns `413 payload_too_large`.

The response has a `message`, a `card` and `web_searches`, the exact texts sent
to the search provider. A null `card` leaves the one on screen alone; any other
value replaces it. A card has up to 10 `foods` and 20 `logs`:

- A food has an `id`, a `draft` with every field of a custom food, `assumptions`
  to show the user, and a `source` whose `kind` is `web`, `photo`, `user`,
  `estimate`, `saved` or `copy`. Send `source` back unchanged. `changed_codes`
  lists nutrients that no longer come from the source; add a code when the user
  edits its value.
- A food with `edits` changes a saved custom food. `edits.before` is that food as
  the chat read it. If it changes elsewhere, the next turn moves the card's edits
  onto the new version. Foods the user doesn't own can only be copied.
- A log has an `id`, `assumptions` and the fields of `POST /api/logs` or
  `POST /api/logs/ad-hoc`, with every nutrient total for the portion. Its
  `item.type` is `product`, `meal`, `new_food` or `one_off`.

A `web` source has the page's own `matched_name`, its `source_url`, the quotes
that back each number, and `warnings`:

| Warning | Meaning |
| --- | --- |
| `name_differs` | the page's product name lacks a word from the request |
| `ambiguous_column` | a quoted row has several numbers and no usable header |
| `energy_mismatch` | the calories don't fit the protein, carbs and fat |
| `converted_from_serving` | the page only had per-serving values |
| `basis_assumed` | the page never says what its amounts are per; they are taken as per 100 g because no single serving would hold that much |
| `sources_disagree` | pages differ by more than 15% in calories, protein, carbs or fat |
| `found_by_barcode` | found from a barcode, so the page names the product |

Matches that other pages back up are preferred, then those with fewer warnings.
A search sends only the food's name and brand, or its barcode, and `country`.

The model sends only the fields it changes, and the server merges them, so it
can't drop a nutrient it didn't mention. Each row was checked the way saving it
would check it. Clients save foods first, with the source's `source_url`: new ones
through `POST /api/foods/custom`, edits through `PUT` with `edits.updated_at` as
`expected_updated_at`. Then they swap each `new_food` item for the saved product.
`one_off` rows go to `POST /api/logs/ad-hoc`. A turn is limited to 8 model steps,
3 web searches and 150 seconds, so clients should wait longer than that. It
returns `504` with `chat_timed_out` or `502` with `chat_incomplete` when it runs
out.

### MCP

```text
POST /mcp
```

API key only. See [MCP Transport](#mcp-transport).

## Database

`backend/migrations/0001_baseline.sql` is the baseline; later files follow it.

Important tables:

- Auth: `identities`, `user_profiles`, `sessions`, `api_keys`,
  `auth_audit_events`
- Catalog: `products`, `product_nutrients`, `product_servings`, `nutrients`, `units`
- Logs: `food_logs`, `food_log_nutrients`
- Meals: `meals`, `meal_components`
- Goals: `goal_target_versions`
- Diary preferences: `diary_preferences`
- Imports: `imports`, `staging_products`, `staging_product_nutrients`, `staging_product_servings`, `import_errors`

### Search

Catalog search fetches storage-filtered candidate rows (scope and category
filters) from the repository. Matching and ranking are pure Rust in
`catalog/domain/search_ranking.rs`.

History search doesn't query journal tables: `CatalogService` uses the catalog's `ProductLogHistory` port for per-product recency and then loads
only those product ids through `ProductRepo::list_search_candidates_by_ids`.
The journal implements the port in `journal/food_log/infra/product_history.rs`,
and `lib.rs` wires them. Shared batch helpers (nutrient-id resolution, chunked
inserts) live in `crate::db` (`backend/src/db/batch.rs`), and the required-macro
and summary nutrient code sets are named constants in
`catalog/domain/nutrient_codes.rs`.

Product search orders by tier: barcode exact → barcode prefix → name prefix →
name substring → brand prefix → brand substring → fuzzy, then similarity, then
normalized name, then product ID. `History` orders by recency first. Category
suggestions fetch counts and rank prefix → substring → fuzzy → count →
similarity → name.

Fuzzy matching uses trigram-containment similarity from `rust-fuzzy-search`
(`rust_fuzzy_search::fuzzy_compare`) with `DEFAULT_FUZZY_THRESHOLD = 0.50`.
Text is trimmed, whitespace-collapsed, and lowercased before comparison; the
crate returns `f32` scores, bounded in `0.0..=1.0` by `Similarity`. The score is
asymmetric: `fuzzy_compare(query, candidate)` measures how many of the query's
trigram occurrences appear in the candidate, so query stays the first argument.
Product name/brand/term fuzzy gates are inclusive (`>=`); category suggestion
fuzzy gates are exclusive (`>`), so exactly 0.5 passes the product gate
(`chese` vs `Chase`) but not the category gate.

The threshold was calibrated against a 30-case comparison, not the full
production catalog. The crate is pinned to `=0.1.1`; upgrades change the scores
and require recalibration. For example, `milk almond` vs `Almond Milk` scores
about 0.83 and matches, while `coke` vs `Cookies` scores 0.4 and does not.

Search text is literal: `%` and `_` have no wildcard meaning, and `%` in
`100% Juice` is classified as substring and bypasses the fuzzy gate (its
similarity is still computed for tie-breaking). Text and barcodes are trimmed
and case-folded before matching. An empty query returns catalog results with
barcode-prefix matches first, while `History` keeps recency ordering.
Tie-breaking uses Rust string ordering rather than the database collation.
