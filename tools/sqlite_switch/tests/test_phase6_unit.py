"""Fast unit tests for Phase 6 helpers (no backend/DB services needed)."""

from __future__ import annotations

import copy
import json
import sqlite3
import tempfile
from pathlib import Path
from typing import Any

import pytest

import api_snapshot
import seed_fake_year as sf
from api_snapshot import NormalizationError, SnapshotError
from checks import phase6_after as p

REPO_ROOT = Path(__file__).resolve().parents[3]
SEED_REFS_PATH = REPO_ROOT / "data" / "validation" / "seed_refs.json"
GOLDEN_UUID = "22222222-2222-4222-8222-222222222222"
NEW_UUID = "11111111-1111-4111-8111-111111111111"


def _make_minimal_sqlite(
    directory: Path,
    *,
    migrations: list[tuple[int, int]] | None = None,
    include_migrations_table: bool = True,
    products: list[tuple[str, int | None]] | None = None,
) -> Path:
    path = directory / "preflight.db"
    conn = sqlite3.connect(str(path))
    try:
        if include_migrations_table:
            conn.execute(
                "CREATE TABLE _sqlx_migrations (version INTEGER NOT NULL, success INTEGER NOT NULL)"
            )
            conn.executemany(
                "INSERT INTO _sqlx_migrations (version, success) VALUES (?, ?)",
                migrations if migrations is not None else [(1, 1)],
            )
        conn.execute("CREATE TABLE products (barcode TEXT, deleted_at INTEGER)")
        conn.executemany(
            "INSERT INTO products (barcode, deleted_at) VALUES (?, ?)",
            products if products is not None else [("known-barcode", None), ("deleted", 1)],
        )
        conn.commit()
    finally:
        conn.close()
    return path


def test_sqlite_path_guard_rejects_unsafe_and_missing_paths() -> None:
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="phase6-unit-") as root:
        root_path = Path(root)
        db_path = _make_minimal_sqlite(root_path)
        assert api_snapshot.validate_sqlite_db_path(db_path) == Path(
            str(db_path.resolve())
        )

        bad_paths = [
            "relative.db",
            ":memory:",
            "file:/tmp/foo.db?mode=ro",
            f"{db_path}?mode=ro",
            f"{db_path}#frag",
            f"{root_path}/missing.db",
            str(REPO_ROOT / "AGENTS.md"),
            str(REPO_ROOT / "data" / "validation" / "golden" / "fake.db"),
        ]
        for bad in bad_paths:
            with pytest.raises(SnapshotError):
                api_snapshot.validate_sqlite_db_path(bad)


def test_sqlite_preflight_requires_migrations_v1_and_known_barcode() -> None:
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="phase6-unit-") as root:
        root_path = Path(root)
        good = _make_minimal_sqlite(root_path)
        api_snapshot.preflight_barcode_local_sqlite(good, "known-barcode")
        with pytest.raises(SnapshotError, match="barcode"):
            api_snapshot.preflight_barcode_local_sqlite(good, "unknown-barcode")
        with pytest.raises(SnapshotError, match="barcode"):
            api_snapshot.preflight_barcode_local_sqlite(good, "deleted")

        (root_path / "a").mkdir()
        missing_table = _make_minimal_sqlite(
            root_path / "a", include_migrations_table=False
        )
        with pytest.raises(SnapshotError, match="_sqlx_migrations"):
            api_snapshot.preflight_barcode_local_sqlite(missing_table, "known-barcode")

        (root_path / "b").mkdir()
        wrong_version = _make_minimal_sqlite(root_path / "b", migrations=[(2, 1)])
        with pytest.raises(SnapshotError, match="_sqlx_migrations"):
            api_snapshot.preflight_barcode_local_sqlite(wrong_version, "known-barcode")

        (root_path / "c").mkdir()
        failed_migration = _make_minimal_sqlite(root_path / "c", migrations=[(1, 0)])
        with pytest.raises(SnapshotError, match="_sqlx_migrations"):
            api_snapshot.preflight_barcode_local_sqlite(failed_migration, "known-barcode")


