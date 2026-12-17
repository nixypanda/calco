# SQLite switch — validation, migrator, parity, and cutover tooling

Local-only artifacts live under gitignored `data/validation/`:
`golden.dump`, `manifest.json`, `golden/` (API snapshots), `seed_refs.json`
(also `credentials.json`), and `seed_fake_year` backend logs are not committed.

## Commands

```bash
just validation-build      # create calco_validation + migrate + copy global
                           #   catalog + seed + backdate + freeze dump/manifest
just validation-load       # drop/recreate calco_validation, restore golden.dump
just validation-snapshot   # capture golden API snapshot (backend on 127.0.0.1:3101)
just validation-check      # run all acceptance checks
just validation-check --only schema_table_coverage
```

From `tools/sqlite_switch` directly:

```bash
uv run pytest -q tests
uv run python checks/phase0_acceptance.py [--only <name>]
```

## Files

- `seed_fake_year.py` — pure deterministic `build_plan(seed)` (HTTP + SQL
  steps, logical `@ref` references, no clock/uuid4/global random) plus the
  executor. Build copies global catalog rows read-only from `calco`, maps
  nutrient ids by code when needed, seeds through the API, runs SQL fixtures
  (goal versions, audit events, import error `raw_payload`, backdating), and
  writes `data/validation/seed_refs.json` for `api_snapshot.py`.
- `canonical.py` — shared canonical amount/timestamp/uuid/row/checksum rules.
- `freeze.py` — writes `golden.dump` (`pg_dump -Fc`) and canonical
  `manifest.json` (24 app tables: row count, `column_types` map
  uuid/timestamp/date/float/int/text/json, and an exact type-aware SHA-256
  checksum over all columns). `manifest.json` also records a `provenance`
  block (seed, backend/tool git commits and dirty flags, PostgreSQL server
  version, build timestamp, and per-table dev-catalog source digests/row
  counts). **The frozen `golden.dump` is the oracle artifact; rebuilds are not
  byte-identical** because server-minted UUIDs, the live dev catalog and build
  timestamps differ, so use `golden.dump` + `manifest.json` provenance instead
  of expecting a reproducible rebuild.
- `load.py` — terminates validation connections, drops/recreates the target
  database, restores `golden.dump`, and runs `ANALYZE`.
- `pgtools.py` — shared psql invocation/read-only JSON query helpers, the
  docker server-matched `pg_dump`/`pg_restore` probing, and the single
  `APP_TABLES` definition.
- `db_guard.py` — strict stdlib URL guards used by all tools: rejects query
  strings/fragments (including `?dbname=calco` libpq overrides), keyword DSNs,
  malformed paths/trailing slashes/percent-encoded or uppercase database names;
  the write target must equal `calco_validation` exactly, never a denylist.
- `api_snapshot.py` — fixed request-list capture/normalize + `diff` mode.
- `checks/phase0_acceptance.py` — integration acceptance checks; snapshots
  per-table content checksums + row counts of `calco` before/after every run
  (read-only connections) and never writes to `calco`. Active/expired fixture
  classification uses fixed `VALIDATION_NOW = 2026-12-16T00:00:00Z`.

## Guards and backend

Every tool validates its URLs with `db_guard` before connecting: write targets
must be exactly `calco_validation` (allowlist), URLs may not carry query
strings/fragments or use keyword-DSN form, and the read-only catalog source is
strictly parsed too. Backend base URLs are validated by
`require_validation_backend`: plain `http` on `127.0.0.1` or `localhost`, an
explicit port other than `3001` (default `127.0.0.1:3101`), and no userinfo,
path, query string, or fragment. The backend binds that validated host/port
with `DATABASE_URL=<validation db>`, `APP_HOST=127.0.0.1`, `APP_PORT=3101`,
`SESSION_COOKIE_SECURE=false`,
`MCP_ALLOWED_HOSTS=127.0.0.1:3101,localhost:3101`. Health/version endpoints do
not reveal the database name, so database identity is enforced by the
loopback/port guard plus the validated `--db-url` preflight, not an HTTP probe.

