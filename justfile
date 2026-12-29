# CalCo — Command runner
#
# Enter `nix develop` once, then run `just <command>`. StretchCo's justfile has
# the same sections and shared recipe names; keep them in step.

set shell := ["bash", "-euo", "pipefail", "-c"]

default_database_url := "sqlite://data/calco.db"
default_calco_config_file := justfile_directory() + "/assistant-config/opencode-go.toml"

# --- Everything ---

default:
    @just --list

# Enter the reproducible development environment.
shell:
    nix develop

# Start the backend and frontend development servers (run
# `just migrate-backend` once first).
dev:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "Starting backend and frontend..."
    just dev-backend &
    just dev-frontend &
    wait

# Build all projects.
build: build-backend build-frontend

# Run all tests.
test: test-backend test-core test-frontend test-sqlite-tools test-mfp-import test-ios-scripts

# Format all source files in place.
format: format-backend format-core format-frontend format-frontend-ios

# Check the backend, web frontend, and native Swift formatting.
check: check-backend check-core check-frontend check-frontend-ios-format test-ios-scripts

# Run all coverage reports.
coverage: coverage-backend coverage-frontend

# --- Database ---

# Run backend migrations. This is the only step that
# creates the database file; the backend fails without it.
migrate-backend:
    mkdir -p data
    sqlx database create --no-dotenv --database-url "${DATABASE_URL:-{{ default_database_url }}}"
    sqlx migrate run --source backend/migrations --no-dotenv --database-url "${DATABASE_URL:-{{ default_database_url }}}"

# Reset the SQLite database behind DATABASE_URL (default: the dev database):
# delete the file and its sidecars, then re-run migrations.
db-reset:
    #!/usr/bin/env bash
    set -euo pipefail
    file="$(just db-file)"
    echo "Resetting SQLite database at $file"
    rm -f "$file" "$file-wal" "$file-shm" "$file-journal"
    just migrate-backend

# Open a readable SQLite shell with helper views for the database.
db-shell:
    sqlite3 -init tools/sqlite/shell-init.sql "$(just db-file)"

# Print the file behind DATABASE_URL. Fails rather than guessing, because
# db-reset deletes whatever this prints.
[private]
db-file:
    #!/usr/bin/env bash
    set -euo pipefail
    url="${DATABASE_URL:-{{ default_database_url }}}"
    case "$url" in
        *:memory:* | *mode=memory*) file="" ;;
        sqlite://*) file="${url#sqlite://}" ;;
        sqlite:*) file="${url#sqlite:}" ;;
        *) file="" ;;
    esac
    file="${file%%\?*}"
    if [ -z "$file" ]; then
        echo "DATABASE_URL is not a SQLite file URL" >&2
        exit 1
    fi
    printf '%s\n' "$file"

# Convert a UUID to a SQLite BLOB literal (or reverse with --reverse).
[positional-arguments]
db-id *ARGS:
    @python3 tools/sqlite/db_helpers.py id "$@"

# Convert an RFC 3339 timestamp to Unix microseconds (or reverse with --reverse).
[positional-arguments]
db-ts *ARGS:
    @python3 tools/sqlite/db_helpers.py ts "$@"

# Test the one-off admin merge script (also part of `test-sqlite-tools`).
test-merge-admin:
    python3 -m unittest discover -s tools/sqlite/tests -p 'test_merge_admin.py'

# Run the SQLite tooling tests, including the admin merge script.
test-sqlite-tools:
    python3 -m unittest discover -s tools/sqlite/tests -p 'test_*.py'

# --- Backend ---

# Run the backend in development mode against the SQLite dev database.
dev-backend:
    mkdir -p data
    DATABASE_URL="${DATABASE_URL:-{{ default_database_url }}}" \
        CALCO_CONFIG_FILE="${CALCO_CONFIG_FILE:-{{ default_calco_config_file }}}" \
        cargo run --manifest-path backend/Cargo.toml

# Build the backend.
build-backend:
    cargo build --manifest-path backend/Cargo.toml

# Run backend tests (SQLite; no database service or DATABASE_URL needed).
test-backend:
    cargo test --manifest-path backend/Cargo.toml --locked

# Format backend Rust sources.
format-backend:
    cargo fmt --manifest-path backend/Cargo.toml --all

# Run all backend checks.
check-backend: check-backend-format test-backend

