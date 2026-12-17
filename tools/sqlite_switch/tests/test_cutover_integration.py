"""Gated Phase 9 cutover local integration test.

Skipped by default. Supply a user-provided production dump copy and a local
PostgreSQL maintenance URL explicitly:

    CALCO_CUTOVER_PROD_DUMP=/path/to/prod.dump \\
    CALCO_CUTOVER_LOCAL_PG_URL=postgres://calco:calco@localhost:5432/postgres \\
    CALCO_CUTOVER_PG_BACKEND=.../calco-backend \\
    CALCO_CUTOVER_SQLITE_BACKEND=.../calco-backend \\
    uv run pytest -q tests/test_cutover_integration.py

The test never touches the dev ``calco`` database or the real remote host:
restore/migrate/parity use only ``calco_prod_restore`` and disposable scratch
copies under ``tmp_path``; the remote is a local fake directory.
"""

from __future__ import annotations

import json
import os
import sqlite3
import stat
import subprocess
import sys
from pathlib import Path

import pytest

from cutover_testlib import CUTOVER_SH, REPO_ROOT, TOOLS_DIR

if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

import cutover  # noqa: E402
import db_guard  # noqa: E402


def _integration_inputs():
    dump = os.environ.get("CALCO_CUTOVER_PROD_DUMP")
    pg_url = os.environ.get("CALCO_CUTOVER_LOCAL_PG_URL")
    if not dump or not pg_url:
        pytest.skip(
            "set CALCO_CUTOVER_PROD_DUMP and CALCO_CUTOVER_LOCAL_PG_URL to run local cutover integration"
        )
    dump_path = Path(dump)
    if not dump_path.is_absolute():
        dump_path = (REPO_ROOT / dump_path).resolve()
    if not dump_path.is_file():
        pytest.fail(f"CALCO_CUTOVER_PROD_DUMP is not a readable file: {dump_path}")
    try:
        db_guard.require_cutover_target_url(
            pg_url, allowed=(db_guard.CUTOVER_MAINTENANCE_DATABASE,), role="maintenance"
        )
    except db_guard.DbGuardError as exc:
        pytest.fail(f"unsafe CALCO_CUTOVER_LOCAL_PG_URL: {exc}")
    pg_backend = os.environ.get("CALCO_CUTOVER_PG_BACKEND")
    sqlite_backend = os.environ.get("CALCO_CUTOVER_SQLITE_BACKEND")
    if not pg_backend:
        pg_backend = str(REPO_ROOT / "data" / "cutover" / "build-pg" / "debug" / "calco-backend")
    if not sqlite_backend:
        sqlite_backend = str(
            REPO_ROOT / "data" / "cutover" / "build-sqlite" / "debug" / "calco-backend"
        )
    pg_backend = str(
        Path(pg_backend)
        if Path(pg_backend).is_absolute()
        else (REPO_ROOT / pg_backend).resolve()
    )
    sqlite_backend = str(
        Path(sqlite_backend)
        if Path(sqlite_backend).is_absolute()
        else (REPO_ROOT / sqlite_backend).resolve()
    )
    for label, path in (("pg", pg_backend), ("sqlite", sqlite_backend)):
        if not Path(path).is_file() or not os.access(path, os.X_OK):
            pytest.skip(
                f"{label} backend binary missing ({path}); set CALCO_CUTOVER_"
                f"{label.upper()}_BACKEND or build it into data/cutover/"
            )
    return dump_path, pg_url, pg_backend, sqlite_backend


def test_local_fake_remote_rehearsal_pipeline(tmp_path: Path) -> None:
    dump_path, pg_url, pg_backend, sqlite_backend = _integration_inputs()
    work = tmp_path / "work"
    fake_remote = tmp_path / "fake-remote"
    command = [
        str(CUTOVER_SH),
        "--work-dir",
        str(work),
        "rehearse",
        "--pg-url",
        pg_url,
        "--replace-scratch",
        "--pg-backend",
        pg_backend,
        "--sqlite-backend",
        sqlite_backend,
        "--fake-remote",
        str(fake_remote),
        "--fake-remote-dump",
        str(dump_path),
    ]
    result = subprocess.run(
        command,
        cwd=REPO_ROOT,
        env=os.environ.copy(),
        capture_output=True,
        text=True,
        timeout=1800,
    )
    assert result.returncode == 0, (
        f"rehearsal failed\nstdout:\n{result.stdout[-4000:]}\n"
        f"stderr:\n{result.stderr[-4000:]}"
    )
    state = json.loads((work / "state.json").read_text())
    assert state["migrate"]["clean"] is True
    assert state["parity"]["ok"] is True
    assert state["parity"]["diff_count"] == 0
    assert state["parity"]["deterministic"] is True
    assert state["parity"]["request_count"] == 653
    assert state["parity"]["request_seed"] == 20261217
    assert state["parity"]["category_counts"] == {
        "admin": 2,
        "custom_foods": 240,
        "diary": 74,
        "diary_preferences": 1,
        "goals": 26,
        "history": 44,
        "imports": 3,
        "mcp": 46,
        "meals": 7,
        "nutrients": 29,
        "nutrition_details": 52,
        "product_details": 36,
        "search": 93,
    }
    assert state["install"]["sha256"] == state["migrate"]["sha256"]
    installed = fake_remote / "var/lib/calco/calco.db"
    assert installed.is_file()
    assert stat.S_IMODE(installed.stat().st_mode) == 0o600
    # Install verified this sha256 before the simulated SQLite backend started;
    # opening the live file in WAL mode/checkpointing may change its bytes.
    assert state["install"]["sha256"] == state["migrate"]["sha256"]
    assert cutover.sha256_file(installed) != ""
    backup = state["backup"]["artifact"]
    assert backup.startswith("/var/backup/calco/")
    assert (fake_remote / "var/backup/calco" / Path(backup).name).is_file()
    rollback_state = state["rollback"]
    assert rollback_state["baseline_verified"] is True
    assert Path(rollback_state["backup"]).is_file()
    assert Path(rollback_state["backup"]).is_relative_to(fake_remote / "var/backup/calco")
    report = json.loads((work / "rehearsal" / "rehearsal-report.json").read_text())
    assert report["ok"] is True
    # No scratch fixtures in the pristine installed database.
    conn = sqlite3.connect(f"file:{installed}?mode=ro", uri=True)
    try:
        scratch = state["parity"]["scratch_token_hashes"]
        for table, column in (
            ("api_keys", "token_hash"),
            ("sessions", "session_token_hash"),
        ):
            values = [row[0] for row in conn.execute(f"SELECT {column} FROM {table}")]
            assert not any(value in scratch for value in values)
    finally:
        conn.close()
    # Snapshot dump was stored privately under the work dir.
    snapshot_dump = Path(state["snapshot"]["dump"])
    assert snapshot_dump.is_file()
    assert stat.S_IMODE(snapshot_dump.stat().st_mode) == 0o600
    assert snapshot_dump.is_relative_to(work / "dumps")
