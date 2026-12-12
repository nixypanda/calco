# Backend

## Overview

The backend is a Rust service built with axum and sqlx. The code is organized
by bounded context first. `auth`, `import`, and `assistant` nest their layers
directly; `journal` is feature-first, with one folder per sub-context, each
nesting its own layers:

```text
backend/src/
  lib.rs                 # AppState, build_app_state, build_router
  auth/
    domain.rs
    app/
      api_key.rs
      oauth.rs
      ...
    infra/
      mod.rs
      argon2_credentials.rs
      client_metadata.rs   # CIMD fetcher (reqwest)
      pg/
        mod.rs
        api_key_repo.rs
        oauth_code_repo.rs
        ...
    api/
      mod.rs
      http.rs
      oauth.rs              # discovery, /oauth/authorize, /oauth/token
    module.rs
  import/
    domain.rs
    app.rs
    infra/
      mod.rs
      pg.rs
    api/
      mod.rs
      http.rs
    module.rs
  assistant/
    domain.rs
    app/
      mod.rs
      food_draft.rs
    infra/
      mod.rs
      admission.rs
      catalog.rs
      images.rs
      food_draft/
      llm/
    api/
      mod.rs
      http.rs
    composition.rs
  catalog/
    error.rs             # CatalogError
    api/
      mod.rs
      http.rs
      mcp.rs              # MCP tools: search_foods, get_food
      shared.rs           # shared HTTP helpers
    module.rs            # CatalogModule composition root
    domain/
      mod.rs
      calculation.rs     # Quantity, CalculatedNutrition, NutritionCalculator
      units.rs           # UnitConverter
      search_ranking.rs
    app.rs
    infra/
      mod.rs
      open_food_facts.rs
      pg/
        mod.rs
        iden.rs
        nutrient_repo.rs
        unit_repo.rs
        product/
          mod.rs         # PgProductRepo
          statements.rs
          rows.rs
          children.rs
          tests.rs
        shared.rs        # resolve_nutrient_ids, insert_chunked
  journal/
    error.rs             # JournalError
    api/
      mod.rs
      http.rs            # IntoResponse for JournalError
    module.rs            # JournalModule composition root
    meal/
      domain.rs
      app.rs
      infra/
        mod.rs
        pg.rs
      api/
        mod.rs
        http.rs
    food_log/
      domain.rs
      app/
        mod.rs
        history.rs
        services.rs
        test_support.rs
      infra/
        mod.rs
        pg.rs
      api/
        mod.rs
        dto.rs
        http.rs
        mcp.rs            # MCP tools: summary/list/create/delete log
    goals/
      domain.rs
      app.rs
      infra/
        mod.rs
        pg.rs
      api/
        mod.rs
        http.rs
    guidance/
      domain.rs
      app.rs
      infra/
        mod.rs
        static_guidance.rs
      api/
        mod.rs
        http.rs
    diary_prefs/
      domain.rs
      app.rs
      infra/
        mod.rs
        pg.rs
      api/
        mod.rs
        http.rs
  mcp/                     # MCP transport only (not a bounded context)
    mod.rs                 # McpServer, McpConfig, tools/list filtering
    auth.rs                # McpUser; read_user/write_user scope helpers
    http.rs                # Streamable HTTP mount at /api/mcp + bearer gate
    tool.rs                # shared tool-error and strict-date helpers

All current contexts use the single-file shape. Catalog's shared HTTP glue
lives at `catalog/api/shared.rs`; journal's HTTP glue lives at `journal/api/http.rs`.
MCP tools live next to the REST adapters of each bounded context
(`catalog/api/mcp.rs`, `journal/food_log/api/mcp.rs`, like `api/http.rs`);
`backend/src/mcp/` is transport only. There is no `McpModule` and no MCP
read/write port traits: tool handlers obtain the context modules through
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
- Use the username/password auth flow from this document; OAuth/OIDC login
  and Tailscale auth are out of scope. MCP OAuth sign-in (below) is not a
  login mechanism: it delegates to personal API keys.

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
Admin identities exist for account recovery and import operations and do not
satisfy normal user extractors.

Personal API keys belong to a normal user identity, store a snapshot of its
security stamp, and resolve to the same `UserProfile` as a browser session.
Admin identities cannot create or use them. Key authentication is never an
alternative path to admin or import authorization.

Browser-session `last_seen_at` is refreshed best-effort at roughly 60-second
intervals. Update failures are ignored, and a stale heartbeat cannot clear a
concurrent logout's revocation.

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
invalid, expired, or revoked keys return `401 invalid_api_key`. The
`WWW-Authenticate` challenge is plain `Bearer`, or
`Bearer resource_metadata="..."` pointing at the protected-resource
discovery document when MCP OAuth sign-in is enabled (see below). Internal
authentication failures return `500`.
Authentication goes through the same `ApiKeyService`, so the throttled
`last_used_at` refresh applies. The resolved profile ID and key scope are
passed to tool handlers as `McpUser` request extensions; a missing context
is a tool error, never a default user. The MCP routes do not use the
`ReadUser`/`WriteUser` extractors.

Six tools are exposed. Catalog (`catalog/api/mcp.rs`): `search_foods`
(`query` up to 256 characters, optional `scope` of `all`/`custom`/`history`)
and `get_food` (`food_id`). Food logs
(`journal/food_log/api/mcp.rs`): `get_daily_summary` (`from_date`, `to_date`),
`list_logs` (`log_date`), `create_log`, and `delete_log` (`log_id`, returns
`{"deleted": true}`). Tool output reuses the shared REST DTOs
(`SearchListResponse`, `ProductDetailResponse`, `LogListResponse`,
`LogSummaryResponse`, `LogResponse`), so MCP and REST shapes stay in sync.

`tools/list` visibility is derived from each tool's `read_only_hint`
annotation: a `read` key sees only the four read tools, a `read_write` key
sees all six, and a tool without `read_only_hint = true` is hidden from
`read` keys. Write safety is enforced per tool inside the handler body:
`read_user` accepts either scope, while `write_user` (used by `create_log`
and `delete_log`) returns the tool error `read_write API key scope required`
for a `read` key. That is a tool error (`isError: true`) after dispatch, not
HTTP `403`. Because argument deserialization happens before the handler
body, malformed arguments surface a deserialize tool error instead of the
scope text. No tool schema accepts ownership arguments; foreign
`user_id`/`profile_id`/`owner_id` fields are ignored, and every operation
acts on the key owner's profile.

`create_log` maps its arguments to `LogFoodInput` and calls
`FoodLogService::log_item_idempotent` — the same service path as REST
`POST /logs`, including the stored request fingerprint. Repeating the same
`idempotency_key` (1 to 128 characters) with the same request returns the
existing log; reusing the key with a different request is a tool error
(`idempotency_key was already used with a different request`) and writes
nothing. The MCP response is the plain `LogResponse`: it has no `replayed`
flag (REST signals replay via `200` versus `201`; MCP has no equivalent) and
never returns the key. The tool-error mapping turns a duplicate-key
repository error into `idempotency_key conflict; retry`. Deleting a log
frees its key, as on REST.
`create_log` is annotated `read_only_hint = false`,
`destructive_hint = false`; `delete_log` is annotated
`read_only_hint = false`, `destructive_hint = true`.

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

### MCP OAuth Sign-In

When `PUBLIC_BASE_URL` is set, an OAuth-capable MCP client can obtain an
ordinary personal API key through a browser sign-in instead of manual key
setup. The access token is a normal `calco_pat_...` key: no refresh tokens,
no JWTs, and no separate token store. When `PUBLIC_BASE_URL` is unset or
empty, OAuth is disabled: the discovery, authorize, and token routes return
`404`, and the MCP `401` challenge stays plain `Bearer`.

```text
client -> POST /api/mcp (no key)
  <- 401 WWW-Authenticate: Bearer resource_metadata="<discovery URL>"
