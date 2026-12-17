# CalCo — Command runner
#
# Enter `nix develop` once, then run `just <command>`.

set shell := ["bash", "-euo", "pipefail", "-c"]

default_validation_database_url := "postgres://calco:calco@localhost:5432/calco_validation"
default_calco_config_file := justfile_directory() + "/assistant-config/opencode-go.toml"
validation_dir := justfile_directory() + "/data/validation"

default:
    @just --list

# Enter the reproducible development environment.
shell:
    nix develop

# Start the backend and frontend development servers.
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
test: test-backend test-frontend

# Format all source files in place.
format: format-backend format-frontend format-frontend-ios

# Check the backend, web frontend, and native Swift formatting.
check: check-backend check-frontend check-frontend-ios-format

# Run all coverage reports.
coverage: coverage-backend coverage-frontend

# Reset the SQLite dev database (delete the dev DB files and re-run migrations).
db-reset:
    if [[ "${DATABASE_URL:-sqlite://data/calco.db?mode=rwc}" != sqlite:* ]]; then echo "error: DATABASE_URL must start with sqlite: for dev recipes (refusing non-SQLite URL)" >&2; exit 1; fi
    rm -f data/calco.db data/calco.db-wal data/calco.db-shm data/calco.db-journal
    mkdir -p data
    just migrate-backend

# Open a readable SQLite shell with helper views for the dev database.
db-shell:
    sqlite3 -init tools/sqlite/shell-init.sql data/calco.db

# Convert a UUID to a SQLite BLOB literal (or reverse with --reverse).
[positional-arguments]
db-id *ARGS:
    @python3 tools/sqlite/db_helpers.py id "$@"

# Convert an RFC 3339 timestamp to Unix microseconds (or reverse with --reverse).
[positional-arguments]
db-ts *ARGS:
    @python3 tools/sqlite/db_helpers.py ts "$@"

# Run the backend in development mode against the SQLite dev database.
dev-backend:
    if [[ "${DATABASE_URL:-sqlite://data/calco.db?mode=rwc}" != sqlite:* ]]; then echo "error: DATABASE_URL must start with sqlite: for dev recipes (refusing non-SQLite URL)" >&2; exit 1; fi
    mkdir -p data
    DATABASE_URL="${DATABASE_URL:-sqlite://data/calco.db?mode=rwc}" \
        CALCO_CONFIG_FILE="${CALCO_CONFIG_FILE:-{{ default_calco_config_file }}}" \
        cargo run --no-default-features --features engine-sqlite --manifest-path backend/Cargo.toml

# Build the backend.
build-backend:
    cargo build --manifest-path backend/Cargo.toml

# Run backend tests on both engines sequentially (Postgres, then SQLite).
test-backend:
    just test-backend-pg
    just test-backend-sqlite

# Run backend tests on the default engine-postgres feature set (needs local PostgreSQL).
test-backend-pg:
    cargo test --manifest-path backend/Cargo.toml --locked

# Run backend tests on engine-sqlite with no database service or DATABASE_URL.
test-backend-sqlite:
    cargo test --manifest-path backend/Cargo.toml --locked --no-default-features --features engine-sqlite

# Verify the Postgres and SQLite test lists match apart from allowlisted tests and
# that no new #[ignore] or engine-gated test items hide tests.
check-engine-test-parity:
    python3 backend/scripts/check_engine_test_parity.py

# Format backend Rust sources.
format-backend:
    cargo fmt --manifest-path backend/Cargo.toml --all

# Run all backend checks.
check-backend: check-backend-format check-backend-sqlite-sql test-backend

check-backend-format:
    cargo fmt --manifest-path backend/Cargo.toml --all --check

# Run backend coverage.
coverage-backend:
    cargo llvm-cov --manifest-path backend/Cargo.toml

