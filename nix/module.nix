{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.calco;

  stateDir = "/var/lib/calco";

  # SQLite state: a single database file under the systemd state directory
  # (StateDirectory= below creates it, owned by the service user, and keeps
  # it writable under ProtectSystem=strict).
  stateDirName = builtins.baseNameOf stateDir;
  dbPath = "${stateDir}/calco.db";
  databaseUrl = "sqlite://${dbPath}";
  backupDir = "/var/backup/calco";

  # EnvironmentFile overrides systemd Environment=, so the migrate and backend
  # units assert the effective DATABASE_URL at runtime before doing any work.
  databaseUrlCheck = "${pkgs.bash}/bin/bash -c 'test \"$DATABASE_URL\" = \"${databaseUrl}\" || { echo \"calco: effective DATABASE_URL must be ${databaseUrl}\" >&2; exit 1; }'";

  # The standard CLI enables SQLite but does not include its library in nixpkgs.
  sqlxCli = pkgs.sqlx-cli.overrideAttrs (old: {
    buildInputs = (old.buildInputs or [ ]) ++ [ pkgs.sqlite ];
  });

  # Hardening shared by the migrate, backend, and backup units. Each writes only
  # to the SQLite state directory (and, for backups, the backup directory), so
  # ProtectSystem=strict holds for all three.
  # PrivateUsers and ProtectProc="invisible" are left out on purpose: their
  # interaction with the service user is unproven without a VM boot test.
  hardening = {
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    NoNewPrivileges = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectControlGroups = true;
    RestrictNamespaces = true;
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    RestrictAddressFamilies = [
      "AF_UNIX"
      "AF_INET"
      "AF_INET6"
    ];
    SystemCallArchitectures = "native";
    # The DB file, its -wal/-shm sidecars and the backups contain credential
    # hashes; create them owner-only.
    UMask = "0077";
  };

  tomlFormat = pkgs.formats.toml { };
  generatedConfig = tomlFormat.generate "calco-config.toml" {
    assistant = {
      enabled = cfg.assistant.enable;
      endpoint = cfg.assistant.endpoint;
      model = cfg.assistant.model;
      supports_images = cfg.assistant.supportsImages;
      authentication = {
        kind = cfg.assistant.authentication.kind;
      }
      // lib.optionalAttrs (cfg.assistant.authentication.headerName != null) {
        header_name = cfg.assistant.authentication.headerName;
      }
      // lib.optionalAttrs (cfg.assistant.authentication.apiKeyFile != null) {
        api_key_file = cfg.assistant.authentication.apiKeyFile;
      };
    }
    // lib.optionalAttrs (cfg.assistant.search.apiKeyFile != null) {
      search = {
        provider = "tavily";
        api_key_file = cfg.assistant.search.apiKeyFile;
        daily_limit = cfg.assistant.search.dailyLimit;
      };
    };
  };

  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    ;