def test_capture_sqlite_preflight_refuses_before_http_and_cli_is_exclusive(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="phase6-unit-") as root:
        root_path = Path(root)
        good = _make_minimal_sqlite(root_path)
        refs_doc = json.loads(SEED_REFS_PATH.read_text(encoding="utf-8"))
        refs_doc["refs"]["barcode:known"] = "unknown-barcode"
        refs_path = root_path / "refs-unknown.json"
        refs_path.write_text(json.dumps(refs_doc), encoding="utf-8")
        refs = api_snapshot.SeedRefs(refs_doc)

        calls: list[Any] = []

        def never_called(*args: Any, **kwargs: Any) -> Any:
            calls.append((args, kwargs))
            raise AssertionError("HTTP transport must not run after refused preflight")

        out = root_path / "out-refused"
        with pytest.raises(SnapshotError, match="barcode"):
            api_snapshot.capture(
                "http://127.0.0.1:3102",
                refs,
                out,
                sqlite_db=good,
                transport=never_called,
            )
        assert calls == []
        assert not out.exists()

        with pytest.raises(SnapshotError, match="mutually exclusive"):
            api_snapshot.capture(
                "http://127.0.0.1:3102",
                refs,
                out,
                db_url="postgres://calco:calco@localhost:5432/calco_validation",
                sqlite_db=good,
                transport=never_called,
            )
        assert calls == []

        # CLI --sqlite-db unknown barcode refuses via preflight before HTTP.
        rc = api_snapshot.main(
            [
                "capture",
                "--base-url",
                "http://127.0.0.1:3102",
                "--refs",
                str(refs_path),
                "--out",
                str(out),
                "--sqlite-db",
                str(good),
            ]
        )
        assert rc == 1
        assert "barcode" in capsys.readouterr().err
        assert not out.exists()

        # --db-url and --sqlite-db are mutually exclusive at CLI parse time.
        with pytest.raises(SystemExit) as excinfo:
            api_snapshot.main(
                [
                    "capture",
                    "--base-url",
                    "http://127.0.0.1:3102",
                    "--refs",
                    str(refs_path),
                    "--out",
                    str(out),
                    "--db-url",
                    "postgres://calco:calco@localhost:5432/calco_validation",
                    "--sqlite-db",
                    str(good),
                ]
            )
        assert excinfo.value.code == 2


def _autosi(dt: Any) -> str:
    base = dt.strftime("%Y-%m-%dT%H:%M:%S")
    nanos = dt.microsecond * 1000
    if nanos == 0:
        return base + "Z"
    if nanos % 1_000_000 == 0:
        return base + f".{nanos // 1_000_000:03d}Z"
    return base + f".{nanos // 1_000:06d}Z"


def _sample_body() -> dict[str, Any]:
    return {
        "items": [
            {
                "id": GOLDEN_UUID,
                "created_at": "2026-01-01T00:00:00.000001Z",
                "updated_at": "2026-01-02T00:00:00.000002Z",
                "quantity": {"amount": "1", "unit": "g"},
            },
            {
                "id": NEW_UUID,
                "created_at": "2026-12-16T20:00:00.000001Z",
                "updated_at": "2026-12-16T20:00:00.000002Z",
                "quantity": {"amount": "150", "unit": "g"},
            },
        ]
    }


def test_ledger_normalizer_masks_only_ledger_object_timestamps() -> None:
    uuid_tokens = {NEW_UUID: "<log:new>"}
    body = _sample_body()
    normalized, masks, audit = p.normalize_write_response_body(
        "write-test", body, uuid_tokens, golden_uuids={GOLDEN_UUID}
    )
    assert masks == ["/items/1/created_at", "/items/1/updated_at"]
    assert audit["ledger_backed"] == masks
    assert audit["ledger_mask_sources"] == {
        "/items/1/created_at": NEW_UUID,
        "/items/1/updated_at": NEW_UUID,
    }
    assert "golden_masks" not in audit
    assert normalized["items"][0]["id"] == GOLDEN_UUID
    assert normalized["items"][0]["created_at"] == "2026-01-01T00:00:00.000001Z"
    assert normalized["items"][0]["updated_at"] == "2026-01-02T00:00:00.000002Z"
    assert normalized["items"][1]["id"] == "<log:new>"
    assert normalized["items"][1]["created_at"] == "<masked>"
    assert normalized["items"][1]["updated_at"] == "<masked>"

    # Changing only the minted row's timestamps normalizes identically.
    changed_new = copy.deepcopy(body)
    changed_new["items"][1]["created_at"] = "2026-12-17T00:00:00.000001Z"
    changed_new["items"][1]["updated_at"] = "2026-12-17T00:00:00.000002Z"
    normalized_changed, masks_changed, _ = p.normalize_write_response_body(
        "write-test", changed_new, uuid_tokens, golden_uuids={GOLDEN_UUID}
    )
    assert masks_changed == masks
    assert normalized_changed == normalized

    # A golden-row timestamp change is NOT masked and remains a visible diff.
    changed_golden = copy.deepcopy(body)
    changed_golden["items"][0]["created_at"] = "2026-01-02T00:00:00.000001Z"
    normalized_golden, _, _ = p.normalize_write_response_body(
        "write-test", changed_golden, uuid_tokens, golden_uuids={GOLDEN_UUID}
    )
    assert normalized_golden["items"][0]["created_at"] == "2026-01-02T00:00:00.000001Z"
    assert normalized_golden != normalized