# Run backend SQLite migrations against the dev database file.
migrate-backend:
    if [[ "${DATABASE_URL:-sqlite://data/calco.db?mode=rwc}" != sqlite:* ]]; then echo "error: DATABASE_URL must start with sqlite: for dev recipes (refusing non-SQLite URL)" >&2; exit 1; fi
    mkdir -p data
    sqlx migrate run --source backend/migrations/sqlite --no-dotenv --database-url "${DATABASE_URL:-sqlite://data/calco.db?mode=rwc}"

# Move the real dev Postgres data into a fresh data/calco.db (read-only on calco).
import-dev-db:
    @python3 tools/sqlite/import_dev_db.py

# Validate the SQLite baseline schema against the Postgres validation schema.
check-schema-parity:
    tmpdir="$$(mktemp -d)"; trap 'rm -rf "$$tmpdir"' EXIT; \
        cd tools/sqlite_switch && uv run python checks/schema_parity.py \
            --pg-url "${CALCO_VALIDATION_DB_URL:-{{ default_validation_database_url }}}" \
            --sqlite "$$tmpdir/schema.db"

# Phase 0 validation: build seeded calco_validation DB + golden dump/manifest.
validation-build:
    cd tools/sqlite_switch && uv run python seed_fake_year.py build --database-url "${CALCO_VALIDATION_DB_URL:-{{ default_validation_database_url }}}" --output-dir "${CALCO_VALIDATION_OUTPUT_DIR:-{{ validation_dir }}}"
    cd tools/sqlite_switch && uv run python freeze.py --database-url "${CALCO_VALIDATION_DB_URL:-{{ default_validation_database_url }}}" --dump "${CALCO_VALIDATION_DUMP:-{{ validation_dir }}/golden.dump}" --manifest "${CALCO_VALIDATION_MANIFEST:-{{ validation_dir }}/manifest.json}"

# Restore calco_validation from data/validation/golden.dump (drops/recreates it).
validation-load:
    cd tools/sqlite_switch && uv run python load.py --database-url "${CALCO_VALIDATION_DB_URL:-{{ default_validation_database_url }}}" --dump "${CALCO_VALIDATION_DUMP:-{{ validation_dir }}/golden.dump}"

# Capture the golden API snapshot from a backend on 127.0.0.1:3101.
validation-snapshot:
    cd tools/sqlite_switch && uv run python api_snapshot.py capture --base-url "${CALCO_VALIDATION_URL:-http://127.0.0.1:3101}" --refs "${CALCO_VALIDATION_REFS:-{{ validation_dir }}/seed_refs.json}" --out "${CALCO_VALIDATION_GOLDEN_DIR:-{{ validation_dir }}/golden}" --db-url "${CALCO_VALIDATION_DB_URL:-{{ default_validation_database_url }}}"

# Run Phase 0 acceptance checks (pass --only <check> to run one).
validation-check *ARGS:
    cd tools/sqlite_switch && uv run python checks/phase0_acceptance.py {{ARGS}}

# Run Phase 6 after-checks: golden SQLite snapshot parity/determinism, write
# round API+DB parity, and empty generator parity (pass --only <check>).
phase6-check *ARGS:
    cd tools/sqlite_switch && uv run python checks/phase6_after.py {{ARGS}}