client -> GET /.well-known/oauth-protected-resource/api/mcp
       -> GET /.well-known/oauth-authorization-server
client -> browser GET /api/oauth/authorize?response_type=code&...
  <- no session: 302 /login?return=<encoded authorize URL>
  <- session first, then client metadata validation;
     invalid client/redirect_uri: HTML 400, never a redirect
  <- 200 consent page (client name/ID, redirect URI, grant)
user   -> POST /api/oauth/authorize decision=approve|deny
  <- 303 redirect_uri?code=...&state=...&iss=...   (approve)
  <- 303 redirect_uri?error=access_denied&...     (deny)
client -> POST /api/oauth/token (code + PKCE verifier)
  <- 200 {"access_token": "calco_pat_...", "token_type": "Bearer",
          "scope": "read_write"|"read"}
```

Module layout (all inside `auth`; no new bounded context):

- `auth/domain.rs` (OAuth section from `// ---- OAuth ----`): code and
  client-metadata types, the `OAuthCodeRepo` and `ClientMetadataFetcher`
  ports, authorize/token error enums, and pure helpers
  (`validate_client_id_url`, `parse_client_metadata`,
  `redirect_uri_allowed`, PKCE checks).
- `auth/app/oauth.rs`: `OAuthService` — `validate_authorization`,
  `issue_code`, `exchange_code`, the validated-metadata cache, same-name
  key replacement, and replay revocation.
