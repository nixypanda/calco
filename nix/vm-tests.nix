{ self, nixpkgs, pkgs }:

let
  lib = nixpkgs.lib;
  system = pkgs.stdenv.hostPlatform.system;
  backendPostgres = self.packages.${system}.backend;
  backendSqlite = self.packages.${system}.backend-sqlite;

  sqlxCli = pkgs.sqlx-cli.overrideAttrs (old: {
    buildInputs = (old.buildInputs or [ ]) ++ [ pkgs.sqlite ];
  });

  client = pkgs.writeScriptBin "calco-vm-client" ''
    #!${pkgs.python3}/bin/python3
    import json
    import sys
    import urllib.error
    import urllib.request

    BASE = "http://127.0.0.1:8080"
    PASSWORD = "Calco-VM-Test-Pass-2026!"
    ADMIN = "admin"
    USER = "vmuser"


    def request(method, path, body=None, cookie=None, expected=(200,)):
        data = None
        headers = {"Accept": "application/json"}
        if cookie:
            headers["Cookie"] = cookie
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(BASE + path, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                status = resp.status
                raw = resp.read()
                set_cookies = resp.headers.get_all("Set-Cookie") or []
        except urllib.error.HTTPError as exc:
            status = exc.code
            raw = exc.read()
            set_cookies = exc.headers.get_all("Set-Cookie") or []
        parsed = None
        if raw:
            try:
                parsed = json.loads(raw.decode())
            except Exception:
                parsed = raw.decode(errors="replace")
        if status not in expected:
            raise SystemExit(f"{method} {path}: expected {expected}, got {status}: {parsed!r}")
        cookie_pair = None
        for header in set_cookies:
            pair = header.split(";", 1)[0].strip()
            if "=" in pair:
                cookie_pair = pair
                break
        return status, parsed, cookie_pair


    def login():
        _, _, cookie = request(
            "POST",
            "/api/auth/login",
            {"username": USER, "password": PASSWORD},
            expected=(200,),
        )
        if not cookie:
            raise SystemExit("login did not set a session cookie")
        return cookie


    def bootstrap_admin():
        _, _, cookie = request(
            "POST",
            "/api/auth/bootstrap/admin",
            {"username": ADMIN, "password": PASSWORD},
            expected=(201,),
        )
        if not cookie:
            raise SystemExit("bootstrap did not set a session cookie")
        _, session, _ = request("GET", "/api/auth/session", cookie=cookie, expected=(200,))
        if session.get("identity", {}).get("username") != ADMIN:
            raise SystemExit(f"admin session mismatch: {session!r}")
        return cookie


    def create_user(admin_cookie):
        body = {
            "username": USER,
            "display_name": "VM Test User",
            "initial_password": PASSWORD,
        }
        _, _, _ = request("POST", "/api/admin/users", body, cookie=admin_cookie, expected=(201,))


    def create_food(cookie, marker):
        body = {
            "name": marker,
            "brand": "VM Test Brand",
            "categories": ["vmtest"],
            "default_quantity": "1",
            "default_unit": "serving",
            "nutrients": [
                {"code": "ENERGY_KCAL", "amount_per_100g": "123.5"},
                {"code": "PROTEIN_G", "amount_per_100g": "10.25"},
                {"code": "CARBS_G", "amount_per_100g": "20.5"},
                {"code": "FAT_G", "amount_per_100g": "4.75"},
                {"code": "FIBER_G", "amount_per_100g": "3.125"},
            ],
            "servings": [{"unit": "serving", "grams_per_unit": "100"}],
        }
        _, created, _ = request("POST", "/api/foods/custom", body, cookie=cookie, expected=(201,))
        food_id = created.get("id") if isinstance(created, dict) else None
        if not food_id:
            raise SystemExit(f"custom food create response missing id: {created!r}")
        _, detail, _ = request("GET", f"/api/foods/{food_id}", cookie=cookie, expected=(200,))
        if detail.get("name") != marker:
            raise SystemExit(f"custom food detail mismatch: {detail!r}")
        _, listing, _ = request("GET", "/api/foods/custom", cookie=cookie, expected=(200,))
        names = [item.get("name") for item in listing.get("items", [])]
        if marker not in names:
            raise SystemExit(f"marker {marker!r} missing from custom foods list")
        return food_id


    def read_foods(cookie):
        _, listing, _ = request("GET", "/api/foods/custom", cookie=cookie, expected=(200,))
        return [item.get("name") for item in listing.get("items", [])]


    def bootstrap_write(marker):
        admin_cookie = bootstrap_admin()
        create_user(admin_cookie)
        cookie = login()
        status, session, _ = request("GET", "/api/auth/session", cookie=cookie, expected=(200,))
        if session.get("identity", {}).get("username") != USER:
            raise SystemExit(f"session username mismatch: {session!r}")
        unauth_status, _, _ = request(
            "GET", "/api/logs?log_date=2026-12-17", expected=(401, 403)
        )
        food_id = create_food(cookie, marker)
        print(
            json.dumps(
                {
                    "marker": marker,
                    "food_id": food_id,
                    "bootstrap_status": 201,
                    "user_status": 201,
                    "session_status": status,
                    "session_username": USER,
                    "unauth_status": unauth_status,
                    "write_status": 201,
                    "read_back": True,
                }
            )
        )


    def write_marker(marker):
        cookie = login()
        food_id = create_food(cookie, marker)
        print(json.dumps({"marker": marker, "food_id": food_id, "write_status": 201, "read_back": True}))


    def login_read(marker):
        cookie = login()
        status, session, _ = request("GET", "/api/auth/session", cookie=cookie, expected=(200,))
        if session.get("identity", {}).get("username") != USER:
            raise SystemExit(f"session username mismatch: {session!r}")
        names = read_foods(cookie)
        if marker not in names:
            raise SystemExit(f"marker {marker!r} not served by API; got {names!r}")
        print(
            json.dumps(
                {
                    "marker": marker,
                    "session_status": status,
                    "session_username": USER,
                    "found": True,
                }
            )
        )


    def login_missing(marker):
        cookie = login()
        names = read_foods(cookie)
        if marker in names:
            raise SystemExit(f"marker {marker!r} unexpectedly present")
        print(json.dumps({"marker": marker, "found": False}))


    def main(argv):
        if len(argv) != 3:
            raise SystemExit(
                "usage: calco-vm-client bootstrap-write|write-marker|login-read|login-missing MARKER"
            )
        command, marker = argv[1], argv[2]
        if command == "bootstrap-write":
            bootstrap_write(marker)
        elif command == "write-marker":
            write_marker(marker)
        elif command == "login-read":
            login_read(marker)
        elif command == "login-missing":
            login_missing(marker)
        else:
            raise SystemExit(f"unknown command: {command}")


    if __name__ == "__main__":
        main(sys.argv)
  '';

  testPackages = [
    pkgs.coreutils
    pkgs.curl
    pkgs.findutils
    pkgs.gnugrep
    pkgs.jq
    pkgs.postgresql_16
    pkgs.python3
    pkgs.sqlite
    pkgs.util-linux
    pkgs.zstd
    sqlxCli
    client
  ];

  sqlx = "${sqlxCli}/bin/sqlx";
  sqlite3 = "${pkgs.sqlite}/bin/sqlite3";
  zstd = "${pkgs.zstd}/bin/zstd";
  curl = "${pkgs.curl}/bin/curl";
  psql = "${pkgs.postgresql_16}/bin/psql";
  runuser = "${pkgs.util-linux}/bin/runuser";
  envBin = "${pkgs.coreutils}/bin/env";
  vmClient = "${client}/bin/calco-vm-client";
  migrationsSqlite = "${backendSqlite}/share/calco/migrations/sqlite";
  migrationsPostgres = "${backendPostgres}/share/calco/migrations/postgres";
  sqliteUrl = "sqlite:///var/lib/calco/calco.db";
  postgresUrl = "postgres://calco@localhost/calco?host=/run/postgresql";

  # 24 application tables (mirrors tools/sqlite_switch/pgtools.py APP_TABLES).
  appTables = [
    "identities"
    "user_profiles"
    "sessions"
    "auth_audit_events"
    "nutrients"
    "units"
    "products"
    "product_nutrients"
    "product_servings"
    "food_logs"
    "food_log_nutrients"
    "meals"
    "meal_components"
    "imports"
    "staging_products"
    "staging_product_nutrients"
    "staging_product_servings"
    "import_errors"
    "goal_target_versions"
    "diary_preferences"
    "diary_preference_meal_slots"
    "api_keys"
    "product_categories"
    "staging_product_categories"
  ];
  appTablesPy = lib.concatMapStringsSep ", " (t: "\"${t}\"") appTables;
in
{
  calco-vm-sqlite = pkgs.testers.nixosTest {
    name = "calco-vm-sqlite";
    nodes.machine =
      { ... }:
      {
        imports = [ self.nixosModules.default ];
        virtualisation.memorySize = 2048;
        environment.systemPackages = testPackages;
        services.calco = {
          enable = true;
          port = 8080;
          database = {
            engine = "sqlite";
            backupRetentionDays = 2;
          };
        };
        systemd.services.calco-backend.environment.SESSION_COOKIE_SECURE = "false";
      };
    testScript =
      { nodes, ... }:
      ''
        import hashlib
        import json
        import shlex

        SQLITE_DB = "/var/lib/calco/calco.db"
        BACKUP_DIR = "/var/backup/calco"
        BASELINE_SQL = "${backendSqlite}/share/calco/migrations/sqlite/0001_baseline.sql"
        with open(BASELINE_SQL, "rb") as baseline_handle:
            EXPECTED_MIGRATION_CHECKSUM = hashlib.sha384(baseline_handle.read()).hexdigest().upper()
        SQLITE3 = "${sqlite3}"
        ZSTD = "${zstd}"
        CURL = "${curl}"
        SQLX = "${sqlx}"
        RUNUSER = "${runuser}"
        PSQL = "${psql}"
        MIGRATIONS = "${migrationsSqlite}"
        SQLITE_URL = "${sqliteUrl}"
        CLIENT = "${vmClient}"
        MARKER_BEFORE = "VM SQLITE BEFORE BACKUP"
        MARKER_AFTER = "VM SQLITE AFTER BACKUP"

        def sqlite_query(path, sql):
            return machine.succeed(f"{SQLITE3} {path} {shlex.quote(sql)}").strip()

        def py_client(*args):
            return json.loads(machine.succeed(" ".join([CLIENT] + [shlex.quote(a) for a in args])))

        def assert_unit_enabled(name):
            status, out = machine.execute(f"systemctl is-enabled {name}")
            state = out.strip()
            assert status == 0 or state in ("enabled", "linked"), (name, status, state)

        def artifact_list():
            return sorted(
                line
                for line in machine.succeed(f"ls -1 {BACKUP_DIR}").splitlines()
                if line.endswith(".db.zst") and line.startswith("calco-")
            )

        def no_temp_files():
            leftovers = machine.succeed(
                f"find {BACKUP_DIR} -maxdepth 1 -name '.calco-backup*' -print"
            ).strip()
            assert leftovers == "", f"temporary backup files left behind: {leftovers!r}"

        machine.wait_for_unit("multi-user.target")

        # Postgres remains configured and running (rollback window) even in sqlite mode.
        machine.wait_for_unit("postgresql.service")
        machine.succeed("test -d /var/lib/postgresql")
        machine.succeed(
            f"{RUNUSER} -u postgres -- {PSQL} -d calco -X -q -A -t -c 'SELECT 1'"
        ).strip()

        with subtest("start + migrate"):
            machine.wait_for_unit("calco-backend.service")
            machine.wait_until_succeeds(
                f"{CURL} -fsS http://127.0.0.1:8080/api/health | grep -qx ok", timeout=120
            )
            assert machine.succeed(
                "systemctl show calco-migrate.service -p ExecMainStatus --value"
            ).strip() == "0"
            assert machine.succeed(
                "systemctl show calco-migrate.service -p ActiveState --value"
            ).strip() == "active"
            before = machine.succeed("systemctl show calco-migrate.service -p Before --value")
            assert "calco-backend.service" in before, before
            migrate_env = machine.succeed("systemctl show calco-migrate.service -p Environment --value")
            assert f"DATABASE_URL={SQLITE_URL}" in migrate_env, migrate_env
            backend_env = machine.succeed("systemctl show calco-backend.service -p Environment --value")
            assert f"DATABASE_URL={SQLITE_URL}" in backend_env, backend_env
            assert "postgresql.service" not in machine.succeed(
                "systemctl show calco-migrate.service -p After --value"
            )
            assert "postgresql.service" not in machine.succeed(
                "systemctl show calco-migrate.service -p Requires --value"
            )
            migrate_unit = machine.succeed("systemctl cat calco-migrate.service")
            assert f"--source {MIGRATIONS}" in migrate_unit, migrate_unit

            info = machine.succeed(
                f"{SQLX} migrate info --source {MIGRATIONS} --database-url {SQLITE_URL}"
            )
            assert "1/installed baseline" in info, info
            assert "pending" not in info.lower(), info

            dir_stat = machine.succeed("stat -c '%U %G %a' /var/lib/calco").strip()
            assert dir_stat.split() == ["calco", "calco", "750"], dir_stat
            db_stat = machine.succeed(f"stat -c '%U %G %a' {SQLITE_DB}").strip()
            assert db_stat.split() == ["calco", "calco", "600"], db_stat

            mig_rows = sqlite_query(
                SQLITE_DB,
                "SELECT version, description, success, length(checksum), hex(checksum) FROM _sqlx_migrations ORDER BY version",
            )
            assert mig_rows.splitlines() == [
                f"1|baseline|1|48|{EXPECTED_MIGRATION_CHECKSUM}"
            ], mig_rows
            strict_tables = int(
                sqlite_query(
                    SQLITE_DB,
                    "SELECT count(*) FROM sqlite_master WHERE type='table' AND sql LIKE '%STRICT%'",
                )
            )
            assert strict_tables == 24, strict_tables
            assert sqlite_query(SQLITE_DB, "PRAGMA journal_mode").lower() == "wal"

            counts_before = sqlite_query(
                SQLITE_DB,
                "SELECT (SELECT count(*) FROM units), (SELECT count(*) FROM nutrients), (SELECT count(*) FROM products)",
            )
            machine.succeed("systemctl restart calco-migrate.service")
            assert machine.succeed(
                "systemctl show calco-migrate.service -p ExecMainStatus --value"
            ).strip() == "0"
            assert sqlite_query(
                SQLITE_DB,
                "SELECT version, description, success, length(checksum), hex(checksum) FROM _sqlx_migrations ORDER BY version",
            ).splitlines() == [f"1|baseline|1|48|{EXPECTED_MIGRATION_CHECKSUM}"]
            assert sqlite_query(
                SQLITE_DB,
                "SELECT (SELECT count(*) FROM units), (SELECT count(*) FROM nutrients), (SELECT count(*) FROM products)",
            ) == counts_before
            info_again = machine.succeed(
                f"{SQLX} migrate info --source {MIGRATIONS} --database-url {SQLITE_URL}"
            )
            assert "1/installed baseline" in info_again and "pending" not in info_again.lower()

        with subtest("authenticated API write and persistence"):
            result = py_client("bootstrap-write", MARKER_BEFORE)
            assert result["session_username"] == "vmuser", result
            assert result["unauth_status"] in (401, 403), result
            assert result["write_status"] == 201 and result["read_back"] is True, result
            wal_ok = machine.execute("test -e /var/lib/calco/calco.db-wal")[0] == 0
            shm_ok = machine.execute("test -e /var/lib/calco/calco.db-shm")[0] == 0
            if not (wal_ok and shm_ok):
                print(machine.succeed("ls -la /var/lib/calco"))
                print(machine.succeed("journalctl -u calco-backend -n 50 --no-pager"))
            assert wal_ok and shm_ok, (wal_ok, shm_ok)
            assert sqlite_query(SQLITE_DB, "PRAGMA journal_mode").lower() == "wal"
            count = int(
                sqlite_query(SQLITE_DB, f"SELECT count(*) FROM products WHERE name='{MARKER_BEFORE}'")
            )
            assert count == 1, count

        with subtest("sqlite backend works with postgres stopped"):
            machine.succeed("systemctl stop postgresql.service")
            assert machine.succeed("systemctl show postgresql.service -p LoadState --value").strip() == "loaded"
            machine.succeed("systemctl restart calco-backend.service")
            machine.wait_until_succeeds(
                f"{CURL} -fsS http://127.0.0.1:8080/api/health | grep -qx ok", timeout=120
            )
            assert py_client("login-read", MARKER_BEFORE)["found"] is True
            assert int(
                sqlite_query(SQLITE_DB, f"SELECT count(*) FROM products WHERE name='{MARKER_BEFORE}'")
            ) == 1

        with subtest("sqlite backup timer and artifact"):
            assert_unit_enabled("calco-backup.timer")
            assert machine.succeed("systemctl is-active calco-backup.timer").strip() == "active"
            timer_text = machine.succeed("systemctl cat calco-backup.timer")
            assert "02:00:00" in timer_text, timer_text
            assert "Persistent=true" in timer_text, timer_text
            machine.succeed("systemctl start calco-backup.service")
            assert machine.succeed(
                "systemctl show calco-backup.service -p ExecMainStatus --value"
            ).strip() == "0"
            artifacts = artifact_list()
            assert len(artifacts) == 1, artifacts
            artifact = f"{BACKUP_DIR}/{artifacts[0]}"
            stat_out = machine.succeed(f"stat -c '%U %G %a' {artifact}").strip()
            assert stat_out.split() == ["calco", "calco", "600"], stat_out
            machine.succeed(f"{ZSTD} -t {artifact}")

            # Documented restore steps into a scratch path.
            machine.succeed("rm -rf /root/calco-restore && mkdir -p /root/calco-restore")
            machine.succeed(f"{ZSTD} -dc {artifact} > /root/calco-restore/calco.db")
            assert sqlite_query("/root/calco-restore/calco.db", "PRAGMA integrity_check") == "ok"
            assert sqlite_query("/root/calco-restore/calco.db", "PRAGMA foreign_key_check") == ""
            assert sqlite_query(
                "/root/calco-restore/calco.db", "SELECT version, success FROM _sqlx_migrations"
            ) == "1|1"
            assert int(
                sqlite_query(
                    "/root/calco-restore/calco.db",
                    f"SELECT count(*) FROM products WHERE name='{MARKER_BEFORE}'",
                )
            ) == 1

            # Write after the backup; the restored artifact must not contain it.
            py_client("write-marker", MARKER_AFTER)
            assert int(
                sqlite_query(SQLITE_DB, f"SELECT count(*) FROM products WHERE name='{MARKER_AFTER}'")
            ) == 1
            assert int(
                sqlite_query(
                    "/root/calco-restore/calco.db",
                    f"SELECT count(*) FROM products WHERE name='{MARKER_AFTER}'",
                )
            ) == 0
            no_temp_files()

        with subtest("backup retention"):
            now_epoch = int(machine.succeed("date -u +%s").strip())
            recent_stamp = machine.succeed("date -u -d '1 hour ago' +%Y%m%d-%H%M%S").strip()
            recent_file = f"{BACKUP_DIR}/calco-{recent_stamp}.db.zst"
            aged_both = f"{BACKUP_DIR}/calco-20200101-000000.db.zst"
            aged_name = f"{BACKUP_DIR}/calco-20200102-000000.db.zst"
            aged_mtime = f"{BACKUP_DIR}/calco-{machine.succeed('date -u +%Y%m%d').strip()}-000001.db.zst"
            future_dated = f"{BACKUP_DIR}/calco-20991231-235959.db.zst"
            unrelated = f"{BACKUP_DIR}/notes.txt"
            for path, content in (
                (aged_both, "aged both"),
                (aged_name, "aged name"),
                (aged_mtime, "aged mtime"),
                (future_dated, "future-dated old mtime"),
                (recent_file, "recent pattern"),
                (unrelated, "unrelated"),
            ):
                machine.succeed(
                    f"printf '%s' {shlex.quote(content)} > {path} && chown calco:calco {path} && chmod 600 {path}"
                )
            machine.succeed(f"touch -d '2020-01-01 00:00:00 UTC' {aged_both}")
            machine.succeed(f"touch -d '2020-01-01 00:00:00 UTC' {aged_mtime}")
            machine.succeed(f"touch -d '2020-01-01 00:00:00 UTC' {future_dated}")
            before_retention = artifact_list()
            machine.succeed("systemctl start calco-backup.service")
            assert machine.succeed(
                "systemctl show calco-backup.service -p ExecMainStatus --value"
            ).strip() == "0"
            after_retention = artifact_list()
            new_entries = [name for name in after_retention if name not in before_retention]
            assert len(new_entries) == 1, (before_retention, after_retention)
            for gone in (aged_both, aged_name, aged_mtime, future_dated):
                assert not machine.succeed(f"test -e {gone} && echo yes || true").strip(), gone
            assert machine.succeed(f"test -f {recent_file} && echo yes").strip() == "yes"
            assert machine.succeed(f"test -f {unrelated} && echo yes").strip() == "yes"
            assert machine.succeed(
                f"test -f {BACKUP_DIR}/{new_entries[0]} && echo yes"
            ).strip() == "yes"
            no_temp_files()
            machine.succeed(f"{ZSTD} -t {BACKUP_DIR}/{new_entries[0]}")

        with subtest("backup failure safety"):
            machine.succeed("systemctl stop calco-backend.service")
            machine.succeed(
                "for f in calco.db calco.db-wal calco.db-shm; do "
                "if [ -e /var/lib/calco/$f ]; then mv /var/lib/calco/$f /var/lib/calco/$f.saved; fi; done"
            )
            machine.succeed(
                f"printf 'not a sqlite database' > {SQLITE_DB} && chown calco:calco {SQLITE_DB} && chmod 600 {SQLITE_DB}"
            )
            before_failure = artifact_list()
            machine.fail("systemctl start calco-backup.service")
            status = machine.succeed(
                "systemctl show calco-backup.service -p ExecMainStatus --value"
            ).strip()
            assert status not in ("0", ""), status
            assert artifact_list() == before_failure, (before_failure, artifact_list())
            no_temp_files()
            machine.succeed(
                f"rm -f {SQLITE_DB} && "
                "for f in calco.db calco.db-wal calco.db-shm; do "
                "if [ -e /var/lib/calco/$f.saved ]; then mv /var/lib/calco/$f.saved /var/lib/calco/$f; fi; done"
            )
            machine.succeed("systemctl reset-failed calco-backup.service")
            machine.succeed("systemctl start calco-backend.service")
            machine.wait_until_succeeds(
                f"{CURL} -fsS http://127.0.0.1:8080/api/health | grep -qx ok", timeout=120
            )
            assert py_client("login-read", MARKER_AFTER)["found"] is True

        with subtest("documented restore into live path"):
            latest = artifact_list()
            # Restore the first (pre-MARKER_AFTER) artifact from the test run is
            # not tracked by name; use the current newest backup but verify the
            # documented steps work and data remains readable.
            target = f"{BACKUP_DIR}/{latest[-1]}"
            machine.succeed("systemctl stop calco-backend.service")
            machine.succeed("rm -f /var/lib/calco/calco.db-wal /var/lib/calco/calco.db-shm")
            machine.succeed(f"{ZSTD} -dc {target} > /var/lib/calco/calco.db.restore")
            assert sqlite_query("/var/lib/calco/calco.db.restore", "PRAGMA integrity_check") == "ok"
            machine.succeed("chown calco:calco /var/lib/calco/calco.db.restore")
            machine.succeed("chmod 0600 /var/lib/calco/calco.db.restore")
            machine.succeed("mv /var/lib/calco/calco.db.restore /var/lib/calco/calco.db")
            machine.succeed("systemctl start calco-backend.service")
            machine.wait_until_succeeds(
                f"{CURL} -fsS http://127.0.0.1:8080/api/health | grep -qx ok", timeout=120
            )
            assert py_client("login-read", MARKER_AFTER)["found"] is True
            assert sqlite_query(SQLITE_DB, "PRAGMA integrity_check") == "ok"

        with subtest("sqlite effective DATABASE_URL ExecStartPre guard"):
            for unit in ("calco-backend.service", "calco-migrate.service"):
                unit_text = machine.succeed(f"systemctl cat {unit}")
                assert "DATABASE_URL" in unit_text and SQLITE_URL in unit_text, unit_text
                machine.succeed(f"mkdir -p /run/systemd/system/{unit}.d")
                machine.succeed(
                    f"printf '[Service]\nEnvironmentFile=/run/calco-bad.env\n' "
                    f"> /run/systemd/system/{unit}.d/override.conf"
                )
            machine.succeed(
                "printf 'DATABASE_URL=postgres://wrong@localhost/wrong\n' > /run/calco-bad.env"
            )
            machine.succeed("systemctl daemon-reload")
            machine.fail("systemctl restart calco-backend.service")
            machine.fail("systemctl restart calco-migrate.service")
            machine.succeed(
                "rm -rf /run/systemd/system/calco-backend.service.d "
                "/run/systemd/system/calco-migrate.service.d /run/calco-bad.env"
            )
            machine.succeed("systemctl daemon-reload")
            machine.succeed("systemctl reset-failed calco-backend.service calco-migrate.service")
            machine.succeed("systemctl start calco-migrate.service")
            machine.succeed("systemctl start calco-backend.service")
            machine.wait_until_succeeds(
                f"{CURL} -fsS http://127.0.0.1:8080/api/health | grep -qx ok", timeout=120
            )

        # No SQLite unit/backup touched /var/backup/postgresql.
        assert machine.execute("test -e /var/backup/postgresql")[0] != 0
      '';
  };

  calco-vm-postgres = pkgs.testers.nixosTest {
    name = "calco-vm-postgres";
    nodes.machine =
      { config, lib, ... }:
      {
        imports = [ self.nixosModules.default ];
        virtualisation.memorySize = 2048;
        environment.systemPackages = testPackages;
        services.calco = {
          enable = true;
          port = 8080;
          database.engine = "postgres";
        };
        systemd.services.calco-backend.environment.SESSION_COOKIE_SECURE = "false";
        # Fresh-VM harness ordering: NixOS creates ensureUsers/ensureDatabases in
        # postgresql-setup.service after postgresql.service. The production
        # module output is intentionally unchanged (see Phase 9 report); wait
        # for role/database setup in the VM test so migration does not race it.
        systemd.services.calco-migrate = lib.mkIf (config.services.calco.database.engine == "postgres") {
          after = [ "postgresql-setup.service" ];
          requires = [ "postgresql-setup.service" ];
        };
      };
    testScript =
      { nodes, ... }:
      ''
        import json
        import shlex

        SQLITE3 = "${sqlite3}"
        ZSTD = "${zstd}"
        CURL = "${curl}"
        SQLX = "${sqlx}"
        RUNUSER = "${runuser}"
        PSQL = "${psql}"
        ENV = "${envBin}"
        MIGRATIONS = "${migrationsPostgres}"
        PG_URL = "${postgresUrl}"
        CLIENT = "${vmClient}"
        MARKER = "VM POSTGRES MARKER"

        def pg_query(sql):
            return machine.succeed(
                f"{RUNUSER} -u postgres -- {ENV} PGOPTIONS='-c default_transaction_read_only=on' "
                f"{PSQL} -d calco -X -q -A -t -v ON_ERROR_STOP=1 -c {shlex.quote(sql)}"
            ).strip()

        def py_client(*args):
            return json.loads(machine.succeed(" ".join([CLIENT] + [shlex.quote(a) for a in args])))

        def assert_unit_enabled(name):
            status, out = machine.execute(f"systemctl is-enabled {name}")
            state = out.strip()
            assert status == 0 or state in ("enabled", "linked"), (name, status, state)

        machine.wait_for_unit("multi-user.target")
        machine.wait_for_unit("postgresql.service")
        machine.succeed("test -d /var/lib/postgresql")

        with subtest("start + migrate"):
            machine.wait_for_unit("calco-backend.service")
            machine.wait_until_succeeds(
                f"{CURL} -fsS http://127.0.0.1:8080/api/health | grep -qx ok", timeout=120
            )
            assert machine.succeed(
                "systemctl show calco-migrate.service -p ExecMainStatus --value"
            ).strip() == "0"
            migrate_env = machine.succeed("systemctl show calco-migrate.service -p Environment --value")
            assert f"DATABASE_URL={PG_URL}" in migrate_env, migrate_env
            backend_env = machine.succeed("systemctl show calco-backend.service -p Environment --value")
            assert f"DATABASE_URL={PG_URL}" in backend_env, backend_env
            after = machine.succeed("systemctl show calco-migrate.service -p After --value")
            requires = machine.succeed("systemctl show calco-migrate.service -p Requires --value")
            assert "postgresql.service" in after, after
            assert "postgresql.service" in requires, requires
            migrate_unit = machine.succeed("systemctl cat calco-migrate.service")
            assert f"--source {MIGRATIONS}" in migrate_unit, migrate_unit

            info = machine.succeed(
                f"{RUNUSER} -u calco -- {SQLX} migrate info --source {MIGRATIONS} "
                f"--database-url {shlex.quote(PG_URL)}"
            )
            assert "installed" in info, info
            assert "pending" not in info.lower(), info

            mig_rows = pg_query(
                "SELECT version, description, success FROM _sqlx_migrations ORDER BY version"
            )
            assert mig_rows, "no _sqlx_migrations rows"
            counts_before = pg_query(
                "SELECT (SELECT count(*) FROM units), (SELECT count(*) FROM nutrients), (SELECT count(*) FROM products)"
            )
            machine.succeed("systemctl restart calco-migrate.service")
            assert machine.succeed(
                "systemctl show calco-migrate.service -p ExecMainStatus --value"
            ).strip() == "0"
            assert pg_query(
                "SELECT version, description, success FROM _sqlx_migrations ORDER BY version"
            ) == mig_rows
            assert pg_query(
                "SELECT (SELECT count(*) FROM units), (SELECT count(*) FROM nutrients), (SELECT count(*) FROM products)"
            ) == counts_before

        with subtest("authenticated API write persists in Postgres"):
            result = py_client("bootstrap-write", MARKER)
            assert result["session_username"] == "vmuser", result
            assert result["unauth_status"] in (401, 403), result
            assert result["write_status"] == 201 and result["read_back"] is True, result
            assert int(pg_query(f"SELECT count(*) FROM products WHERE name='{MARKER}'")) == 1
            machine.succeed("systemctl restart calco-backend.service")
            machine.wait_until_succeeds(
                f"{CURL} -fsS http://127.0.0.1:8080/api/health | grep -qx ok", timeout=120
            )
            assert py_client("login-read", MARKER)["found"] is True
            assert int(pg_query(f"SELECT count(*) FROM products WHERE name='{MARKER}'")) == 1

        with subtest("postgresqlBackup configured, no sqlite backup"):
            assert machine.execute("test -e /etc/systemd/system/calco-backup.timer")[0] != 0
            assert machine.execute("systemctl is-enabled calco-backup.timer")[0] != 0
            assert machine.execute("test -e /etc/systemd/system/calco-backup.service")[0] != 0
            assert_unit_enabled("postgresqlBackup-calco.timer")
            assert machine.succeed("systemctl is-active postgresqlBackup-calco.timer").strip() == "active"
            timer_text = machine.succeed("systemctl cat postgresqlBackup-calco.timer")
            assert "02:00:00" in timer_text, timer_text
            machine.succeed("systemctl start postgresqlBackup-calco.service")
            assert machine.succeed(
                "systemctl show postgresqlBackup-calco.service -p ExecMainStatus --value"
            ).strip() == "0"
            artifact = "/var/backup/postgresql/calco.sql.zstd"
            stat_out = machine.succeed(f"stat -c '%U %G %a' {artifact}").strip()
            assert stat_out.split() == ["postgres", "postgres", "600"], stat_out
            machine.succeed(f"{ZSTD} -t {artifact}")
            dump_text = machine.succeed(f"{ZSTD} -dc {artifact} | grep -a -c {shlex.quote(MARKER)}")
            assert int(dump_text) >= 1, dump_text
            # A second backup rotates the current file to .prev.
            machine.succeed("systemctl start postgresqlBackup-calco.service")
            prev = "/var/backup/postgresql/calco.prev.sql.zstd"
            assert machine.succeed(f"test -f {prev} && echo yes").strip() == "yes"
            machine.succeed(f"{ZSTD} -t {prev}")
            assert machine.execute("test -e /var/backup/calco")[0] != 0
            assert int(pg_query(f"SELECT count(*) FROM products WHERE name='{MARKER}'")) == 1
      '';
  };

  calco-vm-rollback = pkgs.testers.nixosTest {
    name = "calco-vm-rollback";
    nodes.machine =
      { config, lib, ... }:
      {
        imports = [ self.nixosModules.default ];
        virtualisation.memorySize = 2048;
        environment.systemPackages = testPackages;
        services.calco = {
          enable = true;
          port = 8080;
          database.engine = "postgres";
        };
        systemd.services.calco-backend.environment.SESSION_COOKIE_SECURE = "false";
        # Test-only fresh-VM ordering override for the pre-existing
        # postgresql-setup.service race; production module default unchanged.
        systemd.services.calco-migrate = lib.mkIf (config.services.calco.database.engine == "postgres") {
          after = [ "postgresql-setup.service" ];
          requires = [ "postgresql-setup.service" ];
        };
        specialisation.sqlite.configuration = {
          services.calco.database.engine = lib.mkForce "sqlite";
        };
      };
    testScript =
      { nodes, ... }:
      let
        baseToplevel = "${nodes.machine.system.build.toplevel}";
        sqliteToplevel = "${nodes.machine.system.build.toplevel}/specialisation/sqlite";
      in
      ''
        import json
        import shlex

        SQLITE_DB = "/var/lib/calco/calco.db"
        SQLITE3 = "${sqlite3}"
        CURL = "${curl}"
        RUNUSER = "${runuser}"
        PSQL = "${psql}"
        ENV = "${envBin}"
        CLIENT = "${vmClient}"
        PG_URL = "${postgresUrl}"
        SQLITE_URL = "${sqliteUrl}"
        BASE_TOPLEVEL = "${baseToplevel}"
        SQLITE_TOPLEVEL = "${sqliteToplevel}"
        MARKER_PG = "VM POSTGRES ROLLBACK MARKER"
        MARKER_SQLITE = "VM SQLITE ROLLBACK MARKER"
        APP_TABLES = [ ${appTablesPy} ]

        def sqlite_query(sql):
            return machine.succeed(f"{SQLITE3} {SQLITE_DB} {shlex.quote(sql)}").strip()

        def pg_query(sql):
            return machine.succeed(
                f"{RUNUSER} -u postgres -- {ENV} PGOPTIONS='-c default_transaction_read_only=on' "
                f"{PSQL} -d calco -X -q -A -t -v ON_ERROR_STOP=1 -c {shlex.quote(sql)}"
            ).strip()

        def pg_migrations():
            return pg_query(
                "SELECT version, description, success, encode(checksum,'hex') FROM _sqlx_migrations ORDER BY version"
            )

        def pg_counts():
            parts = [
                f"SELECT '{table}', count(*) FROM {table}" for table in APP_TABLES
            ]
            return pg_query(" UNION ALL ".join(parts) + " ORDER BY 1")

        def pg_backup_snapshot():
            return machine.succeed(
                "stat -c '%n %s %Y %a' /var/backup/postgresql/* && sha256sum /var/backup/postgresql/*"
            ).strip()

        def py_client(*args):
            return json.loads(machine.succeed(" ".join([CLIENT] + [shlex.quote(a) for a in args])))

        def wait_backend():
            machine.wait_for_unit("calco-backend.service")
            machine.wait_until_succeeds(
                f"{CURL} -fsS http://127.0.0.1:8080/api/health | grep -qx ok", timeout=120
            )

        machine.wait_for_unit("multi-user.target")
        machine.wait_for_unit("postgresql.service")

        with subtest("postgres start, migrate, marker"):
            wait_backend()
            assert machine.succeed(
                "systemctl show calco-migrate.service -p ExecMainStatus --value"
            ).strip() == "0"
            env_text = machine.succeed("systemctl show calco-backend.service -p Environment --value")
            assert f"DATABASE_URL={PG_URL}" in env_text, env_text
            result = py_client("bootstrap-write", MARKER_PG)
            assert result["session_username"] == "vmuser", result
            assert result["write_status"] == 201 and result["read_back"] is True, result
            assert int(pg_query(f"SELECT count(*) FROM products WHERE name='{MARKER_PG}'")) == 1
            migrations_step1 = pg_migrations()
            counts_step1 = pg_counts()
            machine.succeed("test -d /var/lib/postgresql")
            machine.succeed("systemctl start postgresqlBackup-calco.service")
            backups_step1 = pg_backup_snapshot()
            assert "calco.sql.zstd" in backups_step1
            assert machine.succeed("systemctl is-active postgresql.service").strip() == "active"

        with subtest("switch to sqlite"):
            machine.succeed(f"{SQLITE_TOPLEVEL}/bin/switch-to-configuration test")
            wait_backend()
            env_text = machine.succeed("systemctl show calco-backend.service -p Environment --value")
            assert f"DATABASE_URL={SQLITE_URL}" in env_text, env_text
            assert machine.succeed(
                "systemctl show calco-migrate.service -p ExecMainStatus --value"
            ).strip() == "0"
            machine.succeed(f"test -f {SQLITE_DB}")
            assert sqlite_query("SELECT version, description, success FROM _sqlx_migrations") == "1|baseline|1"
            assert machine.succeed("systemctl is-active postgresql.service").strip() == "active"
            machine.succeed("test -d /var/lib/postgresql")
            assert pg_migrations() == migrations_step1
            assert pg_counts() == counts_step1
            assert int(pg_query(f"SELECT count(*) FROM products WHERE name='{MARKER_PG}'")) == 1
            assert pg_backup_snapshot() == backups_step1

        with subtest("sqlite-only write"):
            result = py_client("bootstrap-write", MARKER_SQLITE)
            assert result["session_username"] == "vmuser", result
            assert result["write_status"] == 201 and result["read_back"] is True, result
            assert int(
                sqlite_query(f"SELECT count(*) FROM products WHERE name='{MARKER_SQLITE}'")
            ) == 1
            assert py_client("login-read", MARKER_SQLITE)["found"] is True
            assert int(pg_query(f"SELECT count(*) FROM products WHERE name='{MARKER_SQLITE}'")) == 0

        with subtest("switch back to postgres"):
            machine.succeed(f"{BASE_TOPLEVEL}/bin/switch-to-configuration test")
            wait_backend()
            env_text = machine.succeed("systemctl show calco-backend.service -p Environment --value")
            assert f"DATABASE_URL={PG_URL}" in env_text, env_text
            assert machine.succeed(
                "systemctl show calco-migrate.service -p ExecMainStatus --value"
            ).strip() == "0"
            assert pg_migrations() == migrations_step1
            assert pg_counts() == counts_step1
            assert py_client("login-read", MARKER_PG)["found"] is True
            assert py_client("login-missing", MARKER_SQLITE)["found"] is False
            machine.succeed(f"test -f {SQLITE_DB}")
            assert int(
                sqlite_query(f"SELECT count(*) FROM products WHERE name='{MARKER_SQLITE}'")
            ) == 1

            machine.succeed("systemctl restart calco-backend.service")
            wait_backend()
            assert machine.succeed(
                "systemctl show calco-migrate.service -p ExecMainStatus --value"
            ).strip() == "0"
            assert pg_migrations() == migrations_step1
            assert py_client("login-read", MARKER_PG)["found"] is True
      '';
  };
}