# Migrate a restored, fully migrated Postgres database into a fresh SQLite
# file. SOURCE may be a postgres:// URL or a database name (for example
# calco_validation); TARGET must not exist yet. Production/cutover sources also
# need --allow-source-database=<name> in ARGS.
sqlite-migrate SOURCE TARGET *ARGS:
    source_arg="{{ SOURCE }}"; \
        [[ "$source_arg" == *://* ]] || source_arg="postgres://calco:calco@localhost:5432/$source_arg"; \
        cd tools/sqlite_switch && uv run python migrate.py migrate --source-url "$source_arg" --target "{{ TARGET }}" {{ARGS}}

# Migrate calco_validation (restore with `just validation-load` first) into a
# fresh SQLite file and verify it against data/validation/manifest.json.
validation-migrate TARGET="/tmp/calco-validation-migrated.db" *ARGS:
    cd tools/sqlite_switch && uv run python migrate.py migrate --source-url "${CALCO_VALIDATION_DB_URL:-{{ default_validation_database_url }}}" --target "{{ TARGET }}" --manifest "${CALCO_VALIDATION_MANIFEST:-{{ validation_dir }}/manifest.json}" {{ARGS}}

# Start the web frontend development server.
[working-directory("frontend-web")]
dev-frontend-web:
    npm run dev

# Backwards-compatible alias for `dev-frontend-web` (the web dev server).
dev-frontend: dev-frontend-web

# Build and run the native iOS app on the iPhone 13 mini (mini).
dev-frontend-ios LABEL:
    python3 frontend-ios/scripts/dev_simulator.py ios {{quote(LABEL)}}

# Build and run the native iPadOS app on the iPad Air 11-inch (M4) (air).
dev-frontend-ipados LABEL:
    python3 frontend-ios/scripts/dev_simulator.py ipados {{quote(LABEL)}}

# Build the signed Release .ipa for real devices (team CR2269QVDK).
[positional-arguments]
build-frontend-ios-ipa *ARGS:
    python3 frontend-ios/scripts/build_ipa.py "$@"

# Run the native helper-script tests (device resolution, IPA packaging, dry-run).
test-ios-scripts:
    python3 -m unittest discover -s frontend-ios/scripts -p 'test_*.py' -v

# Run native critical UI journeys, one isolated fixture per shard.
[positional-arguments]
test-frontend-ios-ui +ARGS:
    python3 frontend-ios/scripts/ui_test.py "$@"

# Run native critical UI journeys on the iPhone mini and iPad Air in parallel.
[positional-arguments]
test-frontend-ios-ui-all *ARGS:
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
scan-frontend-ios-unused *ARGS:
    python3 frontend-ios/scripts/scan_unused.py {{ARGS}}

# Capture the README light/dark screenshots (run `just dev` first).
screenshots:
    node docs/scripts/capture-readme-screenshots.mjs

# Check skeleton layout stability (run `just dev` first; Phone/report-only by
# default). Set CALCO_* credentials and pass flags through, e.g.
#   just check-skeleton-layout --viewport desktop
check-skeleton-layout *ARGS:
    node docs/scripts/check-skeleton-stability.mjs {{ARGS}}

# Build the frontend.
[working-directory("frontend-web")]
build-frontend:
    npm run build

# Run frontend tests.
[working-directory("frontend-web")]
test-frontend:
    elm-test

# Format frontend Elm sources.
[working-directory("frontend-web")]
format-frontend:
    elm-format --yes src tests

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
check-frontend-review:
    elm-review

# Run frontend coverage.
[working-directory("frontend-web")]
coverage-frontend:
    npx --no-install elm-coverage src --tests tests --silent --elm-test "$(command -v elm-test)"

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

# Lint, type-check, and test personal-data import tools.
check-personal-data: check-personal-data-static test-personal-data

[private]
[working-directory("tools/importers/personal-data")]
check-personal-data-static:
    uv run ruff check .
    uv run ty check .

# Run personal-data import tests.
[working-directory("tools/importers/personal-data")]
test-personal-data:
    uv run python -m unittest discover -s src -p 'test_*.py'

# Run the SQLite end-to-end importer pipeline and Python tooling hygiene tests.
# Uses temporary SQLite files; requires the Rust toolchain and uv (no PostgreSQL/Docker).
test-importers-e2e:
    python3 tools/importers/tests/test_import_pipeline.py
    python3 tools/importers/tests/test_tooling_hygiene.py

# Run read-only PostgreSQL validation oracle parity tests (calco_validation only; no writes).
test-importers-oracle:
    python3 tools/importers/tests/test_pg_oracle_parity.py

# Check backend production SQL/encoders for Postgres-only usage under engine-sqlite.
check-backend-sqlite-sql:
    cargo test --manifest-path backend/Cargo.toml --no-default-features --features engine-sqlite --lib architecture_tests::sqlite_sql_scan::