def test_ledger_provenance_keeps_golden_ids_raw_and_refuses_golden_tokenization() -> None:
    refs = api_snapshot.SeedRefs.from_file(SEED_REFS_PATH)
    client = p.WriteRoundClient(
        "http://127.0.0.1:3102",
        refs,
        engine="unit",
        golden_uuids={GOLDEN_UUID},
    )
    client._record_ids(
        "login-alex",
        {
            "identity": {"id": GOLDEN_UUID},
            "profile": {"id": GOLDEN_UUID},
            "created": {"id": NEW_UUID},
        },
    )
    assert client.ledger == {"login-alex#$.created.id": NEW_UUID}
    assert GOLDEN_UUID not in client.ledger.values()
    with pytest.raises(p.CheckFailure, match="golden"):
        client.assign_logical("log:golden", GOLDEN_UUID)

    # A normalizer passed a ledger containing a golden UUID refuses loudly.
    with pytest.raises(NormalizationError, match="golden"):
        p.normalize_write_response_body(
            "write-test",
            {"items": [{"id": GOLDEN_UUID, "created_at": "2026-01-01T00:00:00Z"}]},
            {GOLDEN_UUID: "<leaked:golden>"},
            golden_uuids={GOLDEN_UUID},
        )


def test_api_timestamp_format_precision_validation() -> None:
    assert p.validate_api_timestamp_string("2026-12-16T20:00:00Z", "ctx")
    assert p.validate_api_timestamp_string("2026-12-16T20:00:00.123Z", "ctx")
    assert p.validate_api_timestamp_string("2026-12-16T20:00:00.123456Z", "ctx")
    assert p.validate_api_timestamp_string(
        "2026-12-16T20:00:00.123456789Z", "ctx"
    )
    for bad in (
        "2026-12-16T20:00:00.1Z",
        "2026-12-16T20:00:00.1234Z",
        "2026-12-16T20:00:00.123000000Z",
        "2026-12-16T20:00:00.123000+00:00",
        "2026-12-16T20:00:00+05:00",
        "2026-12-16 20:00:00Z",
        "1765915200",
    ):
        with pytest.raises(p.CheckFailure):
            p.validate_api_timestamp_string(bad, "ctx")


def test_normalizer_validates_step_interval_and_api_key_ttl() -> None:
    t0 = p._utc_now()
    t1 = t0 + p.timedelta(seconds=1)
    result = p.WriteRoundResult(
        engine="unit",
        ledger={"api_key:unit": NEW_UUID},
        steps=[],
        side_effects={},
        secret_replacements={},
        started_at=t0,
        finished_at=t1,
        step_intervals={"create-key": (t0, t1)},
        uuid_actions={NEW_UUID: {"created": ["create-key"]}},
        api_key_expiry_days={"<api_key:unit>": 30},
    )
    created = t0 + p.timedelta(microseconds=500_000)
    expires = created + p.timedelta(days=30)
    body = {
        "id": NEW_UUID,
        "created_at": _autosi(created),
        "expires_at": _autosi(expires),
        "last_used_at": None,
    }
    normalized, masks, audit = p.normalize_write_response_body(
        "create-key", body, {NEW_UUID: "<api_key:unit>"}, result=result
    )
    assert masks == ["/created_at", "/expires_at"]
    assert audit["ttl_checks"] == 1
    assert normalized["expires_at"] == "<masked>"
    # Null timestamps never turn into <masked>; they stay null with a null format signature.
    assert normalized["last_used_at"] is None
    assert audit["timestamp_formats"]["/last_used_at"] == "null"
    assert audit["timestamp_formats"]["/created_at"].startswith(("Z:", "+00:00:"))

    bad_ttl = copy.deepcopy(body)
    bad_ttl["expires_at"] = _autosi(created + p.timedelta(days=1))
    with pytest.raises(NormalizationError, match="TTL"):
        p.normalize_write_response_body(
            "create-key", bad_ttl, {NEW_UUID: "<api_key:unit>"}, result=result
        )

    outside = copy.deepcopy(body)
    outside["created_at"] = _autosi(t1 + p.timedelta(seconds=5))
    outside["expires_at"] = _autosi(t1 + p.timedelta(days=30, seconds=5))
    with pytest.raises(NormalizationError, match="outside|provenance"):
        p.normalize_write_response_body(
            "create-key", outside, {NEW_UUID: "<api_key:unit>"}, result=result
        )


