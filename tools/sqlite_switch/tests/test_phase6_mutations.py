"""Mutation verification for Phase 6 after-checks (a), (b), (c).

These integration tests restore ``calco_validation`` from the frozen golden
dump, build both backends in temporary target dirs under /tmp, run each check's
preparation once, then corrupt copies of the resulting SQLite files or snapshots
to prove every check fails loudly on real differences and passes only for the
minimal allowlisted minted values.
"""

from __future__ import annotations

import copy
import io
import json
import math
import os
import shutil
import sqlite3
import tempfile
from pathlib import Path
from typing import Any

import pytest

import api_snapshot as snapshot
import canonical
from checks import phase6_after as p

REPO_ROOT = Path(__file__).resolve().parents[3]
MANIFEST_PATH = REPO_ROOT / "data" / "validation" / "manifest.json"


def _require_integration_available() -> None:
    if os.environ.get("CALCO_SKIP_PHASE6_INTEGRATION") == "1":
        pytest.skip("CALCO_SKIP_PHASE6_INTEGRATION=1 was explicitly set")
    if not MANIFEST_PATH.is_file():
        raise RuntimeError(
            f"validation manifest missing: {MANIFEST_PATH}; this integration test "
            "fails instead of silently skipping (set CALCO_SKIP_PHASE6_INTEGRATION=1 "
            "to skip explicitly)"
        )
    try:
        p.run_psql(p.DEFAULT_VALIDATION_DB_URL, "SELECT 1;", readonly=True)
    except Exception as exc:  # noqa: BLE001
        raise RuntimeError(
            f"calco_validation unreachable: {exc}; integration tests fail instead "
            "of silently skipping (set CALCO_SKIP_PHASE6_INTEGRATION=1 to skip)"
        ) from exc


@pytest.fixture(scope="session")
def phase6_env() -> p.Phase6Context:
    _require_integration_available()
    env = p._build_context()
    try:
        yield env
    finally:
        try:
            p.restore_golden_and_verify(env)
        finally:
            p._cleanup_temp_root(env)


@pytest.fixture(scope="session")
def golden_data(phase6_env: p.Phase6Context) -> dict[str, Any]:
    return p.run_sqlite_golden_captures(phase6_env)


@pytest.fixture(scope="session")
def write_data(phase6_env: p.Phase6Context) -> dict[str, Any]:
    return p.prepare_write_round(phase6_env)


@pytest.fixture(scope="session")
def empty_data(phase6_env: p.Phase6Context) -> dict[str, Any]:
    return p.prepare_empty_run(phase6_env)


def _fresh_copy(env: p.Phase6Context, source: Path) -> Path:
    directory = Path(tempfile.mkdtemp(prefix="mut-", dir=env.temp_root))
    return p.copy_pristine_sqlite(source, directory / "copy.db")


def _mutate_sqlite(path: Path, sql: str, params: tuple[Any, ...] = ()) -> None:
    conn = sqlite3.connect(str(path))
    try:
        cursor = conn.execute(sql, params)
        assert cursor.rowcount >= 1, f"mutation affected no rows: {sql}"
        conn.commit()
    finally:
        conn.close()


def _alex_profile_id(conn: sqlite3.Connection) -> bytes:
    row = conn.execute(
        "SELECT p.id FROM user_profiles p JOIN identities i ON i.id = p.identity_id "
        "WHERE i.username = 'alex'"
    ).fetchone()
    assert row is not None
    return bytes(row[0])


# ─── (a) mutations ───────────────────────────────────────────────────────────


def test_phase6_a_checks_pass(golden_data: dict[str, Any], phase6_env: p.Phase6Context) -> None:
    parity = p.check_sqlite_golden_snapshot_parity(phase6_env)
    determinism = p.check_sqlite_golden_snapshot_determinism(phase6_env)
    assert "diff golden empty" in parity
    assert "byte-identical" in determinism


def _capture_mutated_a(
    env: p.Phase6Context, golden_data: dict[str, Any], source_path: Path, label: str
) -> tuple[list[str], Path]:
    mutated = _fresh_copy(env, source_path)
    out_dir = env.temp_root / f"capture-mut-{label}"
    p.capture_sqlite_snapshot(env, mutated, out_dir)
    diffs = snapshot.diff_directories(env.golden_dir, out_dir)
    return diffs, mutated


def test_mutation_a_delete_food_log_nutrient_row(
    phase6_env: p.Phase6Context, golden_data: dict[str, Any]
) -> None:
    mutated = _fresh_copy(phase6_env, golden_data["base_db"])
    conn = sqlite3.connect(str(mutated))
    try:
        row = conn.execute(
            "SELECT fln.rowid FROM food_log_nutrients fln "
            "JOIN food_logs fl ON fl.id = fln.food_log_id "
            "WHERE fl.log_date = '2026-03-08' LIMIT 1"
        ).fetchone()
        assert row is not None
        conn.execute("DELETE FROM food_log_nutrients WHERE rowid = ?", (row[0],))
        conn.commit()
    finally:
        conn.close()
    out_dir = phase6_env.temp_root / "capture-mut-delete-nutrient"
    p.capture_sqlite_snapshot(phase6_env, mutated, out_dir)
    diffs = snapshot.diff_directories(phase6_env.golden_dir, out_dir)
    assert diffs, "deleting a food_log_nutrients row must produce a non-empty diff"


def test_mutation_a_shift_amount_and_name(
    phase6_env: p.Phase6Context, golden_data: dict[str, Any]
) -> None:
    mutated = _fresh_copy(phase6_env, golden_data["base_db"])
    refs = json.loads(phase6_env.seed_refs_path.read_text(encoding="utf-8"))
    custom_id = bytes.fromhex(
        canonical.canonical_uuid(refs["refs"]["product:custom-07"]).replace("-", "")
    )
    conn = sqlite3.connect(str(mutated))
    try:
        conn.execute(
            "UPDATE food_log_nutrients SET amount = amount + 1.25 WHERE rowid = ("
            "SELECT fln.rowid FROM food_log_nutrients fln "
            "JOIN food_logs fl ON fl.id = fln.food_log_id "
            "WHERE fl.log_date = '2026-03-08' LIMIT 1)"
        )
        conn.execute(
            "UPDATE products SET name = name || ' MUTATED' WHERE id = ?", (custom_id,)
        )
        conn.commit()
    finally:
        conn.close()
    out_dir = phase6_env.temp_root / "capture-mut-amount-name"
    p.capture_sqlite_snapshot(phase6_env, mutated, out_dir)
    diffs = snapshot.diff_directories(phase6_env.golden_dir, out_dir)
    assert diffs, "shifting a food_log_nutrients amount/product name must diff"


def test_mutation_a_timestamp_shifted_to_seconds(
    phase6_env: p.Phase6Context, golden_data: dict[str, Any]
) -> None:
    mutated = _fresh_copy(phase6_env, golden_data["base_db"])
    conn = sqlite3.connect(str(mutated))
    try:
        alex_id = _alex_profile_id(conn)
        conn.execute(
            "UPDATE food_logs SET created_at = created_at / 1000000, "
            "updated_at = updated_at / 1000000 WHERE rowid = ("
            "SELECT rowid FROM food_logs WHERE user_id = ? AND log_date = '2026-06-15' "
            "ORDER BY created_at DESC LIMIT 1)",
            (alex_id,),
        )
        conn.commit()
    finally:
        conn.close()
    out_dir = phase6_env.temp_root / "capture-mut-seconds"
    p.capture_sqlite_snapshot(phase6_env, mutated, out_dir)
    diffs = snapshot.diff_directories(phase6_env.golden_dir, out_dir)
    assert diffs, "seconds-instead-of-microseconds timestamp must diff"
    assert any("created_at" in line or "updated_at" in line for line in diffs), "\n".join(diffs[:20])


