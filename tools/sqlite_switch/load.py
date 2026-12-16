#!/usr/bin/env python3
"""Drop/recreate the validation database and restore ``golden.dump``.

Refuses the forbidden dev database ``calco`` before connecting. Terminates
existing backend connections to the validation database before dropping it, so
``just validation-load`` works while a validation backend is still live.
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path

from db_guard import DbGuardError, maintenance_url, require_validation_target
from pgtools import (
    PgToolsError,
    docker_pg_restore_command,
    pg_restore_binary,
    psql_env,
    run_psql,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
VALIDATION_DIR = REPO_ROOT / "data" / "validation"
DEFAULT_VALIDATION_DB_URL = "postgres://calco:calco@localhost:5432/calco_validation"
DEFAULT_DUMP = VALIDATION_DIR / "golden.dump"


class LoadError(RuntimeError):
    pass


def load_dump(database_url: str, dump_path: Path = DEFAULT_DUMP) -> None:
    db_name = require_validation_target(database_url)
    if not dump_path.is_file():
        raise LoadError(f"golden dump not found: {dump_path}")
    maintenance = maintenance_url(database_url)
    # Terminate active validation backend connections first.
    run_psql(
        maintenance,
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
        f"WHERE datname = '{db_name}' AND pid <> pg_backend_pid();",
    )
    run_psql(maintenance, f'DROP DATABASE IF EXISTS "{db_name}" WITH (FORCE);')
    run_psql(maintenance, f'CREATE DATABASE "{db_name}";')

    env = psql_env()
    docker_command = docker_pg_restore_command(database_url)
    if docker_command is not None:
        with open(dump_path, "rb") as dump_file:
            proc = subprocess.run(
                docker_command,
                stdin=dump_file,
                capture_output=True,
                env=env,
            )
        stderr = proc.stderr.decode("utf-8", "replace") if proc.stderr else ""
        if proc.returncode != 0:
            raise LoadError(f"docker pg_restore failed ({proc.returncode}): {stderr.strip()}")
    else:
        proc = subprocess.run(
            [
                pg_restore_binary(),
                "--no-owner",
                "--no-privileges",
                "--exit-on-error",
                "--dbname",
                database_url,
                str(dump_path),
            ],
            capture_output=True,
            text=True,
            env=env,
        )
        if proc.returncode != 0:
            raise LoadError(
                f"pg_restore failed ({proc.returncode}): "
                f"{proc.stderr.strip() or proc.stdout.strip()}"
            )
    run_psql(database_url, "ANALYZE;")


def _build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Restore the validation database from data/validation/golden.dump."
    )
    parser.add_argument(
        "--database-url",
        default=os.environ.get("CALCO_VALIDATION_DB_URL", DEFAULT_VALIDATION_DB_URL),
    )
    parser.add_argument("--dump", default=str(DEFAULT_DUMP))
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = _build_arg_parser()
    args = parser.parse_args(argv)
    try:
        db_name = require_validation_target(args.database_url)
        load_dump(args.database_url, Path(args.dump))
    except DbGuardError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except (LoadError, PgToolsError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    print(f"restored {db_name} from {args.dump}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
