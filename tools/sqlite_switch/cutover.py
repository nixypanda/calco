#!/usr/bin/env python3
"""Phase 9 Postgres -> SQLite cutover helper (Mac-driven).

The cutover runs on the operator's Mac. Local Postgres work uses the local
``calco-db`` container and scratch databases; remote host steps run over
``ssh nixypanda@srt-n01-rivendell`` with every privileged remote command using
``sudo -S -p ''`` fed from ``--sudo-password-file`` on stdin. The sudo password
is never logged, printed, put in argv, or stored in state files.

Run through ``cutover.sh``; see ``docs/sqlite-cutover-runbook.md``.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shlex
import shutil
import socket
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

TOOL_DIR = Path(__file__).resolve().parent
REPO_ROOT = TOOL_DIR.parents[1]
if str(TOOL_DIR) not in sys.path:
    sys.path.insert(0, str(TOOL_DIR))

import api_snapshot as snapshot  # noqa: E402
import cutover_parity  # noqa: E402
from db_guard import (  # noqa: E402
    CUTOVER_MAINTENANCE_DATABASE,
    CUTOVER_RESTORE_DATABASE,
    DbGuardError,
    require_cutover_database_name,
    require_cutover_target_url,
    require_migration_source,
    require_validation_backend,
    url_with_database,
)

APP_TABLES: tuple[str, ...] = (
    "identities",
    "user_profiles",
    "sessions",
    "auth_audit_events",
    "nutrients",
    "units",
    "products",
    "product_nutrients",
    "product_servings",
    "food_logs",
    "food_log_nutrients",
    "meals",
    "meal_components",
    "imports",
    "staging_products",
    "staging_product_nutrients",
    "staging_product_servings",
    "import_errors",
    "goal_target_versions",
    "diary_preferences",
    "diary_preference_meal_slots",
    "api_keys",
    "product_categories",
    "staging_product_categories",
)

BACKUP_PATTERN = re.compile(r"^calco-\d{8}-\d{6}\.db\.zst$")
SQLITE_DB_REMOTE = "/var/lib/calco/calco.db"
SQLITE_DIR_REMOTE = "/var/lib/calco"
BACKUP_DIR_REMOTE = "/var/backup/calco"
REMOTE_BACKUP_SERVICE = "calco-sqlite-backup.service"
REMOTE_BACKUP_UNIT = "calco-backup.service"
REMOTE_BACKUP_TIMER = "calco-backup.timer"
REMOTE_BACKEND_SERVICE = "calco-backend.service"
REMOTE_MIGRATE_SERVICE = "calco-migrate.service"
SQLITE_URL = "sqlite:///var/lib/calco/calco.db"
DEFAULT_REMOTE_HOST = "srt-n01-rivendell"
DEFAULT_REMOTE_USER = "nixypanda"
DEFAULT_REMOTE_PORT = 3002
DEFAULT_LOCAL_PG_URL = "postgres://calco:calco@localhost:5432/postgres"
DEFAULT_WORK_DIR = REPO_ROOT / "data" / "cutover" / "work"
DEFAULT_SUDO_PASSWORD_FILE = "~/.dotfiles/passes/rivendell"
DEFAULT_DOTFILES_DIR = Path.home() / ".dotfiles"
LOOPBACK_PORTS = (3101, 3102)
NEVER_PORT = 3001
MIGRATION_TABLE_COUNT = len(APP_TABLES)


class CutoverError(RuntimeError):
    """Fail-closed cutover error (safe message, no personal data/secrets)."""


@dataclass
class RunResult:
    returncode: int
    stdout: str
    stderr: str
    args: list[str]


@dataclass
class Context:
    work_dir: Path
    dry_run: bool
    opts: argparse.Namespace
    state: dict[str, Any]
    planned: list[str]
    runner: Any = None
    remote: Any = None

    def log(self, message: str) -> None:
        print(message, flush=True)

    def plan(self, message: str) -> None:
        self.planned.append(message)
        print(f"[dry-run] {message}", flush=True)


# ─── redaction / local command runner ───────────────────────────────────────


def _redact_arg(arg: str) -> str:
    redacted = arg
    redacted = re.sub(
        r"(postgres(?:ql)?://[^:/@\s]+:)[^@\s]+@", r"\1<redacted>@", redacted
    )
    redacted = re.sub(
        r"(?i)(password|passwd|secret|token|api[_-]?key)=([^ \t]+)",
        r"\1=<redacted>",
        redacted,
    )
    redacted = re.sub(r"(calco_session=)[^;\s]+", r"\1<redacted>", redacted)
    redacted = re.sub(r"(Bearer\s+)[^\s\"']+", r"\1<redacted>", redacted)
    redacted = re.sub(r"(calco_pat_)[A-Za-z0-9_]+", r"\1<redacted>", redacted)
    return redacted


def redact_command(args: Sequence[Any], env: Mapping[str, str] | None = None) -> str:
    parts: list[str] = []
    redact_next = False
    redact_sql_next = False
    has_psql = any(Path(str(a)).name in {"psql", "sqlx"} for a in args)
    for raw in args:
        arg = str(raw)
        if redact_sql_next:
            parts.append("<sql>")
            redact_sql_next = False
            continue
        if redact_next:
            parts.append("<redacted>")
            redact_next = False
            continue
        lower = arg.lower()
        if lower in {"--password", "--token", "--api-key", "--secret"}:
            parts.append(arg)
            redact_next = True
            continue
        if has_psql and arg == "-c":
            parts.append(arg)
            redact_sql_next = True
            continue
        if "authorization:" in lower or "cookie:" in lower:
            head, _, _ = arg.partition(":")
            parts.append(f"{head}:<redacted>")
            continue
        parts.append(_redact_arg(arg))
    return " ".join(parts)


class CommandRunner:
    """Local Mac command runner; dry-run records plans and executes nothing."""

    def __init__(self, ctx: Context):
        self.ctx = ctx

    def run(
        self,
        args: Sequence[Any],
        *,
        capture: bool = True,
        check: bool = True,
        env_extra: Mapping[str, str] | None = None,
        input_text: str | None = None,
        stdout_path: Path | None = None,
        allow_nonzero: bool = False,
        log_command: bool = True,
        cwd: Path | None = None,
    ) -> RunResult:
        argv = [str(a) for a in args]
        display = redact_command(argv, env_extra)
        if self.ctx.dry_run:
            self.ctx.plan(display)
            return RunResult(0, "", "", argv)
        if log_command:
            self.ctx.log(f"+ {display}")
        env = os.environ.copy()
        if env_extra:
            env.update(env_extra)
        stdout_fh = None
        try:
            if stdout_path is not None:
                stdout_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                stdout_fh = open(stdout_path, "wb")
                proc = subprocess.run(
                    argv,
                    input=input_text.encode() if isinstance(input_text, str) else input_text,
                    env=env,
                    cwd=str(cwd) if cwd is not None else None,
                    stdout=stdout_fh,
                    stderr=subprocess.PIPE,
                    text=False,
                )
                stdout = ""
                stderr = proc.stderr.decode("utf-8", "replace")
            else:
                proc = subprocess.run(
                    argv,
                    input=input_text,
                    env=env,
                    cwd=str(cwd) if cwd is not None else None,
                    capture_output=capture,
                    text=True,
                )
                stdout = proc.stdout or ""
                stderr = proc.stderr or ""
        finally:
            if stdout_fh is not None:
                stdout_fh.close()
        result = RunResult(proc.returncode, stdout, stderr, argv)
        if proc.returncode != 0 and check and not allow_nonzero:
            detail = _redact_arg(stderr.strip()[:800])
            raise CutoverError(
                f"command failed ({proc.returncode}): {display}"
                + (f": {detail}" if detail else "")
            )
        return result


# ─── remote SSH / sudo -S runner ────────────────────────────────────────────


def build_remote_command(
    argv: Sequence[Any], *, sudo: bool = False, sudo_user: str | None = None
) -> str:
    quoted = " ".join(shlex.quote(str(a)) for a in argv)
    if not sudo:
        return quoted
    prefix = "sudo -S -p ''"
    if sudo_user:
        prefix += f" -u {shlex.quote(sudo_user)}"
    return f"{prefix} {quoted}"


class SSHRemote:
    def __init__(self, ctx: Context):
        self.ctx = ctx
        opts = ctx.opts
        self.host = getattr(opts, "remote_host", None) or DEFAULT_REMOTE_HOST
        self.user = getattr(opts, "remote_user", None) or DEFAULT_REMOTE_USER
        self.target = f"{self.user}@{self.host}"
        self.port = int(getattr(opts, "remote_port", None) or DEFAULT_REMOTE_PORT)
        self.identity = (
            getattr(opts, "ssh_identity", None)
            or os.environ.get("CALCO_CUTOVER_SSH_IDENTITY")
            or None
        )
        password_file = (
            getattr(opts, "sudo_password_file", None)
            or os.environ.get("CALCO_CUTOVER_SUDO_PASSWORD_FILE")
            or DEFAULT_SUDO_PASSWORD_FILE
        )
        self.password_file = Path(str(password_file)).expanduser()

    def validate_password_file(self) -> None:
        if not self.password_file.is_file() or not os.access(self.password_file, os.R_OK):
            raise CutoverError(
                f"sudo password file missing or unreadable: {self.password_file}"
            )
        mode = stat.S_IMODE(self.password_file.stat().st_mode)
        if mode & 0o077:
            raise CutoverError(
                f"sudo password file must not be group/world accessible (mode {oct(mode)}): {self.password_file}"
            )

    def _password_bytes(self) -> bytes:
        self.validate_password_file()
        try:
            data = self.password_file.read_bytes().rstrip(b"\r\n")
        except OSError as exc:
            raise CutoverError(f"unable to read sudo password file: {exc}") from exc
        if not data:
            raise CutoverError("sudo password file is empty")
        return data

    SSH_OPTIONS = (
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=accept-new",
    )

    def _ssh_argv(self, remote_command: str) -> list[str]:
        argv = ["ssh", *self.SSH_OPTIONS]
        if self.identity:
            argv += ["-i", str(Path(self.identity).expanduser()), "-o", "IdentitiesOnly=yes"]
        argv += [self.target, remote_command]
        return argv

    def _display(self, remote_command: str) -> str:
        prefix = ["ssh", *self.SSH_OPTIONS]
        if self.identity:
            prefix += ["-i", str(Path(self.identity).expanduser()), "-o", "IdentitiesOnly=yes"]
        return " ".join(prefix + [self.target, _redact_arg(remote_command)])

    @staticmethod
    def _sanitize(text: str, password: bytes | None) -> str:
        if password:
            try:
                secret = password.decode("utf-8")
            except UnicodeDecodeError:
                secret = ""
            if secret:
                text = text.replace(secret, "<redacted>")
        return _redact_arg(text)

    def run(
        self,
        argv: Sequence[Any],
        *,
        sudo: bool = False,
        sudo_user: str | None = None,
        capture: bool = True,
        stdout_path: Path | None = None,
        input_bytes: bytes | None = None,
        check: bool = True,
        allow_nonzero: bool = False,
    ) -> RunResult:
        remote_command = build_remote_command(argv, sudo=sudo, sudo_user=sudo_user)
        local_argv = self._ssh_argv(remote_command)
        display = self._display(remote_command)
        if self.ctx.dry_run:
            self.ctx.plan(display)
            return RunResult(0, "", "", local_argv)
        password = self._password_bytes() if sudo else None
        stdin_bytes: bytes | None = None
        if sudo:
            if input_bytes is not None:
                raise CutoverError("cannot combine sudo stdin password with input data")
            stdin_bytes = password + b"\n"  # type: ignore[operator]
        elif input_bytes is not None:
            stdin_bytes = input_bytes
        self.ctx.log(f"+ {display}")
        stdout_fh = None
        try:
            if stdout_path is not None:
                stdout_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                stdout_fh = open(stdout_path, "wb")
                proc = subprocess.run(
                    local_argv,
                    input=stdin_bytes,
                    stdout=stdout_fh,
                    stderr=subprocess.PIPE,
                    text=False,
                )
                stdout = ""
                stderr_raw = proc.stderr or b""
                stderr = stderr_raw.decode("utf-8", "replace")
            else:
                proc = subprocess.run(
                    local_argv,
                    input=stdin_bytes,
                    stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
                    stderr=subprocess.PIPE,
                    text=False,
                )
                stdout = (proc.stdout or b"").decode("utf-8", "replace")
                stderr = (proc.stderr or b"").decode("utf-8", "replace")
        finally:
            if stdout_fh is not None:
                stdout_fh.close()
        stdout = self._sanitize(stdout, password)
        stderr = self._sanitize(stderr, password)
        result = RunResult(proc.returncode, stdout, stderr, local_argv)
        if proc.returncode != 0 and check and not allow_nonzero:
            detail = stderr.strip()[:800]
            raise CutoverError(
                f"remote command failed ({proc.returncode}): {display}"
                + (f": {detail}" if detail else "")
            )
        return result

    @staticmethod
    def _sanitize_secrets(text: str, secrets: Sequence[str]) -> str:
        for secret in secrets:
            if secret:
                text = text.replace(secret, "<redacted>")
        return _redact_arg(text)

    def run_script(
        self,
        script_text: str,
        *,
        check: bool = True,
        secrets: Sequence[str] = (),
    ) -> RunResult:
        """Run a shell script on the remote host over stdin (no secrets in argv)."""
        local_argv = self._ssh_argv("sh -s")
        display = self._display("sh -s")
        if self.ctx.dry_run:
            self.ctx.plan(display + " <script via stdin>")
            return RunResult(0, "", "", local_argv)
        self.ctx.log(f"+ {display} <script via stdin>")
        proc = subprocess.run(
            local_argv,
            input=script_text.encode("utf-8"),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=False,
        )
        stdout = self._sanitize_secrets(
            (proc.stdout or b"").decode("utf-8", "replace"), secrets
        )
        stderr = self._sanitize_secrets(
            (proc.stderr or b"").decode("utf-8", "replace"), secrets
        )
        result = RunResult(proc.returncode, stdout, stderr, local_argv)
        if proc.returncode != 0 and check:
            raise CutoverError(
                f"remote script failed ({proc.returncode})"
                + (f": {stderr.strip()[:800]}" if stderr.strip() else "")
            )
        return result

    # ─── remote read-only / mutation helpers ────────────────────────────────

    def backend_active(self) -> bool:
        result = self.run(
            ["systemctl", "is-active", REMOTE_BACKEND_SERVICE],
            capture=True,
            allow_nonzero=True,
        )
        return result.returncode == 0 and result.stdout.strip() == "active"

    def health(self) -> bool:
        result = self.run(
            [
                "curl",
                "-fsS",
                "--max-time",
                "10",
                f"http://127.0.0.1:{self.port}/api/health",
            ],
            capture=True,
            allow_nonzero=True,
        )
        return result.returncode == 0 and result.stdout.strip() == "ok"

    def version(self) -> str:
        result = self.run(
            [
                "curl",
                "-fsS",
                "--max-time",
                "10",
                f"http://127.0.0.1:{self.port}/api/version",
            ],
            capture=True,
        )
        return result.stdout.strip()

    def check_sudo(self) -> None:
        self.run(["true"], sudo=True, capture=True)

    def env_names(self) -> list[str]:
        result = self.run(
            ["sh", "-c", "sed -n 's/=.*//p' /run/agenix/calcoEnv"],
            sudo=True,
            capture=True,
        )
        return [line.strip() for line in result.stdout.splitlines() if line.strip()]

    def active_imports_count(self) -> int:
        sql = (
            "SELECT count(*) FROM imports WHERE status IN ('pending','running')"
        )
        result = self.run(
            [
                "env",
                "PGOPTIONS=-c default_transaction_read_only=on",
                "psql",
                "-d",
                "calco",
                "-X",
                "-q",
                "-A",
                "-t",
                "-v",
                "ON_ERROR_STOP=1",
                "-c",
                sql,
            ],
            sudo=True,
            sudo_user="calco",
            capture=True,
        )
        try:
            return int(result.stdout.strip() or "0")
        except ValueError as exc:
            raise CutoverError("unable to parse remote active imports count") from exc

    def stop_backend(self) -> None:
        self.run(
            ["systemctl", "stop", REMOTE_BACKEND_SERVICE],
            sudo=True,
            capture=True,
        )
        if self.backend_active():
            raise CutoverError("calco-backend.service is still active after stop")

    def dump_prod(self, local_path: Path) -> None:
        temp = local_path.with_name(f".{local_path.name}.partial-{os.getpid()}")
        if temp.exists():
            temp.unlink()
        try:
            self.run(
                ["pg_dump", "-Fc", "-d", "calco"],
                sudo=True,
                sudo_user="calco",
                capture=True,
                stdout_path=temp,
            )
            if not temp.is_file() or temp.stat().st_size == 0:
                raise CutoverError("remote pg_dump did not produce a non-empty dump")
            os.chmod(temp, 0o600)
            os.replace(temp, local_path)
        finally:
            if temp.exists():
                temp.unlink(missing_ok=True)

    def pg_baseline(self) -> dict[str, Any]:
        migrations_sql = (
            "SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)::text FROM ("
            "SELECT version, description, success, encode(checksum,'hex') AS checksum "
            "FROM _sqlx_migrations ORDER BY version) t"
        )
        result = self.run(
            [
                "env",
                "PGOPTIONS=-c default_transaction_read_only=on",
                "psql",
                "-d",
                "calco",
                "-X",
                "-q",
                "-A",
                "-t",
                "-v",
                "ON_ERROR_STOP=1",
                "-c",
                migrations_sql,
            ],
            sudo=True,
            sudo_user="calco",
            capture=True,
        )
        try:
            rows = json.loads(result.stdout.strip() or "[]")
        except json.JSONDecodeError as exc:
            raise CutoverError(f"remote psql returned invalid migration JSON: {exc}") from exc
        migrations = [
            {
                "version": int(row["version"]),
                "description": str(row["description"]),
                "success": int(row["success"]),
                "checksum": str(row["checksum"]),
            }
            for row in rows
        ]
        if not migrations:
            raise CutoverError("remote calco has no _sqlx_migrations rows")
        counts = self._remote_counts("calco", via_psql=True)
        return {"migrations": migrations, "counts": counts}

    def _counts_sql(self) -> str:
        parts = [f"SELECT '{t}', count(*) FROM {t}" for t in APP_TABLES]
        return " UNION ALL ".join(parts) + " ORDER BY 1"

    def _remote_counts(self, db_name: str, *, via_psql: bool) -> dict[str, int]:
        sql = self._counts_sql()
        if via_psql:
            result = self.run(
                [
                    "env",
                    "PGOPTIONS=-c default_transaction_read_only=on",
                    "psql",
                    "-d",
                    db_name,
                    "-X",
                    "-q",
                    "-A",
                    "-t",
                    "-F",
                    "|",
                    "-v",
                    "ON_ERROR_STOP=1",
                    "-c",
                    sql,
                ],
                sudo=True,
                sudo_user="calco",
                capture=True,
            )
        else:
            raise CutoverError("unsupported counts backend")
        counts: dict[str, int] = {}
        for line in result.stdout.splitlines():
            if "|" not in line:
                continue
            name, value = line.split("|", 1)
            try:
                counts[name] = int(value)
            except ValueError as exc:
                raise CutoverError("unable to parse remote counts output") from exc
        if set(counts) != set(APP_TABLES):
            raise CutoverError("remote counts query did not return all 24 app tables")
        return counts

    def effective_database_url(self) -> str:
        script = (
            "pid=$(systemctl show calco-backend.service -p MainPID --value); "
            "if [ -z \"$pid\" ] || [ \"$pid\" = \"0\" ]; then exit 3; fi; "
            "tr '\\0' '\\n' < /proc/$pid/environ | grep -m1 '^DATABASE_URL='"
        )
        result = self.run(
            ["sh", "-c", script], sudo=True, capture=True, allow_nonzero=True
        )
        if result.returncode != 0:
            return ""
        line = result.stdout.strip().splitlines()[0] if result.stdout.strip() else ""
        if not line.startswith("DATABASE_URL="):
            return ""
        return line[len("DATABASE_URL=") :]

    def migrate_unit_text(self) -> str:
        return self.run(
            ["systemctl", "cat", REMOTE_MIGRATE_SERVICE], capture=True
        ).stdout

    def backup_timer_active(self) -> bool:
        result = self.run(
            ["systemctl", "is-active", REMOTE_BACKUP_TIMER],
            capture=True,
            allow_nonzero=True,
        )
        return result.returncode == 0 and result.stdout.strip() == "active"

    def backup_timer_enabled(self) -> bool:
        result = self.run(
            ["systemctl", "is-enabled", REMOTE_BACKUP_TIMER],
            capture=True,
            allow_nonzero=True,
        )
        return result.returncode == 0 and result.stdout.strip() in {"enabled", "linked"}

    def stop_backup_timer(self) -> None:
        self.run(
            ["systemctl", "stop", REMOTE_BACKUP_TIMER],
            sudo=True,
            capture=True,
            allow_nonzero=True,
        )

    def start_backend(self) -> None:
        self.run(
            ["systemctl", "start", REMOTE_BACKEND_SERVICE],
            sudo=True,
            capture=True,
        )

    def wait_health(self, timeout: float = 60.0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.health():
                return True
            time.sleep(1.0)
        return False

    def postgres_data_dir_exists(self) -> bool:
        result = self.run(
            ["test", "-d", "/var/lib/postgresql"],
            sudo=True,
            capture=True,
            allow_nonzero=True,
        )
        return result.returncode == 0

    def postgres_loaded(self) -> bool:
        result = self.run(
            ["systemctl", "show", "postgresql.service", "-p", "LoadState", "--value"],
            capture=True,
            allow_nonzero=True,
        )
        return result.returncode == 0 and result.stdout.strip() == "loaded"

    def list_backup_artifacts(self) -> list[str]:
        result = self.run(
            ["ls", "-1", BACKUP_DIR_REMOTE],
            sudo=True,
            capture=True,
            allow_nonzero=True,
        )
        if result.returncode != 0:
            return []
        return sorted(
            line.strip()
            for line in result.stdout.splitlines()
            if BACKUP_PATTERN.fullmatch(line.strip())
        )

    def start_backup_service(self) -> None:
        self.run(
            ["systemctl", "start", REMOTE_BACKUP_SERVICE],
            sudo=True,
            capture=True,
        )

    def artifact_stat(self, name: str) -> tuple[int, str, str]:
        result = self.run(
            ["stat", "-c", "%a %U %G", f"{BACKUP_DIR_REMOTE}/{name}"],
            sudo=True,
            capture=True,
        )
        parts = result.stdout.strip().split()
        if len(parts) != 3:
            raise CutoverError("unable to stat remote backup artifact")
        try:
            mode = int(parts[0], 8)
        except ValueError as exc:
            raise CutoverError("invalid remote artifact mode") from exc
        return mode, parts[1], parts[2]

    def resolve_backup_tools(self) -> tuple[str, str]:
        """Resolve absolute store-path sqlite3/zstd used by calco-backup.service."""
        texts: list[str] = []
        texts.append(self.run(["systemctl", "cat", REMOTE_BACKUP_UNIT], capture=True).stdout)
        exec_start = ""
        try:
            exec_start = self.run(
                ["systemctl", "show", REMOTE_BACKUP_UNIT, "-p", "ExecStart", "--value"],
                capture=True,
                allow_nonzero=True,
            ).stdout
            texts.append(exec_start)
        except CutoverError:
            pass
        # If the unit only names a generated start script, read that script
        # (never arbitrary binaries) to find its PATH/store references.
        for token in re.findall(r"/nix/store/[^\s\"';]+", exec_start):
            if token.endswith("calco-backup-start"):
                try:
                    script_text = self.run(
                        ["cat", token], capture=True, allow_nonzero=True
                    ).stdout
                except CutoverError:
                    script_text = ""
                if script_text:
                    texts.append(script_text)
        combined = "\n".join(texts)
        sqlite_bin = ""
        zstd_bin = ""
        for match in re.findall(r"/nix/store/[A-Za-z0-9._+-]+/bin", combined):
            if "-sqlite-" in match and not sqlite_bin:
                sqlite_bin = f"{match}/sqlite3"
            if "-zstd-" in match and not zstd_bin:
                zstd_bin = f"{match}/zstd"
        if not sqlite_bin or not zstd_bin:
            raise CutoverError(
                "unable to resolve remote store sqlite3/zstd paths from calco-backup unit"
            )
        return sqlite_bin, zstd_bin

    def verify_artifact(self, name: str) -> dict[str, Any]:
        sqlite_bin, zstd_bin = self.resolve_backup_tools()
        artifact = f"{BACKUP_DIR_REMOTE}/{name}"
        temp = f"/tmp/calco-verify-{os.getpid()}-{int(time.time())}.db"
        try:
            self.run(
                [
                    "sh",
                    "-c",
                    f"umask 077; {shlex.quote(zstd_bin)} -dc {shlex.quote(artifact)} > {shlex.quote(temp)}",
                ],
                sudo=True,
                capture=True,
            )
            integrity = self.run(
                [sqlite_bin, temp, "PRAGMA integrity_check;"], sudo=True, capture=True
            ).stdout.strip()
            if integrity != "ok":
                raise CutoverError("remote backup integrity_check is not ok")
            fk = self.run(
                [sqlite_bin, temp, "PRAGMA foreign_key_check;"], sudo=True, capture=True
            ).stdout.strip()
            if fk:
                raise CutoverError("remote backup foreign_key_check is not empty")
            counts = self._parse_sqlite_counts(
                self.run(
                    [sqlite_bin, temp, self._counts_sql()], sudo=True, capture=True
                ).stdout
            )
            mig_out = self.run(
                [
                    sqlite_bin,
                    temp,
                    "SELECT version, description, success, length(checksum), hex(checksum) "
                    "FROM _sqlx_migrations ORDER BY version",
                ],
                sudo=True,
                capture=True,
            ).stdout.strip()
            mig_rows = [line.split("|") for line in mig_out.splitlines() if line]
            if len(mig_rows) != 1 or mig_rows[0][:4] != ["1", "baseline", "1", "48"]:
                raise CutoverError("remote backup sqlx migration bookkeeping mismatch")
            baseline = REPO_ROOT / "backend" / "migrations" / "sqlite" / "0001_baseline.sql"
            expected_hex = hashlib.sha384(baseline.read_bytes()).hexdigest().upper()
            if len(mig_rows[0]) < 5 or mig_rows[0][4].upper() != expected_hex:
                raise CutoverError("remote backup sqlx migration checksum mismatch")
            return {"counts": counts, "migrations": mig_rows}
        finally:
            self.run(
                ["rm", "-f", temp], sudo=True, capture=True, allow_nonzero=True
            )

    @staticmethod
    def _parse_sqlite_counts(text: str) -> dict[str, int]:
        counts: dict[str, int] = {}
        for line in text.splitlines():
            if "|" not in line:
                continue
            name, value = line.split("|", 1)
            try:
                counts[name] = int(value)
            except ValueError as exc:
                raise CutoverError("unable to parse sqlite counts output") from exc
        if set(counts) != set(APP_TABLES):
            raise CutoverError("sqlite counts query did not return all 24 app tables")
        return counts

    def live_counts(self) -> dict[str, int]:
        sqlite_bin, _ = self.resolve_backup_tools()
        result = self.run(
            [sqlite_bin, "-readonly", SQLITE_DB_REMOTE, self._counts_sql()],
            sudo=True,
            sudo_user="calco",
            capture=True,
        )
        return self._parse_sqlite_counts(result.stdout)

    def _run_remote_shell_sudo(self, script: str) -> RunResult:
        return self.run(["sh", "-c", script], sudo=True, capture=True)

    def install_artifact(self, local_artifact: Path, expected_sha: str, *, replace: bool) -> dict[str, Any]:
        temp_dir = ""
        try:
            temp_dir = self.run(
                ["mktemp", "-d", "/tmp/calco-cutover-XXXXXX"], capture=True
            ).stdout.strip()
            if not temp_dir.startswith("/tmp/calco-cutover-"):
                raise CutoverError("remote mktemp returned an unexpected path")
            remote_tmp = f"{temp_dir}/calco.db"
            scp_argv = ["scp", *self.SSH_OPTIONS]
            if self.identity:
                scp_argv += [
                    "-i",
                    str(Path(self.identity).expanduser()),
                    "-o",
                    "IdentitiesOnly=yes",
                ]
            scp_argv += [str(local_artifact), f"{self.target}:{remote_tmp}"]
            self.ctx.runner.run(scp_argv, capture=True)
            exists_out = self.run(
                [
                    "sh",
                    "-c",
                    f"test -e {SQLITE_DB_REMOTE} && echo yes || echo no",
                ],
                sudo=True,
                capture=True,
            ).stdout.strip()
            sidecars = []
            for suffix in ("-wal", "-shm", "-journal"):
                side_exists = self.run(
                    [
                        "sh",
                        "-c",
                        f"test -e {SQLITE_DB_REMOTE}{suffix} && echo yes || echo no",
                    ],
                    sudo=True,
                    capture=True,
                ).stdout.strip()
                if side_exists == "yes":
                    sidecars.append(suffix)
            backup_path = None
            if exists_out == "yes" or sidecars:
                remote_sha = ""
                if exists_out == "yes":
                    remote_sha = self.run(
                        ["sha256sum", SQLITE_DB_REMOTE], sudo=True, capture=True
                    ).stdout.strip().split()[0]
                    if remote_sha == expected_sha and not sidecars:
                        stat_out = self.run(
                            ["stat", "-c", "%a %U %G", SQLITE_DB_REMOTE],
                            sudo=True,
                            capture=True,
                        ).stdout.strip().split()
                        if stat_out != ["600", "calco", "calco"]:
                            raise CutoverError(
                                f"existing remote calco.db has unexpected ownership/mode: {' '.join(stat_out)}"
                            )
                        return {"noop": True, "sha256": remote_sha, "backup": None}
                if not replace:
                    raise CutoverError(
                        "remote /var/lib/calco/calco.db or sidecars exist and differ from staged artifact; pass --replace"
                    )
                timestamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
                backup = f"{BACKUP_DIR_REMOTE}/pre-install-{timestamp}.db"
                backup_script = (
                    f"set -e; install -d -m 0750 -o calco -g calco {shlex.quote(BACKUP_DIR_REMOTE)}; "
                    f"src={shlex.quote(SQLITE_DB_REMOTE)}; dst={shlex.quote(backup)}; "
                    'if [ -e "$src" ]; then install -m 0600 -o calco -g calco "$src" "$dst"; fi; '
                    'for s in -wal -shm -journal; do if [ -e "$src$s" ]; then '
                    'install -m 0600 -o calco -g calco "$src$s" "$dst$s"; fi; done'
                )
                self._run_remote_shell_sudo(backup_script)
                backup_path = backup
            self.run(
                [
                    "install",
                    "-d",
                    "-m",
                    "0750",
                    "-o",
                    "calco",
                    "-g",
                    "calco",
                    SQLITE_DIR_REMOTE,
                ],
                sudo=True,
                capture=True,
            )
            self.run(
                ["rm", "-f", f"{SQLITE_DB_REMOTE}-wal", f"{SQLITE_DB_REMOTE}-shm", f"{SQLITE_DB_REMOTE}-journal"],
                sudo=True,
                capture=True,
            )
            self.run(
                [
                    "install",
                    "-o",
                    "calco",
                    "-g",
                    "calco",
                    "-m",
                    "0600",
                    remote_tmp,
                    SQLITE_DB_REMOTE,
                ],
                sudo=True,
                capture=True,
            )
            remote_sha = self.run(
                ["sha256sum", SQLITE_DB_REMOTE], sudo=True, capture=True
            ).stdout.strip().split()[0]
            if remote_sha != expected_sha:
                raise CutoverError("remote installed calco.db sha256 mismatch")
            stat_out = self.run(
                ["stat", "-c", "%a %U %G", SQLITE_DB_REMOTE],
                sudo=True,
                capture=True,
            ).stdout.strip().split()
            if stat_out != ["600", "calco", "calco"]:
                raise CutoverError(
                    f"remote installed calco.db has unexpected ownership/mode: {' '.join(stat_out)}"
                )
            for suffix in ("-wal", "-shm", "-journal"):
                left = self.run(
                    [
                        "sh",
                        "-c",
                        f"test -e {SQLITE_DB_REMOTE}{suffix} && echo yes || echo no",
                    ],
                    sudo=True,
                    capture=True,
                ).stdout.strip()
                if left == "yes":
                    raise CutoverError(f"stale remote SQLite sidecar remains: {suffix}")
            return {"noop": False, "sha256": remote_sha, "backup": backup_path}
        finally:
            if temp_dir:
                self.run(
                    ["rm", "-rf", temp_dir],
                    capture=True,
                    allow_nonzero=True,
                )

    def rollback_backup(self, timestamp: str) -> dict[str, Any]:
        backup_path = f"{BACKUP_DIR_REMOTE}/rollback-{timestamp}.db"
        script = (
            f"set -e; install -d -m 0750 -o calco -g calco {shlex.quote(BACKUP_DIR_REMOTE)}; "
            f"src={shlex.quote(SQLITE_DB_REMOTE)}; dst={shlex.quote(backup_path)}; "
            'install -m 0600 -o calco -g calco "$src" "$dst"; '
            'for s in -wal -shm; do if [ -e "$src$s" ]; then '
            'install -m 0600 -o calco -g calco "$src$s" "$dst$s"; fi; done'
        )
        self._run_remote_shell_sudo(script)
        return {"path": backup_path}

    def smoke_authenticated_checks(
        self,
        *,
        username: str,
        password: str,
        api_key: str,
    ) -> None:
        def q(value: str) -> str:
            return shlex.quote(value)

        login_json = json.dumps(
            {"username": username, "password": password},
            separators=(",", ":"),
        )
        mcp_body = json.dumps(
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": {"name": "search_foods", "arguments": {"query": "apple"}},
            },
            separators=(",", ":"),
        )
        script = f"""
