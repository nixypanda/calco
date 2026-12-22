# Backend

## Overview

The backend is a Rust service built with axum and sqlx. The code is organized
by bounded context first. `auth`, `import`, and `assistant` nest their layers
directly; `journal` is feature-first, with one folder per sub-context, each
nesting its own layers:

```text
backend/src/
  lib.rs              # AppState, build_app_state, build_router
  config/             # env/TOML configuration loading
  auth/               # domain.rs, app/, infra/{argon2_credentials.rs, db/}, api/, module.rs
  catalog/            # error.rs, module.rs, domain/ (shared kernel + search_ranking),
                      # app.rs, infra/{open_food_facts.rs, db/}, api/{http,mcp,shared}.rs
  journal/            # error.rs, module.rs, api/http.rs, plus one folder per
                      # sub-context: meal/, food_log/ (api/mcp.rs), goals/,
                      # guidance/, diary_prefs/, each with domain/app/infra/api
  import/             # domain.rs, app.rs, infra/db.rs, api/http.rs, module.rs
  assistant/          # domain.rs, app/, infra/{admission,catalog,images,food_draft/,llm/},
                      # api/http.rs, composition.rs
  mcp/                # MCP transport only (not a bounded context):
                      # mod.rs, auth.rs, http.rs, tool.rs
```

Catalog's shared HTTP glue lives at `catalog/api/shared.rs`; journal's lives at
`journal/api/http.rs`. MCP tools live next to the REST adapters of each bounded
context; `backend/src/mcp/` is transport only. There is no `McpModule` and no
MCP read/write port traits: tool handlers obtain the context modules through
`FromRef<AppState>`, exactly like REST handlers.

### Repository Ports

Repositories are persistence and query ports, not business-action services. Domain and application code own business decisions and state transitions, then hand already-decided state to the repository.

Single-entity write flow:

```rust
let updated = entity.operation(...)?;
repo.update(&updated).await?;
```

Multi-entity write flow:

```rust
let updated = entities
    .into_iter()
    .map(|entity| entity.operation(...))
    .collect::<Vec<_>>();

repo.update_many(&updated).await?;
```

Allowed repository method families:

- `create(&Entity)` and `create_many(&[Entity])`
- `find_by_<criteria>(...) -> Option<Entity>`
- `list_by_<criteria>(...) -> Vec<Entity>`
- `list_all(...) -> Vec<Entity>`
- `update(&Entity)` and `update_many(&[Entity])`
- `delete(id)` and `delete_many(&[Id])`
- Read-only aggregate queries such as `exists_by_<criteria>`, `count_by_<criteria>`, or `sum_by_<criteria>` when they are storage-shaped.

Naming rules:

- Use `create`, not `save`; `save` is ambiguous between create, update, and upsert.
- Use `find_by_*`, not `get_by_*`, for optional single-row lookups.
- Use `list_by_*` for multi-row lookups.
- Avoid `get_by_*` in repositories unless a future repository intentionally returns `T` and maps absence to an error.

Allowed examples:

```rust
find_by_id(id)
find_by_username(username)
list_by_user(user_id)
list_by_filter(user_id, filter)
update(&entity)
update_many(&entities)
delete(id)
delete_many(&ids)
```

Disallowed examples:

```rust
update_last_seen(session_id, now)
revoke_all_for_identity(identity_id)
disable_user(user_id)
mark_complete(id)
```

If the method name says what happened in the business, it belongs in domain or application code. If the method name says how to persist or query already-decided state, it can belong in the repository.

The import repository is an explicit exception for now because imports are primarily an infrastructure and data-ingestion workflow. Do not use import repository patterns as precedent for normal domain repositories.

## API Design Notes

These notes capture endpoint choices surfaced during feature mapping.

### Consolidated Endpoints

- Food detail uses `GET /foods/{id}` and includes product nutrients and
  servings. Do not add separate public `GET /foods/{id}/nutrients` or
  `GET /foods/{id}/servings` endpoints unless partial loading becomes necessary.
- Barcode lookup uses `GET /foods/barcode/{barcode}`. It checks the actor-visible
  local catalog first and calls Open Food Facts only on a miss. A usable OFF
  result is persisted before the response is returned.
- Log history uses `GET /logs?log_date=YYYY-MM-DD` for a single-day view. Do not
  add a separate `GET /logs/day/{date}` endpoint.
- Nutrition summaries use
  `GET /logs/summary?from_date=YYYY-MM-DD&to_date=YYYY-MM-DD`. Use the same date
  for both parameters for daily totals. The response includes energy and macro
  totals per day.
