# MCP Interface Port: Orchestration Plan

Status: ready to execute. Audience: an orchestrator agent that delegates
implementation to worker subagents and owns verification and commits.

## 1. Goal

Re-land the MCP endpoint from the unmerged PR #45
(`origin/feat/mcp-write-tools`) on top of current `main`. Organize it the same
way as the REST API:

- each bounded context's tools live next to its REST adapter, in
  `<context>/api/mcp.rs`, just as routes live in `<context>/api/http.rs`;
- tools reach services through the existing `*Module` structs via
  `FromRef<AppState>`, like REST handlers do with `State<...Module>`;
- `crate::mcp` holds only the transport: server type, auth, HTTP mount and
  shared tool-error helpers. It is the MCP equivalent of `lib.rs` plus the
  `ReadUser`/`WriteUser` extractors.

The six tools and their user-visible behaviour stay as in PR #45 (see
section 4.6 for the one intended difference): `search_foods`, `get_food`,
`get_daily_summary`, `list_logs`, `create_log`, `delete_log`.

### Non-goals (do not do these)

- No new migrations. No changes to `domain`, `app`, `infra`, or any
  repository. Main already has every service the tools need (see 2.1).
- Do not port PR commit `7eb34fc` (idempotency) or its migration
  `20261115000000_food_log_idempotency.sql`. Main replaced it with its own
  fingerprint design (`1ec592cd`, migration `20261115000001`).
- Do not port the PR's CORS-origin parsing hardening
  (`parse_cors_allowed_origins` / `parse_cors_origin` in
  `config/source/env.rs`). It changes REST config behaviour and is out of
  scope. Port only `MCP_ALLOWED_HOSTS`.
- Do not port `docs/handoffs/mcp-phase-2.md`.
- Do not port the PR's `McpModule` or its `McpCatalogRead` /
  `McpSummaryRead` / `McpFoodLogRead` / `McpFoodLogWrite` port traits.
- Do not change any REST JSON shape, status code or route.

## 2. Issues surfaced upfront

Read this before starting. These are the places where "interface only"
is not perfectly true, or where the PR's code must not be copied verbatim.

### 2.1 Confirmed: deeper layers need nothing

| Tool | Existing service on main |
|---|---|
| `search_foods`, `get_food` | `CatalogService::search`, `get_product`, `allowed_units` (`backend/src/catalog/app.rs`) |
| `get_daily_summary` | `FoodLogHistoryService::summarize_by_date` (`journal/food_log/app/history.rs`) |
| `list_logs`, `delete_log` | `FoodLogService::list_food_logs`, `delete_food_log` |
| `create_log` | `FoodLogService::log_item_idempotent(actor, LogFoodInput, Option<IdempotencyKey>) -> FoodLogCreateOutcome { log, replayed }` |
| bearer auth | `AuthModule.api_keys.authenticate(raw, now) -> ApiKeyAuth { identity, profile, scope }` |

`LogFoodInput` on main has **no** `idempotency_key` field. The key is a
separate argument to `log_item_idempotent`. The PR's
`create_log_params_to_input` must be adapted to that.

### 2.2 Changes outside `api/` and `mcp/`, all small and expected

1. `backend/Cargo.toml` and `Cargo.lock`: add
   `rmcp = { version = "=3.10.0", features = ["transport-streamable-http-server"] }`
   and
   `schemars = { version = "1", features = ["chrono04", "rust_decimal1", "uuid1"] }`.
   Copy these lines from the PR branch.
2. `config/`: add `ServerConfig.mcp_allowed_hosts`,
   `effective_mcp_allowed_hosts()`, `default_mcp_allowed_hosts()`,
   `ConfigError::InvalidMcpAllowedHosts`, and env parsing of
   `MCP_ALLOWED_HOSTS` with its unit tests. Port these from PR commit
   `7d79151`, excluding the CORS parsing changes.