def test_mutation_a_reorder_snapshot_array_exit_1(
    phase6_env: p.Phase6Context, golden_data: dict[str, Any]
) -> None:
    directory = Path(tempfile.mkdtemp(prefix="mut-snapshot-", dir=phase6_env.temp_root))
    mutated = directory / "golden"
    shutil.copytree(phase6_env.golden_dir, mutated)
    target = mutated / "alex-logs-dst-spring.json"
    doc = json.loads(target.read_text(encoding="utf-8"))
    items = doc["body"]["items"]
    assert len(items) >= 2
    items[0], items[1] = items[1], items[0]
    target.write_text(json.dumps(doc, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    lines = snapshot.diff_directories(phase6_env.golden_dir, mutated)
    assert lines, "reordered JSON array elements must produce a diff"
    assert snapshot.run_diff(phase6_env.golden_dir, mutated, out=io.StringIO()) == 1
    assert snapshot.main(["diff", str(phase6_env.golden_dir), str(mutated)]) == 1


def test_mutation_a_swap_same_day_log_timestamps_changes_order(
    phase6_env: p.Phase6Context, golden_data: dict[str, Any]
) -> None:
    mutated = _fresh_copy(phase6_env, golden_data["base_db"])
    conn = sqlite3.connect(str(mutated))
    try:
        alex_id = _alex_profile_id(conn)
        rows = conn.execute(
            "SELECT id, meal_slot, created_at, updated_at FROM food_logs "
            "WHERE user_id = ? AND log_date = '2026-03-08' ORDER BY created_at DESC",
            (alex_id,),
        ).fetchall()
        by_slot: dict[Any, list[tuple[Any, ...]]] = {}
        for row in rows:
            by_slot.setdefault(row[1], []).append(row)
        pair = next(
            (slot_rows[:2] for slot_rows in by_slot.values() if len(slot_rows) >= 2),
            None,
        )
        assert pair is not None, "expected two same-day logs in the same meal slot"
        first, second = pair
        conn.execute(
            "UPDATE food_logs SET created_at = ?, updated_at = ? WHERE id = ?",
            (second[2], second[3], first[0]),
        )
        conn.execute(
            "UPDATE food_logs SET created_at = ?, updated_at = ? WHERE id = ?",
            (first[2], first[3], second[0]),
        )
        conn.commit()
    finally:
        conn.close()
    out_dir = phase6_env.temp_root / "capture-mut-swap-order"
    p.capture_sqlite_snapshot(phase6_env, mutated, out_dir)
    diffs = snapshot.diff_directories(phase6_env.golden_dir, out_dir)
    assert diffs, "swapping same-day log timestamps must change list order and diff"


def test_mutation_a_unknown_barcode_preflight_refuses_before_http(
    phase6_env: p.Phase6Context, golden_data: dict[str, Any]
) -> None:
    directory = Path(tempfile.mkdtemp(prefix="mut-barcode-", dir=phase6_env.temp_root))
    copy_db = p.copy_pristine_sqlite(golden_data["base_db"], directory / "golden.db")
    refs_doc = json.loads(phase6_env.seed_refs_path.read_text(encoding="utf-8"))
    refs_doc["refs"]["barcode:known"] = "0000000000000-unknown"
    calls: list[Any] = []

    def never_called(*args: Any, **kwargs: Any) -> Any:
        calls.append((args, kwargs))
        raise AssertionError("HTTP must not run before SQLite barcode preflight")

    with pytest.raises(snapshot.SnapshotError, match="barcode"):
        snapshot.capture(
            phase6_env.sqlite_backend_url,
            refs_doc,
            directory / "out",
            sqlite_db=copy_db,
            transport=never_called,
        )
    assert calls == []


# ─── (b) mutations ───────────────────────────────────────────────────────────


def test_phase6_b_checks_pass(write_data: dict[str, Any], phase6_env: p.Phase6Context) -> None:
    api_detail = p.check_write_round_api_diff(phase6_env)
    db_detail = p.check_write_round_db_parity(phase6_env)
    assert "diff empty" in api_detail
    assert "golden manifest verified" in db_detail


def test_mutation_b_skip_write_diff_and_db_mismatch(
    phase6_env: p.Phase6Context, write_data: dict[str, Any]
) -> None:
    workflow = write_data
    manifest = json.loads(phase6_env.manifest_path.read_text(encoding="utf-8"))
    mutated = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    # Simulate skipping the import write of the second committed product.
    conn = sqlite3.connect(str(mutated))
    try:
        import_token = workflow["sqlite_result"].explicit_uuid("import:write")
        # Find the imported product by natural key (source=OFF, source_id=...002).
        row = conn.execute(
            "SELECT p.id FROM products p WHERE p.source = 'OFF' AND p.source_id = ?",
            (p.WRITE_IMPORT_SOURCE_IDS[1],),
        ).fetchone()
        assert row is not None
        product_id = bytes(row[0])
        conn.execute("DELETE FROM product_nutrients WHERE product_id = ?", (product_id,))
        conn.execute("DELETE FROM product_servings WHERE product_id = ?", (product_id,))
        conn.execute("DELETE FROM product_categories WHERE product_id = ?", (product_id,))
        conn.execute("DELETE FROM products WHERE id = ?", (product_id,))
        conn.commit()
    finally:
        conn.close()

    with pytest.raises(p.CheckFailure, match="products"):
        p.compare_postwrite_databases(
            base_db=workflow["base_db"],
            pg_sqlite=workflow["postwrite_pg_sqlite"],
            sqlite_sqlite=mutated,
            pg_result=workflow["pg_result"],
            sqlite_result=workflow["sqlite_result"],
            manifest=manifest,
        )

    # Capture mutated SQLite and require a non-empty API diff vs PG capture.
    out_dir = phase6_env.temp_root / "write-capture-mut-skip"
    backend = p.Phase6Backend(
        phase6_env.sqlite_binary,
        p.sqlite_url(mutated),
        phase6_env.sqlite_backend_url,
        log_path=phase6_env.temp_root / "logs" / "mut-skip.log",
    )
    try:
        backend.start()
        p.capture_write_round_snapshot(
            phase6_env,
            phase6_env.sqlite_backend_url,
            workflow["refs"],
            workflow["sqlite_result"],
            today_utc=workflow["today_utc"],
            out_dir=out_dir,
            sqlite_db=mutated,
            db_url=None,
        )
    finally:
        backend.stop()
    diffs = snapshot.diff_directories(workflow["pg_capture_dir"], out_dir)
    assert diffs, "skipping an import product write must produce a non-empty API diff"


def test_mutation_b_domain_value_change_diff_and_db_mismatch(
    phase6_env: p.Phase6Context, write_data: dict[str, Any]
) -> None:
    workflow = write_data
    manifest = json.loads(phase6_env.manifest_path.read_text(encoding="utf-8"))
    mutated = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    meal_id = bytes.fromhex(
        workflow["sqlite_result"]
        .explicit_uuid("meal:write-kept")
        .replace("-", "")
    )
    conn = sqlite3.connect(str(mutated))
    try:
        conn.execute(
            "UPDATE meals SET name = 'Phase 6 Keep Meal MUTATED' WHERE id = ?",
            (meal_id,),
        )
        conn.commit()
    finally:
        conn.close()

    with pytest.raises(p.CheckFailure, match="meals"):
        p.compare_postwrite_databases(
            base_db=workflow["base_db"],
            pg_sqlite=workflow["postwrite_pg_sqlite"],
            sqlite_sqlite=mutated,
            pg_result=workflow["pg_result"],
            sqlite_result=workflow["sqlite_result"],
            manifest=manifest,
        )

    out_dir = phase6_env.temp_root / "write-capture-mut-domain"
    backend = p.Phase6Backend(
        phase6_env.sqlite_binary,
        p.sqlite_url(mutated),
        phase6_env.sqlite_backend_url,
        log_path=phase6_env.temp_root / "logs" / "mut-domain.log",
    )
    try:
        backend.start()
        p.capture_write_round_snapshot(
            phase6_env,
            phase6_env.sqlite_backend_url,
            workflow["refs"],
            workflow["sqlite_result"],
            today_utc=workflow["today_utc"],
            out_dir=out_dir,
            sqlite_db=mutated,
            db_url=None,
        )
    finally:
        backend.stop()
    diffs = snapshot.diff_directories(workflow["pg_capture_dir"], out_dir)
    assert diffs, "changed meal domain value must produce a non-empty API diff"


def test_mutation_b_delete_and_add_row_count_fail(
    phase6_env: p.Phase6Context, write_data: dict[str, Any]
) -> None:
    workflow = write_data
    manifest = json.loads(phase6_env.manifest_path.read_text(encoding="utf-8"))
    deleted = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    _mutate_sqlite(
        deleted,
        "DELETE FROM food_logs WHERE id = (SELECT id FROM food_logs LIMIT 1)",
    )
    with pytest.raises(p.CheckFailure, match="row count mismatch"):
        p.compare_postwrite_databases(
            base_db=workflow["base_db"],
            pg_sqlite=workflow["postwrite_pg_sqlite"],
            sqlite_sqlite=deleted,
            pg_result=workflow["pg_result"],
            sqlite_result=workflow["sqlite_result"],
            manifest=manifest,
        )
    added = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    _mutate_sqlite(
        added,
        "INSERT INTO units (code, name, kind, canonical_grams) VALUES ('zz','Zed','count',NULL)",
    )
    with pytest.raises(p.CheckFailure, match="row count mismatch"):
        p.compare_postwrite_databases(
            base_db=workflow["base_db"],
            pg_sqlite=workflow["postwrite_pg_sqlite"],
            sqlite_sqlite=added,
            pg_result=workflow["pg_result"],
            sqlite_result=workflow["sqlite_result"],
            manifest=manifest,
        )


def test_mutation_b_minted_row_column_ulp_and_golden_1us(
    phase6_env: p.Phase6Context, write_data: dict[str, Any]
) -> None:
    workflow = write_data
    manifest = json.loads(phase6_env.manifest_path.read_text(encoding="utf-8"))
    mutated = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    main_log_id = bytes.fromhex(
        workflow["sqlite_result"].explicit_uuid("log:write-main").replace("-", "")
    )
    conn = sqlite3.connect(str(mutated))
    try:
        row = conn.execute(
            "SELECT rowid, quantity FROM food_logs WHERE id = ?", (main_log_id,)
        ).fetchone()
        assert row is not None
        changed = math.nextafter(float(row[1]), math.inf)
        conn.execute("UPDATE food_logs SET quantity = ? WHERE rowid = ?", (changed, row[0]))
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure) as excinfo:
        p.compare_postwrite_databases(
            base_db=workflow["base_db"],
            pg_sqlite=workflow["postwrite_pg_sqlite"],
            sqlite_sqlite=mutated,
            pg_result=workflow["pg_result"],
            sqlite_result=workflow["sqlite_result"],
            manifest=manifest,
        )
    assert "food_logs" in str(excinfo.value)

    # Golden row timestamp changed by 1 µs must be named by its table.
    golden_mutated = _fresh_copy(phase6_env, workflow["postwrite_pg_sqlite"])
    conn = sqlite3.connect(str(golden_mutated))
    try:
        # Pick a row whose id is not a write-ledger id: use a golden id from base.
        base_conn = p.open_sqlite_readonly(workflow["base_db"])
        try:
            golden_id = base_conn.execute("SELECT id FROM food_logs LIMIT 1").fetchone()[0]
        finally:
            base_conn.close()
        cursor = conn.execute(
            "UPDATE food_logs SET created_at = created_at + 1 WHERE id = ?",
            (bytes(golden_id),),
        )
        assert cursor.rowcount == 1
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure) as excinfo:
        p.compare_postwrite_databases(
            base_db=workflow["base_db"],
            pg_sqlite=golden_mutated,
            sqlite_sqlite=workflow["postwrite_sqlite"],
            pg_result=workflow["pg_result"],
            sqlite_result=workflow["sqlite_result"],
            manifest=manifest,
        )
    assert "food_logs" in str(excinfo.value)


