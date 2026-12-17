#!/usr/bin/env python3
"""Move the real dev Postgres data into a fresh SQLite dev database.

The only operation ever performed against the ``calco`` source database is a
read-only ``pg_dump``. The dump is restored into the temporary scratch database
``calco_dev_restore``, migrated to the latest Postgres schema there, and then
copied to the fresh SQLite target by ``tools/sqlite_switch/migrate.py``. The
scratch database is always dropped and private temporary files are removed.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import urllib.parse
from pathlib import Path
from typing import Any, Iterator

REPO_ROOT = Path(__file__).resolve().parents[2]
SQLITE_SWITCH_DIR = REPO_ROOT / "tools" / "sqlite_switch"
if str(SQLITE_SWITCH_DIR) not in sys.path:
    sys.path.insert(0, str(SQLITE_SWITCH_DIR))

import db_guard  # noqa: E402
import pgtools  # noqa: E402

DEV_SOURCE_URL = "postgres://calco:calco@localhost:5432/calco"
DEV_RESTORE_DATABASE = "calco_dev_restore"
DEFAULT_TARGET = REPO_ROOT / "data" / "calco.db"
MIGRATOR_SCRIPT = SQLITE_SWITCH_DIR / "migrate.py"
READONLY_PGOPTIONS = "-c default_transaction_read_only=on"


class ImportDevDbError(RuntimeError):
    """Refusal or failure while moving the real dev data."""


class ImportInterrupted(ImportDevDbError):
    """Termination signal received; cleanup must still run."""


@contextlib.contextmanager
def _cleanup_on_termination() -> Iterator[None]:
    """Convert SIGTERM/SIGHUP into an exception so ``finally`` cleanup runs."""

    def _handle(signum: int, _frame: Any) -> None:
        try:
            name = signal.Signals(signum).name
        except ValueError:
            name = str(signum)
        raise ImportInterrupted(
            f"interrupted by {name}; cleaning up scratch database and temp files"
        )

    previous: dict[int, Any] = {}
    handled: list[int] = []
    if hasattr(signal, "SIGTERM"):
        handled.append(signal.SIGTERM)
    if hasattr(signal, "SIGHUP"):
        handled.append(signal.SIGHUP)
    for signum in handled:
        try:
            previous[signum] = signal.getsignal(signum)
            signal.signal(signum, _handle)
        except (ValueError, OSError):
            previous.pop(signum, None)
    try:
        yield
    finally:
        for signum, old_handler in previous.items():
            try:
                signal.signal(signum, old_handler)
            except (ValueError, OSError):
                pass


def require_scratch_url(url: str) -> str:
    """Validate the temporary dev-data restore database URL.

    Only the explicitly named scratch database ``calco_dev_restore`` is
    accepted; the real dev database ``calco`` and every other name are refused.
    """
    try:
        db_name = db_guard.require_dev_source(url)
    except db_guard.DbGuardError as exc:
        raise ImportDevDbError(str(exc)) from exc
    if db_name != DEV_RESTORE_DATABASE:
        raise ImportDevDbError(
            f"refusing database {db_name!r}; the dev restore scratch database "
            f"must be {DEV_RESTORE_DATABASE!r}"
        )
    return db_name


def scratch_url_for(source_url: str) -> str:
    parts, db_name = _parse_source_url(source_url)
    if db_name != db_guard.DEV_DATABASE:
        raise ImportDevDbError(
            f"refusing dev import source database {db_name!r}; expected "
            f"{db_guard.DEV_DATABASE!r}"
        )
    scratch = urllib.parse.urlunsplit(
        (parts.scheme, parts.netloc, f"/{DEV_RESTORE_DATABASE}", "", "")
    )
    require_scratch_url(scratch)
    return scratch


def _parse_source_url(source_url: str) -> tuple[urllib.parse.SplitResult, str]:
    try:
        db_name = db_guard.require_dev_source(source_url)
    except db_guard.DbGuardError as exc:
        raise ImportDevDbError(str(exc)) from exc
    return urllib.parse.urlsplit(source_url), db_name


def maintenance_url_for(source_url: str) -> str:
    parts, db_name = _parse_source_url(source_url)
    if db_name != db_guard.DEV_DATABASE:
        raise ImportDevDbError(
            f"refusing dev import source database {db_name!r}; expected "
            f"{db_guard.DEV_DATABASE!r}"
        )
    try:
        return db_guard.maintenance_url(source_url)
    except db_guard.DbGuardError as exc:
        raise ImportDevDbError(str(exc)) from exc


def target_sidecar_paths(target: Path) -> list[Path]:
    return [
        target,
        Path(str(target) + "-wal"),
        Path(str(target) + "-shm"),
        Path(str(target) + "-journal"),
    ]


def ensure_target_absent(target: Path) -> None:
    existing = [p for p in target_sidecar_paths(target) if os.path.lexists(p)]
    if existing:
        joined = ", ".join(str(path) for path in existing)
        raise ImportDevDbError(
            f"refusing to overwrite existing dev SQLite target file(s): {joined}"
        )


def add_docker_readonly_pgoptions(command: list[str]) -> list[str]:
    """Pass read-only PGOPTIONS into a ``docker exec calco-db pg_dump`` call."""
    if READONLY_PGOPTIONS in command:
        return list(command)
    container = "calco-db"
    if container in command:
        index = command.index(container)
        return [
            *command[:index],
            "-e",
            f"PGOPTIONS={READONLY_PGOPTIONS}",
            *command[index:],
        ]
    return list(command)


def build_pg_dump_command(source_url: str) -> tuple[list[str], dict[str, str]]:
    """Only command allowed to target the dev source database (read-only)."""
    parts, db_name = _parse_source_url(source_url)
    if db_name != db_guard.DEV_DATABASE:
        raise ImportDevDbError(
            f"refusing pg_dump source database {db_name!r}; expected "
            f"{db_guard.DEV_DATABASE!r}"
        )
    docker_command = pgtools.docker_pg_dump_command(source_url)
    if docker_command is not None:
        return add_docker_readonly_pgoptions(docker_command), os.environ.copy()
    command = [
        pgtools.pg_dump_binary(),
        "--format=custom",
        "--no-owner",
        "--no-privileges",
        "--dbname",
        source_url,
    ]
    return command, pgtools.psql_env(readonly=True)


def build_pg_restore_command(scratch_url: str) -> tuple[list[str], dict[str, str]]:
    require_scratch_url(scratch_url)
    docker_command = pgtools.docker_pg_restore_command(scratch_url)
    if docker_command is not None:
        return docker_command, os.environ.copy()
    command = [
        pgtools.pg_restore_binary(),
        "--no-owner",
        "--no-privileges",
        "--exit-on-error",
        "--dbname",
        scratch_url,
    ]
    env = os.environ.copy()
    env.pop("PGOPTIONS", None)
    return command, env


def build_sqlx_migrate_command(scratch_url: str) -> list[str]:
    require_scratch_url(scratch_url)
    sqlx = shutil.which("sqlx")
    if not sqlx:
        raise ImportDevDbError("sqlx CLI not found in PATH")
    return [
        sqlx,
        "migrate",
        "run",
        "--source",
        "backend/migrations/postgres",
        "--ignore-missing",
        "--no-dotenv",
        "--database-url",
        scratch_url,
    ]


def build_migrator_command(
    scratch_url: str, target: Path, report_path: Path
) -> list[str]:
    require_scratch_url(scratch_url)
    return [
        sys.executable,
        str(MIGRATOR_SCRIPT),
        "migrate",
        "--source-url",
        scratch_url,
        "--allow-source-database",
        DEV_RESTORE_DATABASE,
        "--target",
        str(target),
        "--report",
        str(report_path),
    ]


def scratch_exists(maintenance_url: str) -> bool:
    sql = (
        "SELECT 1 FROM pg_database WHERE datname = "
        f"'{DEV_RESTORE_DATABASE}'"
    )
    output = pgtools.run_psql(maintenance_url, sql, readonly=True).strip()
    return bool(output)


def _run_command(
    command: list[str],
    *,
    env: dict[str, str] | None = None,
    stdin_file: Any = None,
    stdout_file: Any = None,
    cwd: Path | None = None,
) -> subprocess.CompletedProcess[Any]:
    try:
        proc = subprocess.run(
            command,
            env=env,
            stdin=stdin_file,
            stdout=stdout_file if stdout_file is not None else subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=str(cwd) if cwd is not None else None,
            check=False,
        )
    except OSError as exc:
        raise ImportDevDbError(
            f"failed to execute {command[0]!r}: {exc}"
        ) from exc
    if proc.returncode != 0:
        stderr = proc.stderr
        if isinstance(stderr, bytes):
            stderr = stderr.decode("utf-8", "replace")
        stdout = proc.stdout
        if isinstance(stdout, bytes):
            stdout = stdout.decode("utf-8", "replace")
        details = (stderr or "").strip() or (stdout or "").strip()
        raise ImportDevDbError(
            f"command failed ({proc.returncode}): {' '.join(command)}"
            + (f": {details}" if details else "")
        )
    return proc


def run_pg_dump(source_url: str, dump_path: Path) -> None:
    command, env = build_pg_dump_command(source_url)
    fd = os.open(dump_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as output:
        _run_command(command, env=env, stdout_file=output)


def create_scratch_database(maintenance_url: str) -> None:
    parts = urllib.parse.urlsplit(maintenance_url)
    require_scratch_url(
        urllib.parse.urlunsplit(
            (
                parts.scheme,
                parts.netloc,
                f"/{DEV_RESTORE_DATABASE}",
                "",
                "",
            )
        )
    )
    pgtools.run_psql(maintenance_url, f"CREATE DATABASE {DEV_RESTORE_DATABASE}")


def drop_scratch_database(maintenance_url: str) -> None:
    pgtools.run_psql(
        maintenance_url,
        f"DROP DATABASE IF EXISTS {DEV_RESTORE_DATABASE} WITH (FORCE)",
    )


def restore_dump(scratch_url: str, dump_path: Path) -> None:
    command, env = build_pg_restore_command(scratch_url)
    with open(dump_path, "rb") as dump_input:
        _run_command(command, env=env, stdin_file=dump_input)


def migrate_scratch_database(scratch_url: str) -> None:
    command = build_sqlx_migrate_command(scratch_url)
    env = os.environ.copy()
    env.pop("DATABASE_URL", None)
    _run_command(command, env=env, cwd=REPO_ROOT)


def validate_report(report: Any) -> dict[str, Any]:
    if not isinstance(report, dict):
        raise ImportDevDbError(
            "migrator did not produce a JSON verification report"
        )
    if report.get("format_version") != 1:
        raise ImportDevDbError(
            f"unexpected migrator report format_version: "
            f"{report.get('format_version')!r}"
        )
    if report.get("source_database") != DEV_RESTORE_DATABASE:
        raise ImportDevDbError(
            "unexpected migrator source_database: "
            f"{report.get('source_database')!r}"
        )
    failures = report.get("failures")
    if report.get("clean") is not True or failures != []:
        raise ImportDevDbError(
            "migrator verification report is not clean: "
            f"clean={report.get('clean')!r} failures={failures!r}"
        )
    return report


def run_migrator(
    scratch_url: str, target: Path, report_path: Path
) -> dict[str, Any]:
    command = build_migrator_command(scratch_url, target, report_path)
    env = os.environ.copy()
    env.pop("DATABASE_URL", None)
    proc = _run_command(command, env=env, cwd=REPO_ROOT)
    stdout = proc.stdout
    if isinstance(stdout, bytes):
        stdout = stdout.decode("utf-8", "replace")
    report: Any = None
    if report_path.is_file():
        try:
            os.chmod(report_path, 0o600)
            report = json.loads(report_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            raise ImportDevDbError(
                f"cannot read migrator report {report_path}: {exc}"
            ) from exc
    elif stdout and stdout.strip():
        try:
            report = json.loads(stdout)
        except json.JSONDecodeError as exc:
            raise ImportDevDbError(
                f"migrator output is not valid JSON: {exc}"
            ) from exc
    return validate_report(report)


def migrate_dev_database(target: Path = DEFAULT_TARGET) -> dict[str, Any]:
    with _cleanup_on_termination():
        return _migrate_dev_database_impl(target)


def _migrate_dev_database_impl(target: Path = DEFAULT_TARGET) -> dict[str, Any]:
    source_url = DEV_SOURCE_URL
    scratch_url = scratch_url_for(source_url)
    maintenance_url = maintenance_url_for(source_url)
    ensure_target_absent(target)
    try:
        exists = scratch_exists(maintenance_url)
    except pgtools.PgToolsError as exc:
        raise ImportDevDbError(f"cannot check scratch database: {exc}") from exc
    if exists:
        raise ImportDevDbError(
            f"refusing to continue: scratch database {DEV_RESTORE_DATABASE!r} "
            "already exists"
        )
    target.parent.mkdir(parents=True, exist_ok=True)
    temp_dir = Path(tempfile.mkdtemp(prefix="calco-import-dev-"))
    os.chmod(temp_dir, 0o700)
    scratch_created = False
    primary_error: BaseException | None = None
    try:
        dump_path = temp_dir / "dev.dump"
        report_path = temp_dir / "report.json"
        run_pg_dump(source_url, dump_path)
        try:
            create_scratch_database(maintenance_url)
        except pgtools.PgToolsError as exc:
            raise ImportDevDbError(
                f"cannot create scratch database: {exc}"
            ) from exc
        scratch_created = True
        restore_dump(scratch_url, dump_path)
        migrate_scratch_database(scratch_url)
        report = run_migrator(scratch_url, target, report_path)
        return report
    except BaseException as exc:
        primary_error = exc
        raise
    finally:
        cleanup_error: BaseException | None = None
        if scratch_created:
            try:
                drop_scratch_database(maintenance_url)
            except BaseException as exc:  # pragma: no cover - safety net
                cleanup_error = exc
        shutil.rmtree(temp_dir, ignore_errors=True)
        if cleanup_error is not None:
            if primary_error is None:
                raise ImportDevDbError(
                    f"failed to drop scratch database {DEV_RESTORE_DATABASE!r}: "
                    f"{cleanup_error}"
                ) from cleanup_error
            print(
                f"error: failed to drop scratch database "
                f"{DEV_RESTORE_DATABASE!r}: {cleanup_error}",
                file=sys.stderr,
            )


def _build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "Move the real dev Postgres data (read-only dump) into a fresh "
            "SQLite dev database."
        )
    )
    parser.add_argument(
        "--target",
        default=str(DEFAULT_TARGET),
        help="fresh SQLite target path (default: <repo>/data/calco.db)",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _build_arg_parser().parse_args(argv)
    target = Path(args.target)
    try:
        report = migrate_dev_database(target)
    except (ImportDevDbError, pgtools.PgToolsError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    print(json.dumps(report, indent=2, sort_keys=True, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
