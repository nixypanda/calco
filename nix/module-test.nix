{
  self,
  nixpkgs,
  pkgs,
}:

let
  lib = nixpkgs.lib;
  system = pkgs.stdenv.hostPlatform.system;
  backendPostgres = self.packages.${system}.backend;
  backendSqlite = self.packages.${system}.backend-sqlite;

  check = condition: message: if condition then true else throw "calco-nixos-module-evaluation: ${message}";

  evalCalco =
    args@{ engine ? null, ... }:
    let
      assistant = removeAttrs args [ "engine" ];
    in
    lib.nixosSystem {
      system = system;
      modules = [
        self.nixosModules.default
        {
          system.stateVersion = "24.11";

          services.calco =
            {
              enable = true;
              backendPackage = pkgs.hello;
              inherit assistant;
            }
            // lib.optionalAttrs (engine != null) {
              database.engine = engine;
            };
        }
      ];
    };

  mkEngineSystem =
    {
      engine ? null,
      backendPackage ? null,
      retentionDays ? null,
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
              database =
                (lib.optionalAttrs (engine != null) { inherit engine; })
                // (lib.optionalAttrs (retentionDays != null) {
                  backupRetentionDays = retentionDays;
                });
            }
            // lib.optionalAttrs (backendPackage != null) {
              inherit backendPackage;
            };
        }
      ];
    };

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
  bearerSqlite = evalCalco {
    engine = "sqlite";
    enable = true;
    endpoint = "https://provider.example/v1/chat/completions";
    model = "provider-model";
    supportsImages = true;
    authentication = {
      kind = "bearer";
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
  };
  headerSqlite = evalCalco {
    engine = "sqlite";
    enable = true;
    endpoint = "https://provider.example/v1/chat/completions";
    model = "provider-model";
    authentication = {
      kind = "header";
      headerName = "api-key";
      apiKeyFile = "/run/secrets/calco-assistant-api-key-that-does-not-exist";
    };
  };

  defaultSystem = mkEngineSystem { };
  sqliteSystem = mkEngineSystem { engine = "sqlite"; };
  sqliteRetentionSystem = mkEngineSystem {
    engine = "sqlite";
    retentionDays = 3;
  };
  overridePostgresSystem = mkEngineSystem { backendPackage = pkgs.hello; };
  overrideSqliteSystem = mkEngineSystem {
    engine = "sqlite";
    backendPackage = pkgs.hello;
  };
  invalidEngineSystem = mkEngineSystem { engine = "mysql"; };

  defaultCfg = defaultSystem.config;
  sqliteCfg = sqliteSystem.config;
  sqliteRetentionCfg = sqliteRetentionSystem.config;
  overridePostgresCfg = overridePostgresSystem.config;
  overrideSqliteCfg = overrideSqliteSystem.config;

  defaultMigrate = defaultCfg.systemd.services.calco-migrate;
  defaultBackend = defaultCfg.systemd.services.calco-backend;
  sqliteMigrate = sqliteCfg.systemd.services.calco-migrate;
  sqliteBackend = sqliteCfg.systemd.services.calco-backend;
  sqliteBackup = sqliteCfg.systemd.services.calco-backup;
  sqliteBackupTimer = sqliteCfg.systemd.timers.calco-backup;

  contains = needle: haystack: builtins.elem needle (lib.toList haystack);
  scriptText = sqliteBackup.script;
  serviceConf = cfg: name: cfg.systemd.services.${name}.serviceConfig;
  hasUnit = cfg: attr: name: builtins.hasAttr name cfg.systemd.${attr};

  vmTests = import ./vm-tests.nix { inherit self nixpkgs pkgs; };

  evalChecks = [
    (check (defaultCfg.services.calco.database.engine == "postgres") "default engine must be postgres")
    (check (defaultCfg.services.postgresql.enable == true) "postgres must stay enabled by default")
    (check (defaultCfg.services.postgresqlBackup.enable == true) "postgresqlBackup must stay enabled by default")
    (check (
      !(hasUnit defaultCfg "timers" "calco-backup")
      || !defaultCfg.systemd.timers.calco-backup.enable
    ) "calco-backup timer must not be enabled in postgres mode")
    (check (
      !(hasUnit defaultCfg "services" "calco-backup")
      || !defaultCfg.systemd.services.calco-backup.enable
    ) "calco-backup service must not be enabled in postgres mode")
    (check (defaultMigrate.serviceConfig.ExecStart == "${lib.getExe' migrationCli "sqlx"} migrate run --source ${backendPostgres}/share/calco/migrations/postgres") "default migrate must run postgres migrations from the postgres backend package")
    (check (defaultMigrate.environment.DATABASE_URL == "postgres://calco@localhost/calco?host=/run/postgresql") "default migrate DATABASE_URL mismatch")
    (check (lib.hasPrefix "postgres://" defaultBackend.environment.DATABASE_URL) "default backend DATABASE_URL must start with postgres://")
    (check (builtins.elem "postgresql.service" defaultMigrate.after) "default migrate must run after postgresql.service")
    (check (builtins.elem "postgresql.service" defaultMigrate.requires) "default migrate must require postgresql.service")
    (check (defaultCfg.services.calco.backendPackage.drvPath == backendPostgres.drvPath) "default backend package must be the postgres build")
    (check (defaultBackend.environment.DATABASE_URL == defaultMigrate.environment.DATABASE_URL) "default backend URL mismatch")
    (check (!(defaultMigrate.serviceConfig ? ExecStartPre)) "postgres migrate must not gain ExecStartPre")
    (check (!(defaultBackend.serviceConfig ? ExecStartPre)) "postgres backend must not gain ExecStartPre")
    (check (!(builtins.elem "postgresql-setup.service" defaultMigrate.after)) "postgres migrate ordering must stay unchanged (no postgresql-setup)")
    (check (!(builtins.elem "postgresql-setup.service" defaultMigrate.requires)) "postgres migrate requires must stay unchanged (no postgresql-setup)")
    (check (!(defaultMigrate.serviceConfig ? StateDirectory)) "postgres migrate must not gain StateDirectory")
    (check (!(defaultBackend.serviceConfig ? StateDirectory)) "postgres backend must not gain StateDirectory")
    (check (!(defaultMigrate.serviceConfig ? ReadWritePaths)) "postgres migrate must not gain ReadWritePaths")
    (check (!(defaultBackend.serviceConfig ? ReadWritePaths)) "postgres backend must not gain ReadWritePaths")
    (check (defaultCfg.systemd.tmpfiles.rules == [ ] || !(lib.any (rule: lib.hasInfix "/var/backup/calco" rule) defaultCfg.systemd.tmpfiles.rules)) "postgres mode must not add /var/backup/calco tmpfiles")

    (check (sqliteCfg.services.calco.database.engine == "sqlite") "sqlite engine option mismatch")
    (check (sqliteCfg.services.calco.backendPackage.drvPath == backendSqlite.drvPath) "sqlite default backend package must be backend-sqlite")
    (check (backendSqlite.drvPath != backendPostgres.drvPath) "sqlite backend derivation must differ from postgres")
    (check (backendSqlite.cargoBuildFeatures == [ "engine-sqlite" ]) "backend-sqlite must enable engine-sqlite features")
    (check (backendSqlite.cargoBuildNoDefaultFeatures == true) "backend-sqlite must use --no-default-features")
    (check (backendPostgres.cargoBuildFeatures == [ ]) "default backend must not enable extra cargo features")
    (check (backendPostgres.cargoBuildNoDefaultFeatures == false) "default backend must keep default cargo features")
    (check (
      lib.hasInfix "share/calco/migrations/postgres" backendSqlite.postInstall
      && lib.hasInfix "share/calco/migrations/sqlite" backendSqlite.postInstall
      && lib.hasInfix "share/calco/migrations/postgres" backendPostgres.postInstall
      && lib.hasInfix "share/calco/migrations/sqlite" backendPostgres.postInstall
    ) "both backend derivations must ship both migration trees")
    (check (
      sqliteMigrate.serviceConfig.ExecStart
      == "${lib.getExe' migrationCli "sqlx"} migrate run --source ${backendSqlite}/share/calco/migrations/sqlite"
    ) "sqlite migrate must run sqlite migrations from backend-sqlite")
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
    (check (!(builtins.elem "postgresql.service" sqliteMigrate.after)) "sqlite migrate must not run after postgresql.service")
    (check (!(builtins.elem "postgresql.service" sqliteMigrate.requires)) "sqlite migrate must not require postgresql.service")
    (check (!(builtins.elem "postgresql.service" sqliteBackend.after)) "sqlite backend must not run after postgresql.service")
    (check (!(builtins.elem "postgresql.service" sqliteBackend.requires)) "sqlite backend must not require postgresql.service")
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
    (check (sqliteCfg.services.postgresql.enable == true) "postgres must stay enabled in sqlite mode")
    (check (sqliteCfg.services.postgresqlBackup.enable == false) "postgresqlBackup must be disabled in sqlite mode")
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

    (check (!(builtins.tryEval (builtins.deepSeq invalidEngineSystem.config.services.calco.database.engine true)).success) "database.engine = mysql must fail evaluation")

    (check (overridePostgresCfg.services.calco.backendPackage.drvPath == pkgs.hello.drvPath) "postgres backendPackage override ignored")
    (check (overridePostgresCfg.systemd.services.calco-migrate.serviceConfig.ExecStart == "${lib.getExe' migrationCli "sqlx"} migrate run --source ${pkgs.hello}/share/calco/migrations/postgres") "postgres backendPackage override not used by migrate")
    (check (overridePostgresCfg.systemd.services.calco-backend.serviceConfig.ExecStart == lib.getExe pkgs.hello) "postgres backendPackage override not used by backend")
    (check (overrideSqliteCfg.services.calco.backendPackage.drvPath == pkgs.hello.drvPath) "sqlite backendPackage override ignored")
    (check (overrideSqliteCfg.systemd.services.calco-migrate.serviceConfig.ExecStart == "${lib.getExe' migrationCli "sqlx"} migrate run --source ${pkgs.hello}/share/calco/migrations/sqlite") "sqlite backendPackage override not used by migrate")
    (check (overrideSqliteCfg.systemd.services.calco-backend.serviceConfig.ExecStart == lib.getExe pkgs.hello) "sqlite backendPackage override not used by backend")

    (check (bearerWithMissingSecret.config.services.calco.assistant.authentication.apiKeyFile == "/run/secrets/calco-assistant-api-key-that-does-not-exist") "bearer secret path must stay metadata")
    (check (bearerSqlite.config.services.calco.assistant.authentication.apiKeyFile == "/run/secrets/calco-assistant-api-key-that-does-not-exist") "sqlite bearer secret path must stay metadata")
    (check (header.config.services.calco.assistant.authentication.headerName == "api-key") "header auth config mismatch")
    (check (headerSqlite.config.services.calco.assistant.authentication.headerName == "api-key") "sqlite header auth config mismatch")
  ];
  evaluationCheck =
    assert builtins.all (entry: entry) evalChecks;
    pkgs.runCommand "calco-nixos-module-evaluation"
  {
    nativeBuildInputs = [ migrationCli ];
    disabledConfig = disabled.config.systemd.services.calco-backend.environment.CALCO_CONFIG_FILE;
    bearerConfig =
      bearerWithMissingSecret.config.systemd.services.calco-backend.environment.CALCO_CONFIG_FILE;
    bearerSqliteConfig =
      bearerSqlite.config.systemd.services.calco-backend.environment.CALCO_CONFIG_FILE;
    headerConfig = header.config.systemd.services.calco-backend.environment.CALCO_CONFIG_FILE;
    headerSqliteConfig =
      headerSqlite.config.systemd.services.calco-backend.environment.CALCO_CONFIG_FILE;
  }
  ''
    sqlx --version
    sqlx completions bash > /dev/null
    for config in "$disabledConfig" "$bearerConfig" "$bearerSqliteConfig" "$headerConfig" "$headerSqliteConfig"; do
      test -f "$config"
    done
    grep -q 'api_key_file = "/run/secrets/calco-assistant-api-key-that-does-not-exist"' "$bearerConfig"
    grep -q 'api_key_file = "/run/secrets/calco-assistant-api-key-that-does-not-exist"' "$bearerSqliteConfig"
    grep -q 'header_name = "api-key"' "$headerConfig"
    grep -q 'header_name = "api-key"' "$headerSqliteConfig"
    touch "$out"
  '';
in
{
  calco-nixos-module-evaluation = evaluationCheck;
  inherit (vmTests) calco-vm-postgres calco-vm-sqlite calco-vm-rollback;
}