set -e
tmp=$(mktemp -d /tmp/calco-smoke-XXXXXX)
trap 'rm -rf "$tmp"' EXIT
base=http://127.0.0.1:{self.port}
printf '%s' {q(login_json)} > "$tmp/login.json"
printf 'Authorization: Bearer %s\\nAccept: application/json, text/event-stream\\n' {q(api_key)} > "$tmp/auth-header"
printf '%s' {q(mcp_body)} > "$tmp/mcp.json"
chmod 600 "$tmp/login.json" "$tmp/auth-header" "$tmp/mcp.json"
curl -fsS -D "$tmp/login.headers" -H 'Content-Type: application/json' --data-binary @"$tmp/login.json" "$base/api/auth/login" > "$tmp/login.out"
cookie=$(tr -d '\\r' < "$tmp/login.headers" | grep -i '^set-cookie:' | head -n 1 | sed 's/^[^:]*:[[:space:]]*//' | cut -d';' -f1)
test -n "$cookie"
printf 'Cookie: %s\\n' "$cookie" > "$tmp/cookie-header"
chmod 600 "$tmp/cookie-header"
curl -fsS -H @"$tmp/cookie-header" "$base/api/auth/session" | grep -Fq {q(username)}
curl -fsS -H @"$tmp/cookie-header" "$base/api/foods/search?q=apple" > /dev/null
today=$(date -u +%F)
from=$(date -u -d "$today -30 days" +%F)
curl -fsS -H @"$tmp/cookie-header" "$base/api/logs?log_date=$today" > /dev/null
curl -fsS -H @"$tmp/cookie-header" "$base/api/logs/recent-items?from_date=$from&to_date=$today" > /dev/null
curl -fsS -H @"$tmp/cookie-header" "$base/api/goal?date=$today" > /dev/null
curl -fsS -H @"$tmp/auth-header" -H 'Content-Type: application/json' --data-binary @"$tmp/mcp.json" "$base/api/mcp" | grep -q '"result"'
"""
        self.run_script(
            script, check=True, secrets=(username, password, api_key)
        )

    def effective_database_url_plan(self) -> str:
        return (
            "ssh host sudo -S -p '' sh -c \"read /proc/$(systemctl show calco-backend -p MainPID --value)/environ DATABASE_URL\""
        )


# ─── state / filesystem helpers ─────────────────────────────────────────────


def ensure_work_dir(ctx: Context) -> None:
    if ctx.dry_run:
        return
    ctx.work_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        os.chmod(ctx.work_dir, 0o700)
    except OSError:
        pass
    for sub in ("dumps", "reports", "pristine", "parity", "rollback"):
        subpath = ctx.work_dir / sub
        subpath.mkdir(parents=True, exist_ok=True, mode=0o700)
        try:
            os.chmod(subpath, 0o700)
        except OSError:
            pass


def load_state(work_dir: Path) -> dict[str, Any]:
    path = work_dir / "state.json"
    if not path.is_file():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return {}
    return data if isinstance(data, dict) else {}


def save_state(ctx: Context) -> None:
    if ctx.dry_run:
        return
    ensure_work_dir(ctx)
    path = ctx.work_dir / "state.json"
    tmp = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    tmp.write_text(json.dumps(ctx.state, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def write_private_text(ctx: Context, path: Path, text: str) -> None:
    if ctx.dry_run:
        return
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    tmp = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    tmp.write_text(text, encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def atomic_copy_private(src: Path, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, temp_name = tempfile.mkstemp(prefix=f".{dest.name}.tmp-", dir=str(dest.parent))
    os.close(fd)
    temp_path = Path(temp_name)
    try:
        with src.open("rb") as source, temp_path.open("wb") as target:
            shutil.copyfileobj(source, target)
            target.flush()
            os.fsync(target.fileno())
        os.chmod(temp_path, 0o600)
        os.replace(temp_path, dest)
    finally:
        if temp_path.exists():
            temp_path.unlink(missing_ok=True)


def port_is_open(port: int, host: str = "127.0.0.1") -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.settimeout(0.3)
        if sock.connect_ex((host, port)) == 0:
            return True
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind((host, port))
        except OSError:
            return True
        return False


def require_ports_free() -> None:
    for port in LOOPBACK_PORTS:
        if port == NEVER_PORT:
            raise CutoverError("refusing port 3001")
        if port_is_open(port):
            raise CutoverError(f"required local cutover port {port} is already in use")


def require_tools(names: Sequence[str]) -> None:
    missing = [name for name in names if shutil.which(name) is None]
    if missing:
        raise CutoverError(f"missing required tool(s): {', '.join(sorted(missing))}")


def tool_path(name: str) -> str:
    resolved = shutil.which(name)
    if resolved is None:
        raise CutoverError(f"required tool not found: {name}")
    return resolved


def check_writable_or_parent(path: Path) -> bool:
    if path.exists():
        return os.access(path, os.W_OK)
    current = path
    while not current.exists():
        if current.parent == current:
            break
        current = current.parent
    return os.access(current, os.W_OK)


def resolve_pg_url(ctx: Context) -> str:
    raw = (
        getattr(ctx.opts, "pg_url", None)
        or os.environ.get("CALCO_CUTOVER_LOCAL_PG_URL")
        or DEFAULT_LOCAL_PG_URL
    )
    try:
        require_cutover_target_url(
            raw,
            allowed=(CUTOVER_MAINTENANCE_DATABASE,),
            role="local maintenance",
        )
    except DbGuardError as exc:
        raise CutoverError(str(exc)) from exc
    return raw


def resolve_restore_db(args: argparse.Namespace) -> str:
    name = getattr(args, "restore_db", CUTOVER_RESTORE_DATABASE) or CUTOVER_RESTORE_DATABASE
    try:
        return require_cutover_database_name(
            name,
            allowed=(CUTOVER_RESTORE_DATABASE,),
            role="restore target",
        )
    except DbGuardError as exc:
        raise CutoverError(str(exc)) from exc


def resolve_restore_url(pg_url: str, restore_db: str) -> str:
    restore_url = url_with_database(pg_url, restore_db)
    try:
        require_cutover_target_url(
            restore_url,
            allowed=(CUTOVER_RESTORE_DATABASE,),
            role="restore target",
        )
    except DbGuardError as exc:
        raise CutoverError(str(exc)) from exc
    return restore_url


def resolve_backend_path(raw: str | None, label: str) -> Path:
    if not raw:
        raise CutoverError(f"--{label} PATH is required")
    path = Path(raw).expanduser()
    if not path.is_file() or not os.access(path, os.X_OK):
        raise CutoverError(f"--{label} is not an executable file: {path}")
    return path


def guard_self_checks() -> None:
    checks = [
        lambda: require_cutover_database_name("calco", allowed=(CUTOVER_RESTORE_DATABASE,)),
        lambda: require_cutover_database_name("calco", allowed=("calco",)),
        lambda: require_cutover_target_url(
            "postgres://u:p@localhost:5432/calco",
            allowed=(CUTOVER_RESTORE_DATABASE,),
        ),
        lambda: require_migration_source(
            "postgres://u:p@localhost:5432/calco", allow_source_database="calco"
        ),
        lambda: require_cutover_target_url(
            "postgres://u:p@localhost:5432/calco_prod_restore?dbname=calco",
            allowed=(CUTOVER_RESTORE_DATABASE,),
        ),
    ]
    for check in checks:
        try:
            check()
        except DbGuardError:
            continue
        raise CutoverError("db_guard did not reject forbidden database target/DSN")
    require_migration_source(
        "postgres://u:p@localhost:5432/calco_prod_restore",
        allow_source_database=CUTOVER_RESTORE_DATABASE,
    )
    require_cutover_target_url(
        "postgres://u:p@localhost:5432/calco_prod_restore",
        allowed=(CUTOVER_RESTORE_DATABASE,),
    )


# ─── local psql / report validation ─────────────────────────────────────────


def psql_url_command(
    url: str, sql: str, *, readonly: bool = False
) -> tuple[list[str], dict[str, str]]:
    env = {"PGCLIENTENCODING": "UTF8"}
    if readonly:
        env["PGOPTIONS"] = "-c default_transaction_read_only=on"
    return (
        [
            "psql",
            url,
            "-X",
            "-q",
            "-A",
            "-t",
            "-v",
            "ON_ERROR_STOP=1",
            "-c",
            sql,
        ],
        env,
    )


def psql_scalar_url(
    runner: CommandRunner, url: str, sql: str, *, readonly: bool = True
) -> str:
    args, env = psql_url_command(url, sql, readonly=readonly)
    return runner.run(args, capture=True, env_extra=env).stdout.strip()


def psql_migrations_rows(
    runner: CommandRunner, url: str, *, readonly: bool = True
) -> list[dict[str, Any]]:
    sql = (
        "SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)::text FROM ("
        "SELECT version, description, success, encode(checksum,'hex') AS checksum "
        "FROM _sqlx_migrations ORDER BY version) t"
    )
    args, env = psql_url_command(url, sql, readonly=readonly)
    result = runner.run(args, capture=True, env_extra=env)
    output = result.stdout.strip()
    if not output:
        return []
    try:
        rows = json.loads(output)
    except json.JSONDecodeError as exc:
        raise CutoverError(f"local psql returned invalid migration JSON: {exc}") from exc
    if not isinstance(rows, list):
        raise CutoverError("local psql migration query did not return a list")
    return [
        {
            "version": int(row["version"]),
            "description": str(row["description"]),
            "success": int(row["success"]),
            "checksum": str(row["checksum"]),
        }
        for row in rows
    ]


def local_counts(runner: CommandRunner, url: str) -> dict[str, int]:
    parts = [f"SELECT '{t}', count(*) FROM {t}" for t in APP_TABLES]
    sql = " UNION ALL ".join(parts) + " ORDER BY 1"
    args, env = psql_url_command(url, sql, readonly=True)
    result = runner.run(
        args, capture=True, env_extra=env
    )
    counts: dict[str, int] = {}
    for line in result.stdout.splitlines():
        if "|" not in line:
            continue
        name, value = line.split("|", 1)
        try:
            counts[name] = int(value)
        except ValueError as exc:
            raise CutoverError("unable to parse local counts output") from exc
    if set(counts) != set(APP_TABLES):
        raise CutoverError("local counts query did not return all 24 app tables")
    return counts


_HEX64 = re.compile(r"^[0-9a-f]{64}$")
_HEX96 = re.compile(r"^[0-9a-f]{96}$")
_COLUMN_KINDS = {"uuid", "timestamp", "date", "float", "int", "text", "json"}


def _is_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def validate_migrate_report(
    report: Any, *, source_database: str = CUTOVER_RESTORE_DATABASE
) -> list[str]:
    """Fail-closed validator for migrate.py's report (all fields/types/checks)."""
    problems: list[str] = []
    if not isinstance(report, Mapping):
        return ["report is not an object"]

    def require_type(container: Mapping[str, Any], field: str, types_: tuple[type, ...]) -> Any:
        if field not in container:
            problems.append(f"missing report field {field}")
            return None
        value = container[field]
        if isinstance(value, bool) and bool not in types_:
            problems.append(f"invalid type for report field {field}")
            return None
        if not isinstance(value, types_):
            problems.append(f"invalid type for report field {field}")
            return None
        return value

    format_version = require_type(report, "format_version", (int,))
    if _is_int(format_version) and format_version != 1:
        problems.append("report format_version must be 1")
    migrated_at = require_type(report, "migrated_at", (str,))
    if isinstance(migrated_at, str) and not migrated_at.strip():
        problems.append("report migrated_at must be non-empty")
    elapsed = require_type(report, "elapsed_seconds", (int, float))
    if isinstance(elapsed, (int, float)) and not isinstance(elapsed, bool) and elapsed < 0:
        problems.append("report elapsed_seconds must be non-negative")
    require_type(report, "source_database", (str,))
    require_type(report, "seed_rows_cleared", (dict,))
    require_type(report, "tables", (dict,))
    require_type(report, "checks", (dict,))
    require_type(report, "failures", (list,))
    clean = require_type(report, "clean", (bool,))
    if clean is not True:
        problems.append("report clean is not true")
    if report.get("failures") != []:
        problems.append("report failures is not empty")
    if report.get("source_database") != source_database:
        problems.append(f"source_database must be {source_database!r}")

    seed = report.get("seed_rows_cleared")
    if isinstance(seed, dict):
        for key, value in seed.items():
            if not isinstance(key, str) or not _is_int(value) or value < 0:
                problems.append("seed_rows_cleared must map table names to non-negative integers")
                break

    tables = report.get("tables")
    if isinstance(tables, dict):
        if set(tables) != set(APP_TABLES):
            problems.append("tables must contain exactly the 24 application tables")
        for table in APP_TABLES:
            if table not in tables:
                continue
            entry = tables[table]
            if not isinstance(entry, Mapping):
                problems.append(f"{table}: entry is not an object")
                continue
            entry_types = {
                "row_count": (int,),
                "expected_row_count": (int,),
                "checksum": (str,),
                "expected_checksum": (str,),
                "column_types": (dict,),
                "raw_encoding": (dict,),
                "json_canonical": (bool,),
                "spot_checks": (dict,),
            }
            for key, types_ in entry_types.items():
                if key not in entry:
                    problems.append(f"{table}: missing field {key}")
                    continue
                value = entry[key]
                if isinstance(value, bool) and bool not in types_:
                    problems.append(f"{table}: {key} has invalid type")
                elif not isinstance(value, types_):
                    problems.append(f"{table}: {key} has invalid type")
            row_count = entry.get("row_count")
            expected_row_count = entry.get("expected_row_count")
            if _is_int(row_count) and row_count < 0:
                problems.append(f"{table}: row_count is negative")
            if not _is_int(row_count) or not _is_int(expected_row_count) or expected_row_count != row_count:
                problems.append(f"{table}: row_count mismatch")
            checksum = entry.get("checksum")
            expected_checksum = entry.get("expected_checksum")
            if not isinstance(checksum, str) or not _HEX64.fullmatch(checksum):
                problems.append(f"{table}: checksum must be 64 lowercase hex")
            if expected_checksum != checksum:
                problems.append(f"{table}: expected_checksum mismatch")
            col_types = entry.get("column_types")
            if isinstance(col_types, dict):
                if not col_types:
                    problems.append(f"{table}: column_types is empty")
                for col, kind in col_types.items():
                    if not isinstance(col, str) or not isinstance(kind, str) or kind not in _COLUMN_KINDS:
                        problems.append(f"{table}: invalid column_types entry")
                        break
            if entry.get("json_canonical") is not True:
                problems.append(f"{table}: json_canonical is not true")
            raw = entry.get("raw_encoding")
            if isinstance(raw, dict):
                if raw.get("checked") is not True:
                    problems.append(f"{table}: raw_encoding not checked")
                for kind in ("uuid", "timestamp"):
                    kind_map = raw.get(kind)
                    if not isinstance(kind_map, dict):
                        problems.append(f"{table}: raw_encoding missing {kind} map")
                        continue
                    for col, digest in kind_map.items():
                        if not isinstance(col, str) or not isinstance(digest, Mapping):
                            problems.append(f"{table}: raw_encoding {kind}.{col} invalid")
                            continue
                        if digest.get("match") is not True:
                            problems.append(f"{table}: raw_encoding {kind}.{col} mismatch")
                        for dk in ("source_digest", "sqlite_digest"):
                            dv = digest.get(dk)
                            if not isinstance(dv, str) or not _HEX64.fullmatch(dv):
                                problems.append(f"{table}: raw_encoding {kind}.{col}.{dk} invalid")
                        if digest.get("source_digest") != digest.get("sqlite_digest"):
                            problems.append(f"{table}: raw_encoding {kind}.{col} digest mismatch")
            if not isinstance(entry.get("spot_checks"), dict):
                problems.append(f"{table}: spot_checks has invalid type")

    checks = report.get("checks")
    if isinstance(checks, dict):
        required_checks = (
            "integrity_check",
            "foreign_key_check",
            "raw_encoding",
            "schema",
            "sqlx_migrations",
            "manifest",
            "seed_validation",
            "source_snapshot",
        )
        for name in required_checks:
            if name not in checks or not isinstance(checks[name], Mapping):
                problems.append(f"missing or invalid check {name}")
        integrity = checks.get("integrity_check")
        if isinstance(integrity, Mapping):
            if integrity.get("ok") is not True or integrity.get("result") != "ok":
                problems.append("integrity_check not ok")
        fk = checks.get("foreign_key_check")
        if isinstance(fk, Mapping):
            if fk.get("ok") is not True or fk.get("violations") != []:
                problems.append("foreign_key_check failed")
        raw_check = checks.get("raw_encoding")
        if isinstance(raw_check, Mapping):
            if (
                raw_check.get("checked") is not True
                or raw_check.get("ok") is not True
                or not _is_int(raw_check.get("columns_checked"))
                or raw_check.get("columns_checked", 0) <= 0
            ):
                problems.append("raw_encoding check failed")
        schema = checks.get("schema")
        if isinstance(schema, Mapping):
            if schema.get("ok") is not True or schema.get("mismatches") != []:
                problems.append("schema check failed")
            if "baseline_objects" in schema and (
                not _is_int(schema.get("baseline_objects")) or schema.get("baseline_objects", 0) <= 0
            ):
                problems.append("schema baseline_objects invalid")
        sqlx_mig = checks.get("sqlx_migrations")
        if isinstance(sqlx_mig, Mapping):
            if (
                sqlx_mig.get("valid") is not True
                or not _is_int(sqlx_mig.get("version"))
                or sqlx_mig.get("version") != 1
                or sqlx_mig.get("description") != "baseline"
                or not _is_int(sqlx_mig.get("success"))
                or sqlx_mig.get("success") != 1
                or not _is_int(sqlx_mig.get("checksum_length"))
                or sqlx_mig.get("checksum_length") != 48
                or not isinstance(sqlx_mig.get("checksum_sha384"), str)
                or not _HEX96.fullmatch(sqlx_mig.get("checksum_sha384", ""))
                or sqlx_mig.get("expected_checksum_sha384") != sqlx_mig.get("checksum_sha384")
            ):
                problems.append("sqlx_migrations bookkeeping check failed")
        manifest = checks.get("manifest")
        if isinstance(manifest, Mapping):
            if not isinstance(manifest.get("checked"), bool) or manifest.get("valid") is not True:
                problems.append("manifest check failed")
        seed_check = checks.get("seed_validation")
        if isinstance(seed_check, Mapping):
            if (
                seed_check.get("ok") is not True
                or seed_check.get("missing_baseline_nutrients") != []
                or seed_check.get("missing_baseline_units") != []
                or seed_check.get("extra_source_nutrients") != []
                or seed_check.get("extra_source_units") != []
                or not isinstance(seed_check.get("required_nutrients"), list)
                or not isinstance(seed_check.get("required_units"), list)
                or not _is_int(seed_check.get("source_nutrients_count"))
                or seed_check.get("source_nutrients_count", -1) < 0
                or not _is_int(seed_check.get("source_units_count"))
                or seed_check.get("source_units_count", -1) < 0
            ):
                problems.append("seed_validation check failed")
        src = checks.get("source_snapshot")
        if isinstance(src, Mapping):
            if (
                src.get("exported") is not True
                or not isinstance(src.get("mode"), str)
                or not src.get("mode")
                or not isinstance(src.get("isolation"), str)
                or not src.get("isolation")
                or any(
                    src.get(k) is not True
                    for k in (
                        "used_for_schema",
                        "used_for_copy",
                        "used_for_oracle",
                        "used_for_raw_digests",
                        "used_for_seed_codes",
                    )
                )
            ):
                problems.append("source_snapshot check failed")
    return problems