def test_mutation_b_remove_ledger_entry_unmapped_uuid(
    phase6_env: p.Phase6Context, write_data: dict[str, Any]
) -> None:
    workflow = write_data
    manifest = json.loads(phase6_env.manifest_path.read_text(encoding="utf-8"))
    pg_result = workflow["pg_result"]
    main_uuid = pg_result.explicit_uuid("log:write-main")
    filtered_ledger = {
        name: raw
        for name, raw in pg_result.ledger.items()
        if canonical.canonical_uuid(raw) != main_uuid
    }
    mutated_pg_result = p.WriteRoundResult(
        engine=pg_result.engine,
        ledger=filtered_ledger,
        steps=pg_result.steps,
        side_effects=pg_result.side_effects,
        secret_replacements=pg_result.secret_replacements,
        started_at=pg_result.started_at,
        finished_at=pg_result.finished_at,
        golden_uuids=pg_result.golden_uuids,
        step_intervals=pg_result.step_intervals,
        uuid_actions=pg_result.uuid_actions,
        natural_actions=pg_result.natural_actions,
        identity_login_steps=pg_result.identity_login_steps,
        api_key_expiry_days=pg_result.api_key_expiry_days,
        row_step_hints=pg_result.row_step_hints,
        session_revoked_steps=pg_result.session_revoked_steps,
        step_creation_order=pg_result.step_creation_order,
        import_error_order=pg_result.import_error_order,
    )
    with pytest.raises(p.CheckFailure, match="unmapped UUID") as excinfo:
        p.compare_postwrite_databases(
            base_db=workflow["base_db"],
            pg_sqlite=workflow["postwrite_pg_sqlite"],
            sqlite_sqlite=workflow["postwrite_sqlite"],
            pg_result=mutated_pg_result,
            sqlite_result=workflow["sqlite_result"],
            manifest=manifest,
        )
    assert "food_logs" in str(excinfo.value)


