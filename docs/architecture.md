# Architecture

```text
Elm frontend-web, SwiftUI frontend-ios (both on the Rust core in frontend-core/)
  -> HTTP JSON under /api
Rust axum backend
  -> sqlx
SQLite (single file)

tools/importers/data-sources/   -> import API
skills/import-myfitnesspal/     -> user APIs (foods, logs)
```

CalCo tracks foods and meals for a day, compares them with saved goals, and
keeps history stable. Trend dashboards, browser-run imports and offline writes
are out of scope.

Layers, repository rules, identity and API keys are the
[family backend conventions](../../co-design/backend.md).

## Bounded contexts

```text
auth       (no deps)
catalog    (no deps; the shared kernel)
journal    -> catalog; auth only through the HTTP extractors
import     -> catalog
assistant  -> catalog, journal (reads only)
```

Inside `journal`:

```text
meal      -> catalog
food_log  -> catalog, meal
guidance  -> food_log
goals, diary_prefs            (islands)
```

These edges are application ports: `CatalogReadPort` resolves active products,
`MealReadPort` resolves a meal for logging after meal policy, and
`FoodLogQueryPort` gives derived views actor-scoped logs.

**`catalog`** owns `Product`, with its nutrients and servings. Imported and
custom foods share the model. All are visible to every signed-in user; custom
foods can be changed only by their creator. Nutrition is per 100 g
(`calculation.rs`), and `units.rs` converts from `units.canonical_grams`;
non-mass units need a serving defined on the product or meal. A custom food's
default portion only prefills the log form. `ExternalProductCatalog` is the
port for barcode misses, implemented by `OpenFoodFactsClient`.

**`journal`**

- `meal`: visible to everyone, changed only by its creator. Components are
  products only, never meals. Nutrition comes from the current components.
- `food_log`: user-owned: date, slot, item, quantity, notes, nutrient snapshot.
- `goals`: calorie and macro targets, effective from a local date.
- `guidance`: per-day nutrient guidance, derived.
- `diary_prefs`: enabled meal slots, at least one.

**`import`** is an anti-corruption layer. An `ImportJob` holds staged rows and
row errors, and nothing reaches the catalog until it's committed. It's run by
the CLI in `tools/importers/data-sources`; see [imports.md](imports.md).

**`assistant`** proposes foods and logs in a chat and never saves them. The client
sends a bounded conversation, its photos and the unsaved card with every request,
and saves accepted rows through the normal API. Requests are authenticated,
size-bounded, rate-limited per user and capped process-wide. Photos are validated
and re-encoded to drop metadata, and every photo in the chat goes with each
request. Telemetry holds user id, latency, outcome and token counts, never
prompts, answers or credentials.

Web lookup treats pages as hostile. The backend never opens a result's URL: the
search provider returns the text. Each page goes to its own model call, which has
no tools, chat history or diary data, so one page can't affect another. Code then
checks that every number is quoted from that page, in the column it claims, and
is possible for food. A page that lies consistently still passes, so matches
carry their source and warnings and are only saved by the user.

Chat runs its own tool loop in `assistant/app/chat`. Its tools read foods and the
session user's diary, look foods up on the web and propose changes; none of them
writes. The model gets a web match's ID, numbers and warning codes, never page
text, and code fills in the numbers from the match. Food names in the shared
catalog are untrusted too: the most a hostile one could do is distort a proposal
or a search text, and the user sees both.

**`mcp`** isn't a context. `backend/src/mcp/` is transport: the server, bearer
gate, scope helpers and HTTP mount. The tools sit beside the REST handlers
(`catalog/api/mcp.rs`, `journal/food_log/api/mcp.rs`) and reach the same modules
through `FromRef<AppState>`. There is no `McpModule` and there are no MCP ports.

## Transaction And Consistency Decisions

- Product and meal writes replace their children atomically. A food log and its
  nutrient snapshot are written together. An import commit is one transaction.
- Saving goals upserts the current local day's version and deletes later-dated
  ones.
- Meal and log edits compare `updated_at` inside the write, so an edit made from an
  old version is refused instead of undoing a newer one. Food edits do so only when
  the request sends `expected_updated_at`; without it the last write wins.
- An Open Food Facts hit is saved before the response is returned.

Accepted at homelab scale:

- Two first scans of one barcode can race on the external source key.
- Log reads load headers and nutrients separately, so a concurrent update could
  give a mixed read.
- The 10-key cap can be exceeded by concurrent creates.
- `last_used_at` and `last_seen_at` can be stale. A stale heartbeat can't undo a
  logout.
