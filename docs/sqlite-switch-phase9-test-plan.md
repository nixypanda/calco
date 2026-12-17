# SQLite switch Phase 9 — production Nix module + cutover preparation test plan

Scope: plan §8 and §9 (production Nix module, VM tests, cutover/rollback
tooling, deployment docs). Read `docs/sqlite-switch-plan.md` §2, §8, §9,
`docs/sqlite-switch-execution.md`, `nix/{module,backend,module-test}.nix`,
`flake.nix`, `docs/deployment.md`, `tools/sqlite_switch/README.md`, and the
consumer `/Users/nixypanda/.dotfiles/services/calco.nix` (read-only).

**Deliverables under test**

- `nix/module.nix`: `services.calco.database.engine`, SQLite mode wiring,
  SQLite backup unit/timer, unchanged Postgres default.
- `nix/backend.nix` + `flake.nix`: SQLite backend package built with
  `--no-default-features --features engine-sqlite`; both migration trees
  shipped.
- `nix/module-test.nix` (and any VM-test module it imports): evaluation checks
  for both engines plus runnable NixOS VM tests.
- `tools/sqlite_switch/cutover.sh` (+ helper Python if useful) and
  `docs/sqlite-cutover-runbook.md`: idempotent §9 runbook, dry-run, local
  rehearsal, rollback.
- `docs/deployment.md`: SQLite setup, backup/restore, rollback.
- Tests: `tools/sqlite_switch/tests/test_cutover*.py` (and VM test files).

**Out of scope until the user's explicit go-ahead**

- Applying anything to `srt-n01-rivendell` (no `nixos-rebuild`, no
  `systemctl` changes, no sudo, no cutover execution, no writing
  `/var/lib/calco` or `/var/backup/calco`, no downloading prod dumps). The
  only allowed remote action in this phase is the unprivileged, store-only
  `nix build` VM-test run described below, in a temporary directory.
- Pushing to GitHub or updating the dotfiles `calco` flake lock/input.
- Editing `/Users/nixypanda/.dotfiles` (read-only).
- Phase 10 cleanup: do **not** remove `services.postgresql`, Postgres
  packaging, `engine-postgres`, or `migrations/postgres/` in this phase.

**Hard rules for every test and tool**

- Never connect to or write Postgres database `calco` locally or on
  rivendell. Cutover/rehearsal tests use `calco_validation` (existing
  fixtures) or a separately named restore DB (`calco_prod_restore`), and all
  write tools must reject `calco` via `db_guard`.
- No test backend on port `3001`. Temporary backends use `127.0.0.1:3101`
  (Postgres) and `127.0.0.1:3102` (SQLite) after a free-port precheck; stop
  them in `finally`/traps and fail loudly if a port is occupied.
- Run local repo commands through `nix develop -c ...` (for example
  `nix develop -c bash -c 'cd tools/sqlite_switch && uv run pytest -q tests'`).
- Prod dumps, API snapshots, and cutover reports contain personal data: only
  under gitignored paths (`data/...`) or host-only work directories with mode
  `0700`/files `0600`; never commit them.

## Fixed module contracts (what the evaluation tests pin)

1. **Option:** `services.calco.database.engine` is
   `types.enum [ "postgres" "sqlite" ]`, **default `"postgres"`**. Existing
   options `databaseUser`, `databaseName`, `secretsFile`, `backendPackage`,
   `frontendPackage`, and `assistant.*` keep their names/types/defaults. An
   invalid engine fails Nix evaluation. `databaseName`/`databaseUser` remain
   the Postgres settings and are ignored by the SQLite path.
2. **Default (Postgres) behaviour is unchanged.** With the option unset (as
   in the dotfiles today), evaluated `systemd.services.calco-migrate`,
   `systemd.services.calco-backend`, `services.postgresql`,
   `services.postgresqlBackup`, and the default backend package are
   equivalent to pre-Phase-9 output: Postgres migrate source, Postgres
   `DATABASE_URL`, `after`/`requires = postgresql.service` on migrate,
   `postgresqlBackup.enable = true`, no SQLite backup timer active, no
   `/var/lib/calco` `StateDirectory`/`ReadWritePaths` added to the Postgres
   units, `packages.default` still the Postgres backend. Flipping only
   `services.calco.database.engine = "sqlite"` (dotfiles sets no
   `backendPackage`) must be sufficient to select the SQLite build.
3. **SQLite backend package:** flake exposes a SQLite backend package (name it
   `packages.<system>.backend-sqlite`, with `packages.<system>.backend` still
   Postgres). The SQLite derivation builds the backend with
   `--no-default-features --features engine-sqlite`; both derivations still
   install both `share/calco/migrations/postgres` and
   `share/calco/migrations/sqlite`. A consumer-supplied
   `backendPackage` override is still honoured in both engine modes.