def test_mutation_b_extra_allowlist_entry_fails(
    phase6_env: p.Phase6Context, write_data: dict[str, Any]
) -> None:
    workflow = write_data
    manifest = json.loads(phase6_env.manifest_path.read_text(encoding="utf-8"))
    with pytest.raises(p.CheckFailure, match="extra/unmatched allowlist"):
        p.compare_postwrite_databases(
            base_db=workflow["base_db"],
            pg_sqlite=workflow["postwrite_pg_sqlite"],
            sqlite_sqlite=workflow["postwrite_sqlite"],
            pg_result=workflow["pg_result"],
            sqlite_result=workflow["sqlite_result"],
            manifest=manifest,
            extra_allowlist=[("food_logs", "<log:write-main>", "notes")],
        )
    # Production allowlist matched/stale validation rejects an unmatched row.
    with pytest.raises(p.CheckFailure, match="unmatched/stale allowlist"):
        p.compare_postwrite_databases(
            base_db=workflow["base_db"],
            pg_sqlite=workflow["postwrite_pg_sqlite"],
            sqlite_sqlite=workflow["postwrite_sqlite"],
            pg_result=workflow["pg_result"],
            sqlite_result=workflow["sqlite_result"],
            manifest=manifest,
            extra_allowlist=[
                ("food_logs", "<log:does-not-exist>", "updated_at")
            ],
        )


def _row_id_hex(logical_id: str) -> bytes:
    return bytes.fromhex(logical_id.replace("-", ""))


def _autosi_us(micros: int) -> str:
    from datetime import datetime, timezone

    seconds, micro = divmod(int(micros), 1_000_000)
    dt = datetime.fromtimestamp(seconds, tz=timezone.utc).replace(microsecond=micro)
    base = dt.strftime("%Y-%m-%dT%H:%M:%S")
    nanos = micro * 1000
    if nanos == 0:
        return base + "Z"
    if nanos % 1_000_000 == 0:
        return base + f".{nanos // 1_000_000:03d}Z"
    return base + f".{nanos // 1_000:06d}Z"


def _recapture_write_snapshot(
    phase6_env: p.Phase6Context,
    workflow: dict[str, Any],
    mutated: Path,
    label: str,
) -> Path:
    out_dir = phase6_env.temp_root / f"write-capture-mut-{label}"
    backend = p.Phase6Backend(
        phase6_env.sqlite_binary,
        p.sqlite_url(mutated),
        phase6_env.sqlite_backend_url,
        log_path=phase6_env.temp_root / "logs" / f"mut-{label}.log",
    )
    try:
        backend.start()
        p.capture_write_round_snapshot(
            phase6_env,
            phase6_env.sqlite_backend_url,
            workflow["refs"],
            workflow["sqlite_result"],
            today_utc=workflow["today_utc"],
            out_dir=out_dir,
            sqlite_db=mutated,
            db_url=None,
        )
    finally:
        backend.stop()
    return out_dir


def test_mutation_b_golden_seed_key_created_at_changes_api_diff(
    phase6_env: p.Phase6Context, write_data: dict[str, Any]
) -> None:
    workflow = write_data
    mutated = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    conn = sqlite3.connect(str(mutated))
    try:
        base_conn = p.open_sqlite_readonly(workflow["base_db"])
        try:
            seed_key_id = base_conn.execute(
                "SELECT k.id FROM api_keys k JOIN identities i ON i.id = k.identity_id "
                "WHERE i.username = 'alex' AND k.name = 'MCP validation' "
                "AND k.scope = 'read_write'"
            ).fetchone()[0]
        finally:
            base_conn.close()
        cursor = conn.execute(
            "UPDATE api_keys SET created_at = created_at + ? WHERE id = ?",
            (p.DAY_US, bytes(seed_key_id)),
        )
        assert cursor.rowcount == 1
        conn.commit()
    finally:
        conn.close()
    out_dir = _recapture_write_snapshot(phase6_env, workflow, mutated, "golden-created-at")
    diffs = snapshot.diff_directories(workflow["pg_capture_dir"], out_dir)
    assert diffs, "golden seed key created_at +1d must produce a non-empty API diff"
    assert any("created_at" in line for line in diffs), "\n".join(diffs[:20])


def test_mutation_b_timestamp_invariants_fail(
    phase6_env: p.Phase6Context, write_data: dict[str, Any]
) -> None:
    workflow = write_data
    manifest = json.loads(phase6_env.manifest_path.read_text(encoding="utf-8"))
    sqlite_result = workflow["sqlite_result"]

    def compare(mutated: Path) -> Any:
        return p.compare_postwrite_databases(
            base_db=workflow["base_db"],
            pg_sqlite=workflow["postwrite_pg_sqlite"],
            sqlite_sqlite=mutated,
            pg_result=workflow["pg_result"],
            sqlite_result=sqlite_result,
            manifest=manifest,
        )

    for table, logical_name, query_column in (
        ("food_logs", "log:write-main", "log"),
        ("meals", "meal:write-kept", "meal"),
        ("products", "product:write-custom", "product"),
    ):
        if query_column == "product":
            # product:write-custom is soft-deleted but its row remains.
            pass
        mutated = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
        row_id = _row_id_hex(sqlite_result.explicit_uuid(logical_name))
        conn = sqlite3.connect(str(mutated))
        try:
            cursor = conn.execute(
                f"UPDATE {table} SET updated_at = created_at WHERE id = ?",
                (row_id,),
            )
            assert cursor.rowcount == 1
            conn.commit()
        finally:
            conn.close()
        with pytest.raises(p.CheckFailure) as excinfo:
            compare(mutated)
        message = str(excinfo.value)
        assert table in message or "updated_at" in message or "step" in message

    # +5s shift outside the updated row's step interval must fail.
    shifted = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    main_id = _row_id_hex(sqlite_result.explicit_uuid("log:write-main"))
    conn = sqlite3.connect(str(shifted))
    try:
        conn.execute(
            "UPDATE food_logs SET updated_at = updated_at + 5000000 WHERE id = ?",
            (main_id,),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="outside|updated_at|step"):
        compare(shifted)

    # Swapping created_at/updated_at across scripted slots must fail provenance.
    swapped = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    adhoc_id = _row_id_hex(sqlite_result.explicit_uuid("log:write-adhoc"))
    conn = sqlite3.connect(str(swapped))
    try:
        main_row = conn.execute(
            "SELECT created_at, updated_at FROM food_logs WHERE id = ?", (main_id,)
        ).fetchone()
        adhoc_row = conn.execute(
            "SELECT created_at, updated_at FROM food_logs WHERE id = ?", (adhoc_id,)
        ).fetchone()
        assert main_row is not None and adhoc_row is not None
        conn.execute(
            "UPDATE food_logs SET created_at = ?, updated_at = ? WHERE id = ?",
            (adhoc_row[0], adhoc_row[1], main_id),
        )
        conn.execute(
            "UPDATE food_logs SET created_at = ?, updated_at = ? WHERE id = ?",
            (main_row[0], main_row[1], adhoc_id),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="outside|step|created_at|updated_at"):
        compare(swapped)

    # Swapping timestamps between the two import-commit external products
    # violates the documented byte-order (source, source_id) commit order.
    import_product_swap = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    id1 = _row_id_hex(sqlite_result.explicit_uuid("product:write-import-001"))
    id2 = _row_id_hex(sqlite_result.explicit_uuid("product:write-import-002"))
    conn = sqlite3.connect(str(import_product_swap))
    try:
        row1 = conn.execute(
            "SELECT created_at, updated_at FROM products WHERE id = ?", (id1,)
        ).fetchone()
        row2 = conn.execute(
            "SELECT created_at, updated_at FROM products WHERE id = ?", (id2,)
        ).fetchone()
        assert row1 is not None and row2 is not None
        conn.execute(
            "UPDATE products SET created_at = ?, updated_at = ? WHERE id = ?",
            (row2[0], row2[1], id1),
        )
        conn.execute(
            "UPDATE products SET created_at = ?, updated_at = ? WHERE id = ?",
            (row1[0], row1[1], id2),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="strictly increasing|intra-step|import-commit"):
        compare(import_product_swap)

    # Per-row Utc::now() has no distinct-microsecond guarantee: equal import
    # product timestamps are accepted once their order remains non-decreasing.
    import_product_equal = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    conn = sqlite3.connect(str(import_product_equal))
    try:
        row1 = conn.execute(
            "SELECT created_at, updated_at FROM products WHERE id = ?", (id1,)
        ).fetchone()
        row2 = conn.execute(
            "SELECT created_at, updated_at FROM products WHERE id = ?", (id2,)
        ).fetchone()
        assert row1 is not None and row2 is not None
        # Set the later product to the earlier product's instant.
        if row2[0] <= row1[0]:
            earlier, later_id = row2, id1
        else:
            earlier, later_id = row1, id2
        conn.execute(
            "UPDATE products SET created_at = ?, updated_at = ? WHERE id = ?",
            (earlier[0], earlier[1], later_id),
        )
        conn.commit()
    finally:
        conn.close()
    report = compare(import_product_equal)
    assert report["all_counts_equal"] is True

    # Child rows bound by one backend timestamp: product_nutrients updated_at
    # must equal created_at even by +1 µs.
    mutated_child = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    custom_product_id = _row_id_hex(sqlite_result.explicit_uuid("product:write-custom"))
    conn = sqlite3.connect(str(mutated_child))
    try:
        row = conn.execute(
            "SELECT rowid FROM product_nutrients WHERE product_id = ? LIMIT 1",
            (custom_product_id,),
        ).fetchone()
        assert row is not None
        conn.execute(
            "UPDATE product_nutrients SET updated_at = created_at + 1 WHERE rowid = ?",
            (row[0],),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="updated_at.*equal created_at|child rows"):
        compare(mutated_child)


