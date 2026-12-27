{
  self,
  nixpkgs,
  pkgs,
}:

let
  lib = nixpkgs.lib;
  system = pkgs.stdenv.hostPlatform.system;
  backend = self.packages.${system}.backend;

  check = condition: message: if condition then true else throw "calco-nixos-module-evaluation: ${message}";

  evalCalco =
    assistant:
    lib.nixosSystem {
      system = system;
      modules = [
        self.nixosModules.default
        {
          system.stateVersion = "24.11";

          services.calco = {
            enable = true;
            backendPackage = pkgs.hello;
            inherit assistant;
          };
        }
      ];
    };

  mkSystem =
    {
      backendPackage ? null,
      retentionDays ? null,
      extraModules ? [ ],
    }:
    lib.nixosSystem {
      system = system;
      modules = [
        self.nixosModules.default
        {
          system.stateVersion = "24.11";

          services.calco =
            {
              enable = true;
            }
            // lib.optionalAttrs (retentionDays != null) {
              database.backupRetentionDays = retentionDays;
            }
            // lib.optionalAttrs (backendPackage != null) {
              inherit backendPackage;
            };
        }
      ] ++ extraModules;
    };

  # mkRemovedOptionModule reports a defined removed option as a failed
  # assertion (which aborts nixos-rebuild) carrying our message.
  failsToEvaluate =
    system:
    lib.any (
      a: !a.assertion && lib.hasInfix "CalCo only supports SQLite now" a.message
    ) system.config.assertions;

  disabled = evalCalco { };
  migrationCli = builtins.head disabled.config.systemd.services.calco-migrate.path;
  bearerWithMissingSecret = evalCalco {
    enable = true;
    endpoint = "https://provider.example/v1/chat/completions";
    model = "provider-model";
    supportsImages = true;
    authentication = {
      kind = "bearer";
      # This deliberately does not exist. Evaluation and generation must retain
      # this as metadata without reading it or copying it into the Nix store.
      apiKeyFile = "/run/secrets/calco-assistant-api-key-that-does-not-exist";
    };
  };
  header = evalCalco {
    enable = true;
    endpoint = "https://provider.example/v1/chat/completions";
    model = "provider-model";
    authentication = {
      kind = "header";
      headerName = "api-key";
      apiKeyFile = "/run/secrets/calco-assistant-api-key-that-does-not-exist";
    };
    search.apiKeyFile = "/run/secrets/calco-search-api-key-that-does-not-exist";
  };
  sqliteSystem = mkSystem { };
  sqliteRetentionSystem = mkSystem { retentionDays = 3; };
  overrideSystem = mkSystem { backendPackage = pkgs.hello; };
  hostPostgresSystem = mkSystem {
    extraModules = [ { services.postgresql.enable = true; } ];
  };
  removedEngineSystem = mkSystem {
    extraModules = [ { services.calco.database.engine = "sqlite"; } ];
  };
  removedDatabaseNameSystem = mkSystem {
    extraModules = [ { services.calco.databaseName = "calco"; } ];
  };

  sqliteCfg = sqliteSystem.config;
  sqliteRetentionCfg = sqliteRetentionSystem.config;
  overrideCfg = overrideSystem.config;

  sqliteMigrate = sqliteCfg.systemd.services.calco-migrate;
  sqliteBackend = sqliteCfg.systemd.services.calco-backend;
  sqliteBackup = sqliteCfg.systemd.services.calco-backup;
  sqliteBackupTimer = sqliteCfg.systemd.timers.calco-backup;

  contains = needle: haystack: builtins.elem needle (lib.toList haystack);
  scriptText = sqliteBackup.script;
  hasHardening =
    unit:
    unit.serviceConfig.ProtectSystem == "strict"
    && unit.serviceConfig.NoNewPrivileges
    && unit.serviceConfig.MemoryDenyWriteExecute
    && unit.serviceConfig.UMask == "0077";
  hasUnit = cfg: attr: name: builtins.hasAttr name cfg.systemd.${attr};

  vmTests = import ./vm-tests.nix { inherit self nixpkgs pkgs; };

  evalChecks = [
    (check (sqliteCfg.services.calco.backendPackage.drvPath == backend.drvPath) "default backend package must be the flake backend")
    (check (backend.cargoBuildFeatures == [ ]) "backend must not select cargo features")
    (check (backend.cargoBuildNoDefaultFeatures == false) "backend must build with default cargo features")
    (check (lib.any (input: (input.pname or "") == "sqlite") backend.buildInputs) "backend must link the nixpkgs SQLite library")
    (check (lib.hasInfix "share/calco/migrations" backend.postInstall && lib.hasInfix "-migrations $out/share/calco/migrations" backend.postInstall) "backend must ship the SQLite migrations")
    (check (!(lib.hasInfix "postgres" backend.postInstall)) "backend must not ship Postgres migrations")
    (check (
      sqliteMigrate.serviceConfig.ExecStart
      == "${lib.getExe' migrationCli "sqlx"} migrate run --source ${backend}/share/calco/migrations"
    ) "migrate must run the backend package's migrations")
    (check (sqliteMigrate.environment.DATABASE_URL == "sqlite:///var/lib/calco/calco.db") "sqlite migrate DATABASE_URL mismatch")
    (check (sqliteBackend.environment.DATABASE_URL == "sqlite:///var/lib/calco/calco.db") "sqlite backend DATABASE_URL mismatch")
    (check (sqliteMigrate.serviceConfig.Type == "oneshot") "sqlite migrate must be oneshot")
    (check (sqliteMigrate.serviceConfig.RemainAfterExit == true) "sqlite migrate must RemainAfterExit")
    (check (builtins.elem "calco-backend.service" sqliteMigrate.requiredBy) "sqlite migrate must be requiredBy calco-backend")
    (check (builtins.elem "calco-backend.service" sqliteMigrate.before) "sqlite migrate must run before calco-backend")
    (check (builtins.elem sqliteCfg.services.calco.backendPackage sqliteMigrate.restartTriggers) "sqlite migrate restartTriggers must include backendPackage")
    (check (contains "calco" sqliteMigrate.serviceConfig.StateDirectory) "sqlite migrate StateDirectory must include calco")
    (check (contains "calco" sqliteBackend.serviceConfig.StateDirectory) "sqlite backend StateDirectory must include calco")
    (check (sqliteBackend.serviceConfig.StateDirectoryMode == "0750") "sqlite backend StateDirectoryMode must be 0750")
    (check (lib.any (line: lib.hasInfix "DATABASE_URL" line && lib.hasInfix "sqlite:///var/lib/calco/calco.db" line) (lib.toList sqliteMigrate.serviceConfig.ExecStartPre)) "sqlite migrate ExecStartPre must assert effective DATABASE_URL")
    (check (lib.any (line: lib.hasInfix "DATABASE_URL" line && lib.hasInfix "sqlite:///var/lib/calco/calco.db" line) (lib.toList sqliteBackend.serviceConfig.ExecStartPre)) "sqlite backend ExecStartPre must assert effective DATABASE_URL")
    (check (builtins.elem "calco-sqlite-backup.service" sqliteBackup.aliases) "calco-sqlite-backup service alias missing")
    (check (builtins.elem "calco-sqlite-backup.timer" sqliteBackupTimer.aliases) "calco-sqlite-backup timer alias missing")
    (check (sqliteBackend.serviceConfig.ProtectSystem == "strict") "sqlite backend ProtectSystem must stay strict")
    (check (contains "/var/lib/calco" sqliteBackend.serviceConfig.ReadWritePaths) "sqlite backend ReadWritePaths must cover /var/lib/calco")
    (check (contains "/var/lib/calco" sqliteMigrate.serviceConfig.ReadWritePaths) "sqlite migrate ReadWritePaths must cover /var/lib/calco")
    (check (sqliteBackend.serviceConfig.User == "calco" && sqliteBackend.serviceConfig.Group == "calco") "sqlite backend user/group mismatch")
    (check (sqliteMigrate.serviceConfig.User == "calco" && sqliteMigrate.serviceConfig.Group == "calco") "sqlite migrate user/group mismatch")
    (check (!(builtins.elem "postgresql.service" sqliteMigrate.after)) "migrate must not run after postgresql.service")
    (check (!(builtins.elem "postgresql.service" (sqliteMigrate.requires or [ ]))) "migrate must not require postgresql.service")
    (check (!(builtins.elem "postgresql.service" sqliteBackend.after)) "backend must not run after postgresql.service")
    (check (!(builtins.elem "postgresql.service" sqliteBackend.requires)) "backend must not require postgresql.service")
    (check (sqliteCfg.services.postgresql.enable == false) "module must not enable postgresql")
    (check (sqliteCfg.services.postgresqlBackup.enable == false) "module must not enable postgresqlBackup")
    (check (hostPostgresSystem.config.services.postgresql.enable == true) "module must leave a host's own postgresql enabled")
    (check (hostPostgresSystem.config.services.postgresql.ensureDatabases == [ ]) "module must not add postgres databases")
    (check (hostPostgresSystem.config.services.postgresql.ensureUsers == [ ]) "module must not add postgres users")
    (check (failsToEvaluate removedEngineSystem) "setting removed database.engine must fail evaluation")
    (check (failsToEvaluate removedDatabaseNameSystem) "setting removed databaseName must fail evaluation")
    (check (!(failsToEvaluate sqliteSystem)) "default system must not trip removed-option assertions")
    (check (sqliteBackend.environment.SESSION_COOKIE_SECURE == "true") "backend must default to secure session cookies")
    (check (lib.all hasHardening [ sqliteMigrate sqliteBackend sqliteBackup ]) "migrate, backend and backup must all carry the shared hardening")
    (check (sqliteBackend.serviceConfig.ProtectHome == true) "sqlite backend ProtectHome hardening lost")
    (check (sqliteBackend.serviceConfig.PrivateTmp == true) "sqlite backend PrivateTmp hardening lost")
    (check (sqliteBackend.serviceConfig.PrivateDevices == true) "sqlite backend PrivateDevices hardening lost")
    (check (sqliteBackend.serviceConfig.NoNewPrivileges == true) "sqlite backend NoNewPrivileges hardening lost")
    (check (sqliteBackend.serviceConfig.ProtectKernelTunables == true) "sqlite backend ProtectKernelTunables hardening lost")
    (check (sqliteBackend.serviceConfig.ProtectKernelModules == true) "sqlite backend ProtectKernelModules hardening lost")
    (check (sqliteBackend.serviceConfig.ProtectControlGroups == true) "sqlite backend ProtectControlGroups hardening lost")
    (check (sqliteBackend.serviceConfig.RestrictNamespaces == true) "sqlite backend RestrictNamespaces hardening lost")
    (check (sqliteBackend.serviceConfig.LockPersonality == true) "sqlite backend LockPersonality hardening lost")
    (check (sqliteBackend.serviceConfig.MemoryDenyWriteExecute == true) "sqlite backend MemoryDenyWriteExecute hardening lost")
    (check (sqliteBackend.serviceConfig.RestrictAddressFamilies == [ "AF_UNIX" "AF_INET" "AF_INET6" ]) "sqlite backend RestrictAddressFamilies hardening lost")
    (check (sqliteBackend.serviceConfig.SystemCallArchitectures == "native") "sqlite backend SystemCallArchitectures hardening lost")
    (check (hasUnit sqliteCfg "timers" "calco-backup") "calco-backup timer missing in sqlite mode")
    (check (sqliteBackupTimer.enable == true) "calco-backup timer must be enabled")
    (check (builtins.elem "timers.target" sqliteBackupTimer.wantedBy) "calco-backup timer must be wantedBy timers.target")
    (check (lib.hasInfix "02:00:00" sqliteBackupTimer.timerConfig.OnCalendar) "calco-backup timer schedule mismatch")
    (check (sqliteBackupTimer.timerConfig.Persistent == true) "calco-backup timer must be persistent")
    (check (sqliteBackupTimer.timerConfig.Unit == "calco-backup.service") "calco-backup timer Unit mismatch")
    (check (hasUnit sqliteCfg "services" "calco-backup") "calco-backup service missing in sqlite mode")
    (check (sqliteBackup.serviceConfig.Type == "oneshot") "calco-backup service must be oneshot")
    (check (sqliteBackup.serviceConfig.User == "calco" && sqliteBackup.serviceConfig.Group == "calco") "calco-backup user/group mismatch")
    (check (sqliteBackup.serviceConfig.ProtectSystem == "strict") "calco-backup ProtectSystem must be strict")
    (check (contains "/var/backup/calco" sqliteBackup.serviceConfig.ReadWritePaths) "calco-backup must be allowed to write /var/backup/calco")
    (check (sqliteBackup.environment.CALCO_SQLITE_DB == "/var/lib/calco/calco.db") "calco-backup DB path env mismatch")
    (check (sqliteBackup.environment.CALCO_BACKUP_DIR == "/var/backup/calco") "calco-backup dir env mismatch")
    (check (sqliteBackup.environment.CALCO_BACKUP_RETENTION_DAYS == "14") "calco-backup default retention env mismatch")
    (check (sqliteRetentionCfg.systemd.services.calco-backup.environment.CALCO_BACKUP_RETENTION_DAYS == "3") "calco-backup retention option not wired")
    (check (lib.hasInfix ".backup" scriptText) "backup script must use sqlite3 .backup")
    (check (lib.hasInfix "zstd" scriptText) "backup script must use zstd")
    (check (lib.hasInfix "integrity_check" scriptText) "backup script must run integrity_check")
    (check (lib.hasInfix "foreign_key_check" scriptText) "backup script must check foreign keys")
    (check (lib.hasInfix "calco-[0-9]{8}-[0-9]{6}" scriptText) "backup script must match backup filename pattern")
    (check (lib.hasInfix "cutoff" scriptText && lib.hasInfix "retention_days" scriptText) "backup script must prune by retention")
    (check (lib.any (rule: lib.hasInfix "/var/backup/calco" rule) sqliteCfg.systemd.tmpfiles.rules) "sqlite mode must create /var/backup/calco with tmpfiles")

    (check (overrideCfg.services.calco.backendPackage.drvPath == pkgs.hello.drvPath) "backendPackage override ignored")
    (check (overrideCfg.systemd.services.calco-migrate.serviceConfig.ExecStart == "${lib.getExe' migrationCli "sqlx"} migrate run --source ${pkgs.hello}/share/calco/migrations") "backendPackage override not used by migrate")
    (check (overrideCfg.systemd.services.calco-backend.serviceConfig.ExecStart == lib.getExe pkgs.hello) "backendPackage override not used by backend")

    (check (bearerWithMissingSecret.config.services.calco.assistant.authentication.apiKeyFile == "/run/secrets/calco-assistant-api-key-that-does-not-exist") "bearer secret path must stay metadata")
    (check (header.config.services.calco.assistant.authentication.headerName == "api-key") "header auth config mismatch")
  ];
  evaluationCheck =
    assert builtins.all (entry: entry) evalChecks;
    pkgs.runCommand "calco-nixos-module-evaluation"
  {
    nativeBuildInputs = [ migrationCli ];
    disabledConfig = disabled.config.systemd.services.calco-backend.environment.CALCO_CONFIG_FILE;
    bearerConfig =
      bearerWithMissingSecret.config.systemd.services.calco-backend.environment.CALCO_CONFIG_FILE;
    headerConfig = header.config.systemd.services.calco-backend.environment.CALCO_CONFIG_FILE;
  }
  ''
    sqlx --version
    sqlx completions bash > /dev/null
    for config in "$disabledConfig" "$bearerConfig" "$headerConfig"; do
      test -f "$config"
    done
    grep -q 'api_key_file = "/run/secrets/calco-assistant-api-key-that-does-not-exist"' "$bearerConfig"
    grep -q 'header_name = "api-key"' "$headerConfig"
    grep -q 'api_key_file = "/run/secrets/calco-search-api-key-that-does-not-exist"' "$headerConfig"
    grep -q 'daily_limit = 30' "$headerConfig"
    ! grep -q 'assistant.search' "$bearerConfig"
    touch "$out"
  '';
in
{
  calco-nixos-module-evaluation = evaluationCheck;
  inherit (vmTests) calco-vm-sqlite;
}
