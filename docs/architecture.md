# Architecture

## System Overview

CalCo is a monorepo with a Rust API, Elm web frontend, SwiftUI native client, PostgreSQL database, and Python import tooling.

```text
Elm frontend-web, SwiftUI frontend-ios
  -> HTTP JSON under /api
Rust axum backend
  -> sqlx
PostgreSQL

importers/data-sources/
  -> import API
importers/personal-data/
  -> user-facing APIs (foods, logs, meals)
```

Database migrations live in `backend/migrations/postgres/` (SQLite baseline in `backend/migrations/sqlite/`) and are applied explicitly with `sqlx-cli`.

## Product Boundaries

CalCo is a simple food tracker:

- Track foods and meals for a selected day.
- Compare daily intake against saved calorie and macro goals.
- Preserve historical logs with nutrient snapshots.
- Keep account recovery simple through an admin identity.
- Run catalog imports from CLI scripts.

Out of current product scope:

- Trend dashboards and charts.
- Browser-based import administration.
- Offline writes or service-worker behavior.

## DDD Shape

The backend uses pragmatic DDD boundaries without heavy ceremony.

Dependency direction:

```text
api/http -> app -> domain
infra/db -> domain ports
```

The domain layer owns business concepts, invariants, and repository ports. It
does not own HTTP or JSON DTOs. Infrastructure implements the ports, and the
app layer composes domain operations into use cases without issuing SQL
directly. The shared domain error enums currently carry `sqlx::Error` variants
as a pragmatic adapter leak; new domain behavior should not deepen that
coupling.

Repository ports remain storage-shaped.

## Bounded Contexts

Five bounded contexts: `auth`, `catalog`, `journal`, `import`, and `assistant`. Each
lives under its own top-level backend module. `auth`, `catalog`, `import`, and `assistant`
nest the four layers (`domain`, `app`, `infra`, `api`) directly. `journal` is
organized feature-first (see below): one folder per sub-context, each nesting the
four layers inside.

Dependency direction between contexts:

```text
import -> catalog
assistant -> catalog (read-only catalog vocabulary)
journal -> catalog, auth
```

`auth` depends on nothing. `catalog` depends on nothing. `journal` depends on `catalog` and on `auth` only at the API edge (its HTTP handlers use the `ReadUser` and `WriteUser` extractors), never in domain or app. `import` depends on `catalog`. `assistant` depends on `catalog` for read-only vocabulary. Contexts integrate at the seams, not through shared domain logic — this is the invariant that keeps the top level clean.

`mcp` is not a bounded context. `backend/src/mcp/` is transport only: the
`McpServer` type and tool-list filtering, `McpConfig`, the bearer gate and
`McpUser` scope helpers, the Streamable HTTP mount, and shared tool-error
helpers. It owns no domain rules, repositories, or business state. The tools
themselves live next to the REST adapters of each bounded context —
`catalog/api/mcp.rs` and `journal/food_log/api/mcp.rs`, exactly like
`api/http.rs` — and there is no `McpModule` and no separate MCP read/write
port traits. Tool handlers reach the existing context modules through
`FromRef<AppState>` (`CatalogModule`, `FoodLogModule`), the same way REST
handlers do. Write safety therefore comes from per-tool scope checks
(`write_user` in the MCP auth helpers), and `tools/list` visibility for
`read` keys is derived from each tool's `read_only_hint` annotation.

### Auth

Auth separates login identity from application user ownership:

- `Identity`: username, password hash, role, status, and a rotating security
  stamp.
- `UserProfile`: application user identity; food data uses `user_profiles.id`.
- `Session`: server-managed browser session with hashed token storage.
- `ApiKey`: personal bearer credential bound to an identity and a snapshot of
  its security stamp. Stored in `api_keys` with a SHA-256 token hash and display
  hint only; the raw token is returned once at creation.

Admin identities are for account recovery and import operations. They do not
own food logs, custom foods, or meals, and they cannot create or use personal
API keys.

Personal API keys authenticate as the owning normal user and resolve to the same
`UserProfile` as that user's browser session. See [api-access.md](api-access.md).

### Catalog And Journal

`catalog` owns `Product` (with `ProductNutrient` and `ProductServing` child
values). Imported and custom foods share this model via `source`, `source_id`,
`visibility`, and `user_id`; all are globally visible to authenticated users,
and custom-food writes are creator-only. Custom foods store nutrition per
100 g, may define ordered serving conversions, and may carry an optional
default portion used only as a logging-form prefill. The catalog domain is also the shared
kernel: `calculation.rs` (`Quantity`, `CalculatedNutrition`,
`NutritionCalculator`: `amount = amount_per_100g * grams / 100`) and `units.rs`
(`UnitConverter`, data-driven from `units.canonical_grams`; non-mass units need
product- or meal-specific serving definitions). Errors are `CatalogError`; the
composition root is `catalog/module.rs` (`CatalogModule`).

`journal` is organized feature-first, one folder per sub-context, each nesting
the four layers. Errors are `JournalError`; the composition root is
`journal/module.rs` (`JournalModule`).

- `meal`: `Meal` is creator-owned for writes and globally visible.
  `MealComponent` values are edited through the aggregate and are product-only
  (no recursive meals). Nutrition is calculated from current components.