def test_mutation_b_stale_last_used_at_fails(
    phase6_env: p.Phase6Context, write_data: dict[str, Any]
) -> None:
    workflow = write_data
    manifest = json.loads(phase6_env.manifest_path.read_text(encoding="utf-8"))
    sqlite_result = workflow["sqlite_result"]

    def compare(mutated: Path) -> Any:
        return p.compare_postwrite_databases(
            base_db=workflow["base_db"],
            pg_sqlite=workflow["postwrite_pg_sqlite"],
            sqlite_sqlite=mutated,
            pg_result=workflow["pg_result"],
            sqlite_result=sqlite_result,
            manifest=manifest,
        )

    # Stale seed-key last_used_at (old golden value) must fail.
    base_conn = p.open_sqlite_readonly(workflow["base_db"])
    try:
        seed_key_id = base_conn.execute(
            "SELECT k.id FROM api_keys k JOIN identities i ON i.id = k.identity_id "
            "WHERE i.username = 'alex' AND k.name = 'MCP validation' "
            "AND k.scope = 'read_write'"
        ).fetchone()[0]
        old_used = base_conn.execute(
            "SELECT last_used_at FROM api_keys WHERE id = ?", (bytes(seed_key_id),)
        ).fetchone()[0]
    finally:
        base_conn.close()
    mutated_seed = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    conn = sqlite3.connect(str(mutated_seed))
    try:
        conn.execute(
            "UPDATE api_keys SET last_used_at = ? WHERE id = ?",
            (int(old_used), bytes(seed_key_id)),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="last_used_at|seed key"):
        compare(mutated_seed)

    # Active key last_used_at moved back to its created_at (stale, outside its
    # eligible key-use step) must fail.
    active_id = _row_id_hex(sqlite_result.explicit_uuid("api_key:write-active"))
    mutated_active = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    conn = sqlite3.connect(str(mutated_active))
    try:
        conn.execute(
            "UPDATE api_keys SET last_used_at = created_at WHERE id = ?",
            (active_id,),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="last_used_at|outside|step"):
        compare(mutated_active)


def test_mutation_b_ttl_invariants_fail(
    phase6_env: p.Phase6Context, write_data: dict[str, Any]
) -> None:
    workflow = write_data
    manifest = json.loads(phase6_env.manifest_path.read_text(encoding="utf-8"))
    sqlite_result = workflow["sqlite_result"]

    def compare(mutated: Path) -> Any:
        return p.compare_postwrite_databases(
            base_db=workflow["base_db"],
            pg_sqlite=workflow["postwrite_pg_sqlite"],
            sqlite_sqlite=mutated,
            pg_result=workflow["pg_result"],
            sqlite_result=sqlite_result,
            manifest=manifest,
        )

    active_id = _row_id_hex(sqlite_result.explicit_uuid("api_key:write-active"))
    for days in (1, 3650):
        mutated = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
        conn = sqlite3.connect(str(mutated))
        try:
            conn.execute(
                "UPDATE api_keys SET expires_at = created_at + ? WHERE id = ?",
                (days * p.DAY_US, active_id),
            )
            conn.commit()
        finally:
            conn.close()
        with pytest.raises(p.CheckFailure, match="TTL|expires_at"):
            compare(mutated)

    # Default-TTL key gaining an expiry must fail.
    read_active_id = _row_id_hex(
        sqlite_result.explicit_uuid("api_key:write-read-active")
    )
    mutated_default = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    conn = sqlite3.connect(str(mutated_default))
    try:
        conn.execute(
            "UPDATE api_keys SET expires_at = created_at + ? WHERE id = ?",
            (p.DAY_US, read_active_id),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="TTL|expires_at"):
        compare(mutated_default)

    # Every new session TTL must be exactly 7 days.
    mutated_plus_one = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    conn = sqlite3.connect(str(mutated_plus_one))
    try:
        row = conn.execute(
            "SELECT id FROM sessions WHERE rowid = (SELECT rowid FROM sessions LIMIT 1)"
        ).fetchone()
        assert row is not None
        conn.execute(
            "UPDATE sessions SET expires_at = expires_at + 1000000 WHERE id = ?",
            (bytes(row[0]),),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="sessions"):
        compare(mutated_plus_one)

    mutated_seconds = _fresh_copy(phase6_env, workflow["postwrite_sqlite"])
    conn = sqlite3.connect(str(mutated_seconds))
    try:
        row = conn.execute(
            "SELECT id FROM sessions WHERE rowid = (SELECT rowid FROM sessions LIMIT 1)"
        ).fetchone()
        assert row is not None
        conn.execute(
            "UPDATE sessions SET expires_at = expires_at / 1000000 WHERE id = ?",
            (bytes(row[0]),),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="sessions"):
        compare(mutated_seconds)