4. **SQLite paths:** database file is fixed at
   `/var/lib/calco/calco.db` (`sqlite:///var/lib/calco/calco.db`), with
   SQLite WAL sidecars `/var/lib/calco/calco.db-wal` and `-shm`. Both
   `calco-migrate` and `calco-backend` run as `cfg.databaseUser`
   (`calco:calco`), use `StateDirectory = "calco"` (directory `0750` or
   stricter, files not world/group-readable; e.g. `UMask = "0077"`), and
   keep `ProtectSystem = "strict"` while `ReadWritePaths` allows writing the
   DB and both WAL sidecars (either the directory `/var/lib/calco` or all
   three paths). `calco-migrate` runs
   `${sqlxCli}/bin/sqlx migrate run --source <sqlite backend package>/share/calco/migrations/sqlite`
   with `DATABASE_URL=sqlite:///var/lib/calco/calco.db`, `Type=oneshot`,
   `RemainAfterExit=yes`, `requiredBy`/`before` `calco-backend.service`, and
   `restartTriggers = [ cfg.backendPackage ]`. SQLite-mode migrate/backend
   units must not `Requires`/`After` `postgresql.service` (the SQLite service
   must start with Postgres stopped).
5. **Postgres kept during rollback window:** in SQLite mode the module still
   leaves `services.postgresql.enable = true` (unchanged module definition,
   not `mkForce false`), its cluster `/var/lib/postgresql` and `/var/backup/postgresql`
   untouched, and never drops/alters the `calco` database. It disables
   `services.postgresqlBackup` in SQLite mode (replaced by the SQLite backup
   timer); Postgres mode keeps it enabled.
6. **SQLite backup:** new `calco-backup.service` (oneshot) and
   `calco-backup.timer` (enabled/active, `OnCalendar` nightly, persistent
   across downtime; same 02:00 slot as Postgres backup is fine). Backup dir
   `/var/backup/calco`, artifacts
   `/var/backup/calco/calco-YYYYMMDD-HHMMSS.db.zst` (utc or local, sortable,
   unique; permissions `0600`, owner `calco:calco`). The service runs as
   `calco` under hardening and:
   - takes a consistent live snapshot with `sqlite3 <db> ".timeout 30000" ".backup <tmp.db>"`
     (never `cp` of a live WAL DB) into a same-filesystem temp path;
   - runs `PRAGMA integrity_check` on the snapshot and requires exactly `ok`
     (optionally `PRAGMA foreign_key_check` empty) **before** publishing; on
     failure it exits nonzero, removes temp files, and publishes nothing;
   - compresses with `zstd` (and validates with `zstd -t`), atomically renames
     into place without overwriting an existing backup;
   - prunes backups older than a configurable retention window
     (`services.calco.database.backupRetentionDays`, positive integer, default
     e.g. 14; 0/disabled only if documented) and only files matching the
     backup filename pattern, never unrelated files or the newest backup;
   - cleans temp files on failure/interrupt.
7. **Rollback** = stop SQLite backend, set
   `services.calco.database.engine = "postgres"` in dotfiles, rebuild/switch,
   start. Postgres data and `_sqlx_migrations` are intact; SQLite file is left
   in place (not deleted) for back-porting/inspection.

## Evaluation tests (`nix/module-test.nix`, existing check extended)

Run on Linux via the flake check (or eval-only on Mac where possible). Keep the
existing assertions: `migrationCli` is `sqlx-cli` with `sqlite` in
`buildInputs`; missing assistant API-key file paths are never read; generated
config files for disabled/bearer/header modes exist in the store.

Add pure evaluation assertions (fail the check on divergence):

- **Default engine:** evaluated config with `services.calco.enable = true`
  and option omitted has `database.engine == "postgres"`,
  `services.postgresql.enable == true`,
  `services.postgresqlBackup.enable == true`, no enabled `calco-backup`
  timer/service, migrate `ExecStart` references
  `${backendPackage}/share/calco/migrations/postgres`, migrate/backend
  `DATABASE_URL` starts with `postgres://`, and backend package lower-derivation
  is the Postgres package. No `StateDirectory`/`ReadWritePaths` entries
  containing `calco.db` on the Postgres units.
