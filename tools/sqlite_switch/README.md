# SQLite switch — Phase 0 validation dataset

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