def check_sqlite_artifact_pristine(path: Path) -> list[str]:
    problems: list[str] = []
    for suffix in ("-wal", "-shm", "-journal"):
        if Path(str(path) + suffix).exists():
            problems.append(f"SQLite sidecar present: {path.name}{suffix}")
    try:
        conn = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    except sqlite3.Error as exc:
        return [f"unable to open SQLite artifact: {exc}"]
    try:
        integrity = conn.execute("PRAGMA integrity_check").fetchone()
        if integrity is None or integrity[0] != "ok":
            problems.append("SQLite PRAGMA integrity_check is not ok")
        fk = conn.execute("PRAGMA foreign_key_check").fetchall()
        if fk:
            problems.append("SQLite PRAGMA foreign_key_check not empty")
        rows = conn.execute(
            "SELECT version, description, success, length(checksum), hex(checksum) "
            "FROM _sqlx_migrations ORDER BY version"
        ).fetchall()
        if len(rows) != 1:
            problems.append("SQLite _sqlx_migrations does not have exactly one row")
        else:
            version, description, success, length, checksum_hex = rows[0]
            baseline = REPO_ROOT / "backend" / "migrations" / "sqlite" / "0001_baseline.sql"
            expected = hashlib.sha384(baseline.read_bytes()).hexdigest().upper()
            if version != 1 or description != "baseline" or success != 1:
                problems.append("SQLite _sqlx_migrations row mismatch")
            if length != 48 or str(checksum_hex).upper() != expected:
                problems.append("SQLite _sqlx_migrations checksum mismatch")
    except sqlite3.Error as exc:
        problems.append(f"SQLite verification failed: {exc}")
    finally:
        conn.close()
    return problems


def artifact_has_scratch_hashes(path: Path, scratch_hashes: Iterable[str]) -> bool:
    scratch = set(scratch_hashes)
    if not scratch:
        return False
    conn = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    try:
        for table, column in (
            ("api_keys", "token_hash"),
            ("sessions", "session_token_hash"),
        ):
            for (value,) in conn.execute(f"SELECT {column} FROM {table}"):
                if value in scratch:
                    return True
        return False
    finally:
        conn.close()


