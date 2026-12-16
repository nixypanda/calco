from __future__ import annotations

import copy
import io
import json
import urllib.parse
from pathlib import Path
from typing import Any

import pytest

import api_snapshot
from api_snapshot import (
    MASKED_VALUE,
    NormalizationError,
    SeedRefs,
    SnapshotError,
    build_request_specs,
    capture,
    diff_directories,
    main,
    normalize_body,
    normalize_for_request,
    run_diff,
)
from seed_fake_year import (
    DST_FALL,
    DST_SPRING,
    EMPTY_DAY_ALEX,
    EMPTY_DAY_SAM,
    GOAL_AFTER,
    GOAL_BEFORE,
    GOAL_BETWEEN,
    SAM_NORMAL_DAY,
)

GLOBAL_ID = "77777777-7777-4777-8777-777777777777"
CUSTOM_ID = "11111111-1111-4111-8111-111111111111"
EDGE_ZERO_ID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1"
EDGE_TINY_ID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa2"
EDGE_LARGE_ID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa3"
DELETED_PRODUCT_ID = "66666666-6666-4666-8666-666666666666"
REGULAR_MEAL_ID = "22222222-2222-4222-8222-222222222222"
DELETED_MEAL_ID = "33333333-3333-4333-8333-333333333333"
STAGED_IMPORT_ID = "44444444-4444-4444-8444-444444444444"
ERRORED_IMPORT_ID = "55555555-5555-4555-8555-555555555555"
KNOWN_BARCODE = "8901234567890"
LOG_UUID = "88888888-8888-4888-8888-888888888888"


