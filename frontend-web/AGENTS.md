# Frontend Web Agent Instructions

Read the root `AGENTS.md`, then `../../co-design/web.md`
(`/Users/nixypanda/Documents/wellbeing/co-design/web.md`) and
[Frontend](../docs/frontend.md).

- `just dev-frontend` serves `http://localhost:1234` and proxies `/api/*` to
  `http://localhost:3001`.
- Reusable nested TEA lives in `src/Component/`: at the root when several page
  categories share it, otherwise in the category's folder.
- **A new file under `src/Data/` or `tests/Data/` needs a `.gitignore`
  negation.** The root ignores `data/`, and macOS matches it case-insensitively,
  so the file silently never gets committed. Run `git status` after adding one.
- Run the web gates in the root `AGENTS.md` before committing, and the
  [QA runbook](../docs/qa-runbook.md) for user-facing acceptance.
