"""Tests for dev DB lifecycle recipes and literal helpers."""

from __future__ import annotations

import sqlite3
import tempfile
import unittest
from pathlib import Path

import support


def _dialect_forbidden(*parts: str) -> str:
    return "".join(parts)


class DevDbTests(unittest.TestCase):
    def test_dev_db_paths_ignored(self) -> None:
        with support.fresh_worktree() as wt:
            for name in ("data/calco.db", "data/calco.db-wal", "data/calco.db-shm"):
                ignore = support.run(
                    ["git", "check-ignore", "-v", name], cwd=wt
                )
                self.assertEqual(
                    ignore.returncode,
                    0,
                    f"{name} not ignored: {ignore.stdout}{ignore.stderr}",
                )
                self.assertIn(".gitignore", ignore.stdout)
            tracked = support.run(
                ["git", "ls-files", "data/calco.db*"], cwd=wt
            )
            self.assertEqual(tracked.stdout.strip(), "")
            (wt / "data").mkdir(exist_ok=True)
            for name in ("data/calco.db", "data/calco.db-wal", "data/calco.db-shm"):
                (wt / name).write_bytes(b"probe")
            status = support.run(["git", "status", "--porcelain"], cwd=wt)
            self.assertEqual(status.returncode, 0, status.stderr)
            for line in status.stdout.splitlines():
                self.assertNotIn("calco.db", line)

    def test_default_url_and_root_location(self) -> None:
        with support.fresh_worktree() as wt:
            self.assertFalse((wt / "data").exists())
            for recipe in ("migrate-backend", "dev-backend"):
                shown = support.run(["just", "--show", recipe], cwd=wt)
                self.assertEqual(shown.returncode, 0, shown.stderr)
                self.assertIn("default_database_url", shown.stdout)
            proc = support.run_just("migrate-backend", cwd=wt)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertTrue((wt / "data" / "calco.db").is_file())
            self.assertFalse((wt / "backend" / "data" / "calco.db").exists())

    def test_stale_dotenv_does_not_redirect_dev(self) -> None:
        with support.fresh_worktree() as wt:
            stale = "DATABASE_URL=postgres://calco:calco@127.0.0.1:1/calco\n"
            (wt / ".env").write_text(stale, encoding="utf-8")
            (wt / "backend" / ".env").write_text(stale, encoding="utf-8")
            proc = support.run_just("migrate-backend", cwd=wt)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            db = wt / "data" / "calco.db"
            self.assertTrue(db.is_file())
            self.assertEqual(
                support.sqlite_scalar(db, "SELECT count(*) FROM units"), 12
            )
            self.assertFalse((wt / "backend" / "data" / "calco.db").exists())
            dev_show = support.run(["just", "--show", "dev-backend"], cwd=wt)
            self.assertIn("default_database_url", dev_show.stdout)

    def _assert_fresh_schema(self, db: Path) -> None:
        conn = sqlite3.connect(str(db))
        try:
            tables = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='table' "
                    "AND name NOT LIKE 'sqlite_%'"
                ).fetchall()
            }
            for table in support.APP_TABLES:
                self.assertIn(table, tables)
            self.assertIn("_sqlx_migrations", tables)
            self.assertEqual(len(tables), 25)
            migrations = conn.execute(
                "SELECT version, description, success FROM _sqlx_migrations "
                "ORDER BY version"
            ).fetchall()
            self.assertEqual(
                migrations, [
                    (1, "baseline", 1),
                    (2, "admin profiles", 1),
                    (3, "product source url", 1),
                    (4, "custom food barcode", 1),
                ]
            )
            self.assertEqual(
                conn.execute("SELECT count(*) FROM units").fetchone()[0], 12
            )
            self.assertEqual(
                conn.execute("SELECT count(*) FROM nutrients").fetchone()[0], 26
            )
            self.assertIsNotNone(
                conn.execute(
                    "SELECT 1 FROM nutrients WHERE code='ADDED_SUGAR_G'"
                ).fetchone()
            )
            for table in ("identities", "products", "food_logs"):
                self.assertEqual(
                    conn.execute(f"SELECT count(*) FROM {table}").fetchone()[0],
                    0,
                    table,
                )
            self.assertEqual(
                conn.execute("PRAGMA integrity_check").fetchone()[0], "ok"
            )
        finally:
            conn.close()

    def test_migrate_fresh_no_docker(self) -> None:
        with support.fresh_worktree() as wt:
            env = support.clean_env(
                {
                    "DOCKER_HOST": "unix:///nonexistent/docker.sock",
                }
            )
            proc = support.run_just("migrate-backend", cwd=wt, env=env)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            db = wt / "data" / "calco.db"
            self.assertTrue(db.is_file())
            self.assertFalse((wt / "backend" / "data" / "calco.db").exists())
            self._assert_fresh_schema(db)
            info = support.run(
                [
                    "sqlx",
                    "migrate",
                    "info",
                    "--source",
                    "backend/migrations",
                    "--database-url",
                    f"sqlite://{db.resolve()}",
                ],
                cwd=wt,
                env=env,
            )
            self.assertEqual(info.returncode, 0, info.stdout + info.stderr)
            self.assertIn("1/installed", info.stdout)
            self.assertNotIn("/pending", info.stdout)

    def test_migrate_idempotent_and_preserves_data(self) -> None:
        with support.fresh_worktree() as wt:
            proc = support.run_just("migrate-backend", cwd=wt)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            db = wt / "data" / "calco.db"
            conn = sqlite3.connect(str(db))
            try:
                conn.execute(
                    "INSERT INTO units (code, name, kind, canonical_grams) "
                    "VALUES ('probe_unit', 'Probe Unit', 'count', NULL)"
                )
                conn.commit()
                before = {
                    table: conn.execute(
                        f"SELECT count(*) FROM {table}"
                    ).fetchone()[0]
                    for table in ("units", "nutrients", "identities")
                }
            finally:
                conn.close()
            rerun = support.run_just("migrate-backend", cwd=wt)
            self.assertEqual(
                rerun.returncode, 0, rerun.stdout + rerun.stderr
            )
            conn = sqlite3.connect(str(db))
            try:
                self.assertIsNotNone(
                    conn.execute(
                        "SELECT 1 FROM units WHERE code='probe_unit'"
                    ).fetchone()
                )
                for table, count in before.items():
                    self.assertEqual(
                        conn.execute(
                            f"SELECT count(*) FROM {table}"
                        ).fetchone()[0],
                        count,
                        table,
                    )
                self.assertEqual(
                    conn.execute(
                        "SELECT count(*) FROM _sqlx_migrations"
                    ).fetchone()[0],
                    4,
                )
            finally:
                conn.close()

    def test_migrate_respects_override(self) -> None:
        with support.fresh_worktree() as wt, tempfile.TemporaryDirectory(
            prefix="calco-override-"
        ) as tmp:
            data_dir = wt / "data"
            data_dir.mkdir(parents=True, exist_ok=True)
            sentinel = data_dir / "calco.db"
            sentinel.write_bytes(b"pre-existing sentinel, not sqlite")
            other = Path(tmp) / "other.db"
            env = support.clean_env(
                {"DATABASE_URL": f"sqlite://{other}?mode=rwc"}
            )
            proc = support.run_just("migrate-backend", cwd=wt, env=env)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertTrue(other.is_file())
            self.assertEqual(
                support.sqlite_scalar(other, "SELECT count(*) FROM units"), 12
            )
            self.assertEqual(
                sentinel.read_bytes(), b"pre-existing sentinel, not sqlite"
            )

    def test_db_reset_recreates_only_dev_db(self) -> None:
        with support.fresh_worktree() as wt:
            env = support.clean_env(
                {"DOCKER_HOST": "unix:///nonexistent/docker.sock"}
            )
            proc = support.run_just("migrate-backend", cwd=wt, env=env)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            db = wt / "data" / "calco.db"
            conn = sqlite3.connect(str(db))
            try:
                conn.execute(
                    "INSERT INTO units (code, name, kind, canonical_grams) "
                    "VALUES ('probe_unit', 'Probe Unit', 'count', NULL)"
                )
                conn.commit()
            finally:
                conn.close()
            for sidecar in ("calco.db-wal", "calco.db-shm"):
                (wt / "data" / sidecar).write_bytes(b"stale sidecar")
            (wt / "data" / "backups").mkdir(parents=True, exist_ok=True)
            (wt / "data" / "validation").mkdir(parents=True, exist_ok=True)
            keep_backups = wt / "data" / "backups" / "keep"
            keep_validation = wt / "data" / "validation" / "keep"
            keep_backups.write_text("keep", encoding="utf-8")
            keep_validation.write_text("keep", encoding="utf-8")
            reset = support.run_just("db-reset", cwd=wt, env=env)
            self.assertEqual(reset.returncode, 0, reset.stdout + reset.stderr)
            self._assert_fresh_schema(db)
            self.assertFalse(
                support.sqlite_scalar(
                    db, "SELECT count(*) FROM units WHERE code='probe_unit'"
                )
            )
            self.assertTrue(keep_backups.is_file())
            self.assertTrue(keep_validation.is_file())
            import shutil

            shutil.rmtree(wt / "data")
            reset_no_data = support.run_just("db-reset", cwd=wt, env=env)
            self.assertEqual(
                reset_no_data.returncode,
                0,
                reset_no_data.stdout + reset_no_data.stderr,
            )
            self._assert_fresh_schema(db)

    def test_db_reset_follows_override(self) -> None:
        with support.fresh_worktree() as wt, tempfile.TemporaryDirectory(
            prefix="calco-reset-override-"
        ) as tmp:
            dev_db = wt / "data" / "calco.db"
            dev_db.parent.mkdir(parents=True, exist_ok=True)
            dev_db.write_bytes(b"dev data")
            other = Path(tmp) / "other.db"
            other.write_bytes(b"stale, not sqlite")
            for url in (f"sqlite://{other}?mode=rwc", f"sqlite:{other}"):
                proc = support.run_just(
                    "db-reset",
                    cwd=wt,
                    env=support.clean_env({"DATABASE_URL": url}),
                )
                self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                self._assert_fresh_schema(other)
                self.assertEqual(dev_db.read_bytes(), b"dev data")

    def test_db_reset_refuses_urls_without_a_file(self) -> None:
        with support.fresh_worktree() as wt:
            dev_db = wt / "data" / "calco.db"
            dev_db.parent.mkdir(parents=True, exist_ok=True)
            dev_db.write_bytes(b"dev data")
            for url in ("sqlite::memory:", "postgres://localhost/calco", "sqlite://"):
                proc = support.run_just(
                    "db-reset",
                    cwd=wt,
                    env=support.clean_env({"DATABASE_URL": url}),
                )
                self.assertNotEqual(proc.returncode, 0, url)
                self.assertEqual(dev_db.read_bytes(), b"dev data")