def test_ledger_normalizer_rejects_extra_golden_and_expanded_masks() -> None:
    uuid_tokens = {NEW_UUID: "<log:new>"}
    body = _sample_body()
    # Add a mask on a golden row -> rejected.
    with pytest.raises(NormalizationError, match="minimal ledger-backed"):
        p.normalize_write_response_body(
            "write-test",
            body,
            uuid_tokens,
            extra_masks=["/items/0/created_at"],
            golden_uuids={GOLDEN_UUID},
        )
    with pytest.raises(NormalizationError, match="minimal ledger-backed"):
        p.normalize_write_response_body(
            "write-test",
            body,
            uuid_tokens,
            extra_masks=["/items/0/updated_at"],
            golden_uuids={GOLDEN_UUID},
        )
    # Expanding masking to hide a non-timestamp domain change on a ledger row.
    with pytest.raises(NormalizationError, match="minimal ledger-backed"):
        p.normalize_write_response_body(
            "write-test",
            body,
            uuid_tokens,
            extra_masks=["/items/1/quantity/amount"],
            golden_uuids={GOLDEN_UUID},
        )
    # Stale/unmatched extra pointer.
    with pytest.raises(NormalizationError, match="stale mask pointer"):
        p.normalize_write_response_body(
            "write-test",
            body,
            uuid_tokens,
            extra_masks=["/items/9/created_at"],
            golden_uuids={GOLDEN_UUID},
        )


def test_ledger_normalizer_side_effect_mask_and_value_replacements() -> None:
    body = {
        "items": [
            {
                "id": GOLDEN_UUID,
                "last_used_at": "2026-12-10T00:00:00Z",
                "created_at": "2026-11-01T00:00:00Z",
            },
            {
                "id": NEW_UUID,
                "last_used_at": None,
                "created_at": "2026-12-16T20:00:00.000001Z",
                "expires_at": "2027-01-15T20:00:00.000001Z",
                "token_hint": "calco_pat_abc123",
            },
        ]
    }
    normalized, masks, audit = p.normalize_write_response_body(
        "alex-auth-api-keys",
        body,
        {NEW_UUID: "<api_key:new>"},
        value_replacements={"calco_pat_abc123": "<api_key:new.token_hint>"},
        golden_uuids={GOLDEN_UUID},
    )
    assert "/items/1/created_at" in masks
    assert "/items/1/expires_at" in masks
    assert "items[*].last_used_at" in masks
    assert audit["side_effect"] == ["items[*].last_used_at"]
    assert normalized["items"][0]["last_used_at"] == "<masked>"
    # Golden item's created_at is never masked.
    assert normalized["items"][0]["created_at"] == "2026-11-01T00:00:00Z"
    assert normalized["items"][1]["last_used_at"] is None
    assert audit["timestamp_formats"]["/items/1/last_used_at"] == "null"
    assert audit["timestamp_formats"]["/items/0/last_used_at"] == "Z:seconds"
    assert normalized["items"][1]["created_at"] == "<masked>"
    assert normalized["items"][1]["expires_at"] == "<masked>"
    assert normalized["items"][1]["token_hint"] == "<api_key:new.token_hint>"

    # A golden object on an unrelated request keeps its timestamp raw (no mask).
    raw_golden, raw_masks, raw_audit = p.normalize_write_response_body(
        "write-other",
        {"items": [{"id": GOLDEN_UUID, "created_at": "2026-01-01T00:00:00Z"}]},
        {},
        golden_uuids={GOLDEN_UUID},
    )
    assert raw_masks == []
    assert raw_audit["side_effect"] == []
    assert raw_golden["items"][0]["created_at"] == "2026-01-01T00:00:00Z"


