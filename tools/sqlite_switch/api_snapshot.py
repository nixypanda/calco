#!/usr/bin/env python3
"""Capture, normalize, and diff CalCo API snapshots for the SQLite switch.

Usage:
    python api_snapshot.py capture --base-url URL --refs REFS_JSON --out DIR \
        [--db-url VALIDATION_DB_URL]
    python api_snapshot.py diff OLD_DIR NEW_DIR

Capture logs in through ``POST /api/auth/login`` for browser-session requests
and uses the user's API key as ``Authorization: Bearer`` for MCP requests at the
exact ``/api/mcp`` path. Every request in the fixed request list is written to
``<out>/<request-id>.json`` as ``{"status": <int>, "body": <normalized body>}``;
``<out>/index.json`` records the resolved request list, statuses, and mask
allowlist. Normalization masks only explicit per-request JSON-pointer masks
(supporting ``[*]``), fails loudly on unlisted volatile-looking keys and stale
pointers, sorts object keys, and never sorts arrays. Capture asserts that the
alex and sam zero-log day responses have empty ``items`` arrays.

Capture creates DB side effects through the API: each session login inserts a
session row, and API-key authentication (MCP) may bump ``api_keys.last_used_at``
(which is masked in the API-key list request). Manifest checksum verification
must therefore happen BEFORE capture, or after a fresh ``validation-load``.
The backend base URL is validated by ``db_guard.require_validation_backend``:
only plain ``http`` on ``127.0.0.1``/``localhost`` with an explicit port other
than ``3001`` is accepted (no userinfo/path/query/fragment). The backend's
health/version endpoints do not expose the database name, so database identity
is enforced by the validated loopback/port guard rather than an HTTP probe.

Capture writes only snapshot artifacts: it stages the complete output in a
temporary sibling directory and atomically replaces/updates ``--out``; existing
files named after known request ids and ``index.json`` in ``--out`` are replaced
or removed, while unrelated files are preserved. A failed capture leaves any
existing output untouched. Search queries (custom/history/category) are driven
from seed refs and capture fails if any search request returns empty items.
MCP ``result.content[*].text`` JSON strings are parsed when possible and stored
as normalized JSON so recursive key sorting and volatile-key detection apply.

To prevent an unknown barcode lookup from triggering an Open Food Facts fetch
and write, the fixed request list only requests the ``barcode:known`` ref. When
``--db-url`` is supplied, capture performs a read-only ``SELECT`` against
``public.products`` before making any HTTP request and refuses unless the barcode
exists locally (non-deleted). The acceptance check should pass the validation
database URL via ``--db-url``; without it capture still requires the seed refs'
``barcode:known`` value (the seeder resolves it from local products).

Diff compares parsed JSON values (so object key order is ignored), reports the
request id and JSON path for every difference, reports missing/extra files, and
exits non-zero when anything differs.
"""

from __future__ import annotations

import argparse
import copy
import json
import os
import re
import shutil
import sqlite3
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from datetime import date
from pathlib import Path
from typing import Any, Callable, Iterable, Mapping, Sequence

from canonical import canonical_uuid
from pgtools import PgToolsError, query_scalar as pg_query_scalar

__all__ = [
    "CaptureContext",
    "DiffEntry",
    "MASKED_VALUE",
    "MASK_ALLOWLIST",
    "NormalizationError",
    "RequestSpec",
    "ROUTE_MASK_ALLOWLIST",
    "SeedRefs",
    "SnapshotError",
    "build_request_specs",
    "capture",
    "capture_from_files",
    "diff_directories",
    "diff_dirs",
    "is_volatile_key",
    "main",
    "normalize_body",
    "normalize_for_request",
    "normalize_response",
    "preflight_barcode_local",
    "preflight_barcode_local_sqlite",
    "run_diff",
    "validate_sqlite_db_path",
]

MASKED_VALUE = "<masked>"
WINDOW_START = "2025-12-16"
WINDOW_END = "2026-12-15"
LATEST_SLOTS_BEFORE = "2026-12-16"
SNAPSHOT_FORMAT_VERSION = 1

# The only masks any request may use. Keep this list minimal: every entry is a
# field that legitimately changes merely by capturing the snapshot (best-effort
# API-key last-used heartbeat). Request specs carry the same pointers per id.
MASK_ALLOWLIST: dict[str, tuple[str, ...]] = {
    "alex-auth-api-keys": ("items[*].last_used_at",),
    "sam-auth-api-keys": ("items[*].last_used_at",),
}

# Convenience route aliases for direct normalizer calls/documentation.
ROUTE_MASK_ALLOWLIST: dict[str, tuple[str, ...]] = {
    "GET /auth/api-keys": ("items[*].last_used_at",),
    "GET /api/auth/api-keys": ("items[*].last_used_at",),
}


class SnapshotError(RuntimeError):
    """Fatal snapshot capture/diff error."""


class NormalizationError(ValueError):
    """Snapshot body normalization failed loudly."""


# ─── Pointer parsing and normalization ──────────────────────────────────────


_IDENTIFIER = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")


def format_json_path(path: Sequence[str | int]) -> str:
    """Render a JSON path like ``$.items[0].last_used_at``."""
    rendered = "$"
    for part in path:
        if isinstance(part, int):
            rendered += f"[{part}]"
        elif _IDENTIFIER.fullmatch(part):
            rendered += f".{part}"
        else:
            rendered += "[" + json.dumps(part, ensure_ascii=False) + "]"
    return rendered


def is_volatile_key(key: str) -> bool:
    """Whether a JSON object key looks like a secret/volatile field."""
    lowered = key.strip().lower()
    if lowered == "token" or lowered.endswith("_token"):
        return True
    if lowered == "hash" or lowered.endswith("_hash"):
        return True
    if lowered.startswith("password"):
        return True
    if lowered.startswith("secret"):
        return True
    if lowered.startswith("cookie"):
        return True
    if lowered.startswith("session"):
        return True
    return lowered in {"last_seen_at", "last_used_at"}


@dataclass(frozen=True)
class _PointerToken:
    kind: str  # "key" | "index" | "wildcard"
    value: str | int | None = None


def parse_pointer(pointer: str) -> tuple[_PointerToken, ...]:
    """Parse a mask pointer.

    Supports dot/bracket form (``items[*].last_used_at``, ``a[0].b``) and
    JSON-Pointer-style slash form (``/items/*/last_used_at``). Wildcards use
    ``[*]`` or ``/ * /``; indices are explicit in bracket form.
    """
    if not isinstance(pointer, str) or not pointer.strip():
        raise NormalizationError(f"invalid empty mask pointer: {pointer!r}")
    text = pointer.strip()
    tokens: list[_PointerToken] = []

    if text.startswith("/"):
        if text == "/":
            raise NormalizationError(f"invalid mask pointer {pointer!r}")
        for raw_segment in text.split("/")[1:]:
            segment = raw_segment.replace("~1", "/").replace("~0", "~")
            if segment == "*":
                tokens.append(_PointerToken("wildcard"))
            elif segment:
                tokens.append(_PointerToken("key", segment))
            else:
                raise NormalizationError(f"invalid mask pointer {pointer!r}")
        return tuple(tokens)

    if text.startswith("$"):
        text = text[1:]
        if text.startswith("."):
            text = text[1:]
    if not text:
        raise NormalizationError(f"invalid root mask pointer: {pointer!r}")
    if text.startswith(".") or text.endswith("."):
        raise NormalizationError(f"invalid mask pointer {pointer!r}")

    for part in text.split("."):
        if not part:
            raise NormalizationError(f"invalid mask pointer {pointer!r}")
        bracket_index = part.find("[")
        name = part if bracket_index == -1 else part[:bracket_index]
        pos = 0 if bracket_index == -1 else bracket_index
        if name:
            if any(ch in name for ch in "[]"):
                raise NormalizationError(f"invalid mask pointer {pointer!r}")
            tokens.append(_PointerToken("key", name))
            pos = len(name)
        while pos < len(part):
            if part[pos] != "[":
                raise NormalizationError(f"invalid mask pointer {pointer!r}")
            end = part.find("]", pos + 1)
            if end == -1:
                raise NormalizationError(f"invalid mask pointer {pointer!r}")
            content = part[pos + 1 : end]
            if content == "*":
                tokens.append(_PointerToken("wildcard"))
            elif content.isdigit():
                tokens.append(_PointerToken("index", int(content)))
            else:
                raise NormalizationError(f"invalid mask pointer {pointer!r}")
            pos = end + 1
        if not tokens:
            raise NormalizationError(f"invalid mask pointer {pointer!r}")
    if not tokens:
        raise NormalizationError(f"invalid mask pointer {pointer!r}")
    return tuple(tokens)


