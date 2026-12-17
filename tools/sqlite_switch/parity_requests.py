#!/usr/bin/env python3
"""Deterministic data-derived read-only API request list for cutover parity.

Ported from the production rehearsal request builder: derives requests from the
restored production Postgres database (read-only), uses a fixed seed, and
requires the injected scratch fixture identities to match the restored data.
The caller supplies the already-injected scratch fixtures and runner.
"""

from __future__ import annotations

import calendar
import hashlib
import json
import os
import random
import re
import subprocess
import sys
import urllib.parse
from collections import Counter, defaultdict
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

class ParityRequestError(RuntimeError):
    """Fail-closed request derivation error."""


SEED = 20261217
STOPWORDS = {
    "and", "the", "with", "for", "from", "without", "raw", "fresh", "plain",
    "regular", "long", "grain", "enriched", "cooked", "ready", "made", "per",
    "not", "only", "but", "all", "any", "other", "than", "this", "that", "are",
    "was", "were", "has", "have", "had", "into", "over", "under", "plus",
    "low", "high", "fat", "free", "non", "less", "more", "one", "two", "per",
    "cup", "gram", "grams", "100", "ml", "oz", "lb", "can", "bag", "box",
}


def psql_json(runner: object, url: str, sql: str) -> list[dict]:
    wrapped = (
        "SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)::text "
        f"FROM ({sql.strip().rstrip(';')}) AS t"
    )
    env = {
        "PGCLIENTENCODING": "UTF8",
        "PGOPTIONS": "-c default_transaction_read_only=on",
    }
    result = runner.run(
        [
            "psql",
            url,
            "-X",
            "-q",
            "-A",
            "-t",
            "-v",
            "ON_ERROR_STOP=1",
            "-c",
            wrapped,
        ],
        capture=True,
        env_extra=env,
    )
    output = result.stdout.strip()
    if not output:
        return []
    try:
        return json.loads(output)
    except json.JSONDecodeError as exc:
        raise ValueError(f"psql returned invalid JSON: {exc}") from exc


def d(value: str) -> date:
    return date.fromisoformat(value)


def q(params: list[tuple[str, str]]) -> str:
    return "?" + urllib.parse.urlencode(params)


def ident(text: str, limit: int = 40) -> str:
    cleaned = re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")
    if len(cleaned) > limit:
        digest = hashlib.sha256(text.encode()).hexdigest()[:8]
        cleaned = cleaned[: limit - 9].rstrip("-") + "-" + digest
    return cleaned or "x"


def nth_weekday(year: int, month: int, weekday: int, n: int) -> date:
    """nth (1-based) weekday in month; weekday Monday=0."""
    first = date(year, month, 1)
    offset = (weekday - first.weekday()) % 7
    return first + timedelta(days=offset + 7 * (n - 1))


def last_weekday(year: int, month: int, weekday: int) -> date:
    last_day = date(year, month, calendar.monthrange(year, month)[1])
    offset = (last_day.weekday() - weekday) % 7
    return last_day - timedelta(days=offset)


def dst_dates(first: date, last: date, timezones: set[str]) -> list[date]:
    dates: set[date] = set()
    for year in range(first.year, last.year + 1):
        # US (America/Los_Angeles): 2nd Sunday March, 1st Sunday November
        dates.add(nth_weekday(year, 3, 6, 2))
        dates.add(nth_weekday(year, 11, 6, 1))
        # EU (Europe/London): last Sunday March, last Sunday October
        dates.add(last_weekday(year, 3, 6))
        dates.add(last_weekday(year, 10, 6))
    # Also any DST transitions implied by a DST-observing device timezone.
    for tz_name in sorted(timezones):
        try:
            tz = ZoneInfo(tz_name)
        except Exception:
            continue
        if tz_name in ("Asia/Kolkata", "Asia/Calcutta"):
            continue
        prev = None
        cur = first
        while cur <= last + timedelta(days=1):
            off = datetime(cur.year, cur.month, cur.day, 12, tzinfo=tz).utcoffset()
            if prev is not None and off != prev:
                dates.add(cur)
            prev = off
            cur += timedelta(days=1)
    return sorted(x for x in dates if first <= x <= last)


