# SQLite cutover runbook (Phase 9)

This runbook covers the production Postgres -> SQLite cutover and rollback
(`docs/sqlite-switch-plan.md` §8–§9). The implementation is
`tools/sqlite_switch/cutover.sh` (a thin wrapper around `cutover.py` and
`cutover_parity.py`).

The cutover is **driven from the operator's Mac**. The Mac has the local
tooling, the `calco-db` Docker Postgres, and the built backends; the remote
host `srt-n01-rivendell` only receives SSH commands. All database URLs and
database names are validated by `db_guard.py`; the write/restore/target guards
reject the production/dev database `calco` everywhere and never modify the
Postgres `calco` database or cluster.

## Safety rules

- **Mac-driven remote execution.** Remote steps run over
  `ssh nixypanda@srt-n01-rivendell` (the Mac must already be able to reach it;
  if plain SSH fails publickey, pass
  `--ssh-identity ~/.ssh/github-key`, which adds `-o IdentitiesOnly=yes`).
  Every privileged remote command uses `sudo -S -p ''` and receives the sudo
  password on stdin from `--sudo-password-file` (default
  `~/.dotfiles/passes/rivendell`, mode `0600`). The password is read per sudo
  call and is never echoed, logged, placed in argv, or stored in state/report
  files. A missing/unreadable password file fails closed.
- **No remote tooling assumption.** Rivendell needs no Python, sqlite3, sqlx,
  uv, or CalCo checkout. Local restore/migrate/parity/backup verification runs
  on the Mac; remote mutations use `systemctl`, `install`, `sha256sum`,
  `pg_dump`, `psql`, `curl`, and the Nix store's `sqlite3`/`zstd` resolved from
  the deployed backup unit.
- **Never touch the dev database `calco`.** Local rehearsal uses only
  `calco_prod_restore` (and disposable scratch databases/files) on the local
  `calco-db` container. Production `calco` is read-only during the cutover:
  only `pg_dump -Fc` and read-only `psql` queries touch it. Postgres data and
  its cluster stay untouched during the rollback window; `services.postgresql`
  remains enabled in SQLite mode and is removed only in Phase 10 cleanup.
- **Private local artifacts.** Dumps, reports, snapshots, state, and rehearsal
  output live under gitignored `data/cutover/` (default work dir
  `data/cutover/work`) with mode `0700`/files `0600`. Logs and errors never
  print passwords, session cookies, API keys, or row data. Never commit dumps,
  reports, snapshots, or work directories.
- **Loopback scratch ports.** Temporary parity backends bind only
  `127.0.0.1:3101` (Postgres) and `127.0.0.1:3102` (SQLite) after a free-port
  precheck, never port `3001`, and are stopped in `finally`. Any occupied port
  fails loudly; the tool never kills an existing listener. The production
  backend on rivendell listens on `127.0.0.1:3002` (not 8080; 8080 is
  qBittorrent).
- **Dry-run is inert.** `--dry-run` executes **no** external command (no SSH,
  `sudo`, `systemctl`, `git`, `docker`, `psql`, etc.), makes no filesystem
  changes, and prints commands without any password. It validates tool
  availability, guards, ports, target paths, and prints the ordered plan. A
  failed precondition exits nonzero.
- **Prestage then switch; deploy is operator-controlled.** Run `prestage`
  before the maintenance window/snapshot: it verifies a clean CalCo tree
  (only known local noise `frontend-web/public/version.json` and
  `.playwright-mcp/` is printed/allowed), verifies HEAD's `nix/module.nix` has
  the `database.engine`/sqlite module changes, pushes CalCo, verifies the
  pushed remote branch contains HEAD (`git ls-remote`), edits dotfiles
  `services/calco.nix` to `database.engine = "sqlite"` (asserts the edit and
  restores the file if a later step fails), streams `nix flake update calco`,
  and runs `just build rivendell` (no switch) so the outage does not include
  the build. Ordering: `prestage` -> `preflight` -> `snapshot` -> ... ->
  `deploy` (switch only: streams `nix flake update calco` and `just apply
  rivendell` so sudo prompts are visible). The script never pushes or applies
  dotfiles changes unless `--apply` is passed, and even then it stops for an
  interactive `yes` confirmation; `deploy` printed also refuses a dirty tree,
  stale HEAD module, or unpushed HEAD.

## CLI

Run from the repository root on the Mac (inside `nix develop` for local work):

```text
tools/sqlite_switch/cutover.sh [GLOBAL] <step> [COMMON/STEP OPTIONS]

Global options (accepted before or after the step):
  --dry-run                 plan only; zero commands/writes
  --work-dir DIR            private (0700) artifact/state directory
                            (default: data/cutover/work)
  -h, --help

Common options (accepted before or after the step):
  --pg-url URL              local Postgres maintenance URL; database must be
                            postgres (default:
                            postgres://calco:calco@localhost:5432/postgres)
  --restore-db NAME         local scratch restore database (default and only
                            allowed value: calco_prod_restore)
  --replace-scratch         allow dropping/recreating existing local scratch
                            DBs (calco_prod_restore/calco_parity_pg)
  --remote-host HOST        default srt-n01-rivendell
  --remote-user USER        default nixypanda
  --remote-port PORT        backend port on the remote host (default 3002)
  --ssh-identity PATH       optional ssh -i identity (with IdentitiesOnly=yes)
  --sudo-password-file PATH default ~/.dotfiles/passes/rivendell (stdin only)
  --dotfiles-dir DIR        default ~/.dotfiles
```