class DbHelperTests(unittest.TestCase):
    def test_db_id_and_db_ts_exact_contract(self) -> None:
        with support.fresh_worktree() as wt:
            cases = [
                (
                    ["db-id", "0198c2e4-7a1b-7c3d-9e2f-112233445566"],
                    "X'0198C2E47A1B7C3D9E2F112233445566'",
                ),
                (
                    [
                        "db-id",
                        "--reverse",
                        "X'0198C2E47A1B7C3D9E2F112233445566'",
                    ],
                    "0198c2e4-7a1b-7c3d-9e2f-112233445566",
                ),
                (
                    ["db-ts", "2026-12-15T09:30:05.123456Z"],
                    "1797327005123456",
                ),
                (
                    ["db-ts", "2026-12-15T15:00:05.123456+05:30"],
                    "1797327005123456",
                ),
                (["db-ts", "2026-01-01T00:00:00Z"], "1767225600000000"),
                (["db-ts", "2026-01-01T00:00:00.5Z"], "1767225600500000"),
                (
                    ["db-ts", "--reverse", "1797327005123456"],
                    "2026-12-15T09:30:05.123456Z",
                ),
                (
                    ["db-ts", "--reverse", "1767225600000000"],
                    "2026-01-01T00:00:00.000000Z",
                ),
                (
                    ["db-id", "--reverse", "x'0198c2e47A1b7C3d9E2F112233445566'"],
                    "0198c2e4-7a1b-7c3d-9e2f-112233445566",
                ),
                (
                    ["db-id", "0198C2E4-7A1B-7C3D-9E2F-112233445566"],
                    "X'0198C2E47A1B7C3D9E2F112233445566'",
                ),
                (
                    ["db-ts", "2026-12-15T04:00:05.123456-05:30"],
                    "1797327005123456",
                ),
                (
                    ["db-ts", "2026-12-15t09:30:05.123456z"],
                    "1797327005123456",
                ),
                (
                    ["db-ts", "2026-12-15 09:30:05.123456Z"],
                    "1797327005123456",
                ),
                (
                    ["db-ts", "2026-12-15T09:30:60Z"],
                    "1797327060000000",
                ),
                (
                    ["db-ts", "2026-12-15T09:30:60.123456Z"],
                    "1797327060123456",
                ),
                (
                    ["db-ts", "2016-12-31T23:59:60Z"],
                    "1483228800000000",
                ),
                (
                    ["db-ts", "--reverse", "-1000000"],
                    "1969-12-31T23:59:59.000000Z",
                ),
                (
                    ["db-ts", "9999-12-31T23:59:59.999999Z"],
                    "253402300799999999",
                ),
                (
                    ["db-ts", "--reverse", "253402300799999999"],
                    "9999-12-31T23:59:59.999999Z",
                ),
            ]
            for args, expected in cases:
                proc = support.run_just(*args, cwd=wt)
                self.assertEqual(
                    proc.returncode,
                    0,
                    f"{args}: {proc.stdout}{proc.stderr}",
                )
                self.assertEqual(proc.stdout, expected + "\n", args)
            # Round trips.
            blob = support.run_just(
                "db-id", "0198c2e4-7a1b-7c3d-9e2f-112233445566", cwd=wt
            ).stdout.strip()
            roundtrip_uuid = support.run_just(
                "db-id", "--reverse", blob, cwd=wt
            )
            self.assertEqual(
                roundtrip_uuid.stdout, "0198c2e4-7a1b-7c3d-9e2f-112233445566\n"
            )
            ts = support.run_just(
                "db-ts", "2026-12-15T09:30:05.123456Z", cwd=wt
            ).stdout.strip()
            roundtrip_ts = support.run_just(
                "db-ts", "--reverse", ts, cwd=wt
            )
            self.assertEqual(
                roundtrip_ts.stdout, "2026-12-15T09:30:05.123456Z\n"
            )

    def test_db_id_and_db_ts_errors(self) -> None:
        invalid = [
            ["db-id"],
            ["db-id", "not-a-uuid"],
            ["db-id", "0198c2e47a1b7c3d9e2f112233445566"],
            ["db-id", "0198c2e4-7a1b-7c3d-9e2f-112233445566", "extra"],
            ["db-id", "--reverse"],
            ["db-id", "--reverse", "X'0198C2E47A1B7C3D9E2F1122334455'"],
            ["db-id", "--reverse", "0198c2e47a1b7c3d9e2f112233445566"],
            ["db-id", "--bogus", "0198c2e4-7a1b-7c3d-9e2f-112233445566"],
            ["db-ts"],
            ["db-ts", "2026-12-15T09:30:05"],
            ["db-ts", "2026-12-15T09:30:05.1234567Z"],
            ["db-ts", "2026-12-15"],
            ["db-ts", "2026-12-15T09:30:05.123456Z", "extra"],
            ["db-ts", "--reverse"],
            ["db-ts", "--reverse", "not-an-int"],
            ["db-ts", "--reverse", "1.5"],
            ["db-ts", "--reverse", "999999999999999999999999"],
            ["db-ts", "--reverse", "-999999999999999999999999"],
            ["db-ts", "2026-12-15T09:30:61Z"],
            ["db-ts", "0000-01-01T00:00:00Z"],
            ["db-ts", "0001-01-01T00:00:00+23:59"],
            ["db-ts", "--bogus", "1797327005123456"],
        ]
        with support.fresh_worktree() as wt:
            for args in invalid:
                proc = support.run_just(*args, cwd=wt)
                self.assertNotEqual(proc.returncode, 0, args)
                self.assertEqual(proc.stdout, "", args)
                self.assertNotEqual(proc.stderr.strip(), "", args)