# ─── preflight ──────────────────────────────────────────────────────────────


def _local_tool_names() -> list[str]:
    return [
        "python3",
        "psql",
        "pg_dump",
        "pg_restore",
        "sqlite3",
        "zstd",
        "sqlx",
        "curl",
        "ssh",
        "scp",
        "docker",
    ]


def cmd_preflight(ctx: Context, args: argparse.Namespace) -> int:
    require_tools(_local_tool_names())
    guard_self_checks()
    resolve_restore_db(args)
    pg_url = resolve_pg_url(ctx)
    if not ctx.dry_run:
        ctx.remote.validate_password_file()
    require_ports_free()
    if not check_writable_or_parent(ctx.work_dir):
        raise CutoverError(f"work directory is not writable: {ctx.work_dir}")
    if ctx.dry_run:
        ctx.plan("docker inspect -f '{{.State.Running}}' calco-db (assert true)")
        ctx.plan(f"psql {_redact_arg(pg_url)} -c 'SELECT 1' (assert local calco-db reachable)")
        ctx.plan(
            "psql local: check calco_prod_restore / calco_parity_pg scratch names free "
            "(or --replace-scratch)"
        )
        ctx.plan("verify local ports 3101/3102 free")
        ctx.plan("ssh host systemctl is-active calco-backend.service (assert active)")
        ctx.plan("ssh host curl -fsS http://127.0.0.1:3002/api/health (assert ok)")
        ctx.plan("ssh host sudo -S -p '' true (assert sudo works via stdin password)")
        ctx.plan("ssh host sudo -S -p '' sh -c \"sed -n 's/=.*//p' /run/agenix/calcoEnv\" (assert no DATABASE_URL key; names only)")
        ctx.plan("ssh host sudo -S -p '' -u calco env PGOPTIONS=-c default_transaction_read_only=on psql -d calco -c \"SELECT count(*) FROM imports WHERE status IN ('pending','running')\" (assert 0 before stopping anything)")
        return 0

    docker = ctx.runner.run(
        ["docker", "inspect", "-f", "{{.State.Running}}", "calco-db"],
        capture=True,
        allow_nonzero=True,
    )
    if docker.returncode != 0 or docker.stdout.strip() != "true":
        raise CutoverError("local calco-db docker container is not running")
    psql_args, psql_env = psql_url_command(pg_url, "SELECT 1", readonly=True)
    ctx.runner.run(psql_args, capture=True, env_extra=psql_env)
    scratch_sql = (
        "SELECT datname FROM pg_database "
        "WHERE datname IN ('calco_prod_restore','calco_parity_pg') ORDER BY 1"
    )
    scratch_args, scratch_env = psql_url_command(pg_url, scratch_sql, readonly=True)
    scratch = [
        line.strip()
        for line in ctx.runner.run(
            scratch_args, capture=True, env_extra=scratch_env
        ).stdout.splitlines()
        if line.strip()
    ]
    if scratch and not getattr(args, "replace_scratch", False):
        raise CutoverError(
            f"local scratch database(s) already exist: {', '.join(scratch)}; pass --replace-scratch"
        )
    require_ports_free()

    if not ctx.remote.backend_active():
        raise CutoverError("remote calco-backend.service is not active")
    if not ctx.remote.health():
        raise CutoverError(
            f"remote CalCo is not healthy on 127.0.0.1:{ctx.remote.port} (expected port 3002)"
        )
    ctx.remote.check_sudo()
    names = ctx.remote.env_names()
    if "DATABASE_URL" in names:
        raise CutoverError(
            "remote /run/agenix/calcoEnv contains DATABASE_URL; refusing cutover "
            "(SQLite DATABASE_URL must be module-fixed)"
        )
    imports = ctx.remote.active_imports_count()
    if imports != 0:
        raise CutoverError(
            f"remote active imports detected ({imports}); wait for imports to finish before cutover"
        )
    ctx.log(
        "preflight OK: Mac tools/docker/local PG/scratch names/ports, remote backend active on :3002, "
        "sudo via stdin works, no DATABASE_URL in calcoEnv, no active imports"
    )
    return 0


# ─── snapshot ───────────────────────────────────────────────────────────────


def _invalidate_downstream(ctx: Context) -> None:
    removed: list[str] = []
    migrate_state = ctx.state.get("migrate")
    if isinstance(migrate_state, dict):
        for key in ("target", "report", "artifact_manifest"):
            raw = migrate_state.get(key)
            if isinstance(raw, str):
                path = Path(raw)
                try:
                    resolved = path.resolve()
                    if str(resolved).startswith(str(ctx.work_dir.resolve())) and path.is_file():
                        path.unlink()
                        removed.append(path.name)
                except OSError:
                    pass
    parity_state = ctx.state.get("parity")
    if isinstance(parity_state, dict):
        raw = parity_state.get("report")
        if isinstance(raw, str):
            path = Path(raw)
            try:
                resolved = path.resolve()
                if str(resolved).startswith(str(ctx.work_dir.resolve())) and path.is_file():
                    path.unlink()
                    removed.append(path.name)
            except OSError:
                pass
    for key in ("restore", "migrate", "parity", "install", "backup", "rollback"):
        ctx.state.pop(key, None)
    if removed:
        ctx.log(
            "snapshot: invalidated stale downstream artifacts: " + ", ".join(sorted(removed))
        )


def cmd_snapshot(ctx: Context, args: argparse.Namespace) -> int:
    if not ctx.dry_run:
        ctx.remote.validate_password_file()
    if ctx.dry_run:
        ctx.plan("ssh host sudo -S -p '' -u calco ... psql read-only: SELECT count(*) FROM imports WHERE status IN ('pending','running') (assert 0 before stop)")
        ctx.plan("ssh host sudo -S -p '' systemctl stop calco-backend.service")
        ctx.plan("ssh host systemctl is-active calco-backend.service (assert inactive)")
        ctx.plan(
            f"ssh host sudo -S -p '' -u calco pg_dump -Fc -d calco > {ctx.work_dir}/dumps/prod-<UTC timestamp>.dump (mode 0600)"
        )
        ctx.plan("compute sha256 of local dump; capture remote _sqlx_migrations + 24-table counts read-only as baseline")
        ctx.plan("write baseline JSON (mode 0600); invalidate stale migrate/parity/install state and artifacts")
        return 0

    ensure_work_dir(ctx)
    imports = ctx.remote.active_imports_count()
    if imports != 0:
        raise CutoverError(
            f"remote active imports detected ({imports}); refusing snapshot/stop"
        )
    ctx.remote.stop_backend()
    timestamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
    dumps_dir = ctx.work_dir / "dumps"
    dump_path = dumps_dir / f"prod-{timestamp}.dump"
    suffix = 1
    while dump_path.exists():
        dump_path = dumps_dir / f"prod-{timestamp}-{suffix}.dump"
        suffix += 1
    ctx.remote.dump_prod(dump_path)
    digest = sha256_file(dump_path)
    baseline = ctx.remote.pg_baseline()
    baseline_path = dumps_dir / f"snapshot-baseline-{timestamp}.json"
    write_private_text(
        ctx,
        baseline_path,
        json.dumps(baseline, indent=2, sort_keys=True) + "\n",
    )
    _invalidate_downstream(ctx)
    ctx.state["snapshot"] = {
        "dump": str(dump_path),
        "sha256": digest,
        "size": dump_path.stat().st_size,
        "captured_at": datetime.now(timezone.utc).isoformat(),
        "baseline": baseline,
        "baseline_file": str(baseline_path),
    }
    save_state(ctx)
    ctx.log(
        f"snapshot: stopped backend, captured dump {dump_path.name} (mode 0600, sha256 {digest[:12]}…), "
        f"{len(baseline['migrations'])} migrations and 24 table counts as rollback baseline"
    )
    return 0


# ─── restore ────────────────────────────────────────────────────────────────


def cmd_restore(ctx: Context, args: argparse.Namespace) -> int:
    restore_db = resolve_restore_db(args)
    pg_url = resolve_pg_url(ctx)
    restore_url = resolve_restore_url(pg_url, restore_db)
    snap = ctx.state.get("snapshot")
    if not isinstance(snap, dict) or not isinstance(snap.get("dump"), str):
        raise CutoverError("restore requires a completed snapshot step first")
    dump = Path(snap["dump"])
    if not dump.is_file() or sha256_file(dump) != snap.get("sha256"):
        raise CutoverError("snapshot dump is missing or its sha256 does not match state")
    replace_scratch = bool(getattr(args, "replace_scratch", False))
    source_migrations = REPO_ROOT / "backend" / "migrations" / "postgres"
    if ctx.dry_run:
        require_tools(["psql", "pg_restore", "sqlx"])
        ctx.plan(f"psql local maintenance: check {restore_db} exists; refuse unless --replace-scratch")
        ctx.plan(f"psql local: terminate connections, DROP DATABASE IF EXISTS \"{restore_db}\" (only if --replace-scratch)")
        ctx.plan(f"psql local: CREATE DATABASE \"{restore_db}\"")
        ctx.plan(f"pg_restore --no-owner --no-privileges --exit-on-error -d {_redact_arg(restore_url)} {dump}")
        ctx.plan(f"sqlx migrate run --source {source_migrations} --database-url {_redact_arg(restore_url)}")
        ctx.plan("verify captured snapshot migrations + 24-table counts match restored copy; ANALYZE; current_database check")
        ctx.plan("record restore identity (dump sha256 + restore db + migrations/counts) in state for migrate provenance")
        return 0
    ensure_work_dir(ctx)
    exists = psql_scalar_url(
        ctx.runner,
        pg_url,
        f"SELECT 1 FROM pg_database WHERE datname = '{restore_db}'",
        readonly=True,
    )
    if exists and not replace_scratch:
        raise CutoverError(
            f"local scratch database {restore_db!r} already exists; pass --replace-scratch to drop/recreate"
        )
    if exists:
        psql_scalar_url(
            ctx.runner,
            pg_url,
            "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
            f"WHERE datname = '{restore_db}' AND pid <> pg_backend_pid()",
            readonly=False,
        )
        ctx.runner.run(
            [
                "psql",
                pg_url,
                "-X",
                "-q",
                "-v",
                "ON_ERROR_STOP=1",
                "-c",
                f'DROP DATABASE IF EXISTS "{restore_db}"',
            ],
            capture=True,
        )
    ctx.runner.run(
        [
            "psql",
            pg_url,
            "-X",
            "-q",
            "-v",
            "ON_ERROR_STOP=1",
            "-c",
            f'CREATE DATABASE "{restore_db}"',
        ],
        capture=True,
    )
    ctx.runner.run(
        [
            "pg_restore",
            "--no-owner",
            "--no-privileges",
            "--exit-on-error",
            "-d",
            restore_url,
            str(dump),
        ],
        capture=True,
    )
    baseline = snap.get("baseline")
    if not isinstance(baseline, dict):
        raise CutoverError("snapshot baseline missing; re-run snapshot")
    captured = baseline.get("migrations")
    if not isinstance(captured, list) or not captured:
        raise CutoverError("snapshot baseline has no migrations")
    before = psql_migrations_rows(ctx.runner, restore_url, readonly=True)
    ctx.runner.run(
        [
            "sqlx",
            "migrate",
            "run",
            "--source",
            str(source_migrations),
            "--database-url",
            restore_url,
        ],
        capture=True,
    )
    info = ctx.runner.run(
        [
            "sqlx",
            "migrate",
            "info",
            "--source",
            str(source_migrations),
            "--database-url",
            restore_url,
        ],
        capture=True,
    )
    if "pending" in info.stdout.lower():
        raise CutoverError("restore still has pending Postgres migrations")
    after = psql_migrations_rows(ctx.runner, restore_url, readonly=True)
    after_by_version = {row["version"]: row for row in after}
    for row in captured:
        actual = after_by_version.get(int(row["version"]))
        if actual is None:
            raise CutoverError(
                f"captured snapshot migration {row['version']} missing after restore"
            )
        if (
            actual["description"] != row["description"]
            or actual["success"] != int(row["success"])
            or actual["checksum"] != row["checksum"]
        ):
            raise CutoverError(
                f"restored migration {row['version']} does not match captured snapshot migration"
            )
    restored_counts = local_counts(ctx.runner, restore_url)
    baseline_counts = baseline.get("counts")
    if restored_counts != baseline_counts:
        raise CutoverError("restored Postgres table counts do not match snapshot baseline")
    ctx.runner.run(
        [
            "psql",
            restore_url,
            "-X",
            "-q",
            "-v",
            "ON_ERROR_STOP=1",
            "-c",
            "ANALYZE",
        ],
        capture=True,
    )
    current_db = psql_scalar_url(
        ctx.runner, restore_url, "SELECT current_database()", readonly=True
    )
    if current_db != restore_db:
        raise CutoverError(
            f"restore database verification failed: expected {restore_db!r}, got {current_db!r}"
        )
    before_versions = {row["version"] for row in before}
    applied = sorted(row["version"] for row in after if row["version"] not in before_versions)
    identity_payload = {
        "dump_sha256": snap["sha256"],
        "restore_db": restore_db,
        "migrations": after,
        "counts": restored_counts,
    }
    identity = hashlib.sha256(
        json.dumps(identity_payload, sort_keys=True, separators=(",", ":")).encode()
    ).hexdigest()
    old_restore = ctx.state.get("restore")
    if isinstance(old_restore, dict) and old_restore.get("identity") != identity:
        _invalidate_downstream(ctx)
    ctx.state["restore"] = {
        "dump_sha256": snap["sha256"],
        "restore_db": restore_db,
        "restored_at": datetime.now(timezone.utc).isoformat(),
        "applied_versions": applied,
        "identity": identity,
        "clean": True,
    }
    save_state(ctx)
    ctx.log(
        f"restore: recreated {restore_db} from snapshot dump (sha256 {snap['sha256'][:12]}…), "
        f"applied {len(applied)} pending Postgres migration(s), counts match baseline, identity {identity[:12]}…"
    )
    return 0


# ─── migrate ────────────────────────────────────────────────────────────────


def _provenance(ctx: Context) -> dict[str, str]:
    snap = ctx.state.get("snapshot", {})
    restore = ctx.state.get("restore", {})
    return {
        "dump_sha256": str(snap.get("sha256", "")),
        "restore_identity": str(restore.get("identity", "")),
        "restore_db": str(restore.get("restore_db", "")),
    }


def cmd_migrate(ctx: Context, args: argparse.Namespace) -> int:
    pg_url = resolve_pg_url(ctx)
    restore_db = resolve_restore_db(args)
    source_url = getattr(args, "source_url", None)
    if source_url is None:
        source_url = resolve_restore_url(pg_url, restore_db)
    try:
        db_name = require_migration_source(
            source_url,
            allow_source_database=getattr(args, "allow_source_database", None)
            or restore_db,
        )
    except DbGuardError as exc:
        raise CutoverError(str(exc)) from exc
    if db_name != restore_db:
        raise CutoverError(f"migrate source database must be {restore_db!r}, got {db_name!r}")
    snap = ctx.state.get("snapshot", {})
    restore = ctx.state.get("restore", {})
    if not isinstance(restore, dict) or restore.get("clean") is not True:
        raise CutoverError("migrate requires a clean restore step first")
    if restore.get("dump_sha256") != snap.get("sha256"):
        raise CutoverError("restore provenance does not match current snapshot")
    provenance = _provenance(ctx)
    if not provenance["restore_identity"]:
        raise CutoverError("restore identity missing; re-run restore")

    target = (
        Path(getattr(args, "target")).resolve()
        if getattr(args, "target", None)
        else (ctx.work_dir / "pristine" / "calco.db").resolve()
    )
    report_path = (
        Path(getattr(args, "report")).resolve()
        if getattr(args, "report", None)
        else (ctx.work_dir / "reports" / "migrate-report.json").resolve()
    )
    if report_path == target:
        raise CutoverError("report path must differ from migrate target")
    manifest_path = (ctx.work_dir / "reports" / "migrate-artifact.json").resolve()
    migrations_sqlite = REPO_ROOT / "backend" / "migrations" / "sqlite"

    def existing_valid() -> dict[str, Any] | None:
        if not target.is_file() or not report_path.is_file() or not manifest_path.is_file():
            return None
        try:
            report = json.loads(report_path.read_text(encoding="utf-8"))
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        except Exception:
            return None
        if validate_migrate_report(report):
            return None
        if manifest.get("target") != str(target):
            return None
        actual = sha256_file(target)
        if manifest.get("sha256") != actual or manifest.get("size") != target.stat().st_size:
            return None
        if manifest.get("report_sha256") != sha256_file(report_path):
            return None
        if manifest.get("provenance") != provenance:
            return None
        if check_sqlite_artifact_pristine(target):
            return None
        return {"report": report, "manifest": manifest, "sha256": actual}

    existing = existing_valid()
    if ctx.dry_run:
        if target.exists() and existing is None:
            raise CutoverError(
                f"migrate target exists without a valid matching-provenance report/artifact: {target}"
            )
        ctx.plan(
            f"{tool_path('python3')} {TOOL_DIR / 'migrate.py'} migrate "
            f"--allow-source-database {restore_db} --source-url {_redact_arg(source_url)} "
            f"--target {target}.partial --report {report_path}.partial"
            + (" (reuse validated existing artifact with matching provenance)" if existing else "")
        )
        ctx.plan("validate strengthened report (all fields/types, 24 tables, json_canonical, raw_encoding, source_database) and pristine SQLite")
        ctx.plan("atomic rename partial target/report to final paths; write provenance manifest; clean partials on failure")
        return 0

    ensure_work_dir(ctx)
    if existing is not None:
        repair_private_modes([target, report_path, manifest_path])
        ctx.state["migrate"] = {
            "source_database": restore_db,
            "target": str(target),
            "report": str(report_path),
            "artifact_manifest": str(manifest_path),
            "sha256": existing["sha256"],
            "clean": True,
            "reused": True,
            "provenance": provenance,
        }
        save_state(ctx)
        ctx.log(
            f"migrate: reused validated artifact with matching provenance {target} ({existing['sha256'][:12]}…)"
        )
        return 0
    if target.exists():
        raise CutoverError(
            f"migrate target exists without valid matching-provenance report/artifact: {target}"
        )
    target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    report_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    temp_target = target.with_name(f".{target.name}.partial-{os.getpid()}")
    temp_report = report_path.with_name(f".{report_path.name}.partial-{os.getpid()}")
    placed_target = False
    placed_report = False
    try:
        for p in (temp_target, temp_report):
            if p.exists():
                p.unlink()
        ctx.runner.run(
            [
                tool_path("python3"),
                str(TOOL_DIR / "migrate.py"),
                "migrate",
                "--allow-source-database",
                restore_db,
                "--source-url",
                source_url,
                "--target",
                str(temp_target),
                "--report",
                str(temp_report),
            ],
            capture=True,
        )
        if not temp_report.is_file() or not temp_target.is_file():
            raise CutoverError("migrate did not produce partial target/report")
        try:
            report = json.loads(temp_report.read_text(encoding="utf-8"))
        except Exception as exc:
            raise CutoverError(f"migrate report is not readable JSON: {exc}") from exc
        problems = validate_migrate_report(report)
        if problems:
            raise CutoverError("migrate gate failed: " + "; ".join(problems[:8]))
        problems = check_sqlite_artifact_pristine(temp_target)
        if problems:
            raise CutoverError("migrate gate failed: " + "; ".join(problems))
        integrity = ctx.runner.run(
            ["sqlite3", str(temp_target), "PRAGMA integrity_check;"], capture=True
        ).stdout.strip()
        if integrity != "ok":
            raise CutoverError("migrate gate failed: sqlite3 integrity_check is not ok")
        fk_out = ctx.runner.run(
            ["sqlite3", str(temp_target), "PRAGMA foreign_key_check;"], capture=True
        ).stdout.strip()
        if fk_out:
            raise CutoverError("migrate gate failed: sqlite3 foreign_key_check is not empty")
        info_result = ctx.runner.run(
            [
                "sqlx",
                "migrate",
                "info",
                "--source",
                str(migrations_sqlite),
                "--database-url",
                f"sqlite://{temp_target}",
            ],
            capture=True,
        )
        if "1/installed" not in info_result.stdout or "pending" in info_result.stdout.lower():
            raise CutoverError(
                "migrate gate failed: sqlx migrate info does not show v1 installed/0 pending"
            )
        repair_private_modes([temp_target, temp_report])
        os.replace(temp_target, target)
        placed_target = True
        os.replace(temp_report, report_path)
        placed_report = True
        manifest = {
            "target": str(target),
            "sha256": sha256_file(target),
            "size": target.stat().st_size,
            "report": str(report_path),
            "report_sha256": sha256_file(report_path),
            "source_database": restore_db,
            "tables": MIGRATION_TABLE_COUNT,
            "provenance": provenance,
            "created_at": datetime.now(timezone.utc).isoformat(),
        }
        write_private_text(
            ctx, manifest_path, json.dumps(manifest, indent=2, sort_keys=True) + "\n"
        )
        repair_private_modes([target, report_path, manifest_path])
        ctx.state["migrate"] = {
            "source_database": restore_db,
            "target": str(target),
            "report": str(report_path),
            "artifact_manifest": str(manifest_path),
            "sha256": manifest["sha256"],
            "clean": True,
            "reused": False,
            "provenance": provenance,
        }
        save_state(ctx)
        ctx.log(
            f"migrate: clean artifact {target} ({manifest['sha256'][:12]}…, {MIGRATION_TABLE_COUNT} tables, provenance matches snapshot/restore)"
        )
        return 0
    except BaseException:
        for p in (temp_target, temp_report):
            for suffix in ("", "-wal", "-shm", "-journal"):
                candidate = Path(str(p) + suffix)
                try:
                    candidate.unlink()
                except FileNotFoundError:
                    pass
        if placed_target and target.exists():
            target.unlink(missing_ok=True)
        if placed_report and report_path.exists():
            report_path.unlink(missing_ok=True)
        raise