Steps: `prestage`, `preflight`, `snapshot`, `restore`, `migrate`, `parity`,
`install`, `deploy`, `abort`, `verify-deploy`, `smoke`, `backup`, `rollback`,
`all` (orchestration), and `rehearse` (local fake-remote rehearsal pipeline).
Ordering: `prestage` -> `preflight` -> `snapshot` -> ... -> `deploy` (switch
only).

Step options: `migrate` takes `--source-url`, `--allow-source-database`,
`--target`, `--report`; `parity`/`all`/`rehearse` take `--pg-backend PATH` and
`--sqlite-backend PATH`; `install` takes `--source PATH` and `--replace`;
`prestage`/`deploy`/`all` take `--apply`; `smoke` takes `--manual-smoke-ack`,
`--smoke-username`, `--smoke-password-file`, `--smoke-api-key-file` (or env
`CALCO_SMOKE_USERNAME`, `CALCO_SMOKE_PASSWORD`, `CALCO_SMOKE_API_KEY`);
`rehearse` takes `--fake-remote DIR` and `--fake-remote-dump PATH`. Secrets are
read from files/env only and are never printed.

`--work-dir` stores `state.json`, snapshot dump copies (`dumps/`), migrate
reports/manifest (`reports/`), pristine SQLite artifact (`pristine/`), parity
snapshots/report (`parity/`), rollback audit copies (`rollback/`), and
rehearsal reports (`rehearsal/`), all private.

## Step acceptance gates

0. **`prestage`** — pre-switch Mac preparation, run before `preflight` and
   `snapshot`: refuses a dirty CalCo tree (prints/allows only
   `frontend-web/public/version.json` and `.playwright-mcp/`), verifies HEAD
   `nix/module.nix` has `database.engine`/sqlite, and (with `--apply` +
   confirmation) runs `git push`, verifies `git ls-remote origin
   refs/heads/<branch>` matches HEAD, edits/asserts dotfiles
   `services/calco.nix` `database.engine = "sqlite"` (restoring the file on a
   later failure), streams `nix flake update calco`, and runs `just build
   rivendell` (no switch). Printed mode prints the exact steps without
   pushing/editing/building.

1. **`preflight`** — read-only on both sides, and runs before stopping
   anything. Mac checks: required tools (`python3`, `psql`, `pg_dump`,
   `pg_restore`, `sqlite3`, `zstd`, `sqlx`, `curl`, `ssh`, `scp`, `docker`),
   `db_guard` self-checks (reject `calco` as target/restore/source and reject
   DSN query/fragment tricks), local `calco-db` Docker container running,
   local Postgres reachable, local scratch names `calco_prod_restore` /
   `calco_parity_pg` free (unless `--replace-scratch`), ports 3101/3102 free,
   work dir writable, password file readable. Remote read-only checks:
   `calco-backend.service` active, `http://127.0.0.1:3002/api/health` = `ok`,
   `sudo -S -p '' true` works via stdin, `/run/agenix/calcoEnv` **names only**
   contain no `DATABASE_URL` key, and a read-only
   `sudo -u calco psql -d calco ...` query reports zero active imports
   (`imports.status IN ('pending','running')`). Safe to rerun.
2. **`snapshot`** — re-checks active imports **before** stopping anything, then
   runs `sudo -S -p '' systemctl stop calco-backend.service`, verifies it is
   inactive, and streams `sudo -S -p '' -u calco pg_dump -Fc -d calco` to a new
   timestamped private dump under `<work-dir>/dumps/` atomically (mode `0600`,
   sha256 recorded). Captures `_sqlx_migrations` + 24-table counts read-only as
   the rollback baseline (mode `0600`). Re-snapshotting invalidates stale
   migrate/parity/install/restore/backup/rollback state and deletes stale
   downstream artifacts inside the work dir. Local rehearsal copies the
   supplied `--fake-remote-dump` into the work dir as the simulated snapshot.
3. **`restore`** — local only. Requires a completed snapshot whose dump sha256
   still matches state. Refuses an existing `calco_prod_restore` unless
   `--replace-scratch`; when replacing, terminates only that database's
   connections and drops/recreates only `calco_prod_restore`. Runs
   `pg_restore --no-owner --no-privileges --exit-on-error`, then
   `sqlx migrate run --source backend/migrations/postgres --database-url
   .../calco_prod_restore`, verifies no pending migrations and that all
   captured production migration rows/checksums and 24-table counts match the
   snapshot baseline, runs `ANALYZE`, verifies
   `current_database() == calco_prod_restore`, and records the restore identity
   (dump sha256 + migrations + counts) for migrate provenance. If the restore
   identity changes, stale downstream migrate/parity artifacts are invalidated.
