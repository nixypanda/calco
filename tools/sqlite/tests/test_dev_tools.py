"""Tests for Phase 8 dev DB lifecycle recipes and literal helpers."""

from __future__ import annotations

import os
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
                self.assertIn("sqlite://data/calco.db?mode=rwc", shown.stdout)
            proc = support.run_just("migrate-backend", cwd=wt)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertTrue((wt / "data" / "calco.db").is_file())
            self.assertFalse((wt / "backend" / "data" / "calco.db").exists())

    def test_non_sqlite_database_url_refused(self) -> None:
        with support.fresh_worktree() as wt, tempfile.TemporaryDirectory(
            prefix="calco-dev-guard-"
        ) as tmp:
            base = Path(tmp)
            stub_dir = base / "bin"
            stub_dir.mkdir()
            marker = base / "invoked"
            for name in ("sqlx", "cargo"):
                stub = stub_dir / name
                stub.write_text(
                    '#!/bin/sh\ntouch "$MARKER"\nexit 0\n', encoding="utf-8"
                )
                stub.chmod(0o755)
            env = support.clean_env(
                {
                    "DATABASE_URL": (
                        "postgres://calco:calco@127.0.0.1:1/calco"
                    ),
                    "PATH": f"{stub_dir}:{os.environ['PATH']}",
                    "MARKER": str(marker),
                }
            )
            migrate = support.run_just("migrate-backend", cwd=wt, env=env)
            self.assertNotEqual(migrate.returncode, 0)
            self.assertIn("sqlite:", migrate.stderr)
            self.assertFalse(marker.exists(), "sqlx was invoked")
            self.assertFalse((wt / "data" / "calco.db").exists())

            data_dir = wt / "data"
            data_dir.mkdir(parents=True, exist_ok=True)
            sentinel = data_dir / "calco.db"
            sentinel.write_bytes(b"keep")
            reset = support.run_just("db-reset", cwd=wt, env=env)
            self.assertNotEqual(reset.returncode, 0)
            self.assertIn("sqlite:", reset.stderr)
            self.assertFalse(marker.exists(), "sqlx was invoked by db-reset")
            self.assertEqual(sentinel.read_bytes(), b"keep")

            dev_backend = support.run_just("dev-backend", cwd=wt, env=env)
            self.assertNotEqual(dev_backend.returncode, 0)
            self.assertIn("sqlite:", dev_backend.stderr)
            self.assertFalse(marker.exists(), "cargo was invoked")

            ok_db = base / "ok.db"
            env_ok = support.clean_env(
                {"DATABASE_URL": f"sqlite://{ok_db}?mode=rwc"}
            )
            ok = support.run_just("migrate-backend", cwd=wt, env=env_ok)
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
            self.assertEqual(
                support.sqlite_scalar(ok_db, "SELECT count(*) FROM units"), 12
            )
            self.assertEqual(sentinel.read_bytes(), b"keep")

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
            self.assertIn(
                "sqlite://data/calco.db?mode=rwc", dev_show.stdout
            )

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
            self.assertEqual(migrations, [(1, "baseline", 1)])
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
                    "backend/migrations/sqlite",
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
                    1,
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
        self.assertIn(
            "--no-default-features --features engine-sqlite",
            shown_backend.stdout,
        )
        self.assertIn(
            "sqlite://data/calco.db?mode=rwc", shown_backend.stdout
        )
        listed = support.run(["just", "--list"])
        for removed in (dev_up, dev_wait, dev_down):
            self.assertNotRegex(
                listed.stdout, rf"(?m)^\s*{removed}\b"
            )

    def test_preserved_recipes_and_default_engine(self) -> None:
        justfile = (support.REPO_ROOT / "justfile").read_text(encoding="utf-8")
        cargo_toml = (
            support.REPO_ROOT / "backend" / "Cargo.toml"
        ).read_text(encoding="utf-8")
        self.assertIn('default = ["engine-postgres"]', cargo_toml)
        preserved = [
            "test-backend-pg",
            "test-backend-sqlite",
            "test-backend",
            "check-engine-test-parity",
            "check-schema-parity",
            "validation-build",
            "validation-load",
            "validation-snapshot",
            "validation-check",
            "validation-migrate",
            "phase6-check",
            "sqlite-migrate",
            "test-importers-e2e",
        ]
        listed = support.run(["just", "--list"]).stdout
        for recipe in preserved:
            self.assertIn(recipe, listed)
        self.assertIn(
            "cargo test --manifest-path backend/Cargo.toml --locked\n",
            justfile,
        )
        self.assertIn(
            "cargo test --manifest-path backend/Cargo.toml --locked "
            "--no-default-features --features engine-sqlite",
            justfile,
        )
        self.assertRegex(
            justfile,
            r"(?m)^test-backend:\n\s+just test-backend-pg\n\s+just test-backend-sqlite$",
        )
        self.assertIn(
            "python3 backend/scripts/check_engine_test_parity.py", justfile
        )
        for value in (
            "calco_validation",
            "migrations/sqlite",
            "data/validation",
            "3101",
        ):
            self.assertIn(value, justfile)
        # Only the validation database URL may appear in recipe bodies.
        self.assertNotIn("postgres://calco:calco@localhost:5432/calco\"", justfile)
        self.assertTrue((support.REPO_ROOT / "docker-compose.yml").is_file())
        # Parallel Phase 9 may change packaging; the default build recipe stays
        # the default-feature build.
        build_line = next(
            line
            for line in justfile.splitlines()
            if "cargo build --manifest-path backend/Cargo.toml" in line
        )
        self.assertNotIn("--no-default-features", build_line)

    def test_preserved_recipe_bodies_match_head(self) -> None:
        def parse_recipes(text: str) -> dict[str, str]:
            recipes: dict[str, str] = {}
            lines = text.splitlines()
            index = 0
            while index < len(lines):
                line = lines[index]
                if (
                    not line.startswith((" ", "\t", "#", "["))
                    and ":" in line
                    and not line.startswith("set ")
                ):
                    name = line.split(":", 1)[0].split()[0]
                    body: list[str] = []
                    cursor = index + 1
                    while cursor < len(lines) and lines[cursor].startswith(
                        (" ", "\t")
                    ):
                        body.append(lines[cursor])
                        cursor += 1
                    recipes[name] = "\n".join(body)
                    index = cursor
                else:
                    index += 1
            return recipes

        head = support.run(
            ["git", "show", "HEAD:justfile"], cwd=support.REPO_ROOT
        )
        self.assertEqual(head.returncode, 0, head.stderr)
        head_recipes = parse_recipes(head.stdout)
        current = (support.REPO_ROOT / "justfile").read_text(encoding="utf-8")
        current_recipes = parse_recipes(current)
        preserved = (
            "test-backend-pg",
            "test-backend-sqlite",
            "test-backend",
            "check-engine-test-parity",
            "check-schema-parity",
            "validation-build",
            "validation-load",
            "validation-snapshot",
            "validation-check",
            "validation-migrate",
            "phase6-check",
            "sqlite-migrate",
            "test-importers-e2e",
        )
        for name in preserved:
            self.assertIn(name, head_recipes)
            self.assertIn(name, current_recipes)
            self.assertEqual(
                current_recipes[name],
                head_recipes[name],
                f"preserved recipe body changed: {name}",
            )

    def test_preserved_recipe_dry_runs(self) -> None:
        commands = [
            ["just", "--dry-run", "validation-build"],
            ["just", "--dry-run", "validation-load"],
            ["just", "--dry-run", "validation-snapshot"],
            ["just", "--dry-run", "validation-check"],
            ["just", "--dry-run", "validation-migrate"],
            ["just", "--dry-run", "phase6-check"],
            ["just", "--dry-run", "check-schema-parity"],
            ["just", "--dry-run", "sqlite-migrate", "calco_validation", "/tmp/dummy.db"],
        ]
        for command in commands:
            proc = support.run(command)
            self.assertEqual(
                proc.returncode,
                0,
                f"{command}: {proc.stdout}{proc.stderr}",
            )


if __name__ == "__main__":
    unittest.main()
