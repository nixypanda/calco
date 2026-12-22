# Deployment

This document covers running CalCo on a host. For a local dev environment, see
[local-development.md](local-development.md).

The flake exports:

- `packages.${system}.backend` — axum binary + SQLite migrations in `share/calco/migrations/` (default)
- `packages.${system}.frontend` — static Elm/Vite bundle in `share/calco/web/`
- `nixosModules.default` — `services.calco`

It does **not** know about your host, secrets, or SSH keys. Wire those up
from your own system flake (dotfiles / nixos-config repo).

## Files

- `nix/backend.nix` — Rust derivation (no `.sqlx/` needed; backend uses runtime queries only).
- `nix/frontend.nix` — Elm + Vite static site. Pinned via `elm-srcs.nix`, `registry.dat`, and `npmDepsHash`.
- `nix/module.nix` — defines `services.calco`: the SQLite state directory, a migrate oneshot, the backend systemd unit, and the backup service/timer. It does not configure a reverse proxy.
- `nix/sqlite-backup.sh` — the backup script run by `calco-backup.service`.

## Consuming from your system flake

```nix
{
  inputs = {
    nixpkgs.url   = "github:NixOS/nixpkgs/nixos-unstable";
    agenix.url    = "github:ryantm/agenix";
    calco.url     = "github:nixypanda/CalCo";
    calco.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { self, nixpkgs, agenix, calco, ... }: {
    nixosConfigurations.homelab = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        agenix.nixosModules.default
        calco.nixosModules.default
        ./hosts/homelab/hardware-configuration.nix
        ./hosts/homelab/default.nix
        ./hosts/homelab/calco.nix    # wires services.calco + reverse proxy
      ];
    };
  };
}
```

The module is intentionally web-tier-agnostic. It runs the backend on
`127.0.0.1:cfg.port` and exposes the frontend bundle as a Nix package —
you point your own reverse proxy at both.

### Example: Caddy

```nix
# hosts/homelab/calco.nix
{ config, ... }: let calco = config.services.calco; in {
  age.secrets.calco-env.file = ../../secrets/calco-env.age;

  services.calco = {
    enable = true;
    secretsFile = config.age.secrets.calco-env.path;
  };

  services.caddy = {
    enable = true;
    virtualHosts."calco.example.com".extraConfig = ''
      root * ${calco.frontendPackage}/share/calco/web

      handle /api/* {
        reverse_proxy 127.0.0.1:${toString calco.port}
      }

      # Hashed bundles are immutable, so cache them hard. Do not let a
      # missing chunk fall through to index.html: a 200 HTML response for a
      # .js request surfaces as a module-load error instead of a clean 404.
      handle /assets/* {
        header Cache-Control "public, max-age=31536000, immutable"
        file_server
      }

      # index.html and version.json must be revalidated so a redeploy can
      # point clients at the new hashed chunks.
      handle {
        header Cache-Control "no-cache"
        try_files {path} /index.html
        file_server
      }
    '';
  };

  networking.firewall.allowedTCPPorts = [ 80 443 ];
}
```

### Example: nginx

```nix
{ config, ... }: let calco = config.services.calco; in {
  services.calco = {
    enable = true;
    secretsFile = config.age.secrets.calco-env.path;
  };

  services.nginx = {
    enable = true;
    recommendedProxySettings = true;
    virtualHosts."calco.example.com" = {
      root = "${calco.frontendPackage}/share/calco/web";

      # Hashed bundles are immutable. `tryFiles = "$uri =404"` keeps a
      # missing chunk a 404 instead of the SPA fallback returning index.html.
      locations."/assets/" = {
        tryFiles = "$uri =404";
        extraConfig = "add_header Cache-Control \"public, max-age=31536000, immutable\";";
      };

      # Revalidate the entry document and version manifest on every request.
      locations."= /index.html" = {
        extraConfig = "add_header Cache-Control \"no-cache\";";
      };

      locations."= /version.json" = {
        extraConfig = "add_header Cache-Control \"no-cache\";";
      };

      locations."/".tryFiles = "$uri $uri/ /index.html";
      locations."/api/".proxyPass = "http://127.0.0.1:${toString calco.port}/";
    };
  };
}
```

### Static assets and the SPA fallback

Vite emits content-hashed bundles under `/assets/`. Keep that prefix out of the
`try_files ... /index.html` fallback so a missing or retired chunk returns a
404 rather than `index.html`. Otherwise the browser receives HTML with a 200
status for a `.js` request and reports a module-load error, and a lazily loaded
chunk from a previous deploy fails in a way that looks like a scanner/code bug.

Because the hashes are immutable, serve `/assets/*` with a long-lived
`Cache-Control`, and serve `index.html` and `version.json` with `no-cache` so a
redeploy can point clients at the new hashes. The frontend is shipped as an
immutable Nix store path, so the entry document and every chunk always come
from the same build within a deploy.