3. `lib.rs`:
   - `pub mod mcp;`;
   - `AppState` gains `pub mcp: McpConfig` (needed because
     `build_router_from_state(AppState)` has no access to `AppConfig`);
   - `.merge(mcp_routes(auth_state.clone()))`;
   - extra CORS allow-headers (`last-event-id`, `mcp-protocol-version`,
     `mcp-session-id`, `mcp-method`, `mcp-name`), as in the PR.

   Anything that constructs `AppState` by hand (search `AppState {` in
   `backend/src` and `backend/tests`) must add the field.
4. `tests/common/mod.rs`: `mcp_allowed_hosts` in `test_config()`, plus
   `test_config_with_mcp` and `app_with_config`, as in the PR.

### 2.3 Behaviour that intentionally differs from PR #45

- **Idempotency mismatch is an error.** On main, reusing an
  `idempotency_key` with a different payload returns
  `JournalError::Conflict("idempotency_key was already used with a different request")`.
  The PR returned the existing log. MCP follows main. PR tests asserting
  "same key, different payload returns the original log" must be inverted
  to assert a tool error. The `create_log` tool description and
  `docs/api-access.md` must say so.
- **`replayed` is not exposed.** `create_log` returns the shared
  `LogResponse` unchanged, so REST and MCP keep DTO parity. REST signals a
  replay with 200 vs 201. MCP has no equivalent and does not need one.
  Do not add a field to `LogResponse`.
- **Tool error mapping must be exhaustive for the new variants.**
  `JournalError::Conflict(msg)` returns `msg` to the client.
  `JournalError::MissingComponents(msg)` returns `msg`.
  `JournalError::DuplicateIdempotencyKey` should be unreachable from the
  service, but map it to "idempotency_key conflict; retry" rather than an
  internal error.

### 2.4 Design trade-off being accepted

Dropping the PR's narrow `Mcp*` port traits means MCP tools can reach the
full `CatalogModule` / `FoodLogModule`, exactly like REST handlers. Write
safety comes from the per-tool scope check (section 4.3), not from the type
system. This is deliberate, for consistency with REST.

The dependency direction `catalog::api::mcp -> crate::mcp` mirrors the
existing `catalog::api::http -> crate::AppState` and
`-> auth::api::http::ReadUser`.

### 2.5 rmcp 3.10 is probably newer than the workers' training data

Workers must not guess rmcp APIs. Ground truth:

- the PR's working code: `git show origin/feat/mcp-write-tools:backend/src/mcp/api/mod.rs`
  and `.../mcp/api/http.rs`;
- crate sources in `~/.cargo/registry/src/*/rmcp-3.10.0/` and
  `~/.cargo/registry/src/*/rmcp-macros-3.10.0/`.

Verified facts:

- `#[tool_router(router = <ident>, vis = "pub(crate)")]` on an `impl` block
  generates `fn <ident>() -> ToolRouter<Self>`. Several such `impl
  McpServer` blocks may live in different modules of the crate.
- `ToolRouter<S>` implements `Add` and `AddAssign`
  (`rmcp-3.10.0/src/handler/server/router/tool.rs:604`) and has `merge`.
- `#[tool_router]` refuses an `impl` with no `#[tool]` fns, unless
  `allow_empty` is given.
- `#[tool_handler(name = "calco", router = self.tool_router)]` with a
  hand-written `list_tools` override compiles. The PR does it.
- Tool fn names must be unique across all `impl McpServer` blocks, because
  the macro generates `<name>_tool_attr` helpers.

### 2.6 Execution environment risks

- **Nested subagents.** The orchestrator must be allowed to spawn
  subagents. If spawning fails, stop and report. Do not do all the work
  inline.
- **One working tree.** Parallel workers must edit disjoint file sets
  (listed per task). Workers never run `git commit`, `git stash`,
  `git checkout` or `git reset`. Only the orchestrator commits.
- **Cargo.** Cargo serializes on the target-dir lock, so parallel builds
  are slow but safe. In parallel phases a worker may see compile errors in
  files it does not own. It must ignore them and report only its own. The
  orchestrator runs the authoritative check after each phase.
- **Postgres is required** for integration tests (`#[sqlx::test]`).
  `just db-up` (docker compose), `just db-wait`, and an exported
  `DATABASE_URL`. Unit tests (`cargo test --lib`) do not need it.