- `food_log`: `FoodLog` is user-owned and records date, meal slot, logged item
  (`Product` or `Meal`), quantity, notes, and nutrient snapshots.
- `goals`: `GoalTarget` stores calorie and macro targets effective from a local
  date; diary views resolve the latest target for any day, falling back to
  defaults.
- `guidance`: derived per-day nutrient guidance over food-log data.
- `diary_prefs`: `DiaryPrefs` stores enabled meal slots (at least one).

Dependency direction:

```text
catalog                       (kernel, no deps)
meal      -> catalog
food_log  -> catalog, meal
guidance  -> food_log
goals, diary_prefs            (islands)
```

Cross-sub-context edges are use-case-shaped application ports:
`CatalogReadPort` resolves shared, active catalog products; `MealReadPort`
resolves a shared meal for logging after applying meal policy; and
`FoodLogQueryPort` returns actor-scoped log data for derived views such as
guidance. Concrete PostgreSQL repositories are constructed only in the
composition roots and injected into their owning services; an HTTP API or
downstream sub-context never receives another aggregate's repository.

`ExternalProductCatalog` is the catalog's outbound port for live barcode
misses, implemented by `OpenFoodFactsClient`. The catalog always checks
PostgreSQL first; a usable OFF match is persisted as a globally visible `OFF`
product before it is returned.

The key data-integrity invariant is historical stability: `FoodLog` stores
calculated nutrient snapshots at log time. Summaries aggregate snapshots, not
current product data.

### Import

Imports are an anti-corruption/staging layer around external food datasets.

`ImportJob` owns staged products, nutrients, servings, and row-level errors. Staged rows become catalog data only when an import is committed. Imports translate at the seam (their own `ImportError`, their own DTOs) and are intentionally operated from CLI scripts in `tools/importers/data-sources`, not from browser UI.

### Assistant

The assistant is a review-before-write custom-food drafting context. It receives
a bounded conversation and optional sanitized food photos, supplies the model
with a bounded read-only nutrition vocabulary, and returns either one
clarification question or a complete food draft. It never persists catalog
data; the user must review and submit a draft through the existing custom-food
API.

Provider credentials are loaded once at startup only when AI is enabled.
`AssistantAuth` from configuration becomes the LLM adapter's `ProviderAuth`.
Requests are authenticated, size-bounded, rate-limited per user, and protected
by a process-wide concurrency limit. Telemetry contains only user ID, latency,
outcome, and provider token counts when present. Prompt and response content,
provider configuration, credentials, and credential paths are excluded.

Image-capable providers accept bounded JPEG, PNG, and WebP multipart uploads.
The backend validates file signatures and decoded dimensions, strips metadata
by re-encoding, and sends images only with the latest user turn. The user must
still review and explicitly submit the resulting draft before any catalog write
occurs.

Barcode lookup is local catalog first, then Open Food Facts (persisted on a
match), then an offer to create a custom food or ad-hoc log. Photographing a
nutrition table to draft a food is planned. See
[backend.md](backend.md#catalog) for the OFF mapping rules.

## Transaction And Consistency Decisions

- Product create/update replaces nutrients and servings atomically.
- Food log create/update writes the log and nutrient snapshots together.
- Meal create/update replaces components atomically.
- Goal target save upserts the current local day's version for a user.
- Import commit is a batch database transaction that upserts products, nutrients, and servings.
- A successful live OFF barcode miss is persisted before the response is
  returned. Concurrent first scans can still race on the external source key;
  this is an accepted homelab-scale tradeoff until an atomic create-or-load is
  needed.
- Summary reads aggregate `food_log_nutrients`, never live catalog nutrients.
- Food-log writes are transactional. Food-log reads load headers and nutrient
  snapshots separately, so a concurrent update could theoretically produce a
  mixed read. This is an accepted tradeoff for the current homelab scale.
- API-key `last_used_at` is refreshed best-effort and application-throttled to
  roughly once per 60 seconds. A failed metadata write does not fail
  authentication, and the value can remain stale. Concurrent requests may both
  refresh the timestamp.
- Browser-session `last_seen_at` is refreshed best-effort at roughly 60-second
  intervals. Failed updates are ignored, and a stale heartbeat cannot clear a
  concurrent logout's revocation.
- The 10-active-key cap is a best-effort application-level limit, not a
  database-enforced invariant. Concurrent creates can leave an account with more
  than 10 active keys, and the overage persists until a key is revoked or
  expires. This is an accepted homelab-scale tradeoff.

## API Surface

All app routes are mounted under `/api`.

Normal user-data routes accept either the browser session cookie or a personal
API key through `Authorization: Bearer`. Key-management routes
(`/auth/api-keys`), the assistant, and admin/import routes require a browser
session cookie. Admin and import routes also require an admin session. `/mcp`
accepts only a personal API key on every request; it never falls back to a
browser session cookie.

Major route groups:

- `/auth/*`
- `/auth/api-keys` (browser session only)
- `/admin/users/*`
- `/foods/*`
- `/nutrients`
- `/units`
- `/logs`
- `/nutrition/*`
- `/goal`
- `/diary-preferences`
- `/meals`
- `/imports`
- `/ai/food-assistant/status`
- `/ai/custom-food/draft`
- `/mcp` (Streamable HTTP MCP; API-key bearer only, no session cookie)

See [backend.md](backend.md) for route details.