### Example: assistant provider

Assistant configuration is generated as TOML and passed to the backend through
`CALCO_CONFIG_FILE`. API-key files are referenced by runtime path and are not
read or copied into the Nix store.

```nix
services.calco.assistant = {
  enable = true;
  endpoint = "https://provider.example/v1/chat/completions";
  model = "provider-model";
  supportsImages = true;
  authentication = {
    kind = "bearer";
    apiKeyFile = "/run/secrets/calco-assistant-api-key";
  };
};
```

## `services.calco` options

| option | type | default | description |
| --- | --- | --- | --- |
| `enable` | bool | `false` | turn on the backend, migrate oneshot, and backup timer |
| `port` | port | `8080` | backend listens on `127.0.0.1:port` |
| `databaseUser` | string | `"calco"` | Linux system user/group that runs the services and owns `/var/lib/calco` and `/var/backup/calco` |
| `database.backupRetentionDays` | positive integer | `14` | backup retention window in `/var/backup/calco` |
| `secretsFile` | path | — | `EnvironmentFile` for the backend (see below); the migrate and backend units assert the effective `DATABASE_URL` is `sqlite:///var/lib/calco/calco.db`, so do not override `DATABASE_URL` there |
| `backendPackage` | package | `calco.packages.<sys>.backend` | override the backend build; must ship migrations in `share/calco/migrations` |
| `frontendPackage` | package | `calco.packages.<sys>.frontend` | static bundle root — point your proxy at `${pkg}/share/calco/web` |
| `assistant.enable` | bool | `false` | enable the food assistant |
| `assistant.endpoint` | string | `""` | complete OpenAI-compatible Chat Completions endpoint URL |
| `assistant.model` | string | `""` | provider model identifier |
| `assistant.supportsImages` | bool | `false` | whether the model accepts image input |
| `assistant.authentication.kind` | `none`, `bearer`, or `header` | `none` | provider authentication method |
| `assistant.authentication.headerName` | null or string | `null` | header used by `header` authentication |
| `assistant.authentication.apiKeyFile` | null or string | `null` | runtime API-key file path |

`services.calco.database.engine` and `services.calco.databaseName` have been
removed. CalCo ran on PostgreSQL until Dec 2026; host configs that still set
either option fail evaluation and must delete those lines.

## Secrets file format

Plaintext `KEY=VALUE` lines passed via systemd `EnvironmentFile`:

```text
CORS_ALLOWED_ORIGINS=https://calco.example.com
MCP_ALLOWED_HOSTS=calco.example.com
SESSION_COOKIE_NAME=calco_session
SESSION_TTL_SECONDS=604800
```

`DATABASE_URL`, `APP_HOST`, `APP_PORT` and `SESSION_COOKIE_SECURE=true` are
set by the module itself — do not put them in this file.

`MCP_ALLOWED_HOSTS` controls `Host` validation on the MCP endpoint
(`/api/mcp`). It is a comma-separated list of `host` or `host:port`
authorities, not URLs, and defaults to loopback
(`localhost,127.0.0.1,[::1]`) when unset. An entry without a port matches
that host on any port; an entry with a port requires that exact port.
Wildcards, duplicates, empty or malformed entries (including port `0`)
fail startup instead of disabling validation. A deployment reached through
a reverse proxy must list its public host here, and the proxy must preserve
the public `Host` header rather than rewriting it to the backend's loopback
address; otherwise `/api/mcp` returns `403` with `Host header is not
allowed`.

The same `CORS_ALLOWED_ORIGINS` list also gates browser-originated MCP
requests: a present `Origin` header must be listed, while requests without
an `Origin` header (server-side MCP clients) pass without a CORS entry. Do
not use CORS as a substitute for key secrecy.

> **Warning:** `CORS_ALLOWED_ORIGINS` is a credential-minting trust boundary.
> When it is non-empty, the backend enables credentialed CORS for those origins.
> Any listed origin can use a signed-in user's session cookie to call the
> API-key management route and read the raw token from the create response. List
> only first-party origins you control.

The module reads only the environment variables in `backend/src/config/`; everything there
has a sane default except `DATABASE_URL` (set by the module).

## What the module sets up

