# Local Development

This is a Nix-based project. Enter the development shell once and run repository
`just` recipes inside it:

```bash
nix develop
just <recipe>
```

For production/host setup, see [deployment.md](deployment.md).

For a first run, apply the SQLite dev migrations and start both servers:

```bash
nix develop
just migrate-backend    # or: just db-reset
just dev
```

No Docker or database service is needed for local development. The dev
database is the gitignored SQLite file `data/calco.db` (with `-wal`/`-shm`
sidecars).

## Local Services

The dev database is the local SQLite file. Apply migrations:

```bash
just migrate-backend
```

Reset the SQLite dev data (deletes only `data/calco.db`, its sidecars, then
re-applies migrations):

```bash
just db-reset
```

Open the SQLite shell with readable headers and session-local helper views:

```bash
just db-shell
```

Convert a UUID to a SQLite BLOB literal (or reverse with `--reverse`):

```bash
just db-id 0198c2e4-7a1b-7c3d-9e2f-112233445566
just db-id --reverse "X'0198C2E47A1B7C3D9E2F112233445566'"
```

Convert an RFC 3339 timestamp to integer UTC microseconds (or reverse):

```bash
just db-ts 2026-12-15T09:30:05.123456Z
just db-ts --reverse 1797327005123456
```

`db-ts` matches the backend's chrono RFC 3339 parser for lowercase `t`/`z`
and `T`/`Z`/space separators, and normalizes `:60` leap seconds like chrono;
fractional seconds are 1-6 digits and supported years are 0001-9999.

Move personal dev Postgres data into a fresh `data/calco.db`:

```bash
just import-dev-db
```

`import-dev-db` reads the Postgres `calco` database only through a read-only
`pg_dump`, restores into a temporary scratch database `calco_dev_restore`
(always dropped afterward), and writes a fresh `data/calco.db`. It refuses to
overwrite an existing target or scratch database. Never write to the Postgres
`calco` database (no migrations, restores, `psql` writes, or test fixtures):
only read-only dumps and read-only count queries may touch it.

Legacy Postgres validation and test recipes (`validation-*`, `phase6-check`,
`test-backend-pg`, `test-importers-e2e`) still need a manually started local
PostgreSQL until cleanup, for example `docker compose up -d`; they do not use
the SQLite dev database.

## Environment

Required environment (the dev recipes supply this default explicitly):

```text
DATABASE_URL=sqlite://data/calco.db?mode=rwc
```

Untracked `.env` and `backend/.env` files may still contain the old
Postgres `DATABASE_URL` lines; those are obsolete for development
(`just dev`, `just migrate-backend`, `just db-reset`, and `just dev-backend`
use SQLite). Remove those lines or update them to
`DATABASE_URL=sqlite://data/calco.db?mode=rwc`. Dev recipes explicitly refuse
any non-`sqlite:` `DATABASE_URL` exported by your shell, direnv, or IDE before
running `sqlx` or `cargo`, so a stale exported Postgres URL cannot redirect
them to `calco`.

Optional environment:

```text
APP_HOST=0.0.0.0
APP_PORT=3001
SESSION_COOKIE_NAME=calco_session
SESSION_COOKIE_SECURE=false
SESSION_TTL_SECONDS=604800
CORS_ALLOWED_ORIGINS=http://localhost:1234
MCP_ALLOWED_HOSTS=localhost,127.0.0.1,[::1]
```

`MCP_ALLOWED_HOSTS` defaults to those loopback authorities; set it explicitly
when connecting to `/api/mcp` through a non-loopback hostname or proxy. It
accepts comma-separated `host` or `host:port` values, not URLs. The backend
parses these variables through `load_env` into `EnvSourceConfig`
(`backend/src/config/source/env.rs`).

Barcode misses require outbound HTTPS access to
`https://world.openfoodfacts.org`. The endpoint is currently fixed in the
backend; no API key or additional environment variable is required. Requests
use a 3-second connection timeout, an 8-second overall timeout, and accept at
most a 1 MiB response. Local barcode hits do not make an OFF request.

Untracked `.env` files should not be needed for the SQLite dev recipes; update
or remove them if they still point at Postgres.

## Backend

Run:

```bash
just migrate-backend
just dev-backend
```

The backend listens on port `3001` by default and uses
`sqlite://data/calco.db?mode=rwc` unless `DATABASE_URL` is overridden.

Build:

```bash
just build-backend
```

Test:

```bash
just test-backend-sqlite   # no database service needed
just test-backend-pg       # needs a manually started local PostgreSQL until cleanup
just test-backend          # runs both engines sequentially until cleanup
```

Unauthenticated probe of the MCP endpoint against a running backend. With no
bearer key this must return `401` with `WWW-Authenticate: Bearer`:

```bash
curl -i -X POST http://localhost:3001/api/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
```

See [testing.md](testing.md) for integration tests and coverage.

## Frontend

