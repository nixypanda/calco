"""Phase 9 cutover dry-run / mutation-audit tests using fake PATH shims."""

from __future__ import annotations

import json
import socket
from pathlib import Path

import pytest

from cutover_testlib import (
    make_dummy_backend,
    make_fake_bin,
    make_root,
    make_valid_report_and_state,
    read_log,
    run_cutover,
)


def _fixture(tmp_path: Path):
    work = tmp_path / "work"
    root = make_root(tmp_path)
    artifacts = make_valid_report_and_state(work, root)
    pg_backend = make_dummy_backend(tmp_path / "bin" / "calco-backend-pg")
    sqlite_backend = make_dummy_backend(tmp_path / "bin" / "calco-backend-sqlite")
    log = tmp_path / "shim.log"
    fake_bin = make_fake_bin(tmp_path, log)
    return work, root, artifacts, pg_backend, sqlite_backend, fake_bin, log


def test_dry_run_every_step_makes_zero_external_command_calls(tmp_path: Path) -> None:
    work, root, artifacts, pg_backend, sqlite_backend, fake_bin, log = _fixture(tmp_path)
    pg_url = "postgres://calco:calco@localhost:5432/postgres"
    fake_remote = tmp_path / "fake-remote"
    common = ["--work-dir", str(work), "--pg-url", pg_url]
    steps = [
        ["preflight"],
        ["snapshot"],
        ["restore", "--replace-scratch"],
        ["migrate"],
        ["migrate", "--target", str(work / "fresh-target.db"), "--report", str(work / "fresh-report.json")],
        [
            "parity",
            "--pg-backend",
            str(pg_backend),
            "--sqlite-backend",
            str(sqlite_backend),
        ],
        ["install"],
        ["install", "--replace"],
        ["prestage"],
        ["prestage", "--apply"],
        ["deploy"],
        ["deploy", "--apply"],
        ["abort"],
        ["verify-deploy"],
        ["smoke", "--manual-smoke-ack"],
        ["backup"],
        ["rollback"],
        [
            "all",
            "--pg-backend",
            str(pg_backend),
            "--sqlite-backend",
            str(sqlite_backend),
        ],
        [
            "rehearse",
            "--pg-backend",
            str(pg_backend),
            "--sqlite-backend",
            str(sqlite_backend),
            "--fake-remote",
            str(fake_remote),
            "--fake-remote-dump",
            str(artifacts["dump"]),
        ],
    ]
    for step in steps:
        result = run_cutover(["--dry-run", *common, *step], fake_bin=fake_bin)
        assert result.returncode == 0, (step, result.stdout, result.stderr)
        assert "Traceback" not in result.stderr
        assert read_log(log) == "", (step, read_log(log))
        assert "[dry-run]" in result.stdout
        assert "--sudo-password-file" not in result.stdout
    # The fixture state and workdir artifacts were not mutated by dry-runs.
    assert json.loads((work / "state.json").read_text())["migrate"]["clean"] is True
    assert not (work / "fresh-target.db").exists()
    assert not (work / "fresh-report.json").exists()
    assert not fake_remote.exists()
    assert not (root / "var/lib/calco/calco.db").exists()


def test_dry_run_output_redacts_passwords_and_never_invokes_ssh_sudo_or_git(tmp_path: Path) -> None:
    work, root, artifacts, pg_backend, sqlite_backend, fake_bin, log = _fixture(tmp_path)
    secret = "SuperSecretCutoverPassword123"
    pg_url = f"postgres://calco:{secret}@localhost:5432/postgres"
    result = run_cutover(
        [
            "--dry-run",
            "--work-dir",
            str(work),
            "--pg-url",
            pg_url,
            "restore",
        ],
        fake_bin=fake_bin,
    )
    assert result.returncode == 0, result.stderr
    combined = result.stdout + result.stderr
    assert secret not in combined
    assert "<redacted>" in combined
    assert read_log(log) == ""

    # Preflight/snapshot dry-runs print sudo commands without any password.
    for step in (["preflight"], ["snapshot"]):
        result = run_cutover(
            ["--dry-run", "--work-dir", str(work), "--pg-url", pg_url, *step],
            fake_bin=fake_bin,
        )
        assert result.returncode == 0, (step, result.stdout, result.stderr)
        combined = result.stdout + result.stderr
        assert secret not in combined
        if step == ["snapshot"]:
            assert "sudo -S -p ''" in result.stdout
            assert "systemctl stop calco-backend.service" in result.stdout
            assert "pg_dump -Fc -d calco" in result.stdout
        assert read_log(log) == ""

    # Dry-run deploy/prestage/abort print steps and execute no git/ssh/sudo.
    for step in (["prestage"], ["deploy"], ["abort"]):
        result = run_cutover(
            ["--dry-run", "--work-dir", str(work), *step],
            fake_bin=fake_bin,
        )
        assert result.returncode == 0, (step, result.stderr)
        if step == ["prestage"]:
            assert "just build rivendell" in result.stdout
        elif step == ["deploy"]:
            assert "nix flake update calco" in result.stdout
            assert "just apply rivendell" in result.stdout
        else:
            assert "systemctl start calco-backend.service" in result.stdout
            assert "postgres://" in result.stdout
        assert read_log(log) == ""