- `auth/infra/pg/oauth_code_repo.rs`: `PgOAuthCodeRepo`.
  `auth/infra/client_metadata.rs`: `HttpClientMetadataFetcher`.
- `auth/api/oauth.rs`: `oauth_routes` (`/oauth/authorize`, `/oauth/token`,
  merged under `/api`) and `well_known_routes` (the two discovery documents,
  merged at the router root, not under `/api`). `AuthModule` carries the
  service as `auth.oauth`.

Validation and security properties actually implemented:

- PKCE is S256 only. The challenge must be the 43-character base64url form
  and the verifier 43 to 128 characters; comparison is fixed-length
  xor-accumulate, not string equality.
- Authorization codes are 32 random bytes, stored only as their hex
  SHA-256, single-use, with a 120-second TTL. Consuming is one atomic
  update. Failures before the code lookup do not consume it; every failure
  after the lookup does (single attempt). Issuing a code opportunistically
  deletes rows expired more than 1 day ago.
- Replay detection is strict. A second presentation flags the code as
  replayed first; whichever side attaches the minted key then revokes it,
  so for every interleaving of the requests, a replay — including a
  concurrent one during minting — leaves no active key from that code;
  revoke and flag writes are retried, but if the database keeps failing
  the corresponding key may stay active until it is revoked in Settings.
- `redirect_uri` matching: loopback URIs must use the same host kind on
  both sides (`127.0.0.1`, `localhost`, and `[::1]` are not interchangeable),
  the port on the requested side is ignored (but must be valid if present),
  raw paths must be byte-identical, a `%` in the requested path is rejected,
  and the query must be empty. Non-loopback URIs must be exact-string
  https matches. Userinfo, fragments, and `@`/`%` in the authority are
  rejected on both sides.
- Client metadata (CIMD): `client_id` must be an https URL on an
  allowlisted host (`OAUTH_CLIENT_METADATA_HOSTS`), with a non-root path
  and port 443 or none. The fetcher is HTTPS-only, follows no redirects,
  times out after 3 seconds, caps the body at 16 KiB, requires HTTP 200
  with an `application/json` content type, and does not retry. The document
  must echo the exact `client_id`; `redirect_uris` holds 1 to 10 entries.
- Validated metadata documents are cached by exact `client_id` for
  5 minutes (at most 64 entries, errors are not cached), so the consent
  GET and the approval POST see the same document. The `redirect_uri`
  check still runs against the cached document on every request.
- Scope is a space-delimited list (RFC 6749 §3.3): absent mints
  `read_write`; a present list is split on single ASCII spaces, every token
  must be exactly `read` or `read_write`, and any `read_write` token mints
  `read_write` (otherwise `read`). Anything else — an empty string, an
  empty token (leading, trailing, or double space), or an unknown token —
  is an `invalid_scope` redirect error.
- The consent page is server-rendered HTML with a restrictive CSP
  (`default-src 'none'`, `frame-ancestors 'none'`), `X-Frame-Options:
  DENY`, `Referrer-Policy: same-origin`, and `Cache-Control: no-store`. The
  policy must not be `no-referrer`: browsers then send `Origin: null` on the
  consent form's POST, which the CSRF check correctly rejects.
  All dynamic text is escaped, and the page shows the client name, the
  full client ID, and the full redirect URI — the heading is derived from
  the client ID host, never from the document-controlled client name.
- The approval POST requires a session first, then CSRF checks: a present
  `Origin` must equal the issuer and a present `Sec-Fetch-Site` must be
  `same-origin` (duplicates of either are rejected). The session cookie is
  `SameSite=Lax`, so cross-site POSTs carry no cookie anyway. The POST
  re-runs full validation; hidden form fields are never trusted.
