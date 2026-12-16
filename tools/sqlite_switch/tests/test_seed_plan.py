"""Pure planning tests for seed_fake_year.build_plan (no DB, HTTP, or clock)."""

from __future__ import annotations

import datetime as datetime_module
import json
import random as random_module
import re
import time
import uuid
from datetime import date
from decimal import Decimal
from typing import Any, Iterator

import pytest

import seed_fake_year as sf

UUID_RE = re.compile(
    r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-"
    r"[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
)
ALL_SLOTS = {"breakfast", "lunch", "dinner", "snack", "late_night_snack", None}


def _http_log_entries(plan: list[sf.Step]) -> Iterator[tuple[sf.Step, dict[str, Any], str]]:
    for step in plan:
        if step.is_sql:
            continue
        if step.path == "/api/logs/batch":
            assert isinstance(step.body, dict)
            for item in step.body["items"]:
                yield step, item, step.auth or ""
        elif step.method == "POST" and step.path in ("/api/logs", "/api/logs/ad-hoc"):
            assert isinstance(step.body, dict)
            yield step, step.body, step.auth or ""


def _walk_strings(value: Any) -> Iterator[str]:
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for item in value.values():
            yield from _walk_strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from _walk_strings(item)


def test_same_seed_produces_identical_plan() -> None:
    first = sf.build_plan("determinism-seed")
    second = sf.build_plan("determinism-seed")
    first_json = [sf.step_canonical_json(step) for step in first]
    second_json = [sf.step_canonical_json(step) for step in second]
    assert first_json == second_json
    # Default seed is the explicit default string, not ambient state.
    assert [sf.step_canonical_json(s) for s in sf.build_plan()] == [
        sf.step_canonical_json(s) for s in sf.build_plan(sf.DEFAULT_SEED)
    ]