check-backend-format:
    cargo fmt --manifest-path backend/Cargo.toml --all --check

# Run backend coverage.
coverage-backend:
    cargo llvm-cov --manifest-path backend/Cargo.toml

# --- Web frontend ---

# Start the web frontend development server.
[working-directory("frontend-web")]
dev-frontend-web: build-web-core
    npm run dev

# Backwards-compatible alias for `dev-frontend-web` (the web dev server).
dev-frontend: dev-frontend-web

# Build the frontend.
[working-directory("frontend-web")]
build-frontend: build-web-core
    npm run build

# Run frontend tests.
[working-directory("frontend-web")]
test-frontend: build-web-core
    elm-test

# Format frontend Elm sources.
[working-directory("frontend-web")]
format-frontend:
    elm-format --yes src tests

# Run all frontend checks.
check-frontend: check-frontend-format check-frontend-line-length check-frontend-review build-frontend test-frontend

check-frontend-format:
    elm-format --validate frontend-web/src frontend-web/tests

check-frontend-line-length:
    @if rg -n '.{101,}' frontend-web/src frontend-web/tests; then \
        echo "Elm lines above 100 columns found."; \
        exit 1; \
    else \
        echo "Elm line length check passed."; \
    fi

[working-directory("frontend-web")]
check-frontend-review: test-frontend-review-rules
    elm-review

# Run the tests of the local elm-review rules.
[working-directory("frontend-web/review")]
test-frontend-review-rules:
    elm-test

# Run frontend coverage.
[working-directory("frontend-web")]
coverage-frontend:
    npx --no-install elm-coverage src --tests tests --silent --elm-test "$(command -v elm-test)"

# Regenerate frontend-web/generated/Translations from frontend-web/i18n/*.json.
i18n: i18n2elm
    mkdir -p frontend-web/generated
    cd frontend-web/generated && ../../.cache/i18n2elm/i18n2elm ../i18n

# Build and cache the i18n2elm escript from the pinned upstream release.
[private]
i18n2elm:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ ! -x .cache/i18n2elm/i18n2elm ]; then
        rm -rf .cache/i18n-to-elm
        git clone --depth 1 --branch v0.5.0 \
            https://github.com/dragonwasrobot/i18n-to-elm.git .cache/i18n-to-elm
        # The pinned nixpkgs ships Elixir 1.20.0-rc.6, but the tool's `~> 1.20`
        # requirement rejects pre-releases. Relax it so the RC is accepted.
        perl -0pi -e 's/\@elixir_version "~> 1\.20"/\@elixir_version ">= 1.20.0-rc.0"/' \
            .cache/i18n-to-elm/mix.exs
        (cd .cache/i18n-to-elm && MIX_ENV=prod mix do deps.get, build)
        mkdir -p .cache/i18n2elm
        cp .cache/i18n-to-elm/i18n2elm .cache/i18n2elm/
    fi

# Retake the README screenshots (--web or --ios for one side only).
screenshots *ARGS:
    node docs/scripts/capture-readme-screenshots.mjs {{ARGS}}

# Check skeleton layout stability (run `just dev` first; Phone/report-only by
# default). Set CALCO_* credentials and pass flags through, e.g.
#   just check-skeleton-layout --viewport desktop
check-skeleton-layout *ARGS:
    node docs/scripts/check-skeleton-stability.mjs {{ARGS}}

# --- Shared app core ---

# Run the app core tests.
test-core:
    cargo test --manifest-path frontend-core/Cargo.toml --locked

# Format the app core sources.
format-core:
    cargo fmt --manifest-path frontend-core/Cargo.toml --all

# Check the app core formatting and run its tests.
check-core: test-core
    cargo fmt --manifest-path frontend-core/Cargo.toml --all -- --check

# `--all-features` would let `wasm-opt` write a format that browsers can't read yet.
#
# Build the shared Rust core for the web app: WebAssembly, and the Elm types that cross the bridge.
[working-directory("frontend-core")]
build-web-core:
    cargo run --quiet --features facet_typegen --bin elm_typegen --target-dir target/typegen \
        -- ../frontend-web/core/elm
    cargo rustc --quiet --lib --release --crate-type cdylib --target wasm32-unknown-unknown \
        --target-dir target/web
    wasm-bindgen --target web --no-typescript --out-dir ../frontend-web/core/wasm \
        target/web/wasm32-unknown-unknown/release/calco_core.wasm
    wasm-opt -Oz --enable-bulk-memory --enable-multivalue --enable-mutable-globals \
        --enable-nontrapping-float-to-int --enable-reference-types --enable-sign-ext \
        ../frontend-web/core/wasm/calco_core_bg.wasm \
        -o ../frontend-web/core/wasm/calco_core_bg.wasm

