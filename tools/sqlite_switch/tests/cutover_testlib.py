"""Shared fixtures for Phase 9 cutover tooling tests (no prod/rivendell access)."""

from __future__ import annotations

import hashlib
import json
import os
import sqlite3
import subprocess
import sys
from pathlib import Path
from typing import Any, Mapping, Sequence

TOOLS_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = TOOLS_DIR.parents[1]
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

import cutover  # noqa: E402

CUTOVER_SH = TOOLS_DIR / "cutover.sh"
BASELINE_SQL = REPO_ROOT / "backend" / "migrations" / "sqlite" / "0001_baseline.sql"
BASELINE_SHA384_HEX = hashlib.sha384(BASELINE_SQL.read_bytes()).hexdigest()
DUMMY_CHECKSUM = "0" * 64
DUMMY_MIGRATION_CHECKSUM = "a" * 96
DUMMY_PG_MIGRATION_CHECKSUM = "b" * 96

SHIM_COMMANDS = [
    "psql",
    "pg_dump",
    "pg_restore",
    "sqlite3",
    "zstd",
    "sqlx",
    "curl",
    "docker",
    "systemctl",
    "sudo",
    "nixos-rebuild",
    "git",
    "ssh",
    "scp",
    "cp",
    "mv",
    "chmod",
    "chown",
    "install",
    "stat",
    "sha256sum",
    "sync",
    "rm",
]


def make_valid_artifact(path: Path) -> Path:
    """Create a minimal but structurally valid migrated SQLite baseline file."""
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        path.unlink()
    conn = sqlite3.connect(str(path))
    try:
        conn.executescript(BASELINE_SQL.read_text(encoding="utf-8"))
        conn.execute(
            "CREATE TABLE _sqlx_migrations ("
            "version BIGINT PRIMARY KEY, description TEXT NOT NULL, "
            "installed_on TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP, "
            "success BOOLEAN NOT NULL, checksum BLOB NOT NULL, "
            "execution_time BIGINT NOT NULL)"
        )
        checksum = hashlib.sha384(BASELINE_SQL.read_bytes()).digest()
        conn.execute(
            "INSERT INTO _sqlx_migrations (version, description, success, checksum, execution_time) "
            "VALUES (1, 'baseline', 1, ?, 0)",
            (checksum,),
        )
        conn.commit()
    finally:
        conn.close()
    os.chmod(path, 0o600)
    return path


def make_valid_report() -> dict[str, Any]:
    tables: dict[str, Any] = {}
    for table in cutover.APP_TABLES:
        tables[table] = {
            "row_count": 0,
            "expected_row_count": 0,
            "checksum": DUMMY_CHECKSUM,
            "expected_checksum": DUMMY_CHECKSUM,
            "column_types": {"id": "uuid"},
            "raw_encoding": {"checked": True, "uuid": {}, "timestamp": {}},
            "json_canonical": True,
            "spot_checks": {},
        }
    return {
        "format_version": 1,
        "migrated_at": "2026-12-17T09:00:00Z",
        "elapsed_seconds": 1.5,
        "source_database": "calco_prod_restore",
        "seed_rows_cleared": {"nutrients": 0, "units": 0},
        "tables": tables,
        "checks": {
            "integrity_check": {"ok": True, "result": "ok"},
            "foreign_key_check": {"ok": True, "violations": []},
            "raw_encoding": {"checked": True, "ok": True, "columns_checked": 1},
            "schema": {"ok": True, "mismatches": [], "baseline_objects": 46},
            "sqlx_migrations": {
                "valid": True,
                "version": 1,
                "description": "baseline",
                "success": 1,
                "checksum_length": 48,
                "checksum_sha384": DUMMY_MIGRATION_CHECKSUM,
                "expected_checksum_sha384": DUMMY_MIGRATION_CHECKSUM,
            },
            "manifest": {"checked": False, "valid": True},
            "seed_validation": {
                "ok": True,
                "missing_baseline_nutrients": [],
                "missing_baseline_units": [],
                "extra_source_nutrients": [],
                "extra_source_units": [],
                "required_nutrients": [],
                "required_units": [],
                "source_nutrients_count": 0,
                "source_units_count": 0,
            },
            "source_snapshot": {
                "exported": True,
                "mode": "pg_export_snapshot",
                "isolation": "REPEATABLE READ READ ONLY",
                "used_for_schema": True,
                "used_for_copy": True,
                "used_for_oracle": True,
                "used_for_raw_digests": True,
                "used_for_seed_codes": True,
            },
        },
        "failures": [],
        "clean": True,
    }