- `calco-migrate.service` — oneshot running
  `${sqlxCli}/bin/sqlx migrate run --source ${backendPackage}/share/calco/migrations`
  with `DATABASE_URL=sqlite:///var/lib/calco/calco.db`. It runs as
  `calco:calco`, uses `StateDirectory = "calco"` (`StateDirectoryMode=0750`,
  `UMask=0077`), `ReadWritePaths = [ "/var/lib/calco" ]`, carries the same
  `hardening` set as the backend and backup units, has
  `ExecStartPre` that first asserts the effective
  `$DATABASE_URL == sqlite:///var/lib/calco/calco.db` (guarding against a
  stray `DATABASE_URL` in the systemd `EnvironmentFile`, which overrides
  `Environment=`) and then runs `touch /var/lib/calco/calco.db` (sqlx does
  not create a missing SQLite file), has `Type=oneshot`, `RemainAfterExit=yes`,
  `requiredBy`/`before` `calco-backend.service`, and `restartTriggers =
  [ cfg.backendPackage ]`.
- `calco-backend.service` — hardened systemd unit (`ProtectSystem=strict`,
  `MemoryDenyWriteExecute`, etc.), runs as a dedicated `calco` system user,
  listens on `127.0.0.1:cfg.port`, with `StateDirectory = "calco"`,
  `StateDirectoryMode=0750`, `UMask=0077`, `ReadWritePaths = [
  "/var/lib/calco" ]` (covers `calco.db`, `calco.db-wal`, `calco.db-shm` under
  `ProtectSystem=strict`), `ExecStartPre` asserting the effective
  `$DATABASE_URL` (same EnvironmentFile override guard), and
  `DATABASE_URL=sqlite:///var/lib/calco/calco.db` and
  `SESSION_COOKIE_SECURE=true`.
- `calco-backup.service` + `calco-backup.timer` (aliases
  `calco-sqlite-backup.service` / `calco-sqlite-backup.timer`) — nightly
  (`*-*-* 02:00:00`, `Persistent=true`) oneshot running as `calco` with
  hardening. It snapshots
  live SQLite with `sqlite3 ... ".timeout 30000" ".backup ..."` into a
  same-filesystem temp path, requires `PRAGMA integrity_check` to be exactly
  `ok` (and `PRAGMA foreign_key_check` empty) before publishing, compresses
  with `zstd`, validates with `zstd -t`, atomically publishes to
  `/var/backup/calco/calco-YYYYMMDD-HHMMSS.db.zst` (mode `0600`,
  `calco:calco`) without overwriting existing files, and prunes artifacts
  older than `database.backupRetentionDays` matching the exact backup filename
  pattern (never unrelated files or the newest backup). Newest is chosen by
  mtime (tie-broken by filename), not by filename timestamp, and the
  just-published artifact is always protected; a file is pruned when either
  its filename timestamp or its mtime is older than the cutoff, so a
  future-dated filename cannot shield itself from pruning. Temp files are
  removed on failure/interrupt.

The module does **not** configure a reverse proxy, TLS, or open firewall
ports — that's the consumer's job.

## SQLite setup

1. In your system flake's CalCo module set:

   ```nix
   services.calco = {
     enable = true;
     # optional: database.backupRetentionDays = 14;
   };
   ```

2. Database file and permissions: `/var/lib/calco/calco.db`
   (`sqlite:///var/lib/calco/calco.db`), WAL sidecars
   `/var/lib/calco/calco.db-wal` and `/var/lib/calco/calco.db-shm`. systemd
   creates `/var/lib/calco` via `StateDirectory` owned `calco:calco` mode
   `0750`; the migrate oneshot creates the file with `UMask=0077` (mode
   `0600`) and the backend writes WAL/SHM there as `calco`. The directory
   layout is a systemd-managed state directory, so do not point the backend
   at a different path in the module.

3. Migrate oneshot idempotency: on first boot `calco-migrate.service` creates
   and migrates the file; on later boots or package updates it runs
   `sqlx migrate run` again, applies any new migrations, and exits 0 without
   touching already-applied migrations or data.

4. Backups: `calco-backup.timer` (alias `calco-sqlite-backup.timer`) fires
   nightly at 02:00 local time (persistent across downtime) into
   `/var/backup/calco/` as `calco-YYYYMMDD-HHMMSS.db.zst` (UTC timestamp, mode
   `0600`, owner `calco:calco`). `database.backupRetentionDays` (positive
   integer, default `14`) controls pruning; only files matching the backup
   pattern older than the window (by filename timestamp or mtime) are removed,
   the newest artifact is chosen by mtime (tie-broken by name) and is never
   pruned, and the just-published artifact is always protected; a
   future-dated filename with an old mtime is still pruned. The backup
   directory is created by tmpfiles (`d /var/backup/calco 0700 calco calco -`).

## Backup and restore

Artifacts are consistent SQLite `.backup` snapshots compressed with zstd:
`/var/backup/calco/calco-YYYYMMDD-HHMMSS.db.zst` (mode `0600`, owner
`calco:calco`). The backup service validates `PRAGMA integrity_check` on the
snapshot before publishing and verifies the compressed artifact with
`zstd -t`; a failed backup exits nonzero, publishes nothing, and cleans its
temp directory. Retention is controlled by
`services.calco.database.backupRetentionDays` (default 14 days); newest is
selected by mtime (tie-broken by name), the just-published artifact is
protected, and a future-dated filename with an old mtime is still pruned.
Run an ad-hoc backup with `sudo systemctl start calco-backup.service`.