## 3. Target layout

```
backend/src/
  catalog/api/
    mod.rs        + pub mod dto; pub mod mcp;
    dto.rs        NEW: response DTOs + mappers moved out of http.rs (+ JsonSchema)
    http.rs       routes, request types, handlers (imports dto)
    shared.rs     NutrientSummaryDto gains JsonSchema
    mcp.rs        NEW: #[tool_router(router = catalog_tools)] search_foods, get_food
  journal/food_log/api/
    mod.rs        + pub mod mcp;
    dto.rs        + JsonSchema derives; normalize_device_timezone moved here (pub(crate))
    http.rs       unchanged behaviour; imports normalize_device_timezone from dto
    mcp.rs        NEW: #[tool_router(router = food_log_tools)]
                  get_daily_summary, list_logs, create_log, delete_log
  mcp/
    mod.rs        McpServer { state: AppState, tool_router }, McpConfig,
                  ServerHandler impl (list_tools filtering)
    auth.rs       McpUser, read_user(&ctx), write_user(&ctx)
    http.rs       mcp_routes(AppState): bearer middleware + StreamableHttpService
    tool.rs       tool_error, parse_strict_date, catalog_error_to_tool_error,
                  journal_error_to_tool_error
```

`mcp/` has no `api/` subdirectory because it is the transport itself. The
architecture test only inspects directories named `api`, so this layout
passes. `get_daily_summary` lives in `food_log/api/mcp.rs` because REST's
`/logs/summary` lives in `food_log/api/http.rs`.

## 4. Detailed specification

### 4.1 Catalog DTO extraction (`catalog/api/dto.rs`)

Port PR commit `6f60903`
(`git show 6f60903 -- backend/src/catalog/api`), re-applied to main's
current `http.rs` (main has moved since).

Move these items from `http.rs` to `dto.rs` and derive `JsonSchema`
alongside `Serialize`:

- types: `SourceDto`, `ProductVisibilityDto`, `NutrientConfidenceDto`,
  `ProductSearchItemDto`, `SearchListResponse`, `ProductDetailResponse`,
  `ProductNutritionSummaryDto`, `ProductNutrientDto`, `ProductServingDto`,
  `UnitItemDto`;
- mappers, as `pub(crate)`: `products_to_search_response`,
  `product_to_search_item_dto`, `product_to_detail_response`,
  `product_nutrition_summary`, `unit_tuple_to_item_dto`, plus the private
  helpers they use.

Leave request types, category/nutrient/unit list DTOs and barcode DTOs in
`http.rs`, unless a moved type needs them.

Add `JsonSchema` to `NutrientSummaryDto` in `shared.rs`.

REST JSON must be byte-identical. Do not change serde attributes.

### 4.2 Food-log DTOs (`journal/food_log/api/dto.rs`)

Main already has the module. Only:

- add `JsonSchema` to every type reachable from `LogResponse`,
  `LogListResponse` and `LogSummaryResponse` (`ItemDto`, `QuantityDto`,
  `MealSlotDto`, `NutrientSnapshotDto`, `LogDaySummaryResponse`, …);
- move `normalize_device_timezone` from `http.rs` into `dto.rs` as
  `pub(crate)`, and update `http.rs` call sites. Behaviour unchanged.

Expose nothing else unless the MCP tools need it.

### 4.3 Transport (`crate::mcp`)

Port from the PR's `mcp/api/http.rs` and `mcp/api/mod.rs`, restructured as
follows.

- `McpConfig { allowed_hosts, allowed_origins }` with
  `from_server(&ServerConfig)`, copied from PR `mcp/module.rs`. It is
  stored on `AppState.mcp`.
- `McpServer { pub(crate) state: AppState, tool_router: ToolRouter<Self> }`.
  `new(state)` sets
  `tool_router: Self::catalog_tools() + Self::food_log_tools()`.