def test_plan_ignores_ambient_clock_and_randomness(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    baseline = [sf.step_canonical_json(s) for s in sf.build_plan("ambient-seed")]

    class RaisingDateTime(datetime_module.datetime):
        @classmethod
        def now(cls, tz=None):  # type: ignore[override]
            raise AssertionError("datetime.now must not be called by build_plan")

        @classmethod
        def utcnow(cls):  # type: ignore[override]
            raise AssertionError("datetime.utcnow must not be called by build_plan")

    def boom(*_args: Any, **_kwargs: Any) -> Any:
        raise AssertionError("ambient clock/randomness must not be used by build_plan")

    with monkeypatch.context() as patch:
        patch.setattr(sf, "datetime", RaisingDateTime)
        patch.setattr(time, "time", boom)
        patch.setattr(uuid, "uuid4", boom)
        for name in (
            "random",
            "randint",
            "randrange",
            "choice",
            "choices",
            "shuffle",
            "sample",
            "seed",
            "uniform",
        ):
            if hasattr(random_module, name):
                patch.setattr(random_module, name, boom)
        patched = [sf.step_canonical_json(s) for s in sf.build_plan("ambient-seed")]

    assert patched == baseline

    # Server ids stay logical refs in every HTTP payload/path.
    plan = sf.build_plan("ambient-seed")
    for step in plan:
        if step.is_sql:
            continue
        assert step.path is not None
        assert not UUID_RE.search(step.path), step.path
        for text in _walk_strings(step.body):
            assert not UUID_RE.search(text), f"literal UUID in HTTP body: {text!r}"


def test_different_seed_changes_plan() -> None:
    first = sf.build_plan("seed-alpha")
    second = sf.build_plan("seed-beta")
    assert [sf.step_canonical_json(s) for s in first] != [
        sf.step_canonical_json(s) for s in second
    ]


def test_plan_covers_users_calendar_and_slots() -> None:
    plan = sf.build_plan("coverage-seed")
    steps_by_name = {step.name: step for step in plan}

    bootstrap = next(
        s for s in plan if not s.is_sql and s.path == "/api/auth/bootstrap/admin"
    )
    assert bootstrap.method == "POST"
    assert bootstrap.body["username"] == "admin"
    assert len(bootstrap.body["password"]) >= 8
    admin_creates = [
        s
        for s in plan
        if not s.is_sql
        and s.method == "POST"
        and s.path == "/api/admin/users"
    ]
    assert {s.body["username"] for s in admin_creates} == {"alex", "sam", "dora"}
    assert "auth-disable-dora" in steps_by_name

    window_start = sf.WINDOW_START
    window_end = sf.WINDOW_END
    alex_dates: set[date] = set()
    alex_logs = 0
    alex_slots: set[str | None] = set()
    sam_dates: set[date] = set()
    sam_logs = 0
    sam_slots: set[str | None] = set()
    for _step, item, user in _http_log_entries(plan):
        log_date = date.fromisoformat(item["log_date"])
        assert window_start <= log_date <= window_end, item["log_date"]
        if user == "alex":
            assert item["device_timezone"] == "Asia/Kolkata"
            alex_dates.add(log_date)
            alex_logs += 1
            alex_slots.add(item["meal_slot"])
        elif user == "sam":
            assert item["device_timezone"] == "America/Los_Angeles"
            sam_dates.add(log_date)
            sam_logs += 1
            sam_slots.add(item["meal_slot"])
        else:
            raise AssertionError(f"unexpected log user {user!r}")

    assert len(alex_dates) >= 360
    assert alex_logs >= 4000
    # ~12 logs/day: average stays close to 12 across logged days.
    assert 10 <= alex_logs / len(alex_dates) <= 14
    assert alex_slots == ALL_SLOTS
    assert sf.EMPTY_DAY_ALEX not in {d.isoformat() for d in alex_dates}

    assert 10 <= len(sam_dates) <= 100
    assert sam_logs >= 25
    assert {"2026-03-08", "2026-11-01", sf.SAM_NORMAL_DAY} <= {
        d.isoformat() for d in sam_dates
    }
    sorted_sam = sorted(sam_dates)
    gaps = [(b - a).days for a, b in zip(sorted_sam, sorted_sam[1:])]
    assert max(gaps) >= 14
    assert sam_slots <= ALL_SLOTS
    assert all(window_start <= d <= window_end for d in sam_dates)


def test_plan_covers_catalog_edge_cases() -> None:
    plan = sf.build_plan("catalog-seed")
    product_steps = [
        s
        for s in plan
        if not s.is_sql
        and s.method == "POST"
        and s.path == "/api/foods/custom"
    ]
    assert 55 <= len(product_steps) <= 65

    unicode_step = next(
        s for s in product_steps if "product:custom-02" in s.captures
    )
    assert unicode_step.body["name"] == "Crème brûlée 🍮 日本語"
    assert any(not ch.isascii() for ch in unicode_step.body["name"])
    assert "🍮" in unicode_step.body["name"]
    assert any(s.body["brand"] is None for s in product_steps)

    nutrient_amounts: set[Decimal] = set()
    for step in product_steps:
        body = step.body
        assert body["categories"], f"{body['name']} lacks categories"
        assert all(isinstance(cat, str) and cat.strip() for cat in body["categories"])
        codes = {n["code"] for n in body["nutrients"]}
        assert {"ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G"} <= codes
        assert len(codes) == len(body["nutrients"]), "duplicate nutrient code"
        for nutrient in body["nutrients"]:
            amount = Decimal(str(nutrient["amount_per_100g"]))
            assert amount >= 0
            nutrient_amounts.add(amount)
        assert body["servings"], f"{body['name']} lacks servings"
        seen_units = set()
        for serving in body["servings"]:
            assert Decimal(str(serving["grams_per_unit"])) > 0
            assert serving["unit"] not in seen_units
            seen_units.add(serving["unit"])
        if body["default_quantity"] is not None:
            assert Decimal(str(body["default_quantity"])) > 0
            assert body["default_unit"] in ({"g"} | seen_units)
        else:
            assert body["default_unit"] is None
    assert Decimal("0") in nutrient_amounts
    assert Decimal("0.000001") in nutrient_amounts
    assert Decimal("99999.123456") in nutrient_amounts

    meal_steps = [
        s
        for s in plan
        if not s.is_sql and s.method == "POST" and s.path == "/api/meals"
    ]
    assert 12 <= len(meal_steps) <= 18
    with_deleted = next(
        s
        for s in meal_steps
        if "meal:with-deleted-product" in s.captures
    )
    assert any(
        comp["item"]["id"] == "@product:custom-60"
        for comp in with_deleted.body["components"]
    )
    delete_index = next(
        i
        for i, s in enumerate(plan)
        if not s.is_sql and s.method == "DELETE" and s.path == "/api/foods/custom/@product:custom-60"
    )
    meal_index = plan.index(with_deleted)
    assert meal_index < delete_index

    # No HTTP step schedules a zero/negative quantity, serving, or default.
    for step in plan:
        if step.is_sql or step.body is None:
            continue

        def inspect(node: Any) -> None:
            if isinstance(node, dict):
                if "quantity" in node and isinstance(node["quantity"], dict):
                    assert Decimal(str(node["quantity"]["amount"])) > 0
                if "default_quantity" in node and node["default_quantity"] is not None:
                    assert Decimal(str(node["default_quantity"])) > 0
                if "servings" in node and isinstance(node["servings"], list):
                    for serving in node["servings"]:
                        assert Decimal(str(serving["grams_per_unit"])) > 0
                if "components" in node and isinstance(node["components"], list):
                    for component in node["components"]:
                        assert Decimal(str(component["quantity"]["amount"])) > 0
                for child in node.values():
                    inspect(child)
            elif isinstance(node, list):
                for child in node:
                    inspect(child)

        inspect(step.body)

    # Goal versions in SQL satisfy the macro formula at 6 dp.
    goal_statement = next(
        statement
        for step in plan
        if step.name == "sql-goal-versions"
        for statement in step.sql
    )
    rows = re.findall(
        r"'\d{4}-\d{2}-\d{2}', ([0-9.]+), ([0-9.]+), ([0-9.]+), ([0-9.]+)",
        goal_statement,
    )
    assert 4 <= len(rows) <= 5
    for calorie, protein, carbs, fat in rows:
        expected = Decimal(protein) * 4 + Decimal(carbs) * 4 + Decimal(fat) * 9
        assert Decimal(calorie) == expected


def test_plan_covers_journal_auth_and_sql_fixtures() -> None:
    plan = sf.build_plan("fixtures-seed")
    http_steps = [s for s in plan if not s.is_sql]
    sql_by_name = {s.name: s for s in plan if s.is_sql}

    # Ad-hoc, notes, edited logs, idempotency-keyed log.
    assert any(s.method == "POST" and s.path == "/api/logs/ad-hoc" for s in http_steps)
    log_entries = list(_http_log_entries(plan))
    assert any(item.get("notes") for _, item, _ in log_entries)
    put_steps = [
        s for s in http_steps if s.method == "PUT" and s.path and s.path.startswith("/api/logs/@log:edited-")
    ]
    assert len(put_steps) >= 1
    assert len({s.path for s in put_steps}) == len(put_steps)
    keyed = [
        s
        for s in http_steps
        if s.method == "POST" and s.path == "/api/logs" and s.body.get("idempotency_key")
    ]
    assert keyed
    assert any(s.body["idempotency_key"] == "seed-idem-alex-001" for s in keyed)

    # Goal versions + macro formula + diary prefs proper subset.
    assert "sql-goal-versions" in sql_by_name
    goal_statement = sql_by_name["sql-goal-versions"].sql[0]
    rows = re.findall(
        r"'\d{4}-\d{2}-\d{2}', ([0-9.]+), ([0-9.]+), ([0-9.]+), ([0-9.]+)",
        goal_statement,
    )
    assert 4 <= len(rows) <= 5
    for calorie, protein, carbs, fat in rows:
        assert Decimal(calorie) == (
            Decimal(protein) * 4 + Decimal(carbs) * 4 + Decimal(fat) * 9
        )
    pref_steps = [
        s for s in http_steps if s.method == "PUT" and s.path == "/api/diary-preferences"
    ]
    assert pref_steps
    all_slots = {"breakfast", "lunch", "dinner", "snack", "late_night_snack"}
    for step in pref_steps:
        slots = step.body["enabled_meal_slots"]
        assert set(slots) < all_slots and len(slots) == len(set(slots))

    # API keys active/revoked/expired via HTTP + SQL expiry coherence.
    key_creates = [
        s for s in http_steps if s.method == "POST" and s.path == "/api/auth/api-keys"
    ]
    assert len(key_creates) >= 4
    assert any("expires_in_days" not in s.body for s in key_creates)
    assert any(s.body.get("expires_in_days") == 1 for s in key_creates)
    assert any(
        s.method == "DELETE" and s.path and s.path.startswith("/api/auth/api-keys/@")
        for s in http_steps
    )
    backdate = "\n".join(sql_by_name["sql-backdate"].sql)
    assert "api_key_id:expired" in backdate
    assert "session_hash:alex-expired" in backdate

    # Sessions active/revoked/expired + SQL expiry.
    login_steps = [
        s for s in http_steps if s.method == "POST" and s.path == "/api/auth/login"
    ]
    assert len(login_steps) >= 5
    assert any(s.path == "/api/auth/logout" for s in http_steps)
    assert "sql-audit-events" in sql_by_name
    assert len(sf.AUDIT_EVENT_FIXTURES) >= 4

    # Two imports: staged-uncommitted and committed-with-errors.
    import_creates = [
        s for s in http_steps if s.method == "POST" and s.path == "/api/imports"
    ]
    assert len(import_creates) == 2
    staged_capture = next(s for s in import_creates if "import:staged" in s.captures)
    errored_capture = next(s for s in import_creates if "import:errors" in s.captures)
    assert staged_capture.body == {"source": "USDA"}
    assert errored_capture.body == {"source": "OFF"}
    assert any(
        s.path == "/api/imports/@import:staged/foods" for s in http_steps
    )
    assert any(
        s.path == "/api/imports/@import:staged/nutrients" for s in http_steps
    )
    assert any(
        s.path == "/api/imports/@import:staged/servings" for s in http_steps
    )
    assert not any(
        s.path == "/api/imports/@import:staged/commit" for s in http_steps
    )
    assert any(
        s.path == "/api/imports/@import:errors/commit" for s in http_steps
    )
    committed_nutrients = next(
        s.body["rows"]
        for s in http_steps
        if s.path == "/api/imports/@import:errors/nutrients"
    )
    unknown_rows = [row for row in committed_nutrients if row["nutrient_code"].startswith("VALIDATION_UNKNOWN")]
    assert len(unknown_rows) == 2
    assert {row["row_number"] for row in unknown_rows} == {101, 102}

    payload_updates = sql_by_name["sql-import-error-payloads"].sql
    assert len(payload_updates) == 2
    literals = []
    for statement in payload_updates:
        match = re.search(r"raw_payload = '((?:[^']|'')*)'::jsonb", statement)
        assert match, statement
        literal = match.group(1).replace("''", "'")
        literals.append(literal)
        assert "row_number = 101" in statement or "row_number = 102" in statement
        assert "{{ref:import:errors}}" in statement
    assert literals[0] != literals[1]
    assert json.loads(literals[0]) == json.loads(literals[1])
    assert json.dumps(json.loads(literals[0]), sort_keys=True) == json.dumps(
        json.loads(literals[1]), sort_keys=True
    )

    # Disabled user flow via HTTP.
    assert any(s.path and "/disable" in s.path for s in http_steps)
    assert any(s.path and "/reset-password" in s.path for s in http_steps)
