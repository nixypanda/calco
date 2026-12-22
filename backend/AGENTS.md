# Backend Agent Instructions

Read the root `AGENTS.md`, then `../../co-design/backend.md`
(`/Users/nixypanda/Documents/wellbeing/co-design/backend.md`) and
[Backend](../docs/backend.md).

- `src/lib.rs` is the composition root (`AppState`, `build_app_state`,
  `build_router`). Contexts: `auth/`, `catalog/`, `journal/`, `import/`,
  `assistant/`. `mcp/` is transport only.
- `infra` is a directory with `mod.rs`: `infra/db.rs` for one database
  repository, `infra/db/` for several.
- The import repository doesn't follow the repository rules. Don't copy it.
- `just dev-backend` runs against `data/calco.db`. `just db-shell` opens it,
  `just db-reset` recreates it, and `just db-id` converts UUIDs to `X'…'`.

```bash
just test-backend
cd backend && cargo test --test all product_lifecycle   # one suite
cd backend && cargo test journal::food_log::domain      # one module
```
