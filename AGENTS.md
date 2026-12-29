# Agent Configuration

CalCo: Rust backend, Elm web app and SwiftUI iOS app on a shared Rust (Crux) core, SQLite.

## Shared conventions

Rules shared with StretchCo and StepCo live in the sibling repo `../co-design`
(`/Users/nixypanda/Documents/wellbeing/co-design`; use the absolute path from a
worktree). It isn't on GitHub. **If it's missing, stop and ask; don't guess.**

| Working on | Read |
|---|---|
| backend | `co-design/backend.md`, `backend/AGENTS.md`, then `docs/backend.md` |
| web | `co-design/web.md`, `frontend-web/AGENTS.md`, then `docs/frontend.md` |
| iOS | `co-design/ios.md`, `frontend-ios/AGENTS.md`, then `docs/ios-design.md` |
| tests | `co-design/testing.md`, then `docs/testing.md` |
| anything visual | `co-design/design-spec.md`, `co-design/ringo-spec.md` |
| shared app core | `frontend-core/README.md` |
| importers, database tools | `tools/AGENTS.md` |

Change a shared rule there; CalCo's own decisions stay here.

## Must follow

- **Ask the user before running the full native UI suite**, every time, even
  for final acceptance or a milestone; never start it on your own. A full
  iPhone run keeps the Mac at full load for about 5 minutes. Without a yes,
  select individual methods with `--only-testing`, on one simulator by default.
  This overrides any full-suite instruction elsewhere.
- **Never edit an applied migration**; add a new one.
- Ids are 16-byte `BLOB`s, timestamps integer microseconds, dates
  `YYYY-MM-DD` text.
- Dependencies point `api/http -> app -> domain`, with `infra -> domain` ports.
  Repositories persist; business verbs live in domain and app.
- Food logs snapshot nutrients when logged. Summaries read
  `food_log_nutrients`, never current catalog nutrients.
- Don't add replay protection to new write paths
  ([decision](docs/decisions/2026-11-20-no-replay-protection.md)).
- Web and iOS: pages draw the core's view and send it events; what the app does
  lives in `frontend-core/`. iOS: no `Feature`/`View` suffixes.
- Keep a test only if it proves a contract, a non-trivial branch, a race, a
  security rule, validation, or an effect. Don't restate code.

## Commands

Run `nix develop` once, then use `just` inside that shell. The dev database is
a file (`DATABASE_URL=sqlite://data/calco.db`); there is no database service.

```bash
just migrate-backend       # create/apply the SQLite dev DB
just dev                   # backend (3001) + web (1234)
just test                  # backend, web, SQLite tooling, iOS source checks
just test-backend
just test-frontend
just test-frontend-ios     # needs Xcode; not in `just test`
just build
```

Before committing web changes, in this order:

```bash
just check-frontend-line-length
just check-frontend-review
just test-frontend
just format-frontend
```
