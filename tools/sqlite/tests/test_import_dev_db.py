"""Unit tests for tools/sqlite/import_dev_db.py (mocked, never touches calco)."""

from __future__ import annotations

import os
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.parse
from pathlib import Path
from unittest import mock

import support

sys.path.insert(0, str(support.REPO_ROOT / "tools" / "sqlite"))
sys.path.insert(0, str(support.REPO_ROOT / "tools" / "sqlite_switch"))

import db_guard  # noqa: E402
import import_dev_db  # noqa: E402
import pgtools  # noqa: E402


def _url_db(url: str) -> str:
    return urllib.parse.urlsplit(url).path.lstrip("/")


class ImportDevDbTests(unittest.TestCase):
    def test_scratch_and_maintenance_urls(self) -> None:
        source = import_dev_db.DEV_SOURCE_URL
        self.assertEqual(
            source, "postgres://calco:calco@localhost:5432/calco"
        )
        scratch = import_dev_db.scratch_url_for(source)
        self.assertEqual(
            scratch,
            "postgres://calco:calco@localhost:5432/calco_dev_restore",
        )
        self.assertEqual(
            import_dev_db.maintenance_url_for(source),
            "postgres://calco:calco@localhost:5432/postgres",
        )
        for bad in (
            "postgres://calco:calco@localhost:5432/calco_validation",
            "postgres://calco:calco@localhost:5432/other",
            "postgres://calco:calco@localhost:5432/calco?dbname=calco",
        ):
            with self.assertRaises(import_dev_db.ImportDevDbError):
                import_dev_db.scratch_url_for(bad)

    def test_argument_construction_and_calco_isolation(self) -> None:
        source = import_dev_db.DEV_SOURCE_URL
        scratch = import_dev_db.scratch_url_for(source)
        maintenance = import_dev_db.maintenance_url_for(source)
        self.assertEqual(import_dev_db.require_scratch_url(scratch), "calco_dev_restore")
        for bad in (
            source,
            "postgres://calco:calco@localhost:5432/calco_validation",
            "postgres://calco:calco@localhost:5432/calco_dev_restore2",
        ):
            with self.assertRaises(import_dev_db.ImportDevDbError):
                import_dev_db.require_scratch_url(bad)

        with mock.patch.object(
            pgtools, "docker_pg_dump_command", return_value=None
        ), mock.patch.object(pgtools, "pg_dump_binary", return_value="pg_dump"):
            dump_cmd, dump_env = import_dev_db.build_pg_dump_command(source)
        self.assertEqual(dump_cmd[0], "pg_dump")
        for flag in (
            "--format=custom",
            "--no-owner",
            "--no-privileges",
        ):
            self.assertIn(flag, dump_cmd)
        self.assertIn(source, dump_cmd)
        self.assertIn(
            "-c default_transaction_read_only=on", dump_env["PGOPTIONS"]
        )
        self.assertEqual(_url_db(source), "calco")

        docker_dump = [
            "docker",
            "exec",
            "-e",
            "PGPASSWORD=calco",
            "calco-db",
            "pg_dump",
            "-U",
            "calco",
            "-d",
            "calco",
            "--format=custom",
            "--no-owner",
            "--no-privileges",
        ]
        with mock.patch.object(
            pgtools, "docker_pg_dump_command", return_value=docker_dump
        ):
            docker_cmd, _env = import_dev_db.build_pg_dump_command(source)
        self.assertIn(
            "PGOPTIONS=-c default_transaction_read_only=on", docker_cmd
        )
        self.assertLess(
            docker_cmd.index("PGOPTIONS=-c default_transaction_read_only=on"),
            docker_cmd.index("calco-db"),
        )

        with mock.patch.object(
            pgtools, "docker_pg_restore_command", return_value=None
        ), mock.patch.object(
            pgtools, "pg_restore_binary", return_value="pg_restore"
        ):
            restore_cmd, _env = import_dev_db.build_pg_restore_command(scratch)
        self.assertEqual(restore_cmd[0], "pg_restore")
        for flag in ("--no-owner", "--no-privileges", "--exit-on-error"):
            self.assertIn(flag, restore_cmd)
        self.assertIn(scratch, restore_cmd)
        self.assertEqual(_url_db(scratch), "calco_dev_restore")
        with self.assertRaises(import_dev_db.ImportDevDbError):
            import_dev_db.build_pg_restore_command(source)

        docker_restore = [
            "docker",
            "exec",
            "-i",
            "-e",
            "PGPASSWORD=calco",
            "calco-db",
            "pg_restore",
            "-U",
            "calco",
            "-d",
            "calco_dev_restore",
            "--no-owner",
            "--no-privileges",
            "--exit-on-error",
        ]
        with mock.patch.object(
            pgtools, "docker_pg_restore_command", return_value=docker_restore
        ):
            docker_restore_cmd, _env = import_dev_db.build_pg_restore_command(
                scratch
            )
        self.assertIn("calco_dev_restore", docker_restore_cmd)
        self.assertEqual(
            docker_restore_cmd[docker_restore_cmd.index("-d") + 1],
            "calco_dev_restore",
        )

        with mock.patch("shutil.which", return_value="/fake/sqlx"):
            sqlx_cmd = import_dev_db.build_sqlx_migrate_command(scratch)
        self.assertEqual(sqlx_cmd[0], "/fake/sqlx")
        self.assertIn("migrate", sqlx_cmd)
        self.assertIn("run", sqlx_cmd)
        self.assertIn("backend/migrations/postgres", sqlx_cmd)
        self.assertIn("--ignore-missing", sqlx_cmd)
        self.assertIn("--no-dotenv", sqlx_cmd)
        self.assertIn(scratch, sqlx_cmd)
        self.assertEqual(_url_db(scratch), "calco_dev_restore")
        with self.assertRaises(import_dev_db.ImportDevDbError):
            import_dev_db.build_sqlx_migrate_command(source)

        target = Path("/tmp/calco-import-target.db")
        report = Path("/tmp/report.json")
        migrator_cmd = import_dev_db.build_migrator_command(
            scratch, target, report
        )
        self.assertIn(scratch, migrator_cmd)
        self.assertIn("--allow-source-database", migrator_cmd)
        self.assertEqual(
            migrator_cmd[migrator_cmd.index("--allow-source-database") + 1],
            "calco_dev_restore",
        )
        self.assertIn("--target", migrator_cmd)
        self.assertIn(str(target), migrator_cmd)
        self.assertIn(str(report), migrator_cmd)
        with self.assertRaises(import_dev_db.ImportDevDbError):
            import_dev_db.build_migrator_command(source, target, report)

        sqlite_urls = [
            arg
            for arg in migrator_cmd
            if arg.startswith("postgres://")
        ]
        self.assertEqual(
            [_url_db(url) for url in sqlite_urls], ["calco_dev_restore"]
        )
        # Maintenance psql targets only postgres.
        self.assertEqual(_url_db(maintenance), "postgres")
        self.assertNotIn("calco", import_dev_db.READONLY_PGOPTIONS)
        self.assertNotIn("calco", migrator_cmd)
        self.assertFalse(
            any(
                arg in {f"--allow-source-database={db_guard.DEV_DATABASE}"}
                for arg in migrator_cmd
            )
        )

    def test_report_validation(self) -> None:
        good = {
            "format_version": 1,
            "source_database": "calco_dev_restore",
            "clean": True,
            "failures": [],
        }
        self.assertIs(import_dev_db.validate_report(good), good)
        for bad in (
            {**good, "clean": False},
            {**good, "failures": [{"check": "x"}]},
            {**good, "source_database": "calco"},
            {**good, "format_version": 2},
            None,
        ):
            with self.assertRaises(import_dev_db.ImportDevDbError):
                import_dev_db.validate_report(bad)

    def test_target_no_clobber_before_any_work(self) -> None:
        with tempfile.TemporaryDirectory(prefix="calco-import-guard-") as tmp:
            base = Path(tmp)
            for suffix in ("", "-wal", "-shm", "-journal"):
                target = base / f"calco.db{suffix}"
                if suffix:
                    (base / "calco.db").unlink(missing_ok=True)
                target.write_bytes(b"sentinel")
                with mock.patch.object(
                    import_dev_db,
                    "scratch_exists",
                    side_effect=AssertionError("must not query before guard"),
                ), mock.patch.object(
                    import_dev_db,
                    "run_pg_dump",
                    side_effect=AssertionError("must not dump before guard"),
                ):
                    with self.assertRaises(import_dev_db.ImportDevDbError):
                        import_dev_db.migrate_dev_database(target)
                self.assertEqual(target.read_bytes(), b"sentinel")
                target.unlink()

    def test_existing_scratch_database_refused(self) -> None:
        with tempfile.TemporaryDirectory(prefix="calco-import-scratch-") as tmp:
            target = Path(tmp) / "missing-dir" / "calco.db"
            with mock.patch.object(
                import_dev_db, "scratch_exists", return_value=True
            ), mock.patch.object(
                import_dev_db,
                "run_pg_dump",
                side_effect=AssertionError("must not dump"),
            ), mock.patch.object(
                import_dev_db.pgtools,
                "run_psql",
                side_effect=AssertionError("must not create/drop scratch"),
            ):
                with self.assertRaises(import_dev_db.ImportDevDbError):
                    import_dev_db.migrate_dev_database(target)
            self.assertFalse(target.exists())
            self.assertFalse(target.parent.exists())

    def _fake_run_psql(self, calls: list[tuple[str, str, bool]]):
        def fake(url: str, sql: str, *, readonly: bool = False) -> str:
            calls.append((url, sql, readonly))
            if "FROM pg_database" in sql:
                return ""
            if sql.startswith("CREATE DATABASE calco_dev_restore"):
                return ""
            if sql.startswith(
                "DROP DATABASE IF EXISTS calco_dev_restore WITH (FORCE)"
            ):
                return ""
            raise AssertionError(f"unexpected psql: {url} {sql}")

        return fake

    def test_failure_path_drops_scratch_and_removes_private_temp(self) -> None:
        with tempfile.TemporaryDirectory(prefix="calco-import-fail-") as tmp:
            target = Path(tmp) / "calco.db"
            psql_calls: list[tuple[str, str, bool]] = []
            temp_dirs: list[Path] = []
            real_mkdtemp = tempfile.mkdtemp

            def record_mkdtemp(*args, **kwargs):
                path = real_mkdtemp(*args, **kwargs)
                temp_dirs.append(Path(path))
                return path

            def fake_dump(source_url: str, dump_path: Path) -> None:
                fd = os.open(dump_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                with os.fdopen(fd, "wb") as output:
                    output.write(b"not a real dump")
                self.assertEqual(
                    os.stat(dump_path).st_mode & 0o777, 0o600
                )

            with mock.patch.object(
                import_dev_db.pgtools,
                "run_psql",
                side_effect=self._fake_run_psql(psql_calls),
            ), mock.patch.object(
                import_dev_db, "run_pg_dump", side_effect=fake_dump
            ), mock.patch.object(
                import_dev_db,
                "restore_dump",
                side_effect=import_dev_db.ImportDevDbError("restore failed"),
            ), mock.patch.object(
                import_dev_db.tempfile, "mkdtemp", side_effect=record_mkdtemp
            ):
                with self.assertRaises(import_dev_db.ImportDevDbError):
                    import_dev_db.migrate_dev_database(target)
            self.assertFalse(target.exists())
            self.assertEqual(len(temp_dirs), 1)
            self.assertFalse(temp_dirs[0].exists())
            urls = [_url_db(url) for url, _sql, _ro in psql_calls]
            self.assertEqual(urls, ["postgres", "postgres", "postgres"])
            self.assertTrue(
                any(
                    "CREATE DATABASE calco_dev_restore" in sql
                    for _url, sql, _ro in psql_calls
                )
            )
            self.assertTrue(
                any(
                    sql
                    == "DROP DATABASE IF EXISTS calco_dev_restore WITH (FORCE)"
                    for _url, sql, _ro in psql_calls
                )
            )
            self.assertTrue(
                all(_url_db(url) != "calco" for url, _sql, _ro in psql_calls)
            )

    def test_migrator_failure_cleanup_and_success_output(self) -> None:
        with tempfile.TemporaryDirectory(prefix="calco-import-success-") as tmp:
            target = Path(tmp) / "calco.db"
            psql_calls: list[tuple[str, str, bool]] = []
            temp_dirs: list[Path] = []
            real_mkdtemp = tempfile.mkdtemp

            def record_mkdtemp(*args, **kwargs):
                path = real_mkdtemp(*args, **kwargs)
                temp_dirs.append(Path(path))
                return path

            def fake_dump(source_url: str, dump_path: Path) -> None:
                fd = os.open(dump_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                with os.fdopen(fd, "wb") as output:
                    output.write(b"dump")

            report = {
                "format_version": 1,
                "source_database": "calco_dev_restore",
                "clean": True,
                "failures": [],
                "tables": {"food_logs": {"row_count": 4}},
            }

            def fake_migrator(scratch: str, target_path: Path, report_path: Path):
                self.assertEqual(_url_db(scratch), "calco_dev_restore")
                self.assertFalse(target_path.exists())
                target_path.write_bytes(b"sqlite-target")
                return report

            with mock.patch.object(
                import_dev_db.pgtools,
                "run_psql",
                side_effect=self._fake_run_psql(psql_calls),
            ), mock.patch.object(
                import_dev_db, "run_pg_dump", side_effect=fake_dump
            ), mock.patch.object(
                import_dev_db, "restore_dump"
            ), mock.patch.object(
                import_dev_db, "migrate_scratch_database"
            ), mock.patch.object(
                import_dev_db, "run_migrator", side_effect=fake_migrator
            ), mock.patch.object(
                import_dev_db.tempfile, "mkdtemp", side_effect=record_mkdtemp
            ):
                result = import_dev_db.migrate_dev_database(target)
            self.assertEqual(result, report)
            self.assertEqual(target.read_bytes(), b"sqlite-target")
            self.assertEqual(len(temp_dirs), 1)
            self.assertFalse(temp_dirs[0].exists())
            self.assertTrue(
                any(
                    sql
                    == "DROP DATABASE IF EXISTS calco_dev_restore WITH (FORCE)"
                    for _url, sql, _ro in psql_calls
                )
            )

            # Failure while running migrator still cleans up and leaves no target.
            target2 = Path(tmp) / "calco2.db"
            psql_calls.clear()
            temp_dirs.clear()
            with mock.patch.object(
                import_dev_db.pgtools,
                "run_psql",
                side_effect=self._fake_run_psql(psql_calls),
            ), mock.patch.object(
                import_dev_db, "run_pg_dump", side_effect=fake_dump
            ), mock.patch.object(
                import_dev_db, "restore_dump"
            ), mock.patch.object(
                import_dev_db, "migrate_scratch_database"
            ), mock.patch.object(
                import_dev_db,
                "run_migrator",
                side_effect=import_dev_db.ImportDevDbError("bad report"),
            ), mock.patch.object(
                import_dev_db.tempfile, "mkdtemp", side_effect=record_mkdtemp
            ):
                with self.assertRaises(import_dev_db.ImportDevDbError):
                    import_dev_db.migrate_dev_database(target2)
            self.assertFalse(target2.exists())
            self.assertTrue(
                any(
                    sql
                    == "DROP DATABASE IF EXISTS calco_dev_restore WITH (FORCE)"
                    for _url, sql, _ro in psql_calls
                )
            )
            self.assertEqual(len(temp_dirs), 1)
            self.assertFalse(temp_dirs[0].exists())

    def test_termination_signals_run_cleanup(self) -> None:
        child_script = r"""
import os, pathlib, sys, tempfile, time
sys.path.insert(0, os.environ["SQLITE_DIR"])
import import_dev_db
import pgtools

calls = open(os.environ["CALLS"], "a")

def fake_psql(url, sql, *, readonly=False):
    calls.write(f"PSQL {url} {sql}\n")
    calls.flush()
    return ""

pgtools.run_psql = fake_psql
import_dev_db.scratch_exists = lambda url: False

def fake_dump(source_url, dump_path):
    fd = os.open(dump_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as output:
        output.write(b"mock dump")

import_dev_db.run_pg_dump = fake_dump
import_dev_db.restore_dump = lambda url, path: None

def blocked_migrate(url):
    pathlib.Path(os.environ["READY"]).write_text("ready")
    time.sleep(30)

import_dev_db.migrate_scratch_database = blocked_migrate
try:
    import_dev_db.migrate_dev_database(pathlib.Path(os.environ["TARGET"]))
except BaseException as exc:
    print(f"EXC {type(exc).__name__}: {exc}", file=sys.stderr)
    sys.exit(1)
sys.exit(0)
"""
        signs = [signal.SIGTERM]
        if hasattr(signal, "SIGHUP"):
            signs.append(signal.SIGHUP)
        for signum in signs:
            with self.subTest(signal=signum), tempfile.TemporaryDirectory(
                prefix="calco-import-signal-"
            ) as tmp:
                base = Path(tmp)
                synth_tmp = base / "tmp"
                synth_tmp.mkdir()
                calls = base / "calls.log"
                ready = base / "ready"
                target = base / "data" / "calco.db"
                env = support.clean_env(
                    {
                        "SQLITE_DIR": str(
                            support.REPO_ROOT / "tools" / "sqlite"
                        ),
                        "CALLS": str(calls),
                        "READY": str(ready),
                        "TARGET": str(target),
                        "TMPDIR": str(synth_tmp),
                    }
                )
                proc = subprocess.Popen(
                    [sys.executable, "-c", child_script],
                    env=env,
                    cwd=str(support.REPO_ROOT),
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                )
                try:
                    deadline = time.monotonic() + 10
                    while not ready.exists() and time.monotonic() < deadline:
                        if proc.poll() is not None:
                            break
                        time.sleep(0.05)
                    self.assertTrue(
                        ready.exists(),
                        "mock migrate never reached in-progress state",
                    )
                    proc.send_signal(signum)
                    stdout, stderr = proc.communicate(timeout=10)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()
                self.assertNotEqual(proc.returncode, 0, stdout + stderr)
                self.assertIn("EXC ImportInterrupted", stderr)
                call_text = calls.read_text(encoding="utf-8")
                self.assertIn(
                    "DROP DATABASE IF EXISTS calco_dev_restore WITH (FORCE)",
                    call_text,
                )
                for line in call_text.splitlines():
                    if line.startswith("PSQL "):
                        url = line.split(" ", 2)[1]
                        self.assertEqual(_url_db(url), "postgres")
                self.assertEqual(list(synth_tmp.iterdir()), [])
                self.assertFalse(target.exists())

    def test_main_cli_prints_only_report_json(self) -> None:
        report = {
            "format_version": 1,
            "source_database": "calco_dev_restore",
            "clean": True,
            "failures": [],
        }
        with mock.patch.object(
            import_dev_db, "migrate_dev_database", return_value=report
        ):
            import io
            from contextlib import redirect_stdout

            buffer = io.StringIO()
            with redirect_stdout(buffer):
                rc = import_dev_db.main([])
            self.assertEqual(rc, 0)
            import json

            self.assertEqual(json.loads(buffer.getvalue()), report)


if __name__ == "__main__":
    unittest.main()