- `mcp_routes(state: AppState) -> Router`:
  - mounts `route_service("/mcp", StreamableHttpService::new(...))` with
    `NeverSessionManager`;
  - uses the same `StreamableHttpServerConfig` as the PR (JSON responses,
    no legacy sessions, Host and Origin enforcement, 64 KiB body cap);
  - adds the bearer-auth middleware, which uses `state.auth` (an
    `AuthModule`).

  The middleware is a verbatim port of `authenticate_mcp_request`: exactly
  one `Authorization` header, `parse_bearer_token`, `api_keys.authenticate`,
  `WWW-Authenticate: Bearer` on 401, and `McpUser` inserted into request
  extensions. Cookies never authenticate.
- `auth.rs`:
  - `McpUser { profile_id, scope }`;
  - `pub(crate) fn read_user(ctx: &RequestContext<RoleServer>) -> Result<&McpUser, CallToolResult>`;
  - `pub(crate) fn write_user(ctx) -> Result<&McpUser, CallToolResult>`,
    which returns the tool error "read_write API key scope required" for
    `read` keys, never an HTTP 403.

  These mirror `ReadUser` / `WriteUser`.
- `list_tools` override: as in the PR, but with read-key filtering based on
  metadata instead of the hard-coded name list. Hide every tool whose
  `annotations.read_only_hint != Some(true)`. Keep the cache-hint block.
  Add a unit test asserting the read-key list is exactly `search_foods`,
  `get_food`, `get_daily_summary`, `list_logs`.
- `tool.rs`: `tool_error`, `parse_strict_date(field, value)` (the PR's
  strict `YYYY-MM-DD` shape check; MCP keeps it even though REST's
  `parse_log_date` is laxer), `catalog_error_to_tool_error`, and
  `journal_error_to_tool_error` extended per section 2.3.
- `auth/api/http.rs`: change `auth_error_to_response` and
  `parse_bearer_token` from private to `pub(crate)`. No other change.

### 4.4 Catalog tools (`catalog/api/mcp.rs`)

`#[tool_router(router = catalog_tools, vis = "pub(crate)")] impl McpServer`
containing `search_foods` and `get_food`. Port bodies, descriptions,
annotations, `SearchFoodsParams`, `GetFoodParams`, `FoodSearchScopeParam`
and `MAX_SEARCH_QUERY_CHARS` from the PR.

Get services with
`let catalog = CatalogModule::from_ref(&self.state);` and then
`catalog.services.search(...)`, the same call path the REST handler uses.

### 4.5 Food-log tools (`journal/food_log/api/mcp.rs`)

`#[tool_router(router = food_log_tools, vis = "pub(crate)")] impl McpServer`
containing `get_daily_summary`, `list_logs`, `create_log` and
`delete_log`. Port params, descriptions and annotations from the PR. Use
`FoodLogModule::from_ref(&self.state)`, which provides
`food_log_services` and `food_log_history_services`.

`create_log`:

```rust
let user = write_user(&context)?;
let (input, key) = create_log_params_to_input(params)?; // key: Option<IdempotencyKey>
let outcome = module.food_log_services
    .log_item_idempotent(user.profile_id, input, key).await
    .map_err(journal_error_to_tool_error)?;
Ok(Json(food_log_to_response(&outcome.log)))
```

Update the description: "Provide idempotency_key to make retries safe:
repeating the same key with the same request returns the existing log;
reusing a key with a different request is an error."

`delete_log` uses `write_user`. All the others use `read_user`.

### 4.6 Tests

Port `backend/tests/common/mcp.rs`, `tests/suites/mcp_lifecycle.rs` and
`tests/suites/mcp_write_lifecycle.rs` from the PR, and register them in
`tests/suites/mod.rs`.

Required adaptations:

- Same-key/different-payload tests now expect a tool error whose text
  contains "different request".
- Tests that built `LogFoodInput { idempotency_key, .. }` or called PR-only
  APIs must use main's `log_item_idempotent`.
- Anything referencing `McpModule` or `Mcp*` traits is rewritten against
  `AppState`.
- Keep all coverage for auth, Host/Origin/CORS, scope filtering, isolation,
  last_used_at and REST/MCP parity.

Add unit tests:

