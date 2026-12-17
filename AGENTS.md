# Agent Configuration

## Codebase Shape

- Backend: Rust 2024, axum, sqlx, dual-engine SQLite/PostgreSQL (`backend/`, see
  `backend/AGENTS.md`).
- Web frontend: Elm 0.19.2, elm-ui, elm-test (`frontend-web/`, see
  `frontend-web/AGENTS.md`).
- Native frontend: SwiftUI + TCA for iOS/iPadOS (`frontend-ios/`, see
  `frontend-ios/AGENTS.md`).
- Database: SQLite dev file at `data/calco.db`
  (`DATABASE_URL=sqlite://data/calco.db?mode=rwc`); SQLite baseline migrations
  in `backend/migrations/sqlite/`, applied with `just migrate-backend`.
  Postgres migrations remain in `backend/migrations/postgres/` for the default
  Postgres engine, validation tooling, and production until cleanup; legacy
  Postgres recipes still need a manually started local PostgreSQL.
- Commands are `just` recipes. Enter `nix develop` once and run `just ...`
  inside that persistent development shell.

## Common Commands

```bash
just migrate-backend                # create/apply the SQLite dev DB (no Docker)
just dev                            # SQLite backend + web frontend (no Docker)
just test                           # backend + web frontend tests
just test-backend                   # both engines sequentially until cleanup
just test-backend-sqlite            # SQLite suite, no database service needed
just test-frontend                  # or: cd frontend-web && elm-test
just build
```

Dev recipes run the backend on SQLite explicitly
(`--no-default-features --features engine-sqlite`) against
`sqlite://data/calco.db?mode=rwc`; the Cargo default feature stays
`engine-postgres` until cleanup. See `docs/testing.md` for test layout and the
keep/delete bar, and `docs/local-development.md` for environment setup.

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
