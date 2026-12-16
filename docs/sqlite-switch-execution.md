# SQLite Migration, Part 2: Execution and Validation

**Status:** In progress
**Companion to:** `docs/sqlite-switch-plan.md` (the "what"; sections §2–§10
referenced below)
**Goal:** execution order and validation strategy for the switch.

## Principle

Every phase lands with Postgres as the default engine. `main` stays deployable
at every commit.

## Current dev DB facts (2026-12-16)

- Catalog: 10,044 products (USDA 7,793 / OFF 1,480 / IFCT 542 / USER 229),
  ~208k product nutrients, 8.7k servings, 14k category rows.
- User data is real personal history. Never use it as a fixture.
- `imports`, `import_errors`, `staging_*`, `auth_audit_events` are empty;
  `meals` and `diary_preferences` are nearly empty. The jsonb `raw_payload` and
  import paths have no data to migrate or diff.
- Dev DB backed up to
  `data/backups/calco-pre-sqlite-part2-20261216-162900.dump`.
- Validation data lives in a separate database `calco_validation` (same
  container). The dev DB `calco` is never written by this work.

## Phase 0 — validation dataset and "before" oracle (on `main`, no engine changes)

- [x] Backup: `calco-pre-sqlite-part2-20261216-162900.dump`.
- [ ] Build `calco_validation` catalog from public sources, reproducible from
      `data/processed/merged.jsonl` via the data-sources importer (or copied
      from dev DB global rows). Add one staged-uncommitted import and one
      import with row errors, including two errors with
      equivalent-but-differently-formatted `raw_payload` JSON.
- [ ] `tools/sqlite_switch/seed_fake_year.py`: deterministic, dates
      2025-12-16..2026-12-15, writes through the HTTP API (app-valid and
      engine-agnostic, so it can later seed SQLite).
  - Users: `alex` (heavy, ~12 logs/day, all slots + null, `Asia/Kolkata`),
    `sam` (sparse, gaps, `America/Los_Angeles` for DST), a disabled user,
    admin.
  - ~60 custom products: categories, servings, edge amounts (`0`, `1e-6`,
    `99999.123456`), unicode/emoji names, NULL brands, soft-deleted, a meal
    referencing one.
  - ~15 meals, 4–5 goal versions, diary prefs with a subset of slots, ad-hoc
    logs, idempotency-keyed logs, notes, edited logs, API keys
    active/revoked/expired, expired/revoked sessions, audit events.
  - Final Postgres-only backdating SQL pass spreads `created_at`/`updated_at`
    uniquely across the year (the app binds `now()`; unique timestamps stop
    ordering ties from hiding bugs).
  - Volume: ~5k logs, ~55k log nutrients.
- [ ] Freeze: `data/validation/golden.dump` + manifest (row counts, per-table
      exact type-aware canonical checksums: ids lowercase hyphenated, timestamps
      RFC 3339 UTC, dates, exact IEEE-754 float bits via `float.hex`, ints,
      text, and canonical JSON with sorted object keys/preserved array order;
      full-row canonical sorting, not primary-key sorting; plus a provenance
      block). The frozen dump is the oracle artifact; rebuilds are not
      byte-identical (server-minted UUIDs, live dev catalog, timestamps).
      `just validation-load`.
- [ ] `tools/sqlite_switch/api_snapshot.py` captures golden API responses into
      `data/validation/golden/` (fixed request list: search text/category/
      barcode, foods, logs incl. DST days, summary, recent items, latest slots,
      last-used, goal, meals + nutrients, nutrition details, imports, MCP tool
      calls; masks only volatile fields). Has a diff mode. This is the
      "before".

## Phases 1–6

| Phase | Work | Gate |
|---|---|---|
| 1 | `infra/pg` → `infra/db` rename; Cargo features `engine-postgres` (default) / `engine-sqlite` (§3) | PG build on golden: snapshot == golden |
| 2 | Move `migrations/postgres/`; write `migrations/sqlite/0001_baseline.sql` with seeded units/nutrients; schema-parity test (§2) | Parity test green with allowlist |
| 3 | SQLite encoders (`DbTimestamp` µs, sea-query glue), pool, `BEGIN IMMEDIATE`, snapshot `BEGIN`, drop `LOCK TABLE`/`FOR UPDATE`, chunk-size assert, `engine-sqlite` grep check (§3) | Compiles on both features |
| 4 | Engine-aware tests, JSON-dedup + concurrency tests, `just test-backend-pg` / `test-backend-sqlite` (no CI exists; local recipes) (§4) | Full suite green on both engines |
| 5 | Migrator `tools/sqlite_switch/migrate.py` (§7) | On `golden.dump`: counts + checksums == manifest |
| 6 | After checks: (a) SQLite backend on migrated golden: snapshot == golden; (b) scripted write round (log/edit/delete, meal, goal, import commit) on both engines gives equal snapshots; (c) generator against empty SQLite backend: no errors, counts match PG run | All clean; then rehearse phases 5–6 against the latest prod dump |

## Phases 7–9

- [ ] Phase 7: Python tooling (§5).
- [ ] Phase 8: dev setup (§6). Delete `docker-compose.yml` only at cleanup,
      since Phase 6 needs Postgres side by side.
- [ ] Phase 9: production + cutover (§8, §9). Capture a read-only
      `api_snapshot` subset on prod before cutover and diff after.
- [ ] Cleanup (§10) after the rollback window.

## Process

Each phase: test plan (separate agent) → implement → adversarial review of
code and tests → orchestrator diff review/approval → commit.