- GET authorize resolves the session before any metadata fetch, so
  unauthenticated requests trigger no outbound fetch. Admin and
  profile-less sessions get `403`, never a consent page.
- Minting revokes any usable key with the exact new name
  `OAuth: <client name>` before creating the replacement (no expiry), so
  re-connecting a client does not consume the 10-key allowance. A full key
  list maps to `temporarily_unavailable` (503) telling the user to revoke
  an unused key in Settings.

Known limitations / follow-ups:

- No rate limiting on the authorize or token endpoints.
- The client allowlist is by metadata-document host, not by exact client
  URL: any document on an allowed host can present itself as a client.
- No refresh tokens and no token expiry; OAuth keys never expire.
- Revocation is only through Settings > API keys (plus the automatic
  same-name replacement and replay revocation above).
- The same-name replacement rule can also replace a manually created key
  literally named `OAuth: <client>`.
- Replay of a code after the 1-day row cleanup is no longer detected: the
  row is gone, so the exchange fails but nothing is revoked.
- A crash between minting a key and attaching it to the code row can leave
  an orphan key: it was minted but never attached or returned, counts
  against the 10-key cap, and can be revoked in Settings; its token was
  never disclosed.
- Anyone who learns a consumed code can replay it to revoke its key before
  PKCE is checked — a denial of service forcing re-authorization, but they
  gain no token.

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
   Require a normal user role, an active identity, and a profile. Enforce the
   scope shown above.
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