- `MCP_ALLOWED_HOSTS` parsing, ported from the PR;
- the `list_tools` read-key filter (section 4.3);
- `journal_error_to_tool_error` for `Conflict` and `MissingComponents`.

### 4.7 Docs

Port the MCP sections of the PR's changes to `docs/api-access.md`,
`docs/architecture.md`, `docs/backend.md`, `docs/deployment.md`,
`docs/local-development.md` and `docs/testing.md`. Merge them into the
current files, which already document REST idempotency. Adjust for:

- the per-context `api/mcp.rs` layout;
- idempotency semantics per section 2.3;
- the absence of `McpModule` and port traits;
- `MCP_ALLOWED_HOSTS`.

## 5. Execution phases

The orchestrator runs these phases in order. "Parallel" means one worker
per task, launched together, with disjoint files. After every phase the
orchestrator runs the gate, fixes or re-delegates failures, and commits.

### Phase 0: setup (orchestrator, no workers)

1. `git fetch origin && git switch -c feat/mcp-interface origin/main`.
   Confirm `origin/feat/mcp-write-tools` exists.
2. `just db-up` in the background, then `just db-wait`. Export
   `DATABASE_URL` (default in `justfile`). Then `just migrate-backend`.
3. Baseline: `cargo test --manifest-path backend/Cargo.toml`. Record the
   pass count. If the baseline is red, stop and report.

### Phase 1: dependencies (orchestrator)

Add `rmcp` and `schemars` to `backend/Cargo.toml` (2.2.1). Run
`cargo check --manifest-path backend/Cargo.toml`.

Commit: `build(deps): add rmcp and schemars for MCP`.

### Phase 2: shared helpers, in parallel (3 workers)

| Task | Files owned | Spec |
|---|---|---|
| 2A catalog DTOs | `catalog/api/{dto.rs,http.rs,mod.rs,shared.rs}` | 4.1 |
| 2B food-log DTOs | `journal/food_log/api/{dto.rs,http.rs}` | 4.2 |
| 2C config + auth visibility | `config/**`, `auth/api/http.rs`, `tests/common/mod.rs` (only `mcp_allowed_hosts` in `test_config`) | 2.2.2, 4.3 last bullet |

Gate: `cargo check --all-targets`, `cargo clippy --all-targets -- -D warnings`,
`cargo test`. The pass count must be at least the baseline plus the new
config tests.

Commits, one per task:

- `refactor(catalog): extract shared REST and MCP read DTOs`
- `refactor(journal): derive JSON schemas for food-log DTOs`
- `feat(config): add MCP host allowlist`

### Phase 3: transport and tools (3 workers, then integration)

Because `McpServer::new` combines both routers, the three tasks compile
only together. Launch them in parallel, then integrate.

| Task | Files owned | Spec |
|---|---|---|
| 3A transport | `mcp/{mod.rs,auth.rs,http.rs,tool.rs}`, `lib.rs` | 4.3, 2.2.3 |
| 3B catalog tools | `catalog/api/mcp.rs`, `catalog/api/mod.rs` | 4.4 |
| 3C food-log tools | `journal/food_log/api/mcp.rs`, `journal/food_log/api/mod.rs` | 4.5 |

Hand every worker the exact interface contract up front so they agree:

```rust
// crate::mcp
pub struct McpServer { pub(crate) state: AppState, tool_router: ToolRouter<Self> }
// crate::mcp::auth
pub struct McpUser { pub profile_id: Uuid, pub scope: ApiKeyScope }
pub(crate) fn read_user(ctx: &RequestContext<RoleServer>) -> Result<&McpUser, CallToolResult>;
pub(crate) fn write_user(ctx: &RequestContext<RoleServer>) -> Result<&McpUser, CallToolResult>;
// crate::mcp::tool
pub(crate) fn tool_error(msg: impl Into<String>) -> CallToolResult;
pub(crate) fn parse_strict_date(field: &str, value: &str) -> Result<NaiveDate, CallToolResult>;
pub(crate) fn catalog_error_to_tool_error(e: CatalogError) -> CallToolResult;
pub(crate) fn journal_error_to_tool_error(e: JournalError) -> CallToolResult;
// routers: McpServer::catalog_tools(), McpServer::food_log_tools()
```

