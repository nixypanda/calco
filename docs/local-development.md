# Local Development

```bash
nix develop             # once; run just recipes inside it
just migrate-backend    # create data/calco.db; the backend fails without it
just dev                # backend on 3001, web on 1234
```

`just --list` shows every recipe. No Docker or database service is needed. For
a server, see [deployment.md](deployment.md).

## Database

One SQLite file, `data/calco.db` (gitignored), with `-wal` and `-shm` beside it.
Migrations are in `backend/migrations/` and never run at startup.

```bash
just db-shell           # sqlite3 with headers and helper views
just db-reset           # delete the DATABASE_URL file and re-migrate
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

## Environment

The dev recipes set `DATABASE_URL=sqlite://data/calco.db` when it's unset. An
exported value (shell, direnv, IDE) wins and must be a `sqlite:` URL. `.env`
files aren't needed. Optional, with defaults:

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

Unauthenticated probe of the MCP endpoint against a running backend. With no
bearer key this must return `401` with `WWW-Authenticate: Bearer`:

```bash
curl -i -X POST http://localhost:3001/api/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
```

## Web

```bash
just dev-frontend
just build-frontend
cd frontend-web && API_TARGET=http://localhost:3001 npm run dev -- --host 127.0.0.1 --port 1235
```

The checks to run before committing are in the root `AGENTS.md`.

## iOS and iPadOS

```bash
just dev-frontend-ios mini         # iPhone 13 mini simulator
just dev-frontend-ipados air       # iPad Air 11-inch (M4)
just build-frontend-ios-ipa        # signed Release .ipa
just format-frontend-ios           # also in just format/check
just check-frontend-ios-lint       # separate gate
just test-ios-scripts              # design-scale and helper-script checks; in just test/check
```

These don't start the backend; run `just dev-backend` first. More in the
[native README](../frontend-ios/README.md).

## README screenshots

```bash
just screenshots          # web and iOS
just screenshots --web    # or --ios
```

The command starts its own backend and web server on free ports, with a temporary
database and made-up demo data, so your dev database and simulators are not
touched. The iOS side runs `CalCoReadmeUITests` on a temporary iPhone 13 mini
simulator; its first build takes several minutes. Web and iOS images have the
same size, in `light/` and `dark/` folders under `docs/images/readme/`.

It needs Chrome or Chromium (`CHROME=/path/to/chrome` if it isn't found), Xcode,
and a working AI provider for the chat shots. That provider is the one in
`CALCO_CONFIG_FILE`, as for `just dev-backend`.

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
(`backend/src/assistant/app/chat/mod.rs`), not by this pipeline.

## Imports

Catalog imports are CLI tools under `tools/importers/`. A MyFitnessPal diary is
imported by an AI agent with `skills/import-myfitnesspal/`. See [imports.md](imports.md).
