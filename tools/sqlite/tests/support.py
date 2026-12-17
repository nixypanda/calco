"""Shared stdlib-only helpers for Phase 8 dev-setup tests."""

from __future__ import annotations

import contextlib
import os
import shutil
import socket
import sqlite3
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Iterator

REPO_ROOT = Path(__file__).resolve().parents[3]
SHELL_INIT = REPO_ROOT / "tools" / "sqlite" / "shell-init.sql"
SQLITE_MIGRATIONS = REPO_ROOT / "backend" / "migrations" / "sqlite"
APP_TABLES = (
    "identities",
    "user_profiles",
    "sessions",
    "auth_audit_events",
    "nutrients",
    "units",
    "products",
    "product_nutrients",
    "product_servings",
    "product_categories",
    "food_logs",
    "food_log_nutrients",
    "meals",
    "meal_components",
    "imports",
    "staging_products",
    "staging_product_nutrients",
    "staging_product_servings",
    "staging_product_categories",
    "import_errors",
    "goal_target_versions",
    "diary_preferences",
    "diary_preference_meal_slots",
    "api_keys",
)
TIMESTAMP_COLUMNS = frozenset(
    {
        "created_at",
        "updated_at",
        "deleted_at",
        "last_seen_at",
        "expires_at",
        "revoked_at",
        "committed_at",
        "failed_at",
        "last_used_at",
    }
)
UUID_BLOB = bytes.fromhex("0198C2E47A1B7C3D9E2F112233445566")
UUID_TEXT = "0198c2e4-7a1b-7c3d-9e2f-112233445566"
TIMESTAMP_US = 1797327005123456
TIMESTAMP_TEXT = "2026-12-15T09:30:05.123456Z"
SEED_ENERGY_UUID_TEXT = "a0495ff1-13dc-5f34-bf05-f542e23dd568"


def clean_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    env = os.environ.copy()
    for key in ("DATABASE_URL", "APP_HOST", "APP_PORT", "API_TARGET"):
        env.pop(key, None)
    env["DOCKER_HOST"] = "unix:///nonexistent/docker.sock"
    if extra:
        env.update(extra)
    return env


def run(
    args: list[str],
    *,
    cwd: Path = REPO_ROOT,
    env: dict[str, str] | None = None,
    input_text: str | None = None,
    timeout: float = 180,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        args,
        cwd=str(cwd),
        env=env if env is not None else clean_env(),
        input=input_text,
        text=True,
        capture_output=True,
        timeout=timeout,
        check=False,
    )


def run_just(
    recipe: str,
    *args: str,
    cwd: Path = REPO_ROOT,
    env: dict[str, str] | None = None,
    timeout: float = 180,
) -> subprocess.CompletedProcess[str]:
    return run(["just", recipe, *args], cwd=cwd, env=env, timeout=timeout)


def _copy_working_tree_overlay(dest: Path) -> None:
    """Overlay current uncommitted files onto a fresh git worktree.

    Keeps tests meaningful before implementation is committed while still
    starting from a clean worktree with no ignored data/ or .env artifacts.
    """
    tracked_diff = subprocess.run(
        ["git", "diff", "--name-only", "-z", "HEAD"],
        cwd=str(REPO_ROOT),
        capture_output=True,
        check=True,
    ).stdout
    untracked = subprocess.run(
        ["git", "ls-files", "--others", "--exclude-standard", "-z"],
        cwd=str(REPO_ROOT),
        capture_output=True,
        check=True,
    ).stdout
    names = []
    for raw in (tracked_diff + b"\0" + untracked).split(b"\0"):
        if not raw:
            continue
        rel = raw.decode("utf-8")
        if (
            rel.startswith(".playwright-mcp/")
            or rel.startswith("data/")
            or rel in {".env", "backend/.env", "frontend-web/public/version.json"}
        ):
            continue
        names.append(rel)
    for rel in sorted(set(names)):
        src = REPO_ROOT / rel
        if not src.is_file():
            continue
        dst = dest / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)


@contextlib.contextmanager
def fresh_worktree() -> Iterator[Path]:
    base = Path(tempfile.mkdtemp(prefix="calco-phase8-wt-"))
    dest = base / "repo"
    result = subprocess.run(
        ["git", "worktree", "add", "--detach", str(dest), "HEAD"],
        cwd=str(REPO_ROOT),
        text=True,
        capture_output=True,
        check=False,
    )
    if result.returncode != 0:
        shutil.rmtree(base, ignore_errors=True)
        raise AssertionError(
            f"git worktree add failed: {result.stderr or result.stdout}"
        )
    try:
        _copy_working_tree_overlay(dest)
        yield dest
    finally:
        removed = subprocess.run(
            ["git", "worktree", "remove", "--force", str(dest)],
            cwd=str(REPO_ROOT),
            text=True,
            capture_output=True,
            check=False,
        )
        if removed.returncode != 0:
            shutil.rmtree(base, ignore_errors=True)
            subprocess.run(
                ["git", "worktree", "prune"],
                cwd=str(REPO_ROOT),
                capture_output=True,
                check=False,
            )
        else:
            shutil.rmtree(base, ignore_errors=True)


def migrate_temp_db(db_path: Path) -> None:
    db_path.parent.mkdir(parents=True, exist_ok=True)
    url = f"sqlite://{db_path.resolve()}?mode=rwc"
    proc = run(
        [
            "sqlx",
            "migrate",
            "run",
            "--source",
            str(SQLITE_MIGRATIONS),
            "--no-dotenv",
            "--database-url",
            url,
        ]
    )
    if proc.returncode != 0:
        raise AssertionError(
            f"temp migration failed ({proc.returncode}): "
            f"{proc.stdout}\n{proc.stderr}"
        )


def run_sqlite_cli(
    db_path: Path,
    script: str,
    *,
    init: Path | None = SHELL_INIT,
    cwd: Path = REPO_ROOT,
) -> subprocess.CompletedProcess[str]:
    command = ["sqlite3"]
    if init is not None:
        command.extend(["-init", str(init)])
    command.append(str(db_path))
    return run(command, cwd=cwd, input_text=script)


def sqlite_scalar(db_path: Path, sql: str, params: tuple[object, ...] = ()) -> object:
    conn = sqlite3.connect(str(db_path))
    try:
        row = conn.execute(sql, params).fetchone()
        return None if row is None else row[0]
    finally:
        conn.close()


def port_listening(port: int, host: str = "127.0.0.1") -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.settimeout(0.3)
        return sock.connect_ex((host, port)) == 0


def wait_http(url: str, timeout: float = 30.0) -> tuple[int, str]:
    deadline = time.monotonic() + timeout
    last_error: Exception | None = None
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=2.0) as response:
                return response.status, response.read().decode("utf-8", "replace")
        except (urllib.error.URLError, OSError) as exc:
            last_error = exc
            time.sleep(0.1)
    raise AssertionError(f"timed out waiting for {url}: {last_error}")


def strip_dot_lines(sql_text: str) -> str:
    return "\n".join(
        line for line in sql_text.splitlines() if not line.lstrip().startswith(".")
    )
