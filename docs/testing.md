# Testing

## Layout

Two kinds of backend tests:

```text
backend/src/**/*.rs        inline #[cfg(test)] unit tests (domain + app, mocked repos)
backend/tests/all.rs       integration test entry point
backend/tests/suites/*.rs  integration tests (real HTTP router, real Postgres)
backend/tests/common/      shared harness (see below)
frontend-cli/src/**/*.rs inline #[cfg(test)] unit tests (injected fakes)
frontend-cli/src/test_support.rs cfg(test) shared fakes and loopback mock
frontend-cli/tests/cli_integration.rs executable process-boundary tests
frontend-web/tests/**/*.elm Elm frontend unit tests
```

Integration tests cover the HTTP lifecycle of each entity end-to-end:

```text
tests/suites/product_lifecycle.rs   custom-food CRUD + search + auth required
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
tests/suites/mcp_lifecycle.rs       stateless MCP transport, bearer auth and
                                    challenges, read tools, query limits, REST
                                    parity, user isolation, host/origin/CORS
tests/suites/mcp_write_lifecycle.rs MCP write tools: scope-gated create/list/
                                    delete loop, write schemas and discovery,
                                    idempotency (same vs different request),
                                    nutrient snapshots, cross-user isolation,
                                    invalid input, safe errors, auth and CORS
tests/suites/oauth_code_repo.rs     PG authorization-code repo: create/consume,
                                    attach/replay markers, cleanup, concurrent
                                    consume, raw code never stored
tests/suites/oauth_smoke.rs         OAuth harness smoke: RFC 7636 PKCE vector,
                                    full happy path, exact discovery documents,
                                    disabled OAuth answers 404 everywhere
tests/suites/oauth_authorize.rs     discovery documents, session-first login
                                    redirect, consent page/headers/escaping,
                                    CSRF POST table, CIMD failures, admin 403,
                                    approve/deny redirects
tests/suites/oauth_token.rs         token exchange: exact error bodies, PKCE/
                                    client/redirect binding, consumption
                                    rules, replay revocation, scope/name
                                    fallback, key capacity, minted-key reuse
```

## What We Test

Tests exist to catch behavior regressions, not to restate the implementation.
Keep a test only when it proves one of:

- a top-level wire roundtrip another system depends on;
- a non-trivial algorithm or branch (search tokenizing, nutrition scaling,
  ranking, date/calendar math, SQL filter builders);
- an async race or staleness rule (stale response ignored, double-submit
  blocked, two loads composed in order);
- a security or authorization rule (401 maps to session expiry, access checks,
  session/cache invalidation);
- validation and its user-facing error;
- navigation or effect output (the `OutMsg` a page returns).

Frontend-specific rules:

- response decoders are not tested directly, except the three intentional
  negative invariants in the allowed-exceptions list; only top-level types with
  both an encoder and a decoder get a roundtrip;
- no response fixtures or golden wire JSON beyond the minimal negative fixtures
  that prove those invariants;
- pure logic is tested as properties, not as restated examples;
- page tests are broad user stories, not one-message state transitions;
- UI tests assert user-visible output only, never DOM structure or CSS;
- keep the small set of allowed exceptions listed below.

Do not add tests that:

- assert a constructor or factory returned its arguments, or `init == literal`;
- only assert that one field equals the value just supplied to `update`;
- exercise no-op guards on states the caller cannot produce;
- assert something that cannot fail;
- duplicate a rule already covered by a pure-logic test.

Backend lifecycle suites under `backend/tests/suites/` are smoke-level
end-to-end tests: they prove the router, auth, handler, app, repository, and
Postgres wiring works and that the wire shape survives the round trip. Pure
validation, ranking, state transitions, and security-stamp rules belong in
inline unit tests. Constant/default assertions are only kept where they prove
an external contract; do not add a unit test that merely restates a literal.
Behavior that only exists in SQL (query ordering, filters, constraints,
conditional updates) stays in integration or repository tests, because a pure
unit test cannot cover it.

## Frontend Test Shape