in
{
  imports = [
    (lib.mkRemovedOptionModule [
      "services"
      "calco"
      "database"
      "engine"
    ] "CalCo only supports SQLite now; remove this setting.")
    (lib.mkRemovedOptionModule [
      "services"
      "calco"
      "databaseName"
    ] "CalCo only supports SQLite now (database at /var/lib/calco/calco.db); remove this setting.")
  ];

  options.services.calco = {
    enable = mkEnableOption "CalCo nutrition tracker";

    port = mkOption {
      type = types.port;
      default = 8080;
      description = "Localhost port the backend listens on (127.0.0.1).";
    };

    databaseUser = mkOption {
      type = types.str;
      default = "calco";
      description = ''
        Linux system user (and group) that runs the CalCo services and owns
        `/var/lib/calco` and `/var/backup/calco`.
      '';
    };

    database = {
      backupRetentionDays = mkOption {
        type = types.ints.positive;
        default = 14;
        description = ''
          Number of days SQLite backup artifacts in `/var/backup/calco` are
          kept. Must be a positive integer.
        '';
      };
    };

    secretsFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        EnvironmentFile for the backend. Plaintext KEY=VALUE lines for any of:
        CORS_ALLOWED_ORIGINS, SESSION_COOKIE_NAME,
        SESSION_TTL_SECONDS.

        This file MUST NOT contain DATABASE_URL (nor APP_HOST or APP_PORT).
        The module sets those itself, along with SESSION_COOKIE_SECURE=true.
        The migrate and backend units verify the effective DATABASE_URL at
        startup and refuse to start if it differs.

        Typically points at an agenix- or sops-decrypted path.
      '';
    };

    backendPackage = mkOption {
      type = types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.backend;
      defaultText = lib.literalExpression "calco.packages.<sys>.backend";
      description = ''
        Backend package to deploy. Must ship its SQLite migrations in
        `share/calco/migrations`.
      '';
    };

    frontendPackage = mkOption {
      type = types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.frontend;
      description = ''
        Frontend static-asset package. Consumers point their reverse proxy
        (caddy/nginx/...) at `''${cfg.frontendPackage}/share/calco/web`.
      '';
    };

    assistant = {
      enable = mkEnableOption "CalCo food assistant";

      endpoint = mkOption {
        type = types.str;
        default = "";
        example = "http://127.0.0.1:11434/v1/chat/completions";
        description = "Complete OpenAI-compatible Chat Completions endpoint URL.";
      };

      model = mkOption {
        type = types.str;
        default = "";
        example = "gemma3:12b";
        description = "Provider model identifier.";
      };

      supportsImages = mkOption {
        type = types.bool;
        default = false;
        description = "Whether the configured model accepts image input.";
      };

      authentication = {
        kind = mkOption {
          type = types.enum [
            "none"
            "bearer"
            "header"
          ];
          default = "none";
          description = "Authentication method used by the assistant provider.";
        };

        headerName = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "HTTP header name used when authentication.kind is header.";
        };

        apiKeyFile = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = ''
            Runtime path to the assistant provider API-key file. This is a string,
            rather than a Nix path, so a secret is never copied into the Nix
            store.
          '';
        };
      };

      search = {
        apiKeyFile = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = ''
            Runtime path to a Tavily API-key file. Setting it turns on web food
            lookup. This is a string so the secret stays out of the Nix store.
          '';
        };

        dailyLimit = mkOption {
          type = types.ints.positive;
          default = 30;
          description = "Web searches allowed per day across all users.";
        };
      };
    };
  };

  config = mkIf cfg.enable {
    users.users.${cfg.databaseUser} = {
      isSystemUser = true;
      group = cfg.databaseUser;
    };
    users.groups.${cfg.databaseUser} = { };

    systemd.tmpfiles.rules = [
      "d ${backupDir} 0700 ${cfg.databaseUser} ${cfg.databaseUser} -"
    ];

    systemd.services.calco-migrate = {
      description = "CalCo database migrations";
      requiredBy = [ "calco-backend.service" ];
      before = [ "calco-backend.service" ];

      # Re-run when the backend package (and thus its migrations) changes.
      # Already implied because ExecStart embeds the store path, but explicit
      # is friendlier to future refactors.
      restartTriggers = [ cfg.backendPackage ];

      path = [ sqlxCli ];
      environment.DATABASE_URL = databaseUrl;

      serviceConfig = hardening // {
        Type = "oneshot";
        RemainAfterExit = true;
        User = cfg.databaseUser;
        Group = cfg.databaseUser;
        StateDirectory = stateDirName;
        StateDirectoryMode = "0750";
        ReadWritePaths = [ stateDir ];
        # `sqlx migrate run` does not create a missing database file and the
        # backend deliberately fails without one, so this is the single
        # creation point.
        ExecStartPre = [
          databaseUrlCheck
          "${pkgs.coreutils}/bin/touch ${dbPath}"
        ];
        ExecStart = "${sqlxCli}/bin/sqlx migrate run --source ${cfg.backendPackage}/share/calco/migrations";
      };
    };

    systemd.services.calco-backend = {
      description = "CalCo backend (axum)";
      after = [
        "calco-migrate.service"
        "network.target"
      ];
      requires = [ "calco-migrate.service" ];
      wantedBy = [ "multi-user.target" ];

      environment = {
        APP_HOST = "127.0.0.1";
        APP_PORT = toString cfg.port;
        DATABASE_URL = databaseUrl;
        SESSION_COOKIE_SECURE = "true";
        CALCO_CONFIG_FILE = generatedConfig;
        RUST_LOG = "info";
      };

      restartTriggers = [
        cfg.backendPackage
        generatedConfig
      ];

      serviceConfig = hardening // {
        User = cfg.databaseUser;
        Group = cfg.databaseUser;
        StateDirectory = stateDirName;
        StateDirectoryMode = "0750";
        ReadWritePaths = [ stateDir ];
        ExecStartPre = [ databaseUrlCheck ];
        ExecStart = lib.getExe cfg.backendPackage;
        EnvironmentFile = lib.optional (cfg.secretsFile != null) cfg.secretsFile;
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    systemd.services.calco-backup = {
      description = "CalCo SQLite backup";
      aliases = [ "calco-sqlite-backup.service" ];
      path = [
        pkgs.coreutils
        pkgs.sqlite
        pkgs.zstd
      ];
      environment = {
        CALCO_SQLITE_DB = dbPath;
        CALCO_BACKUP_DIR = backupDir;
        CALCO_BACKUP_RETENTION_DAYS = toString cfg.database.backupRetentionDays;
      };
      script = builtins.readFile ./sqlite-backup.sh;
      serviceConfig = hardening // {
        Type = "oneshot";
        User = cfg.databaseUser;
        Group = cfg.databaseUser;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        ReadWritePaths = [
          backupDir
          stateDir
        ];
      };
    };

    systemd.timers.calco-backup = {
      description = "Nightly CalCo SQLite backup";
      aliases = [ "calco-sqlite-backup.timer" ];
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 02:00:00";
        Persistent = true;
        Unit = "calco-backup.service";
      };
    };
  };
}