4. **`migrate`** — runs `migrate.py migrate --allow-source-database
   calco_prod_restore --source-url .../calco_prod_restore --target
   <partial> --report <partial>`. The report gate is fail-closed on all
   fields/types: `format_version == 1`, non-empty `migrated_at`,
   `elapsed_seconds >= 0`, `source_database == calco_prod_restore`,
   `clean is true`, `failures == []`, exactly the 24 application tables, every
   per-table count/expected count/64-hex checksum/expected checksum/
   column_types/raw_encoding (checked true, uuid/timestamp digest maps with
   match true and matching 64-hex digests)/json_canonical true/spot_checks,
   and all required checks (`integrity_check`, `foreign_key_check`,
   `raw_encoding` checked with columns_checked > 0, `schema`,
   `sqlx_migrations` v1 baseline 48-byte SHA-384 bookkeeping, `manifest`,
   `seed_validation`, `source_snapshot`). Then checks pristine SQLite
   integrity/FK/sqlx v1 installed/0 pending. Outputs are built at temp partial
   paths, verified, atomically renamed into place, and accompanied by a
   manifest recording sha256/size/report sha256 and provenance (dump sha256 +
   restore identity + restore DB). A rerun reuses an existing artifact only if
   the report is valid and the manifest provenance, artifact sha256/size,
   report sha256, and pristine check all match; an existing target without a
   valid matching-provenance artifact fails closed. Failed migrate runs delete
   their partial target/report/sidecars and never leave a published artifact.
5. **`parity`** — local only, requires clean migrate provenance and unchanged
   pristine artifact checksum. Creates disposable copies from
   `calco_prod_restore` (`calco_parity_pg` and migrated SQLite files), injects
   deterministic scratch read-only API key + user/admin session fixtures only
   into those disposable copies (never into the pristine artifact), and uses
   the committed data-derived request builder (`parity_requests.py`, ported
   from the production rehearsal builder; deterministic seed `20261217`;
   **653 requests on the prod restore** across categories: admin 2,
   custom_foods 240, diary 74, diary_preferences 1, goals 26, history 44,
   imports 3, mcp 46, meals 7, nutrients 29, nutrition_details 52,
   product_details 36, search 93; all reads except POST `/api/logs/last-used`
   and MCP read tools; excludes `/api/ai/*`, writes, and network barcode
   lookups). The builder records `parity/requests.json` (seed/category
   counts/requests) and `parity/request-derivation.json`. Starts Postgres on
   `127.0.0.1:3101` and SQLite on `127.0.0.1:3102`, captures normalized
   snapshots, requires an empty `api_snapshot.py diff`, recaptures SQLite on a
   second fresh copy and requires byte-identical normalized output. Missing
   request, unexpected status, login/auth failure, diff, non-determinism,
   **or cleanup errors** fail closed and stop backends in `finally`.
   Afterward verifies the pristine artifact checksum is unchanged and no
   parity scratch token hashes appear in `api_keys`/`sessions`.
6. **`install`** — requires clean migrate + parity gates and an inactive remote
   backend. Verifies pristine artifact integrity/FK/migrations, manifest/
   report checksums, provenance, no `-wal`/`-shm` sidecars, and no parity
   scratch credentials. `scp` the pristine artifact to a remote temp directory
   under `/tmp/calco-cutover-*`, inspect existing `/var/lib/calco/calco.db` and
   sidecars. Refuses a differing existing db/sidecar unless `--replace`;
   `--replace` first makes a privileged copy (including sidecars) under
   `/var/backup/calco/pre-install-<ts>.db` (mode `0600` `calco:calco`). Creates
   `/var/lib/calco` `0750 calco:calco` if absent, removes stale sidecars,
   installs the artifact with `sudo -S -p '' install -o calco -g calco -m 0600
   ... /var/lib/calco/calco.db`, verifies the remote `sudo sha256sum`, mode
   `600`, owner/group `calco:calco`, and no sidecars, and removes the remote
   temp directory in `finally`. A byte-identical sidecar-free existing file is
   a no-op.
7. **`deploy`** — switch only (after prestage/preflight/snapshot/...):
   refuses a dirty CalCo tree (prints/allows only known noise), verifies HEAD
   `nix/module.nix` has `database.engine`/sqlite, and verifies the pushed
   remote branch contains HEAD (`git ls-remote origin refs/heads/<branch>`).
   Printed steps do not push/apply; `--apply` stops for interactive `yes`
   confirmation, then pushes (no-op if already pushed), re-verifies remote
   branch contains HEAD, edits/asserts dotfiles
   `services/calco.nix` `database.engine = "sqlite"` (restores the file if a
   later step fails), streams `nix flake update calco`, and streams `just
   apply rivendell` so sudo prompts are visible; cancellation exits nonzero
   without changes. After deploy run `verify-deploy`, `smoke`, `backup`.