- Goal targets use `GET /goal?date=YYYY-MM-DD` to resolve the effective targets
  for a selected day and `PUT /goal` to create or overwrite the current day's
  saved targets.
- Diary preferences use `GET /diary-preferences` and
  `PUT /diary-preferences` to read or replace a user's enabled meal slots.
- Meals use aggregate-shaped endpoints: `POST /meals`, `GET /meals`,
  `GET /meals/{id}`, `PUT /meals/{id}`, `DELETE /meals/{id}`, and
  `GET /meals/{id}/nutrients?amount=&unit=`.
- Food logs accept `item.type` values of `product` and `meal`.
- Import APIs are admin-only and include staging endpoints for foods, nutrients,
  and servings.

### Repeat Logging

- Repeat logging uses a fetch plus batch-create flow:
  `GET /logs/latest-slots` finds, for every meal slot at once, the latest prior
  date with one or more logs for the requested user, and `POST /logs/batch`
  creates copied logs for the target date and same slot.
- `GET /logs/latest-slots` returns `{ "slots": [...] }`. Meal slots with no
  logs inside the lookback window are absent from the array rather than present
  with an empty item list.
- `GET /logs/latest-slots` should use a bounded lookback window. The frontend
  currently requests 30 days.
- `POST /logs/batch` should construct new logs through the same application
  service path as single log creation, so copied logs recalculate nutrient
  snapshots as new logs.
- Do not implement a separate repeat-last-single-item endpoint unless the
  product workflow changes. Current repeat behavior copies the whole latest
  non-empty slot.

### Identified API Gaps

- Add export job APIs when async exports are implemented: `POST /exports`,
  `GET /exports/{id}`, and `GET /exports/{id}/download`.
- Use the username/password auth flow from this document; OAuth/OIDC/Tailscale
  auth is out of scope.

### Aggregate Roots

Current aggregate roots:

- `Identity`, `UserProfile`, `Session`, and `ApiKey` for auth.
- `Product` for catalog foods.
- `FoodLog` for logged entries and nutrient snapshots.
- `Meal` for reusable user-defined meals.
- `GoalTarget` for user calorie and macro targets effective from a local date.
- `DiaryPrefs` for a user's enabled diary meal slots.
- `ImportJob` for staging and committing external catalog data.

Owned child values:

- `ProductNutrient` and `ProductServing` belong to `Product`.
- `FoodLogNutrientSnapshot` belongs to `FoodLog`.
- `MealComponent` belongs to `Meal`.
- `EnabledMealSlots` belongs to `DiaryPrefs`.
- Staged product/nutrient/serving rows and import errors belong to `ImportJob`.

Child values are not exposed as independently mutable resources. They are changed through their parent aggregate.

### Value Objects

The domain uses narrow value types for identifiers, codes, names, units, meal slots, quantities, nutrient amounts, and source values. This makes invariants explicit near the domain layer and limits raw string/UUID handling to boundaries.

### Historical Snapshots

Food logs snapshot nutrients at log time. This is the central data-integrity rule.

Consequences:

- Editing a custom food does not rewrite old logs.
- Importing updated catalog data does not rewrite old logs.
- Summaries read `food_log_nutrients`, not `product_nutrients`.
- Admin correction APIs are not needed for historical stability.

### Auth Separation

`Identity` is for authentication. `UserProfile` is for application data ownership.

Normal food-tracking data is keyed by `user_profiles.id`, not `identities.id`.
Every identity, admin included, has a profile and satisfies the user extractors.
The single admin additionally manages accounts and imports, and cannot be
disabled: nobody else could re-enable it.

Personal API keys belong to an identity, store a snapshot of its security stamp,
and resolve to the same `UserProfile` as a browser session. Key authentication
is never an alternative path to admin or import authorization, even for a key
owned by the admin.

### Imports As Anti-Corruption Layer

External datasets are converted into a normalized staging format before they reach the catalog. The import module validates rows, records row-level errors, and commits staged rows into catalog tables.

CLI scripts are the operational interface for imports. Browser import UI is intentionally out of scope.

## Personal API Keys

Personal API keys let a signed-in user call normal user-data routes with
`Authorization: Bearer` instead of a browser session cookie. Keys belong to an
`Identity`, authorize as a normal user, and resolve to that identity's
`UserProfile`. Existing authorization and ownership checks remain the source of
truth.

