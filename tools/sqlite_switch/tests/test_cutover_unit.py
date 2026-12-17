"""Phase 9 cutover unit/gate/guard/host-mode tests (no prod access)."""

from __future__ import annotations

import argparse
import copy
import json
import os
import socket
import sqlite3
import stat
import subprocess
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence

import pytest

import cutover
import cutover_parity
import parity_requests
import db_guard
import migrate as migrate_module
from cutover_testlib import (
    BASELINE_SHA384_HEX,
    DUMMY_PG_MIGRATION_CHECKSUM,
    REPO_ROOT,
    make_dummy_backend,
    make_root,
    make_valid_artifact,
    make_valid_report,
    make_valid_report_and_state,
)


class FakeRunner:
    def __init__(self, ctx: cutover.Context, handler: Callable[[list[str], dict[str, Any]], Any] | None = None):
        self.ctx = ctx
        self.handler = handler or (lambda argv, meta: None)
        self.calls: list[list[str]] = []
        self.metas: list[dict[str, Any]] = []

    def run(self, args, **kwargs):
        argv = [str(a) for a in args]
        self.calls.append(argv)
        meta = {
            "capture": kwargs.get("capture", False),
            "env_extra": kwargs.get("env_extra"),
            "stdout_path": kwargs.get("stdout_path"),
            "allow_nonzero": kwargs.get("allow_nonzero", False),
            "cwd": kwargs.get("cwd"),
            "input_text": kwargs.get("input_text"),
        }
        self.metas.append(meta)
        result = self.handler(argv, meta)
        if result is None:
            result = cutover.RunResult(0, "", "", argv)
        elif isinstance(result, cutover.RunResult):
            pass
        elif isinstance(result, tuple):
            rc, out, err = result
            result = cutover.RunResult(rc, out or "", err or "", argv)
        else:
            result = cutover.RunResult(0, str(result), "", argv)
        check = kwargs.get("check", True)
        allow_nonzero = kwargs.get("allow_nonzero", False)
        if result.returncode != 0 and check and not allow_nonzero:
            raise cutover.CutoverError(
                f"command failed ({result.returncode}): {' '.join(argv)}"
            )
        return result


def make_ctx(
    tmp_path: Path,
    *,
    work_dir: Path | None = None,
    state: dict[str, Any] | None = None,
    dry_run: bool = False,
    opts: argparse.Namespace | None = None,
    remote: Any = None,
) -> cutover.Context:
    work = work_dir or (tmp_path / "work")
    ctx = cutover.Context(
        work_dir=work,
        dry_run=dry_run,
        opts=opts or argparse.Namespace(),
        state=state if state is not None else {},
        planned=[],
    )
    ctx.runner = FakeRunner(ctx)
    ctx.remote = remote if remote is not None else cutover.SSHRemote(ctx)
    return ctx


class FakeSSH:
    """Monkeypatch target for cutover.subprocess.run used by SSHRemote."""

    def __init__(self, handler: Callable[[str, dict[str, Any]], tuple[int, bytes, bytes] | None]):
        self.handler = handler
        self.calls: list[dict[str, Any]] = []

    def __call__(self, argv, **kwargs):
        argv = [str(a) for a in argv]
        assert argv[0] == "ssh", argv
        remote = argv[-1]
        input_data = kwargs.get("input")
        if isinstance(input_data, str):
            input_bytes = input_data.encode()
        else:
            input_bytes = input_data
        info = {
            "argv": argv,
            "remote": remote,
            "input": input_bytes,
            "stdout_path": kwargs.get("stdout"),
            "sudo": remote.startswith("sudo -S -p ''"),
        }
        self.calls.append(info)
        result = self.handler(remote, info)
        if result is None:
            rc, out, err = 0, b"", b""
        else:
            rc, out, err = result
        if kwargs.get("stdout") not in (None, subprocess.PIPE, subprocess.DEVNULL):
            if out:
                kwargs["stdout"].write(out)
            out = b""
        return subprocess.CompletedProcess(argv, rc, stdout=out, stderr=err)


def install_fake_ssh(monkeypatch: pytest.MonkeyPatch, handler) -> FakeSSH:
    fake = FakeSSH(handler)
    monkeypatch.setattr(cutover.subprocess, "run", fake)
    return fake


def write_password(tmp_path: Path, secret: str = "SudoPass!123") -> Path:
    path = tmp_path / "sudo-password"
    path.write_text(secret + "\n", encoding="utf-8")
    os.chmod(path, 0o600)
    return path


def host_opts(tmp_path: Path, secret: str = "SudoPass!123", **extra: Any) -> argparse.Namespace:
    values = {
        "work_dir_opt": None,
        "pg_url": "postgres://calco:calco@localhost:5432/postgres",
        "restore_db": "calco_prod_restore",
        "replace_scratch": True,
        "remote_host": "srt-n01-rivendell",
        "remote_user": "nixypanda",
        "remote_port": 3002,
        "ssh_identity": None,
        "sudo_password_file": str(write_password(tmp_path, secret)),
        "dotfiles_dir": str(tmp_path / "dotfiles"),
    }
    values.update(extra)
    return argparse.Namespace(**values)


def _counts_lines(value: int = 0) -> bytes:
    return "".join(f"{table}|{value}\n" for table in cutover.APP_TABLES).encode()


def _migrations_json() -> bytes:
    return json.dumps(
        [
            {
                "version": 1,
                "description": "baseline",
                "success": 1,
                "checksum": DUMMY_PG_MIGRATION_CHECKSUM,
            }
        ]
    ).encode()


# ─── guards ─────────────────────────────────────────────────────────────────


def test_cutover_db_guards_allowlist_and_reject_calco_and_dsn_tricks() -> None:
    assert (
        db_guard.require_cutover_database_name(
            "calco_prod_restore", allowed=("calco_prod_restore",)
        )
        == "calco_prod_restore"
    )
    for bad in ("calco", "CALCO", "calco_validation", "calco_prod_restore/extra", "other"):
        with pytest.raises(db_guard.DbGuardError):
            db_guard.require_cutover_database_name(
                bad, allowed=("calco_prod_restore",)
            )
    with pytest.raises(db_guard.DbGuardError):
        db_guard.require_cutover_database_name("calco", allowed=("calco",))
    assert (
        db_guard.require_cutover_target_url(
            "postgres://u:p@localhost:5432/calco_prod_restore",
            allowed=("calco_prod_restore",),
        )
        == "calco_prod_restore"
    )
    for url in (
        "postgres://u:p@localhost:5432/calco",
        "postgres://u:p@localhost:5432/calco_prod_restore?dbname=calco",
        "postgres://u:p@localhost:5432/calco_prod_restore#frag",
        "postgres://u:p@localhost:5432/CALCO_PROD_RESTORE",
        "postgres://u:p@localhost:5432/calco_prod_restore/",
        "dbname=calco_prod_restore host=localhost",
        "sqlite:///calco_prod_restore",
    ):
        with pytest.raises(db_guard.DbGuardError):
            db_guard.require_cutover_target_url(
                url, allowed=("calco_prod_restore",)
            )
    with pytest.raises(db_guard.DbGuardError):
        db_guard.require_cutover_readonly_prod_url(
            "postgres://u:p@localhost:5432/calco_prod_restore"
        )
    with pytest.raises(db_guard.DbGuardError):
        db_guard.require_cutover_readonly_prod_url(
            "postgres://u:p@localhost:5432/calco?x=y"
        )
    assert (
        db_guard.require_cutover_readonly_prod_url(
            "postgres://u:p@localhost:5432/calco"
        )
        == "calco"
    )
    assert (
        db_guard.url_with_database(
            "postgres://u:p%40ss@localhost:5432/postgres", "calco_prod_restore"
        )
        == "postgres://u:p%40ss@localhost:5432/calco_prod_restore"
    )


def test_migrate_guard_accepts_restore_only_with_explicit_allowlist_and_never_calco() -> None:
    url = "postgres://calco:calco@localhost:5432/calco_prod_restore"
    assert (
        migrate_module.require_migration_source(
            url, allow_source_database="calco_prod_restore"
        )
        == "calco_prod_restore"
    )
    with pytest.raises(db_guard.DbGuardError):
        migrate_module.require_migration_source(url)
    for bad in (
        "postgres://calco:calco@localhost:5432/calco",
        "postgres://calco:calco@localhost:5432/calco?dbname=calco_prod_restore",
        "postgres://calco:calco@localhost:5432/calco_prod_restore#x",
        "dbname=calco_prod_restore",
    ):
        with pytest.raises(db_guard.DbGuardError):
            migrate_module.require_migration_source(
                bad, allow_source_database="calco_prod_restore"
            )


def test_ports_guard_rejects_3001_and_occupied_port_without_killing(tmp_path: Path) -> None:
    with pytest.raises(db_guard.DbGuardError):
        db_guard.require_validation_backend("http://127.0.0.1:3001")
    with pytest.raises(cutover_parity.ParityError):
        cutover_parity.require_port_free(3001)
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.bind(("127.0.0.1", 3102))
        sock.listen(5)
        with pytest.raises(cutover.CutoverError, match="3102"):
            cutover.require_ports_free()
        with pytest.raises(cutover_parity.ParityError, match="3102"):
            cutover_parity.require_port_free(3102)
        # The guard does not kill the existing listener.
        assert sock.fileno() != -1
    finally:
        sock.close()


def test_redaction_hides_passwords_tokens_and_cookies() -> None:
    secret_url = "postgres://calco:supersecret@localhost:5432/calco_prod_restore"
    rendered = cutover.redact_command(
        [
            "psql",
            secret_url,
            "--password",
            "hunter2",
            "-H",
            "Authorization: Bearer calco_pat_TOKEN123",
            "-H",
            "Cookie: calco_session=sessionsecret",
        ]
    )
    for leaked in ("supersecret", "hunter2", "calco_pat_TOKEN123", "sessionsecret"):
        assert leaked not in rendered
    assert "<redacted>" in rendered