Elm tests cannot drive a browser, so frontend coverage is layered:

- **Properties** (`Lib.*`, pure `Data.*`, `Access`, `Store`, `Page.reconcile`,
  `Ui.Workspace.paneVisibility`, `Ui.CategoryTag.rows`,
  `Main.classifyDevice`/`reclassifyDevice`, `Api.Client.failure`) state laws,
  invariants, or metamorphic properties. Whole-value equality is acceptable
  only when it is the law itself (for example, `addDays 0 date == date`).
- **Top-level roundtrips** cover only types that have both an encoder and a
  decoder. See the list below.
- **Page stories** (`Page.*`) seed a realistic screen state, drive 3-6 user
  actions through several user messages plus simulated server responses, and
  assert the observable outcome: the final `OutMsg`, a small local screen
  projection (`toScreen : Model -> Screen`), and any in-flight/disabled state
  the user can actually see. They do not assert an arbitrary internal field
  after a single message, and they do not compare whole models.
- **Component tests** (`Component.*`) keep pure validation, request/payload
  branches, and arithmetic. Update flows belong to page stories.
- **UI/view tests** assert labels, ARIA, enabled/disabled state, and other
  user-visible output. They never assert DOM structure, CSS classes, or layout.
- **Exceptions** are the small high-value cases listed below.

Async `Cmd` values are opaque, so the environment is modelled by feeding
completion messages in the order the server would produce them; a story
asserts that stale or duplicate completions do not change what the user sees.

### Top-level roundtrip types

Only these top-level **wire** types are roundtrip-tested:

| Type | Roundtrip |
|---|---|
| `Lib.Date.LocalDate` | `fromString (format date) == Just date` |
| `Data.Route.Route` | `fromUrl (routeToPath route) == Just route` |
| `Data.MealSlot.MealSlot` | exhaustive `fromString (toString slot) == Just slot` |
| `Data.DiaryPrefs.DiaryPrefs` | `decoder (encoder prefs) == Ok prefs` |

`Lib.JsonTest` is not a wire-type exception: it tests the generic
`Lib.Json.maybe`/`andMap` combinators with a local encoder/decoder pair, not a
production response or request shape.

Nested wire values such as `Data.Nutrition.Quantity` and
`Data.ItemRef.ItemRef` are not top-level and are not roundtrip-tested. Request
encoders get a property only when they have a real optional/omitted or
purpose-encoded branch (create log, update log, API-key create, ad-hoc log,
food-assistant conversation). Straight field-mapping encoders and response
decoders have no direct test beyond the negative decoder exceptions.

`Data.Route.loginReturnTarget` (the safe OAuth `return` target after login)
is covered in `tests/Data/RouteTest.elm`: it accepts the encoded
`/api/oauth/authorize?...` value and rejects an unsafe corpus (absolute and
protocol-relative URLs, other paths, backslashes and control characters,
case variants), so a crafted login link cannot become an open redirect.

### Definition of a user story

A page story:

1. creates the page with a realistic route/context and feeds the initial
   successful server responses needed to reach the loaded state;
2. drives 3-6 user-level messages, plus the server completions they cause;
3. asserts the final `OutMsg` and/or a narrow user-visible projection;
4. may include a failure and retry, a 401, a double submit, a stale response,
   or a cancel/confirm delete as steps, not separate tests.

A story must not assert request IDs, generation counters, internal
`Submitting`/`CopyPending` constructors, `Cmd` internals, DOM structure, CSS
classes, or an intermediate model field that the user cannot see. If a
required step is ignored by `update`, the story should fail explicitly rather
than silently continuing with the previous model.

### Allowed exceptions

These survive outside properties, roundtrips, and stories:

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

Every exception must carry a comment explaining why it is not a property or a
story; an uncommented exception is a test that has not justified its existence.
Do not add standalone per-page 401, stale-response, or double-submit tests;
fold those steps into the page story that owns them.

### Shared test support

`tests/Support/` holds small helpers shared by tests:

- `Support.Fuzz` — reusable fuzzers (dates, meal slots, amounts, routes, API
  errors, food logs). Fuzzers are reviewed like production code.
- `Support.Fixtures` — canonical dates, API errors, user-facing error strings,
  and tuple helpers. Page-specific model builders stay next to their page.
- `Support.Story` — `runSteps`, `step`, `bind`, `finish`, and the update-shape
  adapters `ignoreCmd` / `modelFromUpdate` for page stories whose `update`
  returns `( model, Cmd Msg, OutMsg )`. It is deliberately small; it is not a
  test framework.

Support modules must not expose a top-level value of type `Test`. `elm-test`
compiles every `.elm` file under `tests/` and runs exposed `Test` values; the
filename is a naming convention, not the discovery mechanism.

### Fuzzer requirements

- Generators must not silently bias values with `Maybe.withDefault` fallbacks.
  If a value cannot be constructed, use `Fuzz.invalid` with a useful message.
- Include edge cases explicitly: month ends, leap days, century rules, years
  near 1 and 9999, empty and duplicate lists, blank/invalid strings.
- Prefer a weighted mix of arbitrary and edge-case values over `Fuzz.filter`
  retries.
- Do not generate enormous strings unless the property needs them.
- A safe-ID or constant-value generator that makes the property pass trivially
  is a bug in the test.

### Mutation sanity checks

Before declaring a frontend test change done, break each of these and confirm
a test fails:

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

If a mutation passes, the property or story is not testing what it claims.

## CLI Test Shape

`frontend-cli/` has two layers:

- Inline `#[cfg(test)]` unit tests under `src/` call command entry points with
  the injected `Runtime` fakes from `src/test_support.rs` (environment, local
  stores, prompt, confirmation, and a local loopback HTTP mock). They cover
  validation, rendering, auth save ordering, and request shape without a
  subprocess. `test_support.rs` is declared only under `#[cfg(test)]`.
- `tests/cli_integration.rs` runs the built `calco` executable with an isolated
  HOME/XDG root, a fake token, closed stdin, and a finite loopback mock. It
  asserts clap output, stdout/stderr and exit codes, local-storage isolation,
  and request method/headers/body across the process boundary. Its harness is
  intentionally inline because it is executable-level, not shared unit support.

Neither layer requires PostgreSQL, a real OS keyring, or external network
access. Run `just test-cli`; `just check-cli` adds format and clippy.

## How Integration Tests Work

- The crate exposes a library (`backend/src/lib.rs`) with `build_router(pool, config)`. `main.rs` is a thin shim that calls it; tests call the same function.
- Each test is annotated `#[sqlx::test]`. sqlx provisions a fresh database per test from a migrated template, hands the test a `PgPool`, and drops the database when the test passes.
- The router is driven in-process via `tower::ServiceExt::oneshot` — no socket, no port binding.
- The shared harness (`tests/common/mod.rs`) provides `app(pool)`, `bootstrap_admin`, `create_user_session`, and JSON request/response helpers.
- MCP suites additionally use `tests/common/mcp.rs`: an `McpRequest` builder
  (method, host, auth, cookies, protocol/accept headers), `send_mcp`,
  `tools/list` and `tools/call` helpers (`tool_call_ok`/`tool_call_err`,
  `list_tools`), auth-error and session-header assertions, key
  create/revoke/expire helpers, and product/log/meal seeding. Custom
  host/origin configs go through `test_config_with_mcp` in
  `tests/common/mod.rs` with `app_with_config`.
- OAuth suites additionally use `tests/common/oauth.rs`:
  `FakeClientMetadataFetcher` (per-URL metadata documents or fetch errors,
  plus a call log so tests can prove no fetch happened), `app_with_oauth`
  (builds app state, swaps in the fake fetcher via
  `with_client_metadata_fetcher`; note it omits the CORS layer, so do not
  assert CORS headers on that router), authorize/token parameter builders,
  consent-form parsing, and DB probes for code rows and minted keys.

## Required Environment

A Postgres reachable as `DATABASE_URL` whose user has `CREATEDB` privilege.