def test_ledger_normalizer_natural_key_goal_timestamps() -> None:
    body = {
        "requested_date": "2026-12-17",
        "effective_from": "2026-12-17",
        "source": "saved",
        "created_at": "2026-12-16T20:00:00Z",
    }
    normalized, masks, _audit = p.normalize_write_response_body(
        "write-goal-today", body, {}
    )
    assert masks == ["/created_at"]
    assert normalized["created_at"] == "<masked>"


def _numeric_result(
    *,
    steps: list[str],
    actions: dict[str, list[str]],
    extra_intervals: dict[str, tuple[Any, Any]] | None = None,
    ttl: dict[str, int | None] | None = None,
) -> tuple[p.WriteRoundResult, dict[str, Any]]:
    base = p._utc_now()
    intervals: dict[str, tuple[Any, Any]] = {}
    for index, name in enumerate(steps):
        start = base + p.timedelta(seconds=index * 2)
        intervals[name] = (start, start + p.timedelta(milliseconds=500))
    if extra_intervals:
        intervals.update(extra_intervals)
    result = p.WriteRoundResult(
        engine="unit",
        ledger={"api_key:unit": NEW_UUID},
        steps=[{"name": name} for name in steps],
        side_effects={},
        secret_replacements={},
        started_at=base,
        finished_at=base + p.timedelta(seconds=max(1, len(steps) * 2)),
        step_intervals=intervals,
        uuid_actions={NEW_UUID: actions},
        api_key_expiry_days=ttl or {},
    )
    return result, intervals


def test_required_or_optional_null_timestamp_validation_and_sentinel() -> None:
    result, intervals = _numeric_result(
        steps=["create", "use"],
        actions={"created": ["create"]},
        ttl={},
    )
    create_start, create_end = intervals["create"]
    created = create_start + p.timedelta(milliseconds=250)
    # PUT response updated_at = null must fail required presence.
    put_body = {
        "id": NEW_UUID,
        "created_at": _autosi(created),
        "updated_at": None,
    }
    with pytest.raises(NormalizationError, match="updated_at"):
        p.normalize_write_response_body(
            "put-response", put_body, {NEW_UUID: "<log:unit>"}, result=result
        )
    # Create response created_at = null must fail required presence.
    with pytest.raises(NormalizationError, match="created_at"):
        p.normalize_write_response_body(
            "create-response",
            {"id": NEW_UUID, "created_at": None, "updated_at": _autosi(created)},
            {NEW_UUID: "<log:unit>"},
            result=result,
        )
    # Optional null stays distinct from a real masked timestamp.
    null_body = {"id": NEW_UUID, "created_at": _autosi(created), "last_used_at": None}
    null_norm, null_masks, null_audit = p.normalize_write_response_body(
        "get-null", null_body, {NEW_UUID: "<api_key:unit>"}, result=result
    )
    assert null_norm["last_used_at"] is None
    assert "/last_used_at" not in null_masks
    with_value_result, value_intervals = _numeric_result(
        steps=["create", "use"],
        actions={"created": ["create"], "last_used": ["use"]},
        ttl={},
    )
    use_start, use_end = value_intervals["use"]
    used_at = use_start + p.timedelta(milliseconds=250)
    value_norm, value_masks, value_audit = p.normalize_write_response_body(
        "get-value",
        {
            "id": NEW_UUID,
            "created_at": _autosi(created),
            "last_used_at": _autosi(used_at),
        },
        {NEW_UUID: "<api_key:unit>"},
        result=with_value_result,
    )
    assert value_norm["last_used_at"] == "<masked>"
    assert "/last_used_at" in value_masks
    assert null_norm["last_used_at"] != value_norm["last_used_at"]
    assert null_audit["timestamp_formats"]["/last_used_at"] == "null"
    assert value_audit["timestamp_formats"]["/last_used_at"].startswith("Z:")