See [api-access.md](api-access.md) for the user-facing workflow and examples.

### MCP Transport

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
is a tool error, never a default user. The MCP routes do not use the
`ReadUser`/`WriteUser` extractors.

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
like the REST `PUT /logs/{id}` handler. `get_latest_slots.lookback_days` is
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

### Token Model

- Token format is `calco_pat_` followed by 32 random bytes encoded as
  base64url without padding.
- Only the SHA-256 hex hash is stored in `api_keys.token_hash`. The unique
  constraint provides the lookup index.
- `api_keys.token_hint` stores the first 18 characters for display.
- The raw token is returned only from the create endpoint with
  `Cache-Control: no-store`. It is never stored, logged, or accepted in a URL.
- SHA-256 is used instead of a password hash because the token is
  machine-generated with 256 bits of entropy and is not user-chosen.

### Scopes And Extractors

| Extractor | Authentication | Key scope | Use |
| --- | --- | --- | --- |
| `SessionUser` | Browser session cookie only | Not applicable | API-key management and assistant routes |
| `ReadUser` | Bearer key or browser session | `read` or `read_write` for keys | Read routes |
| `WriteUser` | Bearer key or browser session | `read_write` for keys | Mutating user-data routes |
| `AuthAdmin` | Admin session cookie only | Not applicable | Admin and import routes |
| `RawSessionToken` | Session cookie only | Not applicable | Session and logout routes |
| MCP bearer gate | Bearer key only | `read` or `read_write`; write tools require `read_write` per tool | All `/mcp` transport requests |

`ReadUser` and `WriteUser` resolve authentication in this order:

1. If an `Authorization` header is present, require a valid `Bearer <token>`
   form. Authenticate through `ApiKeyService`, which returns `ApiKeyAuth` with
   the resolved identity, profile, and scope. Do not fall back to a cookie.
   Require an active identity and a profile. Enforce the scope shown above.
2. Otherwise, use the existing browser session path.

An invalid bearer key returns `401 invalid_api_key`. A valid key with
insufficient scope returns `403 insufficient_scope`. `SessionUser` always uses
the browser session path and ignores `Authorization`; API keys cannot
authenticate key-management or assistant routes. `AuthAdmin` remains cookie-only
and likewise ignores `Authorization`.

### Route Scope Mapping

Read routes use `ReadUser`:

- Catalog: `GET /foods/search`, `GET /foods/categories`,
  `GET /foods/barcode/{barcode}`, `GET /foods/{id}`, `GET /foods/custom`,
  `GET /nutrients`, `GET /nutrients/{code}`, `GET /units`.
- Logs: `POST /logs/last-used`; `GET /logs/recent-items`,
  `GET /logs/latest-slots`, `GET /logs/summary`, `GET /logs/{id}`,
  `GET /logs`.
- Nutrition details: `GET /nutrition/details`.
- Meals: `GET /meals`, `GET /meals/{id}`, `GET /meals/{id}/nutrients`.
- Item search: `GET /log-items/search`.
- Goals: `GET /goal`.
- Diary preferences: `GET /diary-preferences`.

Write routes use `WriteUser`:

- Catalog: `POST /foods/custom`, `PUT /foods/custom/{id}`,
  `DELETE /foods/custom/{id}`.
- Logs: `POST /logs`, `POST /logs/ad-hoc`, `POST /logs/batch`,
  `PUT /logs/{id}`, `DELETE /logs/{id}`.
- Meals: `POST /meals`, `PUT /meals/{id}`, `DELETE /meals/{id}`.
- Goals: `PUT /goal`.
- Diary preferences: `PUT /diary-preferences`.

`POST /logs/last-used` is read-scoped even though it uses POST because it only
returns prefill data. Assistant routes remain `SessionUser` in v1. Admin and
import routes remain `AuthAdmin`, so no API key can use them.