def repair_private_modes(paths: Iterable[Path]) -> None:
    for path in paths:
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass


# ─── parity ─────────────────────────────────────────────────────────────────


def cmd_parity(ctx: Context, args: argparse.Namespace) -> int:
    migrate_state = ctx.state.get("migrate")
    if not isinstance(migrate_state, dict) or migrate_state.get("clean") is not True:
        raise CutoverError("parity requires a clean migrate gate first")
    provenance = _provenance(ctx)
    if migrate_state.get("provenance") != provenance:
        raise CutoverError("parity: migrate artifact provenance does not match current snapshot/restore")
    target = Path(str(migrate_state.get("target", "")))
    if not target.is_file() or sha256_file(target) != migrate_state.get("sha256"):
        raise CutoverError("parity: migrated pristine artifact missing or checksum changed")
    pg_url = resolve_pg_url(ctx)
    restore_db = resolve_restore_db(args)
    restore_url = resolve_restore_url(pg_url, restore_db)
    pg_backend = resolve_backend_path(getattr(args, "pg_backend", None), "pg-backend")
    sqlite_backend = resolve_backend_path(
        getattr(args, "sqlite_backend", None), "sqlite-backend"
    )
    migrations_sqlite = REPO_ROOT / "backend" / "migrations" / "sqlite"
    if ctx.dry_run:
        require_ports_free()
        ctx.plan(f"verify pristine artifact checksum before parity ({sha256_file(target)[:12]}…)")
        ctx.plan("drop/create disposable calco_parity_pg TEMPLATE calco_prod_restore; inject scratch read-only fixtures only there")
        ctx.plan("derive deterministic read-only request list; migrate scratch PG copy to disposable SQLite base")
        ctx.plan("start PG backend 127.0.0.1:3101 and SQLite backend 127.0.0.1:3102; capture normalized snapshots; require empty diff")
        ctx.plan("recapture SQLite on fresh copy; require byte-identical normalized output")
        ctx.plan("stop backends in finally; cleanup errors fail; verify pristine artifact checksum after parity and no scratch credentials in pristine artifact")
        return 0
    require_ports_free()
    ensure_work_dir(ctx)
    before_sha = sha256_file(target)
    try:
        report = cutover_parity.run_parity(
            runner=ctx.runner,
            pg_maintenance_url=pg_url,
            restore_db=restore_db,
            pg_url=restore_url,
            work_dir=ctx.work_dir,
            pg_backend=pg_backend,
            sqlite_backend=sqlite_backend,
            sqlite_migrations_dir=migrations_sqlite,
            python=tool_path("python3"),
            migrate_script=TOOL_DIR / "migrate.py",
        )
    except cutover_parity.ParityError as exc:
        raise CutoverError(f"parity gate failed: {exc}") from exc
    after_sha = sha256_file(target)
    if before_sha != after_sha:
        raise CutoverError("parity modified the pristine migrated artifact checksum")
    if artifact_has_scratch_hashes(target, report["scratch_token_hashes"]):
        raise CutoverError("pristine migrated artifact contains parity scratch credentials")
    ctx.state["parity"] = {
        "ok": True,
        "report": str(ctx.work_dir / "parity" / "parity-report.json"),
        "request_count": report["request_count"],
        "diff_count": 0,
        "deterministic": True,
        "scratch_token_hashes": report["scratch_token_hashes"],
        "category_counts": report.get("category_counts", {}),
        "request_seed": report.get("request_seed"),
        "pristine_sha256": after_sha,
        "provenance": provenance,
    }
    save_state(ctx)
    ctx.log(
        f"parity: PG==SQLite diff empty; {report['request_count']} requests; SQLite recapture byte-identical; pristine checksum unchanged"
    )
    return 0


# ─── install ────────────────────────────────────────────────────────────────


def _validate_install_gates(ctx: Context, artifact: Path) -> tuple[dict[str, Any], dict[str, Any]]:
    migrate_state = ctx.state.get("migrate", {})
    if not isinstance(migrate_state, dict) or migrate_state.get("clean") is not True:
        raise CutoverError("install requires a clean migrate gate first")
    if migrate_state.get("provenance") != _provenance(ctx):
        raise CutoverError("install requires migrate provenance matching current snapshot/restore")
    parity_state = ctx.state.get("parity", {})
    if not isinstance(parity_state, dict) or parity_state.get("ok") is not True:
        raise CutoverError("install requires a clean parity gate first")
    if parity_state.get("provenance") != _provenance(ctx):
        raise CutoverError("install requires parity provenance matching current snapshot/restore")
    report_path = Path(str(migrate_state.get("report", "")))
    manifest_path = Path(str(migrate_state.get("artifact_manifest", "")))
    parity_report_path = Path(str(parity_state.get("report", "")))
    if not report_path.is_file() or not manifest_path.is_file():
        raise CutoverError("install requires the clean migrate report and artifact manifest")
    if not parity_report_path.is_file():
        raise CutoverError("install requires the clean parity report")
    report = json.loads(report_path.read_text(encoding="utf-8"))
    problems = validate_migrate_report(report)
    if problems:
        raise CutoverError("install migrate gate failed: " + "; ".join(problems[:8]))
    parity_report = json.loads(parity_report_path.read_text(encoding="utf-8"))
    if (
        parity_report.get("ok") is not True
        or parity_report.get("diff_count") != 0
        or parity_report.get("deterministic") is not True
    ):
        raise CutoverError("install parity gate is not clean")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    if manifest.get("target") != str(artifact):
        raise CutoverError("migrate artifact manifest target does not match install source")
    actual = sha256_file(artifact)
    if manifest.get("sha256") != actual or manifest.get("sha256") != migrate_state.get("sha256"):
        raise CutoverError("migrate artifact checksum mismatch")
    if manifest.get("report_sha256") != sha256_file(report_path):
        raise CutoverError("migrate report checksum mismatch")
    if manifest.get("provenance") != _provenance(ctx):
        raise CutoverError("migrate artifact provenance mismatch")
    if parity_state.get("scratch_token_hashes") != parity_report.get("scratch_token_hashes"):
        raise CutoverError("parity scratch fixture metadata mismatch")
    if artifact_has_scratch_hashes(artifact, parity_report.get("scratch_token_hashes", [])):
        raise CutoverError("install artifact contains parity scratch credentials")
    problems = check_sqlite_artifact_pristine(artifact)
    if problems:
        raise CutoverError("install pristine integrity check failed: " + "; ".join(problems))
    return report, manifest


def cmd_install(ctx: Context, args: argparse.Namespace) -> int:
    migrate_state = ctx.state.get("migrate", {})
    source_raw = getattr(args, "source", None) or migrate_state.get("target")
    if not source_raw:
        raise CutoverError("install requires a migrated artifact from the migrate step")
    artifact = Path(str(source_raw)).resolve()
    if not artifact.is_file():
        raise CutoverError(f"migrated artifact missing: {artifact}")
    replace = bool(getattr(args, "replace", False))
    _validate_install_gates(ctx, artifact)
    artifact_sha = sha256_file(artifact)
    if not ctx.dry_run:
        ctx.remote.validate_password_file()
    if ctx.dry_run:
        ctx.plan("ssh host systemctl is-active calco-backend.service (assert inactive)")
        ctx.plan("ssh host mktemp -d /tmp/calco-cutover-XXXXXX")
        ctx.plan(f"scp {artifact} host:<remote-temp>/calco.db")
        ctx.plan("ssh host sudo -S -p '' test -e /var/lib/calco/calco.db / sidecars; refuse differing unless --replace")
        if replace:
            ctx.plan("if replacing: ssh host sudo -S -p '' install -m 0600 -o calco -g calco old calco.db+sidecars to .pre-install-<ts> backup")
        ctx.plan("ssh host sudo -S -p '' install -d -m 0750 -o calco -g calco /var/lib/calco")
        ctx.plan("ssh host sudo -S -p '' rm -f /var/lib/calco/calco.db-wal /var/lib/calco/calco.db-shm /var/lib/calco/calco.db-journal")
        ctx.plan("ssh host sudo -S -p '' install -o calco -g calco -m 0600 <remote-temp>/calco.db /var/lib/calco/calco.db")
        ctx.plan("ssh host sudo -S -p '' sha256sum /var/lib/calco/calco.db; stat -c '%a %U %G' (verify sha256/mode/owner, no sidecars)")
        ctx.plan("ssh host rm -rf <remote-temp> in finally")
        return 0
    ensure_work_dir(ctx)
    if ctx.remote.backend_active():
        raise CutoverError("remote calco-backend.service is active; stop backend before install")
    result = ctx.remote.install_artifact(artifact, artifact_sha, replace=replace)
    ctx.state["install"] = {
        "target": SQLITE_DB_REMOTE,
        "sha256": result["sha256"],
        "installed_at": datetime.now(timezone.utc).isoformat(),
        "noop": bool(result.get("noop")),
        "backup": result.get("backup"),
    }
    save_state(ctx)
    if result.get("noop"):
        ctx.log(
            "install: remote /var/lib/calco/calco.db is byte-identical and sidecar-free; no-op"
        )
    else:
        ctx.log(
            f"install: installed pristine artifact into remote {SQLITE_DB_REMOTE} "
            f"(0600 calco:calco, sha256 {artifact_sha[:12]}…); remote temp removed"
        )
    return 0


# ─── deploy / prestage ──────────────────────────────────────────────────────


DEPLOY_NOISE_EXACT = {"frontend-web/public/version.json"}
DEPLOY_NOISE_PREFIXES = (".playwright-mcp/",)


def _git(ctx: Context, args: Sequence[str], *, capture: bool = True, allow_nonzero: bool = False) -> RunResult:
    return ctx.runner.run(
        ["git", "-C", str(REPO_ROOT), *args],
        capture=capture,
        allow_nonzero=allow_nonzero,
    )


def _git_status_noise_and_dirty(text: str) -> tuple[list[str], list[str]]:
    noise: list[str] = []
    dirty: list[str] = []
    for raw in text.splitlines():
        if not raw.strip():
            continue
        path_part = raw[3:] if len(raw) > 3 else raw.strip()
        if " -> " in path_part:
            path_part = path_part.split(" -> ", 1)[1]
        path_part = path_part.strip().strip('"')
        if path_part in DEPLOY_NOISE_EXACT or path_part.startswith(DEPLOY_NOISE_PREFIXES) or path_part == ".playwright-mcp":
            noise.append(raw)
        else:
            dirty.append(raw)
    return noise, dirty


def _repo_checks_plan(ctx: Context) -> None:
    ctx.plan(
        "git -C CalCo status --porcelain (print allowed noise frontend-web/public/version.json and .playwright-mcp/; refuse any other dirty path)"
    )
    ctx.plan(
        "git -C CalCo show HEAD:nix/module.nix (assert HEAD module has database.engine option)"
    )
    ctx.plan(
        "git -C CalCo ls-remote origin refs/heads/<branch> (assert remote branch contains HEAD after push)"
    )


def _check_repo_ready(ctx: Context) -> None:
    """Fail closed on a dirty tree (except known local noise) or stale HEAD."""
    status = _git(ctx, ["status", "--porcelain"], capture=True)
    noise, dirty = _git_status_noise_and_dirty(status.stdout)
    for line in noise:
        ctx.log(f"deploy: known local noise (allowed): {line}")
    if dirty:
        raise CutoverError(
            "refusing deploy/prestage: working tree has uncommitted changes: "
            + "; ".join(line.strip() for line in dirty[:12])
        )
    show = _git(ctx, ["show", "HEAD:nix/module.nix"], capture=True, allow_nonzero=True)
    if show.returncode != 0:
        raise CutoverError("refusing deploy/prestage: HEAD has no nix/module.nix")
    module_text = show.stdout
    if (
        "database.engine" not in module_text
        or not re.search(r"engine\s*=\s*mkOption", module_text)
        or '"sqlite"' not in module_text
    ):
        raise CutoverError(
            "refusing deploy/prestage: HEAD nix/module.nix lacks the database.engine/sqlite module changes"
        )


def _verify_remote_branch_contains_head(ctx: Context) -> None:
    head = _git(ctx, ["rev-parse", "HEAD"], capture=True).stdout.strip()
    if not head:
        raise CutoverError("unable to resolve HEAD commit")
    branch = _git(ctx, ["rev-parse", "--abbrev-ref", "HEAD"], capture=True).stdout.strip()
    if not branch or branch == "HEAD":
        raise CutoverError("refusing deploy: detached HEAD; check out a branch and push it first")
    ls = _git(
        ctx,
        ["ls-remote", "origin", f"refs/heads/{branch}"],
        capture=True,
        allow_nonzero=True,
    )
    if ls.returncode != 0:
        detail = _redact_arg(ls.stderr.strip()[:400])
        raise CutoverError(
            f"unable to verify pushed HEAD on origin/{branch}"
            + (f": {detail}" if detail else "")
        )
    parts = ls.stdout.strip().split()
    remote_sha = parts[0] if parts else ""
    if remote_sha != head:
        raise CutoverError(
            f"remote branch origin/{branch} does not contain HEAD {head[:12]} "
            f"(remote {remote_sha[:12] or 'missing'}); push the CalCo commit first"
        )


def _atomic_write_preserve_mode(path: Path, text: str) -> None:
    mode = stat.S_IMODE(path.stat().st_mode)
    tmp = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    try:
        tmp.write_text(text, encoding="utf-8")
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


def _ensure_dotfiles_engine(ctx: Context, dotfiles_dir: Path) -> tuple[Path, str, bool]:
    if not dotfiles_dir.is_dir():
        raise CutoverError(f"dotfiles directory not found: {dotfiles_dir}")
    calco_nix = dotfiles_dir / "services" / "calco.nix"
    if not calco_nix.is_file():
        raise CutoverError(f"dotfiles CalCo module not found: {calco_nix}")
    original = calco_nix.read_text(encoding="utf-8")
    if re.search(r'database\.engine\s*=\s*"sqlite"', original):
        ctx.log(f"deploy: dotfiles {calco_nix} already sets database.engine = \"sqlite\"")
        return calco_nix, original, False
    if re.search(r'database\.engine\s*=\s*"postgres"', original):
        updated = re.sub(
            r'(database\.engine\s*=\s*)"postgres"', r'\1"sqlite"', original, count=1
        )
    else:
        updated = re.sub(
            r"(services\.calco\s*=\s*\{\s*)",
            r'\1\n    database.engine = "sqlite";\n',
            original,
            count=1,
        )
    if updated == original or not re.search(r'database\.engine\s*=\s*"sqlite"', updated):
        raise CutoverError(
            f"unable to edit {calco_nix} to set services.calco.database.engine = \"sqlite\""
        )
    try:
        _atomic_write_preserve_mode(calco_nix, updated)
        applied = calco_nix.read_text(encoding="utf-8")
        if not re.search(r'database\.engine\s*=\s*"sqlite"', applied):
            raise CutoverError(f"dotfiles edit verification failed for {calco_nix}")
    except BaseException:
        _atomic_write_preserve_mode(calco_nix, original)
        raise
    ctx.log(f"deploy: edited {calco_nix}: services.calco.database.engine = \"sqlite\" (verified)")
    return calco_nix, original, True