Restore with the backend stopped (replace the artifact name with the desired
backup; removing stale `-wal`/`-shm` is mandatory so old WAL frames cannot
replay over the restored file). The host may not have `sqlite3` or `zstd` in
`PATH`: resolve the deployed Nix store paths from the backup unit, or use
`nix shell nixpkgs#sqlite -c sqlite3 ...` ad hoc.

```bash
# Resolve store paths from the backup unit:
BACKUP_PATH="$(systemctl cat calco-backup.service | sed -n 's/.*Environment="PATH=\([^"]*\)".*/\1/p')"
SQLITE3="$(printf '%s' "$BACKUP_PATH" | tr ':' '\n' | grep -m1 sqlite | sed 's|/bin$|/bin/sqlite3|')"
ZSTD="$(printf '%s' "$BACKUP_PATH" | tr ':' '\n' | grep -m1 zstd | sed 's|/bin$|/bin/zstd|')"
# Alternative if the unit is not available (function, not a string variable):
sqlite3_nix() { nix shell nixpkgs#sqlite -c sqlite3 "$@"; }
# Use `sqlite3_nix` in place of "$SQLITE3" below; for sudo run:
#   sudo nix shell nixpkgs#sqlite -c sqlite3 ...

sudo systemctl stop calco-backend.service
sudo systemctl stop calco-backup.timer
sudo rm -f /var/lib/calco/calco.db-wal /var/lib/calco/calco.db-shm
sudo sh -c "\"$ZSTD\" -dc /var/backup/calco/calco-YYYYMMDD-HHMMSS.db.zst > /var/lib/calco/calco.db.restore"
sudo "$SQLITE3" /var/lib/calco/calco.db.restore 'PRAGMA integrity_check;'  # must print ok
sudo chown calco:calco /var/lib/calco/calco.db.restore
sudo chmod 0600 /var/lib/calco/calco.db.restore
sudo mv /var/lib/calco/calco.db.restore /var/lib/calco/calco.db
sudo systemctl start calco-backend.service
sudo systemctl start calco-backup.timer
curl -fsS http://127.0.0.1:8080/api/health   # use services.calco.port
```

To verify a backup into a scratch path without touching the live database
(the VM tests use these steps):

```bash
mkdir -p /root/calco-restore
"$ZSTD" -dc /var/backup/calco/calco-YYYYMMDD-HHMMSS.db.zst > /root/calco-restore/calco.db
"$SQLITE3" /root/calco-restore/calco.db 'PRAGMA integrity_check;'   # ok
"$SQLITE3" /root/calco-restore/calco.db 'PRAGMA foreign_key_check;' # empty
"$SQLITE3" /root/calco-restore/calco.db 'SELECT version, success FROM _sqlx_migrations ORDER BY version;' # 1|1 and 2|1
```

The module creates the backup directory via tmpfiles; if restoring outside
NixOS create `/var/backup/calco` owned `calco:calco` mode `0700` and run the
backup script/service as `calco`. Manual `zstd -t <artifact>` checks are safe
read-only checks.

Tables worth treating as user-critical:

- `identities`
- `user_profiles`
- `sessions` if preserving login sessions matters
- `products`
- `product_nutrients`
- `product_servings`
- `food_logs`
- `food_log_nutrients`
- `meals`
- `meal_components`

## Merging a separate admin login into a user account

Admins used to be management-only logins, so older installs have an admin plus a
normal account. `tools/sqlite/merge_admin.sh` promotes the normal account and
deletes the old admin login. The promoted account keeps its username, password,
sessions, API keys and data.

Deploy the new backend and web app and install the new iOS build first: older
clients refuse admin accounts. Do not use the old admin login after deploying: it
now opens the app, and anything saved there blocks the merge. Then copy the script to the server and run:

```bash
sudo systemctl start calco-backup.service
sudo systemctl stop calco-backend.service
sudo nix shell nixpkgs#sqlite -c sudo -u calco \
  bash /tmp/merge_admin.sh /var/lib/calco/calco.db <old-admin> <user>
sudo systemctl start calco-backend.service
```

The script changes nothing and exits non-zero if either username does not match
the expected role, the user is disabled, or the old admin owns any app data. In
the last case, sign in as the old admin and delete its logs, meals and foods.
Goals and diary preferences cannot be deleted in the app; if they are
disposable, delete that profile's `goal_target_versions` and `diary_preferences`
rows by hand, then retry.

Web tabs that were already open show the Admin link after a reload.