7b. **`abort`** — pre-deploy recovery. Before deploy (effective Postgres or
   backend stopped with the Postgres migrate unit) it runs
   `sudo -S -p '' systemctl start calco-backend.service`, verifies health on
   `:3002` and effective `DATABASE_URL` is `postgres://`, and leaves the
   installed SQLite file unused at `/var/lib/calco/calco.db` (remove only
   after a privileged backup if desired). If the deployment is already using
   SQLite (`sqlite://` effective URL or SQLite migrate unit), `abort` refuses
   and directs the operator to the rollback procedure (during/after deploy
   failure use `rollback`).
8. **`verify-deploy` / `smoke`** — remote read-only over SSH. `verify-deploy`
   checks `http://127.0.0.1:3002/api/health` = `ok`, `/api/version` 200,
   effective `DATABASE_URL` read from `/proc/<MainPID>/environ` equals
   `sqlite:///var/lib/calco/calco.db`, `systemctl cat calco-migrate.service`
   uses `share/calco/migrations/sqlite` (not postgres),
   `calco-backup.timer` (alias `calco-sqlite-backup.timer`) is active,
   `postgresql.service` is still loaded, and `sudo test -d /var/lib/postgresql`
   succeeds (rollback window retained). `smoke` checks health/version/
   effective URL and, with operator credentials, runs read-only authenticated
   checks via a remote `sh -s` script fed on stdin (login/session, search,
   diary, recent history, goal GET, one MCP read tool call; cookie sent
   explicitly so `Secure` cookies still work over loopback HTTP); prints the
   manual checklist (browser login, search, log food, diary, history, goals,
   MCP tool call, iOS app). Without credentials, automated checks are skipped
   only with explicit `--manual-smoke-ack`.
9. **`backup`** — requires `calco-backup.timer` enabled (`is-enabled`) **and**
   active (`is-active`), records existing `/var/backup/calco` artifacts,
   triggers `sudo -S -p '' systemctl start calco-sqlite-backup.service`
   (service alias; underlying unit `calco-backup.service`), requires a fresh
   `/var/backup/calco/calco-*.db.zst` artifact with mode `0600`/owner
   `calco:calco`, resolves the absolute Nix store paths of `sqlite3` and
   `zstd` from `systemctl cat`/`systemctl show` (and the generated start script
   if needed), decompresses to a private temp file, checks `PRAGMA
   integrity_check` = `ok`, empty `PRAGMA foreign_key_check`, the sqlx v1
   baseline checksum, and compares 24-table counts against a consistent live
   snapshot. `live_counts` runs one SQL statement (SQLite consistent read);
   because a write can land between the backup snapshot and that check, one
   fresh backup+compare retry is attempted before failing closed on persistent
   mismatch. Removes its temp file.
10. **`rollback`** — detects an already-rolled-back Postgres deployment and
    verifies it as a no-op (health on :3002 + Postgres baseline unchanged);
    otherwise stops `calco-backend.service` (verifies inactive), stops
    `calco-backup.timer` with `sudo -S -p '' systemctl stop calco-backup.timer`
    (allowing an already-inactive timer), makes a privileged copy of
    `/var/lib/calco/calco.db` + sidecars to
    `/var/backup/calco/rollback-<UTC timestamp>.db` (mode `0600`
    `calco:calco`, never deleting the original), reads Postgres
    `_sqlx_migrations` + 24-table counts read-only and requires them to be
    identical to the cutover snapshot baseline, then prints the Mac flip steps
    (edit dotfiles `database.engine = "postgres"`, `nix flake update calco` if
    needed, `just apply rivendell`, health check on
    `http://127.0.0.1:3002/api/health`). It warns that SQLite-era writes are
    lost in Postgres unless back-ported. Rerun after the operator flips to
    verify the Postgres deployment idempotently.
11. **`all`** — checks the remote effective `DATABASE_URL` first and refuses
    to re-run pre-deploy steps if the deployment is already using SQLite
    (`sqlite://`); otherwise runs `preflight`, `snapshot`, `restore`,
    `migrate`, `parity`, `install`, and `deploy` (print steps; `--apply`
    requires confirmation). Dry-run prints the plan without external commands.
12. **`rehearse`** — local full pipeline with a fake remote directory: creates
    fake remote state, runs the same steps against it, simulates the deploy
    transition, starts a local SQLite backend on :3002, runs
    verify-deploy/smoke/backup, then rolls back and verifies both rollback and
    already-Postgres no-op. Never contacts rivendell or uses sudo/systemd.

## Module behavior notes

- SQLite mode only (`database.engine = "sqlite"`): both `calco-migrate.service`
  and `calco-backend.service` have an `ExecStartPre` guard asserting the
  **effective** `$DATABASE_URL == sqlite:///var/lib/calco/calco.db` (because
  systemd `EnvironmentFile` overrides `Environment=`, a stray `DATABASE_URL`
  in the secrets file cannot silently redirect SQLite mode). The migrate unit
  also creates the missing SQLite file after the guard (`sqlx migrate run` does
  not create it). Default Postgres units stay byte-identical to the pre-cutover
  module output; no guard/StateDirectory/alias is added in Postgres mode.