- **SQLite mode:** evaluated config with
  `services.calco.database.engine = "sqlite"` has: default backend package is
  the SQLite build (derivation differs from Postgres and its build carries
  `--no-default-features --features engine-sqlite`, or assert the flake
  package's build flags); migrate `ExecStart` runs `sqlx migrate run
  --source .../share/calco/migrations/sqlite`; both migrate and backend have
  `DATABASE_URL=sqlite:///var/lib/calco/calco.db`; both have
  `StateDirectory` including `calco`, `ProtectSystem=strict` on backend, and
  `ReadWritePaths` covering `/var/lib/calco` (or db, `-wal`, `-shm`); migrate
  and backend have no `postgresql.service` in `after`/`requires`; backend still
  has the existing hardening; `services.postgresql.enable == true`;
  `services.postgresqlBackup.enable == false`; `calco-backup.timer` enabled
  and `calco-backup.service` ExecStart/script contains `.backup`, `zstd`,
  `integrity_check`, and retention pruning; backup service runs as
  `calco` and writes `/var/backup/calco`.
- **Invalid value:** `database.engine = "mysql"` fails evaluation with a
  clear enum error.
- **Package override:** setting `backendPackage = pkgs.hello` (or a dummy
  derivation) is reflected in both engine modes without being silently
  replaced by the engine default.
- **Assistant config:** existing disabled/bearer/header checks still pass and
  no secret path is copied into the store in either engine mode.

## NixOS VM tests (`nix/module-test.nix` / imported test modules)

Expose `checks.<system>` on Linux for runnable NixOS tests, at minimum:

- `calco-vm-postgres`
- `calco-vm-sqlite`
- `calco-vm-rollback`

(One `pkgs.nixosTest` can back several names if sharing helpers, but each
named check must run the assertions below.) Tests run the real module with
real built backend packages, real systemd units and hardening — do not weaken
`ProtectSystem`/user/`StateDirectory` in the VM. Test-only additions are
allowed: an environment file with `SESSION_COOKIE_SECURE=false` for loopback
HTTP, a short-firing timer override (or `systemctl start` + timer-unit
inspection), short retention, and preloaded system closures for rollback.

Shared VM helpers / assertions:

1. **Start + migrate:** wait for `calco-backend.service` active and
   `/api/health` returning 200 on `127.0.0.1` (loopback only; never port
   3001); assert `calco-migrate.service` exited 0 and ran before backend;
   `sqlx migrate info --source ... --database-url ...` reports installed/0
   pending; rerunning `systemctl restart calco-migrate.service` is a no-op
   (exit 0, `_sqlx_migrations` still exactly expected rows, data unchanged).
2. **Authenticated API:** `POST /api/auth/bootstrap/admin` creates an admin
   (201 + session cookie), then `GET /api/auth/session` with the cookie
   returns 200 and the username, and one authenticated write succeeds (for
   example `POST /api/logs/ad-hoc` or a custom food create); data is
   readable back over the API. Also confirm an unauthenticated protected
   route returns 401/403. Use a strong fixed test password; never reuse prod
   credentials.
3. **Backup:** assert `calco-backup.timer` is enabled/active with expected
   schedule; trigger a backup (via short test timer firing and/or
   `systemctl start calco-backup.service`); assert a new
   `/var/backup/calco/calco-*.db.zst` exists with mode not group/world
   readable, `zstd -t` passes, `zstd -dc | sqlite3 ... 'PRAGMA
   integrity_check'` is `ok`, and the backup contains the write made before
   it (and `_sqlx_migrations` v1 success=1). Restore the artifact using the
   **documented restore steps** into a scratch path: passes integrity check
   and returns the marker row.
4. **Retention:** create aged files matching the backup pattern (old mtime
   and/or old date beyond retention), one recent manual file, and an
   unrelated file; run the backup service; assert aged pattern file removed,
   new backup and recent pattern file and unrelated file preserved; assert
   temp files cleaned. Set `backupRetentionDays` small in the VM config to
   make this deterministic.
5. **Failure safety (unit/service script test):** with a corrupt/not-SQLite
   source or failing integrity check (test override/helper), the backup
   service exits nonzero, leaves no new published artifact and no temp files.

### `calco-vm-postgres`

All shared assertions with `database.engine = "postgres"`: migrates via
`migrations/postgres`, backend `DATABASE_URL` is the peer-auth Postgres URL,
`services.postgresql` runs and `/var/lib/postgresql` has the cluster,
`services.postgresqlBackup` is configured (no SQLite timer), backup artifact
replaces/coexists per module config, authenticated write persists and appears
in Postgres. Existing pre-Phase-9 behaviour must not regress.

### `calco-vm-sqlite`

All shared assertions with `database.engine = "sqlite"`:

- `/var/lib/calco/calco.db` is created by the migrate oneshot on a fresh VM
  (no pre-existing file), owned `calco:calco`, mode `0600`/`0640` (no
  group/other read), directory `0750`/stricter; `_sqlx_migrations` has
  version 1 `baseline` success=1 matching the SQLite baseline checksum;
  schema includes `STRICT` tables; `sqlite3 ... 'PRAGMA journal_mode'`
  reports `wal` and while the backend is running `calco.db-wal` and
  `calco.db-shm` exist in `/var/lib/calco` (proving `ReadWritePaths` works
  under `ProtectSystem=strict`, no permission errors in journal).
- Stop `postgresql.service` and restart `calco-backend.service`: health and
  authenticated API still work, proving no Postgres runtime dependency.
  (Postgres service/data are still configured and present for rollback.)
- The authenticated write is visible in the SQLite file (query via `sqlite3`
  or API) and not only in memory; restart the backend and read it again.
- Backup created via the SQLite timer/service meets shared backup, restore,
  retention and failure-safety assertions; restored backup contains the row
  written before the backup and not a row written after it.
- The migrate/backend units and backup service do not touch
  `/var/backup/postgresql`.

### `calco-vm-rollback`

Exercise the real module switch (suggested mechanism: include both the
Postgres-engine and SQLite-engine system closures in the VM closure via
`environment.systemPackages`/`virtualisation.additionalPaths` and switch with
`nix-env -p /nix/var/nix/profiles/system --set <toplevel>` +
`switch-to-configuration test`; any equivalent mechanism that actually
activates both module configs is acceptable):

1. Start with `database.engine = "postgres"`. Wait for green health; bootstrap
   admin and write a marker row (custom food/log). Record via **read-only**
   `psql` queries: `_sqlx_migrations` rows/checksums and per-table row counts
   (or marker query) for `calco`.
2. Switch to the `database.engine = "sqlite"` configuration. Assert: SQLite
   backend becomes active and healthy, `/var/lib/calco/calco.db` is created
   and used; Postgres data dir still exists, `services.postgresql`/cluster
   untouched, the read-only Postgres queries still return the same
   migration rows and marker row/counts (module did not drop/alter/restore
   over PG), and `/var/backup/postgresql` files are untouched.
3. Write a SQLite-only marker (e.g. second custom food) and verify it is in
   the SQLite file / served by the SQLite backend.
4. Switch back to the `database.engine = "postgres"` configuration. Assert:
   backend healthy, Postgres URL active again, the original Postgres marker
   is served by the API, `_sqlx_migrations` unchanged from step 1, and the
   SQLite file still exists on disk (not deleted by rollback). Restarting
   `calco-backend` again is stable (no migrate/backend ordering errors).

## Cutover tooling (`tools/sqlite_switch/cutover.sh` + runbook)

Runbook doc: `docs/sqlite-cutover-runbook.md` (link from tool README and
`docs/deployment.md`). Script may be bash wrapping a Python helper; it must
reuse `db_guard.py` and `migrate.py` guards rather than duplicating loose URL
checks.

Required interface/behaviour (names pinned for tests/docs):

- Subcommands/steps: `preflight`, `snapshot`, `restore`, `migrate`, `parity`,
  `install`, `verify-deploy`, `smoke`, `backup`, `rollback`, plus `all`
  (prepare/install/smoke/backup orchestration) and local rehearsal mode
  (`rehearse` or `--local-rehearsal`). Global `--dry-run` works on every step
  and `all`/`rollback`; `--work-dir DIR` isolates artifacts/state. The exact
  CLI is documented in the runbook and `--help`.
- **Dry-run:** must perform zero mutations: no `systemctl stop/start`, no
  `pg_dump`/`pg_restore`/write `psql`, no `sqlite3` writes, no file copy into
  `/var/lib/calco` or `/var/backup/calco`, no `sudo` execution, no
  `nixos-rebuild`, no `git push`, no SSH writes. It validates preflight facts
  (tools present, guard rejects `calco`, expected paths), prints the ordered
  commands/steps, and exits nonzero if a precondition would fail (for
  example missing dump parameter in non-rehearsal mode). Test with fake
  `PATH` shims that log all invocations: dry-run log contains no mutating
  command.

### Step acceptance criteria

1. **`preflight`:** verify required tools (`psql`, `pg_dump`, `pg_restore`,
   `sqlite3`, `zstd`, `sqlx` with sqlite, `curl`, Python 3, and on host
   `systemctl`/`sudo` availability); verify target/restore DB names are
   allowlisted (`calco_prod_restore`, scratch snapshot DB; **reject `calco`
   anywhere as restore/write target**, and never write prod PG); verify ports
   3101/3102 free and never 3001; check backend inactive before dump (or tell
   operator which step stops it); check enough disk? at least fail clearly if
   dirs unwritable. Preflight is read-only and safe to rerun.
2. **`snapshot`:** stop `calco-backend.service` (and verify inactive; fail
   if it would restart or still holds connections; confirm no active
   imports as documented precondition), then `pg_dump -Fc` production to a
   new timestamped file in work dir (mode 0600), and capture
   `_sqlx_migrations` (versions/checksums) via read-only `psql`. Never
   modify/stop/drop the Postgres cluster or `calco` data. Idempotent: rerun
   reuses/replaces its own dump atomically, refuses to overwrite a manually
   named dump without explicit flag; if already stopped, step is a no-op
   and still records/verifies dump.
3. **`restore`:** drop/recreate only `calco_prod_restore` (guard active
   connections, never `calco`), `pg_restore --no-owner` (or appropriate
   role mapping) from the dump, run
   `sqlx migrate run --source backend/migrations/postgres --database-url postgres://.../calco_prod_restore`
   until `_sqlx_migrations` matches the captured prod migration list
   (no pending Postgres migrations; report what was applied, if any),
   `ANALYZE`; verify restore exit status and that source DB name is
   `calco_prod_restore`. Idempotent: rerun drops/recreates cleanly.
4. **`migrate`:** run
   `python migrate.py migrate --allow-source-database calco_prod_restore --source-url <calco_prod_restore> --target <fresh path> --report <report.json>`;
   target must not exist beforehand (migrator guard). **Gate:** report file
   exists, `clean is true`, `failures == []`, all 24 tables present, checks
   (counts/checksums/raw digests/integrity/FK/json/sqlx bookkeeping) pass;
   if not, exit nonzero and do not continue/publish. Verify `sqlx migrate
   info --source .../migrations/sqlite --database-url sqlite://<target>`
   shows version 1 installed/0 pending. Idempotent: rerun uses a new target
   path or detects an existing valid report/artifact from the same work dir
   and validates it rather than clobbering.
5. **`parity` (read-only API snapshot diff on prod copy):**
   - Produce two clean, independent copies from the same restored Postgres
     snapshot for the backends. Add a **scratch read-only test account** (or
     equivalent known API key) only to disposable copies (never to prod
     `calco`, never to the final installed `calco.db`): create the scratch
     account in the disposable PG snapshot DB and/or migrate twice so both
     engines have identical content; assert final install artifact contains
     no scratch user. Login/session side effects occur only on the
     disposable copies.
   - Build/use PG backend and SQLite backend closures; start PG backend on
     `127.0.0.1:3101` (`DATABASE_URL` = disposable `calco_*` copy, not
     `calco`) and SQLite backend on `127.0.0.1:3102` (`DATABASE_URL` =
     `sqlite://<disposable copy>`), with `SESSION_COOKIE_SECURE=false` and
     appropriate `MCP_ALLOWED_HOSTS`; precheck ports; stop both in
     `finally`; never port 3001; fail on any 5xx/unexpected status.
   - Request list is a **read-only** prod-derived subset (deterministic,
     recorded in work dir): `api_snapshot`-style capture using scratch
     credentials: login/session, search text/category/local known barcode
     (only barcodes discovered locally in the DB; no unknown barcode/Open
     Food Facts fetch), foods detail/categories/nutrients/units, diary days
     (sampled from real log dates incl. present timezones/DST boundaries),
     summary, recent items, latest slots, last-used, goal, meals + nutrients,
     nutrition details, imports list/detail, MCP read-only tools. Exclude
     `/api/ai/*` (external provider), write endpoints, and anything that
     triggers network fetch. Mask only volatile fields in the existing
     normalized way (sessions/login tokens, `last_used_at` side effects);
     no masking of domain data.
   - Capture on both engines using fresh disposable copies; run
     `api_snapshot.py diff` (or extended diff) -> must be empty/exit 0.
     Re-capture SQLite on another fresh migrated copy -> byte-identical
     normalized output (determinism). Fail closed: non-empty diff, missing
     request, unexpected 4xx/5xx, login failure, or non-determinism stops
     the runbook; temp backends stopped and files removed/archived.
6. **`install`:** only after clean migrate + parity gates. Use the **pristine
   migrated `calco.db`** from `migrate` (not a parity-disposable copy, never
   one with sessions/scratch user). Verify pristine file integrity:
   `PRAGMA integrity_check` = ok, `PRAGMA foreign_key_check` empty,
   `_sqlx_migrations` v1 success+checksum, no `-wal`/`-shm` sidecars, checksum
   matches the clean report artifact. Stop backend (already stopped), create
   target dir if needed, stage temp file in `/var/lib/calco` (same FS),
   `chown calco:calco`, mode `0600` (dir `0750`), remove any stale
   `calco.db-wal`/`calco.db-shm`, fsync/atomic rename to
   `/var/lib/calco/calco.db`, verify installed checksum/mode/owner. Guard:
   refuse to overwrite an existing `/var/lib/calco/calco.db` unless it is
   byte-identical to the staged artifact (idempotent rerun no-op) or an
   explicit `--replace`/backup-existing flag is given, which first backs up
   the old file; never clobber a live DB with new writes. Must not require
   passwordless sudo in local/rehearsal mode; on host, privileged commands
   are clearly isolated and use interactive `sudo`.
7. **`verify-deploy`:** read-only check that the active deployment is the
   SQLite configuration (unit env `DATABASE_URL` sqlite path, migrate source
   sqlite, `calco-backup.timer` active, `services.postgresql` still
   present/data dir exists). It must not itself update the dotfiles lock or
   push/deploy; the runbook documents the operator's dotfiles edit
   (`database.engine = "sqlite"`), `nix flake update calco` (only after
   push/go-ahead), `nixos-rebuild switch --flake .#srt-n01-rivendell`.
8. **`smoke`:** start backend; automated: `/api/health` and `/api/version`
   (or equivalent) 200; with operator-supplied credentials/API key (never
   hardcoded/printed) verify login/session, search, diary/list, history,
   goals get, and one MCP read tool call; optionally create/delete a clearly
   tagged smoke log/custom food (idempotency key) and verify write path,
   leaving no residue; print the manual checklist required by §9 step 4
   (browser login, search, log food, diary, history, goals, MCP tool call,
   iOS app) and require explicit acknowledgement when operator credentials
   are unavailable (`--manual-smoke-ack`). Fail nonzero on automated failure.
9. **`backup`:** trigger immediate backup via the module's backup mechanism
   (`systemctl start calco-backup.service` or documented equivalent), assert
   new `.db.zst` file appears in `/var/backup/calco`, mode 0600, `zstd -t`,
   decompressed `PRAGMA integrity_check` = ok, contains expected latest data;
   also verify timer enabled. Fail nonzero if no fresh artifact.
10. **`rollback`:** documented script/step: stop `calco-backend.service`
    (and disable/stop SQLite backup timer or leave per doc; do not run
    SQLite backup against a half-rolled system), preserve `/var/lib/calco/calco.db`
    (copy/keep; never delete), verify Postgres cluster/data dir exists and
    is readable (read-only check of `_sqlx_migrations` and marker/counts),
    instruct/execute operator dotfiles flip back to `"postgres"` +
    rebuild/start as documented (no automatic git push/flake lock change),
    then verify backend healthy on Postgres and PG data unchanged, and warn
    that SQLite-era writes are lost unless back-ported; keep SQLite file copy
    for back-port/audit. Idempotent: rerun when already rolled back no-ops
    safely; interactive sudo, no passwordless assumption; `--dry-run`
    mutation-free.

### Tooling tests (pytest, no prod/rivendell access)

`tools/sqlite_switch/tests/test_cutover*.py`, run with
`nix develop -c bash -c 'cd tools/sqlite_switch && uv run pytest -q tests'`:

- **Dry-run/mutation audit:** fake `PATH` command shims log argv; `--dry-run`
  on every step/`all`/`rollback` makes no mutating calls and includes no
  `sudo`/`nixos-rebuild`/`git push`. `--dry-run` on unhealthy precondition
  exits nonzero.
- **Command ordering and fail-closed gates:** with shims simulating success
  and then failure at each gate (backend still active after stop, pg_dump
  fails, pg_restore fails, Postgres migration mismatch, migrate report
  `clean=false` or missing report or nonzero exit, parity diff non-empty,
  non-deterministic capture, integrity_check != ok, scratch user in install
  artifact, existing prod db without replace flag, backup missing/invalid):
  assert nonzero exit, later mutating steps never invoked, no target
  installed, temp cleanup/stop attempts recorded.
- **Guards:** every DB URL / database-name argument; reject `calco` as
  source write/restore/target/psql; accept `calco_prod_restore` only with
  explicit allowlist in `migrate`; reject query/fragment/keyword DSN tricks
  (reuse `db_guard` tests); reject port 3001 in backend launchers and check
  port-free precheck failure (bind a port in test -> fail loudly, don't kill).
- **Idempotency:** run a local fixture pipeline twice (second run no
  duplicate dump clobber, same restore DB recreated safely, valid existing
  report/artifact reused or regenerated deterministically, install second
  run no-op with matching checksum, rollback rerun no-op); interrupted
  step rerun recovers/cleans temp files.
- **Report parsing/redaction:** clean report required; logs/errors do not
  print secrets, passwords, API keys, session tokens, or personal row data.
- **Local integration (gated):** when `CALCO_CUTOVER_PROD_DUMP` /
  `CALCO_CUTOVER_LOCAL_PG_URL` are provided for a locally restored
  `calco_prod_restore` (never `calco`), exercise restore + migrate + parity
  + SQLite install into a temp `--root` + backup/restore + dry-run rollback;
  skipped by default if no dump is supplied. Do not auto-discover dumps or
  touch dev `calco`.

### Local rehearsal procedure (document in runbook)

1. Place the user-supplied prod dump copy under gitignored
   `data/cutover/` (never fetch from rivendell/without go-ahead; never
   commit). Keep artifacts mode `0600`/dir `0700`.
2. Start local Postgres 16 (`just db-up` / existing local container) and use
   only `calco_prod_restore` (and temp snapshot copies); guard must reject
   `calco`. Restore dump only after verifying DB list.
3. Build PG and SQLite backend binaries locally with separate target dirs:
   `nix develop -c cargo build --manifest-path backend/Cargo.toml --locked --target-dir data/cutover/build-pg`
   and
   `nix develop -c cargo build --manifest-path backend/Cargo.toml --locked --no-default-features --features engine-sqlite --target-dir data/cutover/build-sqlite`.
4. Run `tools/sqlite_switch/cutover.sh --dry-run --work-dir data/cutover/w1 ...`
   then the non-dry-run local rehearsal (`rehearse`/`--local-rehearsal`) with
   `--dump data/cutover/prod-....dump`, `--pg-backend ...`, `--sqlite-backend ...`,
   temp `--root` for `/var/lib/calco`/`/var/backup/calco` simulation; no
   sudo, no systemd, no rivendell; ports 3101/3102 only (never 3001); stops
   backends in `finally`. Rehearsal runs preflight, snapshot/simulated
   restore migration copy, migrate+clean report, read-only prod snapshot
   parity PG vs SQLite (empty diff), pristine SQLite install into temp root,
   SQLite smoke/read checks, backup+restore integrity, rollback dry-run.
5. Re-run twice to prove idempotency; mutate a copied row / shift a
   timestamp / corrupt report to confirm the diff/gate fails; record
   commands, report paths, commit and timestamp in the runbook's rehearsal
   log (local-only, no PII). Cleanup temp DBs/processes; leave `calco`
   untouched (verify dev DB not accessed; no writes to it).

## `docs/deployment.md` acceptance

Update the module options table and "What the module sets up" for
`database.engine` (default `postgres`), `backupRetentionDays`, SQLite path,
migrate oneshot, backup timer, and Postgres kept during rollback window. Add
clear sections with exact copy-paste commands (matching module/script):

- **SQLite setup:** enable `database.engine = "sqlite"`, DB path
  `/var/lib/calco/calco.db`, StateDirectory/permissions, migrate oneshot
  idempotency, backup timer/dir/retention, note Postgres data stays untouched
  during rollback window and is removed only in Phase 10 cleanup.
- **Backup and restore:** `.backup`+zstd artifact layout, how to restore from
  `.db.zst` with the service stopped (decompress, `PRAGMA integrity_check`,
  remove stale `-wal`/`-shm`, install with `calco:calco` owner/mode, start,
  verify) — the VM test executes these documented restore steps and verifies
  data; manual backup retention notes.
- **Rollback:** stop backend, flip `database.engine` back to `"postgres"`,
  rebuild/start, Postgres data preserved; SQLite file kept; writes after
  cutover lost unless back-ported; keep window short.
- Cross-link `docs/sqlite-cutover-runbook.md`; update
  `tools/sqlite_switch/README.md` with cutover/rehearsal commands. Remove
  stale statements that the module always enables Postgres backup/only
  Postgres.

Doc acceptance: required headings/options/paths present; every option name
matches evaluated module (`nix` eval assertion or review); restore/backup
commands verified in VM test; no instruction to touch prod `calco` from
rehearsal/tests; rollback instructions match `rollback` script.

## Running the tests (commands and environment)

Local (Mac aarch64-darwin; Linux VM tests cannot run here):

```bash
nix develop -c bash -c 'cd tools/sqlite_switch && uv run pytest -q tests'
nix develop -c bash -c 'cd tools/sqlite_switch && uv run pytest -q tests/test_cutover*.py'
# module eval/package build (Linux derivation) must run on rivendell; Mac can
# still evaluate flake outputs / nix eval if configured.
```

NixOS VM/evaluation checks run on `srt-n01-rivendell` (x86_64-linux) as the
unprivileged `nixypanda` user, **store-only**:

```bash
# Copy the working tree to a fresh temp dir on rivendell (no .git needed;
# exclude build/data dirs). Example:
rsync -a --delete \
  --exclude target --exclude data --exclude node_modules \
  --exclude .git --exclude .playwright-mcp \
  /Users/nixypanda/Documents/wellbeing/CalCo/ \
  nixypanda@srt-n01-rivendell:/tmp/calco-phase9-<id>/calco/
ssh nixypanda@srt-n01-rivendell \
  "nix build --no-link --print-out-paths \
    /tmp/calco-phase9-<id>/calco#checks.x86_64-linux.calco-nixos-module-evaluation \
    /tmp/calco-phase9-<id>/calco#checks.x86_64-linux.calco-vm-postgres \
    /tmp/calco-phase9-<id>/calco#checks.x86_64-linux.calco-vm-sqlite \
    /tmp/calco-phase9-<id>/calco#checks.x86_64-linux.calco-vm-rollback"
ssh nixypanda@srt-n01-rivendell "rm -rf /tmp/calco-phase9-<id>"
```

- Do not use sudo, `nixos-rebuild`, `systemctl`, profile changes, or
  `nix-collect-garbage`. Nix daemon builds/runs VMs; only `/tmp` copy and
  store paths are written. If a test log is needed, copy the build log back
  from the store path or rerun `nix log` (read-only). Never modify host
  services or `/var/lib/calco` on rivendell.

## Gate checklist

1. Evaluation checks pass for Postgres (default unchanged) and SQLite
   (backend package, option, units, paths, backup config, PG preserved).
2. `calco-vm-postgres`, `calco-vm-sqlite`, `calco-vm-rollback` pass on
   rivendell via the unprivileged nix build above.
3. `tools/sqlite_switch` pytest suite green including cutover dry-run/gate/
   idempotency/guard tests.
4. Local cutover rehearsal against a user-supplied prod dump copy completes
   with clean migrate report, empty parity diff, backup restore/integrity
   pass, rollback path verified, and no touch of dev `calco`.
5. `docs/deployment.md` + cutover runbook docs updated and consistent;
   restore commands tested in VM.
6. No changes to `services.postgresql`/`migrations/postgres` removal, no
   prod/rivendell application, no GitHub push, no dotfiles flake lock update.

## Adversarial hazards to cover in tests/review

- **WAL/live backup mistakes:** `cp` instead of `.backup` loses committed
  WAL data; backup must verify integrity before publish; restore must remove
  stale `-wal`/`-shm` (otherwise old WAL replays over restored DB); temp
  files/partial artifacts on failure; retention must not delete newest/valid
  or unrelated files; permissions must not expose personal data; backup
  service itself runs hardened as `calco`.
- **Module regression:** default path must not change for prod until dotfiles
  flip; SQLite URL must never leak into Postgres mode; Postgres must not be
  removed/disabled in SQLite mode; SQLite units must work under
  `ProtectSystem=strict` (WAL/SHM write paths), as unprivileged `calco`, and
  with Postgres stopped; migrate oneshot must run before backend and be
  idempotent on fresh + pre-migrated/cutover files; backup timer must be
  persistent and operable.
- **VM test authenticity:** use real module units/hardening and real built
  binaries; assert authenticated API and persistence across restart; restore
  from the actual compressed artifact; rollback test must actually switch
  module closures and check logical PG data/migrations, not only unit text.
- **Cutover safety:** stop backend before dump and verify inactive; guard
  rejects `calco` write/restore targets; never run PG migrations on prod
  `calco` during cutover; restored copy migrated to match captured
  `_sqlx_migrations` before migrator; report `clean` gate mandatory; parity
  uses pristine/new disposable copies (login/session/scratch account never
  in install artifact); read-only request list (no AI, no unknown barcode
  fetch, no writes); parity diff/determinism gates; pristine DB checksum/
  integrity checked before install; no clobber of existing SQLite DB without
  explicit replace/backup; rollback preserves SQLite file and PG data, warns
  about lost post-cutover writes.
- **Idempotency/reruns:** snapshot/restore/migrate/parity/install/smoke/
  backup/rollback reruns must not duplicate/corrupt state, clobber newer
  writes, or leave temp processes/files; failures leave system in safe
  state with clear nonzero exit.
- **Scope/secret hygiene:** no prod/rivendell mutation, no `calco` access,
  no port 3001, no secrets/PII in logs, no commits of dumps/reports/snapshots.
