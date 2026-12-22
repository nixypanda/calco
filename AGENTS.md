# Agent Configuration

## Codebase Shape

- Backend: Rust 2024, axum, sqlx, SQLite (`backend/`, see `backend/AGENTS.md`).
- Web frontend: Elm 0.19.2, elm-ui, elm-test (`frontend-web/`, see
  `frontend-web/AGENTS.md`).
- Native frontend: SwiftUI + TCA for iOS/iPadOS (`frontend-ios/`, see
  `frontend-ios/AGENTS.md`).
- Database: SQLite file at `data/calco.db`
  (`DATABASE_URL=sqlite://data/calco.db?mode=rwc`); migrations in
  `backend/migrations/sqlite/`, applied with `just migrate-backend`. No Docker
  or database service.
- Commands are `just` recipes. Enter `nix develop` once and run `just ...`
  inside that persistent development shell.

## Common Commands

```bash
just migrate-backend                # create/apply the SQLite dev DB
just dev                            # backend + web frontend
just test                           # backend + web frontend + SQLite tooling tests
just test-backend                   # cargo test, no database service needed
just test-frontend                  # or: cd frontend-web && elm-test
just test-frontend-ios              # native unit tests (needs Xcode; not in `just test`)
just build
```

See `docs/testing.md` for test layout and the keep/delete bar, and
`docs/local-development.md` for environment setup.

## Family Design

The design language shared with StepCo and StretchCo, and the Ringo mascot, live in
the sibling `../co-design/` repo: `design-spec.md` and `ringo-spec.md`. Change
shared rules there; CalCo's own decisions stay in this repo.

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