def test_last_used_at_must_be_in_latest_eligible_key_use_step() -> None:
    # Eligible refresh candidates normally contain only the latest eligible
    # refresh step (first use, or a refresh after a >=60s gap).
    result, intervals = _numeric_result(
        steps=["create", "use-1", "use-2"],
        actions={"created": ["create"], "last_used": ["use-2"]},
        ttl={},
    )
    create_start, _ = intervals["create"]
    created = create_start + p.timedelta(milliseconds=10)
    use1_start, _ = intervals["use-1"]
    use2_start, _ = intervals["use-2"]
    stale_value = _autosi(use1_start + p.timedelta(milliseconds=10))
    latest_value = _autosi(use2_start + p.timedelta(milliseconds=10))
    # Stale last_used_at (not in latest eligible step) fails.
    with pytest.raises(NormalizationError, match="outside|provenance"):
        p.normalize_write_response_body(
            "get-key",
            {
                "id": NEW_UUID,
                "created_at": _autosi(created),
                "last_used_at": stale_value,
            },
            {NEW_UUID: "<api_key:unit>"},
            result=result,
        )
    # Value in latest eligible step passes.
    ok_norm, _, _ = p.normalize_write_response_body(
        "get-key",
        {
            "id": NEW_UUID,
            "created_at": _autosi(created),
            "last_used_at": latest_value,
        },
        {NEW_UUID: "<api_key:unit>"},
        result=result,
    )
    assert ok_norm["last_used_at"] == "<masked>"

    # Straddling the 60s boundary records both previous and current eligible
    # steps, and either value is accepted.
    ambiguous_result, ambiguous_intervals = _numeric_result(
        steps=["create", "use-1", "use-2"],
        actions={"created": ["create"], "last_used": ["use-1", "use-2"]},
        ttl={},
    )
    amb_created = ambiguous_intervals["create"][0] + p.timedelta(milliseconds=10)
    amb_use1 = ambiguous_intervals["use-1"][0] + p.timedelta(milliseconds=10)
    amb_use2 = ambiguous_intervals["use-2"][0] + p.timedelta(milliseconds=10)
    for value in (_autosi(amb_use1), _autosi(amb_use2)):
        norm, _, _ = p.normalize_write_response_body(
            "get-key",
            {
                "id": NEW_UUID,
                "created_at": _autosi(amb_created),
                "last_used_at": value,
            },
            {NEW_UUID: "<api_key:unit>"},
            result=ambiguous_result,
        )
        assert norm["last_used_at"] == "<masked>"


