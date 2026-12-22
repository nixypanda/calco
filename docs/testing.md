# Testing

What to test, story rules, fuzzers and manual QA are in the
[family testing conventions](../../co-design/testing.md). This document has
CalCo's suites, exceptions and commands.

```bash
just test-backend                                 # no database service needed
cd backend && cargo test --test all product_lifecycle   # one suite
cd backend && cargo test --test all mcp                 # both MCP suites
just check-backend                                # format check + tests
just test-frontend                                # or: cd frontend-web && elm-test
just test-frontend-ios
```

Native tests are in [frontend-ios/README.md](../frontend-ios/README.md#tests).

## Backend

Suites cover each entity end to end over HTTP:

```text
tests/suites/product_lifecycle.rs   custom-food CRUD + search + auth required
tests/suites/ad_hoc_log_lifecycle.rs
                                    ad-hoc (non-catalog) food logs
tests/suites/api_key_lifecycle.rs   personal API key management + bearer auth
tests/suites/assistant_http.rs      food-assistant HTTP boundary
tests/suites/nutrition_details_lifecycle.rs
                                    per-day nutrient details
tests/suites/search_lifecycle.rs    search hydration, category filters, scopes,
                                    soft-deleted/blank rows, category counts,
                                    HTTP category limit
tests/suites/product_repo.rs        external upsert + search-summary hydration
tests/suites/auth_lifecycle.rs      bootstrap, login, sessions + admin user management
tests/suites/diary_lifecycle.rs     food log CRUD, list ordering,
                                    recent/latest/last-used wire shape
tests/suites/diary_prefs_lifecycle.rs
                                    per-user enabled meal-slot preferences
tests/suites/goal_lifecycle.rs      goal defaults + save/overwrite flow
tests/suites/meal_lifecycle.rs      meal CRUD + /meals/{id}/nutrients
tests/suites/cross_entity.rs        product -> meal -> log -> summary wiring
tests/suites/import_lifecycle.rs    admin import flow + error path
tests/suites/mcp_lifecycle.rs       stateless MCP transport, bearer auth,
                                    scope-based tool discovery and write
                                    gating, host/origin/CORS, transport limits,
                                    JSON-RPC vs tool error envelopes
tests/suites/mcp_tools.rs           every MCP tool end-to-end with REST parity:
                                    read tools, food-log and custom-food
                                    roundtrips, owner isolation
```

`backend/tests/common/mod.rs` has `app(pool)`, `bootstrap_admin`,
`create_user_session` and JSON helpers. `common/mcp.rs` adds an `McpRequest`
builder and `tools/list` and `tools/call` helpers; `test_config_with_mcp` with
`app_with_config` sets custom hosts and origins.

- `Source` values are uppercase: `OFF`, `USDA`, `IFCT`, `INDB`, `USER`.
- `GET /meals/{id}/nutrients?amount=X` scales by the meal's `total_quantity`, so
  set that to the sum of the component weights for predictable results.
- `just migrate-backend` ignores `.env` files.

Coverage uses `cargo-llvm-cov`
(`cargo install cargo-llvm-cov --locked`, `rustup component add llvm-tools-preview`):

```bash
cd backend && cargo llvm-cov --ignore-filename-regex 'tests/'   # add --html --open, or --lcov
```

## Web

Properties cover `Lib.*`, pure `Data.*`, `Access`, `Store`, `Page.reconcile`,
`Ui.Workspace.paneVisibility`, `Ui.CategoryTag.rows`, `Main.classifyDevice` and
`reclassifyDevice`, and `Api.Client.failure`. Component tests keep validation,
payload branches and arithmetic; update flows belong to page stories.

Only these wire types get a roundtrip:

| Type | Roundtrip |
|---|---|
| `Lib.Date.LocalDate` | `fromString (format date) == Just date` |
| `Data.Route.Route` | `fromUrl (routeToPath route) == Just route` |
| `Data.MealSlot.MealSlot` | exhaustive `fromString (toString slot) == Just slot` |
| `Data.DiaryPrefs.DiaryPrefs` | `decoder (encoder prefs) == Ok prefs` |

Request encoders get a property only for an optional or purpose-encoded branch:
create log, update log, API-key create, ad-hoc log, assistant conversation.
`Lib.JsonTest` tests the generic `maybe`/`andMap` combinators, not a wire type.

Helpers in `tests/Support/`: `Fuzz` (generators), `Fixtures` (dates, API errors,
messages) and `Story` (`runSteps`, `step`, `bind`, `finish`, `ignoreCmd`,
`modelFromUpdate`). Page-specific builders stay beside their page.

### Allowed exceptions

Outside properties, roundtrips and stories, only:

1. `Api.Client.failure` maps 401 to `SessionExpired` (one property).
2. `Access.resolveRoute` exhaustive decision property.
3. `Store` request-token/session property.
4. API-key pane generation/re-entry race as one or two page-level pane-lifetime
   stories; the generation race is one of them. A story may read a request ID or
   copy ID to route a simulated completion, but must not assert equality on that
   ID; IDs are an implementation detail, not user-visible output.
5. Intentional decoder leniency/strictness:
   - unknown meal slot decodes to `Nothing`;
   - unknown API-key scope decodes to `UnknownScope`;
   - food-assistant extra-key rejection.
6. `Ui.CategoryTag` overflow render.

### Mutation sanity checks

Before calling web test work done, break each of these and see a test fail:

- change the macro factors in `Data.Nutrition`;
- change `addDays`/`previousDay` month-end behavior;
- change `shiftMonth` year-boundary behavior;
- change `Ui.MonthCalendar.monthRows` to six rows or `List.take 4` (the
  calendar partition property must fail);
- remove the generation check in `Store.settle`;
- change `Store.settle` so an `Err` result is not cached (the failed-settlement
  law must fail);
- remove the valid-date branch from `Data.LocalCtx.fromRaw` (a valid
  `YYYY-MM-DD` plus timezone must still return `Just`);
- change `Data.Route.fromUrl` so an unknown path does not decode to `NotFound`;
- change `Data.Search.applyCompletion` so a plain-token completion rewrites
  earlier tokens or drops the leading text;
- change `Data.Nutrition.scaledSnapshotForQuantity` so a non-numeric current
  amount is accepted instead of yielding `Nothing`;
- remove an optional-field branch from `createLogRequestEncoder` or the API-key
  expiry encoder;
- change `Page.reconcile` to reinitialize existing panes;
- change `Ui.Workspace.paneLimit`;
- change the `Ui.CategoryTag` overflow count;
- remove a required field from an encoder covered by a branch property.

## Browser Layout Harness

`elm-test` cannot measure layout. The skeleton-stability contract is checked by
a Chrome DevTools Protocol harness:

```text
docs/scripts/check-skeleton-stability.mjs
docs/scripts/lib/cdp.mjs
```

It holds route API responses, captures the loading and loaded states, and
compares the fixed shell/page envelope plus first content anchors. It also
checks the Phone bottom-nav reservation, calendar geometry, pane status regions,
focusable skeleton nodes, and the route-transition scroll policy.

Each skeleton case declares its status model through `pageLevelSkeleton`
(default `true`). Page-level cases must render at least one
`data-skeleton-page` marker while loading and none after load, and every pane
with skeleton content must have exactly one page status region. In-place cases
(`search`, `search-recents`) set `pageLevelSkeleton: false`; they must render
zero page-level markers and at least one skeleton region while loading. These
are hard assertions in both report-only and required modes; they are not
deferred warnings.

### Prerequisites

- The backend running against the SQLite dev database (`just dev`, or
  `just migrate-backend` then `just dev-backend`).
- The Vite frontend at `--base-url` (default `http://localhost:1234`).
- Chrome/Chromium installed; set `CHROME` to override discovery.
- Test accounts through `CALCO_ADMIN_USER`, `CALCO_ADMIN_PASSWORD`,
  `CALCO_LAYOUT_USER` and `CALCO_LAYOUT_PASSWORD`.
- Seed data or fixture-id overrides for the routes that need an existing
  custom food, meal, log or admin-edit user. `CALCO_CUSTOM_FOOD_ID`,
  `CALCO_FOOD_ID`, `CALCO_MEAL_ID`, `CALCO_LOG_ID` and
  `CALCO_ADMIN_EDIT_USER_ID` override discovery.

The harness creates a uniquely named API key and a no-notes meal for cases that
need them, then removes them. The backend revokes rather than hard-deletes API
keys, so a revoked row can remain. Never point the harness at a database you are
not prepared to modify, and never reset the developer database to clean up.

### Running

Report-only Phone run (the default; layout failures do not change the exit code):

```bash
CALCO_ADMIN_USER=<admin-user> CALCO_ADMIN_PASSWORD=<admin-password> \
CALCO_LAYOUT_USER=<layout-user> CALCO_LAYOUT_PASSWORD=<layout-password> \
node docs/scripts/check-skeleton-stability.mjs --report-only --viewport phone
```

The supported viewports are `phone` (390x844), `tablet` (768x1024) and
`desktop` (1440x900). Run all three for the full matrix:

```bash
just check-skeleton-layout
just check-skeleton-layout --viewport tablet
just check-skeleton-layout --viewport desktop
```

`just check-skeleton-layout` uses the default Phone viewport and report-only
mode, and forwards flags to the script. Add `--case <name>` (repeatable) to
narrow a run, `--headed` to watch it, `--base-url`/`CALCO_URL` to change the
server, and `CALCO_LAYOUT_DATE` to move the fixed route date (default
`2026-10-27`; a future date falls back).

### Report-Only Versus Required

- Report-only is the default, and `--report-only` forces it. Failures are
  printed and artifacts are written, but the process exits 0.
- `CALCO_REQUIRE_LAYOUT=1` makes failures exit nonzero; `--report-only` still
  wins if both are present. Missing optional fixtures are skips in report-only
  mode and failures in required mode.
- There is no CI layout job. A required one must set `CALCO_REQUIRE_LAYOUT=1`,
  install Chrome and never skip. Make it blocking only after 20 green runs in a
  row over at least 14 days.

Artifacts go to `docs/images/skeleton-stability/<timestamp>/<case>/`
(`loading.png`, `loaded.png`, `result.json`); that directory is gitignored. Never
commit screenshots from a harness run.

`npm run build` and `npm run dev` run `version:write`, which rewrites the
tracked `frontend-web/public/version.json`. After a verification build or dev
start, restore it with
`git checkout -- frontend-web/public/version.json`; do not commit the generated
bump as part of an unrelated change.

### What It Cannot Test

- Font fallback and text wrapping across OS/browser combinations.
- Real network timing, slow-3G perceived behavior, or user data outside the
  seed (long names, different row counts, optional categories/banners).
- Shimmer quality and motion feel; reduced-motion only proves static visibility.
- Screen-reader announcement order/timing, though ARIA structure is asserted.
- iOS Safari `dvh`, safe-area insets and rubber-band scrolling.
- Browser zoom/text scaling and native select/dropdown popups.
- Back/forward cache behavior; the scroll case is a history/scroll test.

Use the manual checklist in [qa-runbook.md](qa-runbook.md) for those gaps.
