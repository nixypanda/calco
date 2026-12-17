{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.calco;
  # The standard CLI enables SQLite but does not include its library in nixpkgs.
  sqlxCli = pkgs.sqlx-cli.overrideAttrs (old: {
    buildInputs = (old.buildInputs or [ ]) ++ [ pkgs.sqlite ];
  });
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
    };
  };
  # EnvironmentFile overrides systemd Environment=, so both SQLite units assert
  # the effective DATABASE_URL at runtime before doing any work.
  sqliteUrlCheck = "${pkgs.bash}/bin/bash -c 'test \"$DATABASE_URL\" = \"sqlite:///var/lib/calco/calco.db\" || { echo \"calco: effective DATABASE_URL must be sqlite:///var/lib/calco/calco.db\" >&2; exit 1; }'";
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    ;
in
{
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
      description = "Linux system user for CalCo services (PostgreSQL user name in postgres mode).";
    };

    databaseName = mkOption {
      type = types.str;
      default = "calco";
      description = "PostgreSQL database name (ignored in sqlite mode).";
    };

    database = {
      engine = mkOption {
        type = types.enum [
          "postgres"
          "sqlite"
        ];
        default = "postgres";
        description = ''
          Database engine used by CalCo. `"postgres"` is the pre-cutover
          default; `"sqlite"` runs the SQLite backend with
          `/var/lib/calco/calco.db`, the SQLite migrate oneshot, and the
          SQLite backup timer. PostgreSQL is kept installed and its data is
          left untouched during the rollback window.
        '';
      };

      backupRetentionDays = mkOption {
        type = types.ints.positive;
        default = 14;
        description = ''
          Number of days SQLite backup artifacts in `/var/backup/calco` are
          kept (sqlite mode only). Must be a positive integer.
        '';
      };
    };

    secretsFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        EnvironmentFile for the backend. Plaintext KEY=VALUE lines for any of:
        CORS_ALLOWED_ORIGINS, SESSION_COOKIE_NAME, SESSION_COOKIE_SECURE,
        SESSION_TTL_SECONDS, DATABASE_URL.

        The module auto-generates DATABASE_URL from databaseUser and
        databaseName for local peer-auth in postgres mode. In sqlite mode the
        module sets DATABASE_URL to sqlite:///var/lib/calco/calco.db and both
        SQLite units verify the effective value at startup; do not override
        DATABASE_URL in this file in sqlite mode.

        Typically points at an agenix- or sops-decrypted path.
      '';
    };

    backendPackage = mkOption {
      type = types.package;
      default =
        if config.services.calco.database.engine == "sqlite" then
          self.packages.${pkgs.stdenv.hostPlatform.system}.backend-sqlite
        else
          self.packages.${pkgs.stdenv.hostPlatform.system}.backend;
      defaultText = lib.literalExpression ''
        if config.services.calco.database.engine == "sqlite"
        then calco.packages.<sys>.backend-sqlite
        else calco.packages.<sys>.backend
      '';
      description = "Backend package to deploy.";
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
    };
  };

  config = mkIf cfg.enable (
    let
      isSqlite = cfg.database.engine == "sqlite";
      sqliteUrl = "sqlite:///var/lib/calco/calco.db";
      postgresUrl = "postgres://${cfg.databaseUser}@localhost/${cfg.databaseName}?host=/run/postgresql";
    in
    lib.mkMerge [
      {
        users.users.${cfg.databaseUser} = {
          isSystemUser = true;
          group = cfg.databaseUser;
        };
        users.groups.${cfg.databaseUser} = { };

        # Kept enabled in both modes during the rollback window; sqlite mode
        # never drops/alters the `calco` Postgres database.
        services.postgresql = {
          enable = true;
          package = pkgs.postgresql_16;
          ensureDatabases = [ cfg.databaseName ];
          ensureUsers = [
            {
              name = cfg.databaseUser;
              ensureDBOwnership = true;
            }
          ];
        };

        systemd.services.calco-migrate = {
          description = "CalCo database migrations";
          after = lib.optional (!isSqlite) "postgresql.service";
          requires = lib.optional (!isSqlite) "postgresql.service";
          requiredBy = [ "calco-backend.service" ];
          before = [ "calco-backend.service" ];

          # Re-run when the backend package (and thus its migrations) changes.
          # Already implied because ExecStart embeds the store path, but explicit
          # is friendlier to future refactors.
          restartTriggers = [ cfg.backendPackage ];

          path = [ sqlxCli ];
          environment.DATABASE_URL = if isSqlite then sqliteUrl else postgresUrl;

          serviceConfig =
            {
              Type = "oneshot";
              RemainAfterExit = true;
              User = cfg.databaseUser;
              Group = cfg.databaseUser;
              ExecStart =
                if isSqlite then
                  "${sqlxCli}/bin/sqlx migrate run --source ${cfg.backendPackage}/share/calco/migrations/sqlite"
                else
                  "${sqlxCli}/bin/sqlx migrate run --source ${cfg.backendPackage}/share/calco/migrations/postgres";
            }
            // lib.optionalAttrs isSqlite {
              StateDirectory = "calco";
              StateDirectoryMode = "0750";
              UMask = "0077";
              ReadWritePaths = [ "/var/lib/calco" ];
              # Assert effective DATABASE_URL (EnvironmentFile can override
              # Environment=), then create the missing SQLite file: sqlx
              # migrate run does not create it itself.
              ExecStartPre = [
                sqliteUrlCheck
                "${pkgs.coreutils}/bin/touch /var/lib/calco/calco.db"
              ];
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
            DATABASE_URL = if isSqlite then sqliteUrl else postgresUrl;
            CALCO_CONFIG_FILE = generatedConfig;
            RUST_LOG = "info";
          };

          restartTriggers = [
            cfg.backendPackage
            generatedConfig
          ];

          serviceConfig =
            {
              User = cfg.databaseUser;
              Group = cfg.databaseUser;
              ExecStart = lib.getExe cfg.backendPackage;
              EnvironmentFile = lib.optional (cfg.secretsFile != null) cfg.secretsFile;
              Restart = "on-failure";
              RestartSec = 5;

              # Hardening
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
            }
            // lib.optionalAttrs isSqlite {
              StateDirectory = "calco";
              StateDirectoryMode = "0750";
              UMask = "0077";
              ReadWritePaths = [ "/var/lib/calco" ];
              ExecStartPre = [ sqliteUrlCheck ];
            };
        };
      }

      (mkIf (!isSqlite) {
        services.postgresqlBackup = {
          enable = true;
          databases = [ cfg.databaseName ];
          startAt = "*-*-* 02:00:00";
          compression = "zstd";
        };
      })

      (mkIf isSqlite {
        systemd.tmpfiles.rules = [
          "d /var/backup/calco 0750 ${cfg.databaseUser} ${cfg.databaseUser} -"
        ];

        systemd.services.calco-backup = {
          description = "CalCo SQLite backup";
          aliases = [ "calco-sqlite-backup.service" ];
          path = [
            pkgs.coreutils
            pkgs.sqlite
            pkgs.zstd
          ];
          environment = {
            CALCO_SQLITE_DB = "/var/lib/calco/calco.db";
            CALCO_BACKUP_DIR = "/var/backup/calco";
            CALCO_BACKUP_RETENTION_DAYS = toString cfg.database.backupRetentionDays;
          };
          script = builtins.readFile ./sqlite-backup.sh;
          serviceConfig = {
            Type = "oneshot";
            User = cfg.databaseUser;
            Group = cfg.databaseUser;
            UMask = "0077";

            # Hardening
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
            RestrictAddressFamilies = [ "AF_UNIX" ];
            SystemCallArchitectures = "native";
            ReadWritePaths = [
              "/var/backup/calco"
              "/var/lib/calco"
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
      })
    ]
  );
}