- The backup unit is `calco-backup.service` / `calco-backup.timer` with aliases
  `calco-sqlite-backup.service` / `calco-sqlite-backup.timer`.
- Backup retention chooses the newest artifact by **mtime** (tie-broken by
  filename), not by filename timestamp, and always protects the just-published
  artifact. A file is pruned when either its filename timestamp or its mtime
  is older than the retention cutoff. This closes the future-dated-filename
  edge where a misnamed file could otherwise shield itself from pruning.
- **Pre-existing fresh-host race:** NixOS creates `ensureUsers`/`ensureDatabases`
  in `postgresql-setup.service` after `postgresql.service`. The production
  module's default Postgres ordering is intentionally unchanged; the VM tests
  add an explicit test-only `after`/`requires = [ "postgresql-setup.service" ]`
  override on `calco-migrate.service` (documented in `nix/vm-tests.nix`) and
  module evaluation asserts the default units do not gain that ordering. This
  is listed for the user as a pre-existing fresh-host race.

## Production cutover procedure (Mac-driven)

### 0. Prerequisites

- Run from `/Users/nixypanda/Documents/wellbeing/CalCo` on the Mac inside
  `nix develop` (local tools include `psql`/`pg_restore` 16, `sqlite3`, `zstd`,
  `sqlx`, `docker`, `curl`, `ssh`, `scp`).
- Local `calco-db` Docker Postgres is running on `localhost:5432` and accepts
  the maintenance URL `postgres://calco:calco@localhost:5432/postgres` (or
  pass `--pg-url` privately). Never use database `calco` as a local target.
- Build both backend closures locally on the Mac (not on rivendell):

  ```bash
  nix develop -c cargo build --manifest-path backend/Cargo.toml --locked \
    --target-dir data/cutover/build-pg
  nix develop -c cargo build --manifest-path backend/Cargo.toml --locked \
    --no-default-features --features engine-sqlite \
    --target-dir data/cutover/build-sqlite
  PG_BACKEND=data/cutover/build-pg/debug/calco-backend
  SQLITE_BACKEND=data/cutover/build-sqlite/debug/calco-backend
  WORK=data/cutover/work
  ```

- Confirm the sudo password file exists (mode `600`) and never print or copy
  it: `ls -l ~/.dotfiles/passes/rivendell`. Plain
  `ssh nixypanda@srt-n01-rivendell true` fails publickey on this Mac, so the
  `COMMON` args below include `--ssh-identity ~/.ssh/github-key`.
- Confirm `~/.dotfiles/services/calco.nix` and the host port (`3002`) match the
  expected deployment; the cutover tool defaults to `--remote-port 3002`.
- Announce a short maintenance window and ensure no active imports are running
  (preflight/snapshot refuse nonzero active imports before stopping anything).

### 1. Prestage (before maintenance window; ordering prestage -> preflight -> snapshot -> ... -> deploy)

Prestage prepares the pushed CalCo commit, dotfiles engine edit, flake lock
update, and `just build rivendell` **before** stopping the backend, so the
outage does not include the Nix build. It refuses a dirty tree (known local
noise `frontend-web/public/version.json` and `.playwright-mcp/` is printed but
allowed), verifies HEAD's `nix/module.nix` has `database.engine`/sqlite, and
verifies the pushed remote branch contains HEAD.

```bash
COMMON=(--work-dir "$WORK" --pg-url postgres://calco:calco@localhost:5432/postgres \
  --replace-scratch --ssh-identity ~/.ssh/github-key \
  --sudo-password-file ~/.dotfiles/passes/rivendell)
# --ssh-identity ~/.ssh/github-key is required here because plain
# `ssh nixypanda@srt-n01-rivendell` fails publickey on this Mac.
# --replace-scratch keeps preflight consistent with restore when the local
# scratch database calco_prod_restore already exists.

nix develop -c tools/sqlite_switch/cutover.sh --dry-run "${COMMON[@]}" prestage
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" prestage
# With explicit user go-ahead and confirmation (pushes CalCo, edits dotfiles,
# streams nix flake update calco, runs just build rivendell with no switch):
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" prestage --apply
```

### 2. Preflight (dry-run first, then real read-only preflight)

```bash
nix develop -c tools/sqlite_switch/cutover.sh --dry-run "${COMMON[@]}" preflight
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" preflight
```

Dry-run prints the plan without executing external commands or printing the
password. Real preflight is read-only on rivendell (backend active, :3002
health, sudo via stdin, `calcoEnv` names only without `DATABASE_URL`, zero
active imports).

### 3. Snapshot production (stops backend, dumps to Mac)

```bash
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" snapshot
```

Checks active imports first, then stops `calco-backend.service` via
`sudo -S -p ''`, verifies inactive, streams `sudo -u calco pg_dump -Fc -d
calco` into `data/cutover/work/dumps/prod-<UTC>.dump` (mode `0600`), records
sha256, and captures `_sqlx_migrations` + 24-table counts as the rollback
baseline. Any previous stale migrate/parity/install artifacts are invalidated.