def test_dry_run_unhealthy_preconditions_exit_nonzero(tmp_path: Path) -> None:
    work = tmp_path / "work"
    root = make_root(tmp_path)
    artifacts = make_valid_report_and_state(work, root)
    pg_backend = make_dummy_backend(tmp_path / "bin" / "pg")
    sqlite_backend = make_dummy_backend(tmp_path / "bin" / "sqlite")
    log = tmp_path / "shim.log"
    fake_bin = make_fake_bin(tmp_path, log)
    pg_url = "postgres://calco:calco@localhost:5432/postgres"

    # Guard rejects calco as restore target / migrate source / DSN trick.
    for step in (
        ["restore", "--restore-db", "calco"],
        ["migrate", "--source-url", "postgres://calco:calco@localhost:5432/calco"],
        ["restore", "--pg-url", "postgres://calco:calco@localhost:5432/postgres?dbname=calco"],
        ["preflight", "--restore-db", "calco"],
    ):
        result = run_cutover(
            ["--dry-run", "--work-dir", str(work), "--pg-url", pg_url, *step],
            fake_bin=fake_bin,
        )
        assert result.returncode != 0, step
    assert read_log(log) == ""

    # Smoke requires credentials or explicit manual acknowledgement.
    result = run_cutover(
        ["--dry-run", "--work-dir", str(work), "smoke"],
        fake_bin=fake_bin,
    )
    assert result.returncode != 0
    assert "manual-smoke-ack" in result.stderr or "credentials" in result.stderr

    # Invalid existing migrate target without valid report/artifact.
    bad_target = tmp_path / "bad-target.db"
    bad_target.write_bytes(b"x")
    result = run_cutover(
        [
            "--dry-run",
            "--work-dir",
            str(work),
            "--pg-url",
            pg_url,
            "migrate",
            "--target",
            str(bad_target),
            "--report",
            str(tmp_path / "bad-report.json"),
        ],
        fake_bin=fake_bin,
    )
    assert result.returncode != 0
    assert "valid matching-provenance" in result.stderr
    assert read_log(log) == ""

    # Rehearse requires an explicit fake remote directory.
    result = run_cutover(
        [
            "--dry-run",
            "--work-dir",
            str(work),
            "--pg-url",
            pg_url,
            "rehearse",
            "--pg-backend",
            str(pg_backend),
            "--sqlite-backend",
            str(sqlite_backend),
        ],
        fake_bin=fake_bin,
    )
    assert result.returncode != 0
    assert "fake-remote" in result.stderr
    assert read_log(log) == ""


def test_dry_run_port_precheck_fails_loudly_when_port_bound(tmp_path: Path) -> None:
    work = tmp_path / "work"
    root = make_root(tmp_path)
    artifacts = make_valid_report_and_state(work, root)
    pg_backend = make_dummy_backend(tmp_path / "bin" / "pg")
    sqlite_backend = make_dummy_backend(tmp_path / "bin" / "sqlite")
    log = tmp_path / "shim.log"
    fake_bin = make_fake_bin(tmp_path, log)
    pg_url = "postgres://calco:calco@localhost:5432/postgres"
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.bind(("127.0.0.1", 3101))
        sock.listen(1)
        for step in (
            ["preflight"],
            ["parity", "--pg-backend", str(pg_backend), "--sqlite-backend", str(sqlite_backend)],
            [
                "rehearse",
                "--pg-backend",
                str(pg_backend),
                "--sqlite-backend",
                str(sqlite_backend),
                "--fake-remote",
                str(tmp_path / "fake-remote"),
                "--fake-remote-dump",
                str(artifacts["dump"]),
            ],
        ):
            result = run_cutover(
                ["--dry-run", "--work-dir", str(work), "--pg-url", pg_url, *step],
                fake_bin=fake_bin,
            )
            assert result.returncode != 0, step
            assert "3101" in result.stderr, (step, result.stderr)
    finally:
        sock.close()
    assert read_log(log) == ""