## Dataset notes

- Window: `2025-12-16..2026-12-15`; alex ~12 logs/day on 362 days with
  zero-log day `2026-02-10`, sam sparse (17 dates, >=14-day gaps) with LA DST
  days, zero-log day `2026-03-15`, and normal sampled day `2026-06-12`,
  60 custom products (one soft-deleted after a meal references it), 14 meals
  + deleted-product meal, 5 goal versions, active/revoked/expired keys and
  sessions.
- Backdating gives every table with `created_at` a unique timestamp inside the
  year, `updated_at >= created_at`, coherent session/key expiry, goal
  `created_at` ordered by `effective_from`, and food-log `created_at` local
  dates in `[log_date, log_date + 2 days]` (~85% same day, rest +1/+2).
- `restore_snapshot_idempotence` restores/reloads between cycles and verifies
  the manifest before each snapshot capture (capture logs in sessions and may
  bump `last_used_at`), then leaves `calco_validation` restored to frozen state.
- `seed_refs.json` includes `dates.empty_day_alex`, `dates.empty_day_sam`,
  `dates.sam_normal_day`, active API keys minted through the API for `alex`
  and `sam`, search refs (`search:custom_term`, `search:history_term`,
  `search:category`) and edge product refs (`product:edge-zero`,
  `product:edge-tiny`, `product:edge-large`). Active sessions/keys expire in
  2036 (far beyond the validation year) so later phases can still use them.

## Phase 5 migrator (Postgres → SQLite)

`migrate.py` is the one-off migrator (included until cleanup; see
`docs/sqlite-switch-plan.md` §7). It reads a restored, fully migrated Postgres
through read-only psql sessions and writes a brand-new SQLite file created from
`backend/migrations/sqlite` through `sqlx migrate run`.

```bash
# Restore golden calco_validation first, then migrate to a fresh path.
just validation-load
just validation-migrate /tmp/calco-validation.sqlite

# Generic invocation (SOURCE is a postgres:// URL or a database name).
just sqlite-migrate calco_validation /tmp/calco-validation.sqlite
just sqlite-migrate postgres://calco:calco@localhost:5432/calco_validation \
    /tmp/out.sqlite --report /tmp/migrate-report.json
```

From `tools/sqlite_switch` directly:

```bash
uv run python migrate.py migrate --source-url <postgres-url> --target <new.db> \
    [--manifest manifest.json] [--report report.json]
uv run python migrate.py verify --sqlite <db> \
    (--source-url <postgres-url> | --manifest manifest.json)

# Production/cutover restore requires an explicit source-database allowlist:
uv run python migrate.py migrate --allow-source-database=calco_prod \
    --source-url postgres://.../calco_prod --target /var/lib/calco/calco.db
```

Safety rules:

- **Source guard:** only `calco_validation` is allowed by default. A
  production/cutover source needs `--allow-source-database=<name>`; the dev
  database `calco` is never accepted, even if allowlisted. Every source psql
  call carries `PGOPTIONS=-c default_transaction_read_only=on`, and COPY
  sessions start with `SET default_transaction_read_only=on;`.
- **Snapshot:** all source reads (schema, seed codes, copy, independent oracle
  and raw-encoding queries) run in transactions pinned to one exported
  `REPEATABLE READ READ ONLY` snapshot (`pg_export_snapshot` +
  `SET TRANSACTION SNAPSHOT`); reports record `checks.source_snapshot`. Snapshot
  startup waits up to `--snapshot-timeout` seconds (or
  `CALCO_SNAPSHOT_TIMEOUT`, default 15s) using binary unbuffered pipes and an
  owned line buffer.
- **Target:** the target path must not exist (empty or not); refusal happens
  before connecting to Postgres or opening SQLite, and never creates WAL
  sidecars. Data is built in a temporary file and placed with no-clobber
  `os.link` → unlink (fails if the target appeared meanwhile); the success
  report is written only after placement.
