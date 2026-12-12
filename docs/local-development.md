# Local Development

This is a Nix-based project. Enter the development shell once and run repository
`just` recipes inside it:

```bash
nix develop
just <recipe>
```

For production/host setup, see [deployment.md](deployment.md).

For a first run, start PostgreSQL under [Local Services](#local-services),
apply migrations and start the backend under [Backend](#backend), then start
the frontend under [Frontend](#frontend).

## Local Services

Start PostgreSQL:

```bash
just db-up
just db-wait
```

Stop PostgreSQL:

```bash
just db-down
```

Reset PostgreSQL data:

```bash
just db-reset
```

Open psql:

```bash
just db-shell
```

## Environment

Required environment:

```text
DATABASE_URL=postgres://calco:calco@localhost:5432/calco
```

Optional environment:

```text
APP_HOST=0.0.0.0
APP_PORT=3001
SESSION_COOKIE_NAME=calco_session
SESSION_COOKIE_SECURE=false
SESSION_TTL_SECONDS=604800
CORS_ALLOWED_ORIGINS=http://localhost:1234
MCP_ALLOWED_HOSTS=localhost,127.0.0.1,[::1]
PUBLIC_BASE_URL=http://localhost:3001
OAUTH_CLIENT_METADATA_HOSTS=opencode.ai
```

`MCP_ALLOWED_HOSTS` defaults to those loopback authorities; set it explicitly
when connecting to `/api/mcp` through a non-loopback hostname or proxy. It
accepts comma-separated `host` or `host:port` values, not URLs. The backend
parses these variables through `load_env` into `EnvSourceConfig`
(`backend/src/config/source/env.rs`).

`PUBLIC_BASE_URL` enables MCP OAuth sign-in (see
[deployment.md](deployment.md) for the exact rules); unset or empty disables
it. Locally, `http` is accepted only for loopback hosts, and the value must
include the backend port users actually connect to, as in the example
above. `OAUTH_CLIENT_METADATA_HOSTS` defaults to `opencode.ai` when unset
or empty; only clients whose metadata document is on a listed host can sign
in. Note that the Vite dev server proxies only `/api/*` to the backend, so
the `/.well-known/...` discovery documents are served by the backend
directly (for example `http://localhost:3001/.well-known/...`), not through
`http://localhost:1234`. The normal `just migrate-backend` step applies the
OAuth authorization-code migration.

Barcode misses require outbound HTTPS access to
`https://world.openfoodfacts.org`. The endpoint is currently fixed in the
backend; no API key or additional environment variable is required. Requests
use a 3-second connection timeout, an 8-second overall timeout, and accept at
most a 1 MiB response. Local barcode hits do not make an OFF request.

`.env` sets `DATABASE_URL` for `cargo run`/`cargo test`. If another Postgres is
bound to port 5432 with different credentials, integration tests fail to
connect. Either stop the conflicting container or override `DATABASE_URL` per
command.

## Backend

Run:

```bash
DATABASE_URL=postgres://calco:calco@localhost:5432/calco just migrate-backend
DATABASE_URL=postgres://calco:calco@localhost:5432/calco just dev-backend
```

The backend listens on port `3001` by default.

Build:

```bash
just build-backend
```

Test:

```bash
just test-backend
```

MCP integration suites only (read + write; requires PostgreSQL, see above):

```bash
cargo test --manifest-path backend/Cargo.toml --test all mcp
```

OAuth integration suites only (requires PostgreSQL, see above):

```bash
cargo test --manifest-path backend/Cargo.toml --test all oauth
```

See [testing.md](testing.md) for the OAuth suites and harness.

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

### Native clients (iOS / iPadOS)

The native SwiftUI client lives in `frontend-ios/`. From the repository root:

```bash
just dev-frontend-web              # web (Vite) on localhost:1234
just dev-frontend                  # old name for the web dev server
just dev                           # DB + backend + web frontend (unchanged)

just dev-frontend-ios mini         # iPhone 13 mini (a booted device is reused)
just dev-frontend-ipados air       # iPad Air 11-inch (M4)

just build-frontend-ios-ipa        # signed Release .ipa (team CR2269QVDK)

just format-frontend-ios           # SwiftFormat formatting and cleanup
just check-frontend-ios-format     # read-only SwiftFormat lint
just check-frontend-ios-lint       # read-only SwiftLint checks (separate gate)
```

`build-frontend-ios-ipa` writes `frontend-ios/build/ipa/CalCo.ipa` (and the
matching `.xcarchive`). It always uses automatic signing with the Crocodile Pie
personal team (`CR2269QVDK`); the Xcode account must be able to create or
download the provisioning profile. See
[frontend-ios/README.md](../frontend-ios/README.md#build-an-installable-ipa)
for the export-method and dry-run details.

SwiftFormat and SwiftLint are included in `nix develop`. SwiftFormat uses default
style rules with a 120-character wrapping width matching SwiftLint. The root
`.swiftformat` specifies the compiler version and excludes build products. Native
formatting is also included in `just format` and `just check`. SwiftLint remains a
separate check; `.swiftlint.yml` excludes build products and disables size/complexity
limits plus the trailing-comma and opening-brace rules that conflict with SwiftFormat.

Labels are exact; an unknown or unavailable label fails with a clear error
instead of falling back to another model. Point `CALCO_XCODE_DEVELOPER_DIR` at
another Xcode's `Contents/Developer` when a device needs a different runtime,
and use `CALCO_IOS_SIM_UDID=<UDID>` to pin a device when names collide. Set
`CALCO_DEV_IOS_DRY_RUN=1` to resolve and print the commands without changing
simulator state. See [frontend-ios/README.md](../frontend-ios/README.md) for
the full label list, simulator-safety details, and E2E/Test configuration.

These native recipes do not start the database or backend. `Debug` builds use
`http://localhost:3001`, so run `just dev-backend` first (and `just db-up` /
`just migrate-backend` when needed). The separate E2E/Test build uses
`http://127.0.0.1:3002` and is not launched by these recipes.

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
backend/migrations
```

Run migrations separately from app startup:

```bash
DATABASE_URL=postgres://calco:calco@localhost:5432/calco just migrate-backend
```

The current migration set is a squashed baseline. `just migrate-backend`
uses `sqlx migrate run --ignore-missing` and the baseline SQL is written to
tolerate local databases that already have the previous embedded schema, so
running it records the new baseline without recreating existing tables.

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

Reliable current checks:

```bash
just test
just test-backend
just test-frontend
just build-frontend
just test-ios-scripts   # native helper-script tests; no simulator/signing changes
```

Frontend quality gates, in order, before committing frontend changes:

```bash
just check-frontend-line-length
just check-frontend-review
just test-frontend
just format-frontend
```

## Import Operations

Imports are run from CLI tooling in two locations:

- **Data sources** (`tools/importers/data-sources/`) — public food datasets via the catalog import API.
- **Personal data** (`tools/importers/personal-data/`) — user data from other apps via user-facing APIs.

Public catalog imports require a running, migrated backend and an admin
`calco_session` token. To upload the existing processed merged catalog JSONL:

```bash
CALCO_API_URL=http://127.0.0.1:3001/api \
CALCO_SESSION_TOKEN=<admin_session_cookie_value> \
just -f tools/justfile data-sources-upload merged data
```

See [imports.md](imports.md) for full catalog workflows and
[personal-data-import.md](personal-data-import.md) for the MyFitnessPal import
workflow.