`/mcp` is a separate API-key-only boundary that does not use the
`ReadUser`/`WriteUser` extractors (see [MCP Transport](#mcp-transport)).

`GET /foods/barcode/{barcode}` can persist an Open Food Facts product on a cache
miss. This existing read-path side effect is allowed for `read` keys.

### Management Routes

All three routes use `SessionUser`:

```text
GET    /auth/api-keys
POST   /auth/api-keys
DELETE /auth/api-keys/{id}
```

Create request fields:

- `name`: trimmed, 1 to 64 characters of visible text. Control and invisible
  formatting characters (bidi controls, zero-width space, BOM, soft hyphen,
  line/paragraph separators) are rejected; ZWNJ/ZWJ are allowed inside text.
- `scope`: optional `read` or `read_write`; defaults to `read`.
- `expires_in_days`: optional integer from 1 to 3650. Omission means the key
  never expires; the API does not apply the web UI's 90-day default.

Responses:

- Create returns `201` with the created key metadata and the raw `token`, plus
  `Cache-Control: no-store`.
- List returns metadata only: id, name, token hint, scope, created time, last
  used time, and expiry time.
- Delete returns `204`. Revocation is idempotent.
- Token hashes are never exposed.

`ApiKeyService::list` returns non-revoked keys that match the identity's current
security stamp, newest first, including expired keys.

### Limits And Lifecycle

- Active means not revoked, not expired, and matching the identity's current
  security stamp. The 10-active-key cap is best-effort; see
  [architecture.md](architecture.md#transaction-and-consistency-decisions).
- Revocation sets `revoked_at` immediately; there is no rotation endpoint.
- Admin password resets and disabling an identity rotate the security stamp,
  invalidating all keys. Re-enabling does not restore them.
- `last_used_at` is refreshed best-effort, throttled to roughly once per 60 s.

### Persistence

The `api_keys` table stores:

- `id`, `identity_id` (referencing `identities`), and a snapshot of
  `identity_security_stamp`.
- `name`, `token_hash`, `token_hint`, and `scope`.
- `created_at`, `last_used_at`, `expires_at`, and `revoked_at`.

Constraints enforce a unique token hash, `scope IN ('read', 'read_write')`, a
name length from 1 to 64 characters, and `expires_at > created_at` when an expiry
is present. `identity_id` is indexed; `token_hash` relies on its unique
constraint. Raw tokens are never stored.

### Error Codes

| Status | Code | When |
| --- | --- | --- |
| `401` | `invalid_api_key` | Bearer token is malformed, missing a matching key, expired, revoked, or invalidated by a security-stamp change. |
| `403` | `insufficient_scope` | Valid key scope does not permit the route. |
| `404` | `api_key_not_found` | Key-management route referenced a key that is absent or owned by another identity. |
| `409` | `api_key_limit_reached` | The identity has at least 10 active keys according to the best-effort application check. |
| `400` | `invalid_api_key_name` | Name is empty, whitespace-only/invisible-only, longer than 64 characters, or contains a forbidden control/invisible formatting character. |
| `400` | `invalid_api_key_scope` | Scope is not `read` or `read_write`. |
| `400` | `invalid_api_key_expiry` | `expires_in_days` is outside 1 to 3650. |

Expired, revoked, and security-stamp-invalidated keys intentionally collapse to
the generic `401 invalid_api_key` response at the HTTP boundary. On
browser-session-only routes (key management, assistant, admin, and import), an
`Authorization` header is ignored; a bearer-only request fails with the session
rejection, normally `401 unauthorized`, not `invalid_api_key`.

### Security Behavior

- Key authentication requires an active identity and an existing profile.
  Missing profiles fail closed.
- Keys remain subject to normal ownership checks, so cross-user access fails.
- `AUTHORIZATION` is an allowed CORS header so trusted tools can send bearer
  tokens. `CORS_ALLOWED_ORIGINS` is a credential-minting trust boundary; see
  [deployment.md](deployment.md#secrets-file-format).
- Raw tokens are never logged or returned outside the create response.

## HTTP Routes

All routes are mounted under `/api`.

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

Disabling the admin returns `409 cannot_disable_admin`.

Planned:

```text
POST /me/change-password
```

Profile read/update endpoints are intentionally out of scope.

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
GET    /nutrients/{code}
GET    /units
```

Food detail includes product nutrients and servings. There are no separate public nutrient/serving detail endpoints. Catalog reads use `ReadUser`; custom-food writes use `WriteUser`.

`GET /foods/barcode/{barcode}` trims the path value and uses local-first lookup.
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
- `502 external_invalid_response`: OFF returned malformed or unusable data.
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

Use the same date for `from_date` and `to_date` for a single-day view. Log reads and
`POST /logs/last-used` use `ReadUser`; log mutations use `WriteUser`.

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

#### Legacy Single-Log Idempotency

CalCo deliberately does not provide replay or duplicate-submission protection
for food-log creation; see
[the no-replay-protection decision](decisions/2026-11-20-no-replay-protection.md).
Do not add operation journals, request fingerprints, or similar infrastructure
to new write paths.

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
and status for the requested day. It uses `ReadUser`.

### Meals

```text
POST   /meals
GET    /meals
GET    /meals/{id}
PUT    /meals/{id}
DELETE /meals/{id}
GET    /meals/{id}/nutrients?amount=&unit=
```

Meal requests are aggregate-shaped. There are no standalone meal-component
mutation routes. Meal reads use `ReadUser`; meal mutations use `WriteUser`.

### Item Search

```text
GET /log-items/search?q=&scope=all&limit=25&offset=0
```

Combined food and meal search for the Search page. `scope` is `all`, `history`,
`my_foods` or `my_meals` (default `all`); `q` accepts the same text and
`category:` / `-category:` tokens as food search. `limit` is clamped to 1..=50
(default 25) and `offset` must be non-negative. Results stop at offset 200 and
`next_offset` is returned while more rows remain. History scope adds `last_used`
to each row. The route uses `ReadUser`.

### Goals

```text
GET /goal?date=YYYY-MM-DD
PUT /goal
```

`GET /goal` resolves the target snapshot effective for the requested local date
and uses `ReadUser`. `PUT /goal` uses `WriteUser`.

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

### Diary Preferences

```text
GET /diary-preferences
PUT /diary-preferences
```

The update replaces the authenticated user's enabled meal slots. At least one
known slot must remain enabled. `GET` uses `ReadUser`; `PUT` uses `WriteUser`.

### Imports

Admin-only and cookie-only through `AuthAdmin`; API keys cannot use these
routes:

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

Authenticated user routes (browser session only through `SessionUser`; API keys
cannot use these routes in v1):

```text
GET  /ai/food-assistant/status
POST /ai/custom-food/draft
```

`GET /ai/food-assistant/status` returns whether drafting is enabled and reports
`supports_images` from the configured provider capability.

`POST /ai/custom-food/draft` accepts `multipart/form-data` with exactly one
non-file `conversation` field and, when `supports_images` is true, up to four
`photos` file fields. Its JSON value is `{ "turns": [...] }`, with a non-empty
array of at most 20 `{ role, text }` turns. Roles are `user` or `assistant`, and
each trimmed text value is limited to 4,000 characters. Photos may be JPEG, PNG,
or WebP; each is limited to 5 MiB, their combined raw and normalized size to
12 MiB, and decoded input to 12 megapixels. Accepted photos are downscaled to a
maximum 2,048-pixel edge, re-encoded to remove metadata, and attached to the
latest user turn. The aggregate multipart body is limited to 13 MiB. Unknown
or duplicate conversation fields and photos for a text-only provider are
rejected. The response is either
`needs_clarification` with an assistant message or `draft_ready` with a complete
reviewable custom-food draft and warnings.

The route does not create or update catalog data. Clients explicitly submit an
accepted draft through `POST /api/foods/custom`. Per-user throttling and the
global in-flight limit return `429` with `Retry-After`; disabled AI returns
`503`, and provider failures are mapped to opaque `502` responses.

### MCP

```text
POST /mcp
```

Bearer API key only. See [MCP Transport](#mcp-transport) and
[api-access.md](api-access.md#mcp-access).

## Database

Dev setup uses the SQLite file `data/calco.db`:

```bash
DATABASE_URL=sqlite://data/calco.db?mode=rwc just migrate-backend
```

Migrations live in `backend/migrations/sqlite/`. The baseline is
`backend/migrations/sqlite/0001_baseline.sql`, applied from the repository root
by `just migrate-backend` and recorded in `_sqlx_migrations`. `just db-reset`
recreates the dev file and `just db-shell` opens it with session-local helper
views.

SQLite storage rules for agents and humans (see `../backend/AGENTS.md` for the
full rules): ids are 16-byte BLOBs (use `X'…'` literals or `just db-id`);
timestamps are integer microseconds since epoch (read with
`datetime(x/1e6,'unixepoch','subsec')`, filter with
`unixepoch('2026-12-01','subsec')*1000000`); single writer
(single-writer/no-network-await rule): never hold a write transaction across
an `await` on network I/O.

Important tables:

- Auth: `identities`, `user_profiles`, `sessions`, `api_keys`,
  `auth_audit_events`
- Catalog: `products`, `product_nutrients`, `product_servings`, `nutrients`, `units`
- Logs: `food_logs`, `food_log_nutrients`
- Meals: `meals`, `meal_components`
- Goals: `goal_target_versions`
- Diary preferences: `diary_preferences`
- Imports: `imports`, `staging_products`, `staging_product_nutrients`, `staging_product_servings`, `import_errors`

Catalog search fetches storage-filtered candidate rows (scope and category
filters) from the repository. Matching and ranking are pure Rust in
`catalog/domain/search_ranking.rs`.

History search does not query journal tables. `CatalogService` depends on the
catalog-owned `ProductLogHistory` port for per-product recency and then loads
only those product ids through `ProductRepo::list_search_candidates_by_ids`.
The journal implements the port in `journal/food_log/infra/product_history.rs`,
and `lib.rs` wires the two contexts together (the composition root is the only
place that knows both). Shared batch helpers (nutrient-id resolution, chunked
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

### Query construction

Prefer SeaQuery for repository CRUD, upserts, ordering, dynamic predicates, and
`IN`-list binds. Keep SQL explicit where a builder would obscure bulk, locking,
or import semantics. Bind all data values, and use `AssertSqlSafe`
only for builder-generated SQL. Keep raw SQL in migrations and test fixtures
where it is clearer; do not rewrite applied, checksummed migrations.

## Database Naming Conventions

Database adapter names should keep persistence-specific concepts visible without leaking them into app or domain layers.

Type suffixes:

- `*Repo`: domain repository port trait.
- `Sqlite*Repo`: public SQLite repository adapter implementing a `*Repo` port.
- `*Row`: private `sqlx::FromRow` query result type.

Function naming rules:

- Keep pure row-to-domain conversions as free functions, not repository methods.
- Use `{row_type}_row_to_{domain_type}` for row-to-domain conversion helpers, for example `product_row_to_product`.
- Use context-owned names when the row type is context-specific, for example `import_error_row_to_record`.
- Keep repository `impl` blocks focused on repository behavior, SQL execution, transactions, and data-loading helpers.
- Keep insert/update helpers outside repository `impl` blocks when they are shared by multiple repository methods or only need a transaction.

Statement constructors:
- Every private SQL builder that returns a sea-query `*Statement` must end in `_statement`. Do not use `_query`, `_sql`, or an unsuffixed name.
- Use entity-first naming: `{entity}_{operation}[_{qualifier}...]_statement`. The entity is the primary row/domain concept, including child tables such as `product_nutrient` or `meal_component`.
- Mirror repository port vocabulary for port-shaped operations: `create`, `find_by_{criteria}`, `list_all`, `list_by_{criteria}`, `update`, `delete`, `delete_by_{criteria}`, `upsert`, `exists_by_{criteria}`, `count_by_{criteria}`, and `sum_by_{criteria}`.
- For builders that are not direct port operations, use only `load`, `join`, `search`, `soft_delete`, `resolve`, or `insert_{variant}` / `delete_{child}`.
- Use `by_{criteria}` for predicates, `_and_` to join predicates, and `by_{target}_ids` or `for_{target}` for collection inputs.
- Child-table builders name the child entity, not the parent.

## Error Shape

HTTP errors use:

```json
{
  "error": {
    "code": "string",
    "message": "string"
  }
}
```

## HTTP Naming Conventions

HTTP boundary names should keep application and domain concepts first, with the HTTP-layer role expressed by the suffix.

Type suffixes:

- `*Request`: top-level JSON request body.
- `*Query`: URL query extractor.
- `*Response`: top-level JSON response body.
- `*Dto`: nested or reusable transport object.
- `*MetaDto`: nested transport metadata object, such as `BarcodeLookupMetaDto`.
- `*ItemDto`: element inside a list response.
- `*RowDto`: import staging row payload.
- `*Params` / `*RangeParams`: internal parsed handler data, not public API DTOs.

Function naming rules:

- Put the source domain/application concept first.
- Put the HTTP artifact or mapping target last.
- Use `*_request_to_input` for request-body to application-input conversion.
- Use `*_query_to_criteria` or `*_query_to_params` for query conversion.
- Use `*_to_response` for top-level response conversion.
- Use `*_to_list_response` for list response conversion.
- Use `*_to_dto` for nested DTO conversion.
- Use `*_dto_to_input` or `*_dto_to_{domain}` for DTO-to-application/domain conversion.
- Keep error mappings context-owned with `*_error_to_response`, `*_error_to_status_*`, or `*_error_to_message`.
- Keep handler and route names axum-oriented with `*_handler` and `*_routes`.

## Tests

Unit tests are inline in domain and app modules with mocked repositories;
integration suites in `backend/tests/suites/` drive the real router against a
per-test SQLite database. See [testing.md](testing.md).
