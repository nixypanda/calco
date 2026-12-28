# Tools Agent Guardrails

Read the repository root `AGENTS.md` and the relevant docs before changing
anything in this directory.

## Boundaries

- Keep application business behavior in `../backend` or `../frontend-web`.
- Tools should support local operations, data conversion, or imports.
- Prefer existing CalCo APIs over direct database writes.
- Do not commit generated caches, raw personal exports, local scratch data, or
  private review artifacts.

## Where To Start

- `../docs/imports.md` explains the tools tree, the catalog data-sources
  pipeline, and the backend import API and normalized row contracts.
- `../docs/personal-data-import.md` explains the personal-data importer.

Use repository-level `just` checks when they apply, and the importer-specific
checks documented in `../docs/imports.md` when touching Python tooling.

## Layout

- `importers/data-sources/` — public catalog fetch/merge/upload CLI.
- `importers/personal-data/` — MyFitnessPal cleaning pipeline and import.
- `../skills/import-myfitnesspal/` — agent skill that imports a user's
  MyFitnessPal diary (`just test-mfp-import`, `just test-mfp-import-e2e`).
- `importers/tests/` — end-to-end pipeline test against fresh SQLite
  databases (`just test-importers-e2e`) and static tooling hygiene checks.
- `sqlite/` — dev database helpers: `shell-init.sql` (`just db-shell`) and
  `db_helpers.py` (`just db-id`, `just db-ts`), with tests in `sqlite/tests/`.

CalCo is SQLite-only. Do not add PostgreSQL connections, drivers or
Postgres-specific SQL to tools.

`importers/personal-data/src/calco_db.py` intentionally reimplements
PostgreSQL 16 pg_trgm similarity, `lower()`, ILIKE and float8 text output so
food-match review ranking stays identical to the committed golden baselines.
`pg_oracle_tables.json`, `pg_float8_tables.json` and
`importers/tests/golden/pg_trgm_oracle.json` are frozen, behavior-defining
data that can't be regenerated. Keep them, and keep the hermetic tests
(`test_text_compat_oracle.py`, `test_calco_db.py`) green.