# ─── (c) mutations ───────────────────────────────────────────────────────────


def test_phase6_c_check_passes(empty_data: dict[str, Any], phase6_env: p.Phase6Context) -> None:
    detail = p.check_empty_generator_parity(phase6_env)
    assert detail.startswith("216 HTTP steps;")
    assert "24 tables equal" in detail
    assert "create response bodies equal" in detail
    assert "nutrients seed rows compared by code over domain columns" in detail


def _compare_empty_mutated(
    phase6_env: p.Phase6Context,
    empty_data: dict[str, Any],
    mutated: Path,
    *,
    sqlite_result: Any | None = None,
    extra_allowlist: Any = (),
) -> dict[str, Any]:
    manifest = json.loads(phase6_env.manifest_path.read_text(encoding="utf-8"))
    return p.compare_empty_databases(
        pg_sqlite=empty_data["empty_pg_sqlite"],
        sqlite_sqlite=mutated,
        pg_result=empty_data["pg_result"],
        sqlite_result=sqlite_result or empty_data["sqlite_result"],
        manifest=manifest,
        pg_window=empty_data["pg_window"],
        sqlite_window=empty_data["sqlite_window"],
        extra_allowlist=extra_allowlist,
    )


def test_mutation_c_omit_step_and_count_fail(
    phase6_env: p.Phase6Context, empty_data: dict[str, Any]
) -> None:
    deleted = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    _mutate_sqlite(deleted, "DELETE FROM meals WHERE id = (SELECT id FROM meals LIMIT 1)")
    with pytest.raises(p.CheckFailure, match="meals") as excinfo:
        _compare_empty_mutated(phase6_env, empty_data, deleted)
    assert "row count mismatch" in str(excinfo.value)

    result = empty_data["sqlite_result"]
    omitted = p.seed.HttpExecutionResult(
        refs=result.refs,
        ledger=result.ledger,
        executed_steps=result.executed_steps[:-1],
        statuses=result.statuses,
        skipped_sql_steps=result.skipped_sql_steps,
    )
    with pytest.raises(p.CheckFailure, match="executed HTTP step lists differ"):
        _compare_empty_mutated(
            phase6_env,
            empty_data,
            _fresh_copy(phase6_env, empty_data["empty_sqlite"]),
            sqlite_result=omitted,
        )


def test_mutation_c_domain_field_changes_fail_checksum(
    phase6_env: p.Phase6Context, empty_data: dict[str, Any]
) -> None:
    mutated_meal = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    _mutate_sqlite(
        mutated_meal,
        "UPDATE meals SET name = 'Mutated Meal Name' WHERE rowid = (SELECT rowid FROM meals LIMIT 1)",
    )
    with pytest.raises(p.CheckFailure, match="meals") as excinfo:
        _compare_empty_mutated(phase6_env, empty_data, mutated_meal)
    assert "checksum mismatch" in str(excinfo.value)

    mutated_log = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    conn = sqlite3.connect(str(mutated_log))
    try:
        row = conn.execute("SELECT rowid, quantity FROM food_logs LIMIT 1").fetchone()
        assert row is not None
        changed = math.nextafter(float(row[1]), math.inf)
        conn.execute("UPDATE food_logs SET quantity = ? WHERE rowid = ?", (changed, row[0]))
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="food_logs") as excinfo:
        _compare_empty_mutated(phase6_env, empty_data, mutated_log)
    assert "checksum mismatch" in str(excinfo.value)


def test_mutation_c_add_delete_row_count_fail(
    phase6_env: p.Phase6Context, empty_data: dict[str, Any]
) -> None:
    deleted = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    _mutate_sqlite(
        deleted,
        "DELETE FROM staging_product_categories WHERE rowid = "
        "(SELECT rowid FROM staging_product_categories LIMIT 1)",
    )
    with pytest.raises(p.CheckFailure, match="row count mismatch") as excinfo:
        _compare_empty_mutated(phase6_env, empty_data, deleted)
    assert "staging_product_categories" in str(excinfo.value)

    added = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    _mutate_sqlite(
        added,
        "INSERT INTO units (code, name, kind, canonical_grams) VALUES ('zz','Zed','count',NULL)",
    )
    with pytest.raises(p.CheckFailure, match="row count mismatch") as excinfo:
        _compare_empty_mutated(phase6_env, empty_data, added)
    assert "units" in str(excinfo.value)


def test_mutation_c_minted_id_and_timestamp_changes_still_pass(
    phase6_env: p.Phase6Context, empty_data: dict[str, Any]
) -> None:
    mutated = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    conn = sqlite3.connect(str(mutated))
    try:
        new_session_id = b"\xfe" * 16
        new_serving_id = b"\xfd" * 16
        assert conn.execute("SELECT 1 FROM sessions WHERE id = ?", (new_session_id,)).fetchone() is None
        assert conn.execute("SELECT 1 FROM product_servings WHERE id = ?", (new_serving_id,)).fetchone() is None
        conn.execute("UPDATE sessions SET id = ? WHERE rowid = (SELECT rowid FROM sessions LIMIT 1)", (new_session_id,))
        conn.execute(
            "UPDATE product_servings SET id = ? WHERE rowid = (SELECT rowid FROM product_servings LIMIT 1)",
            (new_serving_id,),
        )
        start, end = empty_data["sqlite_result"].step_intervals["meal-create-01"]
        midpoint_us = (p._dt_to_us(start) + p._dt_to_us(end)) // 2
        meal_ref = empty_data["sqlite_result"].refs["meal:01"]
        meal_id_bytes = bytes.fromhex(
            canonical.canonical_uuid(meal_ref).replace("-", "")
        )
        conn.execute(
            "UPDATE meals SET created_at = ?, updated_at = ? WHERE id = ?",
            (midpoint_us, midpoint_us, meal_id_bytes),
        )
        conn.commit()
    finally:
        conn.close()
    # Engine-minted timestamps are masked, but the API response must match the
    # engine's stored DB microseconds: mutate the create response consistently.
    result = empty_data["sqlite_result"]
    bodies = dict(result.response_bodies)
    meal_body = copy.deepcopy(bodies["meal-create-01"])
    meal_body["created_at"] = _autosi_us(midpoint_us)
    meal_body["updated_at"] = _autosi_us(midpoint_us)
    bodies["meal-create-01"] = meal_body
    modified_result = copy.copy(result)
    modified_result.response_bodies = bodies
    report = _compare_empty_mutated(
        phase6_env, empty_data, mutated, sqlite_result=modified_result
    )
    assert report["counts_equal"] is True
    assert report["checksums_equal"] is True


def test_mutation_c_non_minted_field_change_fails_and_extra_allowlist(
    phase6_env: p.Phase6Context, empty_data: dict[str, Any]
) -> None:
    mutated = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    _mutate_sqlite(
        mutated,
        "UPDATE meals SET notes = 'MUTATED NOTES' WHERE rowid = (SELECT rowid FROM meals LIMIT 1)",
    )
    with pytest.raises(p.CheckFailure, match="meals"):
        _compare_empty_mutated(phase6_env, empty_data, mutated)
    with pytest.raises(p.CheckFailure, match="extra/unmatched"):
        _compare_empty_mutated(
            phase6_env,
            empty_data,
            _fresh_copy(phase6_env, empty_data["empty_sqlite"]),
            extra_allowlist=["meals.name"],
        )