# ─── report validator ───────────────────────────────────────────────────────


def test_validate_migrate_report_accepts_valid_fixture() -> None:
    assert cutover.validate_migrate_report(make_valid_report()) == []


def test_validate_migrate_report_fail_closed_on_missing_fields_and_types() -> None:
    valid = make_valid_report()

    def mutate(fn: Callable[[dict[str, Any]], None]):
        report = copy.deepcopy(valid)
        fn(report)
        assert cutover.validate_migrate_report(report), report

    for field in (
        "format_version",
        "migrated_at",
        "elapsed_seconds",
        "source_database",
        "seed_rows_cleared",
        "tables",
        "checks",
        "failures",
        "clean",
    ):
        mutate(lambda r, field=field: r.pop(field))
    for field, bad in (
        ("format_version", True),
        ("format_version", "1"),
        ("format_version", 2),
        ("migrated_at", 123),
        ("migrated_at", ""),
        ("elapsed_seconds", True),
        ("elapsed_seconds", "1"),
        ("elapsed_seconds", -1),
        ("source_database", 123),
        ("source_database", "calco"),
        ("seed_rows_cleared", []),
        ("seed_rows_cleared", {"nutrients": True}),
        ("seed_rows_cleared", {"nutrients": -1}),
        ("tables", []),
        ("checks", []),
        ("failures", {}),
        ("clean", 1),
        ("clean", False),
    ):
        mutate(lambda r, field=field, bad=bad: r.__setitem__(field, bad))
    mutate(lambda r: r.__setitem__("failures", [{"table": "products"}]))

    # Tables must be exactly the 24 application tables.
    mutate(lambda r: r["tables"].pop("products"))
    mutate(lambda r: r["tables"].__setitem__("extra_table", copy.deepcopy(r["tables"]["units"])))
    mutate(lambda r: r["tables"].__setitem__("products", []))
    for field in (
        "row_count",
        "expected_row_count",
        "checksum",
        "expected_checksum",
        "column_types",
        "raw_encoding",
        "json_canonical",
        "spot_checks",
    ):
        mutate(lambda r, field=field: r["tables"]["products"].pop(field))
    for field, bad in (
        ("row_count", True),
        ("row_count", "0"),
        ("row_count", -1),
        ("expected_row_count", 1),
        ("checksum", "ABC"),
        ("checksum", "0" * 63),
        ("expected_checksum", "1" * 64),
        ("column_types", {}),
        ("column_types", {"id": "bogus"}),
        ("column_types", []),
        ("raw_encoding", {"checked": False, "uuid": {}, "timestamp": {}}),
        ("raw_encoding", {"checked": True, "uuid": [], "timestamp": {}}),
        (
            "raw_encoding",
            {
                "checked": True,
                "uuid": {"id": {"match": False, "source_digest": "a" * 64, "sqlite_digest": "a" * 64}},
                "timestamp": {},
            },
        ),
        (
            "raw_encoding",
            {
                "checked": True,
                "uuid": {"id": {"match": True, "source_digest": "bad", "sqlite_digest": "bad"}},
                "timestamp": {},
            },
        ),
        ("json_canonical", False),
        ("json_canonical", 1),
        ("spot_checks", []),
    ):
        mutate(lambda r, field=field, bad=bad: r["tables"]["products"].__setitem__(field, bad))

    # Required checks and their fail-closed details.
    for check in (
        "integrity_check",
        "foreign_key_check",
        "raw_encoding",
        "schema",
        "sqlx_migrations",
        "manifest",
        "seed_validation",
        "source_snapshot",
    ):
        mutate(lambda r, check=check: r["checks"].pop(check))
        mutate(lambda r, check=check: r["checks"].__setitem__(check, []))
    for check, field, bad in (
        ("integrity_check", "ok", False),
        ("integrity_check", "result", "corrupt"),
        ("foreign_key_check", "ok", False),
        ("foreign_key_check", "violations", ["row"]),
        ("raw_encoding", "checked", False),
        ("raw_encoding", "ok", False),
        ("raw_encoding", "columns_checked", 0),
        ("raw_encoding", "columns_checked", True),
        ("schema", "ok", False),
        ("schema", "mismatches", ["x"]),
        ("schema", "baseline_objects", 0),
        ("sqlx_migrations", "valid", False),
        ("sqlx_migrations", "version", 2),
        ("sqlx_migrations", "description", "other"),
        ("sqlx_migrations", "success", 0),
        ("sqlx_migrations", "checksum_length", 47),
        ("sqlx_migrations", "checksum_sha384", "a" * 95),
        ("sqlx_migrations", "expected_checksum_sha384", "b" * 96),
        ("manifest", "checked", "no"),
        ("manifest", "valid", False),
        ("seed_validation", "ok", False),
        ("seed_validation", "missing_baseline_nutrients", ["X"]),
        ("seed_validation", "missing_baseline_units", ["x"]),
        ("seed_validation", "extra_source_nutrients", ["X"]),
        ("seed_validation", "extra_source_units", ["x"]),
        ("seed_validation", "required_nutrients", {}),
        ("seed_validation", "required_units", {}),
        ("seed_validation", "source_nutrients_count", True),
        ("seed_validation", "source_units_count", -1),
        ("source_snapshot", "exported", False),
        ("source_snapshot", "mode", ""),
        ("source_snapshot", "isolation", 123),
        ("source_snapshot", "used_for_schema", False),
        ("source_snapshot", "used_for_copy", False),
        ("source_snapshot", "used_for_oracle", False),
        ("source_snapshot", "used_for_raw_digests", False),
        ("source_snapshot", "used_for_seed_codes", False),
    ):
        mutate(lambda r, check=check, field=field, bad=bad: r["checks"][check].__setitem__(field, bad))


# ─── parity gates ───────────────────────────────────────────────────────────