def make_valid_report_and_state(
    work_dir: Path,
    root: Path,
    *,
    artifact: Path | None = None,
    dump: Path | None = None,
    provenance_override: Mapping[str, Any] | None = None,
) -> dict[str, Path]:
    work_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    for sub in ("reports", "dumps", "pristine", "parity", "rollback"):
        (work_dir / sub).mkdir(parents=True, exist_ok=True, mode=0o700)
    reports = work_dir / "reports"
    dumps = work_dir / "dumps"
    if artifact is None:
        artifact = work_dir / "pristine" / "calco.db"
        make_valid_artifact(artifact)
    if dump is None:
        dump = dumps / "fixture.dump"
        dump.write_bytes(b"fake pg dump fixture")
        os.chmod(dump, 0o600)
    report = make_valid_report()
    report_path = reports / "migrate-report.json"
    report_path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(report_path, 0o600)

    dump_sha = cutover.sha256_file(dump)
    baseline_migrations = [
        {
            "version": 1,
            "description": "baseline",
            "success": 1,
            "checksum": DUMMY_PG_MIGRATION_CHECKSUM,
        }
    ]
    baseline_counts = {table: 0 for table in cutover.APP_TABLES}
    baseline = {"migrations": baseline_migrations, "counts": baseline_counts}
    baseline_path = dumps / "snapshot-baseline.json"
    baseline_path.write_text(json.dumps(baseline, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(baseline_path, 0o600)

    identity_payload = {
        "dump_sha256": dump_sha,
        "restore_db": "calco_prod_restore",
        "migrations": baseline_migrations,
        "counts": baseline_counts,
    }
    restore_identity = hashlib.sha256(
        json.dumps(identity_payload, sort_keys=True, separators=(",", ":")).encode()
    ).hexdigest()
    provenance = {
        "dump_sha256": dump_sha,
        "restore_identity": restore_identity,
        "restore_db": "calco_prod_restore",
    }
    if provenance_override is not None:
        provenance = dict(provenance_override)

    manifest = {
        "target": str(artifact.resolve()),
        "sha256": cutover.sha256_file(artifact),
        "size": artifact.stat().st_size,
        "report": str(report_path.resolve()),
        "report_sha256": cutover.sha256_file(report_path),
        "source_database": "calco_prod_restore",
        "tables": len(cutover.APP_TABLES),
        "provenance": provenance,
        "created_at": "2026-12-17T09:00:00+00:00",
    }
    manifest_path = reports / "migrate-artifact.json"
    manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(manifest_path, 0o600)

    parity_dir = work_dir / "parity"
    parity_report = {
        "ok": True,
        "request_count": 10,
        "diff_count": 0,
        "deterministic": True,
        "scratch_token_hashes": [],
    }
    parity_report_path = parity_dir / "parity-report.json"
    parity_report_path.write_text(
        json.dumps(parity_report, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    os.chmod(parity_report_path, 0o600)

    state = {
        "snapshot": {
            "dump": str(dump.resolve()),
            "sha256": dump_sha,
            "size": dump.stat().st_size,
            "captured_at": "2026-12-17T08:55:00+00:00",
            "baseline": baseline,
            "baseline_file": str(baseline_path.resolve()),
        },
        "restore": {
            "dump_sha256": dump_sha,
            "restore_db": "calco_prod_restore",
            "restored_at": "2026-12-17T08:56:00+00:00",
            "applied_versions": [],
            "identity": restore_identity,
            "clean": True,
        },
        "migrate": {
            "source_database": "calco_prod_restore",
            "target": str(artifact.resolve()),
            "report": str(report_path.resolve()),
            "artifact_manifest": str(manifest_path.resolve()),
            "sha256": cutover.sha256_file(artifact),
            "clean": True,
            "reused": False,
            "provenance": provenance,
        },
        "parity": {
            "ok": True,
            "report": str(parity_report_path.resolve()),
            "request_count": 10,
            "diff_count": 0,
            "deterministic": True,
            "scratch_token_hashes": [],
            "pristine_sha256": cutover.sha256_file(artifact),
            "provenance": provenance,
        },
    }
    state_path = work_dir / "state.json"
    state_path.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(state_path, 0o600)
    return {
        "artifact": artifact,
        "dump": dump,
        "report": report_path,
        "manifest": manifest_path,
        "parity_report": parity_report_path,
        "state": state_path,
        "baseline": baseline_path,
    }


def make_root(tmp_path: Path) -> Path:
    root = tmp_path / "root"
    for rel in ("var/lib/calco", "var/backup/calco", "var/lib/postgresql"):
        path = root / rel
        path.mkdir(parents=True, exist_ok=True)
        os.chmod(path, 0o750 if rel != "var/lib/postgresql" else 0o700)
    return root


def make_fake_bin(tmp_path: Path, log_path: Path, overrides: Mapping[str, str] | None = None) -> Path:
    fake_bin = tmp_path / "fake-bin"
    fake_bin.mkdir(parents=True, exist_ok=True)
    for name in SHIM_COMMANDS:
        shim = fake_bin / name
        if overrides and name in overrides:
            content = overrides[name]
        else:
            content = (
                "#!/bin/sh\n"
                f'printf "%s\\n" "{name} $*" >> {str(log_path)!r}\n'
                "exit 0\n"
            )
        shim.write_text(content, encoding="utf-8")
        os.chmod(shim, 0o755)
    return fake_bin


def fake_env(fake_bin: Path, extra: Mapping[str, str] | None = None) -> dict[str, str]:
    env = os.environ.copy()
    env["PATH"] = f"{fake_bin}:{env.get('PATH', '')}"
    if extra:
        env.update(extra)
    return env


def run_cutover(
    args: Sequence[str],
    *,
    fake_bin: Path,
    env: Mapping[str, str] | None = None,
    input_text: str | None = None,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [str(CUTOVER_SH), *args],
        cwd=REPO_ROOT,
        env=dict(env) if env is not None else fake_env(fake_bin),
        capture_output=True,
        text=True,
        timeout=120,
        input=input_text,
    )


def make_dummy_backend(path: Path) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    os.chmod(path, 0o755)
    return path


def read_log(path: Path) -> str:
    return path.read_text(encoding="utf-8") if path.exists() else ""


def completed(returncode: int = 0, stdout: str = "", stderr: str = ""):
    return subprocess.CompletedProcess([], returncode, stdout=stdout, stderr=stderr)