### 4. Restore locally into `calco_prod_restore`

```bash
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" restore
```

`--replace-scratch` is required if `calco_prod_restore` already exists; the
tool drops/recreates only `calco_prod_restore`, runs `pg_restore`, applies
`sqlx migrate run` against `backend/migrations/postgres`, and verifies the
captured migrations/counts and restore identity.

### 5. Migrate to pristine SQLite with report/provenance gates

```bash
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" migrate
```

### 6. Local read-only API parity on disposable copies

```bash
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" parity \
  --pg-backend "$PG_BACKEND" --sqlite-backend "$SQLITE_BACKEND"
```

Requires empty diff and byte-identical SQLite recapture, cleanup errors fail,
and the pristine artifact checksum is checked before/after.

### 7. Install pristine `calco.db` on rivendell (backend already stopped)

```bash
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" install
```

Uses `scp` to a remote temp directory and privileged `install` into
`/var/lib/calco/calco.db` (`0600 calco:calco`, dir `0750`), verifies remote
`sha256sum`/mode/owner, refuses a differing existing db/sidecar unless
`--replace` (which backs up old db+sidecars under `/var/backup/calco/`), and
removes the remote temp directory.

### 8. Deploy the SQLite module (operator action; switch only)

```bash
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" deploy
# With explicit user go-ahead and confirmation (streams flake update + switch):
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" deploy --apply
```

Deploy verifies the clean tree/HEAD module and that the pushed remote branch
contains HEAD, then prints/runs the switch-only steps:

1. Prestage prerequisite already done: clean/pushed HEAD, dotfiles
   `/Users/nixypanda/.dotfiles/services/calco.nix` has
   `services.calco.database.engine = "sqlite";`, flake lock updated, and
   `just build rivendell` completed before snapshot.
2. `deploy --apply` stops for an interactive `yes` confirmation, pushes (no-op
   if already pushed), re-verifies remote branch contains HEAD, edits/asserts
   the dotfiles engine line (restoring the file if a later step fails),
   streams `nix flake update calco` output, and streams `just apply rivendell`
   output so sudo prompts are visible.
3. Then run `verify-deploy`, `smoke`, `backup` from the Mac.

The module keeps `services.postgresql` enabled, disables
`services.postgresqlBackup` only in SQLite mode, enables
`calco-backup.timer`/`calco-sqlite-backup.timer`, and runs the SQLite migrate
oneshot (no-op on the installed v1 file).

### 9. Verify deployment, smoke, and immediate backup (remote via SSH)

```bash
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" verify-deploy
# With operator credentials in env/files (never hardcoded/printed):
#   CALCO_SMOKE_USERNAME=... CALCO_SMOKE_PASSWORD=... CALCO_SMOKE_API_KEY=...
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" smoke
# Or, if credentials are unavailable, acknowledge the manual checklist:
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" smoke --manual-smoke-ack
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" backup
```

`verify-deploy`/`smoke` use SSH `curl` on `http://127.0.0.1:3002`, check the
effective `DATABASE_URL` from `/proc/<MainPID>/environ`, and run read-only
authenticated checks. `backup` triggers `calco-sqlite-backup.service`, resolves
the deployed store-path `sqlite3`/`zstd`, verifies the new compressed artifact
and its 24-table counts against a consistent snapshot. Complete the manual
smoke checklist: browser login, search, log food, diary, history, goals, MCP
tool call, iOS app.

### 10. `all` orchestration

`cutover.sh "${COMMON[@]}" all --pg-backend "$PG_BACKEND" --sqlite-backend
"$SQLITE_BACKEND"` runs preflight/snapshot/restore/migrate/parity/install/deploy
(print steps unless `--apply` + confirmation). Before doing any pre-deploy
step it reads the remote effective `DATABASE_URL` and **refuses** if the
deployment is already using SQLite (`sqlite://`); use `verify-deploy`,
`smoke`, `backup`, or `rollback` after deploy instead.

## Post-cutover cleanup

After the cutover is verified (and separately from the rollback window):

- Local scratch restore database: drop only `calco_prod_restore` (and any
  disposable `calco_parity_pg`) from the local `calco-db` container once
  retention policy allows; never touch local dev `calco`. Example:

  ```bash
  psql "postgres://calco:calco@localhost:5432/postgres" -X -v ON_ERROR_STOP=1 \
    -c 'DROP DATABASE IF EXISTS "calco_prod_restore"'
  psql "postgres://calco:calco@localhost:5432/postgres" -X -v ON_ERROR_STOP=1 \
    -c 'DROP DATABASE IF EXISTS "calco_parity_pg"'
  ```

- Remove local dumps, snapshots, reports, and work state under `data/cutover/`
  per the operator's data-retention policy (they contain personal data;
  gitignored, mode `0700`/`0600`). Do not leave dumps indefinitely on disk.