- **Lossless copy:** read-only `COPY (SELECT …) TO STDOUT` projections encode
  UUIDs with `uuid_send` hex, timestamps as exact integer microseconds from
  `extract(epoch)*1000000`, `float8` as `float8send` hex (binary64 bit exact,
  no text rounding), dates as `YYYY-MM-DD`, and JSONB as text that is
  re-serialised to compact sorted-key canonical text. TEXT uses COPY escaping;
  NUL is rejected rather than truncated.
- **Independent oracle:** expected counts/checksums are always read from the
  same Postgres snapshot via PostgreSQL `row_to_json` and `freeze.py`'s typed
  row adapter, never from the migration COPY/converter output. `--manifest` is
  an additional check. Raw-encoding digests compare every UUID/timestamp column
  against independent Postgres `uuid_send`/`extract(epoch)*1000000` queries.
  Oracle lines, COPY rows, and raw-digest tokens are streamed incrementally;
  checksums retain only encoded row bytes for sorting and raw digests fold
  tokens into an order-independent streaming digest.
- **Setup failures:** source/oracle/baseline/conversion setup exceptions
  (`FileNotFoundError`, `ValueError`, `TypeError`, sqlite/psql errors) are
  reported as structured `migration_setup` failures (failure report written
  when `--report` is given, target absent, nonzero exit).
- **Seed rows:** the baseline's deterministic `nutrients`/`units` seed rows are
  cleared and replaced with the source rows, preserving source UUIDs and
  timestamps. Missing baseline seed codes fail with structured
  `seed_missing_code` failures; extra source seed codes are listed explicitly
  in `checks.seed_validation`.
- **sqlx bookkeeping:** migrations are applied with
  `sqlx migrate run --source backend/migrations/sqlite`, so
  `_sqlx_migrations` has version `1`, description `baseline`, `success=1`,
  and the 48-byte SHA-384 of the exact baseline bytes. `sqlx migrate info`
  reports installed/zero pending; `_sqlx_migrations` is excluded from app-table
  checksums and determinism comparisons.
- **Load and verify:** tables are copied in FK order inside one transaction on
  a connection with `PRAGMA foreign_keys=OFF` set before `BEGIN`; batched
  `executemany` inserts are bounded by `BATCH_SIZE`. Verification checks row
  counts, exact type-aware canonical table checksums (`canonical.py`),
  raw UUID/timestamp digests, `sqlite_master`/column-order/`STRICT`/
  `foreign_key_list` parity against a fresh in-memory baseline,
  `PRAGMA foreign_key_check`, `PRAGMA integrity_check`, canonical JSON text,
  float min/max spot checks, and the sqlx bookkeeping row. Setup
  `ValueError`s become structured `verification_setup` failures; `verify`
  always includes `checks.manifest` (`verify --manifest` marks it checked).
  Reports include per-table counts/checksums, elapsed time, and `migrated_at`;
  excluding those two metadata fields the report is deterministic across runs.
  Failure reports are written when `--report` is given, with the target absent.

Tests: `tests/test_migrate_converters.py` (pure converters/guards/mocked
safety), `tests/test_migrate_integration.py` (restored `calco_validation` +
manifest, determinism, synthetic 250k-row insert performance, verifier mutation
tests), and `tests/test_migrate_*.py` generally run with:

```bash
cd tools/sqlite_switch && uv run pytest -q tests
```

## Phase 6 after-checks (a/b/c)

Run `just phase6-check [--only <check>]` (or
`uv run python checks/phase6_after.py` in `tools/sqlite_switch`) for end-to-end
Postgres/SQLite parity after-checks:

- **(a)** SQLite backend on a freshly migrated restored golden copy must serve
  the fixed API snapshot identically to `data/validation/golden/`; two fresh
  captures must be byte-identical. `api_snapshot.py capture --sqlite-db PATH`
  runs the read-only known-barcode preflight against the SQLite file before HTTP.