def test_api_timestamp_must_equal_engine_stored_db_microseconds() -> None:
    from datetime import datetime, timezone

    created = datetime(2026, 12, 16, 20, 0, 0, 123456, tzinfo=timezone.utc)
    start = created - p.timedelta(milliseconds=100)
    end = created + p.timedelta(milliseconds=400)
    result = p.WriteRoundResult(
        engine="unit",
        ledger={"log:unit": NEW_UUID},
        steps=[{"name": "create"}],
        side_effects={},
        secret_replacements={},
        started_at=start,
        finished_at=end,
        step_intervals={"create": (start, end)},
        uuid_actions={NEW_UUID: {"created": ["create"], "updated": ["create"]}},
    )
    db_values = {
        NEW_UUID: {"created_at": p._dt_to_us(created), "updated_at": p._dt_to_us(created)}
    }
    body = {
        "id": NEW_UUID,
        "created_at": _autosi(created),
        "updated_at": _autosi(created),
    }
    norm, _, _ = p.normalize_write_response_body(
        "create", body, {NEW_UUID: "<log:unit>"}, result=result,
        db_timestamp_values=db_values,
    )
    assert norm["created_at"] == "<masked>"
    # Truncate API timestamp to milliseconds (still canonical and inside the
    # step interval, but different from stored DB microseconds): must fail.
    truncated = created.replace(microsecond=(created.microsecond // 1000) * 1000)
    bad = {
        "id": NEW_UUID,
        "created_at": _autosi(truncated),
        "updated_at": _autosi(truncated),
    }
    with pytest.raises(NormalizationError, match="stored DB|precision truncation"):
        p.normalize_write_response_body(
            "create", bad, {NEW_UUID: "<log:unit>"}, result=result,
            db_timestamp_values=db_values,
        )


def test_timestamp_format_signature_differs_even_when_masked() -> None:
    result, intervals = _numeric_result(
        steps=["create"], actions={"created": ["create"]}, ttl={}
    )
    start, _ = intervals["create"]
    created = start + p.timedelta(milliseconds=100)
    z_value = _autosi(created)
    offset_value = z_value[:-1] + "+00:00" if z_value.endswith("Z") else z_value
    assert offset_value != z_value
    z_norm, _, z_audit = p.normalize_write_response_body(
        "fmt-z",
        {"id": NEW_UUID, "created_at": z_value},
        {NEW_UUID: "<log:unit>"},
        result=result,
    )
    o_norm, _, o_audit = p.normalize_write_response_body(
        "fmt-offset",
        {"id": NEW_UUID, "created_at": offset_value},
        {NEW_UUID: "<log:unit>"},
        result=result,
    )
    assert z_norm == o_norm == {"id": "<log:unit>", "created_at": "<masked>"}
    assert z_audit["timestamp_formats"]["/created_at"].startswith("Z:")
    assert o_audit["timestamp_formats"]["/created_at"].startswith("+00:00:")
    assert z_audit["timestamp_formats"] != o_audit["timestamp_formats"]


def test_cleanup_temp_root_reports_removal_failure(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    temp_root = tmp_path / "temp-root"
    temp_root.mkdir()
    ctx = p.Phase6Context(
        validation_url=p.DEFAULT_VALIDATION_DB_URL,
        dev_url=p.DEFAULT_DEV_DB_URL,
        pg_backend_url=p.PG_BACKEND_URL,
        sqlite_backend_url=p.SQLITE_BACKEND_URL,
        golden_dir=Path("/tmp/golden"),
        manifest_path=Path("/tmp/manifest.json"),
        dump_path=Path("/tmp/golden.dump"),
        seed_refs_path=Path("/tmp/seed_refs.json"),
        temp_root=temp_root,
    )
    monkeypatch.setattr(p, "require_port_closed", lambda _url: None)

    def fail_rmtree(_path: Any, *args: Any, **kwargs: Any) -> None:
        raise OSError("rmtree boom")

    monkeypatch.setattr(p.shutil, "rmtree", fail_rmtree)
    with pytest.raises(OSError, match="rmtree boom"):
        p._cleanup_temp_root(ctx)


def test_allowlist_reason_distinguishes_new_key_last_used_at() -> None:
    assert "golden-row change" in p._allowlist_reason(
        "api_keys", "2efbdb9c-3586-4134-9e1e-2a64ef887f6b", "last_used_at"
    )
    assert "engine-minted timestamp" in p._allowlist_reason(
        "api_keys", "<api_key:write-active>", "last_used_at"
    )


def test_rewrite_empty_plan_globals_only_rewrites_global_refs() -> None:
    original = sf.build_plan(sf.DEFAULT_SEED)
    original_json = [sf.step_canonical_json(step) for step in original]
    rewritten = p.rewrite_empty_plan_globals(copy.deepcopy(original))
    assert [sf.step_canonical_json(step) for step in original] == original_json
    assert len(rewritten) == len(original)
    for old_step, new_step in zip(original, rewritten):
        assert new_step.name == old_step.name
        assert new_step.method == old_step.method
        assert new_step.auth == old_step.auth
        assert new_step.captures == old_step.captures
        assert new_step.sql == old_step.sql
        assert new_step.expect_status == old_step.expect_status
        for text in json.dumps([new_step.path, new_step.body], ensure_ascii=False).split('"'):
            assert "global-sample" not in text
    http_steps = [step for step in rewritten if not step.is_sql]
    assert http_steps
    assert all(step.expect_status is not None for step in http_steps)
    # Product create steps still target custom products only and no global refs remain.
    rewritten_blob = json.dumps(
        [sf.step_canonical_json(step) for step in rewritten], ensure_ascii=False
    )
    original_blob = json.dumps(
        [sf.step_canonical_json(step) for step in original], ensure_ascii=False
    )
    assert "product:global-sample-" not in rewritten_blob
    for index in range(1, 7):
        expected = f"@product:custom-{index:02d}"
        glob = f"@product:global-sample-{index}"
        assert rewritten_blob.count(expected) == (
            original_blob.count(expected) + original_blob.count(glob)
        )
