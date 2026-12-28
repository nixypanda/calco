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
  pipeline, the MyFitnessPal import skill, and the backend import API and
  normalized row contracts.

Use repository-level `just` checks when they apply, and the importer-specific
checks documented in `../docs/imports.md` when touching Python tooling.

## Layout

- `importers/data-sources/` — public catalog fetch/merge/upload CLI.
- `../skills/import-myfitnesspal/` — agent skill that imports a user's
  MyFitnessPal diary (`just test-mfp-import`, `just test-mfp-import-e2e`).
- `importers/tests/` — end-to-end tests against fresh SQLite
  databases (`just test-importers-e2e`) and static tooling hygiene checks.
- `sqlite/` — dev database helpers: `shell-init.sql` (`just db-shell`) and
  `db_helpers.py` (`just db-id`, `just db-ts`), with tests in `sqlite/tests/`.

CalCo is SQLite-only. Do not add PostgreSQL connections, drivers or
Postgres-specific SQL to tools.