def build_request_list(
    runner: object,
    query_url: str,
    fixtures: dict,
    *,
    derivation_path: Path | None = None,
) -> list[dict]:
    """Derive a deterministic, data-driven read-only API request list."""
    rng = random.Random(SEED)
    derivations: list[dict] = []
    # ── Load source data read-only ─────────────────────────────────────────
    users = psql_json(
        runner,
        query_url,
        """
        SELECT i.id::text AS identity_id, i.username, i.role, i.status,
               i.session_security_stamp::text AS session_security_stamp,
               p.id::text AS profile_id, p.display_name
        FROM identities i
        JOIN user_profiles p ON p.identity_id = i.id
        WHERE i.status = 'active' AND i.role = 'user'
        ORDER BY i.username
        """
    )
    admins = psql_json(
        runner,
        query_url,
        """
        SELECT id::text AS identity_id, username, role, status
        FROM identities WHERE role = 'admin' AND status = 'active'
        ORDER BY username
        """
    )
    if len(users) != 1:
        raise ParityRequestError(f"expected one active profiled user, got {users!r}")
    if not admins:
        raise ParityRequestError("expected active admin identity")
    if users[0]["identity_id"] != fixtures["user"]["identity_id"]:
        raise ParityRequestError("fixture user identity does not match prod restore")
    if admins[0]["identity_id"] != fixtures["admin"]["identity_id"]:
        raise ParityRequestError("fixture admin identity does not match prod restore")
    admin_identity = admins[0]["identity_id"]

    logs = psql_json(
        runner,
        query_url,
        """
        SELECT id::text AS id, user_id::text AS user_id, log_date::text AS log_date,
               meal_slot, item_product_id::text AS item_product_id,
               item_meal_id::text AS item_meal_id, item_name, item_name AS name,
               quantity::text AS quantity, unit, device_timezone,
               (notes IS NOT NULL) AS has_notes
        FROM food_logs ORDER BY log_date, id
        """
    )
    products = psql_json(
        runner,
        query_url,
        """
        SELECT id::text AS id, source, source_id, barcode, name, brand,
               user_id::text AS user_id, deleted_at::text AS deleted_at,
               created_at::text AS created_at
        FROM products ORDER BY id
        """
    )
    product_categories = psql_json(
        runner,
        query_url,
        "SELECT product_id::text AS product_id, category FROM product_categories ORDER BY product_id, category"
    )
    category_counts = psql_json(
        runner,
        query_url,
        """
        SELECT pc.category, count(*)::int AS count
        FROM product_categories pc
        JOIN products p ON p.id = pc.product_id
        WHERE p.deleted_at IS NULL
        GROUP BY pc.category
        ORDER BY count DESC, pc.category
        """
    )
    nutrients = psql_json(runner, query_url, "SELECT code, name, unit, category FROM nutrients ORDER BY code")
    units = psql_json(runner, query_url, "SELECT code FROM units ORDER BY code")
    meals = psql_json(
        runner,
        query_url,
        """
        SELECT m.id::text AS id, m.user_id::text AS user_id, m.name,
               m.total_quantity_amount::text AS total_quantity_amount,
               m.total_quantity_unit
        FROM meals m ORDER BY m.created_at, m.id
        """
    )
    meal_components = psql_json(
        runner,
        query_url,
        """
        SELECT meal_id::text AS meal_id, component_product_id::text AS product_id
        FROM meal_components WHERE meal_id IS NOT NULL ORDER BY meal_id, id
        """
    )
    imports = psql_json(
        runner,
        query_url,
        "SELECT id::text AS id, source, status FROM imports ORDER BY created_at, id"
    )
    diary_prefs = psql_json(
        runner,
        query_url,
        """
        SELECT m.user_id::text AS user_id, m.meal_slot
        FROM diary_preference_meal_slots m ORDER BY m.user_id, m.meal_slot
        """
    )

    product_by_id = {p["id"]: p for p in products}
    cats_by_product: dict[str, list[str]] = defaultdict(list)
    for row in product_categories:
        cats_by_product[row["product_id"]].append(row["category"])
    meals_by_user: dict[str, list[dict]] = defaultdict(list)
    for m in meals:
        meals_by_user[m["user_id"]].append(m)
    logs_by_user: dict[str, list[dict]] = defaultdict(list)
    for l in logs:
        logs_by_user[l["user_id"]].append(l)

    requests: list[dict] = []
    seen_ids: set[str] = set()
    counts: Counter[str] = Counter()

    def add(
        req_id: str,
        category: str,
        description: str,
        user: str,
        auth: str,
        method: str,
        path: str,
        body=None,
        expected_status: int = 200,
        mcp_kind: str | None = None,
    ) -> None:
        if req_id in seen_ids:
            raise ParityRequestError(f"duplicate request id: {req_id}")
        seen_ids.add(req_id)
        entry: dict = {
            "id": req_id,
            "category": category,
            "description": description,
            "user": user,
            "auth": auth,
            "method": method,
            "path": path,
            "expected_status": expected_status,
            "masks": [],
        }
        if body is not None:
            entry["body"] = body
        if mcp_kind is not None:
            entry["mcp_kind"] = mcp_kind
        requests.append(entry)
        counts[category] += 1

    def add_user(
        req_id: str,
        category: str,
        description: str,
        user: str,
        method: str,
        path: str,
        body=None,
        expected_status: int = 200,
        mcp_kind: str | None = None,
    ) -> None:
        add(req_id, category, description, user, "api_key", method, path, body, expected_status, mcp_kind)

    def add_admin(
        req_id: str,
        category: str,
        description: str,
        method: str,
        path: str,
        expected_status: int = 200,
    ) -> None:
        add(req_id, category, description, "admin", "admin_session", method, path, None, expected_status)

    # ── Per-user data-derived requests ─────────────────────────────────────
    for user in users:
        username = user["username"]
        profile_id = user["profile_id"]
        ulogs = logs_by_user.get(profile_id, [])
        if not ulogs:
            raise ParityRequestError(f"user {username!r} has no food logs")
        dates_counts = Counter(l["log_date"] for l in ulogs)
        log_dates = sorted(dates_counts)
        first_date = log_dates[0]
        last_date = log_dates[-1]
        densest_date = sorted(dates_counts.items(), key=lambda kv: (-kv[1], kv[0]))[0][0]
        top_dense_dates = [x for x, _ in sorted(dates_counts.items(), key=lambda kv: (-kv[1], kv[0]))[:5]]
        distinct_dates = log_dates[:]
        deterministic_dates = []
        for x in [first_date, last_date, densest_date, *top_dense_dates]:
            if x not in deterministic_dates:
                deterministic_dates.append(x)
        remaining_dates = [x for x in distinct_dates if x not in deterministic_dates]
        random_date_sample = rng.sample(remaining_dates, min(32, len(remaining_dates)))
        zero_dates = []
        probe = d(first_date)
        while len(zero_dates) < 2 and probe <= d(last_date):
            if probe.isoformat() not in dates_counts:
                zero_dates.append(probe.isoformat())
            probe += timedelta(days=1)

        timezones = {l["device_timezone"] for l in ulogs if l.get("device_timezone")}
        dst = [x.isoformat() for x in dst_dates(d(first_date), d(last_date), timezones)]
        selected_dates: list[str] = []
        for x in [*deterministic_dates, *random_date_sample, *dst, *zero_dates]:
            if x not in selected_dates:
                selected_dates.append(x)

        # ── Diary days + log details + nutrition details ───────────────────
        for day in selected_dates:
            add_user(
                f"diary-day-{day}",
                "diary",
                f"{username}: food logs for {day}",
                username,
                "GET",
                f"/api/logs{q([('log_date', day)])}",
            )
            add_user(
                f"nutrition-details-{day}",
                "nutrition_details",
                f"{username}: nutrition details for {day}",
                username,
                "GET",
                f"/api/nutrition/details{q([('date', day)])}",
            )

        # Sample log details by id: first/last, meal logs, ad-hoc, dense day, random.
        sample_log_ids: list[str] = []

        def take_log(log: dict) -> None:
            if log["id"] not in sample_log_ids:
                sample_log_ids.append(log["id"])

        by_date_id = sorted(ulogs, key=lambda l: (l["log_date"], l["id"]))
        take_log(by_date_id[0])
        take_log(by_date_id[-1])
        for l in ulogs:
            if l["item_meal_id"] is not None:
                take_log(l)
        for l in ulogs:
            if l["item_product_id"] is None and l["item_meal_id"] is None:
                take_log(l)
        for l in by_date_id:
            if l["log_date"] == densest_date:
                take_log(l)
                break
        log_pool = sorted(ulogs, key=lambda l: l["id"])
        for l in rng.sample(log_pool, min(16, len(log_pool))):
            take_log(l)
        for lid in sample_log_ids:
            add_user(
                f"log-detail-{lid}",
                "diary",
                f"{username}: food log detail {lid}",
                username,
                "GET",
                f"/api/logs/{lid}",
            )

        # ── History ranges ─────────────────────────────────────────────────
        starts_first = d(first_date)
        ends_last = d(last_date)
        raw_ranges: list[tuple[date, date, str]] = []
        start = starts_first
        index = 1
        while start <= ends_last:
            end = min(ends_last, start + timedelta(days=365))
            raw_ranges.append((start, end, f"full-chunk-{index}"))
            start = end + timedelta(days=1)
            index += 1
        raw_ranges.extend(
            [
                (max(starts_first, ends_last - timedelta(days=6)), ends_last, "last-7-days"),
                (max(starts_first, ends_last - timedelta(days=29)), ends_last, "last-30-days"),
                (max(starts_first, ends_last - timedelta(days=89)), ends_last, "last-90-days"),
                (
                    max(starts_first, d(densest_date) - timedelta(days=7)),
                    min(ends_last, d(densest_date) + timedelta(days=7)),
                    "around-densest",
                ),
                (starts_first, starts_first, "first-day"),
                (ends_last, ends_last, "last-day"),
            ]
        )
        ranges: list[dict] = []
        seen_ranges: set[tuple[str, str]] = set()
        for rs, re_, label in raw_ranges:
            key = (rs.isoformat(), re_.isoformat())
            if key in seen_ranges:
                continue
            seen_ranges.add(key)
            ranges.append({"from": key[0], "to": key[1], "label": label})

        slots_seen = sorted({l["meal_slot"] for l in ulogs if l.get("meal_slot")})
        product_usage = Counter(l["item_product_id"] for l in ulogs if l["item_product_id"])
        top_used_products = [pid for pid, _ in sorted(product_usage.items(), key=lambda kv: (-kv[1], kv[0]))[:20]]
        umeals = meals_by_user.get(profile_id, [])
        last_used_items = [{"type": "product", "id": pid} for pid in top_used_products[:15]] + [
            {"type": "meal", "id": m["id"]} for m in umeals
        ]

        for range_index, r in enumerate(ranges, start=1):
            r_id = f"range-{range_index:02d}-{r['label']}"
            base_params = [("from_date", r["from"]), ("to_date", r["to"])]
            add_user(
                f"history-{r_id}-summary",
                "history",
                f"{username}: summary {r['from']}..{r['to']} ({r['label']})",
                username,
                "GET",
                f"/api/logs/summary{q(base_params)}",
            )
            add_user(
                f"history-{r_id}-recent",
                "history",
                f"{username}: recent items {r['from']}..{r['to']} ({r['label']})",
                username,
                "GET",
                f"/api/logs/recent-items{q(base_params)}",
            )
            before = (d(r["to"]) + timedelta(days=1)).isoformat()
            add_user(
                f"history-{r_id}-latest-slots",
                "history",
                f"{username}: latest slots before {before} lookback 30 ({r['label']})",
                username,
                "GET",
                f"/api/logs/latest-slots{q([('before', before), ('lookback_days', '30')])}",
            )
            add_user(
                f"history-{r_id}-last-used",
                "history",
                f"{username}: last-used items {r['from']}..{r['to']} ({r['label']})",
                username,
                "POST",
                "/api/logs/last-used",
                body={"from_date": r["from"], "to_date": r["to"], "items": last_used_items},
            )
            if r["label"] == "last-30-days":
                for slot in slots_seen:
                    add_user(
                        f"history-{r_id}-recent-slot-{slot}",
                        "history",
                        f"{username}: recent items {r['label']} slot {slot}",
                        username,
                        "GET",
                        f"/api/logs/recent-items{q(base_params + [('meal_slot', slot)])}",
                    )
                add_user(
                    f"history-{r_id}-latest-slots-lookback-1",
                    "history",
                    f"{username}: latest slots lookback 1",
                    username,
                    "GET",
                    f"/api/logs/latest-slots{q([('before', before), ('lookback_days', '1')])}",
                )
                add_user(
                    f"history-{r_id}-latest-slots-lookback-90",
                    "history",
                    f"{username}: latest slots lookback 90",
                    username,
                    "GET",
                    f"/api/logs/latest-slots{q([('before', before), ('lookback_days', '90')])}",
                )
            if r["label"] == "last-90-days":
                slot = slots_seen[0] if slots_seen else None
                body = {"from_date": r["from"], "to_date": r["to"], "items": last_used_items[:8]}
                if slot:
                    body["meal_slot"] = slot
                add_user(
                    f"history-{r_id}-last-used-slot",
                    "history",
                    f"{username}: last-used items {r['label']} slot {slot}",
                    username,
                    "POST",
                    "/api/logs/last-used",
                    body=body,
                )

        # ── Goals ──────────────────────────────────────────────────────────
        goal_dates: list[str] = []
        for x in [first_date, last_date, densest_date]:
            if x not in goal_dates:
                goal_dates.append(x)
        for r in ranges:
            for x in (r["from"], r["to"]):
                if x not in goal_dates:
                    goal_dates.append(x)
        for year in range(d(first_date).year, d(last_date).year + 1):
            for x in (f"{year}-01-01", f"{year}-12-31"):
                if first_date <= x <= last_date and x not in goal_dates:
                    goal_dates.append(x)
        for x in rng.sample(log_dates, min(10, len(log_dates))):
            if x not in goal_dates:
                goal_dates.append(x)
        for gd in goal_dates:
            add_user(
                f"goal-{gd}",
                "goals",
                f"{username}: goal on {gd}",
                username,
                "GET",
                f"/api/goal{q([('date', gd)])}",
            )

        # ── Meals ──────────────────────────────────────────────────────────
        add_user(
            f"meals-list-{username}",
            "meals",
            f"{username}: meals list",
            username,
            "GET",
            "/api/meals",
        )
        for m in umeals:
            mid = m["id"]
            add_user(
                f"meal-detail-{mid}",
                "meals",
                f"{username}: meal detail {mid}",
                username,
                "GET",
                f"/api/meals/{mid}",
            )
            add_user(
                f"meal-nutrients-{mid}-100g",
                "meals",
                f"{username}: meal nutrients {mid} 100 g",
                username,
                "GET",
                f"/api/meals/{mid}/nutrients{q([('amount', '100'), ('unit', 'g')])}",
            )
            add_user(
                f"meal-nutrients-{mid}-250g",
                "meals",
                f"{username}: meal nutrients {mid} 250 g",
                username,
                "GET",
                f"/api/meals/{mid}/nutrients{q([('amount', '250'), ('unit', 'g')])}",
            )

        # ── Custom foods + product detail sample ───────────────────────────
        add_user(
            f"custom-foods-list-{username}",
            "custom_foods",
            f"{username}: custom foods list",
            username,
            "GET",
            "/api/foods/custom",
        )
        custom_products = sorted(
            [p for p in products if p["source"] == "USER" and p["user_id"] == profile_id],
            key=lambda p: p["id"],
        )
        # All custom foods (active and soft-deleted) as detail requests.
        for p in custom_products:
            deleted = p["deleted_at"] is not None
            add_user(
                f"food-detail-{p['id']}",
                "custom_foods",
                f"{username}: custom product detail {p['name']!r}"
                + (" (soft-deleted, expect 404)" if deleted else ""),
                username,
                "GET",
                f"/api/foods/{p['id']}",
                expected_status=404 if deleted else 200,
            )
        used_product_ids = sorted(product_usage)
        sample_used: list[str] = []
        for pid in sorted(used_product_ids, key=lambda pid: (-product_usage[pid], pid))[:40]:
            sample_used.append(pid)
        rest_used = [pid for pid in used_product_ids if pid not in sample_used]
        for pid in rng.sample(rest_used, min(40, len(rest_used))):
            sample_used.append(pid)
        for pid in sample_used:
            if f"food-detail-{pid}" in seen_ids:
                continue
            p = product_by_id[pid]
            add_user(
                f"food-detail-{pid}",
                "product_details",
                f"{username}: product detail {p['name']!r} (logged {product_usage[pid]}x)",
                username,
                "GET",
                f"/api/foods/{pid}",
            )
        # Meal-component products (data-derived, if not already included).
        for row in meal_components:
            pid = row.get("product_id")
            if not pid or f"food-detail-{pid}" in seen_ids:
                continue
            p = product_by_id.get(pid)
            add_user(
                f"food-detail-{pid}",
                "product_details",
                f"{username}: meal component product detail {p['name'] if p else pid!r}",
                username,
                "GET",
                f"/api/foods/{pid}",
            )
        # A few soft-deleted non-USER products are impossible (all deleted are
        # USER); ensure the deleted list is covered above. Also include a
        # deterministic missing product id to exercise 404 parity.
        add_user(
            "food-detail-missing",
            "product_details",
            f"{username}: unknown product detail (404)",
            username,
            "GET",
            "/api/foods/00000000-0000-0000-0000-000000000000",
            expected_status=404,
        )

        # ── Search queries ─────────────────────────────────────────────────
        def name_tokens(text: str) -> list[str]:
            words = re.findall(r"[a-z0-9]+", text.lower())
            return [w for w in words if len(w) >= 3 and not w.isdigit() and w not in STOPWORDS]

        all_active = [p for p in products if p["deleted_at"] is None]
        word_counts: Counter[str] = Counter()
        for p in all_active:
            for w in set(name_tokens(p["name"])):
                word_counts[w] += 1
        common_words = [w for w, _ in sorted(word_counts.items(), key=lambda kv: (-kv[1], kv[0]))[:20]]
        custom_word_counts: Counter[str] = Counter()
        for p in custom_products:
            if p["deleted_at"] is not None:
                continue
            for w in set(name_tokens(p["name"])):
                custom_word_counts[w] += 1
        custom_words = [w for w, _ in sorted(custom_word_counts.items(), key=lambda kv: (-kv[1], kv[0]))[:8]]
        history_word_counts: Counter[str] = Counter()
        for l in ulogs:
            for w in set(name_tokens(l["item_name"])):
                history_word_counts[w] += 1
        history_words = [w for w, _ in sorted(history_word_counts.items(), key=lambda kv: (-kv[1], kv[0]))[:8]]
        logged_names = [n for n, _ in sorted(Counter(l["item_name"] for l in ulogs).items(), key=lambda kv: (-kv[1], kv[0]))[:5]]
        history_query = history_words[0] if history_words else "whey"
        custom_query = custom_words[0] if custom_words else "chickpea"

        for i, w in enumerate(common_words, start=1):
            add_user(
                f"search-word-{i:02d}-{ident(w)}",
                "search",
                f"{username}: search common product word {w!r}",
                username,
                "GET",
                f"/api/foods/search{q([('q', w)])}",
            )
        for i, w in enumerate(custom_words, start=1):
            add_user(
                f"search-custom-word-{i:02d}-{ident(w)}",
                "search",
                f"{username}: search custom scope word {w!r}",
                username,
                "GET",
                f"/api/foods/search{q([('q', w), ('scope', 'custom')])}",
            )
        for i, w in enumerate(history_words, start=1):
            add_user(
                f"search-history-word-{i:02d}-{ident(w)}",
                "search",
                f"{username}: search history scope word {w!r}",
                username,
                "GET",
                f"/api/foods/search{q([('q', w), ('scope', 'history')])}",
            )
        for i, n in enumerate(logged_names, start=1):
            add_user(
                f"search-logged-name-{i:02d}",
                "search",
                f"{username}: search logged item name {n!r}",
                username,
                "GET",
                f"/api/foods/search{q([('q', n)])}",
            )

        # Barcodes from logged products and a random sample of all known barcodes.
        barcode_counts: Counter[str] = Counter()
        for l in ulogs:
            pid = l.get("item_product_id")
            if pid and product_by_id.get(pid, {}).get("barcode") and product_by_id[pid]["deleted_at"] is None:
                barcode_counts[product_by_id[pid]["barcode"]] += 1
        used_barcodes = [b for b, _ in sorted(barcode_counts.items(), key=lambda kv: (-kv[1], kv[0]))[:10]]
        all_barcodes = sorted({p["barcode"] for p in all_active if p.get("barcode")})
        remaining_barcodes = [b for b in all_barcodes if b not in used_barcodes]
        sample_barcodes = used_barcodes + rng.sample(remaining_barcodes, min(10, len(remaining_barcodes)))
        for i, b in enumerate(sample_barcodes, start=1):
            add_user(
                f"food-barcode-{i:02d}-{ident(b)}",
                "search",
                f"{username}: barcode lookup {b!r}"
                + (" (logged)" if b in used_barcodes else " (random known)"),
                username,
                "GET",
                f"/api/foods/barcode/{urllib.parse.quote(b, safe='')}",
            )
        for i, b in enumerate(used_barcodes[:5], start=1):
            add_user(
                f"search-barcode-{i:02d}-{ident(b)}",
                "search",
                f"{username}: search identifier barcode {b!r}",
                username,
                "GET",
                f"/api/foods/search{q([('q', b)])}",
            )

        # Category filters and category suggestions.
        top_categories = [c["category"] for c in category_counts[:12]]
        for i, cat in enumerate(top_categories, start=1):
            add_user(
                f"search-category-{i:02d}",
                "search",
                f"{username}: search category filter {cat!r}",
                username,
                "GET",
                f"/api/foods/search{q([('q', f'category:\"{cat}\"')])}",
            )
        if common_words:
            for i, cat in enumerate(top_categories[:4], start=1):
                add_user(
                    f"search-category-combo-{i:02d}",
                    "search",
                    f"{username}: search category {cat!r} + word {common_words[0]!r}",
                    username,
                    "GET",
                    f"/api/foods/search{q([('q', f'category:\"{cat}\" {common_words[0]}')])}",
                )
                add_user(
                    f"search-category-exclude-{i:02d}",
                    "search",
                    f"{username}: search excluding category {cat!r} + word {common_words[0]!r}",
                    username,
                    "GET",
                    f"/api/foods/search{q([('q', f'-category:\"{cat}\" {common_words[0]}')])}",
                )
        for i, cat in enumerate(top_categories[:5], start=1):
            prefix = cat[:3]
            add_user(
                f"foods-categories-{i:02d}",
                "search",
                f"{username}: category suggestions q={prefix!r}",
                username,
                "GET",
                f"/api/foods/categories{q([('q', prefix), ('limit', '20')])}",
            )
        add_user(
            f"foods-categories-all-{username}",
            "search",
            f"{username}: category suggestions all",
            username,
            "GET",
            f"/api/foods/categories{q([('q', ''), ('limit', '50')])}",
        )
        add_user(
            f"foods-categories-single-{username}",
            "search",
            f"{username}: category suggestions q='a' limit 1",
            username,
            "GET",
            f"/api/foods/categories{q([('q', 'a'), ('limit', '1')])}",
        )

        # ── Nutrients, units, diary preferences ────────────────────────────
        add_user(
            f"nutrients-list-{username}",
            "nutrients",
            f"{username}: nutrient catalog",
            username,
            "GET",
            "/api/nutrients",
        )
        for n in nutrients:
            code = n["code"]
            add_user(
                f"nutrient-{code}",
                "nutrients",
                f"{username}: nutrient detail {code}",
                username,
                "GET",
                f"/api/nutrients/{urllib.parse.quote(code, safe='')}",
            )
        add_user(
            f"nutrient-missing-{username}",
            "nutrients",
            f"{username}: unknown nutrient detail (404)",
            username,
            "GET",
            "/api/nutrients/DOES_NOT_EXIST",
            expected_status=404,
        )
        add_user(
            f"units-list-{username}",
            "nutrients",
            f"{username}: units catalog",
            username,
            "GET",
            "/api/units",
        )
        add_user(
            f"diary-preferences-{username}",
            "diary_preferences",
            f"{username}: diary preferences",
            username,
            "GET",
            "/api/diary-preferences",
        )

        # ── MCP read tools (bearer API key) ────────────────────────────────
        def mcp_call(
            req_id: str,
            description: str,
            call_id: int,
            tool: str,
            arguments: dict,
        ) -> None:
            add_user(
                req_id,
                "mcp",
                description,
                username,
                "POST",
                "/api/mcp",
                body={
                    "jsonrpc": "2.0",
                    "id": call_id,
                    "method": "tools/call",
                    "params": {"name": tool, "arguments": arguments},
                },
                mcp_kind="tools/call",
            )

        add_user(
            f"mcp-{username}-tools-list",
            "mcp",
            f"{username}: MCP tools/list (read key)",
            username,
            "POST",
            "/api/mcp",
            body={"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}},
            mcp_kind="tools/list",
        )
        call_no = 2
        for i, w in enumerate(common_words[:4], start=1):
            mcp_call(
                f"mcp-{username}-search-foods-{i:02d}",
                f"{username}: MCP search_foods {w!r}",
                call_no,
                "search_foods",
                {"query": w},
            )
            call_no += 1
        mcp_call(
            f"mcp-{username}-search-foods-history",
            f"{username}: MCP search_foods history {history_query!r}",
            call_no,
            "search_foods",
            {"query": history_query, "scope": "history"},
        )
        call_no += 1
        mcp_call(
            f"mcp-{username}-search-foods-custom",
            f"{username}: MCP search_foods custom {custom_query!r}",
            call_no,
            "search_foods",
            {"query": custom_query, "scope": "custom"},
        )
        call_no += 1
        if used_barcodes:
            mcp_call(
                f"mcp-{username}-search-foods-barcode",
                f"{username}: MCP search_foods barcode {used_barcodes[0]!r}",
                call_no,
                "search_foods",
                {"query": used_barcodes[0]},
            )
            call_no += 1

        mcp_food_ids: list[str] = []
        for pid in top_used_products[:5] + sample_used[:5]:
            if pid not in mcp_food_ids:
                mcp_food_ids.append(pid)
        for p in custom_products:
            if p["deleted_at"] is None and p["id"] not in mcp_food_ids:
                mcp_food_ids.append(p["id"])
            if len(mcp_food_ids) >= 14:
                break
        for i, pid in enumerate(mcp_food_ids, start=1):
            mcp_call(
                f"mcp-{username}-get-food-{i:02d}",
                f"{username}: MCP get_food {pid}",
                call_no,
                "get_food",
                {"food_id": pid},
            )
            call_no += 1
        mcp_call(
            f"mcp-{username}-list-custom-foods",
            f"{username}: MCP list_custom_foods",
            call_no,
            "list_custom_foods",
            {},
        )
        call_no += 1
        for i, r in enumerate(ranges[:3], start=1):
            mcp_call(
                f"mcp-{username}-daily-summary-{i:02d}",
                f"{username}: MCP get_daily_summary {r['from']}..{r['to']}",
                call_no,
                "get_daily_summary",
                {"from_date": r["from"], "to_date": r["to"]},
            )
            call_no += 1
        mcp_log_dates: list[str] = []
        for x in [first_date, last_date, densest_date, *(dst[:1]), *random_date_sample[:3]]:
            if x not in mcp_log_dates:
                mcp_log_dates.append(x)
        for i, day in enumerate(mcp_log_dates, start=1):
            mcp_call(
                f"mcp-{username}-list-logs-{i:02d}",
                f"{username}: MCP list_logs {day}",
                call_no,
                "list_logs",
                {"log_date": day},
            )
            call_no += 1
        mcp_log_samples = sample_log_ids[:8]
        for i, lid in enumerate(mcp_log_samples, start=1):
            mcp_call(
                f"mcp-{username}-get-log-{i:02d}",
                f"{username}: MCP get_log {lid}",
                call_no,
                "get_log",
                {"log_id": lid},
            )
            call_no += 1
        r30 = next((r for r in ranges if r["label"] == "last-30-days"), ranges[-1])
        r90 = next((r for r in ranges if r["label"] == "last-90-days"), ranges[-1])
        mcp_call(
            f"mcp-{username}-recent-items-90",
            f"{username}: MCP list_recent_items {r90['from']}..{r90['to']}",
            call_no,
            "list_recent_items",
            {"from_date": r90["from"], "to_date": r90["to"]},
        )
        call_no += 1
        if slots_seen:
            mcp_call(
                f"mcp-{username}-recent-items-30-slot",
                f"{username}: MCP list_recent_items {r30['from']}..{r30['to']} slot {slots_seen[0]}",
                call_no,
                "list_recent_items",
                {"from_date": r30["from"], "to_date": r30["to"], "meal_slot": slots_seen[0]},
            )
            call_no += 1
        before_last = (d(last_date) + timedelta(days=1)).isoformat()
        for lookback in (30, 90):
            mcp_call(
                f"mcp-{username}-latest-slots-{lookback}",
                f"{username}: MCP get_latest_slots before {before_last} lookback {lookback}",
                call_no,
                "get_latest_slots",
                {"before": before_last, "lookback_days": lookback},
            )
            call_no += 1
        mcp_call(
            f"mcp-{username}-last-used-90",
            f"{username}: MCP get_last_used_items {r90['from']}..{r90['to']}",
            call_no,
            "get_last_used_items",
            {
                "from_date": r90["from"],
                "to_date": r90["to"],
                "items": last_used_items[:8],
            },
        )
        call_no += 1

        meta = {
            "username": username,
            "profile_id": profile_id,
            "log_days": len(log_dates),
            "first_date": first_date,
            "last_date": last_date,
            "densest_date": densest_date,
            "densest_count": dates_counts[densest_date],
            "dst_dates": dst,
            "zero_log_dates": zero_dates,
            "selected_diary_days": len(selected_dates),
            "history_ranges": ranges,
            "common_words": common_words,
            "custom_words": custom_words,
            "history_words": history_words,
            "used_barcodes": used_barcodes,
            "top_categories": top_categories,
        }
        derivations.append(meta)

    # ── Admin imports / users ──────────────────────────────────────────────
    for imp in imports:
        add_admin(
            f"admin-import-{imp['id']}",
            "imports",
            f"admin: import status {imp['id']} ({imp['source']} {imp['status']})",
            "GET",
            f"/api/imports/{imp['id']}",
        )
        add_admin(
            f"admin-import-{imp['id']}-errors",
            "imports",
            f"admin: import errors {imp['id']}",
            "GET",
            f"/api/imports/{imp['id']}/errors",
        )
    add_admin(
        "admin-import-missing",
        "imports",
        "admin: unknown import status (404)",
        "GET",
        "/api/imports/00000000-0000-0000-0000-000000000000",
        expected_status=404,
    )
    add_admin(
        "admin-users-list",
        "admin",
        "admin: users list",
        "GET",
        "/api/admin/users",
    )
    for u in users:
        add_admin(
            f"admin-user-{u['profile_id']}",
            "admin",
            f"admin: user {u['username']} (profile {u['profile_id']})",
            "GET",
            f"/api/admin/users/{u['profile_id']}",
        )

    if derivation_path is not None:
        derivation_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        tmp = derivation_path.with_name(f".{derivation_path.name}.tmp-{os.getpid()}")
        tmp.write_text(
            json.dumps(
                {
                    "seed": SEED,
                    "source_database": "calco_prod_restore",
                    "users": derivations,
                    "category_counts": dict(sorted(counts.items())),
                    "request_count": len(requests),
                },
                indent=2,
                sort_keys=True,
            )
            + "\n",
            encoding="utf-8",
        )
        os.chmod(tmp, 0o600)
        os.replace(tmp, derivation_path)
    return requests