- Remote rollback/pre-install copies under `/var/backup/calco/` and the
  original `/var/lib/calco/calco.db` are preserved during the rollback window
  and pruned only per policy; Postgres `/var/lib/postgresql` and
  `/var/backup/postgresql` remain untouched until Phase 10 cleanup.
- `cutover_parity` cleanup failures fail the parity gate (no silent leftover
  scratch databases/copies).

## Abort / recovery (before deploy vs after deploy failure)

- **Before deploy** (snapshot stopped the backend, SQLite file may be
  installed but unused): run `cutover.sh "${COMMON[@]}" abort`. It checks the
  migrate unit is still Postgres, runs `sudo -S -p '' systemctl start
  calco-backend.service`, waits for health on `:3002`, verifies effective
  `DATABASE_URL` is `postgres://`, and leaves `/var/lib/calco/calco.db` unused
  (remove it only after a privileged backup if desired). This restores service
  on Postgres without running the cutover switch.
- **Permanent abort after prestage** (you do not intend to retry the cutover
  soon): revert the prestaged dotfiles changes before any later `just apply
  rivendell`:

  ```bash
  git -C ~/.dotfiles checkout -- flake.lock services/calco.nix
  ```

  Use this only if `flake.lock` and `services/calco.nix` were the only
  dotfiles changes; otherwise revert those two files deliberately. On a retry,
  keep them prestaged (dotfiles engine `sqlite` + updated `flake.lock`).
  **Do not change the CalCo HEAD or the dotfiles HEAD between prestage and
  deploy**; the prestaged build/switch assumes the same CalCo commit and
  dotfiles state. If either changes, rerun `prestage` before deploying.
- **During/after deploy failure** (deployment is using SQLite, or deploy
  switch failed after applying SQLite): `abort` refuses; follow the rollback
  procedure below (stop SQLite backend/timer, preserve SQLite backup, verify
  Postgres baseline, flip dotfiles back to `postgres`, `just apply rivendell`,
  verify health on `:3002`).

## Rollback procedure (Mac-driven)

During the rollback window (e.g. 2–4 weeks) Postgres data and
`_sqlx_migrations` remain intact.

```bash
# Stops remote SQLite backend and calco-backup.timer (allowing inactive),
# preserves SQLite db+sidecars to /var/backup/calco/rollback-<ts>.db,
# verifies Postgres baseline identical, prints Mac flip steps + health check:
nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" rollback
```

The tool prints the exact Mac steps:

1. Edit `/Users/nixypanda/.dotfiles/services/calco.nix` to set
   `services.calco.database.engine = "postgres";` (or remove the line; default
   is `postgres`).
2. In `/Users/nixypanda/.dotfiles`: `nix flake update calco` only if a CalCo
   rollback commit was pushed, otherwise skip.
3. In `/Users/nixypanda/.dotfiles`: `just apply rivendell`.
4. Verify health: `ssh nixypanda@srt-n01-rivendell 'curl -fsS
   http://127.0.0.1:3002/api/health'` (or rerun `cutover.sh rollback`, which is
   an idempotent no-op once Postgres is active and verifies the baseline).

The original `/var/lib/calco/calco.db` is never deleted; the rollback backup
under `/var/backup/calco/rollback-*.db` is kept for audit/back-port. **Writes
made on SQLite after cutover are lost in Postgres unless back-ported**; keep
the window short.

## Local rehearsal procedure (fake remote, no rivendell contact)

Local rehearsal uses the real Mac-driven tooling with a local fake-remote
directory, a user-supplied production dump copy, local Postgres, real built
backend binaries, and no sudo/systemd/rivendell contact. It never touches the
dev `calco` database.

1. Place the user-supplied prod dump copy under gitignored `data/cutover/`
   (never fetch from rivendell or commit it; keep `data/cutover` mode `0700`
   and dumps mode `0600`). The rehearsal command below uses the existing
   `data/backups/calco-prod-20261217-150808.dump` copy.
2. Start local Postgres 16 (`calco-db` container) and verify database list
   first; never restore into `calco`.
3. Build the Postgres and SQLite backends into `data/cutover/build-pg` /
   `data/cutover/build-sqlite` as shown in prerequisites.
