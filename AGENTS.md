# Agent Configuration

## Current Codebase Shape

- Backend: Rust 2024, axum, sqlx, PostgreSQL migrations run with `sqlx-cli`.
- Frontend: Elm 0.19.2, elm-ui, elm-test.
- CLI: Rust 2024, clap, reqwest in `frontend-cli/`; package `calco-cli`,
  binary `calco`.
- Database: PostgreSQL via `docker-compose.yml`.
- Test runner commands are defined in `justfile`. Enter `nix develop` once and
  run `just ...` inside that persistent development shell.

## Backend Rust Tests

```bash
# Run all backend tests
cd backend && cargo test

# Run specific test
cd backend && cargo test test_log_food_success

# Run tests for a specific module
cd backend && cargo test nutrition::domain::food_log
```

### Via Nix + just

```bash
just test-backend
```

### Notes

- Backend tests are inline under `#[cfg(test)] mod tests { ... }`.
- Domain and application tests use manual mock repositories.
- Migrations live in `backend/migrations` and are run explicitly with
  `just migrate-backend`.

## Native iOS UI Tests

- Agents must run only focused UI journeys relevant to the change, never the
  full native UI suite, including for final acceptance or milestone checks.
- Every native UI test invocation must select individual test methods with
  `--only-testing` (or `-only-testing:` for direct `xcodebuild` commands).
  Do not select the entire test target or class, or enumerate all journeys.
- Use one relevant simulator by default; use both device families only when
  the change requires phone and tablet coverage. See `frontend-ios/AGENTS.md`.
- This policy takes precedence over full-UI-suite commands in README files,
  QA runbooks, and implementation plans. Native unit and script tests retain
  their existing verification requirements.

## Frontend Unit Tests

```bash
cd frontend-web && elm-test
```

### Via Nix + just

```bash
just test-frontend
```

### Notes

- Tests live in `frontend-web/tests/`.
- Elm tests run without a browser or network. Most are pure unit/property
  tests; UI tests may query rendered Elm output with `Test.Html.Query`.
- Don't add constructor or field-assignment tests; see `docs/testing.md` for
  the keep/delete bar.

### Frontend Quality Gates

Run these in order before committing frontend changes:

```bash
just check-frontend-line-length
just check-frontend-review
just test-frontend
just format-frontend
```

Run all tests:

```bash
just test
```

Or run the package commands directly:

```bash
cd backend && cargo test
cd frontend-web && elm-test
cd frontend-cli && cargo test
```

## CLI Tests And Quality

`frontend-cli/` is the Rust `calco-cli` package producing the `calco` binary.

```bash
just test-cli
just check-cli
```

### Notes

- CLI unit tests are inline in `frontend-cli/src/` and use the injected fakes
  plus loopback mock from `src/test_support.rs`; executable integration tests
  are in `frontend-cli/tests/` and run the built binary with process-isolated
  HOME/XDG, environment, stdin, and a finite loopback mock.
- Default tests must not require PostgreSQL, a real OS keyring, or external
  network access.
- `just check-cli` runs the format check, clippy with `-D warnings`, and tests.

## Build Commands

```bash
just build-backend
just build-frontend
just build-cli
just build
```

## Development Commands

```bash
just db-up
just db-wait
just dev-backend
just dev-frontend
```

`dev-backend` runs `cargo run --manifest-path backend/Cargo.toml`. The backend requires `DATABASE_URL` to be set and connects to PostgreSQL before serving.