def _write_snapshot_dir(path: Path, value: Any, *, raw: str | None = None) -> None:
    path.mkdir(parents=True, exist_ok=True)
    if raw is not None:
        (path / "index.json").write_text(raw, encoding="utf-8")
    else:
        (path / "index.json").write_text(
            json.dumps({"format_version": 1, "requests": value}, indent=2, sort_keys=True)
            + "\n",
            encoding="utf-8",
        )
    (path / "one.json").write_text(
        json.dumps({"body": value, "status": 200}, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )


def test_parity_gates_fail_closed_on_diff_and_nondeterminism(tmp_path: Path) -> None:
    pg = tmp_path / "pg"
    s1 = tmp_path / "s1"
    s2 = tmp_path / "s2"
    for path in (pg, s1, s2):
        _write_snapshot_dir(path, {"items": [1, 2], "name": "ok"})
    diff_path = tmp_path / "diff.txt"
    cutover_parity.enforce_parity_gates(pg, s1, s2, diff_path)
    assert diff_path.read_text() == ""

    # PG/SQLite domain diff -> fail closed and record diff.
    _write_snapshot_dir(pg, {"items": [1, 2], "name": "DIFFERENT"})
    with pytest.raises(cutover_parity.ParityError, match="diff"):
        cutover_parity.enforce_parity_gates(pg, s1, s2, diff_path)
    assert diff_path.read_text().strip() != ""
    _write_snapshot_dir(pg, {"items": [1, 2], "name": "ok"})

    # Byte-level difference with semantically equal JSON -> non-deterministic.
    raw_pretty = (s2 / "one.json").read_text(encoding="utf-8")
    (s2 / "one.json").write_text(raw_pretty.replace("  ", "    ", 1), encoding="utf-8")
    with pytest.raises(cutover_parity.ParityError, match="deterministic|byte-identical"):
        cutover_parity.enforce_parity_gates(pg, s1, s2, diff_path)

    # Missing request file -> fail closed.
    _write_snapshot_dir(s2, {"items": [1, 2], "name": "ok"})
    (s2 / "one.json").unlink()
    with pytest.raises(cutover_parity.ParityError):
        cutover_parity.enforce_parity_gates(pg, s1, s2, diff_path)


def test_parity_cleanup_errors_fail_closed(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    runner = FakeRunner(None)  # type: ignore[arg-type]

    def psql_scalar(runner, url, sql, *, readonly=True):
        if "SELECT 1 FROM pg_database" in sql:
            # First call (setup) reports no scratch DB; cleanup call fails.
            psql_scalar.calls += 1
            if psql_scalar.calls == 1:
                return ""
            raise RuntimeError("cleanup psql failed")
        if "pg_stat_activity" in sql:
            return "0"
        return ""

    psql_scalar.calls = 0  # type: ignore[attr-defined]
    monkeypatch.setattr(cutover_parity, "psql_scalar", psql_scalar)
    monkeypatch.setattr(
        cutover_parity,
        "load_seed_identities",
        lambda runner, url: (_ for _ in ()).throw(cutover_parity.ParityError("boom")),
    )
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    with pytest.raises(cutover_parity.ParityError, match="cleanup failed"):
        cutover_parity.run_parity(
            runner=runner,
            pg_maintenance_url="postgres://calco:calco@localhost:5432/postgres",
            restore_db="calco_prod_restore",
            pg_url="postgres://calco:calco@localhost:5432/calco_prod_restore",
            work_dir=work,
            pg_backend=make_dummy_backend(tmp_path / "pg"),
            sqlite_backend=make_dummy_backend(tmp_path / "sqlite"),
            sqlite_migrations_dir=REPO_ROOT / "backend" / "migrations" / "sqlite",
            python="python3",
            migrate_script=REPO_ROOT / "tools" / "sqlite_switch" / "migrate.py",
        )


def test_parity_request_list_is_data_derived_deterministic_and_read_only(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    user_id = "11111111-1111-4111-8111-111111111111"
    profile_id = "22222222-2222-4222-8222-222222222222"
    admin_id = "33333333-3333-4333-8333-333333333333"
    product_a = "44444444-4444-4444-8444-444444444444"
    product_b = "55555555-5555-4555-8555-555555555555"
    product_deleted = "66666666-6666-4666-8666-666666666666"
    log_id = "77777777-7777-4777-8777-777777777777"
    meal_id = "88888888-8888-4888-8888-888888888888"
    import_id = "99999999-9999-4999-8999-999999999999"
    fixtures = {
        "user": {"identity_id": user_id, "profile_id": profile_id, "username": "u"},
        "admin": {"identity_id": admin_id, "username": "a"},
    }
    data = {
        "users": [
            {
                "identity_id": user_id,
                "username": "u",
                "role": "user",
                "status": "active",
                "session_security_stamp": "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
                "profile_id": profile_id,
                "display_name": "U",
            }
        ],
        "admins": [{"identity_id": admin_id, "username": "a", "role": "admin", "status": "active"}],
        "logs": [
            {
                "id": log_id,
                "user_id": profile_id,
                "log_date": "2026-03-08",
                "meal_slot": "breakfast",
                "item_product_id": product_a,
                "item_meal_id": None,
                "item_name": "Apple Juice",
                "name": "Apple Juice",
                "quantity": "1",
                "unit": "serving",
                "device_timezone": "America/Los_Angeles",
                "has_notes": False,
            }
        ],
        "products": [
            {
                "id": product_a,
                "source": "GLOBAL",
                "source_id": "g1",
                "barcode": "00001101",
                "name": "Apple Juice",
                "brand": "Brand",
                "user_id": None,
                "deleted_at": None,
                "created_at": "2026-01-01T00:00:00Z",
            },
            {
                "id": product_b,
                "source": "USER",
                "source_id": None,
                "barcode": None,
                "name": "Custom Chickpea",
                "brand": None,
                "user_id": profile_id,
                "deleted_at": None,
                "created_at": "2026-01-02T00:00:00Z",
            },
            {
                "id": product_deleted,
                "source": "USER",
                "source_id": None,
                "barcode": None,
                "name": "Deleted Custom",
                "brand": None,
                "user_id": profile_id,
                "deleted_at": "2026-01-03T00:00:00Z",
                "created_at": "2026-01-02T00:00:00Z",
            },
        ],
        "product_categories": [{"product_id": product_a, "category": "fruit"}],
        "category_counts": [{"category": "fruit", "count": 1}],
        "nutrients": [{"code": "ENERGY_KCAL", "name": "Energy", "unit": "kcal", "category": "energy"}],
        "units": [{"code": "g"}],
        "meals": [
            {
                "id": meal_id,
                "user_id": profile_id,
                "name": "Meal",
                "total_quantity_amount": "1",
                "total_quantity_unit": "serving",
            }
        ],
        "meal_components": [{"meal_id": meal_id, "product_id": product_a}],
        "imports": [{"id": import_id, "source": "x", "status": "done"}],
        "diary_prefs": [{"user_id": profile_id, "meal_slot": "breakfast"}],
    }

    def fake_psql_json(runner, url, sql):
        lowered = sql.lower()
        if "from identities i" in lowered and "join user_profiles" in lowered:
            return data["users"]
        if "from identities where role = 'admin'" in lowered:
            return data["admins"]
        if "from food_logs" in lowered:
            return data["logs"]
        if "from products order by id" in lowered:
            return data["products"]
        if "from product_categories order by" in lowered:
            return data["product_categories"]
        if "group by pc.category" in lowered:
            return data["category_counts"]
        if "from nutrients" in lowered:
            return data["nutrients"]
        if "from units" in lowered:
            return data["units"]
        if "from meals m" in lowered:
            return data["meals"]
        if "from meal_components" in lowered:
            return data["meal_components"]
        if "from imports" in lowered:
            return data["imports"]
        if "from diary_preference_meal_slots" in lowered:
            return data["diary_prefs"]
        raise AssertionError(sql)

    monkeypatch.setattr(parity_requests, "psql_json", fake_psql_json)
    requests = parity_requests.build_request_list(None, "postgres://unused", fixtures)
    requests2 = parity_requests.build_request_list(None, "postgres://unused", fixtures)
    assert requests == requests2
    ids = [entry["id"] for entry in requests]
    assert len(ids) == len(set(ids))
    assert all(entry["method"] in ("GET", "POST") for entry in requests)
    paths = " ".join(entry["path"] for entry in requests)
    for expected in (
        "/api/logs",
        "/api/nutrition/details",
        "/api/logs/summary",
        "/api/logs/recent-items",
        "/api/logs/latest-slots",
        "/api/logs/last-used",
        "/api/goal",
        "/api/meals",
        "/api/foods/search",
        "/api/foods/barcode/",
        "/api/foods/categories",
        "/api/nutrients",
        "/api/units",
        "/api/imports/",
        "/api/admin/users",
        "/api/mcp",
    ):
        assert expected in paths, expected
    assert "/api/ai/" not in paths
    for entry in requests:
        if entry["method"] == "POST":
            assert entry["path"] in ("/api/logs/last-used", "/api/mcp")
    assert any(entry.get("mcp_kind") == "tools/call" for entry in requests)
    assert any(entry["auth"] == "admin_session" for entry in requests)
    assert any(entry["auth"] == "api_key" for entry in requests)
    assert {entry["expected_status"] for entry in requests} <= {200, 404}
    assert any(entry["expected_status"] == 404 for entry in requests)
    categories = {entry["category"] for entry in requests}
    for category in (
        "diary",
        "nutrition_details",
        "history",
        "goals",
        "meals",
        "custom_foods",
        "product_details",
        "search",
        "nutrients",
        "diary_preferences",
        "mcp",
        "imports",
        "admin",
    ):
        assert category in categories, category

    # Fixture identity mismatch fails closed.
    bad_fixtures = copy.deepcopy(fixtures)
    bad_fixtures["user"]["identity_id"] = "ffffffff-ffff-4fff-8fff-ffffffffffff"
    with pytest.raises(parity_requests.ParityRequestError):
        parity_requests.build_request_list(None, "postgres://unused", bad_fixtures)


# ─── host-mode SSH/sudo runner tests ────────────────────────────────────────


def test_preflight_host_mode_uses_sudo_stdin_and_never_leaks_password(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    secret = "VerySecretSudoPassword!42"
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    monkeypatch.setattr(cutover, "require_tools", lambda names: None)
    monkeypatch.setattr(cutover, "require_ports_free", lambda: None)
    opts = host_opts(tmp_path, secret=secret)

    def remote_handler(remote: str, info: dict[str, Any]):
        if "is-active calco-backend.service" in remote:
            return 0, b"active\n", b""
        if "/api/health" in remote:
            return 0, b"ok\n", b""
        if remote == "sudo -S -p '' true":
            return 0, b"", b""
        if "calcoEnv" in remote:
            return 0, b"CORS_ALLOWED_ORIGINS\nSESSION_COOKIE_NAME\nSESSION_COOKIE_SECURE\nSESSION_TTL_SECONDS\n", b""
        if "psql" in remote and "imports" in remote:
            return 0, b"0\n", b""
        raise AssertionError(f"unexpected remote command: {remote}")

    fake_ssh = install_fake_ssh(monkeypatch, remote_handler)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    ctx.remote = cutover.SSHRemote(ctx)

    def local_handler(argv: list[str], meta: dict[str, Any]):
        if argv[:2] == ["docker", "inspect"]:
            return 0, "true\n", ""
        if argv[0] == "psql":
            sql = argv[-1]
            if "pg_database" in sql:
                return 0, "", ""
            return 0, "1\n", ""
        raise AssertionError(f"unexpected local command: {argv}")

    ctx.runner = FakeRunner(ctx, local_handler)
    assert cutover.cmd_preflight(ctx, opts) == 0

    sudo_calls = [call for call in fake_ssh.calls if call["sudo"]]
    assert sudo_calls, "expected sudo remote calls"
    assert all(call["remote"].startswith("sudo -S -p '' ") for call in sudo_calls)
    assert all(call["input"] == (secret + "\n").encode() for call in sudo_calls)
    for call in fake_ssh.calls:
        assert secret not in " ".join(call["argv"])
    output = capsys.readouterr()
    assert secret not in output.out and secret not in output.err
    # env names check is read-only names only and imports query is read-only.
    assert any("calcoEnv" in call["remote"] for call in sudo_calls)
    assert any("default_transaction_read_only=on" in call["remote"] for call in sudo_calls)


def test_preflight_host_mode_rejects_database_url_in_env_and_active_imports(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    monkeypatch.setattr(cutover, "require_tools", lambda names: None)
    monkeypatch.setattr(cutover, "require_ports_free", lambda: None)
    opts = host_opts(tmp_path)

    def make_remote(env_names: bytes, imports: bytes):
        def handler(remote: str, info: dict[str, Any]):
            if "is-active calco-backend.service" in remote:
                return 0, b"active\n", b""
            if "/api/health" in remote:
                return 0, b"ok\n", b""
            if remote == "sudo -S -p '' true":
                return 0, b"", b""
            if "calcoEnv" in remote:
                return 0, env_names, b""
            if "psql" in remote and "imports" in remote:
                return 0, imports, b""
            raise AssertionError(remote)

        return handler

    def local_handler(argv: list[str], meta: dict[str, Any]):
        if argv[:2] == ["docker", "inspect"]:
            return 0, "true\n", ""
        if argv[0] == "psql":
            return 0, "" if "pg_database" in argv[-1] else "1\n", ""
        raise AssertionError(argv)

    install_fake_ssh(monkeypatch, make_remote(b"DATABASE_URL\nSESSION_COOKIE_NAME\n", b"0\n"))
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    ctx.runner = FakeRunner(ctx, local_handler)
    with pytest.raises(cutover.CutoverError, match="DATABASE_URL"):
        cutover.cmd_preflight(ctx, opts)

    install_fake_ssh(monkeypatch, make_remote(b"SESSION_COOKIE_NAME\n", b"3\n"))
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    ctx.runner = FakeRunner(ctx, local_handler)
    with pytest.raises(cutover.CutoverError, match="active imports"):
        cutover.cmd_preflight(ctx, opts)


def test_snapshot_host_mode_order_imports_stop_dump_sudo_and_invalidation(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    secret = "SnapshotSudoPass!9"
    work = tmp_path / "work"
    root = make_root(tmp_path)
    make_valid_report_and_state(work, root)  # stale downstream artifacts
    state = cutover.load_state(work)
    opts = host_opts(tmp_path, secret=secret)
    active = {"value": True}

    def remote_handler(remote: str, info: dict[str, Any]):
        if "psql" in remote and "_sqlx_migrations" in remote:
            return 0, _migrations_json(), b""
        if "psql" in remote and "UNION ALL" in remote:
            return 0, _counts_lines(0), b""
        if "psql" in remote and "imports" in remote:
            return 0, b"0\n", b""
        if "systemctl stop calco-backend.service" in remote:
            active["value"] = False
            return 0, b"", b""
        if "systemctl is-active calco-backend.service" in remote:
            return (0, b"active\n", b"") if active["value"] else (3, b"inactive\n", b"")
        if "pg_dump -Fc -d calco" in remote:
            assert not active["value"], "pg_dump must run after stop"
            return 0, b"PGDMP-SNAPSHOT-BYTES", b""
        raise AssertionError(f"unexpected remote command: {remote}")

    fake_ssh = install_fake_ssh(monkeypatch, remote_handler)
    ctx = make_ctx(tmp_path, work_dir=work, state=state, opts=opts)
    ctx.remote = cutover.SSHRemote(ctx)
    assert cutover.cmd_snapshot(ctx, opts) == 0

    commands = [call["remote"] for call in fake_ssh.calls]
    imports_idx = next(i for i, c in enumerate(commands) if "imports" in c and "psql" in c)
    stop_idx = next(i for i, c in enumerate(commands) if "systemctl stop calco-backend.service" in c)
    dump_idx = next(i for i, c in enumerate(commands) if "pg_dump -Fc -d calco" in c)
    assert imports_idx < stop_idx < dump_idx
    for call in fake_ssh.calls:
        if any(
            needle in call["remote"]
            for needle in ("systemctl stop", "pg_dump -Fc", "psql")
        ):
            assert call["remote"].startswith("sudo -S -p '' "), call["remote"]
            assert call["input"] == (secret + "\n").encode()
        assert secret not in " ".join(call["argv"])

    # Stale downstream artifacts/state invalidated on re-snapshot.
    assert not (work / "pristine" / "calco.db").exists()
    assert not (work / "reports" / "migrate-report.json").exists()
    assert not (work / "reports" / "migrate-artifact.json").exists()
    assert not (work / "parity" / "parity-report.json").exists()
    for key in ("restore", "migrate", "parity", "install", "backup", "rollback"):
        assert key not in ctx.state
    snap = ctx.state["snapshot"]
    dump = Path(snap["dump"])
    assert dump.is_file()
    assert stat.S_IMODE(dump.stat().st_mode) == 0o600
    assert cutover.sha256_file(dump) == snap["sha256"]
    assert set(snap["baseline"]["counts"]) == set(cutover.APP_TABLES)
    assert snap["baseline"]["migrations"][0]["version"] == 1
    baseline_path = Path(snap["baseline_file"])
    assert baseline_path.is_file()
    assert stat.S_IMODE(baseline_path.stat().st_mode) == 0o600
    output = capsys.readouterr()
    assert secret not in output.out and secret not in output.err
    assert secret not in (work / "state.json").read_text()


def test_snapshot_refuses_active_imports_before_stopping(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    opts = host_opts(tmp_path)

    def remote_handler(remote: str, info: dict[str, Any]):
        if "psql" in remote and "imports" in remote:
            return 0, b"2\n", b""
        raise AssertionError(f"must not stop/dump with active imports: {remote}")

    install_fake_ssh(monkeypatch, remote_handler)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    with pytest.raises(cutover.CutoverError, match="active imports"):
        cutover.cmd_snapshot(ctx, opts)
    assert "snapshot" not in ctx.state


def test_ssh_remote_sanitizes_password_from_errors(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    secret = "LeakySudoPass!7"
    opts = host_opts(tmp_path, secret=secret)
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    remote = cutover.SSHRemote(ctx)

    def remote_handler(remote_cmd: str, info: dict[str, Any]):
        return 1, f"out {secret}".encode(), f"err {secret}".encode()

    fake = install_fake_ssh(monkeypatch, remote_handler)
    with pytest.raises(cutover.CutoverError) as excinfo:
        remote.run(["true"], sudo=True)
    assert secret not in str(excinfo.value)
    assert "<redacted>" in str(excinfo.value)
    assert fake.calls[0]["input"] == (secret + "\n").encode()
    assert secret not in " ".join(fake.calls[0]["argv"])


def test_install_host_mode_refuses_existing_without_replace_and_cleans_temp(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    secret = "InstallSudoPass!3"
    work = tmp_path / "work"
    root = make_root(tmp_path)
    artifacts = make_valid_report_and_state(work, root)
    opts = host_opts(tmp_path, secret=secret)
    artifact = artifacts["artifact"]
    expected_sha = cutover.sha256_file(artifact)

    def remote_handler(remote: str, info: dict[str, Any]):
        if remote.startswith("mktemp -d /tmp/calco-cutover-"):
            return 0, b"/tmp/calco-cutover-test123\n", b""
        if remote.startswith("sudo -S -p '' sh -c") and "test -e /var/lib/calco/calco.db" in remote:
            if "-wal" in remote or "-shm" in remote or "-journal" in remote:
                return 0, b"no\n", b""
            return 0, b"yes\n", b""
        if remote.startswith("sudo -S -p '' sha256sum /var/lib/calco/calco.db"):
            return 0, ("f" * 64 + "  /var/lib/calco/calco.db\n").encode(), b""
        if remote.startswith("rm -rf /tmp/calco-cutover-test123"):
            return 0, b"", b""
        raise AssertionError(f"unexpected remote command before refusal: {remote}")

    fake_ssh = install_fake_ssh(monkeypatch, remote_handler)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    remote = cutover.SSHRemote(ctx)
    scp_calls: list[list[str]] = []
    ctx.runner = FakeRunner(ctx, lambda argv, meta: (scp_calls.append(argv) or None) if argv[0] == "scp" else (_ for _ in ()).throw(AssertionError(argv)))
    with pytest.raises(cutover.CutoverError, match="replace"):
        remote.install_artifact(artifact, expected_sha, replace=False)
    assert scp_calls and scp_calls[0][0] == "scp"
    assert str(artifact) in scp_calls[0]
    assert scp_calls[0][-1].endswith(":/tmp/calco-cutover-test123/calco.db")
    assert any("rm -rf /tmp/calco-cutover-test123" in call["remote"] for call in fake_ssh.calls)
    # No install mutation happened.
    assert not any("install -d" in call["remote"] or "install -o" in call["remote"] for call in fake_ssh.calls)
    # Every remote sudo call used stdin password and never argv.
    for call in fake_ssh.calls:
        if call["sudo"]:
            assert call["input"] == (secret + "\n").encode()
        assert secret not in " ".join(call["argv"])


def test_install_host_mode_success_replace_backup_and_verification(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    secret = "InstallSudoPass!4"
    work = tmp_path / "work"
    root = make_root(tmp_path)
    artifacts = make_valid_report_and_state(work, root)
    opts = host_opts(tmp_path, secret=secret)
    artifact = artifacts["artifact"]
    expected_sha = cutover.sha256_file(artifact)
    installed = {"done": False}

    def remote_handler(remote: str, info: dict[str, Any]):
        if remote.startswith("mktemp -d /tmp/calco-cutover-"):
            return 0, b"/tmp/calco-cutover-replace\n", b""
        if remote.startswith("sudo -S -p '' sh -c") and "test -e /var/lib/calco/calco.db" in remote:
            if installed["done"]:
                return 0, b"no\n", b""
            if "-wal" in remote:
                return 0, b"yes\n", b""
            if "-shm" in remote or "-journal" in remote:
                return 0, b"no\n", b""
            return 0, b"yes\n", b""
        if remote.startswith("sudo -S -p '' sha256sum /var/lib/calco/calco.db"):
            if installed["done"]:
                return 0, (expected_sha + "  /var/lib/calco/calco.db\n").encode(), b""
            return 0, ("f" * 64 + "  /var/lib/calco/calco.db\n").encode(), b""
        if remote.startswith("sudo -S -p '' sh -c"):
            if "pre-install-" in remote:
                return 0, b"", b""
            return 0, b"", b""
        if "install -d -m 0750 -o calco -g calco /var/lib/calco" in remote:
            return 0, b"", b""
        if remote.startswith("sudo -S -p '' rm -f /var/lib/calco/calco.db-wal"):
            return 0, b"", b""
        if remote.startswith("sudo -S -p '' install -o calco -g calco -m 0600 /tmp/calco-cutover-replace/calco.db /var/lib/calco/calco.db"):
            installed["done"] = True
            return 0, b"", b""
        if remote.startswith("sudo -S -p '' stat -c") and "/var/lib/calco/calco.db" in remote:
            return 0, b"600 calco calco\n", b""
        if remote.startswith("rm -rf /tmp/calco-cutover-replace"):
            return 0, b"", b""
        raise AssertionError(f"unexpected remote command: {remote}")

    fake_ssh = install_fake_ssh(monkeypatch, remote_handler)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    remote = cutover.SSHRemote(ctx)
    scp_calls: list[list[str]] = []
    ctx.runner = FakeRunner(
        ctx,
        lambda argv, meta: (scp_calls.append(argv) or None)
        if argv[0] == "scp"
        else (_ for _ in ()).throw(AssertionError(argv)),
    )
    result = remote.install_artifact(artifact, expected_sha, replace=True)
    assert result["noop"] is False
    assert result["sha256"] == expected_sha
    assert result["backup"] and result["backup"].startswith("/var/backup/calco/pre-install-")
    assert result["backup"].endswith(".db")
    commands = [call["remote"] for call in fake_ssh.calls]
    assert any("pre-install-" in c and "install -d -m 0750" in c for c in commands)
    assert any("install -o calco -g calco -m 0600" in c for c in commands)
    assert any("sha256sum /var/lib/calco/calco.db" in c for c in commands)
    assert any("rm -rf /tmp/calco-cutover-replace" in c for c in commands)
    # Every mutation (install/rm/backup) is sudo -S with stdin password.
    for call in fake_ssh.calls:
        if call["sudo"]:
            assert call["input"] == (secret + "\n").encode()
            assert secret not in " ".join(call["argv"])
    for mutation in (
        "install -d -m 0750 -o calco -g calco /var/lib/calco",
        "rm -f /var/lib/calco/calco.db-wal",
        "install -o calco -g calco -m 0600 /tmp/calco-cutover-replace/calco.db",
        "pre-install-",
    ):
        matching = [c for c in commands if mutation in c]
        assert matching, mutation
        assert all(c.startswith("sudo -S -p '' ") for c in matching), mutation


def test_verify_deploy_host_mode_checks_effective_url_and_units(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    opts = host_opts(tmp_path)
    url = {"value": "sqlite:///var/lib/calco/calco.db"}

    def remote_handler(remote: str, info: dict[str, Any]):
        if "/api/health" in remote:
            return 0, b"ok\n", b""
        if "/api/version" in remote:
            return 0, b"0.1.0\n", b""
        if "/proc/" in remote and "DATABASE_URL" in remote:
            return 0, f"DATABASE_URL={url['value']}\n".encode(), b""
        if "systemctl cat calco-migrate.service" in remote:
            return 0, b"ExecStart=sqlx migrate run --source /nix/store/x/share/calco/migrations/sqlite\n", b""
        if "is-active calco-backup.timer" in remote:
            return 0, b"active\n", b""
        if "systemctl show postgresql.service" in remote:
            return 0, b"loaded\n", b""
        if remote == "sudo -S -p '' test -d /var/lib/postgresql":
            return 0, b"", b""
        raise AssertionError(remote)

    install_fake_ssh(monkeypatch, remote_handler)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    assert cutover.cmd_verify_deploy(ctx, opts) == 0
    url["value"] = "postgres://calco@localhost/calco?host=/run/postgresql"
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    with pytest.raises(cutover.CutoverError, match="DATABASE_URL"):
        cutover.cmd_verify_deploy(ctx, opts)


def test_backup_host_mode_resolves_store_paths_starts_service_and_verifies(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    secret = "BackupSudoPass!5"
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    opts = host_opts(tmp_path, secret=secret)
    artifacts = {"list": ["calco-20261216-020000.db.zst\n"], "started": 0}

    def remote_handler(remote: str, info: dict[str, Any]):
        if remote.startswith("sudo -S -p '' ls -1 /var/backup/calco"):
            return 0, "".join(artifacts["list"]).encode(), b""
        if remote.startswith("sudo -S -p '' systemctl start calco-sqlite-backup.service"):
            artifacts["started"] += 1
            artifacts["list"] = [
                "calco-20261216-020000.db.zst\n",
                "calco-20261217-020000.db.zst\n",
            ]
            return 0, b"", b""
        if remote == "systemctl is-enabled calco-backup.timer":
            return 0, b"enabled\n", b""
        if remote == "systemctl is-active calco-backup.timer":
            return 0, b"active\n", b""
        if remote.startswith("sudo -S -p '' stat -c") and "/var/backup/calco/" in remote:
            return 0, b"600 calco calco\n", b""
        if "systemctl cat calco-backup.service" in remote:
            return 0, b'Environment="PATH=/nix/store/aaa-sqlite-3.53.3-bin/bin:/nix/store/bbb-zstd-1.5.7-bin/bin"\nExecStart=/nix/store/ccc-unit-script-calco-backup-start/bin/calco-backup-start\n', b""
        if "systemctl show calco-backup.service -p ExecStart" in remote:
            return 0, b"/nix/store/ccc-unit-script-calco-backup-start/bin/calco-backup-start\n", b""
        if remote.startswith("cat /nix/store/ccc-unit-script-calco-backup-start/bin/calco-backup-start"):
            return 0, b"#!/bin/sh\n", b""
        if "umask 077" in remote and "zstd" in remote:
            return 0, b"", b""
        if "/nix/store/aaa-sqlite-3.53.3-bin/bin/sqlite3" in remote and "PRAGMA integrity_check" in remote:
            return 0, b"ok\n", b""
        if "/nix/store/aaa-sqlite-3.53.3-bin/bin/sqlite3" in remote and "PRAGMA foreign_key_check" in remote:
            return 0, b"", b""
        if "/nix/store/aaa-sqlite-3.53.3-bin/bin/sqlite3" in remote and "UNION ALL" in remote:
            return 0, _counts_lines(0), b""
        if "/nix/store/aaa-sqlite-3.53.3-bin/bin/sqlite3" in remote and "_sqlx_migrations" in remote:
            return 0, f"1|baseline|1|48|{BASELINE_SHA384_HEX}\n".encode(), b""
        if "/nix/store/aaa-sqlite-3.53.3-bin/bin/sqlite3" in remote and "-readonly" in remote:
            return 0, _counts_lines(0), b""
        if remote.startswith("sudo -S -p '' rm -f /tmp/calco-verify-"):
            return 0, b"", b""
        raise AssertionError(f"unexpected remote command: {remote}")

    fake_ssh = install_fake_ssh(monkeypatch, remote_handler)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    assert cutover.cmd_backup(ctx, opts) == 0
    assert artifacts["started"] == 1
    assert ctx.state["backup"]["artifact"].endswith("calco-20261217-020000.db.zst")
    commands = [call["remote"] for call in fake_ssh.calls]
    assert any("systemctl start calco-sqlite-backup.service" in c and c.startswith("sudo -S -p '' ") for c in commands)
    assert any("/nix/store/aaa-sqlite-3.53.3-bin/bin/sqlite3" in c for c in commands)
    for call in fake_ssh.calls:
        if call["sudo"]:
            assert call["input"] == (secret + "\n").encode()
            assert secret not in " ".join(call["argv"])


def test_rollback_host_mode_stops_backs_up_compares_and_prints_steps(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    secret = "RollbackSudoPass!6"
    work = tmp_path / "work"
    root = make_root(tmp_path)
    make_valid_report_and_state(work, root)
    state = cutover.load_state(work)
    baseline = state["snapshot"]["baseline"]
    opts = host_opts(tmp_path, secret=secret)
    active = {"value": True}

    def remote_handler(remote: str, info: dict[str, Any]):
        if "/proc/" in remote and "DATABASE_URL" in remote:
            return 0, b"DATABASE_URL=sqlite:///var/lib/calco/calco.db\n", b""
        if "systemctl stop calco-backend.service" in remote:
            active["value"] = False
            return 0, b"", b""
        if "systemctl is-active calco-backend.service" in remote:
            return (0, b"active\n", b"") if active["value"] else (3, b"inactive\n", b"")
        if remote == "sudo -S -p '' systemctl stop calco-backup.timer":
            return 0, b"", b""
        if "rollback-" in remote and "sh -c" in remote:
            return 0, b"", b""
        if "psql" in remote and "_sqlx_migrations" in remote:
            return 0, json.dumps(baseline["migrations"]).encode(), b""
        if "psql" in remote and "UNION ALL" in remote:
            return 0, _counts_lines(0), b""
        raise AssertionError(f"unexpected remote command: {remote}")

    fake_ssh = install_fake_ssh(monkeypatch, remote_handler)
    ctx = make_ctx(tmp_path, work_dir=work, state=state, opts=opts)
    assert cutover.cmd_rollback(ctx, opts) == 0
    commands = [call["remote"] for call in fake_ssh.calls]
    assert any("systemctl stop calco-backend.service" in c for c in commands)
    assert any("systemctl stop calco-backup.timer" in c and c.startswith("sudo -S -p '' ") for c in commands)
    assert any("/var/backup/calco/rollback-" in c for c in commands)
    assert ctx.state["rollback"]["backup"].startswith("/var/backup/calco/rollback-")
    assert ctx.state["rollback"]["baseline_verified"] is True
    out = capsys.readouterr().out
    assert "just apply rivendell" in out
    assert "http://127.0.0.1:3002/api/health" in out
    for call in fake_ssh.calls:
        if call["sudo"]:
            assert call["input"] == (secret + "\n").encode()
            assert secret not in " ".join(call["argv"])


def test_rollback_host_mode_already_postgres_noop(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work = tmp_path / "work"
    root = make_root(tmp_path)
    make_valid_report_and_state(work, root)
    state = cutover.load_state(work)
    baseline = state["snapshot"]["baseline"]
    opts = host_opts(tmp_path)

    def remote_handler(remote: str, info: dict[str, Any]):
        if "/proc/" in remote and "DATABASE_URL" in remote:
            return 0, b"DATABASE_URL=postgres://calco@localhost/calco?host=/run/postgresql\n", b""
        if "/api/health" in remote:
            return 0, b"ok\n", b""
        if "psql" in remote and "_sqlx_migrations" in remote:
            return 0, json.dumps(baseline["migrations"]).encode(), b""
        if "psql" in remote and "UNION ALL" in remote:
            return 0, _counts_lines(0), b""
        raise AssertionError(f"unexpected remote command: {remote}")

    install_fake_ssh(monkeypatch, remote_handler)
    ctx = make_ctx(tmp_path, work_dir=work, state=state, opts=opts)
    assert cutover.cmd_rollback(ctx, opts) == 0
    assert "rollback" not in ctx.state


def test_rollback_baseline_mismatch_fails_closed(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work = tmp_path / "work"
    root = make_root(tmp_path)
    make_valid_report_and_state(work, root)
    state = cutover.load_state(work)
    opts = host_opts(tmp_path)

    def remote_handler(remote: str, info: dict[str, Any]):
        if "/proc/" in remote and "DATABASE_URL" in remote:
            return 0, b"DATABASE_URL=sqlite:///var/lib/calco/calco.db\n", b""
        if "systemctl stop" in remote:
            return 0, b"", b""
        if "is-active calco-backend.service" in remote:
            return 3, b"inactive\n", b""
        if remote == "sudo -S -p '' systemctl stop calco-backup.timer":
            return 0, b"", b""
        if "rollback-" in remote:
            return 0, b"", b""
        if "psql" in remote and "_sqlx_migrations" in remote:
            return 0, json.dumps(state["snapshot"]["baseline"]["migrations"]).encode(), b""
        if "psql" in remote and "UNION ALL" in remote:
            return 0, _counts_lines(5), b""
        raise AssertionError(remote)

    install_fake_ssh(monkeypatch, remote_handler)
    ctx = make_ctx(tmp_path, work_dir=work, state=state, opts=opts)
    with pytest.raises(cutover.CutoverError, match="counts changed"):
        cutover.cmd_rollback(ctx, opts)
    assert "rollback" not in ctx.state


# ─── migrate provenance / cleanup ───────────────────────────────────────────


def test_migrate_reuses_matching_provenance_and_refuses_mismatch(tmp_path: Path) -> None:
    work = tmp_path / "work"
    root = make_root(tmp_path)
    artifacts = make_valid_report_and_state(work, root)
    state = cutover.load_state(work)
    opts = host_opts(tmp_path)
    ctx = make_ctx(tmp_path, work_dir=work, state=state, opts=opts)
    ctx.runner = FakeRunner(ctx, lambda argv, meta: (_ for _ in ()).throw(AssertionError(argv)))
    assert cutover.cmd_migrate(ctx, opts) == 0
    assert ctx.state["migrate"]["reused"] is True
    assert cutover.sha256_file(artifacts["artifact"]) == state["migrate"]["sha256"]

    # Changed snapshot/restore provenance refuses reuse and never overwrites.
    bad_state = cutover.load_state(work)
    bad_state["restore"]["identity"] = "e" * 64
    ctx = make_ctx(tmp_path, work_dir=work, state=bad_state, opts=opts)
    ctx.runner = FakeRunner(ctx, lambda argv, meta: (_ for _ in ()).throw(AssertionError(argv)))
    with pytest.raises(cutover.CutoverError, match="valid matching-provenance"):
        cutover.cmd_migrate(ctx, opts)
    assert artifacts["artifact"].is_file()


def test_migrate_success_atomic_rename_and_manifest_provenance(tmp_path: Path) -> None:
    work = tmp_path / "work"
    root = make_root(tmp_path)
    make_valid_report_and_state(work, root)
    state = cutover.load_state(work)
    # Remove migrate/parity outputs so migrate runs fresh.
    for path in (
        work / "pristine" / "calco.db",
        work / "reports" / "migrate-report.json",
        work / "reports" / "migrate-artifact.json",
        work / "parity" / "parity-report.json",
    ):
        path.unlink(missing_ok=True)
    state.pop("migrate", None)
    state.pop("parity", None)
    opts = host_opts(tmp_path)
    calls: list[list[str]] = []

    def handler(argv: list[str], meta: dict[str, Any]):
        calls.append(argv)
        if argv[0].endswith("python3") and "migrate.py" in " ".join(argv):
            target = Path(argv[argv.index("--target") + 1])
            report_path = Path(argv[argv.index("--report") + 1])
            assert ".partial-" in target.name and ".partial-" in report_path.name
            make_valid_artifact(target)
            report_path.parent.mkdir(parents=True, exist_ok=True)
            report_path.write_text(json.dumps(make_valid_report()), encoding="utf-8")
            os.chmod(report_path, 0o600)
            return 0, "", ""
        if argv[0] == "sqlite3":
            sql = argv[-1]
            return 0, ("ok\n" if "integrity_check" in sql else ""), ""
        if argv[0] == "sqlx":
            return 0, "1/installed baseline\n", ""
        raise AssertionError(argv)

    ctx = make_ctx(tmp_path, work_dir=work, state=state, opts=opts)
    ctx.runner = FakeRunner(ctx, handler)
    assert cutover.cmd_migrate(ctx, opts) == 0
    target = work / "pristine" / "calco.db"
    report = work / "reports" / "migrate-report.json"
    manifest = work / "reports" / "migrate-artifact.json"
    for path in (target, report, manifest):
        assert path.is_file()
        assert stat.S_IMODE(path.stat().st_mode) == 0o600
    manifest_data = json.loads(manifest.read_text())
    assert manifest_data["provenance"] == ctx.state["migrate"]["provenance"]
    assert manifest_data["sha256"] == cutover.sha256_file(target)
    assert manifest_data["report_sha256"] == cutover.sha256_file(report)
    assert not list((work / "pristine").glob("*.partial-*"))
    assert not list((work / "reports").glob("*.partial-*"))
    # Re-run reuses without invoking migrate.py again.
    migrate_calls = [c for c in calls if "migrate.py" in " ".join(c)]
    assert len(migrate_calls) == 1
    assert cutover.cmd_migrate(ctx, opts) == 0
    assert ctx.state["migrate"]["reused"] is True


def test_migrate_failure_cleans_partial_temp_outputs(tmp_path: Path) -> None:
    work = tmp_path / "work"
    root = make_root(tmp_path)
    make_valid_report_and_state(work, root)
    state = cutover.load_state(work)
    state.pop("migrate", None)
    for path in (
        work / "pristine" / "calco.db",
        work / "reports" / "migrate-report.json",
        work / "reports" / "migrate-artifact.json",
    ):
        path.unlink(missing_ok=True)
    opts = host_opts(tmp_path)
    seen: list[Path] = []

    def handler(argv: list[str], meta: dict[str, Any]):
        if argv[0].endswith("python3") and "migrate.py" in " ".join(argv):
            target = Path(argv[argv.index("--target") + 1])
            report_path = Path(argv[argv.index("--report") + 1])
            seen.extend([target, report_path])
            make_valid_artifact(target)
            report_path.write_text("{not json", encoding="utf-8")
            return 0, "", ""
        raise AssertionError(argv)

    ctx = make_ctx(tmp_path, work_dir=work, state=state, opts=opts)
    ctx.runner = FakeRunner(ctx, handler)
    with pytest.raises(cutover.CutoverError, match="not readable JSON"):
        cutover.cmd_migrate(ctx, opts)
    assert seen
    for path in seen:
        assert not path.exists()
        for suffix in ("-wal", "-shm", "-journal"):
            assert not Path(str(path) + suffix).exists()
    assert not (work / "pristine" / "calco.db").exists()
    assert not (work / "reports" / "migrate-report.json").exists()
    assert not (work / "reports" / "migrate-artifact.json").exists()
    assert "migrate" not in ctx.state


def test_migrate_failure_on_integrity_gate_cleans_partial_outputs(tmp_path: Path) -> None:
    work = tmp_path / "work"
    root = make_root(tmp_path)
    make_valid_report_and_state(work, root)
    state = cutover.load_state(work)
    state.pop("migrate", None)
    for path in (
        work / "pristine" / "calco.db",
        work / "reports" / "migrate-report.json",
        work / "reports" / "migrate-artifact.json",
    ):
        path.unlink(missing_ok=True)
    opts = host_opts(tmp_path)
    seen: list[Path] = []

    def handler(argv: list[str], meta: dict[str, Any]):
        if argv[0].endswith("python3") and "migrate.py" in " ".join(argv):
            target = Path(argv[argv.index("--target") + 1])
            report_path = Path(argv[argv.index("--report") + 1])
            seen.extend([target, report_path])
            make_valid_artifact(target)
            report_path.write_text(json.dumps(make_valid_report()), encoding="utf-8")
            return 0, "", ""
        if argv[0] == "sqlite3" and "integrity_check" in argv[-1]:
            return 0, "corrupt\n", ""
        raise AssertionError(argv)

    ctx = make_ctx(tmp_path, work_dir=work, state=state, opts=opts)
    ctx.runner = FakeRunner(ctx, handler)
    with pytest.raises(cutover.CutoverError, match="integrity_check"):
        cutover.cmd_migrate(ctx, opts)
    for path in seen:
        assert not path.exists()
    assert not (work / "pristine" / "calco.db").exists()
    assert not (work / "reports" / "migrate-report.json").exists()


def test_cmd_parity_fails_if_pristine_artifact_changes(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work = tmp_path / "work"
    root = make_root(tmp_path)
    artifacts = make_valid_report_and_state(work, root)
    state = cutover.load_state(work)
    opts = host_opts(
        tmp_path,
        pg_backend=str(make_dummy_backend(tmp_path / "bin" / "pg")),
        sqlite_backend=str(make_dummy_backend(tmp_path / "bin" / "sqlite")),
    )
    monkeypatch.setattr(cutover, "require_ports_free", lambda: None)
    ctx = make_ctx(tmp_path, work_dir=work, state=state, opts=opts)

    def fake_run_parity(**kwargs):
        with artifacts["artifact"].open("ab") as handle:
            handle.write(b"x")
        return {
            "request_count": 1,
            "scratch_token_hashes": [],
        }

    monkeypatch.setattr(cutover_parity, "run_parity", fake_run_parity)
    with pytest.raises(cutover.CutoverError, match="modified the pristine"):
        cutover.cmd_parity(ctx, opts)


# ─── deploy / all ───────────────────────────────────────────────────────────


MODULE_HEAD_WITH_ENGINE = """
{ self }:
{
  options.services.calco.database = {
    engine = mkOption { type = types.enum [ "postgres" "sqlite" ]; default = "postgres"; };
  };
  config = { services.calco.backendPackage = if config.services.calco.database.engine == "sqlite" then "x" else "y"; };
}
"""


def _deploy_fixture(tmp_path: Path):
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    dotfiles = tmp_path / "dotfiles"
    (dotfiles / "services").mkdir(parents=True)
    calco_nix = dotfiles / "services" / "calco.nix"
    calco_nix.write_text(
        "{\n  services.calco = {\n    enable = true;\n  };\n}\n", encoding="utf-8"
    )
    opts = host_opts(tmp_path, dotfiles_dir=str(dotfiles))
    return work, dotfiles, calco_nix, opts


def _deploy_runner(
    ctx: cutover.Context,
    *,
    status: str = "",
    module_text: str = MODULE_HEAD_WITH_ENGINE,
    head_sha: str = "a" * 40,
    remote_sha: str | None = None,
    show_rc: int = 0,
    fail_argv_prefix: tuple[str, ...] | None = None,
):
    calls: list[tuple[list[str], dict[str, Any]]] = []

    def handler(argv: list[str], meta: dict[str, Any]):
        calls.append((argv, dict(meta)))
        if argv[0] == "git":
            args = argv[3:]
            if args == ["status", "--porcelain"]:
                return 0, status, ""
            if args == ["show", "HEAD:nix/module.nix"]:
                return show_rc, module_text, "" if show_rc == 0 else "missing"
            if args == ["push"]:
                if fail_argv_prefix and tuple(argv[: len(fail_argv_prefix)]) == fail_argv_prefix:
                    return 1, "", "push failed"
                return 0, "", ""
            if args == ["rev-parse", "HEAD"]:
                return 0, head_sha + "\n", ""
            if args == ["rev-parse", "--abbrev-ref", "HEAD"]:
                return 0, "main\n", ""
            if args[:1] == ["ls-remote"]:
                return 0, f"{remote_sha or head_sha}\trefs/heads/main\n", ""
            raise AssertionError(argv)
        if fail_argv_prefix and tuple(argv[: len(fail_argv_prefix)]) == fail_argv_prefix:
            return 1, "", "command failed"
        return 0, "", ""

    ctx.runner = FakeRunner(ctx, handler)
    return calls


def test_deploy_printed_checks_clean_tree_noise_and_requires_pushed_head(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    work, dotfiles, calco_nix, opts = _deploy_fixture(tmp_path)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    calls = _deploy_runner(
        ctx,
        status=" M frontend-web/public/version.json\n?? .playwright-mcp/shot.png\n",
    )
    assert cutover.cmd_deploy(ctx, opts) == 0
    out = capsys.readouterr().out
    assert "known local noise" in out
    assert "frontend-web/public/version.json" in out
    assert ".playwright-mcp/shot.png" in out
    assert "nix flake update calco" in out
    assert "just apply rivendell" in out
    assert "just build rivendell" in out
    assert all("push" not in argv for argv, _ in calls)

    # Dirty non-noise path refuses and still prints the known noise.
    calls = _deploy_runner(
        ctx,
        status=" M frontend-web/public/version.json\n M tools/sqlite_switch/cutover.py\n",
    )
    with pytest.raises(cutover.CutoverError, match="uncommitted changes"):
        cutover.cmd_deploy(ctx, opts)
    out = capsys.readouterr().out
    assert "frontend-web/public/version.json" in out
    assert not any("push" in argv for argv, _ in calls)

    # HEAD lacking module changes refuses.
    calls = _deploy_runner(ctx, module_text="{ self }: { config = {}; }\n")
    with pytest.raises(cutover.CutoverError, match="database.engine"):
        cutover.cmd_deploy(ctx, opts)
    assert not any("push" in argv for argv, _ in calls)

    # HEAD not pushed to origin/<branch> refuses printed deploy.
    calls = _deploy_runner(ctx, remote_sha="b" * 40)
    with pytest.raises(cutover.CutoverError, match="does not contain HEAD"):
        cutover.cmd_deploy(ctx, opts)
    assert not any("nix" == argv[0] for argv, _ in calls)
    assert calco_nix.read_text().find('database.engine = "sqlite"') == -1


def test_deploy_apply_confirmation_streams_and_edits_dotfiles(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work, dotfiles, calco_nix, opts = _deploy_fixture(tmp_path)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    calls = _deploy_runner(ctx)
    apply_opts = argparse.Namespace(**vars(opts))
    apply_opts.apply = True

    monkeypatch.setattr("builtins.input", lambda prompt="": "no")
    with pytest.raises(cutover.CutoverError, match="cancelled"):
        cutover.cmd_deploy(ctx, apply_opts)
    assert not any("push" in argv for argv, _ in calls)
    assert calco_nix.read_text().find('database.engine = "sqlite"') == -1

    calls = _deploy_runner(ctx)
    monkeypatch.setattr("builtins.input", lambda prompt="": "yes")
    assert cutover.cmd_deploy(ctx, apply_opts) == 0
    commands = [argv for argv, _ in calls]
    assert ["git", "-C", str(REPO_ROOT), "push"] in commands
    assert any(argv[:2] == ["git", "-C"] and argv[3:] == ["ls-remote", "origin", "refs/heads/main"] for argv in commands)
    assert ["nix", "flake", "update", "calco"] in commands
    assert ["just", "apply", "rivendell"] in commands
    assert ["just", "build", "rivendell"] not in commands
    for argv, meta in calls:
        if argv[:2] in (["nix", "flake"], ["just", "apply"]):
            assert meta["cwd"] == dotfiles
            assert meta["capture"] is False
    assert 'database.engine = "sqlite";' in calco_nix.read_text()


def test_deploy_apply_restores_dotfiles_if_later_step_fails(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work, dotfiles, calco_nix, opts = _deploy_fixture(tmp_path)
    original = calco_nix.read_text()
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    _deploy_runner(ctx, fail_argv_prefix=("just", "apply"))
    apply_opts = argparse.Namespace(**vars(opts))
    apply_opts.apply = True
    monkeypatch.setattr("builtins.input", lambda prompt="": "yes")
    with pytest.raises(cutover.CutoverError, match="command failed"):
        cutover.cmd_deploy(ctx, apply_opts)
    assert calco_nix.read_text() == original


def test_prestage_apply_pushes_updates_lock_and_builds_without_switch(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work, dotfiles, calco_nix, opts = _deploy_fixture(tmp_path)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    calls = _deploy_runner(ctx)
    apply_opts = argparse.Namespace(**vars(opts))
    apply_opts.apply = True
    monkeypatch.setattr("builtins.input", lambda prompt="": "yes")
    assert cutover.cmd_prestage(ctx, apply_opts) == 0
    commands = [argv for argv, _ in calls]
    assert ["git", "-C", str(REPO_ROOT), "push"] in commands
    assert ["nix", "flake", "update", "calco"] in commands
    assert ["just", "build", "rivendell"] in commands
    assert ["just", "apply", "rivendell"] not in commands
    for argv, meta in calls:
        if argv[:2] in (["nix", "flake"], ["just", "build"]):
            assert meta["cwd"] == dotfiles
            assert meta["capture"] is False
    assert 'database.engine = "sqlite";' in calco_nix.read_text()


def test_prestage_printed_refuses_dirty_and_prints_build_before_snapshot(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    work, dotfiles, calco_nix, opts = _deploy_fixture(tmp_path)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    _deploy_runner(ctx, status=" M nix/module.nix\n")
    with pytest.raises(cutover.CutoverError, match="uncommitted changes"):
        cutover.cmd_prestage(ctx, opts)
    calls = _deploy_runner(ctx)
    assert cutover.cmd_prestage(ctx, opts) == 0
    out = capsys.readouterr().out
    assert "just build rivendell" in out
    assert "no switch" in out
    assert "preflight" in out and "snapshot" in out
    assert all("push" not in argv for argv, _ in calls)


def test_abort_host_mode_restarts_backend_on_postgres_before_deploy(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    secret = "AbortSudoPass!1"
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    opts = host_opts(tmp_path, secret=secret)
    state = {"started": False}

    def handler(remote: str, info: dict[str, Any]):
        if "/proc/" in remote and "DATABASE_URL" in remote:
            if state["started"]:
                return 0, b"DATABASE_URL=postgres://calco@localhost/calco?host=/run/postgresql\n", b""
            return 3, b"", b""
        if "systemctl cat calco-migrate.service" in remote:
            return 0, b"ExecStart=sqlx migrate run --source /nix/store/x/share/calco/migrations/postgres\n", b""
        if remote == "sudo -S -p '' systemctl start calco-backend.service":
            state["started"] = True
            return 0, b"", b""
        if "/api/health" in remote:
            return 0, b"ok\n", b""
        raise AssertionError(remote)

    fake = install_fake_ssh(monkeypatch, handler)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    assert cutover.cmd_abort(ctx, opts) == 0
    commands = [call["remote"] for call in fake.calls]
    assert "sudo -S -p '' systemctl start calco-backend.service" in commands
    assert any("/api/health" in c for c in commands)
    assert not any("rm " in c or "rollback-" in c for c in commands)
    for call in fake.calls:
        if call["sudo"]:
            assert call["input"] == (secret + "\n").encode()
            assert secret not in " ".join(call["argv"])


def test_abort_refuses_after_sqlite_deploy_and_handles_active_postgres(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    opts = host_opts(tmp_path)

    def sqlite_handler(remote: str, info: dict[str, Any]):
        if "/proc/" in remote and "DATABASE_URL" in remote:
            return 0, b"DATABASE_URL=sqlite:///var/lib/calco/calco.db\n", b""
        raise AssertionError(remote)

    install_fake_ssh(monkeypatch, sqlite_handler)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    with pytest.raises(cutover.CutoverError, match="rollback procedure"):
        cutover.cmd_abort(ctx, opts)

    def inactive_sqlite_unit(remote: str, info: dict[str, Any]):
        if "/proc/" in remote and "DATABASE_URL" in remote:
            return 3, b"", b""
        if "systemctl cat calco-migrate.service" in remote:
            return 0, b"ExecStart=sqlx migrate run --source /nix/store/x/share/calco/migrations/sqlite\n", b""
        raise AssertionError(remote)

    install_fake_ssh(monkeypatch, inactive_sqlite_unit)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    with pytest.raises(cutover.CutoverError, match="rollback procedure"):
        cutover.cmd_abort(ctx, opts)

    active = {"started": False}

    def postgres_handler(remote: str, info: dict[str, Any]):
        if "/proc/" in remote and "DATABASE_URL" in remote:
            return 0, b"DATABASE_URL=postgres://calco@localhost/calco?host=/run/postgresql\n", b""
        if "/api/health" in remote:
            return 0, b"ok\n", b""
        raise AssertionError(remote)

    fake = install_fake_ssh(monkeypatch, postgres_handler)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    assert cutover.cmd_abort(ctx, opts) == 0
    assert not any("systemctl start" in call["remote"] for call in fake.calls)


def test_backup_requires_timer_enabled_and_active(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    opts = host_opts(tmp_path)
    for enabled, active in ((False, True), (True, False)):
        def handler(remote: str, info: dict[str, Any], enabled=enabled, active=active):
            if remote == "systemctl is-enabled calco-backup.timer":
                return (0, b"enabled\n", b"") if enabled else (1, b"disabled\n", b"")
            if remote == "systemctl is-active calco-backup.timer":
                return (0, b"active\n", b"") if active else (3, b"inactive\n", b"")
            raise AssertionError(f"must not start backup when timer invalid: {remote}")

        install_fake_ssh(monkeypatch, handler)
        ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
        with pytest.raises(cutover.CutoverError, match="calco-backup.timer"):
            cutover.cmd_backup(ctx, opts)


def test_verify_deploy_requires_postgres_data_dir(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    opts = host_opts(tmp_path)

    def handler(remote: str, info: dict[str, Any]):
        if "/api/health" in remote:
            return 0, b"ok\n", b""
        if "/api/version" in remote:
            return 0, b"0.1.0\n", b""
        if "/proc/" in remote and "DATABASE_URL" in remote:
            return 0, b"DATABASE_URL=sqlite:///var/lib/calco/calco.db\n", b""
        if "systemctl cat calco-migrate.service" in remote:
            return 0, b"ExecStart=sqlx migrate run --source /nix/store/x/share/calco/migrations/sqlite\n", b""
        if "is-active calco-backup.timer" in remote:
            return 0, b"active\n", b""
        if "systemctl show postgresql.service" in remote:
            return 0, b"loaded\n", b""
        if remote == "sudo -S -p '' test -d /var/lib/postgresql":
            return 1, b"", b""
        raise AssertionError(remote)

    install_fake_ssh(monkeypatch, handler)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    with pytest.raises(cutover.CutoverError, match="/var/lib/postgresql"):
        cutover.cmd_verify_deploy(ctx, opts)


def test_password_file_mode_must_not_be_group_or_world_accessible(tmp_path: Path) -> None:
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    opts = host_opts(tmp_path)
    password_file = Path(opts.sudo_password_file)
    os.chmod(password_file, 0o644)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    with pytest.raises(cutover.CutoverError, match="mode"):
        cutover.SSHRemote(ctx).validate_password_file()
    os.chmod(password_file, 0o600)
    cutover.SSHRemote(ctx).validate_password_file()


def test_run_script_sanitizes_smoke_secrets_in_output_and_errors(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    opts = host_opts(tmp_path)
    ctx = make_ctx(tmp_path, work_dir=work, opts=opts)
    remote = cutover.SSHRemote(ctx)
    username, password, api_key = "smokeuser", "SmokePass!Secret", "calco_pat_SMOKE_SECRET"
    install_fake_ssh(
        monkeypatch,
        lambda remote_cmd, info: (
            1,
            f"out {password} {api_key}".encode(),
            f"err {username} {password} {api_key}".encode(),
        ),
    )
    with pytest.raises(cutover.CutoverError) as excinfo:
        remote.run_script(
            "echo test", check=True, secrets=(username, password, api_key)
        )
    message = str(excinfo.value)
    for secret in (username, password, api_key):
        assert secret not in message
    assert "<redacted>" in message

    install_fake_ssh(
        monkeypatch,
        lambda remote_cmd, info: (
            0,
            f"out {password} {api_key}".encode(),
            f"err {username} {password} {api_key}".encode(),
        ),
    )
    result = remote.run_script(
        "echo test", check=True, secrets=(username, password, api_key)
    )
    for secret in (username, password, api_key):
        assert secret not in result.stdout
        assert secret not in result.stderr


def test_fake_remote_recomputes_baseline_when_source_dump_changes(tmp_path: Path) -> None:
    dump = tmp_path / "prod.dump"
    dump.write_bytes(b"dump-v1")
    root = tmp_path / "fake-remote"
    ctx = make_ctx(tmp_path, work_dir=tmp_path / "work", opts=host_opts(tmp_path))
    fake = cutover.FakeRemote(ctx, root, dump)
    baseline_path = fake.baseline_path
    baseline_path.write_text(
        json.dumps(
            {
                "source_dump_sha256": "old",
                "migrations": [{"version": 1}],
                "counts": {"units": 1},
            }
        ),
        encoding="utf-8",
    )
    called = {"count": 0}

    def recompute():
        called["count"] += 1
        data = {
            "source_dump_sha256": cutover.sha256_file(dump),
            "migrations": [{"version": 1}],
            "counts": {"units": 2},
        }
        baseline_path.write_text(json.dumps(data), encoding="utf-8")
        return data

    fake._scratch_baseline_from_dump = recompute  # type: ignore[method-assign]
    result = fake.pg_baseline()
    assert called["count"] == 1
    assert result["counts"] == {"units": 2}
    assert result["source_dump_sha256"] == cutover.sha256_file(dump)
    # Matching sha reuses cached baseline.
    result2 = fake.pg_baseline()
    assert called["count"] == 1
    assert result2["counts"] == {"units": 2}
    # Changing the dump file invalidates the cached baseline.
    dump.write_bytes(b"dump-v2")
    result3 = fake.pg_baseline()
    assert called["count"] == 2
    assert result3["source_dump_sha256"] == cutover.sha256_file(dump)


def test_all_refuses_already_sqlite_without_running_predeploy_steps(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    work = tmp_path / "work"
    work.mkdir(mode=0o700)
    opts = host_opts(tmp_path)
    calls: list[str] = []

    class RemoteStub:
        def validate_password_file(self):
            calls.append("validate_password_file")

        def effective_database_url(self):
            calls.append("effective_database_url")
            return cutover.SQLITE_URL

    ctx = make_ctx(tmp_path, work_dir=work, opts=opts, remote=RemoteStub())
    for name in ("cmd_preflight", "cmd_snapshot", "cmd_restore", "cmd_migrate", "cmd_parity", "cmd_install", "cmd_deploy"):
        monkeypatch.setattr(
            cutover,
            name,
            lambda ctx, args, name=name: (_ for _ in ()).throw(
                AssertionError(f"{name} must not run when already SQLite")
            ),
        )
    with pytest.raises(cutover.CutoverError, match="already using SQLite"):
        cutover.cmd_all(ctx, opts)
    assert calls == ["validate_password_file", "effective_database_url"]


def test_install_gate_rejects_provenance_mismatch(tmp_path: Path) -> None:
    work = tmp_path / "work"
    root = make_root(tmp_path)
    artifacts = make_valid_report_and_state(work, root)
    state = cutover.load_state(work)
    state["snapshot"]["sha256"] = "f" * 64
    opts = host_opts(tmp_path)
    ctx = make_ctx(tmp_path, work_dir=work, state=state, opts=opts)
    ctx.remote = type(
        "RemoteStub",
        (),
        {"validate_password_file": lambda self: None},
    )()
    with pytest.raises(cutover.CutoverError, match="provenance"):
        cutover.cmd_install(ctx, opts)