def test_mutation_c_timestamp_invariants_and_ttl(
    phase6_env: p.Phase6Context, empty_data: dict[str, Any]
) -> None:
    # food_logs updated_at < created_at must fail.
    mutated_order = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    _mutate_sqlite(
        mutated_order,
        "UPDATE food_logs SET updated_at = created_at - 1 "
        "WHERE rowid = (SELECT rowid FROM food_logs LIMIT 1)",
    )
    with pytest.raises(p.CheckFailure, match="updated_at < created_at"):
        _compare_empty_mutated(phase6_env, empty_data, mutated_order)

    # Edited log with updated_at == created_at must fail its update step.
    result = empty_data["sqlite_result"]
    edited_step = "log-edit-update-01"
    assert edited_step in result.step_intervals
    edited_id = conn_value = None
    conn = sqlite3.connect(str(empty_data["empty_sqlite"]))
    try:
        # The first edited log id is stored in the capture refs for the plan.
        raw_ref = result.refs.get("log:edited-01")
        if raw_ref:
            edited_id = bytes.fromhex(canonical.canonical_uuid(raw_ref).replace("-", ""))
    finally:
        conn.close()
    if edited_id is None:
        # Fallback: find any food_logs row whose updated_at differs from created_at.
        conn = sqlite3.connect(str(empty_data["empty_sqlite"]))
        try:
            row = conn.execute(
                "SELECT id FROM food_logs WHERE updated_at > created_at LIMIT 1"
            ).fetchone()
            assert row is not None, "expected an edited log row in seed plan"
            edited_id = bytes(row[0])
        finally:
            conn.close()
    mutated_edit = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    conn = sqlite3.connect(str(mutated_edit))
    try:
        conn.execute(
            "UPDATE food_logs SET updated_at = created_at WHERE id = ?", (edited_id,)
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="updated_at|step|provenance"):
        _compare_empty_mutated(phase6_env, empty_data, mutated_edit)

    # created_at swapped across scripted steps must fail provenance/order.
    mutated_swap = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    conn = sqlite3.connect(str(mutated_swap))
    try:
        first = conn.execute(
            "SELECT id, created_at, updated_at FROM food_logs ORDER BY created_at ASC LIMIT 1"
        ).fetchone()
        last = conn.execute(
            "SELECT id, created_at, updated_at FROM food_logs ORDER BY created_at DESC LIMIT 1"
        ).fetchone()
        assert first is not None and last is not None and first[0] != last[0]
        conn.execute(
            "UPDATE food_logs SET created_at = ?, updated_at = ? WHERE id = ?",
            (last[1], last[2], first[0]),
        )
        conn.execute(
            "UPDATE food_logs SET created_at = ?, updated_at = ? WHERE id = ?",
            (first[1], first[2], last[0]),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="outside|order|provenance|created_at"):
        _compare_empty_mutated(phase6_env, empty_data, mutated_swap)

    # API key TTL must match the requested expires_in_days exactly.
    mutated_ttl = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    conn = sqlite3.connect(str(mutated_ttl))
    try:
        row = conn.execute(
            "SELECT id, created_at FROM api_keys WHERE expires_at IS NOT NULL LIMIT 1"
        ).fetchone()
        assert row is not None
        conn.execute(
            "UPDATE api_keys SET expires_at = created_at + ? WHERE id = ?",
            (3650 * p.DAY_US, bytes(row[0])),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="TTL"):
        _compare_empty_mutated(phase6_env, empty_data, mutated_ttl)

    mutated_default_ttl = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    conn = sqlite3.connect(str(mutated_default_ttl))
    try:
        row = conn.execute(
            "SELECT id, created_at FROM api_keys WHERE expires_at IS NULL LIMIT 1"
        ).fetchone()
        assert row is not None
        conn.execute(
            "UPDATE api_keys SET expires_at = created_at + ? WHERE id = ?",
            (p.DAY_US, bytes(row[0])),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="default-TTL|TTL"):
        _compare_empty_mutated(phase6_env, empty_data, mutated_default_ttl)

    # Session TTL: +1 second and seconds-instead-of-microseconds both fail.
    mutated_session = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    _mutate_sqlite(
        mutated_session,
        "UPDATE sessions SET expires_at = expires_at + 1000000 "
        "WHERE rowid = (SELECT rowid FROM sessions LIMIT 1)",
    )
    with pytest.raises(p.CheckFailure, match="sessions"):
        _compare_empty_mutated(phase6_env, empty_data, mutated_session)

    mutated_session_seconds = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    _mutate_sqlite(
        mutated_session_seconds,
        "UPDATE sessions SET expires_at = expires_at / 1000000 "
        "WHERE rowid = (SELECT rowid FROM sessions LIMIT 1)",
    )
    with pytest.raises(p.CheckFailure, match="sessions"):
        _compare_empty_mutated(phase6_env, empty_data, mutated_session_seconds)


