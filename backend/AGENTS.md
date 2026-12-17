# Backend Agent Instructions

This directory contains the Rust backend. Also read the repository root
`AGENTS.md` and `../docs/backend.md` before changing backend behavior.

## Shape

- Rust 2024 service using axum, sqlx, and a dual-engine persistence layer
  (SQLite dev file by default; Postgres default Cargo feature until cleanup).
- `src/lib.rs` is the app composition root (`AppState`, `build_app_state`,
  `build_router`).
- Code is organized by bounded context first, then layer:
  `auth/`, `catalog/`, `journal/`, `import/`, and `assistant/`.
- `infra` is always a directory with `mod.rs`. One database repository uses
  `infra/db.rs`; multiple repositories use `infra/db/` with one module per
  repository. Non-database adapters live under `infra/`.
- `api` is always a directory with `mod.rs`. A single HTTP surface uses
  `api/http.rs`; a split surface uses `api/http/` with a `mod.rs`. Bare
  `api.rs` files are not allowed.
- Normal dependency direction is:

```text
api/http -> app -> domain
infra/db -> domain ports
```

## Domain Rules

- Keep repository traits in `domain`; database repository implementations
  belong under `infra/db.rs` or `infra/db/`.
- Repositories are persistence/query ports, not business-action services. Use
  storage-shaped names such as `create`, `find_by_*`, `list_by_*`, `update`,
  and `delete`.
- Business decisions and state transitions belong in domain or app code before
  handing decided state to repositories.
- Food logs snapshot nutrients at log time. Summaries should read
  `food_log_nutrients`, not current catalog nutrients.
- Normal food-tracking data is keyed by `user_profiles.id`, not
  `identities.id`.
- The import repository is an exception for the import workflow. Do not use its
  patterns as precedent for normal domain repositories.

## Database Rules

- The dev database is the SQLite file `data/calco.db` (`DATABASE_URL=sqlite://data/calco.db?mode=rwc`). Dev recipes select the SQLite engine explicitly; the Cargo default feature remains `engine-postgres` until cleanup.
- ids are 16-byte BLOBs. Never compare them to text; use `X'…'` literals or `just db-id`. An empty result for a pasted id is a query bug until proven otherwise.
- timestamps are integer microseconds since epoch. Read with `datetime(x/1e6,'unixepoch','subsec')`; filter with `unixepoch('2026-12-01','subsec')*1000000`. Never compare timestamp columns to date strings.
- single writer: never hold a write transaction across an `await` on network I/O. (Single writer / single-writer/no-network-await rule.)

## Migrations

Migrations live in `migrations/postgres/` (SQLite baseline in
`migrations/sqlite/`) and are applied explicitly with `just migrate-backend`.
The default dev migration runs the SQLite baseline from the repo root against
`data/calco.db`; `just db-reset` recreates that file and `just db-shell` opens
it with helper views. The Postgres migration tree remains for the Postgres
engine and validation tooling until cleanup.

## Tests

Unit tests are inline under `#[cfg(test)] mod tests` with manual mock
repositories. Integration suites live in `tests/suites/`, compiled into the
single `all` test target, and use `#[sqlx::test]` against the engine selected by
the feature set:

- `just test-backend-pg` runs the default `engine-postgres` suite and needs a reachable local PostgreSQL.
- `just test-backend-sqlite` runs `--no-default-features --features engine-sqlite` and needs no database service.
- `just test-backend` runs both suites sequentially until cleanup.

```bash
just test-backend-pg
just test-backend-sqlite
just test-backend
cd backend && cargo test --test all product_lifecycle   # one suite
cd backend && cargo test journal::food_log::domain      # one module's unit tests
```

See `../docs/testing.md` for the keep/delete bar.