The active frontend is the Elm app in `frontend-web/`.

Run:

```bash
just dev-frontend
```

By default this serves `http://localhost:1234` and proxies `/api/*` to
`http://localhost:3001`. Override the API target and port directly with Vite:

```bash
cd frontend-web
API_TARGET=http://localhost:3001 npm run dev -- --host 127.0.0.1 --port 1235
```

Build:

```bash
just build-frontend
```

Test:

```bash
just test-frontend
```

Format and review:

```bash
just format-frontend
just check-frontend-review
just check-frontend-line-length
```

### Native client (iOS / iPadOS)

The SwiftUI client lives in `frontend-ios/`. Common recipes:

```bash
just dev-frontend-ios mini         # iPhone 13 mini simulator
just dev-frontend-ipados air       # iPad Air 11-inch (M4) simulator
just build-frontend-ios-ipa        # signed Release .ipa
just format-frontend-ios           # SwiftFormat (also part of just format/check)
just check-frontend-ios-lint       # SwiftLint (separate gate)
```

These recipes do not start the database or backend. `Debug` builds talk to
`http://localhost:3001`, so run `just dev-backend` first. See
[frontend-ios/README.md](../frontend-ios/README.md) for device labels,
simulator overrides, signing, the package-macro policy, and UI tests.

## README screenshots

The feature screenshots in `docs/images/readme/` are generated from the local
development database. Start the app with `just dev`, then run:

```bash
just screenshots
```

The capture script drives Chrome through the DevTools protocol, captures the
same states in light and dark mode, and writes them to `light/` and `dark/`
subdirectories. It expects Chrome or Chromium; set `CHROME=/path/to/chrome` if
it cannot find one. Use `CALCO_URL` to capture from a different frontend
address and `CALCO_SCREENSHOT_DATE` to choose the diary date used in the shots.

## Database Migrations

Migrations live in:

```text
backend/migrations/sqlite    # SQLite baseline used by dev
backend/migrations/postgres  # Postgres engine / validation recipes until cleanup
```

Run dev migrations separately from app startup:

```bash
just migrate-backend
```

The SQLite migration set is the baseline in
`backend/migrations/sqlite/0001_baseline.sql`, applied by `sqlx migrate run
--source backend/migrations/sqlite` from the repository root and recorded in
`_sqlx_migrations`. The Postgres migration tree remains for the Postgres engine
and validation tooling until cleanup; those recipes still require a manually
started local PostgreSQL service.

## Internationalization

Frontend copy is translated at compile time via
[i18n-to-elm](https://github.com/dragonwasrobot/i18n-to-elm) (pinned to `v0.5.0`).

- `frontend-web/i18n/*.json` are the hand-edited per-locale sources: one flat
  object of strict PascalCase keys, with `{0}`, `{1}` holes for interpolation.
  Supported locales are `en_US` and `hi_IN`, stored in `en_US.json` and
  `hi_IN.json`. Add the same key to every locale file when adding copy.
- `frontend-web/generated/Translations/` is generated Elm for those locales
  (`EnUs.elm`, `HiIn.elm`, `Ids.elm`, `Util.elm`). It is **committed** and must
  never be hand-edited or reformatted.
- Regenerate after editing any JSON:

  ```bash
  just i18n
  ```

  The recipe builds and caches the `i18n2elm` escript on first run (needs
  network once), then runs offline.

- Render strings through the `I18n.t` seam in `frontend-web/src/I18n.elm`:

  ```elm
  import I18n
  import Translations.Ids exposing (TranslationId(..))

  Element.text (I18n.t env.language TidNavDiary)
  Element.text (I18n.t env.language (TidTitleAddToMealSlot (MealSlot.label env.language slot)))
  ```

  Note: Elm imports `TranslationId(..)`, not individual constructors. Use
  `I18n.en` only for strings produced outside the render path, such as messages
  computed during `update`.

The default language is `en_US`. The Settings page and the signed-out auth
chrome switch between English and Hindi, and the selected locale is persisted in
`localStorage` as `en_US` or `hi_IN`; an unknown persisted value falls back to
`en_US`. The document `lang` attribute follows the selected locale as `en-US` or
`hi-IN`, and unavailable storage falls back to `en_US` without blocking boot.
The `generated/` directory is a second Elm source directory and is excluded from
`elm-format` and `elm-review`; `src`/`tests` stay formatted normal Elm.
Assistant output language is handled
separately in the backend system prompt
(`backend/src/assistant/infra/food_draft/prompt.rs`), not by this pipeline.

## Verification

```bash
just test               # backend + web frontend
just build-frontend
just test-ios-scripts   # native helper-script tests; no simulator/signing changes
```

Web frontend quality gates are listed in the root `AGENTS.md`.

## Import Operations

Catalog and personal-data imports are CLI tools under `tools/importers/`. See
[imports.md](imports.md) and [personal-data-import.md](personal-data-import.md).