Project default (matches `docker-compose.yml`):

```text
DATABASE_URL=postgres://calco:calco@localhost:5432/calco
```

Bring it up with:

```bash
just db-up
just db-wait
```

## Running

Standard:

```bash
cd backend && cargo test
```

Single integration file while iterating:

```bash
cd backend && cargo test --test product_lifecycle
```

MCP suites (both `mcp_lifecycle` and `mcp_write_lifecycle`):

```bash
cargo test --manifest-path backend/Cargo.toml --test all mcp
```

OAuth suites (`oauth_code_repo`, `oauth_smoke`, `oauth_authorize`,
`oauth_token`; requires PostgreSQL, see above):

```bash
cargo test --manifest-path backend/Cargo.toml --test all oauth
```

The OAuth mutation list applies one mutation at a time to the landed
implementation (same protocol as the frontend sanity checks above: mutate,
run, revert, verify clean) and expects a named unit or integration test to
fail. At a high level it covers: skipping PKCE verification or accepting
`plain`; dropping `client_id`/`redirect_uri`/`resource` binding at the
token endpoint; not consuming codes, consuming on pre-lookup failures, and
not revoking on replay; redirecting on an untrusted `redirect_uri`;
skipping consent-page escaping or its security headers; skipping the
`Origin`/`Sec-Fetch-Site` CSRF checks; session-resolution ordering; CIMD
document equality, allowlist matching, fetch limits, and cache keying;
scope strictness in both directions; discovery-document and MCP `401`
exactness; token-response shape; same-name key replacement and the
capacity-error mapping; storing raw codes or changing the 120-second TTL;
loopback redirect matching; rejecting tampered hidden fields; disabled or
admin identities minting keys; and concurrent exchanges of one code. The
constant-time PKCE comparison cannot be killed black-box and is verified by
inspection instead.

Surface handler logs from a failing test:

```bash
RUST_LOG=info cargo test --test diary_lifecycle -- --nocapture
```

Elm frontend tests:

```bash
just test-frontend
```

Or directly:

```bash
cd frontend-web && elm-test
```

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

- PostgreSQL and the backend running (`just dev` or `just dev-backend`).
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
- A required job must always set `CALCO_REQUIRE_LAYOUT=1`, install Chrome, and
  never silently skip because Chrome is absent. Only local runs may skip.
- There is no CI layout job today. Start report-only/manual/nightly; promote to
  blocking only after at least 20 consecutive green runs over at least 14 days
  with zero flakes, recorded in the job summary.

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

## Coverage

Coverage is produced by `cargo-llvm-cov`.

Install once:

```bash
cargo install cargo-llvm-cov --locked
rustup component add llvm-tools-preview
```

Terminal summary:

```bash
cd backend && cargo llvm-cov
```

Browsable HTML report:

```bash
cd backend && cargo llvm-cov --html --open
```

LCOV for CI / IDE integrations:

```bash
cd backend && cargo llvm-cov --lcov --output-path lcov.info
```

Exclude the test harness from coverage math:

```bash
cd backend && cargo llvm-cov --ignore-filename-regex 'tests/'
```

Instrumented builds use a separate `target/llvm-cov-target/` directory, so the first run recompiles from scratch. Subsequent runs are incremental.

## Gotchas

- Run only one `cargo test` process against a given PostgreSQL cluster at a
  time. `#[sqlx::test]` database names are cluster-global, so concurrent
  cargo-test processes can collide even when using separate target directories.
  This is an environment limitation, not a code bug.
- `.env` sets `DATABASE_URL` for `cargo run`/`cargo test`; if another Postgres is bound to port 5432 with different credentials, integration tests fail to connect. Either stop the conflicting container or override `DATABASE_URL` per command.
- Catalog `Source` values are uppercase enums (`OFF`, `USDA`, `IFCT`, `INDB`, `USER`). Tests that stage imports must use those exact codes.
- `GET /meals/{id}/nutrients?amount=X` scales by the meal's `total_quantity`. For predictable assertions, set `total_quantity` to match the sum of component weights.