REMOVED_RECIPES = (
    "import-dev-db",
    "check-schema-parity",
    "validation-build",
    "validation-load",
    "validation-snapshot",
    "validation-check",
    "phase6-check",
    "sqlite-migrate",
    "validation-migrate",
    "test-importers-oracle",
    "check-engine-test-parity",
    "test-backend-pg",
    "test-backend-sqlite",
    "check-backend-sqlite-sql",
)


class StaticContractTests(unittest.TestCase):
    def test_recipe_static_contract(self) -> None:
        dev_up = _dialect_forbidden("db-", "up")
        dev_wait = _dialect_forbidden("db-", "wait")
        dev_down = _dialect_forbidden("db-", "down")
        shown_dev = support.run(["just", "--show", "dev"])
        self.assertEqual(shown_dev.returncode, 0, shown_dev.stderr)
        for forbidden in (dev_up, dev_wait, dev_down, "docker compose"):
            self.assertNotIn(forbidden, shown_dev.stdout)
        shown_backend = support.run(["just", "--show", "dev-backend"])
        self.assertEqual(shown_backend.returncode, 0, shown_backend.stderr)
        self.assertIn("default_database_url", shown_backend.stdout)
        self.assertNotIn("--no-default-features", shown_backend.stdout)
        self.assertNotIn("engine-", shown_backend.stdout)
        listed = support.run(["just", "--list"])
        for removed in (dev_up, dev_wait, dev_down):
            self.assertNotRegex(
                listed.stdout, rf"(?m)^\s*{removed}\b"
            )

    def test_sqlite_only_recipes_and_build(self) -> None:
        justfile = (support.REPO_ROOT / "justfile").read_text(encoding="utf-8")
        cargo_toml = (
            support.REPO_ROOT / "backend" / "Cargo.toml"
        ).read_text(encoding="utf-8")
        for feature in ("engine-postgres", "engine-sqlite"):
            self.assertNotIn(feature, cargo_toml)
            self.assertNotIn(feature, justfile)
        self.assertNotIn("--no-default-features", justfile)
        listed = support.run(["just", "--list"])
        self.assertEqual(listed.returncode, 0, listed.stderr)
        recipes = {
            line.split()[0]
            for line in listed.stdout.splitlines()[1:]
            if line.strip()
        }
        for kept in (
            "migrate-backend",
            "test-backend",
            "test-importers-e2e",
            "db-shell",
            "db-id",
            "db-ts",
        ):
            self.assertIn(kept, recipes)
        for removed in REMOVED_RECIPES:
            self.assertNotIn(removed, recipes)


if __name__ == "__main__":
    unittest.main()