4. Dry-run then run the fake-remote rehearsal (fresh work/fake-remote dirs are
   recommended; `--replace-scratch` allows reusing `calco_prod_restore`):

   ```bash
   COMMON=(
     --work-dir data/cutover/rehearse-work \
     --pg-url postgres://calco:calco@localhost:5432/postgres
   )
   nix develop -c tools/sqlite_switch/cutover.sh --dry-run "${COMMON[@]}" rehearse \
     --replace-scratch \
     --pg-backend data/cutover/build-pg/debug/calco-backend \
     --sqlite-backend data/cutover/build-sqlite/debug/calco-backend \
     --fake-remote data/cutover/rehearse-remote \
     --fake-remote-dump data/backups/calco-prod-20261217-150808.dump
   nix develop -c tools/sqlite_switch/cutover.sh "${COMMON[@]}" rehearse \
     --replace-scratch \
     --pg-backend data/cutover/build-pg/debug/calco-backend \
     --sqlite-backend data/cutover/build-sqlite/debug/calco-backend \
     --fake-remote data/cutover/rehearse-remote \
     --fake-remote-dump data/backups/calco-prod-20261217-150808.dump
   ```

   `rehearse` runs preflight, fake-remote snapshot (copies the supplied dump
   and computes a baseline via a disposable local PG scratch DB), restore into
   `calco_prod_restore`, migrate + strengthened report/provenance gate, local
   read-only parity (`127.0.0.1:3101` PG vs `127.0.0.1:3102` SQLite, empty diff,
   deterministic SQLite recapture, pristine checksum unchanged), install into
   the fake remote directory (`0600`), deploy step print, simulated deploy
   transition, local SQLite backend on :3002 for verify-deploy/smoke, backup
   script/artifact verification, rollback backup/baseline check, and
   already-Postgres rollback no-op. Backends are stopped in `finally`; work
   artifacts stay in the private work dir and the fake remote directory.
5. Gated pytest integration (skipped unless explicitly supplied):

   ```bash
   CALCO_CUTOVER_PROD_DUMP=data/backups/calco-prod-20261217-150808.dump \
   CALCO_CUTOVER_LOCAL_PG_URL=postgres://calco:calco@localhost:5432/postgres \
   CALCO_CUTOVER_PG_BACKEND=data/cutover/build-pg/debug/calco-backend \
   CALCO_CUTOVER_SQLITE_BACKEND=data/cutover/build-sqlite/debug/calco-backend \
   nix develop -c bash -c 'cd tools/sqlite_switch && uv run pytest -q tests/test_cutover_integration.py'
   ```

## Rehearsal log

Local-only record (no PII, no rivendell mutation):

- Date/timestamp: 2026-12-17T13:31:06Z .. 2026-12-17T13:32:23Z
- Commit: `575b7190` + Phase 9 working tree changes (uncommitted during
  rehearsal; no prod/rivendell application)
- Command: dry-run then `cutover.sh --work-dir data/cutover/rehearse-work-3
  rehearse --replace-scratch --pg-url
  postgres://calco:calco@localhost:5432/postgres --pg-backend
  data/cutover/build-pg/debug/calco-backend --sqlite-backend
  data/cutover/build-sqlite/debug/calco-backend --fake-remote
  data/cutover/rehearse-remote-3 --fake-remote-dump
  data/backups/calco-prod-20261217-150808.dump`
- Snapshot: `prod-20261217-133106.dump` under
  `data/cutover/rehearse-work-3/dumps/` (mode `0600`), SHA-256
  `16938a83e9a81f07df9e1713e2e78a7e6cfa7239da0a28233ce6e56e689d2bca`,
  25 captured Postgres migrations + 24-table baseline.
- Artifacts: `data/cutover/rehearse-work-3/reports/migrate-report.json`,
  `data/cutover/rehearse-work-3/reports/migrate-artifact.json`,
  `data/cutover/rehearse-work-3/pristine/calco.db` (SHA-256
  `378b9f6a0a3ce2817f42367b5ba40ac478cb779518683abce2f791b30daa263a`),
  `data/cutover/rehearse-work-3/parity/parity-report.json` (empty
  `api-diff.txt`), `data/cutover/rehearse-work-3/rehearsal/rehearsal-report.json`,
  fake remote `/var/lib/calco/calco.db` and
  `/var/backup/calco/calco-20261217-133222.db.zst` +
  `rollback-20261217-133223.db`.
- Result: preflight/snapshot/restore/migrate/parity/install/deploy/
  verify-deploy/smoke/backup/rollback/rollback-no-op all succeeded (`rc=0`);
  migrate clean report for exactly 24 tables with provenance matching
  snapshot/restore; **653-request** data-derived read-only API parity
  (seed `20261217`; categories: admin 2, custom_foods 240, diary 74,
  diary_preferences 1, goals 26, history 44, imports 3, mcp 46, meals 7,
  nutrients 29, nutrition_details 52, product_details 36, search 93) with
  empty diff and byte-identical SQLite recapture; fake-remote install verified
  pristine sha256 at install time and mode `0600` (after the simulated SQLite
  backend ran, the live file bytes changed as expected from WAL checkpointing);
  backup artifact mode `0600`/owner `calco:calco`, integrity/FK/migration
  checksum pass, 24-table counts match live consistent snapshot; rollback
  backup created and Postgres baseline identical.
- Test coverage: `tests/test_cutover_unit.py` covers host-mode SSH/sudo runner
  (every mutation uses `sudo -S -p ''`, password only on stdin, never argv/log,
  imports check before stop before dump), fail-closed report validator
  mutations, provenance reuse/invalidation, failed-migrate partial cleanup,
  parity cleanup failures, deploy confirmation, and `all` refusal after
  SQLite deploy; `tests/test_cutover_dryrun.py` covers zero external commands
  and redaction; `tests/test_cutover_integration.py` is the gated fake-remote
  rehearsal.