# --- Native frontend ---

# Build the shared Rust core as the Swift package the iOS app links.
build-ios-core *ARGS:
    python3 frontend-ios/scripts/build_core.py {{ARGS}}

# Build and run the native iOS app on the iPhone 13 mini (mini).
dev-frontend-ios LABEL: (build-ios-core "--simulator-only")
    python3 frontend-ios/scripts/dev_simulator.py ios {{quote(LABEL)}}

# Build and run the native iPadOS app on the iPad Air 11-inch (M4) (air).
dev-frontend-ipados LABEL: (build-ios-core "--simulator-only")
    python3 frontend-ios/scripts/dev_simulator.py ipados {{quote(LABEL)}}

# Build the signed Release .ipa for real devices (team CR2269QVDK).
[positional-arguments]
build-frontend-ios-ipa *ARGS: build-ios-core
    python3 frontend-ios/scripts/build_ipa.py "$@"

# Run the native design-system source checks and helper-script tests (no Xcode needed).
test-ios-scripts:
    python3 -m unittest discover -s frontend-ios/scripts -p 'test_*.py' -v

# Run native unit tests on the iPhone mini (options: ipados:air, --only-testing SUITE, --raw).
[positional-arguments]
test-frontend-ios *ARGS: (build-ios-core "--simulator-only")
    python3 frontend-ios/scripts/unit_test.py "$@"

# Run native critical UI journeys, one isolated fixture per shard.
[positional-arguments]
test-frontend-ios-ui +ARGS: (build-ios-core "--simulator-only")
    python3 frontend-ios/scripts/ui_test.py "$@"

# Run native critical UI journeys on the iPhone mini, then the iPad Air.
[positional-arguments]
test-frontend-ios-ui-all *ARGS: (build-ios-core "--simulator-only")
    python3 frontend-ios/scripts/ui_test.py ios:mini ipados:air "$@"

# Format native Swift sources with SwiftFormat (120-character wrapping width).
format-frontend-ios:
    swiftformat frontend-ios --config .swiftformat

# Check native Swift formatting without changing files.
check-frontend-ios-format:
    swiftformat frontend-ios --config .swiftformat --lint

# Lint native Swift sources with the configured SwiftLint rules (no source changes).
check-frontend-ios-lint:
    DEVELOPER_DIR="${CALCO_XCODE_DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}" PATH="/usr/bin:$PATH" swiftlint lint --config .swiftlint.yml --strict

# Advisory unused-code audit; builds iOS indexes without running tests.
scan-frontend-ios-unused *ARGS: (build-ios-core "--simulator-only")
    python3 frontend-ios/scripts/scan_unused.py {{ARGS}}

# --- Import tools ---

# Lint and type-check data-source import tools.
[working-directory("tools/importers/data-sources")]
check-data-sources:
    uv run ruff check .
    uv run ty check .

# Dry-run IFCT and INDB fetching to verify the importer CLI.
[working-directory("tools/importers/data-sources")]
dry-run-data-sources:
    CALCO_DATA_DIR=/tmp/calco-import-dry-run uv run python -m calco_import --dry-run fetch ifct
    CALCO_DATA_DIR=/tmp/calco-import-dry-run uv run python -m calco_import --dry-run fetch indb

# Test the MyFitnessPal import skill's scripts with made-up data.
[working-directory("skills/import-myfitnesspal/tests")]
test-mfp-import:
    python3 -m unittest test_scripts

# Run the MyFitnessPal import skill against a real backend and a throwaway database.
test-mfp-import-e2e:
    python3 -W ignore::ResourceWarning tools/importers/tests/test_mfp_import_skill.py

# Run the SQLite end-to-end catalog import and Python tooling hygiene tests.
# Uses temporary SQLite files; requires the Rust toolchain and uv.
test-importers-e2e:
    python3 tools/importers/tests/test_import_pipeline.py
    python3 tools/importers/tests/test_tooling_hygiene.py
