#!/usr/bin/env python3
"""Deterministic Phase 0 validation dataset generator for the SQLite switch.

The pure planning entry point is :func:`build_plan` (no clock, no unseeded
randomness, no server-minted ids). The execution layer resolves logical
``@...`` references from earlier HTTP responses, runs SQL-only fixture steps
against the validation database, and writes ``data/validation/seed_refs.json``.

Only the validation database is ever written. Every write-capable entry point
refuses a target whose database name is ``calco`` before connecting.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Mapping, Sequence
from zoneinfo import ZoneInfo

from db_guard import (
    DbGuardError,
    maintenance_url,
    require_dev_source,
    require_validation_backend,
    require_validation_target,
)
from pgtools import (
    APP_TABLES,
    PgToolsError,
    query_json_rows,
    query_scalar,
    run_psql,
    run_psql_bytes,
    run_psql_script,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
VALIDATION_DIR = REPO_ROOT / "data" / "validation"

DEFAULT_VALIDATION_DB_URL = "postgres://calco:calco@localhost:5432/calco_validation"
DEFAULT_DEV_DB_URL = "postgres://calco:calco@localhost:5432/calco"
DEFAULT_BACKEND_URL = "http://127.0.0.1:3101"
DEFAULT_SEED = "calco-phase0-validation-2026"

WINDOW_START = date(2025, 12, 16)
WINDOW_END = date(2026, 12, 15)

DST_SPRING = "2026-03-08"
DST_FALL = "2026-11-01"
EMPTY_DAY_ALEX = "2026-02-10"
EMPTY_DAY_SAM = "2026-03-15"
SAM_NORMAL_DAY = "2026-06-12"
GOAL_BEFORE = "2025-12-20"
GOAL_BETWEEN = "2026-06-15"
GOAL_AFTER = "2026-12-01"

ALEX_TZ = "Asia/Kolkata"
SAM_TZ = "America/Los_Angeles"
ADMIN_TZ = "UTC"

ADMIN_USERNAME = "admin"
ADMIN_PASSWORD = "Calco-Admin-Pass-2026!"
ALEX_USERNAME = "alex"
ALEX_PASSWORD = "Alex-Calco-Pass-2026!"
SAM_USERNAME = "sam"
SAM_PASSWORD = "Sam-Calco-Pass-2026!"
DORA_USERNAME = "dora"
DORA_PASSWORD = "Dora-Calco-Pass-2026!"
DORA_RESET_PASSWORD = "Dora-Calco-Reset-2026!"

MEAL_SLOTS: tuple[str | None, ...] = (
    "breakfast",
    "lunch",
    "dinner",
    "snack",
    "late_night_snack",
    None,
)

# Backdate window: all timestamps stay inside the validation year (a small
# margin around the edges avoids accidental ±1-day boundary failures).
BACKDATE_ANCHOR = "2025-12-16T00:00:01Z"
_WINDOW_ANCHOR_DT = datetime(2025, 12, 16, 0, 0, 1, tzinfo=timezone.utc)
_WINDOW_END_DT = datetime(2026, 12, 15, 23, 59, 0, tzinfo=timezone.utc)
BACKDATE_SPAN_US = int((_WINDOW_END_DT - _WINDOW_ANCHOR_DT).total_seconds() * 1_000_000)

# Food-log created_at placement: 85% same local day, 10% +1 day, 5% +2 days.
FOOD_LOG_DAY_MODULUS = 20
FOOD_LOG_SAME_DAY = 17
FOOD_LOG_END_CLAMP_DATE = date(2026, 12, 15)
FOOD_LOG_PREV_END_CLAMP_DATE = date(2026, 12, 14)
FOOD_LOG_LOCAL_START_HOUR = 6
FOOD_LOG_SECOND_MULTIPLIER = 7
FOOD_LOG_SECONDS_MODULUS = 43200

# All active seeded sessions/keys must stay usable by a live backend in later
# phases; expired/revoked fixtures stay inside the validation year.
ACTIVE_SESSION_EXPIRES_AT = datetime(2036, 12, 16, 23, 59, 59, tzinfo=timezone.utc)
ACTIVE_API_KEY_EXPIRES_AT = datetime(2036, 12, 16, 23, 59, 59, tzinfo=timezone.utc)
SESSION_REVOKED_BASE = datetime(2026, 9, 1, 0, 0, 0, tzinfo=timezone.utc)
SESSION_EXPIRED_BASE = datetime(2026, 2, 1, 0, 0, 0, tzinfo=timezone.utc)
SESSION_ACTIVE_BASE = datetime(2026, 12, 10, 0, 0, 0, tzinfo=timezone.utc)
API_KEY_REVOKED_BASE = datetime(2026, 8, 1, 0, 0, 0, tzinfo=timezone.utc)
API_KEY_EXPIRED_BASE = datetime(2026, 3, 1, 0, 0, 0, tzinfo=timezone.utc)
API_KEY_ACTIVE_BASE = datetime(2026, 11, 1, 0, 0, 0, tzinfo=timezone.utc)
GENERIC_UPDATED_DELAY_US = 1_000_000
EDITED_LOG_UPDATE_DELAY_US = 60_000_000
GOAL_BACKDATE_BASE = datetime(2026, 1, 1, 0, 0, 0, tzinfo=timezone.utc)
GOAL_CREATED_RN_STEP_US = 86_400 * 1_000_000
SESSION_REVOKED_LAST_SEEN_DELAY_US = 30 * 60 * 1_000_000
SESSION_REVOKED_EXPIRES_DELAY_US = 7 * 86_400 * 1_000_000
SESSION_REVOKED_AT_DELAY_US = 3_600 * 1_000_000
SESSION_EXPIRED_EXPIRES_DELAY_US = 86_400 * 1_000_000
API_KEY_REVOKED_LAST_USED_DELAY_US = 30 * 60 * 1_000_000
API_KEY_REVOKED_EXPIRES_DELAY_US = 30 * 86_400 * 1_000_000
API_KEY_REVOKED_AT_DELAY_US = 86_400 * 1_000_000
API_KEY_EXPIRED_LAST_USED_DELAY_US = 2 * 3_600 * 1_000_000
API_KEY_EXPIRED_EXPIRES_DELAY_US = 14 * 86_400 * 1_000_000
API_KEY_ACTIVE_LAST_USED_DELAY_US = 3_600 * 1_000_000


class SeedError(RuntimeError):
    """Fatal seed planning/execution error."""


@dataclass(frozen=True)
class Step:
    """One ordered plan step: an HTTP request or a SQL-only fixture batch."""

    name: str
    method: str | None = None
    path: str | None = None
    body: Any = None
    auth: str | None = None
    captures: Mapping[str, str] = field(default_factory=dict)
    sql: tuple[str, ...] = ()
    expect_status: int | None = None

    @property
    def is_sql(self) -> bool:
        return self.method is None

    def to_dict(self) -> dict[str, Any]:
        return {
            "name": self.name,
            "method": self.method,
            "path": self.path,
            "body": self.body,
            "auth": self.auth,
            "captures": dict(self.captures),
            "sql": list(self.sql),
            "expect_status": self.expect_status,
        }


def step_canonical_json(step: Step) -> str:
    """Byte-stable canonical JSON of one step, preserving body key order."""
    return json.dumps(
        step.to_dict(),
        ensure_ascii=False,
        separators=(",", ":"),
        allow_nan=False,
    )


class DeterministicRandom:
    """Tiny hash-stream PRNG; independent of the global ``random`` module."""

    def __init__(self, seed: str) -> None:
        self._seed = str(seed)
        self._counter = 0

    def _next_u64(self) -> int:
        digest = hashlib.sha256(
            f"{self._seed}:rng:{self._counter}".encode("utf-8")
        ).digest()
        self._counter += 1
        return int.from_bytes(digest[:8], "big")

    def randint(self, low: int, high: int) -> int:
        if low > high:
            raise ValueError("empty randint range")
        return low + self._next_u64() % (high - low + 1)

    def choice(self, values: Sequence[Any]) -> Any:
        if not values:
            raise ValueError("empty choice sequence")
        return values[self.randint(0, len(values) - 1)]

    def sample(self, values: Sequence[Any], count: int) -> list[Any]:
        pool = list(values)
        if count > len(pool):
            count = len(pool)
        result = []
        for _ in range(count):
            index = self.randint(0, len(pool) - 1)
            result.append(pool.pop(index))
        return result


def deterministic_uuid(seed: str, label: str) -> str:
    """Seed-derived UUID (v4-shaped) without calling ``uuid.uuid4``."""
    digest = hashlib.sha256(f"{seed}:uuid:{label}".encode("utf-8")).digest()
    raw = bytearray(digest[:16])
    raw[6] = (raw[6] & 0x0F) | 0x40
    raw[8] = (raw[8] & 0x3F) | 0x80
    text = raw.hex()
    return f"{text[:8]}-{text[8:12]}-{text[12:16]}-{text[16:20]}-{text[20:32]}"


def _window_dates() -> list[date]:
    return [WINDOW_START + timedelta(days=offset) for offset in range((WINDOW_END - WINDOW_START).days + 1)]


def _format_amount(value: int, scale: int = 3) -> str:
    """Plain decimal string with trailing zeros trimmed (never exponent)."""
    if scale <= 0:
        return str(value)
    negative = value < 0
    value = abs(value)
    whole, frac = divmod(value, 10**scale)
    frac_text = f"{frac:0{scale}d}".rstrip("0")
    sign = "-" if negative and (whole or frac_text) else ""
    if frac_text:
        return f"{sign}{whole}.{frac_text}"
    return f"{sign}{whole}"


def _pick_log_item(rng: DeterministicRandom) -> tuple[dict[str, Any], dict[str, Any]]:
    roll = rng.randint(0, 99)
    if roll < 42:
        ref = f"product:global-sample-{rng.randint(1, 6)}"
        amount = rng.choice([30, 40, 50, 60, 75, 80, 100, 125, 150, 175, 200, 250, 300])
        return (
            {"type": "product", "id": f"@{ref}"},
            {"amount": str(amount), "unit": "g"},
        )
    if roll < 88:
        index = rng.randint(1, 59)
        if index == 5:  # keep the extreme 99999.123456 row out of logs
            index = 7
        ref = f"product:custom-{index:02d}"
        if rng.randint(0, 99) < 30:
            amount = rng.choice(["0.5", "1", "1.5", "2"])
            return (
                {"type": "product", "id": f"@{ref}"},
                {"amount": amount, "unit": "serving"},
            )
        amount = rng.choice([25, 50, 75, 100, 120, 150, 180, 200, 250, 300])
        return (
            {"type": "product", "id": f"@{ref}"},
            {"amount": str(amount), "unit": "g"},
        )
    ref = f"meal:{rng.randint(1, 14):02d}"
    amount = rng.choice([150, 200, 250, 300, 350])
    return (
        {"type": "meal", "id": f"@{ref}"},
        {"amount": str(amount), "unit": "g"},
    )


def _maybe_note(rng: DeterministicRandom) -> str | None:
    if rng.randint(0, 15) != 0:
        return None
    return rng.choice(
        [
            "post-run meal",
            "homemade 🍲",
            "café lunch",
            "late snack",
            "shared with Sam",
            "big portion",
        ]
    )


def _custom_products(seed: str, rng: DeterministicRandom) -> list[dict[str, Any]]:
    category_sets = [
        ["breakfast", "validation"],
        ["lunch", "validation"],
        ["dinner", "validation"],
        ["snacks", "validation"],
        ["dessert", "validation"],
        ["high-protein", "validation", "dinner"],
        ["café", "validation"],
    ]
    products: list[dict[str, Any]] = []
    optional_codes = [
        "FIBER_G",
        "SUGAR_G",
        "SODIUM_MG",
        "VITAMIN_C_MG",
        "CALCIUM_MG",
        "TRANS_FAT_G",
    ]
    for index in range(1, 61):
        ref = f"product:custom-{index:02d}"
        if index == 2:
            name = "Crème brûlée 🍮 日本語"
        elif index == 17:
            name = "Jalapeño Popper 🌶️"
        elif index == 33:
            name = "Sushi Bowl 🍣 (Validation)"
        elif index == 60:
            name = "Validation Deleted Custom Food"
        else:
            name = f"Validation Custom Food {index:02d}"
        if index == 2:
            brand: str | None = "Café ☕"
        elif index == 3 or index % 5 == 0:
            brand = None
        else:
            brand = f"Validation Brand {index % 7:02d}"
        categories = list(category_sets[(index - 1) % len(category_sets)])
        serve_grams = rng.randint(30, 180)
        servings = [{"unit": "serving", "grams_per_unit": str(serve_grams)}]
        if index % 4 == 0:
            servings.append({"unit": "slice", "grams_per_unit": str(rng.randint(15, 60))})
        if index % 3 == 0:
            default_quantity: str | None = None
            default_unit: str | None = None
        elif index % 3 == 1:
            default_quantity = "100"
            default_unit = "g"
        else:
            default_quantity = "1.5" if index == 6 else "1"
            default_unit = "serving"

        energy = rng.randint(45_000, 550_000)
        protein = rng.randint(0, 35_000)
        carbs = rng.randint(0, 70_000)
        fat = rng.randint(0, 30_000)
        nutrient_specs: list[tuple[str, str]] = [
            ("ENERGY_KCAL", _format_amount(energy)),
            ("PROTEIN_G", _format_amount(protein)),
            ("CARBS_G", _format_amount(carbs)),
            ("FAT_G", _format_amount(fat)),
        ]
        for offset, code in enumerate(optional_codes):
            if code == "SODIUM_MG":
                amount = str(rng.randint(0, 900))
            elif code == "SUGAR_G":
                amount = _format_amount(rng.randint(0, 40_000))
            else:
                amount = _format_amount(rng.randint(0, 25_000))
            if (index + offset) % 5 == 0:
                amount = "0"
            nutrient_specs.append((code, amount))

        if index == 4:
            nutrient_specs = [
                (code, amount) for code, amount in nutrient_specs if code != "PROTEIN_G"
            ]
            nutrient_specs.insert(1, ("PROTEIN_G", "0"))
            nutrient_specs.append(("VITAMIN_D_UG", "0.000001"))
            nutrient_specs = [
                (code, "0" if (code == "FAT_G" or code == "ENERGY_KCAL") else amount)
                for code, amount in nutrient_specs
            ]
        if index == 6:
            nutrient_specs.append(("VITAMIN_D_UG", "0.000001"))
        if index == 5:
            nutrient_specs = [
                (code, amount) for code, amount in nutrient_specs if code != "SODIUM_MG"
            ]
            nutrient_specs.append(("SODIUM_MG", "99999.123456"))

        # De-duplicate while preserving order (required codes are unique above).
        seen: set[str] = set()
        nutrients: list[dict[str, Any]] = []
        for code, amount in nutrient_specs:
            if code in seen:
                continue
            seen.add(code)
            nutrients.append(
                {
                    "code": code,
                    "amount_per_100g": amount,
                    "source": "validation",
                    "confidence": "approved" if index % 2 else None,
                }
            )

        products.append(
            {
                "ref": ref,
                "index": index,
                "body": {
                    "name": name,
                    "brand": brand,
                    "categories": categories,
                    "default_quantity": default_quantity,
                    "default_unit": default_unit,
                    "nutrients": nutrients,
                    "servings": servings,
                },
            }
        )
    return products


def sql_interval(us: int) -> str:
    """Render an exact microsecond delta as a PostgreSQL interval literal."""
    sign = "-" if us < 0 else ""
    value = abs(us)
    for unit_us, unit in (
        (86_400 * 1_000_000, "days"),
        (3_600 * 1_000_000, "hours"),
        (60 * 1_000_000, "minutes"),
        (1_000_000, "seconds"),
    ):
        if value % unit_us == 0:
            return f"INTERVAL '{sign}{value // unit_us} {unit}'"
    return f"INTERVAL '{sign}{value} microseconds'"


def sql_timestamp(value: datetime) -> str:
    """Render an aware UTC datetime as a PostgreSQL timestamptz literal."""
    utc = value.astimezone(timezone.utc)
    fraction = f".{utc.microsecond:06d}" if utc.microsecond else ""
    return (
        f"TIMESTAMPTZ '{utc.year:04d}-{utc.month:02d}-{utc.day:02d}"
        f"T{utc.hour:02d}:{utc.minute:02d}:{utc.second:02d}{fraction}Z'"
    )


def food_log_day_offset(rn: int) -> int:
    """Raw day-offset residue rule for a food log row number."""
    residue = rn % FOOD_LOG_DAY_MODULUS
    if residue in (FOOD_LOG_SAME_DAY, FOOD_LOG_SAME_DAY + 1):
        return 1
    if residue == FOOD_LOG_SAME_DAY + 2:
        return 2
    return 0


def clamped_food_log_day_offset(log_date: date, rn: int) -> int:
    """Day offset after clamping the tail of the validation window."""
    if log_date >= FOOD_LOG_END_CLAMP_DATE:
        return 0
    if (
        log_date == FOOD_LOG_PREV_END_CLAMP_DATE
        and rn % FOOD_LOG_DAY_MODULUS == FOOD_LOG_SAME_DAY + 2
    ):
        return 1
    return food_log_day_offset(rn)


def _generic_created_sql() -> str:
    return (
        "TIMESTAMPTZ "
        f"'{BACKDATE_ANCHOR}' + "
        "(((ordered.rn - 1)::numeric * "
        f"{BACKDATE_SPAN_US}::numeric / GREATEST(ordered.n, 1)::numeric)::bigint"
        " * INTERVAL '1 microsecond')"
    )


def build_backdate_sql(edited_log_refs: Sequence[str]) -> tuple[str, ...]:
    """SQL statements generated from the pure backdate assignment rules."""
    statements: list[str] = []
    created_sql = _generic_created_sql()
    updated_sql = (
        f"{created_sql} + {sql_interval(GENERIC_UPDATED_DELAY_US)}"
    )

    def generic_id_table(
        table: str,
        *,
        pk: str = "id",
        created_only: bool = False,
        extra_where: str = "",
    ) -> None:
        where_clause = f" WHERE {extra_where}" if extra_where else ""
        set_clause = f"created_at = {created_sql}"
        if not created_only:
            set_clause += f",\n    updated_at = {updated_sql}"
        statements.append(
            "WITH ordered AS (\n"
            f'    SELECT "{pk}", row_number() OVER (ORDER BY "{pk}") AS rn, '
            "count(*) OVER () AS n\n"
            f'    FROM "{table}"{where_clause}\n'
            ")\n"
            f'UPDATE "{table}" AS t\nSET {set_clause}\n'
            f'FROM ordered\nWHERE t."{pk}" = ordered."{pk}";'
        )

    generic_id_table("identities")
    generic_id_table("user_profiles")
    generic_id_table("auth_audit_events", created_only=True)
    generic_id_table("nutrients", created_only=True)

    generic_id_table("products", extra_where="id <> {{ref:product:deleted}}")
    statements.append(
        "WITH ordered AS (\n"
        "    SELECT ctid, row_number() OVER (ORDER BY product_id, nutrient_id) AS rn, "
        "count(*) OVER () AS n\n"
        "    FROM product_nutrients\n"
        ")\n"
        "UPDATE product_nutrients AS t\n"
        f"SET created_at = {created_sql},\n"
        f"    updated_at = {updated_sql}\n"
        "FROM ordered\nWHERE t.ctid = ordered.ctid;"
    )
    generic_id_table("product_servings", created_only=True)

    statements.append(
        "UPDATE products\n"
        "SET created_at = TIMESTAMPTZ '2026-01-10T00:00:00.123456Z',\n"
        "    updated_at = TIMESTAMPTZ '2026-01-10T00:00:01.123456Z',\n"
        "    deleted_at = TIMESTAMPTZ '2026-02-10T00:00:00.123456Z'\n"
        "WHERE id = {{ref:product:deleted}};"
    )
    statements.append(
        "UPDATE products\n"
        f"SET deleted_at = created_at + {sql_interval(3_600 * 1_000_000)}\n"
        "WHERE deleted_at IS NOT NULL AND id <> {{ref:product:deleted}};"
    )

    offset_to_residues: dict[int, list[int]] = {}
    for residue in range(FOOD_LOG_DAY_MODULUS):
        offset = 1 if residue in (FOOD_LOG_SAME_DAY, FOOD_LOG_SAME_DAY + 1) else (
            2 if residue == FOOD_LOG_SAME_DAY + 2 else 0
        )
        offset_to_residues.setdefault(offset, []).append(residue)
    offset_one_residues = ", ".join(
        str(residue) for residue in offset_to_residues.get(1, [])
    )
    offset_two_residue = str(offset_to_residues.get(2, [0])[0])
    food_log_case = (
        "CASE\n"
        f"           WHEN ordered.log_date >= DATE '{FOOD_LOG_END_CLAMP_DATE.isoformat()}' THEN 0\n"
        f"           WHEN ordered.log_date = DATE '{FOOD_LOG_PREV_END_CLAMP_DATE.isoformat()}'\n"
        f"                AND ordered.rn % {FOOD_LOG_DAY_MODULUS} = {offset_two_residue} THEN 1\n"
        f"           WHEN ordered.rn % {FOOD_LOG_DAY_MODULUS} IN ({offset_one_residues}) THEN 1\n"
        f"           WHEN ordered.rn % {FOOD_LOG_DAY_MODULUS} = {offset_two_residue} THEN 2\n"
        "           ELSE 0\n"
        "       END"
    )
    statements.append(
        "WITH ordered AS (\n"
        "    SELECT ctid,\n"
        "           row_number() OVER (ORDER BY log_date, user_id, id) AS rn,\n"
        "           log_date,\n"
        "           COALESCE(device_timezone, 'UTC') AS tz\n"
        "    FROM food_logs\n"
        ")\n"
        "UPDATE food_logs AS fl\n"
        "SET created_at = (\n"
        "    (ordered.log_date\n"
        f"     + {food_log_case})::timestamp\n"
        f"    + INTERVAL '{FOOD_LOG_LOCAL_START_HOUR} hours'\n"
        f"    + ((ordered.rn * {FOOD_LOG_SECOND_MULTIPLIER}) % {FOOD_LOG_SECONDS_MODULUS}) * INTERVAL '1 second'\n"
        "    + ordered.rn * INTERVAL '1 microsecond'\n"
        ") AT TIME ZONE ordered.tz\n"
        "FROM ordered\nWHERE fl.ctid = ordered.ctid;"
    )
    statements.append("UPDATE food_logs SET updated_at = created_at;")
    for ref in edited_log_refs:
        statements.append(
            "UPDATE food_logs\n"
            f"SET updated_at = created_at + {sql_interval(EDITED_LOG_UPDATE_DELAY_US)}\n"
            f"WHERE id = {{{{ref:{ref}}}}};"
        )

    generic_id_table(
        "meals",
        extra_where="id <> {{ref:meal:with-deleted-product}}",
    )
    statements.append(
        "UPDATE meals\n"
        "SET created_at = TIMESTAMPTZ '2026-01-20T00:00:00.123456Z',\n"
        "    updated_at = TIMESTAMPTZ '2026-01-20T00:00:01.123456Z'\n"
        "WHERE id = {{ref:meal:with-deleted-product}};"
    )
    generic_id_table("meal_components", created_only=True)

    generic_id_table("imports", created_only=True)
    import_delay = sql_interval(5 * 60 * 1_000_000)
    statements.append(
        "UPDATE imports\n"
        f"SET committed_at = created_at + {import_delay}\n"
        "WHERE committed_at IS NOT NULL;"
    )
    statements.append(
        "UPDATE imports\n"
        f"SET failed_at = created_at + {import_delay}\n"
        "WHERE failed_at IS NOT NULL;"
    )
    generic_id_table("import_errors", created_only=True)

    goal_base = sql_timestamp(GOAL_BACKDATE_BASE)
    goal_rn_step = sql_interval(GOAL_CREATED_RN_STEP_US)
    statements.append(
        "WITH ordered AS (\n"
        "    SELECT id, effective_from,\n"
        "           row_number() OVER (ORDER BY effective_from, user_id, id) AS rn\n"
        "    FROM goal_target_versions\n"
        ")\n"
        "UPDATE goal_target_versions AS g\n"
        f"SET created_at = {goal_base} + (ordered.rn * {goal_rn_step}),\n"
        f"    updated_at = {goal_base} + (ordered.rn * {goal_rn_step}) "
        f"+ {sql_interval(GENERIC_UPDATED_DELAY_US)}\n"
        "FROM ordered\nWHERE g.id = ordered.id;"
    )

    generic_id_table("diary_preferences", pk="user_id")

    statements.append(
        "WITH ordered AS (\n"
        "    SELECT id, row_number() OVER (ORDER BY id) AS rn\n"
        "    FROM sessions\n"
        ")\n"
        "UPDATE sessions AS s\n"
        "SET created_at = CASE\n"
        "    WHEN s.revoked_at IS NOT NULL\n"
        f"        THEN {sql_timestamp(SESSION_REVOKED_BASE)}\n"
        f"             + (ordered.rn * {sql_interval(60_000_000)})\n"
        "    WHEN s.session_token_hash = {{session_hash:alex-expired}}\n"
        f"        THEN {sql_timestamp(SESSION_EXPIRED_BASE)}\n"
        f"             + (ordered.rn * {sql_interval(60_000_000)})\n"
        f"    ELSE {sql_timestamp(SESSION_ACTIVE_BASE)}\n"
        f"         + (ordered.rn * {sql_interval(600_000_000)})\n"
        "    END\n"
        "FROM ordered\nWHERE s.id = ordered.id;"
    )
    statements.append(
        "UPDATE sessions\n"
        "SET last_seen_at = CASE\n"
        f"        WHEN revoked_at IS NOT NULL THEN created_at + {sql_interval(SESSION_REVOKED_LAST_SEEN_DELAY_US)}\n"
        "        ELSE created_at\n"
        "    END,\n"
        "    expires_at = CASE\n"
        f"        WHEN revoked_at IS NOT NULL THEN created_at + {sql_interval(SESSION_REVOKED_EXPIRES_DELAY_US)}\n"
        "        WHEN session_token_hash = {{session_hash:alex-expired}}\n"
        f"            THEN created_at + {sql_interval(SESSION_EXPIRED_EXPIRES_DELAY_US)}\n"
        f"        ELSE {sql_timestamp(ACTIVE_SESSION_EXPIRES_AT)}\n"
        "    END,\n"
        "    revoked_at = CASE\n"
        f"        WHEN revoked_at IS NOT NULL THEN created_at + {sql_interval(SESSION_REVOKED_AT_DELAY_US)}\n"
        "        ELSE NULL\n"
        "    END;"
    )

    statements.append(
        "WITH ordered AS (\n"
        "    SELECT id, row_number() OVER (ORDER BY id) AS rn\n"
        "    FROM api_keys\n"
        ")\n"
        "UPDATE api_keys AS k\n"
        "SET created_at = CASE\n"
        "    WHEN k.revoked_at IS NOT NULL\n"
        f"        THEN {sql_timestamp(API_KEY_REVOKED_BASE)}\n"
        f"             + (ordered.rn * {sql_interval(60_000_000)})\n"
        "    WHEN k.id = {{ref:api_key_id:expired}}\n"
        f"        THEN {sql_timestamp(API_KEY_EXPIRED_BASE)}\n"
        f"             + (ordered.rn * {sql_interval(60_000_000)})\n"
        f"    ELSE {sql_timestamp(API_KEY_ACTIVE_BASE)}\n"
        f"         + (ordered.rn * {sql_interval(60_000_000)})\n"
        "    END\n"
        "FROM ordered\nWHERE k.id = ordered.id;"
    )
    statements.append(
        "UPDATE api_keys\n"
        "SET last_used_at = CASE\n"
        f"        WHEN revoked_at IS NOT NULL THEN created_at + {sql_interval(API_KEY_REVOKED_LAST_USED_DELAY_US)}\n"
        "        WHEN id = {{ref:api_key_id:expired}}\n"
        f"            THEN created_at + {sql_interval(API_KEY_EXPIRED_LAST_USED_DELAY_US)}\n"
        f"        ELSE created_at + {sql_interval(API_KEY_ACTIVE_LAST_USED_DELAY_US)}\n"
        "    END,\n"
        "    expires_at = CASE\n"
        f"        WHEN revoked_at IS NOT NULL THEN created_at + {sql_interval(API_KEY_REVOKED_EXPIRES_DELAY_US)}\n"
        "        WHEN id = {{ref:api_key_id:expired}}\n"
        f"            THEN created_at + {sql_interval(API_KEY_EXPIRED_EXPIRES_DELAY_US)}\n"
        f"        ELSE {sql_timestamp(ACTIVE_API_KEY_EXPIRES_AT)}\n"
        "    END,\n"
        "    revoked_at = CASE\n"
        f"        WHEN revoked_at IS NOT NULL THEN created_at + {sql_interval(API_KEY_REVOKED_AT_DELAY_US)}\n"
        "        ELSE NULL\n"
        "    END;"
    )
    return tuple(statements)




GOAL_VERSION_FIXTURES: tuple[tuple[str, str, int, int, int, int], ...] = (
    ("alex", "2026-01-01", 2100, 150, 240, 60),
    ("alex", "2026-05-01", 2270, 160, 250, 70),
    ("alex", "2026-08-01", 1855, 140, 200, 55),
    ("alex", "2026-11-01", 2395, 170, 260, 75),
    ("sam", "2026-01-01", 1650, 120, 180, 50),
)

AUDIT_EVENT_FIXTURES: tuple[tuple[str, str, str, str], ...] = (
    ("admin_bootstrapped", "admin", "admin", '{"username": "admin"}'),
    ("user_created", "admin", "alex", '{"username": "alex"}'),
    ("password_reset", "admin", "dora", '{"username": "dora"}'),
    ("user_disabled", "admin", "dora", '{"username": "dora"}'),
    ("api_key_revoked", "alex", "alex", '{"name": "Revoked validation"}'),
)


class _PlanBuilder:
    """Collects ordered plan steps for the per-domain builders."""

    def __init__(self, steps: list[Step]) -> None:
        self.steps = steps

    def add_http(
        self,
        name: str,
        method: str,
        path: str,
        *,
        auth: str = "none",
        body: Any = None,
        captures: Mapping[str, str] | None = None,
        expect_status: int | None = None,
    ) -> None:
        if expect_status is None:
            expect_status = 204 if method == "DELETE" else (201 if method == "POST" else 200)
        self.steps.append(
            Step(
                name=name,
                method=method,
                path=path,
                body=body,
                auth=auth,
                captures=dict(captures or {}),
                expect_status=expect_status,
            )
        )

    def add_sql(self, name: str, statements: Sequence[str]) -> None:
        self.steps.append(Step(name=name, sql=tuple(statements)))


def _add_auth_steps(b: _PlanBuilder) -> None:
    b.add_http(
        "auth-bootstrap-admin",
        "POST",
        "/api/auth/bootstrap/admin",
        body={"username": ADMIN_USERNAME, "password": ADMIN_PASSWORD},
        expect_status=201,
        captures={"session:admin": "cookie", "identity:admin": "identity.id"},
    )
    for username, display_name, password in (
        (ALEX_USERNAME, "Alex Validation", ALEX_PASSWORD),
        (SAM_USERNAME, "Sam Validation", SAM_PASSWORD),
        (DORA_USERNAME, "Dora Disabled", DORA_PASSWORD),
    ):
        b.add_http(
            f"auth-create-{username}",
            "POST",
            "/api/admin/users",
            auth="admin",
            body={
                "username": username,
                "display_name": display_name,
                "initial_password": password,
            },
            expect_status=201,
            captures={
                f"user:{username}": "profile.id",
                f"identity:{username}": "identity.id",
            },
        )

    def add_login(step_name: str, user: str, password: str, session_key: str) -> None:
        b.add_http(
            step_name,
            "POST",
            "/api/auth/login",
            body={"username": user, "password": password},
            expect_status=200,
            captures={f"session:{session_key}": "cookie"},
        )

    add_login("auth-login-alex", ALEX_USERNAME, ALEX_PASSWORD, "alex")
    b.add_http(
        "api-key-create-alex-active",
        "POST",
        "/api/auth/api-keys",
        auth="alex",
        body={"name": "MCP validation", "scope": "read_write"},
        expect_status=201,
        captures={"api_key:alex": "token", "api_key_id:alex": "id"},
    )
    b.add_http(
        "api-key-create-alex-revoked",
        "POST",
        "/api/auth/api-keys",
        auth="alex",
        body={"name": "Revoked validation", "scope": "read"},
        expect_status=201,
        captures={"api_key_id:revoked": "id"},
    )
    b.add_http(
        "api-key-revoke-alex",
        "DELETE",
        "/api/auth/api-keys/@api_key_id:revoked",
        auth="alex",
        expect_status=204,
    )
    b.add_http(
        "api-key-create-alex-expired",
        "POST",
        "/api/auth/api-keys",
        auth="alex",
        body={"name": "Expired validation", "scope": "read", "expires_in_days": 1},
        expect_status=201,
        captures={"api_key_id:expired": "id"},
    )
    add_login("auth-login-alex-revoked", ALEX_USERNAME, ALEX_PASSWORD, "alex-revoked")
    b.add_http(
        "auth-logout-alex-revoked",
        "POST",
        "/api/auth/logout",
        auth="alex-revoked",
        expect_status=200,
    )
    add_login("auth-login-alex-expired", ALEX_USERNAME, ALEX_PASSWORD, "alex-expired")

    add_login("auth-login-sam", SAM_USERNAME, SAM_PASSWORD, "sam")
    b.add_http(
        "api-key-create-sam-active",
        "POST",
        "/api/auth/api-keys",
        auth="sam",
        body={"name": "Sam MCP read", "scope": "read"},
        expect_status=201,
        captures={"api_key:sam": "token", "api_key_id:sam": "id"},
    )

    add_login("auth-login-dora-old", DORA_USERNAME, DORA_PASSWORD, "dora-old")
    b.add_http(
        "auth-reset-dora-password",
        "POST",
        "/api/admin/users/@user:dora/reset-password",
        auth="admin",
        body={"new_password": DORA_RESET_PASSWORD},
        expect_status=200,
    )
    add_login("auth-login-dora-mid", DORA_USERNAME, DORA_RESET_PASSWORD, "dora-mid")
    b.add_http(
        "auth-disable-dora",
        "POST",
        "/api/admin/users/@user:dora/disable",
        auth="admin",
        expect_status=200,
    )



def _add_catalog_steps(b: _PlanBuilder, seed: str, rng: DeterministicRandom) -> None:
    products = _custom_products(seed, rng)
    for product in products:
        index = product["index"]
        captures = {product["ref"]: "id"}
        if index == 60:
            captures["product:deleted"] = "id"
        b.add_http(
            f"product-create-custom-{index:02d}",
            "POST",
            "/api/foods/custom",
            auth="alex",
            body=product["body"],
            expect_status=201,
            captures=captures,
        )



def _add_meal_and_pref_steps(b: _PlanBuilder, rng: DeterministicRandom) -> None:
    meal_step_refs: list[str] = []
    for meal_index in range(1, 15):
        owner = "alex" if meal_index <= 12 else "sam"
        component_count = rng.randint(2, 4)
        component_pool = (
            [f"product:custom-{i:02d}" for i in range(1, 56)]
            + [f"product:global-sample-{i}" for i in range(1, 7)]
        )
        chosen = rng.sample(component_pool, component_count)
        components = []
        for ref in chosen:
            components.append(
                {
                    "item": {"type": "product", "id": f"@{ref}"},
                    "quantity": {
                        "amount": str(rng.choice([40, 50, 60, 75, 80, 100, 120, 150])),
                        "unit": "g",
                    },
                }
            )
        total_quantity = (
            {"amount": str(rng.choice([250, 300, 350, 400, 450])), "unit": "g"}
            if meal_index % 2 == 0
            else None
        )
        meal_ref = f"meal:{meal_index:02d}"
        meal_step_refs.append(meal_ref)
        b.add_http(
            f"meal-create-{meal_index:02d}",
            "POST",
            "/api/meals",
            auth=owner,
            body={
                "name": f"Validation Meal {meal_index:02d}",
                "notes": f"Validation meal fixture {meal_index:02d}" if meal_index % 3 == 0 else None,
                "total_quantity": total_quantity,
                "components": components,
            },
            expect_status=201,
            captures={meal_ref: "id"},
        )

    b.add_http(
        "meal-create-with-deleted-product",
        "POST",
        "/api/meals",
        auth="alex",
        body={
            "name": "Meal With Deleted Product",
            "notes": "References the soft-deleted custom food",
            "total_quantity": {"amount": "250", "unit": "g"},
            "components": [
                {
                    "item": {"type": "product", "id": "@product:custom-60"},
                    "quantity": {"amount": "100", "unit": "g"},
                },
                {
                    "item": {"type": "product", "id": "@product:custom-01"},
                    "quantity": {"amount": "50", "unit": "g"},
                },
            ],
        },
        expect_status=201,
        captures={"meal:with-deleted-product": "id"},
    )
    b.add_http(
        "product-delete-custom-60",
        "DELETE",
        "/api/foods/custom/@product:custom-60",
        auth="alex",
        expect_status=204,
    )

    # ── Diary preferences (proper subsets of the five slots) ───────────────
    b.add_http(
        "diary-prefs-alex",
        "PUT",
        "/api/diary-preferences",
        auth="alex",
        body={"enabled_meal_slots": ["breakfast", "lunch", "dinner"]},
        expect_status=200,
    )
    b.add_http(
        "diary-prefs-sam",
        "PUT",
        "/api/diary-preferences",
        auth="sam",
        body={"enabled_meal_slots": ["breakfast", "snack", "late_night_snack"]},
        expect_status=200,
    )



def _add_log_steps(b: _PlanBuilder, rng: DeterministicRandom) -> list[str]:
    omitted_alex_days = {date(2026, 2, 10), date(2026, 5, 20), date(2026, 8, 15)}
    alex_items: list[dict[str, Any]] = []
    alex_dates = [d for d in _window_dates() if d not in omitted_alex_days]
    for day_index, day in enumerate(alex_dates):
        count = rng.randint(10, 14)
        if count < 12:
            count = 12
        if count > 13:
            count = 13
        for j in range(count):
            slot = MEAL_SLOTS[(j + day_index) % len(MEAL_SLOTS)]
            item, quantity = _pick_log_item(rng)
            alex_items.append(
                {
                    "log_date": day.isoformat(),
                    "meal_slot": slot,
                    "device_timezone": ALEX_TZ,
                    "item": item,
                    "quantity": quantity,
                    "notes": _maybe_note(rng),
                }
            )

    sam_dates = [
        date(2025, 12, 18),
        date(2026, 1, 5),
        date(2026, 1, 24),
        date(2026, 2, 12),
        date(2026, 3, 8),
        date(2026, 4, 2),
        date(2026, 4, 25),
        date(2026, 5, 18),
        date(2026, 6, 12),
        date(2026, 7, 8),
        date(2026, 8, 4),
        date(2026, 9, 1),
        date(2026, 9, 29),
        date(2026, 10, 20),
        date(2026, 11, 1),
        date(2026, 11, 18),
        date(2026, 12, 10),
    ]
    sam_items: list[dict[str, Any]] = []
    for day_index, day in enumerate(sam_dates):
        is_dst_day = day.isoformat() in (DST_SPRING, DST_FALL)
        count = 3 if is_dst_day else rng.randint(1, 2)
        for j in range(count):
            slot = MEAL_SLOTS[(j + day_index) % 5]
            item, quantity = _pick_log_item(rng)
            sam_items.append(
                {
                    "log_date": day.isoformat(),
                    "meal_slot": slot,
                    "device_timezone": SAM_TZ,
                    "item": item,
                    "quantity": quantity,
                    "notes": _maybe_note(rng),
                }
            )

    for user, items in (("alex", alex_items), ("sam", sam_items)):
        for chunk_index in range(0, len(items), 50):
            chunk = items[chunk_index : chunk_index + 50]
            b.add_http(
                f"logs-batch-{user}-{chunk_index // 50 + 1:03d}",
                "POST",
                "/api/logs/batch",
                auth=user,
                body={"items": chunk},
                expect_status=201,
            )

    # Edited logs: created individually so their ids can be captured and
    # updated with PUT, then marked updated_at > created_at by backdating.
    edited_specs = [
        ("2026-03-15", "product:custom-02", "150", "g"),
        ("2026-04-18", "product:custom-07", "120", "g"),
        ("2026-06-22", "product:global-sample-1", "200", "g"),
        ("2026-08-25", "meal:01", "250", "g"),
        ("2026-10-10", "product:custom-12", "1", "serving"),
        ("2026-12-05", "product:custom-09", "80", "g"),
    ]
    edited_refs: list[str] = []
    for index, (log_date, ref, amount, unit) in enumerate(edited_specs, start=1):
        log_ref = f"log:edited-{index:02d}"
        edited_refs.append(log_ref)
        item_type = "meal" if ref.startswith("meal:") else "product"
        b.add_http(
            f"log-edit-create-{index:02d}",
            "POST",
            "/api/logs",
            auth="alex",
            body={
                "log_date": log_date,
                "meal_slot": "lunch",
                "device_timezone": ALEX_TZ,
                "item": {"type": item_type, "id": f"@{ref}"},
                "quantity": {"amount": amount, "unit": unit},
                "notes": "before edit",
            },
            expect_status=201,
            captures={log_ref: "id"},
        )
        b.add_http(
            f"log-edit-update-{index:02d}",
            "PUT",
            f"/api/logs/@{log_ref}",
            auth="alex",
            body={
                "quantity": {"amount": amount, "unit": unit},
                "notes": f"edited log {index:02d}",
            },
            expect_status=200,
        )

    # Idempotency-keyed logs (individual POST /logs carries the key).
    b.add_http(
        "log-idempotent-alex",
        "POST",
        "/api/logs",
        auth="alex",
        body={
            "log_date": "2026-07-04",
            "meal_slot": "dinner",
            "device_timezone": ALEX_TZ,
            "item": {"type": "product", "id": "@product:custom-07"},
            "quantity": {"amount": "150", "unit": "g"},
            "notes": None,
            "idempotency_key": "seed-idem-alex-001",
        },
        expect_status=201,
        captures={"log:idempotent-alex": "id"},
    )
    b.add_http(
        "log-idempotent-sam",
        "POST",
        "/api/logs",
        auth="sam",
        body={
            "log_date": "2026-12-10",
            "meal_slot": "lunch",
            "device_timezone": SAM_TZ,
            "item": {"type": "product", "id": "@product:custom-07"},
            "quantity": {"amount": "120", "unit": "g"},
            "notes": "keyed lunch",
            "idempotency_key": "seed-idem-sam-001",
        },
        expect_status=201,
        captures={"log:idempotent-sam": "id"},
    )

    # Ad-hoc food logs.
    ad_hoc_specs = [
        (
            "alex",
            "2026-01-05",
            "breakfast",
            ALEX_TZ,
            "Paneer tikka wrap 🌯",
            "Homemade",
            {"energy": "420", "protein": "24", "carbs": "48", "fat": "18"},
            "ad-hoc breakfast",
        ),
        (
            "alex",
            "2026-04-12",
            "snack",
            ALEX_TZ,
            "Chai and biscuits",
            None,
            {"energy": "180", "protein": "4", "carbs": "28", "fat": "6"},
            None,
        ),
        (
            "alex",
            "2026-07-19",
            "dinner",
            ALEX_TZ,
            "Leftover dal rice",
            None,
            {"energy": "510", "protein": "18", "carbs": "82", "fat": "11"},
            None,
        ),
        (
            "alex",
            "2026-10-25",
            "late_night_snack",
            ALEX_TZ,
            "Midnight toast 🍞",
            None,
            {"energy": "210", "protein": "7", "carbs": "36", "fat": "4"},
            None,
        ),
        (
            "sam",
            "2026-01-24",
            "lunch",
            SAM_TZ,
            "Farmers market salad",
            None,
            {"energy": "330", "protein": "12", "carbs": "30", "fat": "18"},
            None,
        ),
        (
            "sam",
            "2026-09-29",
            "dinner",
            SAM_TZ,
            "Taco plate",
            "Local",
            {"energy": "640", "protein": "28", "carbs": "55", "fat": "30"},
            None,
        ),
    ]
    for index, (user, log_date, slot, tz, name, brand, macros, notes) in enumerate(
        ad_hoc_specs, start=1
    ):
        b.add_http(
            f"log-ad-hoc-{index:02d}",
            "POST",
            "/api/logs/ad-hoc",
            auth=user,
            body={
                "log_date": log_date,
                "meal_slot": slot,
                "device_timezone": tz,
                "name": name,
                "brand": brand,
                "quantity": {"amount": "1", "unit": "serving"},
                "nutrients": [
                    {"code": "ENERGY_KCAL", "amount": macros["energy"], "unit": "kcal"},
                    {"code": "PROTEIN_G", "amount": macros["protein"], "unit": "g"},
                    {"code": "CARBS_G", "amount": macros["carbs"], "unit": "g"},
                    {"code": "FAT_G", "amount": macros["fat"], "unit": "g"},
                    {"code": "FIBER_G", "amount": "6", "unit": "g"},
                ],
                "notes": notes,
            },
            expect_status=201,
            captures={"log:ad-hoc-01": "id"} if index == 1 else None,
        )
    return edited_refs


def _add_import_steps(b: _PlanBuilder) -> None:
    b.add_http(
        "import-create-staged",
        "POST",
        "/api/imports",
        auth="admin",
        body={"source": "USDA"},
        expect_status=201,
        captures={"import:staged": "id"},
    )
    b.add_http(
        "import-stage-staged-foods",
        "POST",
        "/api/imports/@import:staged/foods",
        auth="admin",
        body={
            "rows": [
                {
                    "row_number": 1,
                    "source": "USDA",
                    "source_id": "validation-staged-001",
                    "barcode": None,
                    "name": "Validation Staged Oats",
                    "brand": "Staged Brand",
                    "categories": ["validation", "snacks"],
                },
                {
                    "row_number": 2,
                    "source": "USDA",
                    "source_id": "validation-staged-002",
                    "barcode": None,
                    "name": "Validation Staged Beans",
                    "brand": None,
                    "categories": ["validation", "dinner"],
                },
            ]
        },
        expect_status=200,
    )
    b.add_http(
        "import-stage-staged-nutrients",
        "POST",
        "/api/imports/@import:staged/nutrients",
        auth="admin",
        body={
            "rows": [
                {
                    "row_number": 3,
                    "source": "USDA",
                    "source_id": "validation-staged-001",
                    "nutrient_code": "ENERGY_KCAL",
                    "amount_per_100g": "389",
                },
                {
                    "row_number": 4,
                    "source": "USDA",
                    "source_id": "validation-staged-001",
                    "nutrient_code": "PROTEIN_G",
                    "amount_per_100g": "16.9",
                },
                {
                    "row_number": 5,
                    "source": "USDA",
                    "source_id": "validation-staged-001",
                    "nutrient_code": "CARBS_G",
                    "amount_per_100g": "66.3",
                },
                {
                    "row_number": 6,
                    "source": "USDA",
                    "source_id": "validation-staged-001",
                    "nutrient_code": "FAT_G",
                    "amount_per_100g": "6.9",
                },
                {
                    "row_number": 7,
                    "source": "USDA",
                    "source_id": "validation-staged-002",
                    "nutrient_code": "ENERGY_KCAL",
                    "amount_per_100g": "347",
                },
            ]
        },
        expect_status=200,
    )
    b.add_http(
        "import-stage-staged-servings",
        "POST",
        "/api/imports/@import:staged/servings",
        auth="admin",
        body={
            "rows": [
                {
                    "row_number": 8,
                    "source": "USDA",
                    "source_id": "validation-staged-001",
                    "unit": "serving",
                    "grams_per_unit": "40",
                },
                {
                    "row_number": 9,
                    "source": "USDA",
                    "source_id": "validation-staged-002",
                    "unit": "serving",
                    "grams_per_unit": "90",
                },
            ]
        },
        expect_status=200,
    )

    b.add_http(
        "import-create-committed-errors",
        "POST",
        "/api/imports",
        auth="admin",
        body={"source": "OFF"},
        expect_status=201,
        captures={"import:errors": "id"},
    )
    b.add_http(
        "import-stage-committed-foods",
        "POST",
        "/api/imports/@import:errors/foods",
        auth="admin",
        body={
            "rows": [
                {
                    "row_number": 1,
                    "source": "OFF",
                    "source_id": "validation-committed-001",
                    "barcode": None,
                    "name": "Validation Committed Oat Bar",
                    "brand": "Validation",
                    "categories": ["snacks"],
                },
                {
                    "row_number": 2,
                    "source": "OFF",
                    "source_id": "validation-committed-002",
                    "barcode": None,
                    "name": "Validation Committed Trail Mix",
                    "brand": None,
                    "categories": ["snacks", "validation"],
                },
            ]
        },
        expect_status=200,
    )
    committed_nutrients = []
    row_number = 10
    for source_id, energy, protein, carbs, fat in (
        ("validation-committed-001", "410", "9", "62", "14"),
        ("validation-committed-002", "480", "14", "45", "26"),
    ):
        for code, amount in (
            ("ENERGY_KCAL", energy),
            ("PROTEIN_G", protein),
            ("CARBS_G", carbs),
            ("FAT_G", fat),
        ):
            committed_nutrients.append(
                {
                    "row_number": row_number,
                    "source": "OFF",
                    "source_id": source_id,
                    "nutrient_code": code,
                    "amount_per_100g": amount,
                }
            )
            row_number += 1
    for code, amount in (
        ("VALIDATION_UNKNOWN_A", "1"),
        ("VALIDATION_UNKNOWN_B", "2"),
    ):
        committed_nutrients.append(
            {
                "row_number": 100 + len(committed_nutrients) - 7,
                "source": "OFF",
                "source_id": "validation-committed-001",
                "nutrient_code": code,
                "amount_per_100g": amount,
            }
        )
    # Pin the two error rows to deterministic row numbers 101 and 102.
    committed_nutrients[-2]["row_number"] = 101
    committed_nutrients[-1]["row_number"] = 102
    b.add_http(
        "import-stage-committed-nutrients",
        "POST",
        "/api/imports/@import:errors/nutrients",
        auth="admin",
        body={"rows": committed_nutrients},
        expect_status=200,
    )
    b.add_http(
        "import-stage-committed-servings",
        "POST",
        "/api/imports/@import:errors/servings",
        auth="admin",
        body={
            "rows": [
                {
                    "row_number": 20,
                    "source": "OFF",
                    "source_id": "validation-committed-001",
                    "unit": "serving",
                    "grams_per_unit": "55",
                },
                {
                    "row_number": 21,
                    "source": "OFF",
                    "source_id": "validation-committed-002",
                    "unit": "serving",
                    "grams_per_unit": "35",
                },
            ]
        },
        expect_status=200,
    )
    b.add_http(
        "import-commit-committed-errors",
        "POST",
        "/api/imports/@import:errors/commit",
        auth="admin",
        expect_status=200,
    )



def _add_sql_fixture_steps(b: _PlanBuilder, seed: str, edited_refs: Sequence[str]) -> None:
    goal_values = []
    for index, (user, effective_from, cal, protein, carbs, fat) in enumerate(
        GOAL_VERSION_FIXTURES, start=1
    ):
        goal_id = deterministic_uuid(seed, f"goal-{index}")
        created = f"2026-{(index % 12) + 1:02d}-01T00:00:{index:02d}Z"
        goal_values.append(
            "("
            f"'{goal_id}', {{{{ref:user:{user}}}}}, DATE '{effective_from}', "
            f"{cal}, {protein}, {carbs}, {fat}, "
            f"TIMESTAMPTZ '{created}', TIMESTAMPTZ '{created}')"
        )
    b.add_sql(
        "sql-goal-versions",
        [
            "INSERT INTO goal_target_versions "
            "(id, user_id, effective_from, calorie_target, protein_target_g, "
            "carbs_target_g, fat_target_g, created_at, updated_at) VALUES\n  "
            + ",\n  ".join(goal_values)
            + ";"
        ],
    )

    audit_values = []
    for index, (event_type, actor, target, metadata) in enumerate(
        AUDIT_EVENT_FIXTURES, start=1
    ):
        event_id = deterministic_uuid(seed, f"audit-{index}")
        created = f"2026-01-{index:02d}T12:00:00Z"
        audit_values.append(
            "("
            f"'{event_id}', {{{{ref:identity:{actor}}}}}, "
            f"{{{{ref:identity:{target}}}}}, '{event_type}', "
            f"'{metadata}'::jsonb, TIMESTAMPTZ '{created}')"
        )
    b.add_sql(
        "sql-audit-events",
        [
            "INSERT INTO auth_audit_events "
            "(id, actor_identity_id, target_identity_id, event_type, metadata, created_at) VALUES\n  "
            + ",\n  ".join(audit_values)
            + ";"
        ],
    )

    b.add_sql(
        "sql-import-error-payloads",
        [
            "UPDATE import_errors\n"
            "SET raw_payload = '{\"source\":\"OFF\",\"codes\":[\"VALIDATION_UNKNOWN_A\",\"VALIDATION_UNKNOWN_B\"],\"meta\":{\"kind\":\"unknown-nutrient\",\"n\":2}}'::jsonb\n"
            "WHERE import_id = {{ref:import:errors}} AND row_number = 101;",
            "UPDATE import_errors\n"
            "SET raw_payload = '{ \"meta\": { \"n\": 2, \"kind\": \"unknown-nutrient\" }, \"codes\": [\"VALIDATION_UNKNOWN_A\", \"VALIDATION_UNKNOWN_B\"], \"source\": \"OFF\" }'::jsonb\n"
            "WHERE import_id = {{ref:import:errors}} AND row_number = 102;",
        ],
    )

    b.add_sql("sql-backdate", build_backdate_sql(edited_refs))


def build_plan(seed: str | None = None) -> list[Step]:
    """Build the fully deterministic ordered seed plan."""
    seed = DEFAULT_SEED if seed is None else str(seed)
    rng = DeterministicRandom(seed)
    steps: list[Step] = []
    builder = _PlanBuilder(steps)
    _add_auth_steps(builder)
    _add_catalog_steps(builder, seed, rng)
    _add_meal_and_pref_steps(builder, rng)
    edited_refs = _add_log_steps(builder, rng)
    _add_import_steps(builder)
    _add_sql_fixture_steps(builder, seed, edited_refs)
    return steps


def _plan_log_date_counts(plan: Sequence[Step]) -> dict[str, int]:
    counts: dict[str, int] = {}
    for step in plan:
        if step.is_sql:
            continue
        if step.path == "/api/logs/batch":
            for item in step.body["items"]:
                key = item["log_date"]
                counts[key] = counts.get(key, 0) + 1
        elif step.method == "POST" and step.path in ("/api/logs", "/api/logs/ad-hoc"):
            key = step.body["log_date"]
            counts[key] = counts.get(key, 0) + 1
    return counts


def expected_food_log_backdate_counts(seed: str | None = None) -> dict[str, int]:
    """Exact expected offset counts derived from the deterministic plan.

    Row numbers are assigned by date blocks (ORDER BY log_date, user_id, id);
    block-internal order does not affect residue counts, so the totals for
    same-day, +1 day, and +2 days are deterministic functions of the plan.
    """
    counts = _plan_log_date_counts(build_plan(seed))
    totals = {"same_day": 0, "next_day": 0, "day_after": 0}
    rn = 1
    for log_date_text in sorted(counts):
        log_date = date.fromisoformat(log_date_text)
        for _ in range(counts[log_date_text]):
            offset = clamped_food_log_day_offset(log_date, rn)
            if offset == 0:
                totals["same_day"] += 1
            elif offset == 1:
                totals["next_day"] += 1
            elif offset == 2:
                totals["day_after"] += 1
            else:
                raise SeedError(f"unexpected food log day offset {offset}")
            rn += 1
    totals["total"] = rn - 1
    return totals


# ─── Database / HTTP helpers ────────────────────────────────────────────────


def _copy_from_dev(
    dev_url: str,
    validation_url: str,
    select_sql: str,
    temp_columns: str,
    insert_sql: str,
) -> None:
    data = run_psql_bytes(
        dev_url,
        f"COPY ({select_sql}) TO STDOUT",
        readonly=True,
    )
    if data and not data.endswith("\n"):
        data += "\n"
    script = (
        "BEGIN;\n"
        f"CREATE TEMP TABLE _stage ({temp_columns});\n"
        "COPY _stage FROM STDIN;\n"
        + data
        + "\\.\n"
    )
    script += insert_sql + "\nCOMMIT;\n"
    run_psql_script(validation_url, script)


def reset_validation_database(url: str) -> None:
    db_name = require_validation_target(url)
    maintenance = maintenance_url(url)
    run_psql(
        maintenance,
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
        f"WHERE datname = '{db_name}' AND pid <> pg_backend_pid();",
    )
    run_psql(maintenance, f'DROP DATABASE IF EXISTS "{db_name}" WITH (FORCE);')
    run_psql(maintenance, f'CREATE DATABASE "{db_name}";')


def run_migrations(url: str) -> None:
    require_validation_target(url)
    env = os.environ.copy()
    env["DATABASE_URL"] = url
    sqlx = shutil.which("sqlx") or "sqlx"
    proc = subprocess.run(
        [
            sqlx,
            "migrate",
            "run",
            "--source",
            str(REPO_ROOT / "backend" / "migrations" / "postgres"),
            "--ignore-missing",
        ],
        cwd=REPO_ROOT / "backend",
        env=env,
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        raise SeedError(
            f"sqlx migrate failed ({proc.returncode}): "
            f"{proc.stderr.strip() or proc.stdout.strip()}"
        )


def analyze_database(url: str) -> None:
    """Refresh planner statistics after seeding/restoring."""
    require_validation_target(url)
    run_psql(url, "ANALYZE;")


def copy_global_catalog(dev_url: str, validation_url: str) -> dict[str, int]:
    """Copy global catalog rows read-only from ``calco`` into validation."""
    require_validation_target(validation_url)
    require_dev_source(dev_url)
    dev_nutrients = query_json_rows(
        dev_url,
        "SELECT code, id::text AS id FROM nutrients ORDER BY code",
        readonly=True,
    )
    val_nutrients = query_json_rows(
        validation_url,
        "SELECT code, id::text AS id FROM nutrients ORDER BY code",
    )
    dev_map = {row["code"]: row["id"] for row in dev_nutrients}
    val_map = {row["code"]: row["id"] for row in val_nutrients}
    if set(dev_map) != set(val_map):
        raise SeedError(
            "nutrient catalog mismatch between dev and validation: "
            f"dev-only={sorted(set(dev_map) - set(val_map))} "
            f"val-only={sorted(set(val_map) - set(dev_map))}"
        )
    ids_match = all(dev_map[code] == val_map[code] for code in dev_map)
    print(
        "catalog: nutrient ids "
        + ("match dev DB" if ids_match else "differ; mapping by nutrient code")
    )

    dev_product_count = int(
        query_scalar(
            dev_url,
            "SELECT count(*) FROM products WHERE user_id IS NULL",
            readonly=True,
        )
    )
    _copy_from_dev(
        dev_url,
        validation_url,
        "SELECT id, source, source_id, user_id, visibility, barcode, name, brand, "
        "default_quantity, default_unit, deleted_at, created_at, updated_at "
        "FROM products WHERE user_id IS NULL",
        "id uuid, source text, source_id text, user_id uuid, visibility text, "
        "barcode text, name text, brand text, default_quantity double precision, "
        "default_unit text, deleted_at timestamptz, created_at timestamptz, "
        "updated_at timestamptz",
        "INSERT INTO products (id, source, source_id, user_id, visibility, barcode, "
        "name, brand, default_quantity, default_unit, deleted_at, created_at, "
        "updated_at) SELECT id, source, source_id, user_id, visibility, barcode, "
        "name, brand, default_quantity, default_unit, deleted_at, created_at, "
        "updated_at FROM _stage;",
    )

    # product_nutrients: map dev nutrient UUIDs to validation nutrient ids by code.
    _copy_from_dev(
        dev_url,
        validation_url,
        "SELECT pn.product_id, n.code AS nutrient_code, pn.amount_per_100g, "
        "pn.source, pn.confidence, pn.created_at, pn.updated_at "
        "FROM product_nutrients pn "
        "JOIN nutrients n ON n.id = pn.nutrient_id "
        "JOIN products p ON p.id = pn.product_id "
        "WHERE p.user_id IS NULL",
        "product_id uuid, nutrient_code text, amount_per_100g double precision, "
        "source text, confidence text, created_at timestamptz, updated_at timestamptz",
        "DO $$ BEGIN\n"
        "    IF EXISTS (SELECT 1 FROM _stage s LEFT JOIN nutrients n ON n.code = s.nutrient_code WHERE n.id IS NULL) THEN\n"
        "        RAISE EXCEPTION 'unmapped nutrient code while copying product_nutrients';\n"
        "    END IF;\n"
        "END $$;\n"
        "INSERT INTO product_nutrients (product_id, nutrient_id, amount_per_100g, "
        "source, confidence, created_at, updated_at) "
        "SELECT s.product_id, n.id, s.amount_per_100g, s.source, s.confidence, "
        "s.created_at, s.updated_at FROM _stage s JOIN nutrients n ON n.code = s.nutrient_code;",
    )

    _copy_from_dev(
        dev_url,
        validation_url,
        "SELECT ps.id, ps.product_id, ps.unit, ps.grams_per_unit, ps.created_at, ps.position "
        "FROM product_servings ps JOIN products p ON p.id = ps.product_id "
        "WHERE p.user_id IS NULL",
        "id uuid, product_id uuid, unit text, grams_per_unit double precision, "
        "created_at timestamptz, position integer",
        "INSERT INTO product_servings (id, product_id, unit, grams_per_unit, "
        "created_at, position) SELECT id, product_id, unit, grams_per_unit, "
        "created_at, position FROM _stage;",
    )

    _copy_from_dev(
        dev_url,
        validation_url,
        "SELECT pc.product_id, pc.category FROM product_categories pc "
        "JOIN products p ON p.id = pc.product_id WHERE p.user_id IS NULL",
        "product_id uuid, category text",
        "INSERT INTO product_categories (product_id, category) "
        "SELECT product_id, category FROM _stage;",
    )

    counts = {
        "products": int(
            query_scalar(validation_url, "SELECT count(*) FROM products WHERE user_id IS NULL")
        ),
        "product_nutrients": int(
            query_scalar(
                validation_url,
                "SELECT count(*) FROM product_nutrients pn JOIN products p ON p.id = pn.product_id WHERE p.user_id IS NULL",
            )
        ),
        "product_servings": int(
            query_scalar(
                validation_url,
                "SELECT count(*) FROM product_servings ps JOIN products p ON p.id = ps.product_id WHERE p.user_id IS NULL",
            )
        ),
        "product_categories": int(
            query_scalar(
                validation_url,
                "SELECT count(*) FROM product_categories pc JOIN products p ON p.id = pc.product_id WHERE p.user_id IS NULL",
            )
        ),
    }
    if counts["products"] != dev_product_count:
        raise SeedError(
            f"copied product count {counts['products']} != dev count {dev_product_count}"
        )
    return counts


def resolve_catalog_refs(validation_url: str) -> tuple[dict[str, str], str]:
    """Pre-resolve deterministic global catalog refs + known barcode."""
    refs: dict[str, str] = {}
    samples: list[tuple[str, dict[str, Any]]] = []
    for source, slot in (("USDA", 1), ("OFF", 2), ("IFCT", 3), ("USDA", 4), ("OFF", 5), ("IFCT", 6)):
        rows = query_json_rows(
            validation_url,
            "SELECT p.id::text AS id, p.source, p.source_id, p.barcode, p.name, "
            "count(pn.nutrient_id) AS nutrient_count "
            "FROM products p LEFT JOIN product_nutrients pn ON pn.product_id = p.id "
            "WHERE p.user_id IS NULL AND p.deleted_at IS NULL AND p.source = "
            f"'{source}' GROUP BY p.id, p.source, p.source_id, p.barcode, p.name "
            "ORDER BY nutrient_count DESC, p.source_id NULLS LAST, p.id LIMIT 2",
        )
        if not rows:
            raise SeedError(f"no global {source} product found after catalog copy")
        # slots 1/2 -> first USDA/OFF/IFCT; slots 4/5/6 -> second row.
        sample_pick = rows[0] if slot <= 3 else (rows[1] if len(rows) > 1 else rows[0])
        samples.append((f"product:global-sample-{slot}", sample_pick))
    for key, row in samples:
        refs[key] = re.sub(r"[{}]", "", row["id"])
    barcode_rows = query_json_rows(
        validation_url,
        "SELECT barcode FROM products WHERE user_id IS NULL AND deleted_at IS NULL "
        "AND barcode IS NOT NULL AND btrim(barcode) <> '' "
        "ORDER BY source, source_id NULLS LAST, id LIMIT 1",
    )
    if not barcode_rows:
        raise SeedError("no barcoded global product found after catalog copy")
    return refs, barcode_rows[0]["barcode"]


# ─── Backend subprocess helper ──────────────────────────────────────────────


def ensure_backend_binary() -> Path:
    binary = REPO_ROOT / "backend" / "target" / "debug" / "calco-backend"
    if not binary.exists():
        cargo = shutil.which("cargo") or "cargo"
        proc = subprocess.run(
            [cargo, "build", "--manifest-path", "backend/Cargo.toml"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            raise SeedError(f"cargo build failed: {proc.stderr[-2000:]}")
    if not binary.exists():
        raise SeedError(f"backend binary missing after build: {binary}")
    return binary


def _url_host_port(base_url: str) -> tuple[str, int]:
    parsed = urllib.parse.urlparse(base_url)
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    return host, port


class BackendProcess:
    """Spawn/stop the backend on the validation port (never 3001)."""

    def __init__(
        self,
        database_url: str,
        base_url: str = DEFAULT_BACKEND_URL,
        *,
        log_path: Path | None = None,
    ) -> None:
        self.database_url = database_url
        self.base_url = base_url.rstrip("/")
        self.log_path = log_path
        self._proc: subprocess.Popen[bytes] | None = None
        self._log_file = None

    @property
    def health_url(self) -> str:
        return f"{self.base_url}/api/health"

    def _health_ok(self) -> bool:
        try:
            with urllib.request.urlopen(self.health_url, timeout=1.0) as response:
                return response.status == 200 and response.read().strip() == b"ok"
        except Exception:
            return False

    def _port_open(self) -> bool:
        host, port = _url_host_port(self.base_url)
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
            sock.settimeout(0.5)
            return sock.connect_ex((host, port)) == 0

    def start(self, *, timeout: float = 30.0) -> None:
        require_validation_target(self.database_url)
        self.base_url = require_validation_backend(self.base_url)
        host, port = _url_host_port(self.base_url)
        if self._proc is not None and self._proc.poll() is None:
            return
        if self._port_open():
            raise SeedError(
                f"port {port} is already in use; stop the existing backend on {self.base_url} first"
            )
        binary = ensure_backend_binary()
        env = os.environ.copy()
        env.update(
            {
                "DATABASE_URL": self.database_url,
                "APP_HOST": host,
                "APP_PORT": str(port),
                "SESSION_COOKIE_SECURE": "false",
                "MCP_ALLOWED_HOSTS": f"{host}:{port},localhost:{port}"
                if host != "127.0.0.1"
                else f"127.0.0.1:{port},localhost:{port}",
                "RUST_LOG": env.get("RUST_LOG", "warn"),
            }
        )
        env.pop("CALCO_CONFIG_FILE", None)
        if self.log_path is not None:
            self.log_path.parent.mkdir(parents=True, exist_ok=True)
            self._log_file = open(self.log_path, "ab")
            stdout = self._log_file
        else:
            stdout = subprocess.DEVNULL
        self._proc = subprocess.Popen(
            [str(binary)],
            cwd=REPO_ROOT,
            env=env,
            stdout=stdout,
            stderr=subprocess.STDOUT,
        )
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self._proc.poll() is not None:
                raise SeedError(
                    f"backend exited early with status {self._proc.returncode}"
                )
            if self._health_ok():
                return
            time.sleep(0.1)
        self.stop()
        raise SeedError(f"backend did not become healthy at {self.health_url}")

    def stop(self) -> None:
        if self._proc is not None:
            if self._proc.poll() is None:
                self._proc.terminate()
                try:
                    self._proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    self._proc.kill()
                    self._proc.wait(timeout=10)
            self._proc = None
        if self._log_file is not None:
            self._log_file.close()
            self._log_file = None
        host, port = _url_host_port(self.base_url)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
                sock.settimeout(0.2)
                if sock.connect_ex((host, port)) != 0:
                    break
            time.sleep(0.05)

    def __enter__(self) -> "BackendProcess":
        self.start()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.stop()


# ─── HTTP plan executor ─────────────────────────────────────────────────────


def _extract_json_path(payload: Any, path: str) -> Any:
    current = payload
    for part in re.findall(r"[A-Za-z0-9_]+|\[\d+\]", path):
        if part.startswith("["):
            current = current[int(part[1:-1])]
        else:
            current = current[part]
    return current


def _resolve_ref_value(value: Any, refs: Mapping[str, str]) -> Any:
    if isinstance(value, str) and value.startswith("@"):
        key = value[1:]
        if key in refs:
            return refs[key]
        raise SeedError(f"unresolved logical ref {value!r}")
    if isinstance(value, dict):
        return {key: _resolve_ref_value(item, refs) for key, item in value.items()}
    if isinstance(value, list):
        return [_resolve_ref_value(item, refs) for item in value]
    return value


def _resolve_path(path: str, refs: Mapping[str, str]) -> str:
    def replace(match: re.Match[str]) -> str:
        key = match.group(1)
        if key in refs:
            return refs[key]
        raise SeedError(f"unresolved path ref @{key} in {path!r}")

    return re.sub(r"@([A-Za-z0-9_.:-]+)", replace, path)


def _sql_quote(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def _substitute_sql(
    statement: str,
    refs: Mapping[str, str],
    sessions: Mapping[str, str],
) -> str:
    def replace_ref(match: re.Match[str]) -> str:
        key = match.group(1)
        if key not in refs:
            raise SeedError(f"unresolved SQL ref {key!r}")
        return _sql_quote(refs[key])

    def replace_hash(match: re.Match[str]) -> str:
        slot = match.group(1)
        cookie_key = f"session:{slot}"
        if cookie_key not in sessions:
            raise SeedError(f"missing captured session {slot!r} for session hash")
        digest = hashlib.sha256(sessions[cookie_key].encode("utf-8")).hexdigest()
        return _sql_quote(digest)

    result = re.sub(r"\{\{ref:([^}]+)\}\}", replace_ref, statement)
    result = re.sub(r"\{\{session_hash:([^}]+)\}\}", replace_hash, result)
    return result


def _http_request(
    base_url: str,
    method: str,
    path: str,
    body: Any,
    headers: Mapping[str, str],
) -> tuple[int, Mapping[str, str], list[str], Any]:
    url = base_url.rstrip("/") + path
    data = None
    request_headers = dict(headers)
    if body is not None:
        data = json.dumps(
            body,
            ensure_ascii=False,
            separators=(",", ":"),
        ).encode("utf-8")
        request_headers.setdefault("Content-Type", "application/json")
    request_headers.setdefault("Accept", "application/json")
    request = urllib.request.Request(
        url, data=data, headers=request_headers, method=method
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            status = response.status
            response_headers = response.headers
            raw = response.read()
    except urllib.error.HTTPError as error:
        status = error.code
        response_headers = error.headers
        raw = error.read()
    set_cookies: list[str] = []
    if hasattr(response_headers, "get_all"):
        set_cookies = list(response_headers.get_all("Set-Cookie") or [])
    elif isinstance(response_headers, dict):
        value = response_headers.get("Set-Cookie")
        if isinstance(value, str):
            set_cookies = [value]
    parsed = None
    if raw.strip():
        try:
            parsed = json.loads(raw.decode("utf-8"))
        except Exception:
            parsed = {"_raw": raw.decode("utf-8", "replace")}
    return status, response_headers, set_cookies, parsed


@dataclass
class HttpExecutionResult:
    """Result of executing the HTTP portion of a seed plan."""

    refs: dict[str, str]
    ledger: dict[str, str]
    executed_steps: list[str]
    statuses: dict[str, int]
    skipped_sql_steps: list[str]
    step_intervals: dict[str, tuple[datetime, datetime]] = field(default_factory=dict)
    uuid_actions: dict[str, dict[str, list[str]]] = field(default_factory=dict)
    natural_actions: dict[str, dict[str, list[str]]] = field(default_factory=dict)
    api_key_info: dict[str, dict[str, Any]] = field(default_factory=dict)
    login_steps_by_identity: dict[str, list[str]] = field(default_factory=dict)
    session_revoked_steps: list[str] = field(default_factory=list)
    response_bodies: dict[str, Any] = field(default_factory=dict)
    row_step_hints: dict[tuple[str, str], str] = field(default_factory=dict)
    step_creation_order: dict[str, list[str]] = field(default_factory=dict)
    import_error_order: dict[tuple[str, str], list[int | None]] = field(
        default_factory=dict
    )


def _response_id_paths(value: Any, path: str = "$") -> list[tuple[str, str]]:
    """Collect every string ``id`` field in a response as (JSON path, value)."""
    found: list[tuple[str, str]] = []
    if isinstance(value, dict):
        for key, child in value.items():
            child_path = f"{path}.{key}"
            if key == "id" and isinstance(child, str) and child:
                found.append((child_path, child))
            else:
                found.extend(_response_id_paths(child, child_path))
    elif isinstance(value, list):
        for index, child in enumerate(value):
            found.extend(_response_id_paths(child, f"{path}[{index}]"))
    return found


def _execute_steps(
    plan: Sequence[Step],
    *,
    backend_url: str,
    refs: dict[str, str] | None,
    database_url: str | None,
    http_only: bool,
) -> HttpExecutionResult:
    refs = dict(refs or {})
    sessions: dict[str, str] = {}
    ledger: dict[str, str] = {}
    executed_steps: list[str] = []
    statuses: dict[str, int] = {}
    skipped_sql_steps: list[str] = []
    step_intervals: dict[str, tuple[datetime, datetime]] = {}
    uuid_actions: dict[str, dict[str, list[str]]] = {}
    natural_actions: dict[str, dict[str, list[str]]] = {}
    api_key_info: dict[str, dict[str, Any]] = {}
    login_steps_by_identity: dict[str, list[str]] = {}
    session_revoked_steps: list[str] = []
    response_bodies: dict[str, Any] = {}
    row_step_hints: dict[tuple[str, str], str] = {}
    step_creation_order: dict[str, list[str]] = {}
    import_error_order: dict[tuple[str, str], list[int | None]] = {}
    staged_nutrients_by_import: dict[str, list[dict[str, Any]]] = {}
    seen_uuids: set[str] = set()

    def mark_uuid_action(raw_uuid: str, action: str, step_name: str) -> None:
        actions = uuid_actions.setdefault(raw_uuid, {})
        steps = actions.setdefault(action, [])
        if step_name not in steps:
            steps.append(step_name)

    def canonical_uuid_text(value: str) -> str:
        import uuid as _uuid

        return str(_uuid.UUID(value))

    def refs_profile_identity_map() -> dict[str, str]:
        mapping: dict[str, str] = {}
        for key, value in refs.items():
            if not key.startswith("user:"):
                continue
            suffix = key.split(":", 1)[1]
            identity = refs.get(f"identity:{suffix}")
            if identity is not None:
                mapping[canonical_uuid_text(value)] = canonical_uuid_text(identity)
        return mapping

    for step in plan:
        if step.is_sql:
            if http_only:
                skipped_sql_steps.append(step.name)
                continue
            assert database_url is not None
            substituted = [
                _substitute_sql(statement, refs, sessions) for statement in step.sql
            ]
            script = "BEGIN;\n" + "\n".join(substituted) + "\nCOMMIT;\n"
            try:
                run_psql_script(database_url, script)
            except SeedError as error:
                raise SeedError(f"SQL step {step.name!r} failed: {error}") from error
            continue

        assert step.method is not None and step.path is not None
        path = _resolve_path(step.path, refs)
        body = _resolve_ref_value(step.body, refs) if step.body is not None else None
        headers: dict[str, str] = {}
        if step.auth and step.auth not in ("none", "anonymous", None):
            if step.auth.startswith("api_key:"):
                user = step.auth.split(":", 1)[1]
                headers["Authorization"] = f"Bearer {refs[f'api_key:{user}']}"
            else:
                session_key = f"session:{step.auth}"
                if session_key not in sessions:
                    raise SeedError(
                        f"HTTP step {step.name!r} uses missing session {step.auth!r}"
                    )
                headers["Cookie"] = f"calco_session={sessions[session_key]}"
        step_started = datetime.now(timezone.utc)
        status, _headers, set_cookies, parsed = _http_request(
            backend_url, step.method, path, body, headers
        )
        step_finished = datetime.now(timezone.utc)
        step_intervals[step.name] = (step_started, step_finished)
        if step.expect_status is not None and status != step.expect_status:
            raise SeedError(
                f"HTTP step {step.name!r} ({step.method} {path}) expected "
                f"{step.expect_status}, got {status}: {parsed!r}"
            )
        if status >= 400 and step.expect_status is None:
            raise SeedError(
                f"HTTP step {step.name!r} ({step.method} {path}) failed with "
                f"{status}: {parsed!r}"
            )
        executed_steps.append(step.name)
        statuses[step.name] = status
        import_stage_match = re.match(
            r"^/api/imports/([0-9a-fA-F-]{36})/(foods|nutrients|servings)$", path
        )
        if step.method == "POST" and import_stage_match:
            import_uuid = str(__import__("uuid").UUID(import_stage_match.group(1)))
            kind = import_stage_match.group(2)
            rows = body.get("rows", []) if isinstance(body, dict) else []
            import_error_order[(import_uuid, step.name)] = [
                row.get("row_number") if isinstance(row, dict) else None
                for row in rows
            ]
            if kind == "nutrients":
                staged_nutrients_by_import[import_uuid] = [
                    dict(row) for row in rows if isinstance(row, dict)
                ]
        import_commit_match = re.match(
            r"^/api/imports/([0-9a-fA-F-]{36})/commit$", path
        )
        if step.method == "POST" and import_commit_match:
            import_uuid = str(__import__("uuid").UUID(import_commit_match.group(1)))
            rows = staged_nutrients_by_import.get(import_uuid, [])

            def row_number_key(row: Mapping[str, Any]) -> tuple[int, int]:
                raw_number = row.get("row_number")
                if raw_number is None:
                    return (1, 0)
                return (0, int(raw_number))

            ordered_commit_rows = sorted(
                rows,
                key=lambda row: (
                    str(row.get("source", "")).encode("utf-8"),
                    str(row.get("source_id", "")).encode("utf-8"),
                    row_number_key(row),
                    str(row.get("nutrient_code", "")).encode("utf-8"),
                ),
            )
            import_error_order[(import_uuid, step.name)] = [
                row.get("row_number") for row in ordered_commit_rows
            ]
        if step.method in ("POST", "PUT", "PATCH") and isinstance(parsed, (dict, list)):
            response_bodies[step.name] = parsed
        new_ids_this_step: list[str] = []
        for id_path, id_value in _response_id_paths(parsed):
            ledger_key = f"{step.name}#{id_path}"
            if ledger_key in ledger:
                raise SeedError(f"duplicate response id ledger key {ledger_key!r}")
            ledger[ledger_key] = id_value
            if isinstance(id_value, str):
                import uuid as _uuid

                try:
                    normalized_id = str(_uuid.UUID(id_value))
                except ValueError:
                    normalized_id = ""
                if normalized_id and normalized_id not in seen_uuids:
                    seen_uuids.add(normalized_id)
                    mark_uuid_action(normalized_id, "created", step.name)
                    new_ids_this_step.append(normalized_id)
        step_creation_order[step.name] = new_ids_this_step
        # Record login-created session provenance (bootstrap also sets a cookie).
        if step.method == "POST" and path in ("/api/auth/login", "/api/auth/bootstrap/admin"):
            identity = parsed.get("identity") if isinstance(parsed, dict) else None
            if isinstance(identity, dict) and isinstance(identity.get("id"), str):
                import uuid as _uuid

                try:
                    identity_uuid = str(_uuid.UUID(identity["id"]))
                except ValueError:
                    identity_uuid = ""
                if identity_uuid:
                    login_steps_by_identity.setdefault(identity_uuid, []).append(step.name)
        if step.method == "POST" and path == "/api/auth/logout":
            session_revoked_steps.append(step.name)
        # API key creation response metadata (issued token/prefix/TTL request).
        if (
            step.method == "POST"
            and path == "/api/auth/api-keys"
            and isinstance(parsed, dict)
            and isinstance(parsed.get("id"), str)
            and isinstance(parsed.get("token"), str)
        ):
            import uuid as _uuid

            raw_id = str(_uuid.UUID(parsed["id"]))
            api_key_info[raw_id] = {
                "token": parsed["token"],
                "token_hint": parsed.get("token_hint"),
                "ttl_days": step.body.get("expires_in_days") if isinstance(step.body, dict) else None,
            }
        if step.method == "POST" and isinstance(parsed, dict) and isinstance(parsed.get("id"), str):
            response_id = canonical_uuid_text(parsed["id"])
            if path.endswith("/commit") and path.startswith("/api/imports/"):
                mark_uuid_action(response_id, "committed", step.name)
                # Import id is the path segment, not necessarily response id.
                segment = path.split("/")[3] if len(path.split("/")) > 3 else ""
                try:
                    import_uuid = canonical_uuid_text(segment)
                except ValueError:
                    import_uuid = ""
                if import_uuid:
                    mark_uuid_action(import_uuid, "committed", step.name)
        if step.method == "PUT" and path.startswith("/api/logs/"):
            segment = path.rstrip("/").split("/")[-1]
            try:
                mark_uuid_action(canonical_uuid_text(segment), "updated", step.name)
            except ValueError:
                pass
        if step.method == "DELETE" and path.startswith("/api/"):
            segment = path.rstrip("/").split("/")[-1]
            try:
                delete_uuid = canonical_uuid_text(segment)
            except ValueError:
                delete_uuid = ""
            if delete_uuid:
                if path.startswith("/api/auth/api-keys/"):
                    mark_uuid_action(delete_uuid, "revoked", step.name)
                elif path.startswith("/api/foods/custom/"):
                    mark_uuid_action(delete_uuid, "deleted", step.name)
                elif path.startswith("/api/logs/"):
                    mark_uuid_action(delete_uuid, "deleted", step.name)
                elif path.startswith("/api/meals/"):
                    mark_uuid_action(delete_uuid, "deleted", step.name)
        if step.method == "POST" and path.startswith("/api/admin/users/"):
            parts = path.rstrip("/").split("/")
            if len(parts) >= 4 and parts[-1] in ("reset-password", "disable", "enable"):
                try:
                    profile_uuid = canonical_uuid_text(parts[4])
                except (ValueError, IndexError):
                    profile_uuid = ""
                identity_uuid = refs_profile_identity_map().get(profile_uuid)
                if identity_uuid:
                    mark_uuid_action(identity_uuid, "updated", step.name)
        if step.method == "PUT" and path == "/api/diary-preferences":
            auth_label = step.auth or ""
            profile_ref = refs.get(f"user:{auth_label}")
            if profile_ref:
                key = f"diary_preferences:{canonical_uuid_text(profile_ref)}"
                actions = natural_actions.setdefault(key, {})
                for action in ("created", "updated"):
                    steps = actions.setdefault(action, [])
                    if step.name not in steps:
                        steps.append(step.name)
        if step.method == "POST" and isinstance(parsed, dict) and path.endswith("/commit"):
            segment = path.split("/")[3] if len(path.split("/")) > 3 else ""
            try:
                import_uuid = canonical_uuid_text(segment)
            except ValueError:
                import_uuid = ""
            if import_uuid:
                mark_uuid_action(import_uuid, "committed", step.name)
                mark_uuid_action(import_uuid, "updated", step.name)
        for capture_key, capture_path in step.captures.items():
            if capture_path == "cookie":
                token = None
                for header_value in set_cookies:
                    cookie_pair = header_value.split(";", 1)[0].strip()
                    if cookie_pair.startswith("calco_session="):
                        token = cookie_pair.split("=", 1)[1]
                        break
                if not token:
                    raise SeedError(
                        f"step {step.name!r} did not return a session cookie"
                    )
                sessions[capture_key] = token
            else:
                if parsed is None:
                    raise SeedError(
                        f"step {step.name!r} capture {capture_key!r} has no body"
                    )
                value = _extract_json_path(parsed, capture_path)
                if not isinstance(value, (str, int, float)):
                    raise SeedError(
                        f"step {step.name!r} capture {capture_key!r} got {value!r}"
                    )
                refs[capture_key] = str(value)
    return HttpExecutionResult(
        refs=refs,
        ledger=ledger,
        executed_steps=executed_steps,
        statuses=statuses,
        skipped_sql_steps=skipped_sql_steps,
        step_intervals=step_intervals,
        uuid_actions=uuid_actions,
        natural_actions=natural_actions,
        api_key_info=api_key_info,
        login_steps_by_identity=login_steps_by_identity,
        session_revoked_steps=session_revoked_steps,
        response_bodies=response_bodies,
        row_step_hints=row_step_hints,
        step_creation_order=step_creation_order,
        import_error_order=import_error_order,
    )


def execute_http_plan(
    plan: Sequence[Step],
    *,
    backend_url: str = DEFAULT_BACKEND_URL,
    refs: dict[str, str] | None = None,
) -> HttpExecutionResult:
    """Execute only HTTP steps of a plan and record every response id.

    SQL fixture steps are skipped (they are Postgres-only seed decoration).
    Every string ``id`` field in every response is recorded in ``ledger`` under
    a deterministic ``<step-name>#<json-path>`` logical name. Explicit capture
    refs continue to resolve from ``refs``.
    """
    return _execute_steps(
        plan,
        backend_url=backend_url,
        refs=refs,
        database_url=None,
        http_only=True,
    )


def execute_plan(
    plan: Sequence[Step],
    *,
    database_url: str,
    backend_url: str = DEFAULT_BACKEND_URL,
    refs: dict[str, str] | None = None,
) -> dict[str, str]:
    """Execute a plan against a running backend + validation database."""
    require_validation_target(database_url)
    result = _execute_steps(
        plan,
        backend_url=backend_url,
        refs=refs,
        database_url=database_url,
        http_only=False,
    )
    # Keep sessions local but expose a synthetic ref for callers that want to
    # inspect hashes (not part of seed_refs.json).
    return result.refs


def write_seed_refs(
    refs: dict[str, str],
    barcode_known: str,
    output_dir: Path | None = None,
) -> Path:
    output_dir = VALIDATION_DIR if output_dir is None else output_dir
    output_dir.mkdir(parents=True, exist_ok=True)
    users = {
        "alex": {
            "username": ALEX_USERNAME,
            "password": ALEX_PASSWORD,
            "api_key": refs["api_key:alex"],
            "timezone": ALEX_TZ,
        },
        "sam": {
            "username": SAM_USERNAME,
            "password": SAM_PASSWORD,
            "api_key": refs["api_key:sam"],
            "timezone": SAM_TZ,
        },
        "admin": {
            "username": ADMIN_USERNAME,
            "password": ADMIN_PASSWORD,
            "api_key": None,
            "timezone": ADMIN_TZ,
        },
    }
    refs_out: dict[str, str] = {}
    for index in range(1, 61):
        key = f"product:custom-{index:02d}"
        refs_out[key] = refs[key]
    refs_out["product:deleted"] = refs["product:custom-60"]
    for meal_index in range(1, 15):
        refs_out[f"meal:{meal_index:02d}"] = refs[f"meal:{meal_index:02d}"]
    refs_out["meal:regular"] = refs["meal:01"]
    refs_out["meal:with-deleted-product"] = refs["meal:with-deleted-product"]
    refs_out["import:staged"] = refs["import:staged"]
    refs_out["import:errors"] = refs["import:errors"]
    for index in range(1, 7):
        refs_out[f"product:global-sample-{index}"] = refs[f"product:global-sample-{index}"]
    refs_out["barcode:known"] = barcode_known
    refs_out["search:custom_term"] = "Validation"
    refs_out["search:history_term"] = "Validation"
    refs_out["search:category"] = "validation"
    refs_out["product:edge-zero"] = refs["product:custom-04"]
    refs_out["product:edge-tiny"] = refs["product:custom-06"]
    refs_out["product:edge-large"] = refs["product:custom-05"]
    document = {
        "users": users,
        "refs": refs_out,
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
    path = output_dir / "seed_refs.json"
    path.write_text(
        json.dumps(document, indent=2, ensure_ascii=False, sort_keys=False) + "\n",
        encoding="utf-8",
    )
    # Compatibility artifact mentioned by the Phase 0 test plan: fixed
    # credentials/secrets for snapshot runs (the dump stores only hashes).
    credentials_path = output_dir / "credentials.json"
    credentials_path.write_text(
        json.dumps({"users": users}, indent=2, ensure_ascii=False, sort_keys=False) + "\n",
        encoding="utf-8",
    )
    return path


def _seed_existing_database(
    database_url: str,
    seed: str,
    backend_url: str,
    output_dir: Path,
) -> None:
    require_validation_target(database_url)
    refs, barcode_known = resolve_catalog_refs(database_url)
    plan = build_plan(seed)
    backend = BackendProcess(database_url, backend_url)
    try:
        backend.start()
        refs = execute_plan(
            plan,
            database_url=database_url,
            backend_url=backend_url,
            refs=refs,
        )
    finally:
        backend.stop()
    analyze_database(database_url)
    write_seed_refs(refs, barcode_known, output_dir)


def build_validation_dataset(
    database_url: str,
    *,
    dev_url: str = DEFAULT_DEV_DB_URL,
    seed: str = DEFAULT_SEED,
    backend_url: str = DEFAULT_BACKEND_URL,
    output_dir: Path = VALIDATION_DIR,
) -> None:
    db_name = require_validation_target(database_url)
    require_dev_source(dev_url)
    print(f"resetting database {db_name}")
    reset_validation_database(database_url)
    print("running migrations")
    run_migrations(database_url)
    print("copying global catalog from dev DB (read-only)")
    counts = copy_global_catalog(dev_url, database_url)
    print(
        "catalog copied: "
        + ", ".join(f"{key}={value}" for key, value in sorted(counts.items()))
    )
    print("building backend binary")
    cargo = shutil.which("cargo") or "cargo"
    proc = subprocess.run(
        [cargo, "build", "--manifest-path", "backend/Cargo.toml"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        raise SeedError(f"cargo build failed: {proc.stderr[-2000:]}")
    _seed_existing_database(database_url, seed, backend_url, output_dir)
    print(f"wrote {output_dir / 'seed_refs.json'}")


def _build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Seed the CalCo validation database with deterministic Phase 0 data."
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    for command in ("build", "seed"):
        sub = subparsers.add_parser(command)
        sub.add_argument(
            "--database-url",
            default=os.environ.get("CALCO_VALIDATION_DB_URL", DEFAULT_VALIDATION_DB_URL),
        )
        sub.add_argument(
            "--dev-db-url",
            default=os.environ.get("CALCO_DEV_DB_URL", DEFAULT_DEV_DB_URL),
        )
        sub.add_argument("--seed", default=os.environ.get("CALCO_VALIDATION_SEED", DEFAULT_SEED))
        sub.add_argument(
            "--backend-url",
            default=os.environ.get("CALCO_VALIDATION_URL", DEFAULT_BACKEND_URL),
        )
        sub.add_argument(
            "--output-dir",
            default=str(VALIDATION_DIR),
        )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = _build_arg_parser()
    args = parser.parse_args(argv)
    try:
        # Refuse the dev DB before anything else (including before touching
        # the filesystem or compiling the backend).
        require_validation_target(args.database_url)
        if args.command == "build":
            require_dev_source(args.dev_db_url)
        output_dir = Path(args.output_dir)
        if args.command == "build":
            build_validation_dataset(
                args.database_url,
                dev_url=args.dev_db_url,
                seed=args.seed,
                backend_url=args.backend_url,
                output_dir=output_dir,
            )
        elif args.command == "seed":
            _seed_existing_database(
                args.database_url,
                args.seed,
                args.backend_url,
                output_dir,
            )
    except DbGuardError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except (SeedError, PgToolsError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