def _apply_pointer(
    node: Any,
    tokens: Sequence[_PointerToken],
    path: tuple[str | int, ...],
    matched_paths: set[tuple[str | int, ...]],
) -> tuple[Any, int]:
    if not tokens:
        matched_paths.add(path)
        return MASKED_VALUE, 1

    token = tokens[0]
    rest = tokens[1:]

    if token.kind == "key":
        key = str(token.value)
        if isinstance(node, dict) and key in node:
            new_child, count = _apply_pointer(node[key], rest, path + (key,), matched_paths)
            if count:
                updated = dict(node)
                updated[key] = new_child
                return updated, count
        elif isinstance(node, list) and key.isdigit():
            index = int(key)
            if 0 <= index < len(node):
                new_child, count = _apply_pointer(node[index], rest, path + (index,), matched_paths)
                if count:
                    updated = list(node)
                    updated[index] = new_child
                    return updated, count
        return node, 0

    if token.kind == "index":
        index = int(token.value)
        if isinstance(node, list) and 0 <= index < len(node):
            new_child, count = _apply_pointer(node[index], rest, path + (index,), matched_paths)
            if count:
                updated = list(node)
                updated[index] = new_child
                return updated, count
        return node, 0

    # wildcard
    if isinstance(node, list):
        total = 0
        updated = list(node)
        for index, item in enumerate(node):
            new_item, count = _apply_pointer(item, rest, path + (index,), matched_paths)
            if count:
                updated[index] = new_item
                total += count
        return (updated, total) if total else (node, 0)
    if isinstance(node, dict):
        total = 0
        updated = dict(node)
        for key in node:
            new_item, count = _apply_pointer(node[key], rest, path + (key,), matched_paths)
            if count:
                updated[key] = new_item
                total += count
        return (updated, total) if total else (node, 0)
    return node, 0


def _sort_json_keys(value: Any) -> Any:
    if isinstance(value, dict):
        return {key: _sort_json_keys(value[key]) for key in sorted(value)}
    if isinstance(value, list):
        return [_sort_json_keys(item) for item in value]
    return value


def _assert_no_unlisted_volatile(
    node: Any,
    path: tuple[str | int, ...],
    masked_paths: set[tuple[str | int, ...]],
) -> None:
    if isinstance(node, dict):
        for key, value in node.items():
            child_path = path + (key,)
            if is_volatile_key(key) and child_path not in masked_paths:
                raise NormalizationError(
                    f"unexpected volatile-looking field at {format_json_path(child_path)} "
                    f"(key {key!r}); add an explicit mask pointer"
                )
            _assert_no_unlisted_volatile(value, child_path, masked_paths)
    elif isinstance(node, list):
        for index, item in enumerate(node):
            _assert_no_unlisted_volatile(item, path + (index,), masked_paths)


def normalize_body(body: Any, masks: Iterable[str] | str = ()) -> Any:
    """Mask explicit pointers, reject unlisted volatile keys, sort keys.

    Arrays are never sorted. Every mask pointer must match at least one field;
    stale/unmatched pointers raise. Returns a JSON-safe value with object keys
    sorted recursively.
    """
    if isinstance(masks, str):
        pointer_texts = (masks,)
    else:
        pointer_texts = tuple(masks)
    parsed_pointers = [(pointer, parse_pointer(pointer)) for pointer in pointer_texts]

    node = copy.deepcopy(body)
    masked_paths: set[tuple[str | int, ...]] = set()
    for pointer, tokens in parsed_pointers:
        node, matched = _apply_pointer(node, tokens, (), masked_paths)
        if matched == 0:
            raise NormalizationError(
                f"stale mask pointer {pointer!r}: matched no field"
            )

    _assert_no_unlisted_volatile(node, (), masked_paths)
    return _sort_json_keys(node)


def normalize_for_request(
    request_id: str,
    body: Any,
    allowlist: Mapping[str, Sequence[str]] | None = None,
) -> Any:
    """Normalize one response using only that request's allowlisted masks."""
    if allowlist is not None:
        masks = allowlist.get(request_id, ())
    elif request_id in MASK_ALLOWLIST:
        masks = MASK_ALLOWLIST[request_id]
    else:
        masks = ROUTE_MASK_ALLOWLIST.get(request_id, ())
    try:
        return normalize_body(body, masks)
    except NormalizationError as exc:
        raise NormalizationError(f"{request_id}: {exc}") from exc


def normalize_response(
    request_id: str,
    body: Any,
    allowlist: Mapping[str, Sequence[str]] | None = None,
) -> Any:
    """Alias for :func:`normalize_for_request`."""
    return normalize_for_request(request_id, body, allowlist)


def serialize_pretty(value: Any) -> str:
    """Deterministic pretty-printed JSON with recursively sorted object keys."""
    return (
        json.dumps(
            value,
            indent=2,
            sort_keys=True,
            ensure_ascii=False,
            allow_nan=False,
        )
        + "\n"
    )


# ─── Seed refs and request list ─────────────────────────────────────────────


def _natural_key(text: str) -> tuple[tuple[int, int | str], ...]:
    parts = re.split(r"(\d+)", text)
    return tuple((0, int(part)) if part.isdigit() else (1, part) for part in parts)


