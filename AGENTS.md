# Agent Configuration

## Codebase Shape

- Backend: Rust 2024, axum, sqlx, PostgreSQL (`backend/`, see `backend/AGENTS.md`).
- Web frontend: Elm 0.19.2, elm-ui, elm-test (`frontend-web/`, see
  `frontend-web/AGENTS.md`).
- Native frontend: SwiftUI + TCA for iOS/iPadOS (`frontend-ios/`, see
  `frontend-ios/AGENTS.md`).
- Database: PostgreSQL via `docker-compose.yml`; Postgres migrations in
  `backend/migrations/postgres/` (SQLite baseline in `backend/migrations/sqlite/`),
  applied explicitly with `just migrate-backend`.
- Commands are `just` recipes. Enter `nix develop` once and run `just ...`
  inside that persistent development shell.

## Common Commands

```bash
just db-up && just db-wait          # PostgreSQL for dev and backend tests
just dev                            # DB + backend + web frontend
just test                           # backend + web frontend tests
just test-backend                   # or: cd backend && cargo test
just test-frontend                  # or: cd frontend-web && elm-test
just build
```

The backend requires `DATABASE_URL` and connects to PostgreSQL before serving.
See `docs/testing.md` for test layout and the keep/delete bar, and
`docs/local-development.md` for environment setup.

## Frontend Quality Gates

Run these in order before committing web frontend changes:

```bash
just check-frontend-line-length
just check-frontend-review
just test-frontend
just format-frontend
```

## Native iOS UI Tests

Never run the full native UI suite, including for final acceptance or
milestone checks. Select individual test methods with `--only-testing` (or
`-only-testing:` for direct `xcodebuild`), on one relevant simulator by
default. This overrides any full-suite instruction elsewhere. Details are in
`frontend-ios/AGENTS.md`.