- **(b)** A deterministic write round (idempotent logs, edits/deletes, ad-hoc
  logs, custom food CRUD + MCP writes, meals, goal, diary prefs, import staging
  rejections + commit, API keys/TTLs, scratch-user admin disable/enable, API key
  and logged-out session auth, required GETs, and validation/conflict/404/401/
  403/MCP error paths; `/api/ai/*` is intentionally excluded because it depends
  on an external provider) runs on both engines. API snapshots are diffed after
  ledger UUID remapping, API-key secret masking, and masking timestamps only on
  round-minted objects (plus the documented two fixed capture-side-effect
  `last_used_at` masks). Golden ids/timestamps stay raw. DB parity compares
  canonical typed checksums with the minimal allowlist of minted timestamps/
  secrets on new rows (including the scratch user's argon2 `password_hash` and
  `session_security_stamp`, and `sessions.last_seen_at`) plus the two documented
  golden changes (`diary_preferences.updated_at` for alex, seed
  `api_keys.last_used_at` from MCP), validating per-step timestamp intervals,
  intra-step creation order (non-decreasing in expected order for per-row
  `Utc::now()` log batches/external import products — equal timestamps may pass,
  but swapping distinct timestamps fails; strictly increasing for
  `meal_components` and `import_errors` which stamp `base + index µs`; one shared
  instant required for transaction-stamped child rows; all copied into
  `__creation_ordinal` canonical rows; new `product_nutrients` child rows must
  have `updated_at == created_at`; import-error order comes from recorded
  input/commit insertion order, not `(row_number, error)` sorting), exact
  session 7-day TTL, exact requested API-key expiry TTLs (default keys have no
  expiry), latest eligible heartbeat step for `last_used_at` (either previous or
  current step when a key-use interval straddles the 60s boundary), null-vs-
  value timestamp sentinel semantics, masked API timestamps equal to each
  engine's stored DB microseconds (catching precision truncation), and
  serialization format signatures (`Z` vs `+00:00`, seconds vs fractional) even
  when timestamp values are masked.
- **(c)** An HTTP-only `seed_fake_year` plan runs from empty databases on both
  engines. Row counts, logical typed checksums, create/update response bodies
  (normalized with the same ledger/secret/timestamp rules), and token hint/hash
  matches are compared. All minted timestamps are validated for window, order,
  step interval, and TTL before masking; `nutrients` seed rows compare by `code`
  over domain columns (`code`, `name`, `unit`, `category`) because their UUIDs
  and `created_at` are fixed engine seed values; `units` seed rows have no
  volatile columns.

Safety: checks only write `calco_validation` (never `calco`), bind backends on
127.0.0.1:3101/:3102 after a free-port precheck, stop backends in `finally`
(including SIGINT/SIGTERM handling), restore `calco_validation` with
`just validation-load` and verify the manifest at the end (if restore fails the
message tells you to run `just validation-load` manually), and delete temporary
files. Integration mutation tests fail loudly when the validation environment is
unavailable unless `CALCO_SKIP_PHASE6_INTEGRATION=1` is explicitly set.

## Phase 9 cutover tooling