class SeedRefs:
    """Validated wrapper over ``data/validation/seed_refs.json``."""

    def __init__(self, raw: Mapping[str, Any]):
        if not isinstance(raw, dict):
            raise SnapshotError("seed refs JSON must be an object")
        users = raw.get("users")
        refs = raw.get("refs")
        dates = raw.get("dates")
        if not isinstance(users, dict):
            raise SnapshotError("seed refs JSON missing object 'users'")
        if not isinstance(refs, dict):
            raise SnapshotError("seed refs JSON missing object 'refs'")
        if not isinstance(dates, dict):
            raise SnapshotError("seed refs JSON missing object 'dates'")
        self.raw = dict(raw)
        self.users: dict[str, Any] = users
        self.refs: dict[str, Any] = refs
        self.dates: dict[str, Any] = dates

    @classmethod
    def from_file(cls, path: str | Path) -> "SeedRefs":
        try:
            raw = json.loads(Path(path).read_text(encoding="utf-8"))
        except OSError as exc:
            raise SnapshotError(f"cannot read seed refs file {path}: {exc}") from exc
        except json.JSONDecodeError as exc:
            raise SnapshotError(f"invalid JSON in seed refs file {path}: {exc}") from exc
        return cls(raw)

    def require_user(self, name: str) -> dict[str, Any]:
        if name not in self.users:
            raise SnapshotError(
                f"seed refs missing required user {name!r}; available: {sorted(self.users)}"
            )
        entry = self.users[name]
        if not isinstance(entry, dict):
            raise SnapshotError(f"seed refs user {name!r} must be an object")
        for field_name in ("username", "password"):
            value = entry.get(field_name)
            if not isinstance(value, str) or not value:
                raise SnapshotError(
                    f"seed refs user {name!r} missing non-empty string {field_name!r}"
                )
        return entry

    def api_key(self, name: str) -> str:
        entry = self.require_user(name)
        value = entry.get("api_key")
        if not isinstance(value, str) or not value:
            raise SnapshotError(
                f"seed refs user {name!r} missing non-empty string 'api_key'"
            )
        return value

    def require_date(self, key: str) -> str:
        if key not in self.dates:
            raise SnapshotError(
                f"seed refs dates missing required key {key!r}; available: {sorted(self.dates)}"
            )
        value = self.dates[key]
        if not isinstance(value, str) or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", value):
            raise SnapshotError(
                f"seed refs date {key!r} must be YYYY-MM-DD, got {value!r}"
            )
        try:
            date.fromisoformat(value)
        except ValueError as exc:
            raise SnapshotError(
                f"seed refs date {key!r} is not a valid calendar date: {value!r}"
            ) from exc
        return value

    def _extract_ref(self, key: str, description: str, *, uuid_value: bool) -> str:
        value = self.refs.get(key)
        if not isinstance(value, str) or not value:
            raise SnapshotError(
                f"seed refs ref {key!r} ({description}) must be a non-empty string"
            )
        if not uuid_value:
            return value
        try:
            return canonical_uuid(value)
        except (TypeError, ValueError) as exc:
            raise SnapshotError(
                f"seed refs ref {key!r} ({description}) is not a valid UUID: {value!r}"
            ) from exc

    def lookup_ref(
        self,
        description: str,
        exact_keys: Sequence[str],
        fallback: Callable[[str], bool] | None = None,
        *,
        uuid_value: bool = True,
    ) -> str:
        for key in exact_keys:
            if key in self.refs:
                return self._extract_ref(key, description, uuid_value=uuid_value)
        if fallback is not None:
            matches = sorted(
                (key for key in self.refs if fallback(key)),
                key=_natural_key,
            )
            if matches:
                return self._extract_ref(matches[0], description, uuid_value=uuid_value)
        raise SnapshotError(
            f"seed refs missing required ref for {description}; "
            f"looked for {list(exact_keys)}; available refs: {sorted(self.refs)}"
        )

    def global_product_id(self) -> str:
        return self.lookup_ref(
            "global catalog product",
            ["product:global-sample-1", "product:global-sample-2"],
            lambda key: key.startswith("product:global"),
        )

    def custom_product_id(self) -> str:
        return self.lookup_ref(
            "custom product",
            ["product:custom-07", "product:custom-7"],
            lambda key: key.startswith("product:custom") and "delet" not in key.lower(),
        )

    def deleted_product_id(self) -> str:
        return self.lookup_ref(
            "soft-deleted product",
            [
                "product:deleted",
                "product:soft-deleted",
                "product:deleted-custom",
                "product:soft_deleted",
            ],
            lambda key: key.startswith("product:") and "delet" in key.lower(),
        )

    def regular_meal_id(self) -> str:
        return self.lookup_ref(
            "regular meal",
            ["meal:regular", "meal:simple", "meal:custom", "meal:basic", "meal:01", "meal:1"],
            lambda key: key.startswith("meal:") and "delet" not in key.lower(),
        )

    def deleted_product_meal_id(self) -> str:
        return self.lookup_ref(
            "meal referencing deleted product",
            [
                "meal:deleted-product",
                "meal:with-deleted-product",
                "meal:deleted_product",
                "meal:deleted",
                "meal:soft-deleted-product",
                "meal:deleted-product-meal",
            ],
            lambda key: key.startswith("meal:") and "delet" in key.lower(),
        )

    def staged_import_id(self) -> str:
        return self.lookup_ref(
            "staged-uncommitted import",
            ["import:staged", "import:staged-uncommitted", "import:pending"],
            lambda key: key.startswith("import:")
            and ("staged" in key.lower() or "pending" in key.lower()),
        )

    def errored_import_id(self) -> str:
        return self.lookup_ref(
            "committed import with errors",
            [
                "import:errors",
                "import:committed-errors",
                "import:committed-with-errors",
                "import:error",
            ],
            lambda key: key.startswith("import:")
            and ("error" in key.lower() or "committed" in key.lower()),
        )

    def known_barcode(self) -> str:
        return self.lookup_ref(
            "known cached barcode (never request an unknown barcode)",
            ["barcode:known"],
            lambda key: key.startswith("barcode:known"),
            uuid_value=False,
        )

    def _nonempty_text_ref(self, key: str, description: str) -> str:
        value = self.lookup_ref(description, [key], uuid_value=False).strip()
        if not value:
            raise SnapshotError(f"seed refs ref {key!r} ({description}) must not be blank")
        return value

    def search_custom_term(self) -> str:
        return self._nonempty_text_ref(
            "search:custom_term",
            "non-empty query matching a custom product name in scope=custom",
        )

    def search_history_term(self) -> str:
        return self._nonempty_text_ref(
            "search:history_term",
            "non-empty query matching a logged item name in scope=history",
        )

    def search_category(self) -> str:
        category = self._nonempty_text_ref(
            "search:category",
            "existing product category value for a category: filter",
        )
        if '"' in category:
            raise SnapshotError(
                "search:category must not contain double quotes; "
                "quote the value in the search query instead"
            )
        return category

    def edge_product_id(self, kind: str) -> str:
        keys = {
            "zero": "product:edge-zero",
            "tiny": "product:edge-tiny",
            "large": "product:edge-large",
        }
        if kind not in keys:
            raise SnapshotError(f"unknown edge product kind: {kind!r}")
        key = keys[kind]
        return self.lookup_ref(f"edge-amount product ({kind})", [key])


@dataclass(frozen=True)
class RequestSpec:
    id: str
    description: str
    method: str
    path: str | Callable[["CaptureContext"], str]
    auth: str = "anonymous"
    user: str | None = None
    body: Any = None
    masks: tuple[str, ...] = ()
    expected_status: int = 200
    mcp_kind: str | None = None
    extra_headers: tuple[tuple[str, str], ...] = ()
    expect_empty_items: bool = False
    expect_nonempty_items: bool = False


@dataclass
class CaptureContext:
    refs: SeedRefs
    responses: dict[str, Any] = field(default_factory=dict)

    def first_log_id(self, request_ids: Sequence[str]) -> str:
        for request_id in request_ids:
            body = self.responses.get(request_id)
            if not isinstance(body, dict):
                continue
            items = body.get("items")
            if isinstance(items, list) and items:
                first = items[0]
                if isinstance(first, dict) and isinstance(first.get("id"), str):
                    return canonical_uuid(first["id"])
        raise SnapshotError(
            "cannot resolve an alex log id for MCP get_log from sampled /logs responses "
            f"{list(request_ids)}"
        )


def _query(params: Sequence[tuple[str, str]]) -> str:
    return "?" + urllib.parse.urlencode(params)


def _mcp_call_body(request_id: int, tool: str, arguments: Mapping[str, Any]) -> dict[str, Any]:
    return {
        "jsonrpc": "2.0",
        "id": request_id,
        "method": "tools/call",
        "params": {"name": tool, "arguments": dict(arguments)},
    }


