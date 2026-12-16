# SQLite switch Phase 5 — migrator test plan

Scope: `tools/sqlite_switch/migrate.py` (Postgres → new SQLite file per plan §7).
Gate on `golden.dump` restored into `calco_validation`: all 24 app-table row
counts and typed checksums equal `data/validation/manifest.json`. No schema or
backend changes. Tests live in `tools/sqlite_switch/tests/` and run with
`cd tools/sqlite_switch && uv run pytest -q tests`.

## Decisions these tests pin down

- **No new Python dependency.** `pyproject.toml` has `dependencies = []` and
  tooling uses `psql` subprocesses via `pgtools`; keep it that way. Add a
  read-only `COPY (SELECT …) TO STDOUT` helper whose projections are lossless:
  `uuid` → `encode(uuid_send(id),'hex')`, `timestamptz` → exact integer
  `(extract(epoch FROM ts)*1000000)::bigint` (PG16 `extract` is numeric),
  `double precision` → `encode(float8send(x),'hex')` (binary64 bit-exact, no
  text rounding), `date` → `to_char(…,'YYYY-MM-DD')`, `jsonb` → `::text` for
  Python canonicalisation, ints/text via COPY text escaping. Do not use
  `row_to_json` for copy/verification of floats.
- **Seeded rows.** Before copying, clear the baseline `nutrients`/`units` seed
  rows, then insert source rows preserving source UUIDs and timestamps; the
  SQLite baseline's deterministic UUIDv5 nutrient ids must not remain.
- **sqlx bookkeeping.** `_sqlx_migrations` must have version `1`, description
  `baseline`, `success=1`, and a 48-byte BLOB SHA-384 of the exact bytes of
  `backend/migrations/sqlite/0001_baseline.sql`; apply via
  `sqlx migrate run --source backend/migrations/sqlite` (or insert the
  equivalent row) so `sqlx migrate info --source backend/migrations/sqlite
  --database-url sqlite://<file>` reports installed/0 pending. Never include
  `_sqlx_migrations` in app-table checksums or determinism comparisons.
- **Source guard.** Extend `db_guard` with a strict read-only source guard:
  allows `calco_validation` plus an explicit `--allow-source-database=<name>`
  (required for production/cutover restore, never implicit for dev `calco`);
  rejects query/fragment/keyword DSNs and non-allowlisted names. Every source
  `psql` run gets `PGOPTIONS=-c default_transaction_read_only=on` and the COPY
  session starts with `SET default_transaction_read_only=on`. Target is a new
  SQLite path; refuse any existing path (empty or not), and never write WAL
  sidecars on refusal.

## Unit tests (no Postgres, no DB server)

`tests/test_migrate_converters.py` — pure converters and guards:
- **uuid:** uppercase/lowercase/hyphenless strings, raw 16 bytes, invalid
  length/characters rejected, NULL preserved.
- **timestamp:** SQL integer µs and aware `datetime` (UTC and non-UTC offset)
  agree; negative/pre-1970 and `2036` values; µs precision exact; naive
  `datetime` rejected; far-out-of-range integer raises not wraps (canonical
  rendering is limited to Python `datetime` range); `0`/negative source values
  are rejected by SQLite CHECK/validation.
- **float:** exact bit round-trip from `float8send` hex for `-0.0` (normalised
  by canonical checksum), subnormal `5e-324`, min normal, max finite, `1e-6`,
  `99999.123456`; change of 1 ULP detectable; NaN/±Inf JSON tokens rejected.
- **json:** Postgres `jsonb::text` with different key order/whitespace, nested
  arrays preserved, unicode/non-ASCII unescaped, large ints beyond 64-bit,
  floats full-precision, empty object/array, NULL; output is compact sorted-key
  canonical text (parse + compare literal, not only checksum); invalid JSON
  rejected.
- **date/text/int:** date before 1970, fixed `YYYY-MM-DD`, empty string vs
  NULL, unicode/emoji, newline/tab/quote/backslash text escaping, NUL rejected
  (Postgres text cannot contain NUL) rather than truncating.
- **seeded-row filter/order:** FK order is a valid topological order; every
  `APP_TABLES` table is covered exactly once; seed clear+replace preserves
  source ids.
- **db_guard:** accepts `calco_validation`; accepts prod name only when
  explicitly allowlisted; rejects dev `calco`, unknown names, query/fragment
  bypasses, keyword DSN, malformed paths.
- **safety (subprocess mocked):** existing target path rejected before opening
  SQLite or connecting; source psql calls all carry read-only options; migrator
  issues no Postgres write statements.

## Integration tests (require restored `calco_validation` + manifest)

`tests/test_migrate_integration.py`, skipped like `test_seed_parity.py` when
`calco_validation` is unreachable or `CALCO_SKIP_PG_PARITY=1`:
- Restore/baseline assumption: run migrator `calco_validation → tmp/new.db`.
  Assert report clean: per-table counts + `canonical.table_checksum(rows,
  column_types)` over the SQLite file equal both Postgres source and
  `manifest.json` for all 24 tables; nutrients/units ids match source.
- Assert `PRAGMA foreign_key_check` empty, `PRAGMA integrity_check` is `ok`,
  stored `raw_payload` text is canonical, `_sqlx_migrations` row/checksum is
  valid and `sqlx migrate info` shows 1 installed / 0 pending.
- Assert source unchanged: pre/post read-only manifest checksums of
  `calco_validation` identical; target path exists only after success.
- Determinism: two runs to distinct temp paths produce identical counts and
  typed checksums (and identical report excluding migrated-at metadata); file
  bytes need not match.
- Performance: synthetic ~250k-row insert test asserts batched `executemany`
  (e.g. bounded execute count) inside a single transaction and completes well
  under a generous budget; report records elapsed time for prod-size runs.

## Mutation tests (verifier must fail)

Against a temp migrated SQLite copy (or fixture DB), apply one mutation and
assert verification fails and names the table/check: delete one row; shift a
timestamp by +1 µs; replace a float with `math.nextafter(x, ±inf)` (1 ULP);
change a JSON value (and separately break canonical JSON text); drop a table;
swap two bytes inside a UUID BLOB. Re-run verifier on pristine copy succeeds.

## Adversarial hazards checklist

Covered above: exact float path (no psql/JSON text rounding), exact µs
timestamps, JSON key order/whitespace/large ints, pre-1970 dates, NUL/empty/
NULL distinction, seed id replacement, FK order/deferred checks, source
read-only enforcement. No serial/sequence columns exist in the schema; confirm
by asserting schema parity/grep in integration rather than migrating one.