def _restore_dotfiles(calco_nix: Path, original: str) -> None:
    _atomic_write_preserve_mode(calco_nix, original)


def _prestage_steps(dotfiles_dir: Path) -> list[str]:
    return [
        "1. Verify clean CalCo tree (known noise frontend-web/public/version.json and .playwright-mcp/ printed/allowed) and HEAD nix/module.nix has database.engine/sqlite.",
        f"2. Review/commit CalCo changes and push (only after explicit user go-ahead): git -C {REPO_ROOT} push; verify remote branch contains HEAD (git ls-remote origin refs/heads/<branch>).",
        f"3. Edit {dotfiles_dir}/services/calco.nix: services.calco.database.engine = \"sqlite\"; (assert applied; restore file if a later step fails).",
        f"4. In {dotfiles_dir}: nix flake update calco (streamed output; after the CalCo commit is pushed).",
        f"5. In {dotfiles_dir}: just build rivendell (no switch; streamed output) BEFORE snapshot so the outage does not include the build.",
        "6. Then run preflight -> snapshot -> restore -> migrate -> parity -> install -> deploy (switch only).",
    ]


def _deploy_steps(dotfiles_dir: Path) -> list[str]:
    return [
        "1. Prestage prerequisite (before snapshot): clean/pushed HEAD, dotfiles engine sqlite, nix flake update calco, just build rivendell (no switch).",
        f"2. Verify clean CalCo tree/HEAD module and pushed remote branch contains HEAD; ensure {dotfiles_dir}/services/calco.nix sets database.engine = \"sqlite\" (deploy --apply edits/asserts and restores on failure).",
        f"3. In {dotfiles_dir}: nix flake update calco (streamed output; no-op/update if already prestaged).",
        f"4. In {dotfiles_dir}: just apply rivendell (switch only; streamed output so sudo prompts are visible).",
        "5. Then run: cutover.sh verify-deploy, cutover.sh smoke, cutover.sh backup.",
    ]


def _run_deploy_apply(ctx: Context, args: argparse.Namespace, *, mode: str) -> None:
    dotfiles_dir = Path(getattr(args, "dotfiles_dir", None) or DEFAULT_DOTFILES_DIR).expanduser()
    if not dotfiles_dir.is_dir():
        raise CutoverError(f"dotfiles directory not found: {dotfiles_dir}")
    calco_nix = dotfiles_dir / "services" / "calco.nix"
    if not calco_nix.is_file():
        raise CutoverError(f"dotfiles CalCo module not found: {calco_nix}")
    try:
        answer = input(
            f"Apply {mode} steps now (git push CalCo, edit dotfiles engine=sqlite, "
            "nix flake update calco, "
            + ("just build rivendell without switch" if mode == "prestage" else "just apply rivendell switch")
            + ")? Type 'yes' to continue: "
        )
    except EOFError as exc:
        raise CutoverError(f"{mode} --apply requires interactive confirmation") from exc
    if answer.strip().lower() != "yes":
        raise CutoverError(f"{mode} --apply cancelled (confirmation not given)")
    ctx.runner.run(["git", "-C", str(REPO_ROOT), "push"], capture=False)
    _verify_remote_branch_contains_head(ctx)
    calco_nix, original, edited = _ensure_dotfiles_engine(ctx, dotfiles_dir)
    try:
        ctx.runner.run(
            ["nix", "flake", "update", "calco"], cwd=dotfiles_dir, capture=False
        )
        if mode == "prestage":
            ctx.runner.run(
                ["just", "build", "rivendell"], cwd=dotfiles_dir, capture=False
            )
        else:
            ctx.runner.run(
                ["just", "apply", "rivendell"], cwd=dotfiles_dir, capture=False
            )
    except BaseException:
        if edited:
            _restore_dotfiles(calco_nix, original)
            ctx.log(f"deploy: restored {calco_nix} after {mode} failure")
        raise


def cmd_prestage(ctx: Context, args: argparse.Namespace) -> int:
    dotfiles_dir = Path(getattr(args, "dotfiles_dir", None) or DEFAULT_DOTFILES_DIR).expanduser()
    if ctx.dry_run:
        _repo_checks_plan(ctx)
        for step in _prestage_steps(dotfiles_dir):
            ctx.plan(step)
        return 0
    _check_repo_ready(ctx)
    if getattr(args, "apply", False):
        _run_deploy_apply(ctx, args, mode="prestage")
        return 0
    ctx.log("Prestage steps (operator action; script does not push/edit/build without --apply):")
    for step in _prestage_steps(dotfiles_dir):
        ctx.log(f"  {step}")
    return 0


def cmd_deploy(ctx: Context, args: argparse.Namespace) -> int:
    dotfiles_dir = Path(getattr(args, "dotfiles_dir", None) or DEFAULT_DOTFILES_DIR).expanduser()
    if ctx.dry_run:
        _repo_checks_plan(ctx)
        for step in _deploy_steps(dotfiles_dir):
            ctx.plan(step)
        return 0
    if not getattr(args, "rehearsal", False):
        _check_repo_ready(ctx)
        if getattr(args, "apply", False):
            _run_deploy_apply(ctx, args, mode="deploy")
            return 0
        _verify_remote_branch_contains_head(ctx)
    ctx.log("Deploy steps (switch only; script does not push/apply without --apply):")
    for step in _deploy_steps(dotfiles_dir):
        ctx.log(f"  {step}")
    return 0


# ─── abort ──────────────────────────────────────────────────────────────────


def cmd_abort(ctx: Context, args: argparse.Namespace) -> int:
    if not ctx.dry_run:
        ctx.remote.validate_password_file()
    if ctx.dry_run:
        ctx.plan("ssh host sudo -S -p '' sh -c 'read effective DATABASE_URL from /proc/<MainPID>/environ'")
        ctx.plan("if effective DATABASE_URL is sqlite:// or calco-migrate.service uses SQLite migrations: refuse and use rollback procedure")
        ctx.plan("ssh host sudo -S -p '' systemctl start calco-backend.service")
        ctx.plan("ssh host curl -fsS http://127.0.0.1:3002/api/health (assert ok)")
        ctx.plan("ssh host read effective DATABASE_URL from /proc/<MainPID>/environ (assert postgres://)")
        ctx.plan("leave /var/lib/calco/calco.db unused (remove only after a privileged backup if desired)")
        return 0
    url = ctx.remote.effective_database_url()
    if "sqlite://" in url:
        raise CutoverError(
            "abort refused: deployment is already using SQLite; use the rollback procedure instead"
        )
    if not url.startswith("postgres://"):
        migrate_text = ctx.remote.migrate_unit_text()
        if "share/calco/migrations/sqlite" in migrate_text:
            raise CutoverError(
                "abort refused: deploy has been applied (SQLite migrate unit); use the rollback procedure instead"
            )
        ctx.remote.start_backend()
        if not ctx.remote.wait_health(timeout=60.0):
            raise CutoverError(
                f"abort: remote calco-backend.service did not become healthy on 127.0.0.1:{ctx.remote.port}"
            )
        url = ctx.remote.effective_database_url()
    if not ctx.remote.health():
        raise CutoverError(
            f"abort: remote CalCo health check failed on 127.0.0.1:{ctx.remote.port}"
        )
    if not url.startswith("postgres://"):
        raise CutoverError(
            f"abort: effective remote DATABASE_URL is {url!r}, expected postgres://"
        )
    ctx.log(
        f"abort: remote backend healthy on :{ctx.remote.port} using Postgres; "
        f"left installed SQLite file unused at {SQLITE_DB_REMOTE} (remove only after a privileged backup if desired)"
    )
    return 0


# ─── verify-deploy / smoke ──────────────────────────────────────────────────


def _effective_url_check(ctx: Context, *, expected: str) -> None:
    actual = ctx.remote.effective_database_url()
    if actual != expected:
        raise CutoverError(
            f"effective remote DATABASE_URL is {actual!r}, expected {expected!r}"
        )


def cmd_verify_deploy(ctx: Context, args: argparse.Namespace) -> int:
    if not ctx.dry_run:
        ctx.remote.validate_password_file()
    if ctx.dry_run:
        ctx.plan(f"ssh host curl -fsS http://127.0.0.1:{ctx.remote.port}/api/health (assert ok)")
        ctx.plan(f"ssh host curl -fsS http://127.0.0.1:{ctx.remote.port}/api/version (assert 200)")
        ctx.plan(
            "ssh host sudo -S -p '' sh -c 'read /proc/$(systemctl show calco-backend -p MainPID --value)/environ DATABASE_URL' "
            "(assert sqlite:///var/lib/calco/calco.db)"
        )
        ctx.plan("ssh host systemctl cat calco-migrate.service (assert sqlite migrations source)")
        ctx.plan("ssh host systemctl is-active calco-backup.timer (assert active)")
        ctx.plan("ssh host systemctl show postgresql.service -p LoadState --value (assert loaded)")
        ctx.plan("ssh host sudo -S -p '' test -d /var/lib/postgresql (assert exists)")
        return 0
    if not ctx.remote.health():
        raise CutoverError(
            f"remote CalCo health check failed on 127.0.0.1:{ctx.remote.port}"
        )
    version = ctx.remote.version()
    if not version:
        raise CutoverError("remote /api/version returned empty")
    _effective_url_check(ctx, expected=SQLITE_URL)
    migrate_text = ctx.remote.migrate_unit_text()
    if "share/calco/migrations/sqlite" not in migrate_text:
        raise CutoverError("remote calco-migrate.service does not use SQLite migrations")
    if "share/calco/migrations/postgres" in migrate_text:
        raise CutoverError("remote calco-migrate.service still references Postgres migrations")
    if not ctx.remote.backup_timer_active():
        raise CutoverError("remote calco-backup.timer is not active")
    if not ctx.remote.postgres_loaded():
        raise CutoverError("remote services.postgresql is not loaded (rollback window requires it)")
    if not ctx.remote.postgres_data_dir_exists():
        raise CutoverError("remote /var/lib/postgresql does not exist (rollback window requires it)")
    ctx.log(
        f"verify-deploy: remote healthy on :{ctx.remote.port} (version {version}), effective DATABASE_URL is SQLite, "
        "migrate uses sqlite migrations, backup timer active, Postgres retained"
    )
    return 0


def _smoke_credentials(opts: argparse.Namespace) -> tuple[str | None, str | None, str | None]:
    username = getattr(opts, "smoke_username", None) or os.environ.get(
        "CALCO_SMOKE_USERNAME"
    )
    password = os.environ.get("CALCO_SMOKE_PASSWORD")
    password_file = getattr(opts, "smoke_password_file", None)
    if password_file:
        password = Path(password_file).read_text(encoding="utf-8").rstrip("\r\n")
    api_key = os.environ.get("CALCO_SMOKE_API_KEY")
    api_key_file = getattr(opts, "smoke_api_key_file", None)
    if api_key_file:
        api_key = Path(api_key_file).read_text(encoding="utf-8").rstrip("\r\n")
    return username, password, api_key


def _print_manual_smoke_checklist(ctx: Context) -> None:
    ctx.log("Manual smoke checklist (also verify in browser/iOS):")
    for item in (
        "browser login",
        "search",
        "log food",
        "diary",
        "history",
        "goals",
        "MCP tool call",
        "iOS app",
    ):
        ctx.log(f"  - {item}")


def cmd_smoke(ctx: Context, args: argparse.Namespace) -> int:
    username, password, api_key = _smoke_credentials(args)
    have_full = bool(username and password and api_key)
    have_any = bool(username or password or api_key)
    ack = bool(getattr(args, "manual_smoke_ack", False))
    if have_any and not have_full:
        raise CutoverError(
            "provide all of smoke username/password/API key or pass --manual-smoke-ack"
        )
    if not have_full and not ack:
        raise CutoverError(
            "operator smoke credentials unavailable; set CALCO_SMOKE_USERNAME/PASSWORD/API_KEY or pass --manual-smoke-ack"
        )
    if ctx.dry_run:
        ctx.plan(f"ssh host curl -fsS http://127.0.0.1:{ctx.remote.port}/api/health (assert ok)")
        ctx.plan(f"ssh host curl -fsS http://127.0.0.1:{ctx.remote.port}/api/version (assert 200)")
        ctx.plan("ssh host sudo -S -p '' read /proc/<MainPID>/environ DATABASE_URL (assert sqlite:///var/lib/calco/calco.db)")
        if have_full:
            ctx.plan(
                "ssh host sh -s <credentials via stdin>: read-only login/session, search, diary, history, goal, MCP read tool call"
            )
        else:
            ctx.plan("automated authenticated smoke skipped; --manual-smoke-ack acknowledged")
        for item in (
            "browser login",
            "search",
            "log food",
            "diary",
            "history",
            "goals",
            "MCP tool call",
            "iOS app",
        ):
            ctx.plan(f"manual smoke checklist: {item}")
        return 0
    if not ctx.remote.health():
        raise CutoverError(
            f"remote CalCo health check failed on 127.0.0.1:{ctx.remote.port}"
        )
    version = ctx.remote.version()
    if not version:
        raise CutoverError("remote /api/version returned empty")
    _effective_url_check(ctx, expected=SQLITE_URL)
    if have_full:
        try:
            ctx.remote.smoke_authenticated_checks(
                username=username or "", password=password or "", api_key=api_key or ""
            )
        except CutoverError as exc:
            raise CutoverError(f"smoke authenticated check failed: {exc}") from exc
    else:
        ctx.log("smoke: automated authenticated checks skipped (--manual-smoke-ack)")
    _print_manual_smoke_checklist(ctx)
    return 0


# ─── backup ─────────────────────────────────────────────────────────────────


def cmd_backup(ctx: Context, args: argparse.Namespace) -> int:
    if not ctx.dry_run:
        ctx.remote.validate_password_file()
    if ctx.dry_run:
        ctx.plan("ssh host systemctl is-enabled calco-backup.timer (assert enabled)")
        ctx.plan("ssh host systemctl is-active calco-backup.timer (assert active)")
        ctx.plan("ssh host sudo -S -p '' ls -1 /var/backup/calco (record artifacts before)")
        ctx.plan("ssh host sudo -S -p '' systemctl start calco-sqlite-backup.service")
        ctx.plan("ssh host sudo -S -p '' ls -1 /var/backup/calco (detect new calco-*.db.zst artifact)")
        ctx.plan("ssh host sudo -S -p '' stat -c '%a %U %G' artifact (assert 0600 calco:calco)")
        ctx.plan("ssh host systemctl cat calco-backup.service (resolve absolute store sqlite3/zstd paths)")
        ctx.plan("ssh host sudo -S -p '' zstd -dc artifact > /tmp temp; store sqlite3 PRAGMA integrity_check/foreign_key_check/counts/migrations; remove temp")
        ctx.plan("ssh host sudo -S -p '' -u calco store sqlite3 -readonly /var/lib/calco/calco.db '<single-statement 24-table counts>' (consistent snapshot compare)")
        return 0
    if not ctx.remote.backup_timer_enabled():
        raise CutoverError("remote calco-backup.timer is not enabled; cannot verify backups")
    if not ctx.remote.backup_timer_active():
        raise CutoverError("remote calco-backup.timer is not active; cannot verify backups")
    ensure_work_dir(ctx)
    before = ctx.remote.list_backup_artifacts()
    ctx.remote.start_backup_service()
    after = ctx.remote.list_backup_artifacts()
    new = [name for name in after if name not in before]
    if not new:
        raise CutoverError("remote backup service did not produce a new .db.zst artifact")
    name = sorted(new)[-1]
    mode, owner, group = ctx.remote.artifact_stat(name)
    if mode != 0o600 or owner != "calco" or group != "calco":
        raise CutoverError(
            f"remote backup artifact ownership/mode mismatch: {oct(mode)} {owner}:{group}"
        )
    artifact_info = ctx.remote.verify_artifact(name)
    # live_counts runs one SQL statement, so SQLite reads a consistent
    # snapshot; it can still differ from the backup artifact if a write landed
    # between the backup snapshot and this check. Retry once with a fresh
    # artifact to avoid a false failure, then fail closed if counts still
    # differ (e.g. sustained writes during verification).
    live_counts = ctx.remote.live_counts()
    if artifact_info["counts"] != live_counts:
        # One retry handles a write racing the backup window without masking
        # persistent mismatch.
        before2 = ctx.remote.list_backup_artifacts()
        ctx.remote.start_backup_service()
        after2 = ctx.remote.list_backup_artifacts()
        new2 = [n for n in after2 if n not in before2]
        if not new2:
            raise CutoverError(
                "remote backup counts changed during verification and retry produced no artifact"
            )
        name = sorted(new2)[-1]
        mode, owner, group = ctx.remote.artifact_stat(name)
        if mode != 0o600 or owner != "calco" or group != "calco":
            raise CutoverError(
                f"remote backup artifact ownership/mode mismatch: {oct(mode)} {owner}:{group}"
            )
        artifact_info = ctx.remote.verify_artifact(name)
        live_counts = ctx.remote.live_counts()
        if artifact_info["counts"] != live_counts:
            raise CutoverError(
                "remote backup counts do not match consistent live snapshot after retry"
            )
    artifact_path = f"{BACKUP_DIR_REMOTE}/{name}"
    ctx.state["backup"] = {
        "artifact": artifact_path,
        "verified_at": datetime.now(timezone.utc).isoformat(),
        "counts": artifact_info["counts"],
    }
    save_state(ctx)
    ctx.log(
        f"backup: verified new remote artifact {name} (0600 calco:calco, integrity ok, 24-table counts match consistent snapshot)"
    )
    return 0


# ─── rollback ───────────────────────────────────────────────────────────────


def _compare_baseline(current: Mapping[str, Any], baseline: Mapping[str, Any]) -> None:
    if current.get("migrations") != baseline.get("migrations"):
        raise CutoverError("Postgres _sqlx_migrations changed since cutover baseline")
    if current.get("counts") != baseline.get("counts"):
        raise CutoverError("Postgres table counts changed since cutover baseline")


def _rollback_steps(dotfiles_dir: Path) -> list[str]:
    return [
        f"Edit {dotfiles_dir}/services/calco.nix: services.calco.database.engine = \"postgres\"; (or remove the line)",
        f"In {dotfiles_dir}: nix flake update calco (only after a CalCo rollback commit is pushed, if needed)",
        f"In {dotfiles_dir}: just apply rivendell",
        "Then verify health: ssh nixypanda@srt-n01-rivendell 'curl -fsS http://127.0.0.1:3002/api/health'",
    ]