def _write_json(path: Path, value: object) -> None:
    path.write_text(
        json.dumps(value, indent=2, sort_keys=True, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )


def _refs_dict() -> dict[str, Any]:
    return {
        "users": {
            "alex": {
                "username": "alex",
                "password": "pw",
                "api_key": "calco_pat_alex",
                "timezone": "Asia/Kolkata",
            },
            "sam": {
                "username": "sam",
                "password": "pw",
                "api_key": "calco_pat_sam",
                "timezone": "America/Los_Angeles",
            },
            "admin": {
                "username": "admin",
                "password": "pw",
                "api_key": None,
                "timezone": "UTC",
            },
        },
        "refs": {
            "product:custom-07": CUSTOM_ID,
            "product:edge-zero": EDGE_ZERO_ID,
            "product:edge-tiny": EDGE_TINY_ID,
            "product:edge-large": EDGE_LARGE_ID,
            "meal:regular": REGULAR_MEAL_ID,
            "meal:deleted-product": DELETED_MEAL_ID,
            "import:staged": STAGED_IMPORT_ID,
            "import:errors": ERRORED_IMPORT_ID,
            "product:deleted": DELETED_PRODUCT_ID,
            "product:global-sample-1": GLOBAL_ID,
            "barcode:known": KNOWN_BARCODE,
            "search:custom_term": "Validation Custom",
            "search:history_term": "Validation",
            "search:category": "dairy and egg products",
        },
        "dates": {
            "dst_spring": DST_SPRING,
            "dst_fall": DST_FALL,
            "empty_day_alex": EMPTY_DAY_ALEX,
            "empty_day_sam": EMPTY_DAY_SAM,
            "sam_normal_day": SAM_NORMAL_DAY,
            "goal_before": GOAL_BEFORE,
            "goal_between": GOAL_BETWEEN,
            "goal_after": GOAL_AFTER,
        },
    }


def test_normalizer_masks_only_listed_volatile_fields() -> None:
    body = {
        "items": [
            {
                "id": "00000000-0000-0000-0000-000000000001",
                "name": "Primary",
                "token_hint": "calco_pat_abc...",
                "scope": "read",
                "created_at": "2026-01-02T03:04:05.000000Z",
                "expires_at": None,
                "last_used_at": "2026-02-03T04:05:06.000000Z",
            },
            {
                "id": "00000000-0000-0000-0000-000000000002",
                "name": "Second",
                "token_hint": "calco_pat_def...",
                "scope": "read_write",
                "created_at": "2026-01-03T03:04:05.000000Z",
                "expires_at": "2027-01-03T03:04:05.000000Z",
                "last_used_at": None,
            },
        ],
        "unrelated": {"keep": "byte-exact"},
    }

    normalized = normalize_for_request("alex-auth-api-keys", body)
    assert normalized["items"][0]["last_used_at"] == MASKED_VALUE
    assert normalized["items"][1]["last_used_at"] == MASKED_VALUE
    assert normalized["items"][0]["id"] == body["items"][0]["id"]
    assert normalized["items"][0]["token_hint"] == "calco_pat_abc..."
    assert normalized["items"][0]["scope"] == "read"
    assert normalized["items"][0]["created_at"] == "2026-01-02T03:04:05.000000Z"
    assert normalized["items"][0]["expires_at"] is None
    assert normalized["items"][1]["expires_at"] == "2027-01-03T03:04:05.000000Z"
    assert normalized["unrelated"] == {"keep": "byte-exact"}
    # Keys are sorted recursively; arrays keep their order.
    assert list(normalized) == ["items", "unrelated"]
    assert [item["name"] for item in normalized["items"]] == ["Primary", "Second"]

    # The same volatile key name in a response with no allowlist is not masked;
    # it fails loudly instead of being silently masked or dropped.
    with pytest.raises(NormalizationError) as excinfo:
        normalize_for_request("some-other-request", body)
    assert "$.items[0].last_used_at" in str(excinfo.value)


def test_normalizer_fails_loudly_on_unexpected_volatile_field() -> None:
    volatile_keys = [
        "token",
        "access_token",
        "refresh_token",
        "id_token",
        "api_key_hash",
        "password",
        "password_hash",
        "secret",
        "cookie",
        "session_id",
        "last_seen_at",
        "last_used_at",
    ]
    for key in volatile_keys:
        body = {"wrapper": {"rows": [{"ok": 1, key: "do-not-snapshot"}]}}
        with pytest.raises(NormalizationError) as excinfo:
            normalize_body(body, [])
        message = str(excinfo.value)
        assert "$.wrapper.rows[0]." in message
        assert key in message

    # Stale allowlist pointer raises instead of being ignored.
    with pytest.raises(NormalizationError) as excinfo:
        normalize_body(
            {"items": [{"id": "1"}]},
            ["items[*].last_used_at"],
        )
    assert "items[*].last_used_at" in str(excinfo.value)

    # A wildcard over an empty array matches no field -> stale pointer.
    with pytest.raises(NormalizationError) as excinfo:
        normalize_body({"items": []}, ["items[*].last_used_at"])
    assert "items[*].last_used_at" in str(excinfo.value)

    # Unknown non-volatile fields are preserved, never silently dropped.
    normalized = normalize_body({"keep_me": {"unknown_field": 17}}, [])
    assert normalized == {"keep_me": {"unknown_field": 17}}


def test_diff_detects_value_and_type_changes(tmp_path: Path) -> None:
    old_dir = tmp_path / "old"
    new_dir = tmp_path / "new"
    old_dir.mkdir()
    new_dir.mkdir()

    base = {
        "nested": {"amount": "12.5", "count": 3},
        "nullable": None,
        "type_change": 12,
        "items": [{"b": 2, "a": 1}],
    }
    _write_json(old_dir / "req-a.json", base)
    _write_json(
        new_dir / "req-a.json",
        {
            "nested": {"count": 3, "amount": "12.50"},
            "type_change": "12",
            "items": [{"a": 1, "b": 2}],
        },
    )

    lines = diff_directories(old_dir, new_dir)
    output = "\n".join(lines)
    assert any(
        "req-a" in line and "$.nested.amount" in line for line in lines
    ), output
    assert any("req-a" in line and "$.nullable" in line for line in lines), output
    assert any("req-a" in line and "$.type_change" in line for line in lines), output
    assert "12.5" in output and "12.50" in output
    # Object key order difference inside arrays/objects is not a diff.
    assert not any("$.items" in line for line in lines), output

    stream = io.StringIO()
    assert run_diff(old_dir, new_dir, out=stream) == 1
    assert "$.nested.amount" in stream.getvalue()
    assert stream.getvalue() == output + ("\n" if output else "")

    # Identical dirs (modulo object key order/formatting) exit zero, no output.
    identical_old = tmp_path / "identical-old"
    identical_new = tmp_path / "identical-new"
    identical_old.mkdir()
    identical_new.mkdir()
    _write_json(identical_old / "req-a.json", {"a": 1, "b": {"c": 2, "d": 3}})
    _write_json(identical_new / "req-a.json", {"b": {"d": 3, "c": 2}, "a": 1})
    stream = io.StringIO()
    assert run_diff(identical_old, identical_new, out=stream) == 0
    assert stream.getvalue() == ""


def test_diff_detects_array_order_change(tmp_path: Path) -> None:
    cases = [
        ("logs", {"items": [{"id": "a"}, {"id": "b"}]}, {"items": [{"id": "b"}, {"id": "a"}]}),
        (
            "search-results",
            {"items": [{"id": "r1"}, {"id": "r2"}]},
            {"items": [{"id": "r2"}, {"id": "r1"}]},
        ),
        (
            "meal-nutrients",
            {"nutrients": [{"code": "PROTEIN_G"}, {"code": "FAT_G"}]},
            {"nutrients": [{"code": "FAT_G"}, {"code": "PROTEIN_G"}]},
        ),
    ]
    for request_id, old_value, new_value in cases:
        old_dir = tmp_path / f"{request_id}-old"
        new_dir = tmp_path / f"{request_id}-new"
        old_dir.mkdir()
        new_dir.mkdir()
        _write_json(old_dir / f"{request_id}.json", old_value)
        _write_json(new_dir / f"{request_id}.json", new_value)

        lines = diff_directories(old_dir, new_dir)
        assert lines, f"{request_id}: array reorder must be reported"
        assert any(
            request_id in line
            and ("$.items[0]" in line or "$.nutrients[0]" in line)
            for line in lines
        ), "\n".join(lines)
        assert run_diff(old_dir, new_dir, out=io.StringIO()) == 1

    # Object key order alone is not a diff.
    old_dir = tmp_path / "object-order-old"
    new_dir = tmp_path / "object-order-new"
    old_dir.mkdir()
    new_dir.mkdir()
    _write_json(old_dir / "req.json", {"items": [{"b": 2, "a": 1}, {"d": 4, "c": 3}]})
    _write_json(new_dir / "req.json", {"items": [{"a": 1, "b": 2}, {"c": 3, "d": 4}]})
    assert diff_directories(old_dir, new_dir) == []


def test_diff_detects_missing_and_extra_files(tmp_path: Path) -> None:
    old_dir = tmp_path / "old"
    new_dir = tmp_path / "new"
    old_dir.mkdir()
    new_dir.mkdir()
    _write_json(old_dir / "common.json", {"status": 200, "body": {"ok": True}})
    _write_json(new_dir / "common.json", {"status": 200, "body": {"ok": True}})
    _write_json(old_dir / "old-only.json", {"status": 200, "body": {}})
    _write_json(new_dir / "new-only.json", {"status": 200, "body": {}})

    lines = diff_directories(old_dir, new_dir)
    assert any("missing" in line and "old-only" in line for line in lines), lines
    assert any("extra" in line and "new-only" in line for line in lines), lines
    assert run_diff(old_dir, new_dir, out=io.StringIO()) == 1

    # CLI diff exits non-zero; identical dirs exit zero.
    assert main(["diff", str(old_dir), str(new_dir)]) == 1
    same_dir = tmp_path / "same"
    same_dir.mkdir()
    _write_json(same_dir / "common.json", {"status": 200, "body": {"ok": True}})
    assert main(["diff", str(same_dir), str(same_dir)]) == 0


def test_masking_does_not_hide_real_changes(tmp_path: Path) -> None:
    old_body = {
        "items": [
            {
                "id": "id-1",
                "last_used_at": "2026-01-01T00:00:00.000000Z",
                "quantity": {"amount": "12.5", "unit": "g"},
            }
        ]
    }
    new_masked_only = {
        "items": [
            {
                "id": "id-1",
                "last_used_at": "2026-02-02T00:00:00.000000Z",
                "quantity": {"amount": "12.5", "unit": "g"},
            }
        ]
    }
    new_real_change = {
        "items": [
            {
                "id": "id-1",
                "last_used_at": "2026-02-02T00:00:00.000000Z",
                "quantity": {"amount": "12.50", "unit": "g"},
            }
        ]
    }

    allowlist = {"req-api-keys": ("items[*].last_used_at",)}
    old_norm = normalize_for_request(
        "req-api-keys", old_body, allowlist=allowlist
    )
    masked_only_norm = normalize_for_request(
        "req-api-keys", new_masked_only, allowlist=allowlist
    )
    real_change_norm = normalize_for_request(
        "req-api-keys", new_real_change, allowlist=allowlist
    )
    assert old_norm == masked_only_norm
    assert old_norm != real_change_norm

    old_dir = tmp_path / "mask-old"
    new_dir = tmp_path / "mask-new"
    old_dir.mkdir()
    new_dir.mkdir()
    _write_json(old_dir / "req-api-keys.json", old_norm)
    _write_json(new_dir / "req-api-keys.json", masked_only_norm)
    assert diff_directories(old_dir, new_dir) == []
    assert run_diff(old_dir, new_dir, out=io.StringIO()) == 0

    _write_json(new_dir / "req-api-keys.json", real_change_norm)
    lines = diff_directories(old_dir, new_dir)
    assert any(
        "req-api-keys" in line and "$.items[0].quantity.amount" in line
        for line in lines
    ), "\n".join(lines)
    assert run_diff(old_dir, new_dir, out=io.StringIO()) == 1


def test_request_list_invariants() -> None:
    refs_doc = _refs_dict()
    specs = build_request_specs(SeedRefs(refs_doc))
    ids = [spec.id for spec in specs]
    assert len(ids) == len(set(ids))
    assert all(not any(ch.isspace() for ch in request_id) for request_id in ids)
    assert all(
        isinstance(spec.path, str) and spec.path.startswith("/api/")
        for spec in specs
    )
    by_id = {spec.id: spec for spec in specs}

    barcode_paths = [spec.path for spec in specs if "/barcode/" in spec.path]
    assert barcode_paths
    assert all(
        path == f"/api/foods/barcode/{KNOWN_BARCODE}" for path in barcode_paths
    )

    required_kinds = {
        "foods-search-text",
        "foods-search-text-custom-scope",
        "foods-search-text-history-scope",
        "foods-search-category-filter",
        "foods-barcode-known",
        "foods-detail-global",
        "foods-detail-custom",
        "foods-detail-edge-zero",
        "foods-detail-edge-tiny",
        "foods-detail-edge-large",
        "foods-detail-deleted",
        "logs-dst-spring",
        "logs-dst-fall",
        "logs-zero-day",
        "logs-summary",
        "logs-recent-items",
        "logs-latest-slots",
        "logs-last-used",
        "goal-before",
        "goal-between",
        "goal-after",
        "meals-list",
        "meal-detail",
        "meal-nutrients",
        "meal-deleted-detail",
        "meal-deleted-nutrients",
        "nutrition-details-dst-spring",
        "nutrition-details-goal-between",
    }
    for user in ("alex", "sam"):
        user_kinds = {
            spec.id[len(user) + 1 :]
            for spec in specs
            if spec.id.startswith(f"{user}-")
        }
        assert required_kinds <= user_kinds
        for suffix in (
            "foods-search-text",
            "foods-search-text-custom-scope",
            "foods-search-text-history-scope",
            "foods-search-category-filter",
        ):
            assert by_id[f"{user}-{suffix}"].expect_nonempty_items
        custom_query = urllib.parse.parse_qs(
            urllib.parse.urlsplit(
                by_id[f"{user}-foods-search-text-custom-scope"].path
            ).query
        )
        assert custom_query["q"] == [refs_doc["refs"]["search:custom_term"]]
        assert custom_query["scope"] == ["custom"]
        history_query = urllib.parse.parse_qs(
            urllib.parse.urlsplit(
                by_id[f"{user}-foods-search-text-history-scope"].path
            ).query
        )
        assert history_query["q"] == [refs_doc["refs"]["search:history_term"]]
        assert history_query["scope"] == ["history"]
        category_query = urllib.parse.parse_qs(
            urllib.parse.urlsplit(
                by_id[f"{user}-foods-search-category-filter"].path
            ).query
        )
        assert category_query["q"] == [
            f'category:"{refs_doc["refs"]["search:category"]}"'
        ]
        for kind, ref_key in (
            ("foods-detail-edge-zero", "product:edge-zero"),
            ("foods-detail-edge-tiny", "product:edge-tiny"),
            ("foods-detail-edge-large", "product:edge-large"),
        ):
            assert refs_doc["refs"][ref_key] in by_id[f"{user}-{kind}"].path

    assert "sam-logs-normal-day" in by_id
    assert f"log_date={SAM_NORMAL_DAY}" in by_id["sam-logs-normal-day"].path
    assert by_id["sam-logs-normal-day"].auth == "session:sam"


def test_build_request_specs_rejects_missing_required_refs() -> None:
    refs = _refs_dict()
    refs["users"]["sam"]["api_key"] = None
    with pytest.raises(SnapshotError):
        build_request_specs(SeedRefs(refs))

    for date_key in ("empty_day_sam", "sam_normal_day"):
        refs = _refs_dict()
        del refs["dates"][date_key]
        with pytest.raises(SnapshotError):
            build_request_specs(SeedRefs(refs))

    for ref_key in (
        "search:custom_term",
        "search:history_term",
        "search:category",
        "product:edge-zero",
        "product:edge-tiny",
        "product:edge-large",
    ):
        refs = _refs_dict()
        del refs["refs"][ref_key]
        with pytest.raises(SnapshotError):
            build_request_specs(SeedRefs(refs))

    blank_term = _refs_dict()
    blank_term["refs"]["search:custom_term"] = "   "
    with pytest.raises(SnapshotError):
        build_request_specs(SeedRefs(blank_term))

    quoted_category = _refs_dict()
    quoted_category["refs"]["search:category"] = 'bad"category'
    with pytest.raises(SnapshotError):
        build_request_specs(SeedRefs(quoted_category))


class _FakeHeaders:
    def __init__(self, set_cookie: str | None = None) -> None:
        self._set_cookie = set_cookie

    def get_all(self, name: str) -> list[str] | None:
        if name.lower() == "set-cookie" and self._set_cookie:
            return [self._set_cookie]
        return None


def _json_bytes(value: Any) -> bytes:
    return json.dumps(value, sort_keys=True).encode("utf-8")


def _make_fake_transport(
    *,
    fail_status: int | None = None,
    unexpected_status: int | None = None,
    zero_day_items: dict[str, list[dict[str, Any]]] | None = None,
    empty_search: bool = False,
    mcp_content_text: str = '{"z": 1, "a": {"b": 2}}',
):
    calls: list[tuple[str, str, dict[str, str], Any]] = []
    overrides = zero_day_items or {}

    def transport(url: str, method: str, headers: dict[str, str], body: Any):
        parsed = urllib.parse.urlsplit(url)
        path = parsed.path
        query = urllib.parse.parse_qs(parsed.query)
        calls.append((method, path, dict(headers), body))

        if path == "/api/auth/login":
            username = body["username"]
            return (
                200,
                _FakeHeaders(
                    f"calco_session=tok_{username}; HttpOnly; SameSite=Lax; Path=/"
                ),
                _json_bytes({"identity": {}, "profile": None}),
            )
        if fail_status is not None:
            return (
                fail_status,
                _FakeHeaders(),
                _json_bytes(
                    {"error": {"code": "server_error", "message": "boom"}}
                ),
            )
        if unexpected_status is not None:
            return (
                unexpected_status,
                _FakeHeaders(),
                _json_bytes({"error": {"code": "unexpected", "message": "nope"}}),
            )

        if path == "/api/mcp":
            if not headers.get("Authorization"):
                return (
                    401,
                    _FakeHeaders(),
                    _json_bytes(
                        {"error": {"code": "invalid_api_key", "message": "invalid_api_key"}}
                    ),
                )
            assert headers.get("Accept") == "application/json, text/event-stream"
            assert method == "POST" and isinstance(body, dict)
            if body["method"] == "tools/list":
                result = {"tools": [{"name": "search_foods"}]}
            else:
                params = body.get("params")
                if isinstance(params, dict) and params.get("name") == "search_foods":
                    text = json.dumps({"z": 1, "a": 2, "items": [{"id": GLOBAL_ID}]})
                else:
                    text = mcp_content_text
                result = {
                    "isError": False,
                    "structuredContent": {"ok": True},
                    "content": [{"type": "text", "text": text}],
                }
            return (
                200,
                _FakeHeaders(),
                _json_bytes({"jsonrpc": "2.0", "id": body["id"], "result": result}),
            )

        if path.startswith("/api/foods/barcode/"):
            assert path == f"/api/foods/barcode/{KNOWN_BARCODE}", path
            return 200, _FakeHeaders(), _json_bytes({"id": GLOBAL_ID})

        if path == "/api/foods/search":
            items = [] if empty_search else [{"id": GLOBAL_ID}]
            return 200, _FakeHeaders(), _json_bytes({"items": items})

        if path == "/api/auth/api-keys":
            if headers.get("Authorization"):
                return (
                    401,
                    _FakeHeaders(),
                    _json_bytes(
                        {"error": {"code": "unauthorized", "message": "unauthorized"}}
                    ),
                )
            return (
                200,
                _FakeHeaders(),
                _json_bytes(
                    {
                        "items": [
                            {
                                "created_at": "2026-01-02T03:04:05.000000Z",
                                "expires_at": None,
                                "id": "key-1",
                                "last_used_at": "2026-02-03T04:05:06.000000Z",
                                "name": "Seeded",
                                "scope": "read",
                                "token_hint": "calco_pat_abc...",
                            }
                        ]
                    }
                ),
            )

        if path.startswith("/api/imports/"):
            cookie = headers.get("Cookie")
            if cookie == "calco_session=tok_admin":
                payload = {"items": []} if path.endswith("/errors") else {"id": "import-1"}
                return 200, _FakeHeaders(), _json_bytes(payload)
            if cookie:
                return (
                    403,
                    _FakeHeaders(),
                    _json_bytes(
                        {"error": {"code": "forbidden", "message": "Forbidden"}}
                    ),
                )
            return (
                401,
                _FakeHeaders(),
                _json_bytes(
                    {"error": {"code": "unauthorized", "message": "unauthorized"}}
                ),
            )

        if path.startswith("/api/logs"):
            if path == "/api/logs/last-used":
                if not headers.get("Cookie"):
                    return (
                        401,
                        _FakeHeaders(),
                        _json_bytes(
                            {"error": {"code": "unauthorized", "message": "unauthorized"}}
                        ),
                    )
                return 200, _FakeHeaders(), _json_bytes({"items": []})
            if not headers.get("Cookie"):
                return (
                    401,
                    _FakeHeaders(),
                    _json_bytes(
                        {"error": {"code": "unauthorized", "message": "unauthorized"}}
                    ),
                )
            if path == "/api/logs":
                day = query.get("log_date", [""])[0]
                if day in (EMPTY_DAY_ALEX, EMPTY_DAY_SAM):
                    items = copy.deepcopy(overrides.get(day, []))
                else:
                    items = [{"id": LOG_UUID}]
                return (
                    200,
                    _FakeHeaders(),
                    _json_bytes({"items": items, "log_date": day}),
                )
            return 200, _FakeHeaders(), _json_bytes({"items": []})

        if path.startswith("/api/meals/") and DELETED_MEAL_ID in path:
            return (
                404,
                _FakeHeaders(),
                _json_bytes(
                    {"error": {"code": "missing_components", "message": "missing"}}
                ),
            )
        if path == f"/api/foods/{DELETED_PRODUCT_ID}":
            return (
                404,
                _FakeHeaders(),
                _json_bytes(
                    {"error": {"code": "not_found", "message": "product not found"}}
                ),
            )

        return 200, _FakeHeaders(), _json_bytes({"items": []})

    transport.calls = calls  # type: ignore[attr-defined]
    return transport


def test_capture_rejects_5xx_unexpected_status_and_preserves_existing_output(
    tmp_path: Path,
) -> None:
    refs = SeedRefs(_refs_dict())
    out = tmp_path / "snapshot"
    out.mkdir()
    seeded_files = {
        "index.json": '{"old": true}\n',
        "alex-foods-search-text.json": '{"old": true}\n',
        "unrelated.json": '{"keep": true}\n',
    }
    for name, content in seeded_files.items():
        (out / name).write_text(content, encoding="utf-8")
    before = {path.name: path.read_bytes() for path in out.iterdir()}

    for status in (500, 503):
        with pytest.raises(SnapshotError) as excinfo:
            capture(
                "http://127.0.0.1:3101",
                refs,
                out,
                transport=_make_fake_transport(fail_status=status),
            )
        message = str(excinfo.value)
        assert f"server error status {status}" in message
        assert {path.name: path.read_bytes() for path in out.iterdir()} == before

    with pytest.raises(SnapshotError) as excinfo:
        capture(
            "http://127.0.0.1:3101",
            refs,
            out,
            transport=_make_fake_transport(unexpected_status=418),
        )
    message = str(excinfo.value)
    assert "expected status 200" in message and "418" in message
    assert {path.name: path.read_bytes() for path in out.iterdir()} == before


def test_capture_asserts_zero_day_empty_cleans_stale_and_writes_atomically(
    tmp_path: Path,
) -> None:
    refs = SeedRefs(_refs_dict())
    specs = build_request_specs(refs)
    out = tmp_path / "snapshot"
    out.mkdir()
    (out / "alex-foods-search-text.json").write_text(
        '{"stale": true}\n', encoding="utf-8"
    )
    (out / "index.json").write_text('{"stale": true}\n', encoding="utf-8")
    (out / "unrelated.json").write_text('{"keep": true}\n', encoding="utf-8")
    (out / "notes.txt").write_text("preserve me\n", encoding="utf-8")

    transport = _make_fake_transport()
    capture("http://127.0.0.1:3101", refs, out, transport=transport)

    assert (out / "unrelated.json").read_text(encoding="utf-8") == '{"keep": true}\n'
    assert (out / "notes.txt").read_text(encoding="utf-8") == "preserve me\n"
    index = json.loads((out / "index.json").read_text(encoding="utf-8"))
    entries = {entry["id"]: entry for entry in index["requests"]}
    assert [entry["id"] for entry in index["requests"]] == [spec.id for spec in specs]
    assert len(index["requests"]) == len(specs)
    assert index["mask_allowlist"] == {
        "alex-auth-api-keys": ["items[*].last_used_at"],
        "sam-auth-api-keys": ["items[*].last_used_at"],
    }
    rewritten = json.loads(
        (out / "alex-foods-search-text.json").read_text(encoding="utf-8")
    )
    assert "status" in rewritten and "body" in rewritten

    alex_zero = entries["alex-logs-zero-day"]
    sam_zero = entries["sam-logs-zero-day"]
    assert f"log_date={EMPTY_DAY_ALEX}" in alex_zero["path"]
    assert f"log_date={EMPTY_DAY_SAM}" in sam_zero["path"]
    assert (out / "alex-logs-zero-day.json").is_file()
    assert (out / "sam-logs-zero-day.json").is_file()
    alex_body = json.loads((out / "alex-logs-zero-day.json").read_text())
    sam_body = json.loads((out / "sam-logs-zero-day.json").read_text())
    assert alex_body == {
        "body": {"items": [], "log_date": EMPTY_DAY_ALEX},
        "status": 200,
    }
    assert sam_body == {
        "body": {"items": [], "log_date": EMPTY_DAY_SAM},
        "status": 200,
    }

    api_keys = json.loads((out / "alex-auth-api-keys.json").read_text())
    assert api_keys["body"]["items"][0]["last_used_at"] == MASKED_VALUE
    assert api_keys["body"]["items"][0]["token_hint"] == "calco_pat_abc..."

    mcp_call = json.loads(
        (out / "mcp-alex-call-search-foods.json").read_text(encoding="utf-8")
    )
    parsed_text = mcp_call["body"]["result"]["content"][0]["text"]
    assert parsed_text == {"a": 2, "items": [{"id": GLOBAL_ID}], "z": 1}
    assert list(parsed_text) == ["a", "items", "z"]

    expected_statuses = {
        "alex-foods-detail-deleted": 404,
        "alex-meal-deleted-detail": 404,
        "alex-api-key-session-only-route": 401,
        "anonymous-logs-unauthorized": 401,
        "alex-admin-import-forbidden": 403,
        "mcp-anonymous-tools-list-unauthorized": 401,
    }
    for request_id, expected_status in expected_statuses.items():
        assert entries[request_id]["status"] == expected_status
        assert entries[request_id]["expected_status"] == expected_status
    assert diff_directories(out, out) == []
    assert run_diff(out, out, out=io.StringIO()) == 0

    # A zero-log day response with logs fails capture loudly and writes nothing.
    for day, request_id in (
        (EMPTY_DAY_ALEX, "alex-logs-zero-day"),
        (EMPTY_DAY_SAM, "sam-logs-zero-day"),
    ):
        fresh = tmp_path / f"fresh-{request_id}"
        failing = _make_fake_transport(zero_day_items={day: [{"id": LOG_UUID}]})
        with pytest.raises(SnapshotError) as excinfo:
            capture(
                "http://127.0.0.1:3101",
                refs,
                fresh,
                transport=failing,
            )
        assert "zero-log day" in str(excinfo.value)
        assert not fresh.exists()

    # A fresh output directory is produced via temp-dir rename (atomic).
    fresh_ok = tmp_path / "fresh-ok"
    capture(
        "http://127.0.0.1:3101",
        refs,
        fresh_ok,
        transport=_make_fake_transport(),
    )
    assert (fresh_ok / "index.json").is_file()
    assert len(list(fresh_ok.glob("*.json"))) == len(specs) + 1


def test_capture_rejects_empty_search_items(tmp_path: Path) -> None:
    refs = SeedRefs(_refs_dict())
    fresh = tmp_path / "empty-search"
    with pytest.raises(SnapshotError) as excinfo:
        capture(
            "http://127.0.0.1:3101",
            refs,
            fresh,
            transport=_make_fake_transport(empty_search=True),
        )
    assert "search response must have a non-empty items array" in str(excinfo.value)
    assert not fresh.exists()


def test_mcp_content_text_json_is_parsed_and_volatile_scanned(tmp_path: Path) -> None:
    refs = SeedRefs(_refs_dict())
    body = {
        "jsonrpc": "2.0",
        "id": 1,
        "result": {"content": [{"type": "text", "text": "not json"}]},
    }
    assert api_snapshot.parse_mcp_content_text(body) == body

    parsed = api_snapshot.parse_mcp_content_text(
        {
            "jsonrpc": "2.0",
            "id": 1,
            "result": {
                "content": [{"type": "text", "text": '{"z": 1, "a": 2}'}]
            },
        }
    )
    parsed_text = parsed["result"]["content"][0]["text"]
    assert parsed_text == {"z": 1, "a": 2}
    normalized_parsed = normalize_body(parsed, [])
    assert list(normalized_parsed["result"]["content"][0]["text"]) == ["a", "z"]

    fresh = tmp_path / "mcp-volatile"
    with pytest.raises(SnapshotError) as excinfo:
        capture(
            "http://127.0.0.1:3101",
            refs,
            fresh,
            transport=_make_fake_transport(
                mcp_content_text='{"nested": {"token": "leak"}}'
            ),
        )
    message = str(excinfo.value)
    assert "token" in message
    assert "$.result.content[0].text.nested.token" in message
    assert not fresh.exists()


def test_barcode_preflight_before_http_and_forbids_dev_db(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    refs = SeedRefs(_refs_dict())

    for forbidden_url in (
        "postgres://calco:calco@localhost:5432/calco",
        "postgres://calco:calco@localhost:5432/other_db",
        "postgres://calco:calco@localhost:5432/calco_validation?dbname=calco",
        "postgres://calco:calco@localhost:5432/calco_validation#frag",
    ):
        with pytest.raises(SnapshotError):
            api_snapshot.preflight_barcode_local(forbidden_url, KNOWN_BARCODE)

    lookups: list[tuple[str, str]] = []

    def missing(db_url: str, barcode: str) -> bool:
        lookups.append((db_url, barcode))
        return False

    monkeypatch.setattr(api_snapshot, "_lookup_barcode_readonly", missing)
    with pytest.raises(SnapshotError, match="barcode"):
        api_snapshot.preflight_barcode_local(
            "postgres://calco:calco@localhost:5432/calco_validation",
            KNOWN_BARCODE,
        )
    assert lookups == [
        (
            "postgres://calco:calco@localhost:5432/calco_validation",
            KNOWN_BARCODE,
        )
    ]

    transport_calls: list[tuple[Any, ...]] = []

    def never_called(*args: Any, **kwargs: Any):
        transport_calls.append(args)
        raise AssertionError("HTTP transport must not run before barcode preflight")

    out = tmp_path / "preflight-failed"
    with pytest.raises(SnapshotError, match="barcode"):
        capture(
            "http://127.0.0.1:3101",
            refs,
            out,
            db_url="postgres://calco:calco@localhost:5432/calco_validation",
            transport=never_called,
        )
    assert transport_calls == []
    assert not out.exists()

    monkeypatch.setattr(api_snapshot, "_lookup_barcode_readonly", lambda db, bc: True)
    api_snapshot.preflight_barcode_local(
        "postgres://calco:calco@localhost:5432/calco_validation", KNOWN_BARCODE
    )