`/mcp` is a separate API-key-only boundary: every HTTP request, including
`initialize` and `tools/list`, must carry a valid bearer key, and it does not
use the `ReadUser`/`WriteUser` extractors, so a browser session cookie never
authenticates it. Both scopes may call the read tools; `create_log` and
`delete_log` additionally require `read_write`, enforced per tool (see
[MCP Transport](#mcp-transport)).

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

- `name`: trimmed, 1 to 64 characters. Names must contain visible text and
  reject control and invisible formatting characters, including bidi controls,
  zero-width space, line/paragraph separators, BOM, and soft hyphen. ZWNJ and
  ZWJ are allowed inside normal text and emoji, but whitespace-only or
  invisible-only names are rejected.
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
security stamp, newest first. Expired keys are still returned; the web UI
displays their `expires_at` date but does not currently show a separate expired
badge.

### Limits And Lifecycle

- A user's 10-active-key cap is a best-effort application-level limit, not a
  database-enforced invariant. Concurrent creates can leave the account with
  more than 10 active keys, and the overage persists until a key is revoked or
  expires. Active means not revoked, not expired, and matching the current
  security stamp.
- Optional expiry is stored as `expires_at`. An expired key fails
  authentication.
- Revocation marks `revoked_at` immediately; there is no rotation endpoint.
  Create a replacement and revoke the old key.
- Admin password resets rotate the identity security stamp, invalidating all
  existing keys. Self-service password change is planned, not implemented.
- Disabling an identity rotates the security stamp and invalidates keys.
  Re-enabling does not restore old keys because the stamp is not reset back.
- `last_used_at` is refreshed best-effort and application-throttled to roughly
  once per 60 seconds. A failed metadata write is ignored and does not fail
  authentication, so the timestamp can remain stale. Concurrent requests may
  both refresh the timestamp. A heartbeat update does not clear a revocation.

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

- Key authentication requires a normal, active user identity and an existing
  profile. Admin identities and missing profiles fail closed.
- On `ReadUser`/`WriteUser` user-data routes, a malformed `Authorization` header
  is rejected and CalCo does not fall back to a cookie. Key-management,
  assistant, admin, and import routes ignore `Authorization` and use their
  session/cookie authentication.
- Keys remain subject to normal ownership checks, so cross-user access fails.
- API keys cannot manage keys, use admin or import routes, or use assistant
  routes.
- `AUTHORIZATION` is included in the allowed CORS headers. This permits trusted
  tools to send bearer tokens; it does not make embedded browser secrets safe.
- Raw tokens are never logged or returned outside the create response.

> **Warning:** `CORS_ALLOWED_ORIGINS` is a credential-minting trust boundary.
> When it is non-empty, the backend enables credentialed CORS for exactly those
> origins. Any listed origin can use a signed-in user's session cookie to call
> the cookie-authenticated key-management route and read the raw token from the
> create response. List only first-party origins you control; never add
> third-party or untrusted origins.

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

#### Idempotent Log Creation

CalCo deliberately does not provide automatic replay or duplicate-submission
protection for food-log creation. If a create is retried or submitted twice, a
duplicate food log is acceptable: the user can see it and delete it manually.
See the accepted no-replay-protection decision (2026-11-20).
Do not add durable operation journals, request fingerprints for new write paths,
tombstones, capability negotiation, or expected-account binding as a default
requirement for new write paths. Atomic writes, ownership, and ordinary
validation still apply.

The optional single-log `idempotency_key` support described below is pre-existing
behavior retained for compatibility. It is not a general replay-protection
contract, and `POST /logs/ad-hoc` and `POST /logs/batch` are not retry-safe.

Apply `20261115000001_food_log_idempotency.sql` before starting the updated
backend; it adds two nullable columns to `food_logs`. The NixOS deployment runs
migrations before the backend, while local development uses
`just migrate-backend`.
The migration also accepts an `idempotency_key` column from an earlier local
trial; those rows have no original-request fingerprint and return `409` if the
key is retried. Do not infer an original fingerprint from an edited log.

`POST /logs` accepts an optional `idempotency_key`. Omitting it, or sending
`null`, preserves the existing non-idempotent behavior. A supplied key must be 1
to 128 characters, must not be blank, and must not contain control characters.
Keys are scoped to the authenticated user profile and are never returned in log
responses.

- The first successful create returns `201 Created`.
- A retry with the same key and the same normalized create input returns
  `200 OK` with the existing log.
- Reusing the key with a different create input returns `409 conflict`.
- Deleting the log deletes its key, so a delayed retry with the same key and
  input can create a new log with `201 Created`.

`food_logs.idempotency_key` and `food_logs.request_fingerprint` store the
original key and a SHA-256 fingerprint of the validated create request: log
date, meal slot, normalized device timezone, item type and ID, normalized
quantity amount, exact quantity unit code, and notes. Notes and keys are
compared byte-for-byte rather than Unicode-normalized. The database constrains
the key to 1 to 128 characters and the fingerprint to 64 lowercase hex
characters.

The fingerprint does not store resolved catalog names or nutrient snapshots, so
later log edits and catalog changes do not change it. Updates preserve the
stored key and fingerprint. The key, fingerprint, food log, and nutrient
snapshots are written atomically by the existing `FoodLogRepo::create`
transaction. Reads of a food log and its nutrient snapshots use one
repeatable-read transaction, so a replay cannot combine a row from before an
update or delete with snapshots from after it.

Concurrent retries rely on the partial unique index on
`(user_id, idempotency_key)`. When a retry loses the insert race, it reads the
winning log and replays it or returns a conflict. `POST /logs/batch` does not
support idempotency keys; supplying one, including an explicit `null`, is a
validation error rather than a silently ignored field.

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

The backend validates that `local_date` matches today's date in `device_timezone` and that calories equal `protein*4 + carbs*4 + fat*9`.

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
POST /api/mcp
```

Stateless Streamable HTTP MCP endpoint (JSON responses, no sessions;
`GET`/`DELETE` return `405`). Bearer API key only — cookies never
authenticate — with `401 invalid_api_key` on missing or invalid keys. The
`WWW-Authenticate` challenge is plain `Bearer`, or carries
`resource_metadata` when MCP OAuth sign-in is enabled. Tools:
`search_foods`, `get_food`, `get_daily_summary`, and `list_logs` for either
key scope; `create_log` and `delete_log` additionally require `read_write`
and are hidden from `read` keys in `tools/list`. See
[MCP Transport](#mcp-transport) and [MCP OAuth Sign-In](#mcp-oauth-sign-in)
above and [api-access.md](api-access.md) for the user-facing contract.

When OAuth is enabled (`PUBLIC_BASE_URL` set), the following routes are
also served; discovery is at the router root, the rest under `/api`:

```text
GET  /.well-known/oauth-protected-resource
GET  /.well-known/oauth-protected-resource/api/mcp
GET  /.well-known/oauth-authorization-server
GET  /api/oauth/authorize
POST /api/oauth/authorize
POST /api/oauth/token
```

## Database

Migrations live in:

```text
backend/migrations
```

Run migrations explicitly with:

```bash
DATABASE_URL=postgres://calco:calco@localhost:5432/calco just migrate-backend
```

The abandoned durable-operation migrations
`20261119000000_food_log_create_operations.sql` and
`20261119000001_food_log_create_operations_log_count.sql` were removed after
confirming they had not been applied outside isolated tests. The pre-existing
`20261115000001_food_log_idempotency.sql` remains in place. Do not recreate the
operation-journal schema for this service.

Important tables:

- Auth: `identities`, `user_profiles`, `sessions`, `api_keys`,
  `oauth_authorization_codes`, `auth_audit_events`
- Catalog: `products`, `product_nutrients`, `product_servings`, `nutrients`, `units`
- Logs: `food_logs`, `food_log_nutrients`
- Meals: `meals`, `meal_components`
- Goals: `goal_target_versions`
- Diary preferences: `diary_preferences`
- Imports: `imports`, `staging_products`, `staging_product_nutrients`, `staging_product_servings`, `import_errors`

`food_logs` stores an optional idempotency key and request fingerprint directly
on the log. A partial unique index on `(user_id, idempotency_key)` enforces
per-profile key uniqueness for keyed logs, and deleting the log frees the key.

Catalog search fetches storage-filtered candidate rows (scope and category
filters) from the repository. Matching and ranking are pure Rust in
`nutrition/catalog/domain/search_ranking.rs`.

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
and require recalibration. At 0.50:

- Word-order matches work: `milk almond` vs `Almond Milk` scores about 0.8333,
  and `yoghurt` vs `Greek Yogurt` scores 0.5 (accepted by the inclusive product
  gate, rejected by the exclusive category gate).
- Short near-misses mostly reject: `coke` vs `Cookies` and `rice` vs `rce` score
  0.4, `granila` vs `Rani` 0.25, and `almnd` vs `Salmon` about 0.1667.
- Some old matches are lost: `vegtable` vs `other-vegetables` scores about
  0.4444 and `cheese` vs `chess` about 0.4286.
- Some new fuzzy matches appear: `chiken` vs `Chicken Breast` scores about
  0.7143 and `chiken` vs `Grilled Chicken Breast` about 0.5714.
- Category suggestions inherit the raw metric: `vegtable` vs `vegetables`
  scores about 0.6667 and matches, while `vegtable` vs `feta` scores 0.0.

Search text is literal: `%` and `_` have no wildcard meaning, and `%` in
`100% Juice` is classified as substring and bypasses the fuzzy gate (its
similarity is still computed for tie-breaking). Text and barcodes are trimmed
and case-folded before matching. An empty query returns catalog results with
barcode-prefix matches first, while `History` keeps recency ordering.
Tie-breaking uses Rust string ordering rather than the PostgreSQL database
collation.

### Query construction

Prefer SeaQuery for repository CRUD, upserts, ordering, dynamic predicates, and
array binds. Keep SQL explicit where a builder would obscure PostgreSQL bulk,
locking, or import semantics. Bind all data values, and use `AssertSqlSafe`
only for builder-generated SQL. Keep raw SQL in migrations and test fixtures
where it is clearer; do not rewrite applied, checksummed migrations.

## Database Naming Conventions

PostgreSQL adapter names should keep persistence-specific concepts visible without leaking them into app or domain layers.

Type suffixes:

- `*Repo`: domain repository port trait.
- `Pg*Repo`: public PostgreSQL repository adapter implementing a `*Repo` port.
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

Some older docs mention `details`; the current handlers generally return `code` and `message`.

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

Two kinds of backend tests:

- Unit tests are inline under `#[cfg(test)] mod tests` in domain and app modules, using mocked repositories.
- Integration tests in `backend/tests/` drive the real Axum router against an isolated Postgres provisioned per-test by `#[sqlx::test]`.

Run everything:

```bash
cd backend && cargo test
```

or:

```bash
just test-backend
```

See [testing.md](testing.md) for the integration test harness, coverage
workflow, and the keep/delete bar for unit tests. The MCP suites
(`mcp_lifecycle`, `mcp_write_lifecycle`, shared helpers in
`tests/common/mcp.rs`) run with:

```bash
cd backend && cargo test --test all mcp
```

The OAuth suites (`oauth_code_repo`, `oauth_smoke`, `oauth_authorize`,
`oauth_token`, shared helpers in `tests/common/oauth.rs`) run with:

```bash
cargo test --manifest-path backend/Cargo.toml --test all oauth
```