def cmd_rollback(ctx: Context, args: argparse.Namespace) -> int:
    if not ctx.dry_run:
        ctx.remote.validate_password_file()
    dotfiles_dir = Path(getattr(args, "dotfiles_dir", None) or DEFAULT_DOTFILES_DIR).expanduser()
    snap = ctx.state.get("snapshot")
    if not isinstance(snap, dict) or not isinstance(snap.get("baseline"), dict):
        raise CutoverError("rollback requires snapshot baseline state from this work dir")
    baseline = snap["baseline"]
    if ctx.dry_run:
        ctx.plan("ssh host sudo -S -p '' sh -c 'read effective DATABASE_URL from /proc/<MainPID>/environ'")
        ctx.plan("if already Postgres: verify health on :3002 and read-only PG baseline vs snapshot baseline (no-op)")
        ctx.plan("if SQLite: ssh host sudo -S -p '' systemctl stop calco-backend.service; verify inactive")
        ctx.plan("ssh host sudo -S -p '' systemctl stop calco-backup.timer (allow inactive)")
        ctx.plan("ssh host sudo -S -p '' privileged copy /var/lib/calco/calco.db + sidecars to /var/backup/calco/rollback-<ts>.db(.db-wal/.db-shm)")
        ctx.plan("ssh host sudo -S -p '' -u calco read-only psql: compare _sqlx_migrations + 24-table counts vs cutover baseline (must be identical)")
        for step in _rollback_steps(dotfiles_dir):
            ctx.plan(step)
        return 0
    url = ctx.remote.effective_database_url()
    if url.startswith("postgres://"):
        if not ctx.remote.health():
            raise CutoverError("rolled-back Postgres deployment is not healthy on :3002")
        current = ctx.remote.pg_baseline()
        _compare_baseline(current, baseline)
        ctx.log(
            "rollback: already rolled back to Postgres; health on :3002 and Postgres baseline verified (no-op)"
        )
        ctx.log(
            "Warning: SQLite-era writes are lost in Postgres unless back-ported; SQLite file/backup kept for audit."
        )
        return 0
    ctx.remote.stop_backend()
    ctx.remote.stop_backup_timer()
    timestamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
    backup = ctx.remote.rollback_backup(timestamp)
    current = ctx.remote.pg_baseline()
    _compare_baseline(current, baseline)
    ctx.state["rollback"] = {
        "backup": backup["path"],
        "preserved_at": datetime.now(timezone.utc).isoformat(),
        "baseline_verified": True,
    }
    save_state(ctx)
    ctx.log(
        f"rollback: stopped remote SQLite backend; preserved SQLite db+sidecars to {backup['path']}; "
        "Postgres _sqlx_migrations rows and table counts match cutover baseline exactly"
    )
    ctx.log("Next Mac steps (operator action):")
    for step in _rollback_steps(dotfiles_dir):
        ctx.log(f"  {step}")
    ctx.log(
        "Warning: writes made on SQLite after cutover are lost in Postgres unless back-ported; keep SQLite backup/file."
    )
    return 0


# ─── all / rehearse / fake remote ───────────────────────────────────────────


def _plan_all(ctx: Context, args: argparse.Namespace) -> int:
    require_tools(_local_tool_names())
    guard_self_checks()
    resolve_restore_db(args)
    resolve_pg_url(ctx)
    if not ctx.dry_run:
        ctx.remote.validate_password_file()
    require_ports_free()
    resolve_backend_path(getattr(args, "pg_backend", None), "pg-backend")
    resolve_backend_path(getattr(args, "sqlite_backend", None), "sqlite-backend")
    for step in (
        "prerequisite (run separately before snapshot): prestage (clean/pushed HEAD, dotfiles engine sqlite, nix flake update calco, just build rivendell no switch)",
        "preflight (Mac tools/docker/local PG/scratch names/ports; remote read-only active/:3002/sudo/env names/no active imports)",
        "snapshot (stop remote backend, stream pg_dump to data/cutover work dir 0600, baseline migrations+counts, invalidate stale artifacts)",
        "restore (local calco_prod_restore, refuse existing unless --replace-scratch, sqlx migrate postgres, verify baseline)",
        "migrate (pristine SQLite artifact + strengthened report gate + provenance manifest)",
        "parity (local 3101/3102 read-only API parity + determinism + pristine checksum before/after)",
        "install (scp artifact, remote sudo install 0600 calco:calco, verify sha/mode/owner)",
        "deploy (print exact Mac git push/dotfiles/nix flake update/just apply steps; --apply requires confirmation)",
    ):
        ctx.plan(step)
    return 0


def cmd_all(ctx: Context, args: argparse.Namespace) -> int:
    if ctx.dry_run:
        return _plan_all(ctx, args)
    ctx.remote.validate_password_file()
    # Refuse before any pre-deploy/pre-stop work if already SQLite.
    url = ctx.remote.effective_database_url()
    if url == SQLITE_URL or "sqlite://" in url:
        raise CutoverError(
            "remote deployment is already using SQLite; refusing to re-run pre-deploy cutover steps "
            "(use verify-deploy/smoke/backup or rollback)"
        )
    steps = [
        ("preflight", cmd_preflight),
        ("snapshot", cmd_snapshot),
        ("restore", cmd_restore),
        ("migrate", cmd_migrate),
        ("parity", cmd_parity),
        ("install", cmd_install),
        ("deploy", cmd_deploy),
    ]
    for name, func in steps:
        rc = func(ctx, args)
        if rc != 0:
            return rc
        ctx.log(f"step {name}: ok")
    ctx.log(
        "cutover preparation/install complete; run verify-deploy, smoke, and backup after the deploy steps are applied"
    )
    return 0


# Fake remote + rehearse implementation is appended below.


# ─── fake remote for local full-flow rehearsal ──────────────────────────────


class FakeRemote:
    """Local-directory fake remote for full rehearsal without contacting rivendell."""

    def __init__(self, ctx: Context, root: Path, source_dump: Path | None):
        self.ctx = ctx
        self.root = root.expanduser().resolve()
        self.root.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.state_path = self.root / "state.json"
        self.db_dir = self.root / "var/lib/calco"
        self.db_path = self.db_dir / "calco.db"
        self.backup_dir = self.root / "var/backup/calco"
        self.baseline_path = self.root / "pg_baseline.json"
        self.port = int(getattr(ctx.opts, "remote_port", None) or DEFAULT_REMOTE_PORT)
        self.http_stop: Any = None
        if source_dump is not None:
            source_dump = source_dump.expanduser().resolve()
            if not source_dump.is_file():
                raise CutoverError(f"fake remote snapshot dump source missing: {source_dump}")
        if self.state_path.is_file():
            try:
                st = json.loads(self.state_path.read_text(encoding="utf-8"))
            except Exception:
                st = {}
        else:
            st = {}
        if source_dump is not None:
            st["source_dump"] = str(source_dump)
        if not st.get("source_dump") or not Path(str(st["source_dump"])).is_file():
            default_dump = REPO_ROOT / "data" / "backups" / "calco-prod-20261217-150808.dump"
            if source_dump is None and default_dump.is_file():
                st["source_dump"] = str(default_dump)
            else:
                raise CutoverError(
                    "rehearse requires --fake-remote-dump PATH (existing prod dump copy)"
                )
        dump_path = Path(str(st["source_dump"]))
        dump_sha = sha256_file(dump_path)
        if self.baseline_path.is_file():
            try:
                cached = json.loads(self.baseline_path.read_text(encoding="utf-8"))
            except Exception:
                cached = {}
            if not isinstance(cached, dict) or cached.get("source_dump_sha256") != dump_sha:
                self.baseline_path.unlink(missing_ok=True)
        st["source_dump_sha256"] = dump_sha
        st.update(
            {
                "backend_active": True,
                "deployed_engine": "postgres",
                "health": True,
                "http_backend": False,
                "backup_timer_active": False,
                "backup_timer_enabled": False,
                "imports_active": 0,
                "env_names": [
                    "CORS_ALLOWED_ORIGINS",
                    "SESSION_COOKIE_NAME",
                    "SESSION_COOKIE_SECURE",
                    "SESSION_TTL_SECONDS",
                ],
                "version": "0.1.0",
            }
        )
        self.state = st
        self._save_state()

    def _save_state(self) -> None:
        tmp = self.state_path.with_name(f".state.json.tmp-{os.getpid()}")
        tmp.write_text(json.dumps(self.state, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.state_path)

    def validate_password_file(self) -> None:
        return None

    def check_sudo(self) -> None:
        return None

    def backend_active(self) -> bool:
        return bool(self.state.get("backend_active"))

    def health(self) -> bool:
        if self.state.get("http_backend"):
            try:
                with urllib.request.urlopen(
                    f"http://127.0.0.1:{self.port}/api/health", timeout=5
                ) as resp:
                    return resp.status == 200 and resp.read().strip() == b"ok"
            except Exception:
                return False
        return bool(self.state.get("health", True))

    def version(self) -> str:
        if self.state.get("http_backend"):
            try:
                with urllib.request.urlopen(
                    f"http://127.0.0.1:{self.port}/api/version", timeout=5
                ) as resp:
                    return resp.read().decode().strip()
            except Exception:
                return ""
        return str(self.state.get("version", "0.1.0"))

    def env_names(self) -> list[str]:
        return list(self.state.get("env_names", []))

    def active_imports_count(self) -> int:
        return int(self.state.get("imports_active", 0))

    def stop_backend(self) -> None:
        if self.http_stop is not None:
            self.http_stop()
        self.state["backend_active"] = False
        self.state["http_backend"] = False
        self._save_state()

    def dump_prod(self, local_path: Path) -> None:
        source = Path(str(self.state["source_dump"]))
        if not source.is_file():
            raise CutoverError(f"fake remote source dump missing: {source}")
        atomic_copy_private(source, local_path)

    def _scratch_baseline_from_dump(self) -> dict[str, Any]:
        pg_url = resolve_pg_url(self.ctx)
        scratch_db = "calco_cutover_fake_remote"
        try:
            require_cutover_database_name(
                scratch_db, allowed=(scratch_db,), role="fake remote baseline"
            )
        except DbGuardError as exc:
            raise CutoverError(str(exc)) from exc
        scratch_url = url_with_database(pg_url, scratch_db)
        dump = Path(str(self.state["source_dump"]))
        if not dump.is_file():
            raise CutoverError(f"fake remote source dump missing: {dump}")
        psql_scalar_url(
            self.ctx.runner,
            pg_url,
            "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
            f"WHERE datname = '{scratch_db}' AND pid <> pg_backend_pid()",
            readonly=False,
        )
        self.ctx.runner.run(
            ["psql", pg_url, "-X", "-q", "-v", "ON_ERROR_STOP=1", "-c", f'DROP DATABASE IF EXISTS "{scratch_db}"'],
            capture=True,
        )
        self.ctx.runner.run(
            ["psql", pg_url, "-X", "-q", "-v", "ON_ERROR_STOP=1", "-c", f'CREATE DATABASE "{scratch_db}"'],
            capture=True,
        )
        try:
            self.ctx.runner.run(
                ["pg_restore", "--no-owner", "--no-privileges", "--exit-on-error", "-d", scratch_url, str(dump)],
                capture=True,
            )
            migrations = psql_migrations_rows(self.ctx.runner, scratch_url, readonly=True)
            counts = local_counts(self.ctx.runner, scratch_url)
            baseline = {
                "source_dump_sha256": sha256_file(dump),
                "migrations": migrations,
                "counts": counts,
            }
            write_private_text(
                self.ctx,
                self.baseline_path,
                json.dumps(baseline, indent=2, sort_keys=True) + "\n",
            )
            return baseline
        finally:
            self.ctx.runner.run(
                ["psql", pg_url, "-X", "-q", "-v", "ON_ERROR_STOP=1", "-c",
                 "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
                 f"WHERE datname = '{scratch_db}' AND pid <> pg_backend_pid()"],
                capture=True,
                allow_nonzero=True,
            )
            self.ctx.runner.run(
                ["psql", pg_url, "-X", "-q", "-v", "ON_ERROR_STOP=1", "-c",
                 f'DROP DATABASE IF EXISTS "{scratch_db}"'],
                capture=True,
                allow_nonzero=True,
            )

    def pg_baseline(self) -> dict[str, Any]:
        dump = Path(str(self.state.get("source_dump", "")))
        current_sha = sha256_file(dump) if dump.is_file() else ""
        if self.baseline_path.is_file():
            try:
                data = json.loads(self.baseline_path.read_text(encoding="utf-8"))
                if (
                    isinstance(data, dict)
                    and data.get("migrations")
                    and data.get("counts")
                    and current_sha
                    and data.get("source_dump_sha256") == current_sha
                ):
                    return data
            except Exception:
                pass
        return self._scratch_baseline_from_dump()

    def effective_database_url(self) -> str:
        engine = self.state.get("deployed_engine")
        if engine == "sqlite":
            return SQLITE_URL
        if engine == "postgres":
            return "postgres://calco@localhost/calco?host=/run/postgresql"
        return ""

    def migrate_unit_text(self) -> str:
        engine = self.state.get("deployed_engine")
        source = f"/nix/store/fake-calco-backend/share/calco/migrations/{engine}"
        return f"ExecStart=sqlx migrate run --source {source}"

    def backup_timer_active(self) -> bool:
        return bool(self.state.get("backup_timer_active"))

    def backup_timer_enabled(self) -> bool:
        return bool(
            self.state.get("backup_timer_enabled", self.state.get("backup_timer_active", False))
        )

    def stop_backup_timer(self) -> None:
        self.state["backup_timer_active"] = False
        self._save_state()

    def start_backend(self) -> None:
        self.state["backend_active"] = True
        self._save_state()

    def wait_health(self, timeout: float = 60.0) -> bool:
        return self.health()

    def postgres_data_dir_exists(self) -> bool:
        return True

    def postgres_loaded(self) -> bool:
        return True

    def list_backup_artifacts(self) -> list[str]:
        if not self.backup_dir.is_dir():
            return []
        return sorted(
            p.name
            for p in self.backup_dir.iterdir()
            if p.is_file() and BACKUP_PATTERN.fullmatch(p.name)
        )

    def start_backup_service(self) -> None:
        self.backup_dir.mkdir(parents=True, exist_ok=True, mode=0o750)
        os.chmod(self.backup_dir, 0o750)
        self.ctx.runner.run(
            ["bash", str(REPO_ROOT / "nix" / "sqlite-backup.sh")],
            capture=True,
            env_extra={
                "CALCO_SQLITE_DB": str(self.db_path),
                "CALCO_BACKUP_DIR": str(self.backup_dir),
                "CALCO_BACKUP_RETENTION_DAYS": "14",
            },
        )

    def artifact_stat(self, name: str) -> tuple[int, str, str]:
        path = self.backup_dir / name
        if not path.is_file():
            raise CutoverError(f"fake remote backup artifact missing: {name}")
        mode = stat.S_IMODE(path.stat().st_mode)
        return mode, "calco", "calco"

    def resolve_backup_tools(self) -> tuple[str, str]:
        return tool_path("sqlite3"), tool_path("zstd")

    def _parse_sqlite_counts(self, text: str) -> dict[str, int]:
        counts: dict[str, int] = {}
        for line in text.splitlines():
            if "|" not in line:
                continue
            name, value = line.split("|", 1)
            try:
                counts[name] = int(value)
            except ValueError as exc:
                raise CutoverError("unable to parse fake sqlite counts") from exc
        if set(counts) != set(APP_TABLES):
            raise CutoverError("fake sqlite counts query did not return all 24 app tables")
        return counts

    def verify_artifact(self, name: str) -> dict[str, Any]:
        sqlite_bin, zstd_bin = self.resolve_backup_tools()
        artifact = self.backup_dir / name
        temp = self.ctx.work_dir / "rollback" / f".verify-{os.getpid()}.db"
        temp.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        try:
            self.ctx.runner.run(
                [zstd_bin, "-dc", str(artifact)], capture=True, stdout_path=temp
            )
            os.chmod(temp, 0o600)
            integrity = self.ctx.runner.run(
                [sqlite_bin, str(temp), "PRAGMA integrity_check;"], capture=True
            ).stdout.strip()
            if integrity != "ok":
                raise CutoverError("fake backup integrity_check is not ok")
            fk = self.ctx.runner.run(
                [sqlite_bin, str(temp), "PRAGMA foreign_key_check;"], capture=True
            ).stdout.strip()
            if fk:
                raise CutoverError("fake backup foreign_key_check is not empty")
            parts = [f"SELECT '{t}', count(*) FROM {t}" for t in APP_TABLES]
            counts_sql = " UNION ALL ".join(parts) + " ORDER BY 1"
            counts = self._parse_sqlite_counts(
                self.ctx.runner.run(
                    [sqlite_bin, str(temp), counts_sql], capture=True
                ).stdout
            )
            mig_out = self.ctx.runner.run(
                [
                    sqlite_bin,
                    str(temp),
                    "SELECT version, description, success, length(checksum), hex(checksum) "
                    "FROM _sqlx_migrations ORDER BY version",
                ],
                capture=True,
            ).stdout.strip()
            mig_rows = [line.split("|") for line in mig_out.splitlines() if line]
            if len(mig_rows) != 1 or mig_rows[0][:4] != ["1", "baseline", "1", "48"]:
                raise CutoverError("fake backup sqlx migration bookkeeping mismatch")
            baseline = REPO_ROOT / "backend" / "migrations" / "sqlite" / "0001_baseline.sql"
            expected_hex = hashlib.sha384(baseline.read_bytes()).hexdigest().upper()
            if len(mig_rows[0]) < 5 or mig_rows[0][4].upper() != expected_hex:
                raise CutoverError("fake backup sqlx migration checksum mismatch")
            return {"counts": counts, "migrations": mig_rows}
        finally:
            for suffix in ("", "-wal", "-shm", "-journal"):
                Path(str(temp) + suffix).unlink(missing_ok=True)

    def live_counts(self) -> dict[str, int]:
        sqlite_bin, _ = self.resolve_backup_tools()
        parts = [f"SELECT '{t}', count(*) FROM {t}" for t in APP_TABLES]
        counts_sql = " UNION ALL ".join(parts) + " ORDER BY 1"
        result = self.ctx.runner.run(
            [sqlite_bin, "-readonly", str(self.db_path), counts_sql], capture=True
        )
        return self._parse_sqlite_counts(result.stdout)

    def install_artifact(self, local_artifact: Path, expected_sha: str, *, replace: bool) -> dict[str, Any]:
        if self.backend_active():
            raise CutoverError("fake remote backend is active")
        self.db_dir.mkdir(parents=True, exist_ok=True, mode=0o750)
        os.chmod(self.db_dir, 0o750)
        sidecars = [
            Path(str(self.db_path) + s)
            for s in ("-wal", "-shm", "-journal")
            if Path(str(self.db_path) + s).exists()
        ]
        if self.db_path.exists():
            same = sha256_file(self.db_path) == expected_sha
            if same and not sidecars:
                return {"noop": True, "sha256": expected_sha, "backup": None}
            if not replace:
                raise CutoverError(
                    "fake remote calco.db or sidecars differ from staged artifact; pass --replace"
                )
            ts = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
            backup = self.db_path.with_name(f"calco.db.pre-install-{ts}")
            atomic_copy_private(self.db_path, backup)
            for s in sidecars:
                atomic_copy_private(s, Path(str(backup) + s.name[len(self.db_path.name):]))
        for s in sidecars:
            s.unlink(missing_ok=True)
        temp = self.db_dir / f".calco.db.stage-{os.getpid()}"
        try:
            atomic_copy_private(local_artifact, temp)
            os.replace(temp, self.db_path)
            os.chmod(self.db_path, 0o600)
        finally:
            temp.unlink(missing_ok=True)
        actual = sha256_file(self.db_path)
        if actual != expected_sha:
            raise CutoverError("fake remote installed calco.db sha256 mismatch")
        return {"noop": False, "sha256": actual, "backup": None}

    def rollback_backup(self, timestamp: str) -> dict[str, Any]:
        self.backup_dir.mkdir(parents=True, exist_ok=True, mode=0o750)
        dest = self.backup_dir / f"rollback-{timestamp}.db"
        if not self.db_path.is_file():
            raise CutoverError("fake remote SQLite db missing for rollback backup")
        atomic_copy_private(self.db_path, dest)
        for s in ("-wal", "-shm"):
            src = Path(str(self.db_path) + s)
            if src.is_file():
                atomic_copy_private(src, Path(str(dest) + s))
        return {"path": str(dest)}

    def smoke_authenticated_checks(
        self, *, username: str, password: str, api_key: str
    ) -> None:
        base = f"http://127.0.0.1:{self.port}"
        def req(method, path, body=None, headers=None, expected=(200,)):
            data = None
            hdrs = {"Accept": "application/json"}
            if headers:
                hdrs.update(headers)
            if body is not None:
                data = json.dumps(body).encode()
                hdrs["Content-Type"] = "application/json"
            request = urllib.request.Request(base + path, data=data, headers=hdrs, method=method)
            try:
                with urllib.request.urlopen(request, timeout=30) as resp:
                    raw = resp.read()
                    status = resp.status
                    set_cookies = resp.headers.get_all("Set-Cookie") or []
            except urllib.error.HTTPError as exc:
                raw = exc.read()
                status = exc.code
                set_cookies = exc.headers.get_all("Set-Cookie") or []
            if status not in expected:
                raise CutoverError(f"smoke request {method} {path} failed with status {status}")
            parsed = json.loads(raw.decode()) if raw.strip() else None
            return parsed, set_cookies
        _, cookies = req(
            "POST",
            "/api/auth/login",
            body={"username": username, "password": password},
        )
        cookie = ""
        for value in cookies:
            pair = value.split(";", 1)[0].strip()
            if "=" in pair:
                cookie = pair
                break
        if not cookie:
            raise CutoverError("smoke login did not return session cookie")
        session, _ = req("GET", "/api/auth/session", headers={"Cookie": cookie})
        if not isinstance(session, dict) or session.get("identity", {}).get("username") != username:
            raise CutoverError("smoke session username mismatch")
        today = datetime.now(timezone.utc).date()
        today_s = today.isoformat()
        from_s = (today.replace(day=1)).isoformat()
        req("GET", "/api/foods/search?q=apple", headers={"Cookie": cookie})
        req("GET", f"/api/logs?log_date={today_s}", headers={"Cookie": cookie})
        req("GET", f"/api/logs/recent-items?from_date={from_s}&to_date={today_s}", headers={"Cookie": cookie})
        req("GET", f"/api/goal?date={today_s}", headers={"Cookie": cookie})
        body = {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": {"name": "search_foods", "arguments": {"query": "apple"}},
        }
        mcp, _ = req(
            "POST",
            "/api/mcp",
            body=body,
            headers={
                "Authorization": f"Bearer {api_key}",
                "Accept": "application/json, text/event-stream",
            },
        )
        if not isinstance(mcp, dict) or "error" in mcp or not isinstance(mcp.get("result"), dict) or mcp["result"].get("isError") is True:
            raise CutoverError("smoke MCP read tool call failed")


def _start_local_backend(
    ctx: Context, binary: Path, port: int, database_url: str
) -> subprocess.Popen[bytes]:
    if port_is_open(port):
        raise CutoverError(f"port {port} is already in use")
    env = os.environ.copy()
    env.pop("CALCO_CONFIG_FILE", None)
    env.update(
        {
            "DATABASE_URL": database_url,
            "APP_HOST": "127.0.0.1",
            "APP_PORT": str(port),
            "SESSION_COOKIE_NAME": "calco_session",
            "SESSION_COOKIE_SECURE": "false",
            "MCP_ALLOWED_HOSTS": f"127.0.0.1:{port},localhost:{port}",
            "RUST_LOG": "warn",
        }
    )
    log_path = ctx.work_dir / "reports" / "rehearsal-backend.log"
    log_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    handle = open(log_path, "ab")
    os.chmod(log_path, 0o600)
    proc = subprocess.Popen([str(binary)], env=env, stdout=handle, stderr=subprocess.STDOUT)
    proc._calco_log = handle  # type: ignore[attr-defined]
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            handle.close()
            raise CutoverError(f"rehearsal backend exited early with status {proc.returncode}")
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/health", timeout=1) as resp:
                if resp.status == 200 and resp.read().strip() == b"ok":
                    return proc
        except Exception:
            pass
        time.sleep(0.1)
    proc.terminate()
    handle.close()
    raise CutoverError("rehearsal backend did not become healthy")


def _stop_proc(proc: subprocess.Popen[bytes] | None) -> None:
    if proc is None:
        return
    try:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=10)
    finally:
        handle = getattr(proc, "_calco_log", None)
        if handle is not None:
            handle.close()