`cutover.sh` (with `cutover.py` / `cutover_parity.py`) implements the
Mac-driven production cutover and rollback runbook; see
[`docs/sqlite-cutover-runbook.md`](../../docs/sqlite-cutover-runbook.md) and
[`docs/deployment.md`](../../docs/deployment.md). The Mac runs all local
tooling and drives remote rivendell steps over `ssh
nixypanda@srt-n01-rivendell`; every privileged remote command uses
`sudo -S -p ''` fed on stdin from `--sudo-password-file` (default
`~/.dotfiles/passes/rivendell`, mode must be 0600-ish, never
echoed/logged/argv/stored). Subcommands: `prestage`, `preflight`, `snapshot`,
`restore`, `migrate`, `parity`, `install`, `deploy`, `abort`, `verify-deploy`,
`smoke`, `backup`, `rollback`, `all`, and `rehearse` (local fake-remote
rehearsal). Ordering: `prestage` -> `preflight` -> `snapshot` -> ... ->
`deploy` (switch only). `prestage`/`deploy` refuse a dirty tree (printing
allowed noise `frontend-web/public/version.json` and `.playwright-mcp/`),
verify HEAD `nix/module.nix` has `database.engine`/sqlite and the pushed
remote branch contains HEAD, stream `nix flake update calco` and
`just build`/`just apply rivendell`, and restore the dotfiles edit on failure. Common options (before or after the step): `--pg-url`,
`--restore-db`, `--replace-scratch`, `--remote-host` (default
`srt-n01-rivendell`), `--remote-user` (default `nixypanda`), `--remote-port`
(default `3002`), `--ssh-identity`, `--sudo-password-file`, `--dotfiles-dir`
(default `~/.dotfiles`); global `--dry-run` and `--work-dir DIR` (default
`data/cutover/work`). Dry-run executes no external commands and makes no
writes; guards reuse `db_guard.py`/`migrate.py` and reject `calco` as a
write/restore/target/source everywhere.

```bash
# Dry-run any step (no commands executed, no writes, no password printed):
nix develop -c tools/sqlite_switch/cutover.sh --dry-run \
  --work-dir data/cutover/work preflight

# Local full rehearsal with a fake remote directory (no sudo/systemd/rivendell):
nix develop -c tools/sqlite_switch/cutover.sh --work-dir data/cutover/rehearse-work \
  rehearse --replace-scratch \
  --pg-url postgres://calco:calco@localhost:5432/postgres \
  --pg-backend data/cutover/build-pg/debug/calco-backend \
  --sqlite-backend data/cutover/build-sqlite/debug/calco-backend \
  --fake-remote data/cutover/rehearse-remote \
  --fake-remote-dump data/backups/calco-prod-20261217-150808.dump

# Production steps on the Mac (runbook has full ordering/operator actions):
COMMON=(--work-dir data/cutover/work \
  --pg-url postgres://calco:calco@localhost:5432/postgres \
  --replace-scratch --sudo-password-file ~/.dotfiles/passes/rivendell)
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" prestage
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" preflight
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" snapshot
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" restore
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" migrate
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" parity \
  --pg-backend data/cutover/build-pg/debug/calco-backend \
  --sqlite-backend data/cutover/build-sqlite/debug/calco-backend
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" install
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" deploy
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" verify-deploy
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" smoke --manual-smoke-ack
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" backup
# Pre-deploy abort: start Postgres backend on :3002 and verify effective URL.
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" abort
# Rollback after deploy failure / rollback window:
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" rollback
```

`all` refuses to re-run pre-deploy steps if the remote effective
`DATABASE_URL` is already SQLite. `deploy` is switch only after `prestage`
(push, dotfiles engine sqlite, flake lock update, `just build rivendell`
before snapshot); `deploy --apply` requires interactive confirmation and
streams `nix flake update calco`/`just apply rivendell`. Parity uses the
committed data-derived request builder (seed `20261217`; 653 requests on the
prod restore; scratch fixtures still injected only into disposable copies).
Tests: `tests/test_cutover_dryrun.py` (fake PATH shims,
zero-mutation dry-run/redaction), `tests/test_cutover_unit.py` (guards,
report-validator mutations, provenance invalidation, host-mode fake SSH/sudo
runner assertions, cleanup failures, deploy confirmation, `all` refusal), and
the gated `tests/test_cutover_integration.py` (`CALCO_CUTOVER_PROD_DUMP` +
`CALCO_CUTOVER_LOCAL_PG_URL`, fake remote directory). Run with:

```bash
nix develop -c bash -c 'cd tools/sqlite_switch && uv run pytest -q tests/test_cutover*.py'
```