def build_request_specs(refs: SeedRefs) -> list[RequestSpec]:
    """Build the fixed, stable-ordered snapshot request list from seed refs."""
    for user in ("alex", "sam", "admin"):
        refs.require_user(user)
    # Both users must have an active API key: alex is used for MCP requests and
    # both users' API-key lists are snapshotted with last_used_at masked, which
    # requires at least one list item. Admin is session-only (no API key).
    refs.api_key("alex")
    refs.api_key("sam")
    # Required refs and dates are resolved up front so missing keys fail loudly
    # before capture starts rather than silently skipping a surface.
    global_product = refs.global_product_id()
    custom_product = refs.custom_product_id()
    deleted_product = refs.deleted_product_id()
    edge_product_ids = {
        "zero": refs.edge_product_id("zero"),
        "tiny": refs.edge_product_id("tiny"),
        "large": refs.edge_product_id("large"),
    }
    regular_meal = refs.regular_meal_id()
    deleted_meal = refs.deleted_product_meal_id()
    staged_import = refs.staged_import_id()
    errored_import = refs.errored_import_id()
    barcode = urllib.parse.quote(refs.known_barcode(), safe="")
    search_custom_term = refs.search_custom_term()
    search_history_term = refs.search_history_term()
    search_category_query = f'category:"{refs.search_category()}"'

    dst_spring = refs.require_date("dst_spring")
    dst_fall = refs.require_date("dst_fall")
    empty_day_alex = refs.require_date("empty_day_alex")
    empty_day_sam = refs.require_date("empty_day_sam")
    sam_normal_day = refs.require_date("sam_normal_day")
    goal_before = refs.require_date("goal_before")
    goal_between = refs.require_date("goal_between")
    goal_after = refs.require_date("goal_after")

    specs: list[RequestSpec] = []

    for user in ("alex", "sam"):
        auth = f"session:{user}"
        prefix = user
        empty_day = empty_day_alex if user == "alex" else empty_day_sam
        full_window = _query(
            [("from_date", WINDOW_START), ("to_date", WINDOW_END)]
        )
        specs.extend(
            [
                RequestSpec(
                    f"{prefix}-foods-search-text",
                    f"{user}: food search text",
                    "GET",
                    f"/api/foods/search{_query([('q', 'apple')])}",
                    auth=auth,
                    user=user,
                    expect_nonempty_items=True,
                ),
                RequestSpec(
                    f"{prefix}-foods-search-text-custom-scope",
                    f"{user}: food search text custom scope",
                    "GET",
                    f"/api/foods/search{_query([('q', search_custom_term), ('scope', 'custom')])}",
                    auth=auth,
                    user=user,
                    expect_nonempty_items=True,
                ),
                RequestSpec(
                    f"{prefix}-foods-search-text-history-scope",
                    f"{user}: food search text history scope",
                    "GET",
                    f"/api/foods/search{_query([('q', search_history_term), ('scope', 'history')])}",
                    auth=auth,
                    user=user,
                    expect_nonempty_items=True,
                ),
                RequestSpec(
                    f"{prefix}-foods-search-category-filter",
                    f"{user}: food search category filter",
                    "GET",
                    f"/api/foods/search{_query([('q', search_category_query)])}",
                    auth=auth,
                    user=user,
                    expect_nonempty_items=True,
                ),
                RequestSpec(
                    f"{prefix}-foods-categories",
                    f"{user}: category suggestions",
                    "GET",
                    f"/api/foods/categories{_query([('q', 'dai'), ('limit', '20')])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-foods-barcode-known",
                    f"{user}: known barcode lookup",
                    "GET",
                    f"/api/foods/barcode/{barcode}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-foods-detail-global",
                    f"{user}: global product detail",
                    "GET",
                    f"/api/foods/{global_product}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-foods-detail-custom",
                    f"{user}: custom product detail",
                    "GET",
                    f"/api/foods/{custom_product}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-foods-detail-edge-zero",
                    f"{user}: edge-amount product detail (0)",
                    "GET",
                    f"/api/foods/{edge_product_ids['zero']}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-foods-detail-edge-tiny",
                    f"{user}: edge-amount product detail (1e-6)",
                    "GET",
                    f"/api/foods/{edge_product_ids['tiny']}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-foods-detail-edge-large",
                    f"{user}: edge-amount product detail (99999.123456)",
                    "GET",
                    f"/api/foods/{edge_product_ids['large']}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-foods-detail-deleted",
                    f"{user}: soft-deleted product detail (404)",
                    "GET",
                    f"/api/foods/{deleted_product}",
                    auth=auth,
                    user=user,
                    expected_status=404,
                ),
                RequestSpec(
                    f"{prefix}-foods-custom-list",
                    f"{user}: custom foods list",
                    "GET",
                    "/api/foods/custom",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-nutrients",
                    f"{user}: nutrient catalog",
                    "GET",
                    "/api/nutrients",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-units",
                    f"{user}: unit catalog",
                    "GET",
                    "/api/units",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-auth-api-keys",
                    f"{user}: API key list (last_used_at masked)",
                    "GET",
                    "/api/auth/api-keys",
                    auth=auth,
                    user=user,
                    masks=MASK_ALLOWLIST[f"{prefix}-auth-api-keys"],
                ),
                RequestSpec(
                    f"{prefix}-diary-preferences",
                    f"{user}: diary preferences",
                    "GET",
                    "/api/diary-preferences",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-logs-dst-spring",
                    f"{user}: logs on LA DST spring-forward day",
                    "GET",
                    f"/api/logs{_query([('log_date', dst_spring)])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-logs-dst-fall",
                    f"{user}: logs on LA DST fall-back day",
                    "GET",
                    f"/api/logs{_query([('log_date', dst_fall)])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-logs-zero-day",
                    f"{user}: logs on zero-log day",
                    "GET",
                    f"/api/logs{_query([('log_date', empty_day)])}",
                    auth=auth,
                    user=user,
                    expect_empty_items=True,
                ),
                RequestSpec(
                    f"{prefix}-logs-goal-before",
                    f"{user}: logs on sample day (goal_before)",
                    "GET",
                    f"/api/logs{_query([('log_date', goal_before)])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-logs-goal-between",
                    f"{user}: logs on sample day (goal_between)",
                    "GET",
                    f"/api/logs{_query([('log_date', goal_between)])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-logs-goal-after",
                    f"{user}: logs on sample day (goal_after)",
                    "GET",
                    f"/api/logs{_query([('log_date', goal_after)])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-logs-window-start",
                    f"{user}: logs on validation window start",
                    "GET",
                    f"/api/logs{_query([('log_date', WINDOW_START)])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-logs-window-end",
                    f"{user}: logs on validation window end",
                    "GET",
                    f"/api/logs{_query([('log_date', WINDOW_END)])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-logs-summary",
                    f"{user}: full-window logs summary",
                    "GET",
                    f"/api/logs/summary{full_window}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-logs-recent-items",
                    f"{user}: recent items",
                    "GET",
                    f"/api/logs/recent-items{full_window}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-logs-recent-items-slot",
                    f"{user}: recent items filtered by meal slot",
                    "GET",
                    f"/api/logs/recent-items{full_window}&meal_slot=breakfast",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-logs-latest-slots",
                    f"{user}: latest slots",
                    "GET",
                    f"/api/logs/latest-slots{_query([('before', LATEST_SLOTS_BEFORE), ('lookback_days', '30')])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-logs-last-used",
                    f"{user}: last-used items (read-only POST)",
                    "POST",
                    "/api/logs/last-used",
                    auth=auth,
                    user=user,
                    body={
                        "from_date": WINDOW_START,
                        "to_date": WINDOW_END,
                        "items": [
                            {"type": "product", "id": global_product},
                            {"type": "product", "id": custom_product},
                            {"type": "meal", "id": regular_meal},
                        ],
                    },
                ),
                RequestSpec(
                    f"{prefix}-goal-before",
                    f"{user}: goal before versions",
                    "GET",
                    f"/api/goal{_query([('date', goal_before)])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-goal-between",
                    f"{user}: goal between versions",
                    "GET",
                    f"/api/goal{_query([('date', goal_between)])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-goal-after",
                    f"{user}: goal after versions",
                    "GET",
                    f"/api/goal{_query([('date', goal_after)])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-meals-list",
                    f"{user}: meals list",
                    "GET",
                    "/api/meals",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-meal-detail",
                    f"{user}: regular meal detail",
                    "GET",
                    f"/api/meals/{regular_meal}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-meal-nutrients",
                    f"{user}: regular meal nutrients",
                    "GET",
                    f"/api/meals/{regular_meal}/nutrients{_query([('amount', '100'), ('unit', 'g')])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-meal-deleted-detail",
                    f"{user}: meal referencing deleted product detail (404)",
                    "GET",
                    f"/api/meals/{deleted_meal}",
                    auth=auth,
                    user=user,
                    expected_status=404,
                ),
                RequestSpec(
                    f"{prefix}-meal-deleted-nutrients",
                    f"{user}: meal referencing deleted product nutrients (404)",
                    "GET",
                    f"/api/meals/{deleted_meal}/nutrients{_query([('amount', '100'), ('unit', 'g')])}",
                    auth=auth,
                    user=user,
                    expected_status=404,
                ),
                RequestSpec(
                    f"{prefix}-nutrition-details-dst-spring",
                    f"{user}: nutrition details on DST spring day",
                    "GET",
                    f"/api/nutrition/details{_query([('date', dst_spring)])}",
                    auth=auth,
                    user=user,
                ),
                RequestSpec(
                    f"{prefix}-nutrition-details-goal-between",
                    f"{user}: nutrition details on goal_between day",
                    "GET",
                    f"/api/nutrition/details{_query([('date', goal_between)])}",
                    auth=auth,
                    user=user,
                ),
            ]
        )
        if user == "sam":
            specs.append(
                RequestSpec(
                    "sam-logs-normal-day",
                    "sam: logs on normal logged day",
                    "GET",
                    f"/api/logs{_query([('log_date', sam_normal_day)])}",
                    auth=auth,
                    user=user,
                )
            )

    admin_auth = "session:admin"
    specs.extend(
        [
            RequestSpec(
                "admin-users-list",
                "admin: users list",
                "GET",
                "/api/admin/users",
                auth=admin_auth,
                user="admin",
            ),
            RequestSpec(
                "admin-import-staged-status",
                "admin: staged-uncommitted import status",
                "GET",
                f"/api/imports/{staged_import}",
                auth=admin_auth,
                user="admin",
            ),
            RequestSpec(
                "admin-import-staged-errors",
                "admin: staged-uncommitted import errors",
                "GET",
                f"/api/imports/{staged_import}/errors",
                auth=admin_auth,
                user="admin",
            ),
            RequestSpec(
                "admin-import-errors-status",
                "admin: committed-with-errors import status",
                "GET",
                f"/api/imports/{errored_import}",
                auth=admin_auth,
                user="admin",
            ),
            RequestSpec(
                "admin-import-errors-errors",
                "admin: committed-with-errors import errors",
                "GET",
                f"/api/imports/{errored_import}/errors",
                auth=admin_auth,
                user="admin",
            ),
        ]
    )

    specs.extend(
        [
            RequestSpec(
                "anonymous-logs-unauthorized",
                "anonymous: logs request without session (401)",
                "GET",
                f"/api/logs{_query([('log_date', dst_spring)])}",
                auth="anonymous",
                expected_status=401,
            ),
            RequestSpec(
                "alex-admin-import-forbidden",
                "alex: non-admin access to admin import route (403)",
                "GET",
                f"/api/imports/{staged_import}",
                auth="session:alex",
                user="alex",
                expected_status=403,
            ),
            RequestSpec(
                "alex-api-key-session-only-route",
                "alex: API-key bearer on session-only route (401)",
                "GET",
                "/api/auth/api-keys",
                auth="api_key:alex",
                user="alex",
                expected_status=401,
            ),
        ]
    )

    log_request_ids = [
        "alex-logs-dst-spring",
        "alex-logs-dst-fall",
        "alex-logs-goal-before",
        "alex-logs-goal-between",
        "alex-logs-goal-after",
        "alex-logs-window-start",
        "alex-logs-window-end",
    ]

    def mcp_get_log_body(context: CaptureContext) -> dict[str, Any]:
        return _mcp_call_body(6, "get_log", {"log_id": context.first_log_id(log_request_ids)})

    mcp_specs: list[RequestSpec] = [
        RequestSpec(
            "mcp-alex-tools-list",
            "mcp alex: tools/list",
            "POST",
            "/api/mcp",
            auth="mcp:alex",
            user="alex",
            body={"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}},
            mcp_kind="tools/list",
        ),
        RequestSpec(
            "mcp-alex-call-search-foods",
            "mcp alex: read tool search_foods",
            "POST",
            "/api/mcp",
            auth="mcp:alex",
            user="alex",
            body=_mcp_call_body(2, "search_foods", {"query": "apple"}),
            mcp_kind="tools/call",
            expect_nonempty_items=True,
        ),
        RequestSpec(
            "mcp-alex-call-get-food",
            "mcp alex: read tool get_food",
            "POST",
            "/api/mcp",
            auth="mcp:alex",
            user="alex",
            body=_mcp_call_body(3, "get_food", {"food_id": global_product}),
            mcp_kind="tools/call",
        ),
        RequestSpec(
            "mcp-alex-call-list-custom-foods",
            "mcp alex: read tool list_custom_foods",
            "POST",
            "/api/mcp",
            auth="mcp:alex",
            user="alex",
            body=_mcp_call_body(4, "list_custom_foods", {}),
            mcp_kind="tools/call",
        ),
        RequestSpec(
            "mcp-alex-call-list-logs",
            "mcp alex: read tool list_logs",
            "POST",
            "/api/mcp",
            auth="mcp:alex",
            user="alex",
            body=_mcp_call_body(5, "list_logs", {"log_date": goal_between}),
            mcp_kind="tools/call",
        ),
        RequestSpec(
            "mcp-alex-call-get-log",
            "mcp alex: read tool get_log",
            "POST",
            "/api/mcp",
            auth="mcp:alex",
            user="alex",
            body=mcp_get_log_body,
            mcp_kind="tools/call",
        ),
        RequestSpec(
            "mcp-alex-call-get-daily-summary",
            "mcp alex: read tool get_daily_summary",
            "POST",
            "/api/mcp",
            auth="mcp:alex",
            user="alex",
            body=_mcp_call_body(
                7,
                "get_daily_summary",
                {"from_date": WINDOW_START, "to_date": WINDOW_END},
            ),
            mcp_kind="tools/call",
        ),
        RequestSpec(
            "mcp-alex-call-list-recent-items",
            "mcp alex: read tool list_recent_items",
            "POST",
            "/api/mcp",
            auth="mcp:alex",
            user="alex",
            body=_mcp_call_body(
                8,
                "list_recent_items",
                {"from_date": WINDOW_START, "to_date": WINDOW_END},
            ),
            mcp_kind="tools/call",
        ),
        RequestSpec(
            "mcp-alex-call-get-latest-slots",
            "mcp alex: read tool get_latest_slots",
            "POST",
            "/api/mcp",
            auth="mcp:alex",
            user="alex",
            body=_mcp_call_body(
                9,
                "get_latest_slots",
                {"before": LATEST_SLOTS_BEFORE, "lookback_days": 30},
            ),
            mcp_kind="tools/call",
        ),
        RequestSpec(
            "mcp-alex-call-get-last-used-items",
            "mcp alex: read tool get_last_used_items",
            "POST",
            "/api/mcp",
            auth="mcp:alex",
            user="alex",
            body=_mcp_call_body(
                10,
                "get_last_used_items",
                {
                    "from_date": WINDOW_START,
                    "to_date": WINDOW_END,
                    "items": [{"type": "product", "id": global_product}],
                },
            ),
            mcp_kind="tools/call",
        ),
        RequestSpec(
            "mcp-anonymous-tools-list-unauthorized",
            "mcp anonymous: tools/list without bearer key (401)",
            "POST",
            "/api/mcp",
            auth="anonymous",
            body={"jsonrpc": "2.0", "id": 11, "method": "tools/list", "params": {}},
            expected_status=401,
            extra_headers=(("Accept", "application/json, text/event-stream"),),
        ),
    ]
    specs.extend(mcp_specs)

    ids = [spec.id for spec in specs]
    if len(ids) != len(set(ids)):
        duplicates = sorted({request_id for request_id in ids if ids.count(request_id) > 1})
        raise SnapshotError(f"duplicate snapshot request ids: {duplicates}")
    if any(not spec.id for spec in specs):
        raise SnapshotError("snapshot request id must be non-empty")
    return specs


# ─── HTTP capture ──────────────────────────────────────────────────────────


def _http_request(
    url: str,
    method: str,
    headers: Mapping[str, str],
    body: Any,
) -> tuple[int, Any, bytes]:
    request_headers = dict(headers)
    data: bytes | None = None
    if body is not None:
        data = json.dumps(
            body,
            sort_keys=True,
            separators=(",", ":"),
            ensure_ascii=False,
        ).encode("utf-8")
        request_headers.setdefault("Content-Type", "application/json")
    request = urllib.request.Request(
        url,
        data=data,
        headers=request_headers,
        method=method,
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.status, response.headers, response.read()
    except urllib.error.HTTPError as error:
        try:
            raw = error.read()
        except Exception:  # pragma: no cover - defensive around rare read errors
            raw = b""
        return error.code, error.headers, raw


def _login_cookie(
    base_url: str,
    refs: SeedRefs,
    user: str,
    transport: Callable[..., tuple[int, Any, bytes]] | None = None,
) -> str:
    entry = refs.require_user(user)
    http = _http_request if transport is None else transport
    status, headers, raw = http(
        f"{base_url}/api/auth/login",
        "POST",
        {"Accept": "application/json"},
        {"username": entry["username"], "password": entry["password"]},
    )
    if status != 200:
        raise SnapshotError(
            f"login failed for {user!r}: status {status}: {raw[:400]!r}"
        )
    set_cookies: list[str] = []
    if hasattr(headers, "get_all"):
        set_cookies = list(headers.get_all("Set-Cookie") or [])
    elif isinstance(headers, dict):
        value = headers.get("Set-Cookie")
        if value is None:
            value = headers.get("set-cookie")
        if isinstance(value, str):
            set_cookies = [value]
    for header_value in set_cookies:
        cookie_pair = header_value.split(";", 1)[0].strip()
        if "=" in cookie_pair:
            return cookie_pair
    raise SnapshotError(f"login for {user!r} did not set a session cookie")


def _decode_json_body(spec_id: str, status: int, raw: bytes) -> Any:
    if not raw or not raw.strip():
        return None
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise SnapshotError(f"{spec_id}: response body is not UTF-8 (status {status})") from exc
    try:
        return json.loads(text)
    except json.JSONDecodeError as exc:
        raise SnapshotError(
            f"{spec_id}: response body is not JSON (status {status}): {exc}; "
            f"body prefix: {text[:200]!r}"
        ) from exc


def _validate_mcp_response(spec: RequestSpec, body: Any) -> None:
    if spec.mcp_kind is None:
        return
    if not isinstance(body, dict) or body.get("jsonrpc") != "2.0":
        raise SnapshotError(f"{spec.id}: malformed MCP JSON-RPC response: {body!r}")
    if "error" in body:
        raise SnapshotError(f"{spec.id}: MCP JSON-RPC error: {body['error']!r}")
    result = body.get("result")
    if spec.mcp_kind == "tools/list":
        if not isinstance(result, dict) or not isinstance(result.get("tools"), list):
            raise SnapshotError(f"{spec.id}: MCP tools/list missing result.tools: {body!r}")
        if not result["tools"]:
            raise SnapshotError(f"{spec.id}: MCP tools/list returned no tools")
    elif spec.mcp_kind == "tools/call":
        if not isinstance(result, dict):
            raise SnapshotError(f"{spec.id}: MCP tools/call missing result: {body!r}")
        if result.get("isError") is True:
            raise SnapshotError(f"{spec.id}: MCP tool returned isError: {result!r}")


def _reject_json_constant(token: str) -> Any:
    raise ValueError(f"invalid JSON constant {token!r}")


def parse_mcp_content_text(body: Any) -> Any:
    """Parse JSON strings embedded in MCP ``result.content[*].text`` fields.

    MCP tool results mirror structured JSON as a text content block. When that
    text parses as JSON, store the parsed value in the snapshot so recursive
    normalization (sorted keys and volatile-key detection) applies to it too.
    Non-JSON text is left as a string.
    """
    if not isinstance(body, dict):
        return body
    result = body.get("result")
    if not isinstance(result, dict):
        return body
    content = result.get("content")
    if not isinstance(content, list):
        return body
    changed = False
    parsed_content: list[Any] = []
    for item in content:
        if isinstance(item, dict) and isinstance(item.get("text"), str):
            try:
                parsed = json.loads(
                    item["text"], parse_constant=_reject_json_constant
                )
            except (json.JSONDecodeError, ValueError, TypeError):
                parsed_content.append(item)
            else:
                updated_item = dict(item)
                updated_item["text"] = parsed
                parsed_content.append(updated_item)
                changed = True
        else:
            parsed_content.append(item)
    if not changed:
        return body
    updated_result = dict(result)
    updated_result["content"] = parsed_content
    updated_body = dict(body)
    updated_body["result"] = updated_result
    return updated_body


def _require_validation_target(url: str) -> str:
    from db_guard import require_validation_target

    try:
        return require_validation_target(url)
    except Exception as exc:
        raise SnapshotError(str(exc)) from exc


def _require_validation_backend(url: str) -> str:
    from db_guard import require_validation_backend

    try:
        return require_validation_backend(url)
    except Exception as exc:
        raise SnapshotError(str(exc)) from exc


def _lookup_barcode_readonly(db_url: str, barcode: str) -> bool:
    if "\x00" in barcode:
        raise SnapshotError("barcode contains NUL")
    escaped = barcode.replace("'", "''")
    sql = (
        "SELECT 1 FROM public.products "
        f"WHERE barcode = '{escaped}' AND deleted_at IS NULL LIMIT 1"
    )
    try:
        return pg_query_scalar(db_url, sql, readonly=True) == "1"
    except PgToolsError as exc:
        raise SnapshotError(f"barcode preflight query failed: {exc}") from exc


def preflight_barcode_local(db_url: str, barcode: str) -> None:
    """Refuse unless ``barcode`` exists in local non-deleted products (read-only).

    The target URL is validated by ``db_guard.require_validation_target`` before
    any read-only psql query runs.
    """
    _require_validation_target(db_url)
    if not _lookup_barcode_readonly(db_url, barcode):
        raise SnapshotError(
            f"barcode {barcode!r} not found locally in public.products; refusing "
            "to request it (an unknown barcode would trigger an Open Food Facts write)"
        )


_REPO_ROOT = Path(__file__).resolve().parents[2]
_GOLDEN_DIR = _REPO_ROOT / "data" / "validation" / "golden"


def validate_sqlite_db_path(path: str | os.PathLike[str]) -> Path:
    """Validate a SQLite validation database path.

    The path must be absolute, must not contain query/fragment characters or
    ``:memory:``, and must live under ``/tmp`` (or ``/private/tmp`` on macOS) or
    the gitignored ``data/validation/`` tree. The frozen golden snapshot tree is
    never an allowed target. The file must already exist before launch/capture
    so ``create_if_missing`` cannot silently create an empty database.
    """
    if not isinstance(path, (str, os.PathLike)):
        raise SnapshotError("SQLite database path must be a filesystem path")
    raw = os.fspath(path)
    if not isinstance(raw, str) or not raw:
        raise SnapshotError("SQLite database path must be a non-empty string")
    if "\x00" in raw:
        raise SnapshotError("SQLite database path must not contain NUL")
    if raw.strip() != raw:
        raise SnapshotError("SQLite database path must not contain surrounding whitespace")
    if raw == ":memory:" or raw.startswith("file:"):
        raise SnapshotError(
            f"SQLite database path must be a plain absolute path, got {raw!r}"
        )
    if "?" in raw or "#" in raw:
        raise SnapshotError(
            "SQLite database path must not include a query string or fragment"
        )
    candidate = Path(raw)
    if not candidate.is_absolute():
        raise SnapshotError(
            f"SQLite database path must be absolute, got {raw!r}"
        )
    resolved = Path(os.path.realpath(candidate))
    allowed_roots = [Path("/tmp"), Path("/private/tmp")]
    validation_dir = Path(os.path.realpath(_REPO_ROOT / "data" / "validation"))
    golden_dir = Path(os.path.realpath(_GOLDEN_DIR))
    allowed_roots.append(validation_dir)
    if resolved == golden_dir or golden_dir in resolved.parents:
        raise SnapshotError(
            f"SQLite database path must not target the golden snapshot tree: {raw}"
        )
    if not any(
        resolved == root or root in resolved.parents for root in allowed_roots
    ):
        raise SnapshotError(
            "SQLite database path must live under /tmp or data/validation/, "
            f"got {raw!r}"
        )
    if not resolved.is_file():
        raise SnapshotError(f"SQLite database file does not exist: {raw}")
    return resolved


def _sqlite_ro_uri(path: Path) -> str:
    quoted = urllib.parse.quote(str(path), safe="/")
    return f"file:{quoted}?mode=ro"


def _require_sqlite_migrations_v1(conn: sqlite3.Connection, path: Path) -> None:
    try:
        rows = conn.execute(
            "SELECT version, success FROM _sqlx_migrations ORDER BY version"
        ).fetchall()
    except sqlite3.Error as exc:
        raise SnapshotError(
            f"SQLite database {path} is missing a readable _sqlx_migrations table: {exc}"
        ) from exc
    versions = [(int(row[0]), int(row[1])) for row in rows]
    if versions != [(1, 1)]:
        raise SnapshotError(
            "SQLite database must carry _sqlx_migrations version 1 (baseline) "
            f"with success=1; got {versions!r}"
        )


def _lookup_barcode_readonly_sqlite(path: Path, barcode: str) -> bool:
    if "\x00" in barcode:
        raise SnapshotError("barcode contains NUL")
    try:
        conn = sqlite3.connect(_sqlite_ro_uri(path), uri=True)
    except sqlite3.Error as exc:
        raise SnapshotError(f"cannot open SQLite database {path} read-only: {exc}") from exc
    try:
        try:
            conn.execute("PRAGMA query_only = ON")
            _require_sqlite_migrations_v1(conn, path)
            row = conn.execute(
                "SELECT 1 FROM products WHERE barcode = ? AND deleted_at IS NULL LIMIT 1",
                (barcode,),
            ).fetchone()
        except sqlite3.Error as exc:
            raise SnapshotError(f"SQLite barcode preflight query failed: {exc}") from exc
        return row is not None
    finally:
        conn.close()


def preflight_barcode_local_sqlite(
    sqlite_db: str | os.PathLike[str], barcode: str
) -> None:
    """Refuse unless ``barcode`` exists in local non-deleted SQLite products.

    Validates the path, opens it with a read-only Python sqlite3 URI
    (``file:<quoted path>?mode=ro``), requires the sqlx baseline bookkeeping row
    (version 1), and runs a parameterized lookup before any HTTP request.
    """
    path = validate_sqlite_db_path(sqlite_db)
    if not _lookup_barcode_readonly_sqlite(path, barcode):
        raise SnapshotError(
            f"barcode {barcode!r} not found locally in products; refusing "
            "to request it (an unknown barcode would trigger an Open Food Facts write)"
        )


def _write_snapshot_atomically(
    destination: Path,
    output_files: Mapping[str, str],
    index_document: Mapping[str, Any],
) -> None:
    known_names = set(output_files) | {"index.json"}
    parent = destination.parent
    parent.mkdir(parents=True, exist_ok=True)
    temp_dir = Path(
        tempfile.mkdtemp(prefix=f".{destination.name}.tmp-", dir=parent)
    )
    try:
        for filename in sorted(output_files):
            (temp_dir / filename).write_text(
                output_files[filename], encoding="utf-8"
            )
        (temp_dir / "index.json").write_text(
            serialize_pretty(index_document), encoding="utf-8"
        )

        if not destination.exists():
            os.replace(temp_dir, destination)
            return
        if not destination.is_dir():
            raise SnapshotError(f"snapshot output path is not a directory: {destination}")

        existing_entries = list(destination.iterdir())
        has_unrelated_files = any(
            not (entry.is_file() and entry.name in known_names)
            for entry in existing_entries
        )
        if not has_unrelated_files:
            backup = Path(
                tempfile.mkdtemp(
                    prefix=f".{destination.name}.old-", dir=parent
                )
            )
            backup.rmdir()
            os.replace(destination, backup)
            try:
                os.replace(temp_dir, destination)
            except OSError:
                os.replace(backup, destination)
                raise
            shutil.rmtree(backup, ignore_errors=True)
            return

        # Preserve unrelated files in --out; remove only files named after
        # known request ids and index.json.
        for entry in existing_entries:
            if entry.is_file() and entry.name in known_names:
                entry.unlink()
        for filename in sorted(output_files):
            os.replace(temp_dir / filename, destination / filename)
        os.replace(temp_dir / "index.json", destination / "index.json")
    finally:
        if temp_dir.exists():
            shutil.rmtree(temp_dir, ignore_errors=True)


def _body_has_nonempty_items(body: Any) -> bool:
    if not isinstance(body, dict):
        return False
    items = body.get("items")
    if isinstance(items, list) and items:
        return True
    result = body.get("result")
    if isinstance(result, dict):
        content = result.get("content")
        if isinstance(content, list):
            for item in content:
                if not isinstance(item, dict):
                    continue
                text = item.get("text")
                if isinstance(text, dict):
                    nested_items = text.get("items")
                    if isinstance(nested_items, list) and nested_items:
                        return True
                elif isinstance(text, str):
                    try:
                        parsed = json.loads(text)
                    except (json.JSONDecodeError, TypeError):
                        continue
                    if isinstance(parsed, dict) and isinstance(parsed.get("items"), list) and parsed["items"]:
                        return True
    return False


def capture(
    base_url: str,
    refs: SeedRefs | Mapping[str, Any],
    out_dir: str | Path,
    *,
    db_url: str | None = None,
    sqlite_db: str | os.PathLike[str] | None = None,
    transport: Callable[..., tuple[int, Any, bytes]] | None = None,
) -> None:
    """Capture the fixed request list into ``out_dir``."""
    base = _require_validation_backend(base_url)
    if db_url is not None and sqlite_db is not None:
        raise SnapshotError("--db-url and --sqlite-db are mutually exclusive")
    if not isinstance(refs, SeedRefs):
        refs = SeedRefs(refs)

    specs = build_request_specs(refs)
    if db_url is not None:
        preflight_barcode_local(db_url, refs.known_barcode())
    elif sqlite_db is not None:
        preflight_barcode_local_sqlite(sqlite_db, refs.known_barcode())
    http = _http_request if transport is None else transport
    mask_map = {spec.id: spec.masks for spec in specs if spec.masks}
    context = CaptureContext(refs=refs)
    cookies: dict[str, str] = {}

    def auth_headers(auth: str) -> dict[str, str]:
        if auth == "anonymous":
            return {}
        if auth.startswith("session:"):
            user = auth.split(":", 1)[1]
            if user not in cookies:
                cookies[user] = _login_cookie(base, refs, user, http)
            return {"Cookie": cookies[user]}
        if auth.startswith("api_key:"):
            user = auth.split(":", 1)[1]
            return {"Authorization": f"Bearer {refs.api_key(user)}"}
        if auth.startswith("mcp:"):
            user = auth.split(":", 1)[1]
            return {"Authorization": f"Bearer {refs.api_key(user)}"}
        raise SnapshotError(f"unknown request auth mode: {auth!r}")

    output_files: dict[str, str] = {}
    index_requests: list[dict[str, Any]] = []

    for spec in specs:
        path = spec.path(context) if callable(spec.path) else spec.path
        body = spec.body(context) if callable(spec.body) else spec.body
        if not isinstance(path, str) or not path.startswith("/"):
            raise SnapshotError(f"{spec.id}: request path must start with '/', got {path!r}")

        headers: dict[str, str] = {"Accept": "application/json"}
        headers.update(dict(spec.extra_headers))
        headers.update(auth_headers(spec.auth))
        if spec.auth.startswith("mcp:"):
            headers["Accept"] = "application/json, text/event-stream"

        status, _response_headers, raw = http(
            f"{base}{path}", spec.method, headers, body
        )
        if status >= 500:
            raise SnapshotError(
                f"{spec.id}: server error status {status} for {spec.method} {path}: "
                f"{raw[:400]!r}"
            )
        if status != spec.expected_status:
            raise SnapshotError(
                f"{spec.id}: expected status {spec.expected_status}, got {status} "
                f"for {spec.method} {path}: {raw[:400]!r}"
            )

        parsed_body = _decode_json_body(spec.id, status, raw)
        _validate_mcp_response(spec, parsed_body)
        if spec.mcp_kind is not None:
            parsed_body = parse_mcp_content_text(parsed_body)
        if spec.expect_empty_items:
            items = parsed_body.get("items") if isinstance(parsed_body, dict) else None
            if not isinstance(items, list) or items:
                raise SnapshotError(
                    f"{spec.id}: zero-log day response must have an empty items "
                    f"array, got {parsed_body!r}"
                )
        if spec.expect_nonempty_items:
            if not _body_has_nonempty_items(parsed_body):
                raise SnapshotError(
                    f"{spec.id}: search response must have a non-empty items "
                    f"array, got {parsed_body!r}"
                )
        context.responses[spec.id] = parsed_body

        try:
            normalized = normalize_for_request(
                spec.id, parsed_body, allowlist=mask_map
            )
        except NormalizationError as exc:
            raise SnapshotError(f"{spec.id}: {exc}") from exc

        output_files[f"{spec.id}.json"] = serialize_pretty(
            {"body": normalized, "status": status}
        )
        index_entry: dict[str, Any] = {
            "auth": spec.auth,
            "body": body,
            "description": spec.description,
            "expected_status": spec.expected_status,
            "file": f"{spec.id}.json",
            "id": spec.id,
            "masks": list(spec.masks),
            "method": spec.method,
            "path": path,
            "status": status,
            "user": spec.user,
        }
        if spec.mcp_kind is not None:
            index_entry["mcp_kind"] = spec.mcp_kind
            if isinstance(body, dict):
                index_entry["mcp_method"] = body.get("method")
                params = body.get("params")
                if isinstance(params, dict):
                    index_entry["mcp_tool"] = params.get("name")
        index_requests.append(index_entry)

    index_document = {
        "format_version": SNAPSHOT_FORMAT_VERSION,
        "mask_allowlist": {
            spec.id: list(spec.masks) for spec in specs if spec.masks
        },
        "requests": index_requests,
    }

    _write_snapshot_atomically(Path(out_dir), output_files, index_document)


def capture_from_files(
    base_url: str,
    refs_path: str | Path,
    out_dir: str | Path,
    *,
    db_url: str | None = None,
    sqlite_db: str | os.PathLike[str] | None = None,
    transport: Callable[..., tuple[int, Any, bytes]] | None = None,
) -> None:
    capture(
        base_url,
        SeedRefs.from_file(refs_path),
        out_dir,
        db_url=db_url,
        sqlite_db=sqlite_db,
        transport=transport,
    )


# ─── Diff ──────────────────────────────────────────────────────────────────


_MISSING = object()


@dataclass(frozen=True)
class DiffEntry:
    request_id: str
    path: str
    kind: str
    old: Any
    new: Any

    def render(self) -> str:
        old_text = (
            "<missing>"
            if self.old is _MISSING
            else json.dumps(self.old, sort_keys=True, ensure_ascii=False)
        )
        new_text = (
            "<missing>"
            if self.new is _MISSING
            else json.dumps(self.new, sort_keys=True, ensure_ascii=False)
        )
        return (
            f"diff: request_id={self.request_id} path={self.path} kind={self.kind} "
            f"old={old_text} new={new_text}"
        )


def _diff_values(
    request_id: str,
    old: Any,
    new: Any,
    path: tuple[str | int, ...],
    out: list[DiffEntry],
) -> None:
    if old is _MISSING:
        out.append(DiffEntry(request_id, format_json_path(path), "added", old, new))
        return
    if new is _MISSING:
        out.append(DiffEntry(request_id, format_json_path(path), "missing", old, new))
        return

    # Distinguish booleans from numbers explicitly (bool is an int subclass).
    if isinstance(old, bool) or isinstance(new, bool):
        if type(old) is not type(new):
            out.append(DiffEntry(request_id, format_json_path(path), "type", old, new))
        elif old != new:
            out.append(DiffEntry(request_id, format_json_path(path), "value", old, new))
        return

    # JSON numbers: int/float compare numerically; anything else with a
    # different Python type (number vs string, dict vs list, null vs string)
    # is a type change.
    if isinstance(old, (int, float)) and isinstance(new, (int, float)):
        if old != new:
            out.append(DiffEntry(request_id, format_json_path(path), "value", old, new))
        return
    if type(old) is not type(new):
        out.append(DiffEntry(request_id, format_json_path(path), "type", old, new))
        return

    if isinstance(old, dict):
        for key in sorted(set(old) | set(new)):
            _diff_values(
                request_id,
                old.get(key, _MISSING),
                new.get(key, _MISSING),
                path + (key,),
                out,
            )
        return

    if isinstance(old, list):
        for index in range(max(len(old), len(new))):
            _diff_values(
                request_id,
                old[index] if index < len(old) else _MISSING,
                new[index] if index < len(new) else _MISSING,
                path + (index,),
                out,
            )
        return

    if old != new:
        out.append(DiffEntry(request_id, format_json_path(path), "value", old, new))


def diff_json(old: Any, new: Any, request_id: str = "value") -> list[DiffEntry]:
    entries: list[DiffEntry] = []
    _diff_values(request_id, old, new, (), entries)
    return entries


def _read_snapshot_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except OSError as exc:
        raise SnapshotError(f"cannot read snapshot file {path}: {exc}") from exc
    except json.JSONDecodeError as exc:
        raise SnapshotError(f"invalid JSON in snapshot file {path}: {exc}") from exc


def diff_directories(old_dir: str | Path, new_dir: str | Path) -> list[str]:
    """Return report lines for every difference, missing file, or extra file."""
    old_path = Path(old_dir)
    new_path = Path(new_dir)
    if not old_path.is_dir():
        raise SnapshotError(f"old snapshot directory not found: {old_path}")
    if not new_path.is_dir():
        raise SnapshotError(f"new snapshot directory not found: {new_path}")

    old_files = {
        entry.name: entry for entry in old_path.iterdir() if entry.is_file()
    }
    new_files = {
        entry.name: entry for entry in new_path.iterdir() if entry.is_file()
    }

    lines: list[str] = []
    for filename in sorted(set(old_files) | set(new_files)):
        request_id = (
            Path(filename).stem if filename.endswith(".json") else filename
        )
        if filename not in new_files:
            lines.append(
                f"missing: request_id={request_id} file={filename}"
            )
            continue
        if filename not in old_files:
            lines.append(
                f"extra: request_id={request_id} file={filename}"
            )
            continue

        if filename.endswith(".json"):
            old_value = _read_snapshot_json(old_files[filename])
            new_value = _read_snapshot_json(new_files[filename])
            for entry in diff_json(old_value, new_value, request_id):
                lines.append(entry.render())
        else:
            if old_files[filename].read_bytes() != new_files[filename].read_bytes():
                lines.append(
                    f"diff: request_id={request_id} path=$ kind=bytes file={filename}"
                )
    return lines


diff_dirs = diff_directories


def run_diff(
    old_dir: str | Path,
    new_dir: str | Path,
    out: Any | None = None,
) -> int:
    stream = sys.stdout if out is None else out
    lines = diff_directories(old_dir, new_dir)
    for line in lines:
        print(line, file=stream)
    return 1 if lines else 0


# ─── CLI ───────────────────────────────────────────────────────────────────


def _build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Capture/normalize/diff CalCo API snapshots for the SQLite switch."
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    capture_parser = subparsers.add_parser("capture", help="capture a snapshot directory")
    capture_parser.add_argument("--base-url", required=True)
    capture_parser.add_argument("--refs", required=True)
    capture_parser.add_argument("--out", required=True)
    preflight_group = capture_parser.add_mutually_exclusive_group()
    preflight_group.add_argument(
        "--db-url",
        default=None,
        help="validation Postgres URL for read-only known-barcode preflight",
    )
    preflight_group.add_argument(
        "--sqlite-db",
        default=None,
        help="SQLite validation database path for read-only known-barcode preflight",
    )

    diff_parser = subparsers.add_parser("diff", help="diff two snapshot directories")
    diff_parser.add_argument("old_dir")
    diff_parser.add_argument("new_dir")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args_list = list(sys.argv[1:] if argv is None else argv)
    # Accept the legacy flag spelling ``--diff OLD NEW`` as well as ``diff``.
    if args_list and args_list[0] == "--diff":
        args_list = ["diff", *args_list[1:]]
    parser = _build_arg_parser()
    args = parser.parse_args(args_list)
    try:
        if args.command == "capture":
            capture_from_files(
                args.base_url,
                args.refs,
                args.out,
                db_url=args.db_url,
                sqlite_db=args.sqlite_db,
            )
            return 0
        if args.command == "diff":
            return run_diff(args.old_dir, args.new_dir)
    except SnapshotError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