def cmd_rehearse(ctx: Context, args: argparse.Namespace) -> int:
    if ctx.dry_run:
        require_tools(_local_tool_names())
        resolve_restore_db(args)
        resolve_pg_url(ctx)
        require_ports_free()
        resolve_backend_path(getattr(args, "pg_backend", None), "pg-backend")
        resolve_backend_path(getattr(args, "sqlite_backend", None), "sqlite-backend")
        fake_root = getattr(args, "fake_remote", None)
        if not fake_root:
            raise CutoverError("rehearse requires --fake-remote DIR")
        dump = getattr(args, "fake_remote_dump", None)
        if dump and not Path(dump).expanduser().is_file():
            raise CutoverError(f"fake remote dump source missing: {dump}")
        for step in (
            "initialize fake remote directory/state (backend active, postgres engine, env names without DATABASE_URL, imports 0)",
            "preflight (Mac tools/docker/local PG/scratch names/ports + fake remote read-only checks)",
            "snapshot (fake remote stops backend, streams source prod dump, computes baseline via local scratch PG, invalidates stale artifacts)",
            "restore (local calco_prod_restore, --replace-scratch aware, sqlx migrate postgres, verify baseline)",
            "migrate (pristine SQLite artifact + strengthened report gate + provenance)",
            "parity (local 3101/3102 read-only API parity + determinism + pristine checksum before/after)",
            "install (fake remote directory install 0600, sha/mode verification)",
            "deploy (print Mac steps)",
            "simulate fake deploy -> verify-deploy/smoke/backup -> rollback fake",
        ):
            ctx.plan(step)
        return 0
    require_tools(_local_tool_names())
    guard_self_checks()
    resolve_restore_db(args)
    resolve_pg_url(ctx)
    require_ports_free()
    pg_backend = resolve_backend_path(getattr(args, "pg_backend", None), "pg-backend")
    sqlite_backend = resolve_backend_path(
        getattr(args, "sqlite_backend", None), "sqlite-backend"
    )
    fake_root_raw = getattr(args, "fake_remote", None)
    if not fake_root_raw:
        raise CutoverError("rehearse requires --fake-remote DIR")
    dump_raw = getattr(args, "fake_remote_dump", None)
    dump_path = Path(dump_raw).expanduser() if dump_raw else None
    ctx.remote = FakeRemote(ctx, Path(fake_root_raw), dump_path)
    ctx.state = load_state(ctx.work_dir)
    ensure_work_dir(ctx)
    # Pre-deploy flow.
    for name, func in (
        ("preflight", cmd_preflight),
        ("snapshot", cmd_snapshot),
        ("restore", cmd_restore),
        ("migrate", cmd_migrate),
        ("parity", cmd_parity),
        ("install", cmd_install),
        ("deploy", cmd_deploy),
    ):
        step_args = args
        if name == "deploy":
            step_args = argparse.Namespace(**vars(args))
            step_args.rehearsal = True
        rc = func(ctx, step_args)
        if rc != 0:
            return rc
        ctx.log(f"step {name}: ok")
    # Simulate the operator deploy transition for rehearsal verification.
    fake = ctx.remote
    assert isinstance(fake, FakeRemote)
    fake.state["deployed_engine"] = "sqlite"
    fake.state["backup_timer_active"] = True
    fake.state["backup_timer_enabled"] = True
    fake.state["backend_active"] = True
    fake.state["http_backend"] = True
    fake._save_state()
    sqlite_proc = None
    pg_proc = None
    try:
        sqlite_proc = _start_local_backend(
            ctx, sqlite_backend, fake.port, f"sqlite://{fake.db_path.resolve()}"
        )
        fake.http_stop = lambda: _stop_proc(sqlite_proc)
        for name, func in (
            ("verify-deploy", cmd_verify_deploy),
            ("smoke", cmd_smoke),
            ("backup", cmd_backup),
        ):
            if name == "smoke":
                smoke_args = argparse.Namespace(**vars(args))
                smoke_args.manual_smoke_ack = True
                rc = func(ctx, smoke_args)
            else:
                rc = func(ctx, args)
            if rc != 0:
                return rc
            ctx.log(f"step {name}: ok")
        # Rollback rehearsal: stops sqlite backend, preserves backup, checks baseline.
        rc = cmd_rollback(ctx, args)
        if rc != 0:
            return rc
        ctx.log("step rollback: ok")
        # Simulate operator flip back to Postgres and verify idempotent rollback.
        _stop_proc(sqlite_proc)
        sqlite_proc = None
        fake.http_stop = None
        fake.state["deployed_engine"] = "postgres"
        fake.state["backend_active"] = True
        fake.state["http_backend"] = True
        fake._save_state()
        pg_url = resolve_pg_url(ctx)
        restore_url = resolve_restore_url(pg_url, resolve_restore_db(args))
        pg_proc = _start_local_backend(ctx, pg_backend, fake.port, restore_url)
        rc = cmd_rollback(ctx, args)
        if rc != 0:
            return rc
        ctx.log("step rollback (already postgres): ok")
        report = {
            "ok": True,
            "finished_at": datetime.now(timezone.utc).isoformat(),
            "work_dir": str(ctx.work_dir),
            "fake_remote": str(fake.root),
            "snapshot_sha256": ctx.state.get("snapshot", {}).get("sha256"),
            "migrate": ctx.state.get("migrate"),
            "parity": ctx.state.get("parity"),
            "install": ctx.state.get("install"),
            "backup": ctx.state.get("backup"),
            "rollback": ctx.state.get("rollback"),
        }
        write_private_text(
            ctx,
            ctx.work_dir / "rehearsal" / "rehearsal-report.json",
            json.dumps(report, indent=2, sort_keys=True) + "\n",
        )
        ctx.log("local fake-remote rehearsal completed cleanly")
        return 0
    finally:
        _stop_proc(sqlite_proc)
        _stop_proc(pg_proc)

# ─── CLI ────────────────────────────────────────────────────────────────────


def _extract_globals(argv: Sequence[str]) -> tuple[list[str], dict[str, Any]]:
    rest: list[str] = []
    globals_: dict[str, Any] = {"dry_run": False, "work_dir": None}
    index = 0
    items = list(argv)
    while index < len(items):
        item = items[index]
        if item == "--dry-run":
            globals_["dry_run"] = True
            index += 1
            continue
        if item == "--work-dir":
            if index + 1 >= len(items):
                raise CutoverError("--work-dir requires a value")
            globals_["work_dir"] = items[index + 1]
            index += 2
            continue
        if item.startswith("--work-dir="):
            globals_["work_dir"] = item.split("=", 1)[1]
            index += 1
            continue
        rest.append(item)
        index += 1
    return rest, globals_


def _build_parser() -> argparse.ArgumentParser:
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--work-dir", dest="work_dir_opt", default=argparse.SUPPRESS)
    common.add_argument(
        "--pg-url",
        default=argparse.SUPPRESS,
        help="local Postgres maintenance URL (database postgres)",
    )
    common.add_argument("--restore-db", default=argparse.SUPPRESS)
    common.add_argument(
        "--replace-scratch", action="store_true", default=argparse.SUPPRESS
    )
    common.add_argument("--remote-host", default=argparse.SUPPRESS)
    common.add_argument("--remote-user", default=argparse.SUPPRESS)
    common.add_argument("--remote-port", type=int, default=argparse.SUPPRESS)
    common.add_argument("--ssh-identity", default=argparse.SUPPRESS)
    common.add_argument("--sudo-password-file", default=argparse.SUPPRESS)
    common.add_argument("--dotfiles-dir", default=argparse.SUPPRESS)

    parser = argparse.ArgumentParser(
        prog="cutover.sh",
        description=(
            "CalCo Postgres -> SQLite Mac-driven cutover tooling. Global options: "
            "--dry-run --work-dir DIR; common options may appear before or after the step."
        ),
        parents=[common],
    )
    sub = parser.add_subparsers(dest="command", required=True)

    def subparser(name: str, help_text: str) -> argparse.ArgumentParser:
        return sub.add_parser(name, help=help_text, parents=[common])

    p = subparser("preflight", "read-only Mac + remote preflight checks")

    p = subparser("snapshot", "stop remote backend, stream prod pg_dump, capture baseline")

    p = subparser("restore", "restore dump into local calco_prod_restore and apply Postgres migrations")

    p = subparser("migrate", "run migrate.py into pristine SQLite artifact with report/provenance gate")
    p.add_argument("--source-url", default=None)
    p.add_argument("--allow-source-database", default=None)
    p.add_argument("--target", default=None)
    p.add_argument("--report", default=None)

    p = subparser("parity", "local read-only API parity + determinism gates on scratch copies")
    p.add_argument("--pg-backend", default=None)
    p.add_argument("--sqlite-backend", default=None)

    p = subparser("install", "install pristine artifact on remote host via scp + sudo install")
    p.add_argument("--source", default=None)
    p.add_argument("--replace", action="store_true")

    p = subparser("prestage", "pre-switch Mac prep: push, dotfiles engine, flake lock, just build rivendell (no switch)")
    p.add_argument("--apply", action="store_true")

    p = subparser("deploy", "print Mac switch steps (or apply with --apply + confirmation)")
    p.add_argument("--apply", action="store_true")

    p = subparser("abort", "pre-deploy recovery: start Postgres backend and verify health; refuse after SQLite deploy")

    p = subparser("verify-deploy", "remote read-only health/effective DATABASE_URL/unit checks")

    p = subparser("smoke", "remote health/version + read-only authenticated smoke checks")
    p.add_argument("--manual-smoke-ack", action="store_true")
    p.add_argument("--smoke-username", default=None)
    p.add_argument("--smoke-password-file", default=None)
    p.add_argument("--smoke-api-key-file", default=None)

    p = subparser("backup", "trigger remote SQLite backup service and verify artifact/counts")

    p = subparser("rollback", "stop remote SQLite backend, preserve SQLite backup, verify PG baseline, print flip steps")

    p = subparser("all", "preflight/snapshot/restore/migrate/parity/install/deploy orchestration")
    p.add_argument("--pg-backend", default=None)
    p.add_argument("--sqlite-backend", default=None)
    p.add_argument("--apply", action="store_true")
    p.add_argument("--manual-smoke-ack", action="store_true")
    p.add_argument("--smoke-username", default=None)
    p.add_argument("--smoke-password-file", default=None)
    p.add_argument("--smoke-api-key-file", default=None)

    p = subparser("rehearse", "local full rehearsal with a fake remote directory and prod dump source")
    p.add_argument("--pg-backend", default=None)
    p.add_argument("--sqlite-backend", default=None)
    p.add_argument("--fake-remote", default=None, help="directory simulating the remote host")
    p.add_argument("--fake-remote-dump", default=None, help="existing prod dump file used as snapshot source")
    p.add_argument("--manual-smoke-ack", action="store_true")
    p.add_argument("--smoke-username", default=None)
    p.add_argument("--smoke-password-file", default=None)
    p.add_argument("--smoke-api-key-file", default=None)
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    raw = list(sys.argv[1:] if argv is None else argv)
    try:
        rest, globals_ = _extract_globals(raw)
    except CutoverError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    parser = _build_parser()
    try:
        args = parser.parse_args(rest)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 2
    work_raw = globals_["work_dir"] or getattr(args, "work_dir_opt", None)
    work_dir = (
        Path(work_raw).expanduser().resolve()
        if work_raw
        else DEFAULT_WORK_DIR.resolve()
    )
    state = load_state(work_dir)
    ctx = Context(
        work_dir=work_dir,
        dry_run=bool(globals_["dry_run"]),
        opts=args,
        state=state,
        planned=[],
    )
    ctx.runner = CommandRunner(ctx)
    ctx.remote = SSHRemote(ctx)
    handlers = {
        "preflight": cmd_preflight,
        "snapshot": cmd_snapshot,
        "restore": cmd_restore,
        "migrate": cmd_migrate,
        "parity": cmd_parity,
        "install": cmd_install,
        "prestage": cmd_prestage,
        "deploy": cmd_deploy,
        "abort": cmd_abort,
        "verify-deploy": cmd_verify_deploy,
        "smoke": cmd_smoke,
        "backup": cmd_backup,
        "rollback": cmd_rollback,
        "all": cmd_all,
        "rehearse": cmd_rehearse,
    }
    try:
        return handlers[args.command](ctx, args)
    except (CutoverError, DbGuardError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    except (OSError, ValueError, sqlite3.Error) as exc:
        print(f"error: {type(exc).__name__}: {_redact_arg(str(exc))}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
