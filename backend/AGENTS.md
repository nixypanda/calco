# Backend Agent Instructions

This directory contains the Rust backend. Also read the repository root
`AGENTS.md` and `../docs/backend.md` before changing backend behavior.

## Shape

- Rust 2024 service using axum, sqlx, and PostgreSQL.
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

## Migrations

Migrations live in `migrations/postgres/` (SQLite baseline in
`migrations/sqlite/`) and are applied explicitly with `just migrate-backend`.

## Tests

Unit tests are inline under `#[cfg(test)] mod tests` with manual mock
repositories. Integration suites live in `tests/suites/`, compiled into the
single `all` test target, and use `#[sqlx::test]` against PostgreSQL
(`just db-up && just db-wait`; `DATABASE_URL` defaults to
`postgres://calco:calco@localhost:5432/calco`).

```bash
just test-backend
cd backend && cargo test --test all product_lifecycle   # one suite
cd backend && cargo test journal::food_log::domain      # one module's unit tests
```

See `../docs/testing.md` for the keep/delete bar.
