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

Suites in `backend/tests/suites/` cover each entity end to end over HTTP; the
names say what they cover. Less obvious:

- `cross_entity`: product → meal → log → summary.
- `product_repo`: external upsert and search-summary hydration.
- `mcp_lifecycle`: transport, auth, scopes and limits. `mcp_tools`: every tool,
  checked against its REST twin.
- `db_seams`: every insert supplies its own ids and timestamps. A new column
  default fails it until you add it to the list on purpose.
- `http_concurrency`: races over the real router, with the production pool
  settings instead of the `#[sqlx::test]` ones.
- `json_dedup`: which import-error payloads count as the same.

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

## App core

`frontend-core/tests/` drives the whole core through `support::Shell`, which answers its
requests and effects in memory. Page rules, navigation, caching, validation and
request bodies are tested here, once for both apps: `Shell::open` is the web,
`Shell::open_native` is iOS.

### Mutation sanity checks

Before calling core test work done, break each of these and see a test fail:

- change the macro factors in `src/nutrition.rs` (`macro_percents`);
- change the two-decimal formatting in `src/amount.rs` (`fixed`).

## Web

Elm only draws, so its tests cover what it still decides: `Lib.*`, dates and
the calendar grid, `Main`'s screen classes and focus rules, menus in `Chrome` and
`Page.Settings.Landing`, `View.Chrome`, one heading per page, and `Ui.*`.

- `Data.Route.Route` roundtrips: `fromPath (routeToPath route) == route`, except
  `/`, which is the core's path for its not-found page.
- `Data.MealSlot.MealSlot` roundtrips: `fromString (toString slot) == Just slot`.

Helpers in `tests/Support/`: `Fuzz` (generators), `Fixtures` (dates) and `Color`.

### Mutation sanity checks

Before calling web test work done, break each of these and see a test fail:

- change `addDays`/`previousDay` month-end behavior;
- change `shiftMonth` year-boundary behavior;
- change `Ui.MonthCalendar.monthRows` to six rows or `List.take 4` (the
  calendar partition property must fail);
- change `Data.Route.fromPath` so an unknown path is not `NotFound`;
- change `Ui.Workspace.paneLimit`;
- change the `Ui.CategoryTag` overflow count.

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