def test_mutation_c_token_hint_and_response_body_changes_fail(
    phase6_env: p.Phase6Context, empty_data: dict[str, Any]
) -> None:
    mutated_hint = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    _mutate_sqlite(
        mutated_hint,
        "UPDATE api_keys SET token_hint = 'calco_pat_00000000' "
        "WHERE rowid = (SELECT rowid FROM api_keys LIMIT 1)",
    )
    with pytest.raises(p.CheckFailure, match="token_hint"):
        _compare_empty_mutated(phase6_env, empty_data, mutated_hint)

    result = empty_data["sqlite_result"]
    step_name = "meal-create-01"
    assert step_name in result.response_bodies
    modified_bodies = dict(result.response_bodies)
    modified_body = copy.deepcopy(modified_bodies[step_name])
    modified_body["name"] = "Mutated Response Meal"
    modified_bodies[step_name] = modified_body
    mutated_result = copy.copy(result)
    mutated_result.response_bodies = modified_bodies
    with pytest.raises(p.CheckFailure, match="create response body differs"):
        _compare_empty_mutated(
            phase6_env,
            empty_data,
            _fresh_copy(phase6_env, empty_data["empty_sqlite"]),
            sqlite_result=mutated_result,
        )

    # Create response created_at = null must fail required presence.
    null_bodies = dict(result.response_bodies)
    null_body = copy.deepcopy(null_bodies[step_name])
    null_body["created_at"] = None
    null_bodies[step_name] = null_body
    null_result = copy.copy(result)
    null_result.response_bodies = null_bodies
    with pytest.raises(p.CheckFailure, match="created_at"):
        _compare_empty_mutated(
            phase6_env,
            empty_data,
            _fresh_copy(phase6_env, empty_data["empty_sqlite"]),
            sqlite_result=null_result,
        )

    # Format signature change (Z -> +00:00) fails even though the value is masked.
    format_bodies = dict(result.response_bodies)
    format_body = copy.deepcopy(format_bodies[step_name])
    converted = False
    for key, value in list(format_body.items()):
        if key in ("created_at", "updated_at") and isinstance(value, str) and value.endswith("Z"):
            format_body[key] = value[:-1] + "+00:00"
            converted = True
            break
    assert converted, "expected a Z timestamp in the create response"
    format_bodies[step_name] = format_body
    format_result = copy.copy(result)
    format_result.response_bodies = format_bodies
    with pytest.raises(p.CheckFailure, match="format signatures differ"):
        _compare_empty_mutated(
            phase6_env,
            empty_data,
            _fresh_copy(phase6_env, empty_data["empty_sqlite"]),
            sqlite_result=format_result,
        )

    # API response timestamp truncated to milliseconds (still canonical and
    # inside its step interval) must fail the API-vs-stored-DB microsecond check.
    from datetime import datetime, timezone

    def autosi(dt: datetime) -> str:
        base = dt.strftime("%Y-%m-%dT%H:%M:%S")
        nanos = dt.microsecond * 1000
        if nanos == 0:
            return base + "Z"
        if nanos % 1_000_000 == 0:
            return base + f".{nanos // 1_000_000:03d}Z"
        return base + f".{nanos // 1_000:06d}Z"

    truncation_mutated = False
    for candidate_step in result.executed_steps:
        if candidate_step not in result.response_bodies:
            continue
        candidate_body = result.response_bodies[candidate_step]
        if not isinstance(candidate_body, dict):
            continue
        for key in ("created_at", "updated_at"):
            value = candidate_body.get(key)
            if not isinstance(value, str) or "." not in value or not value.endswith("Z"):
                continue
            parsed = p.validate_api_timestamp_string(value, "candidate")
            if parsed.microsecond % 1000 == 0:
                continue
            truncated_dt = parsed.replace(
                microsecond=(parsed.microsecond // 1000) * 1000
            )
            start, end = result.step_intervals[candidate_step]
            if not (
                p._dt_to_us(start)
                <= p._dt_to_us(truncated_dt)
                <= p._dt_to_us(end)
            ):
                continue
            bodies = dict(result.response_bodies)
            body_copy = copy.deepcopy(candidate_body)
            body_copy[key] = autosi(truncated_dt)
            bodies[candidate_step] = body_copy
            modified = copy.copy(result)
            modified.response_bodies = bodies
            with pytest.raises(
                p.CheckFailure, match="stored DB|precision truncation"
            ):
                _compare_empty_mutated(
                    phase6_env,
                    empty_data,
                    _fresh_copy(phase6_env, empty_data["empty_sqlite"]),
                    sqlite_result=modified,
                )
            truncation_mutated = True
            break
        if truncation_mutated:
            break
    assert truncation_mutated, "no truncated-ms in-interval timestamp candidate found"


def test_mutation_c_intra_step_batch_order_and_equal_timestamps(
    phase6_env: p.Phase6Context, empty_data: dict[str, Any]
) -> None:
    result = empty_data["sqlite_result"]
    batch_step = next(
        name
        for name in result.step_creation_order
        if name.startswith("logs-batch-alex-")
        and len(result.step_creation_order[name]) >= 2
    )
    raw_ids = result.step_creation_order[batch_step][:50]
    assert len(raw_ids) >= 2
    id_bytes = [
        bytes.fromhex(p.canonical.canonical_uuid(raw).replace("-", ""))
        for raw in raw_ids
    ]
    conn = sqlite3.connect(str(empty_data["empty_sqlite"]))
    try:
        rows = {
            bytes(row[0]): (int(row[1]), int(row[2]))
            for row in conn.execute(
                f"SELECT id, created_at, updated_at FROM food_logs WHERE id IN "
                f"({','.join('?' for _ in id_bytes)})",
                id_bytes,
            ).fetchall()
        }
    finally:
        conn.close()
    unedited = [
        id_b for id_b in id_bytes
        if id_b in rows and rows[id_b][0] == rows[id_b][1]
    ]
    assert len(unedited) >= 2, "expected at least two unedited logs in a 50-log batch"
    first_id, second_id = unedited[0], unedited[1]

    swapped = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    conn = sqlite3.connect(str(swapped))
    try:
        first_vals = rows[first_id]
        second_vals = rows[second_id]
        conn.execute(
            "UPDATE food_logs SET created_at = ?, updated_at = ? WHERE id = ?",
            (second_vals[0], second_vals[1], first_id),
        )
        conn.execute(
            "UPDATE food_logs SET created_at = ?, updated_at = ? WHERE id = ?",
            (first_vals[0], first_vals[1], second_id),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="strictly increasing|intra-step"):
        _compare_empty_mutated(phase6_env, empty_data, swapped)

    equal = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    conn = sqlite3.connect(str(equal))
    try:
        first_vals = rows[first_id]
        conn.execute(
            "UPDATE food_logs SET created_at = ?, updated_at = ? WHERE id = ?",
            (first_vals[0], first_vals[1], second_id),
        )
        conn.commit()
    finally:
        conn.close()
    # Per-row Utc::now() has no distinct-microsecond guarantee: equal
    # timestamps in a log batch remain non-decreasing and are accepted (with
    # the API create response matching the engine's stored DB value).
    result = empty_data["sqlite_result"]
    bodies = dict(result.response_bodies)
    batch_body = copy.deepcopy(bodies[batch_step])
    index_by_id = {
        p.canonical.canonical_uuid(raw): idx
        for idx, raw in enumerate(result.step_creation_order[batch_step])
    }
    first_values = rows[first_id]
    first_api_ts = _autosi_us(first_values[0])
    for changed_id in (first_id, second_id):
        item_index = index_by_id[str(__import__("uuid").UUID(bytes=changed_id))]
        batch_body["items"][item_index]["created_at"] = first_api_ts
        batch_body["items"][item_index]["updated_at"] = first_api_ts
    bodies[batch_step] = batch_body
    equal_result = copy.copy(result)
    equal_result.response_bodies = bodies
    equal_report = _compare_empty_mutated(
        phase6_env, empty_data, equal, sqlite_result=equal_result
    )
    assert equal_report["checksums_equal"] is True

    # Swapping timestamps between the two import-commit external products must
    # also fail the byte-order (source, source_id) commit order.
    import_swapped = _fresh_copy(phase6_env, empty_data["empty_sqlite"])
    conn = sqlite3.connect(str(import_swapped))
    try:
        rows_p = conn.execute(
            "SELECT id, created_at, updated_at FROM products "
            "WHERE source = 'OFF' AND source_id IN ('validation-committed-001','validation-committed-002')"
        ).fetchall()
        assert len(rows_p) == 2
        by_source = {str(row[1]): (row[0], row[1], row[2]) for row in rows_p}
        # Query by source_id explicitly.
        prod1 = conn.execute(
            "SELECT id, created_at, updated_at FROM products "
            "WHERE source = 'OFF' AND source_id = 'validation-committed-001'"
        ).fetchone()
        prod2 = conn.execute(
            "SELECT id, created_at, updated_at FROM products "
            "WHERE source = 'OFF' AND source_id = 'validation-committed-002'"
        ).fetchone()
        assert prod1 is not None and prod2 is not None
        conn.execute(
            "UPDATE products SET created_at = ?, updated_at = ? WHERE id = ?",
            (prod2[1], prod2[2], bytes(prod1[0])),
        )
        conn.execute(
            "UPDATE products SET created_at = ?, updated_at = ? WHERE id = ?",
            (prod1[1], prod1[2], bytes(prod2[0])),
        )
        conn.commit()
    finally:
        conn.close()
    with pytest.raises(p.CheckFailure, match="strictly increasing|intra-step|import"):
        _compare_empty_mutated(phase6_env, empty_data, import_swapped)