Integration (orchestrator, or one worker if it's large): `cargo check
--all-targets` and fix the seams. Then run the gate from Phase 2, plus a
quick manual probe:

```bash
cargo run --manifest-path backend/Cargo.toml   # background
curl -s -X POST localhost:3001/api/mcp \
  -H 'Host: localhost' -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
```

Without a key, this must return 401 with `WWW-Authenticate: Bearer`.

Commits:

- `feat(mcp): add stateless authenticated MCP transport`
- `feat(catalog): expose food search and detail as MCP tools`
- `feat(journal): expose food-log tools over MCP`

Splitting these may be impossible if the intermediate states don't
compile. In that case use one commit,
`feat(mcp): add MCP tools organized per bounded context`.

### Phase 4: tests (2 workers, in parallel)

| Task | Files owned |
|---|---|
| 4A read suite | `tests/common/mcp.rs`, `tests/common/mod.rs` (MCP helpers), `tests/suites/mcp_lifecycle.rs`, `tests/suites/mod.rs` |
| 4B write suite | `tests/suites/mcp_write_lifecycle.rs` (4B may only add a line to `suites/mod.rs` after 4A finishes; the orchestrator does that edit) |

4B depends on helpers in `tests/common/mcp.rs`. Give 4B the PR version of
that file as read-only reference, and tell it that 4A owns the file. If 4B
needs a helper changed, it reports the need instead of editing.

Plus the unit tests from 4.6, added by the owners of those files (the
orchestrator may delegate them to a third worker after 4A/4B).

Gate: full `cargo test` with `DATABASE_URL`, then
`cargo test --test all mcp`. Every MCP test must pass, and the REST suites
must be unchanged.

Commit: `test(mcp): cover tools, auth, scopes, idempotency and transport`.

### Phase 5: docs (1 worker)

Spec in 4.7. Commit: `docs(mcp): document MCP tools and per-context layout`.

### Phase 6: final review (orchestrator + 1 fresh reviewer worker)

1. `just check-backend` and
   `cargo clippy --manifest-path backend/Cargo.toml --all-targets -- -D warnings`.
2. Run `git diff origin/main --stat` and confirm that nothing under any
   `domain`, `app`, `infra` or `migrations` path changed. Expected: no
   lines. If there are any, justify them or revert.
3. Run `git diff origin/main -- backend/src/**/http.rs` and confirm that
   REST changes are only imports, moved code and visibility.
4. Reviewer worker (fresh context): review the branch diff against this
   plan's sections 1–4 and report deviations. The orchestrator triages the
   report.
5. Do not push and do not open a PR. Report back to the user with the
   branch name, commit list, test counts (baseline vs final), the reviewer
   findings, and anything skipped.

## 6. Worker prompt template

Each worker starts with fresh context. Every worker prompt must include:

1. The repo path and branch. Say: "Do not commit, stash, reset, or switch
   branches."
2. The task's spec section, pasted verbatim from this file, plus sections
   2.3 and 2.5 if the task touches MCP code.
3. **Files you own** (edit only these) and **reference files** (read-only,
   including `git show origin/feat/mcp-write-tools:<path>`).
4. Section 3's interface contract, for Phase 3 tasks.
5. Verification to run: `cargo check --manifest-path backend/Cargo.toml --all-targets`.
   Run `cargo fmt` on owned files only. Say: "Ignore errors in files you
   don't own; list them in your report."
6. The required report: files changed, a summary of each change, the
   verification output, and any deviation from the spec with its reason.
   Workers must not claim success without the command output.

The orchestrator does not trust a worker report until it has re-run the
gate itself.

## 7. Stop conditions (orchestrator returns to the user)

Stop and ask the user if any of these happens:

- the baseline test run is red;
- a needed change would touch `domain`, `app`, `infra` or `migrations`;
- REST JSON or a REST status would change;
- an rmcp 3.10 API doesn't support the per-module router pattern;
- subagent spawning is unavailable;
- the same failure survives two fix attempts.
