#!/usr/bin/env python3
"""Deterministic loopback API used only by the UI acceptance suite.
This is a QA fixture, not a CalCo server. It has no external dependencies,
listens only on 127.0.0.1, accepts only the fake fixture credentials
``native-qa`` / ``native-qa``, and keeps every record in memory. Starting a
new process (or POSTing /__qa/reset) discards all state.

The UI test bundle skips these tests unless GET /__qa/health identifies this
exact fixture. Nothing here is used by the app's Debug/Release configuration.
"""

from __future__ import annotations

import argparse
import copy
import datetime as dt
import json
import threading
import uuid
from decimal import Decimal, InvalidOperation
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

FIXTURE_USERNAME = "native-qa"
FIXTURE_PASSWORD = "native-qa"
COOKIE_NAME = "calco_session"
LEGACY_ACCOUNT_HEADER = "X-CalCo-Account-ID"
FIXTURE_PROFILE_ID = "22222222-2222-4222-8222-222222222222"

TRANSIENT_FAILURE_MESSAGE = "Injected transient failure; retry the submission."
BATCH_HOLD_TIMEOUT_SECONDS = 15.0  # < the client's default 30s URLSession timeout
LOGS_GET_HOLD_TIMEOUT_SECONDS = 20.0


class BatchPostGate:
    """One parked batch POST. Reset releases the gate so it can never commit."""

    def __init__(self, epoch: int) -> None:
        self.epoch = epoch
        self.event = threading.Event()


class LogsGetGate:
    """One parked, one-shot /api/logs GET. Reset releases it so it cannot hang."""

    def __init__(self, epoch: int, changed_row: bool = False) -> None:
        self.epoch = epoch
        self.changed_row = changed_row
        self.event = threading.Event()


NUTRIENTS = [
    {"code": "ENERGY_KCAL", "amount": "100", "unit": "kcal"},
    {"code": "PROTEIN_G", "amount": "1", "unit": "g"},
    {"code": "CARBS_G", "amount": "20", "unit": "g"},
    {"code": "FAT_G", "amount": "0.5", "unit": "g"},
    {"code": "FIBER_G", "amount": "2", "unit": "g"},
]

REQUIRED_NUTRIENT_CATALOG = [
    {"code": "ENERGY_KCAL", "name": "Energy", "unit": "kcal", "category": "energy"},
    {"code": "PROTEIN_G", "name": "Protein", "unit": "g", "category": "macro"},
    {"code": "CARBS_G", "name": "Carbohydrates", "unit": "g", "category": "macro"},
    {"code": "FAT_G", "name": "Fat", "unit": "g", "category": "macro"},
]
NUTRIENT_CATALOG = REQUIRED_NUTRIENT_CATALOG + [
    {"code": "FIBER_G", "name": "Fiber", "unit": "g", "category": "macro"},
]
CATALOG_UNITS = {row["code"]: row["unit"] for row in NUTRIENT_CATALOG}

MASS_FACTORS = {
    "g": 1.0,
    "kg": 1000.0,
    "mg": 0.001,
    "ug": 0.000001,
}


def today_from_reset(body: dict) -> dt.date:
    raw = body.get("today")
    if isinstance(raw, str):
        try:
            return dt.date.fromisoformat(raw)
        except ValueError:
            pass
    return dt.date.today()


def iso_date(value: dt.date) -> str:
    return value.isoformat()


def nutrient_amounts(amount: float) -> list[dict]:
    factor = amount / 100.0
    return [
        {"code": "ENERGY_KCAL", "amount": f"{100.0 * factor:g}", "unit": "kcal"},
        {"code": "PROTEIN_G", "amount": f"{1.0 * factor:g}", "unit": "g"},
        {"code": "CARBS_G", "amount": f"{20.0 * factor:g}", "unit": "g"},
        {"code": "FAT_G", "amount": f"{0.5 * factor:g}", "unit": "g"},
        {"code": "FIBER_G", "amount": f"{2.0 * factor:g}", "unit": "g"},
    ]


def make_product(
    product_id: str,
    name: str,
    brand: str | None = "Native QA",
    nutrients: list[dict] | None = None,
) -> dict:
    nutrient_rows = nutrients or [
        {"code": "ENERGY_KCAL", "amount_per_100g": "100", "unit": "kcal"},
        {"code": "PROTEIN_G", "amount_per_100g": "1", "unit": "g"},
        {"code": "CARBS_G", "amount_per_100g": "20", "unit": "g"},
        {"code": "FAT_G", "amount_per_100g": "0.5", "unit": "g"},
        {"code": "FIBER_G", "amount_per_100g": "2", "unit": "g"},
    ]
    summary = {"energy_kcal": "0", "protein_g": "0", "carbs_g": "0", "fat_g": "0", "fiber_g": "0"}
    code_map = {
        "ENERGY_KCAL": "energy_kcal",
        "PROTEIN_G": "protein_g",
        "CARBS_G": "carbs_g",
        "FAT_G": "fat_g",
        "FIBER_G": "fiber_g",
    }
    for row in nutrient_rows:
        code = str(row.get("code") or "")
        if code in code_map:
            summary[code_map[code]] = str(row.get("amount_per_100g") or "0")
    return {
        "id": product_id,
        "source": "custom",
        "source_id": product_id,
        "visibility": "private",
        "barcode": None,
        "name": name,
        "brand": brand,
        "categories": ["Fixture"],
        "default_quantity": "100",
        "default_unit": "g",
        "nutrition_summary": {"per_100g": summary},
        "nutrients": nutrient_rows,
        "servings": [],
        "allowed_units": [
            {"code": "g", "name": "Gram", "kind": "mass"},
            {"code": "serving", "name": "Serving", "kind": "serving"},
        ],
    }


def chat_reply(request: dict[str, Any]) -> dict[str, Any]:
    """One card per conversation; a request that already carries one gets text only."""
    if request.get("card") is not None:
        return {"message": "Anything else?", "card": None, "web_searches": []}
    today = str(request["today"])
    return {
        "message": "I found the bar online and estimated the rotis. Check the card, then save.",
        "web_searches": ["Native QA protein bar nutrition"],
        "card": {
            "foods": [
                {
                    "id": "food_1",
                    "draft": {
                        "name": "Native QA Protein Bar",
                        "brand": "Native QA",
                        "categories": [],
                        "default_quantity": "1",
                        "default_unit": "bar",
                        "nutrients": [
                            {"code": "ENERGY_KCAL", "amount_per_100g": "380"},
                            {"code": "PROTEIN_G", "amount_per_100g": "33.3"},
                            {"code": "CARBS_G", "amount_per_100g": "38"},
                            {"code": "FAT_G", "amount_per_100g": "11"},
                        ],
                        "servings": [{"unit": "bar", "grams_per_unit": "60"}],
                    },
                    "source": {
                        "kind": "web",
                        "matched_name": "Native QA Protein Bar 60 g",
                        "basis": "per_100g",
                        "basis_quote": "Per 100 g",
                        "serving_grams": "60",
                        "evidence": [],
                        "source_url": "https://www.example.com/protein-bar",
                        "warnings": ["sources_disagree"],
                    },
                }
            ],
            "logs": [
                {
                    "log_date": today,
                    "meal_slot": "lunch",
                    "item": {"type": "one_off"},
                    "name": "Native QA Roti",
                    "brand": None,
                    "quantity": {"amount": "2", "unit": "piece"},
                    "nutrients": [
                        {"code": "ENERGY_KCAL", "amount": "240", "unit": "kcal"},
                        {"code": "PROTEIN_G", "amount": "7", "unit": "g"},
                        {"code": "CARBS_G", "amount": "46", "unit": "g"},
                        {"code": "FAT_G", "amount": "3", "unit": "g"},
                    ],
                },
                {
                    "log_date": today,
                    "meal_slot": "snack",
                    "item": {"type": "new_food", "food_id": "food_1"},
                    "name": "Native QA Protein Bar",
                    "brand": "Native QA",
                    "quantity": {"amount": "1", "unit": "bar"},
                    "nutrients": [
                        {"code": "ENERGY_KCAL", "amount": "228", "unit": "kcal"},
                        {"code": "PROTEIN_G", "amount": "19.98", "unit": "g"},
                        {"code": "CARBS_G", "amount": "22.8", "unit": "g"},
                        {"code": "FAT_G", "amount": "6.6", "unit": "g"},
                    ],
                },
            ],
        },
    }


def make_custom_product(product_id: str, body: dict) -> dict:
    nutrient_rows: list[dict] = []
    for item in body.get("nutrients") or []:
        code = str(item.get("code") or "")
        if not code:
            continue
        nutrient_rows.append(
            {
                "code": code,
                "amount_per_100g": str(item.get("amount_per_100g") or "0"),
                "unit": CATALOG_UNITS.get(code, ""),
            }
        )
    product = make_product(
        product_id,
        str(body.get("name") or "Native QA custom food"),
        brand=body.get("brand"),
        nutrients=nutrient_rows or None,
    )
    categories = body.get("categories")
    if isinstance(categories, list):
        product["categories"] = [str(category) for category in categories]
    if body.get("default_quantity") is not None:
        product["default_quantity"] = str(body["default_quantity"])
    if body.get("default_unit") is not None:
        product["default_unit"] = str(body["default_unit"])
    servings = body.get("servings")
    if isinstance(servings, list):
        product["servings"] = [
            {
                "unit": str(item.get("unit") or ""),
                "grams_per_unit": str(item.get("grams_per_unit") or "0"),
            }
            for item in servings
        ]
    for item in product.get("nutrients") or []:
        item.setdefault("source", "fixture")
        item.setdefault("confidence", "high")
    return product


QA_APPLE_BARCODE = "0123456789012"


PRODUCT_BASES = {
    "qa-apple": {"name": "Native QA Apple", "energy": 100.0, "protein": 1.0, "carbs": 20.0, "fat": 0.5, "fiber": 2.0, "servings": [{"unit": "serving", "grams_per_unit": 100.0}], "nutrients": [
        {"code": "ENERGY_KCAL", "amount": "100", "unit": "kcal"},
        {"code": "PROTEIN_G", "amount": "1", "unit": "g"},
        {"code": "CARBS_G", "amount": "20", "unit": "g"},
        {"code": "FAT_G", "amount": "0.5", "unit": "g"},
        {"code": "FIBER_G", "amount": "2", "unit": "g"},
    ]},
    "qa-pear": {"name": "Native QA Pear", "energy": 80.0, "protein": 0.5, "carbs": 18.0, "fat": 0.2, "fiber": 3.0, "servings": [{"unit": "serving", "grams_per_unit": 100.0}], "nutrients": [
        {"code": "ENERGY_KCAL", "amount": "80", "unit": "kcal"},
        {"code": "PROTEIN_G", "amount": "0.5", "unit": "g"},
        {"code": "CARBS_G", "amount": "18", "unit": "g"},
        {"code": "FAT_G", "amount": "0.2", "unit": "g"},
        {"code": "FIBER_G", "amount": "3", "unit": "g"},
    ]},
}


def product_name(state: "FixtureState", product_id: str) -> str | None:
    base = PRODUCT_BASES.get(product_id)
    if base is not None:
        result = dict(base)
        result.setdefault("servings", base.get("servings", []))
        return result["name"]
    for food in state.custom_foods:
        if food["id"] == product_id:
            return food["name"]
    return None


def product_nutrition(state: "FixtureState", product_id: str) -> dict:
    base = PRODUCT_BASES.get(product_id)
    if base is not None:
        return base
    for food in state.custom_foods:
        if food["id"] == product_id:
            summary = food.get("nutrition_summary", {}).get("per_100g", {})
            servings = [
                {"unit": str(item.get("unit") or ""), "grams_per_unit": float(item.get("grams_per_unit") or 0)}
                for item in (food.get("servings") or [])
            ]
            return {
                "name": food["name"],
                "energy": float(summary.get("energy_kcal", "0")),
                "protein": float(summary.get("protein_g", "0")),
                "carbs": float(summary.get("carbs_g", "0")),
                "fat": float(summary.get("fat_g", "0")),
                "fiber": float(summary.get("fiber_g", "0")),
                "servings": servings,
            }
    return {"name": "", "energy": 0.0, "protein": 0.0, "carbs": 0.0, "fat": 0.0, "fiber": 0.0, "servings": []}


def product_quantity_to_grams(state: "FixtureState", product_id: str, amount: str, unit: str) -> float | None:
    try:
        amount_value = float(amount)
    except (TypeError, ValueError):
        return None
    if unit in MASS_FACTORS:
        return amount_value * MASS_FACTORS[unit]
    info = product_nutrition(state, product_id)
    for serving in info.get("servings") or []:
        if str(serving.get("unit")) == unit:
            try:
                return amount_value * float(serving.get("grams_per_unit") or 0)
            except (TypeError, ValueError):
                return None
    # base product servings fallback
    base = PRODUCT_BASES.get(product_id)
    if base is not None:
        for serving in base.get("servings") or []:
            if str(serving.get("unit")) == unit:
                try:
                    return amount_value * float(serving.get("grams_per_unit") or 0)
                except (TypeError, ValueError):
                    return None
    # custom food servings
    for food in state.custom_foods:
        if food["id"] == product_id:
            for serving in food.get("servings") or []:
                if str(serving.get("unit")) == unit:
                    try:
                        return amount_value * float(serving.get("grams_per_unit") or 0)
                    except (TypeError, ValueError):
                        return None
    return None


def product_nutrients_for(state: "FixtureState", product_id: str, amount: str, unit: str) -> list[dict] | None:
    grams = product_quantity_to_grams(state, product_id, amount, unit)
    if grams is None or grams <= 0:
        return None
    info = product_nutrition(state, product_id)
    rows = info.get("nutrients") or []
    # base product nutrients fallback
    base = PRODUCT_BASES.get(product_id)
    if not rows and base is not None:
        rows = [
            {"code": item["code"], "amount_per_100g": item["amount"], "unit": item["unit"]}
            for item in base.get("nutrients", [])
        ]
    # custom product nutrients
    if not rows:
        for food in state.custom_foods:
            if food["id"] == product_id:
                rows = food.get("nutrients") or []
                break
    result: list[dict] = []
    for row in rows:
        code = str(row.get("code") or "")
        per_raw = row.get("amount_per_100g", row.get("amount"))
        try:
            per = float(per_raw or 0)
        except (TypeError, ValueError):
            return None
        row_unit = str(row.get("unit") or "")
        value = per * grams / 100.0
        result.append({"code": code, "amount": f"{value:g}", "unit": row_unit})
    if not result:
        return None
    return result


def meal_component_grams(item: dict, state: "FixtureState" | None = None, product_id: str | None = None) -> float:
    quantity = item.get("quantity") or {}
    amount = str(quantity.get("amount") or "0")
    unit = str(quantity.get("unit") or "g")
    pid = product_id or str((item.get("item") or {}).get("id") or "")
    if state is not None:
        grams = product_quantity_to_grams(state, pid, amount, unit)
        return grams if grams is not None else 0.0
    if unit in MASS_FACTORS:
        try:
            return float(amount) * MASS_FACTORS[unit]
        except (TypeError, ValueError):
            return 0.0
    return 0.0


def meal_nutrients_for(state: "FixtureState", meal_id: str, amount: str, unit: str) -> list[dict]:
    meal = next((item for item in state.meals if item["id"] == meal_id), None)
    if meal is None:
        return nutrient_amounts(float(amount) if _is_number(amount) else 0.0)
    total_component_grams = 0.0
    totals = {"energy": 0.0, "protein": 0.0, "carbs": 0.0, "fat": 0.0, "fiber": 0.0}
    for component in meal.get("components") or []:
        product_id = str((component.get("item") or {}).get("id") or "")
        base = product_nutrition(state, product_id)
        comp_grams = meal_component_grams(component)
        total_component_grams += comp_grams
        factor = comp_grams / 100.0
        totals["energy"] += base.get("energy", 0.0) * factor
        totals["protein"] += base.get("protein", 0.0) * factor
        totals["carbs"] += base.get("carbs", 0.0) * factor
        totals["fat"] += base.get("fat", 0.0) * factor
        totals["fiber"] += base.get("fiber", 0.0) * factor
    requested_grams = float(amount) if unit == "g" else 0.0
    if total_component_grams <= 0.0 or requested_grams <= 0.0:
        return nutrient_amounts(0.0)
    scale = requested_grams / total_component_grams
    energy = totals["energy"] * scale
    protein = totals["protein"] * scale
    carbs = totals["carbs"] * scale
    fat = totals["fat"] * scale
    fiber = totals["fiber"] * scale
    return [
        {"code": "ENERGY_KCAL", "amount": f"{energy:g}", "unit": "kcal"},
        {"code": "PROTEIN_G", "amount": f"{protein:g}", "unit": "g"},
        {"code": "CARBS_G", "amount": f"{carbs:g}", "unit": "g"},
        {"code": "FAT_G", "amount": f"{fat:g}", "unit": "g"},
        {"code": "FIBER_G", "amount": f"{fiber:g}", "unit": "g"},
    ]


def _is_number(value: str) -> bool:
    try:
        float(value)
        return True
    except (TypeError, ValueError):
        return False


def compute_meal_nutrients(state: "FixtureState", meal_id: str, amount: str, unit: str):
    with state.lock:
        meal = next((item for item in state.meals if item["id"] == meal_id), None)
        if meal is None:
            return ("not_found", None)
        if unit not in MASS_FACTORS:
            return ("validation", None)
        try:
            requested_grams = float(amount) * MASS_FACTORS[unit]
        except (TypeError, ValueError):
            return ("validation", None)
        if requested_grams <= 0:
            return ("validation", None)
        total_component_grams = 0.0
        totals = {"energy": 0.0, "protein": 0.0, "carbs": 0.0, "fat": 0.0, "fiber": 0.0}
        for component in meal.get("components") or []:
            item = component.get("item") or {}
            product_id = str(item.get("id") or "")
            base = product_nutrition(state, product_id)
            comp_amount = str((component.get("quantity") or {}).get("amount") or "0")
            comp_unit = str((component.get("quantity") or {}).get("unit") or "g")
            comp_grams = product_quantity_to_grams(state, product_id, comp_amount, comp_unit)
            if comp_grams is None or comp_grams <= 0:
                return ("validation", None)
            total_component_grams += comp_grams
            factor = comp_grams / 100.0
            totals["energy"] += base.get("energy", 0.0) * factor
            totals["protein"] += base.get("protein", 0.0) * factor
            totals["carbs"] += base.get("carbs", 0.0) * factor
            totals["fat"] += base.get("fat", 0.0) * factor
            totals["fiber"] += base.get("fiber", 0.0) * factor
        if total_component_grams <= 0:
            return ("validation", None)
        scale = requested_grams / total_component_grams
        nutrients = [
            {"code": "ENERGY_KCAL", "amount": f"{totals['energy'] * scale:g}", "unit": "kcal"},
            {"code": "PROTEIN_G", "amount": f"{totals['protein'] * scale:g}", "unit": "g"},
            {"code": "CARBS_G", "amount": f"{totals['carbs'] * scale:g}", "unit": "g"},
            {"code": "FAT_G", "amount": f"{totals['fat'] * scale:g}", "unit": "g"},
            {"code": "FIBER_G", "amount": f"{totals['fiber'] * scale:g}", "unit": "g"},
        ]
        return (None, nutrients)


def make_meal(
    state: "FixtureState",
    meal_id: str,
    body: dict,
    existing: dict | None = None,
) -> dict:
    components: list[dict] = []
    energy = protein = carbs = fat = fiber = 0.0
    total_grams = 0.0
    for index, item in enumerate(body.get("components") or []):
        reference = item.get("item") or {}
        product_id = str(reference.get("id") or "")
        quantity = item.get("quantity") or {}
        amount = str(quantity.get("amount") or "100")
        unit = str(quantity.get("unit") or "g")
        grams = product_quantity_to_grams(state, product_id, amount, unit)
        if grams is None:
            grams = 0.0
        total_grams += grams
        base = product_nutrition(state, product_id)
        factor = grams / 100.0
        energy += base["energy"] * factor
        protein += base["protein"] * factor
        carbs += base["carbs"] * factor
        fat += base["fat"] * factor
        fiber += base.get("fiber", 0.0) * factor
        components.append(
            {
                "id": f"{meal_id}-component-{index + 1}",
                "item": {"type": "product", "id": product_id},
                "quantity": {"amount": amount, "unit": unit},
                "nutrition_summary": {
                    "energy_kcal": f"{base['energy'] * factor:g}",
                    "protein_g": f"{base['protein'] * factor:g}",
                    "carbs_g": f"{base['carbs'] * factor:g}",
                    "fat_g": f"{base['fat'] * factor:g}",
                    "fiber_g": f"{base.get('fiber', 0.0) * factor:g}",
                },
            }
        )
    total_quantity = body.get("total_quantity")
    if not isinstance(total_quantity, dict) or not total_quantity:
        total_quantity = {
            "amount": f"{total_grams:g}" if total_grams > 0 else "100",
            "unit": "g",
        }
    timestamp = "2026-11-19T12:00:00Z"
    return {
        "id": meal_id,
        "name": str(body.get("name") or "Native QA Meal"),
        "notes": body.get("notes"),
        "total_quantity": {
            "amount": str(total_quantity.get("amount") or "100"),
            "unit": str(total_quantity.get("unit") or "g"),
        },
        "nutrition_summary": {
            "energy_kcal": f"{energy:g}",
            "protein_g": f"{protein:g}",
            "carbs_g": f"{carbs:g}",
            "fat_g": f"{fat:g}",
            "fiber_g": f"{fiber:g}",
        },
        "components": components,
        "created_at": (existing or {}).get("created_at", timestamp),
        "updated_at": timestamp,
    }


def decorate_meal(state: "FixtureState", meal: dict) -> dict:
    decorated = copy.deepcopy(meal)
    for component in decorated.get("components") or []:
        product_id = str((component.get("item") or {}).get("id") or "")
        name = product_name(state, product_id)
        if name is not None:
            component["name"] = name
    return decorated


LOG_ITEM_SEARCH_TIMESTAMP = "2026-11-01T10:00:00Z"
LOG_ITEM_SEARCH_SCOPES = ("all", "history", "my_foods", "my_meals")
LOG_ITEM_SEARCH_PAGE_CEILING = 200
LOG_ITEM_SEARCH_SUMMARY_KEYS = ("energy_kcal", "protein_g", "carbs_g", "fat_g", "fiber_g")
LOG_ITEM_SEARCH_MEAL_SUMMARY_KEYS = ("energy_kcal", "protein_g", "carbs_g", "fat_g")


def catalog_product_fixture(product_id: str) -> dict:
    """ProductSearchItemDto fields for one PRODUCT_BASES entry."""
    base = PRODUCT_BASES[product_id]
    return {
        "id": product_id,
        "source": "local",
        "source_id": product_id,
        "barcode": QA_APPLE_BARCODE if product_id == "qa-apple" else None,
        "name": base["name"],
        "brand": "Native QA",
        "categories": ["Fruit"],
        "nutrition_summary": {
            "per_100g": {
                "energy_kcal": f"{base['energy']:g}",
                "protein_g": f"{base['protein']:g}",
                "carbs_g": f"{base['carbs']:g}",
                "fat_g": f"{base['fat']:g}",
                "fiber_g": f"{base['fiber']:g}",
            }
        },
    }


def search_product_fixture(state: "FixtureState", product_id: str) -> dict | None:
    if product_id in PRODUCT_BASES:
        return catalog_product_fixture(product_id)
    for food in state.custom_foods:
        if food["id"] == product_id:
            return food
    return None


def product_search_item_dto(product: dict) -> dict:
    """ProductSearchItemDto for a catalog fixture or a stored custom food."""
    per_100g = (product.get("nutrition_summary") or {}).get("per_100g") or {}
    return {
        "id": str(product["id"]),
        "source": str(product.get("source") or "local"),
        "source_id": str(product.get("source_id") or product["id"]),
        "barcode": product.get("barcode"),
        "name": str(product["name"]),
        "brand": product.get("brand"),
        "categories": [str(category) for category in product.get("categories") or []],
        "nutrition_summary": {
            "per_100g": {
                key: str(per_100g.get(key) or "0")
                for key in LOG_ITEM_SEARCH_SUMMARY_KEYS
            }
        },
        "created_at": LOG_ITEM_SEARCH_TIMESTAMP,
        "updated_at": LOG_ITEM_SEARCH_TIMESTAMP,
    }


def meal_search_item_dto(meal: dict) -> dict:
    summary = meal.get("nutrition_summary") or {}
    return {
        "id": str(meal["id"]),
        "name": str(meal["name"]),
        "component_count": len(meal.get("components") or []),
        "total_quantity": copy.deepcopy(meal.get("total_quantity")),
        "nutrition_summary": {
            key: str(summary.get(key) or "0")
            for key in LOG_ITEM_SEARCH_MEAL_SUMMARY_KEYS
        },
    }


def log_item_search_tier(name: str, query: str) -> int:
    """0 exact, 1 prefix, 2 substring; query is already trimmed and casefolded."""
    folded = name.casefold()
    if folded == query:
        return 0
    if folded.startswith(query):
        return 1
    return 2


def meal_last_used(logs: list[dict], meal_id: str) -> tuple[dict, int] | None:
    """Most recent matching meal log (latest date, then latest appended) and its index."""
    latest: tuple[dict, int] | None = None
    for index, log in enumerate(logs):
        item = log.get("item") or {}
        if item.get("type") != "meal" or item.get("id") != meal_id:
            continue
        log_date = str(log.get("log_date"))
        if latest is None or log_date >= latest[0]["log_date"]:
            quantity = log.get("quantity") or {}
            latest = (
                {
                    "log_date": log_date,
                    "quantity": {
                        "amount": str(quantity.get("amount") or "100"),
                        "unit": str(quantity.get("unit") or "g"),
                    },
                },
                index,
            )
    return latest


def make_log(
    log_id: str,
    log_date: str,
    meal_slot: str | None,
    name: str,
    amount: str = "100",
    unit: str = "g",
    notes: str | None = None,
) -> dict:
    return {
        "id": log_id,
        "log_date": log_date,
        "device_timezone": "Europe/London",
        "meal_slot": meal_slot,
        "item": {
            "type": "product",
            "id": "qa-apple",
            "name": name,
            "brand": "Native QA",
        },
        "quantity": {"amount": amount, "unit": unit},
        "nutrients": nutrient_amounts(float(amount)),
        "notes": notes,
    }


def log_create_fingerprint(
    log_date: str,
    meal_slot: object,
    device_timezone: object,
    item_type: str,
    item_id: str,
    amount: str,
    unit: str,
    notes: object,
) -> tuple:
    timezone_value = None
    if device_timezone is not None:
        trimmed = str(device_timezone).strip()
        timezone_value = trimmed or None
    try:
        normalized_amount = str(Decimal(amount).normalize())
    except (InvalidOperation, TypeError, ValueError):
        normalized_amount = amount
    return (
        log_date,
        None if meal_slot is None else str(meal_slot),
        timezone_value,
        item_type,
        item_id,
        normalized_amount,
        unit,
        None if notes is None else str(notes),
    )


class FixtureState:
    def __init__(self) -> None:
        self.lock = threading.RLock()
        self.reset({})

    def reset(self, body: dict) -> dict:
        with self.lock:
            today = today_from_reset(body)
            historical = today - dt.timedelta(days=1)
            self.today = iso_date(today)
            self.historical = iso_date(historical)
            self.identity_id = str(uuid.uuid4())
            self.profile_id = FIXTURE_PROFILE_ID
            self.session_token = "qa-session-" + uuid.uuid4().hex
            self.log_post_mode = body.get("log_post", "success")
            if self.log_post_mode not in {"success", "fail_once"}:
                self.log_post_mode = "success"
            self.log_fail_once_armed = self.log_post_mode == "fail_once"
            self.seed_logs = body.get("seed_logs", True) is not False
            self.recent_items = [
                {
                    "item": {
                        "type": "product",
                        "id": "qa-apple",
                        "name": "Native QA Apple",
                        "brand": "Native QA",
                    },
                    "last_used_date": self.historical,
                    "meal_slot": "breakfast",
                    "quantity": {"amount": "100", "unit": "g"},
                    "nutrition_summary": {
                        "energy_kcal": "100",
                        "protein_g": "1",
                        "carbs_g": "20",
                        "fat_g": "0.5",
                        "fiber_g": "2",
                    },
                    "top_quantities": [
                        {"quantity": {"amount": "100", "unit": "g"}, "log_count": 3},
                        {"quantity": {"amount": "50", "unit": "g"}, "log_count": 1},
                    ],
                },
                {
                    "item": {
                        "type": "product",
                        "id": "qa-pear",
                        "name": "Native QA Pear",
                        "brand": "Native QA",
                    },
                    "last_used_date": self.historical,
                    "meal_slot": "lunch",
                    "quantity": {"amount": "1", "unit": "serving"},
                    "nutrition_summary": {
                        "energy_kcal": "80",
                        "protein_g": "0.5",
                        "carbs_g": "18",
                        "fat_g": "0.2",
                        "fiber_g": "3",
                    },
                    "top_quantities": [
                        {"quantity": {"amount": "1", "unit": "serving"}, "log_count": 2}
                    ],
                },
            ]
            self.custom_foods: list[dict] = []
            self.custom_food_create_count = 0
            self.custom_food_update_count = 0
            self.custom_food_delete_count = 0
            self.custom_food_delete_attempts = 0
            self.last_custom_food_create = None
            self.assistant_enabled = body.get("assistant_enabled") is True
            self.assistant_supports_images = body.get("assistant_supports_images") is True
            self.assistant_draft_request_count = 0
            self.assistant_last_purpose: str | None = None
            self.assistant_photo_parts = 0
            self.assistant_photo_bytes: list[str] = []
            self.meal_create_count = 0
            self.meal_update_count = 0
            self.meal_delete_count = 0
            self.meal_delete_attempts = 0
            self.logs: list[dict] = []
            if self.seed_logs:
                self.logs = [
                    make_log(
                        "hist-log-001",
                        self.historical,
                        "breakfast",
                        "Historical Oats",
                        notes="Native QA historical breakfast",
                    ),
                    make_log("hist-log-002", self.historical, "breakfast", "Historical Yogurt"),
                    make_log("hist-log-003", self.historical, "lunch", "Historical Rice"),
                    make_log("hist-log-004", self.historical, "lunch", "Historical Beans"),
                    make_log("hist-log-005", self.historical, "dinner", "Historical Pasta"),
                    make_log("hist-log-006", self.historical, "dinner", "Historical Sauce"),
                    make_log("hist-log-007", self.historical, "snack", "Historical Apple"),
                    make_log(
                        "hist-log-008",
                        self.historical,
                        "late_night_snack",
                        "Historical Tea",
                        notes="Retained slot",
                    ),
                ]
            self.next_batch_log_number = len(self.logs) + 1
            self.goal = {
                "requested_date": self.today,
                "effective_from": None,
                "source": "saved",
                "calorie_target": 2000,
                "protein_target_g": 150,
                "carbs_target_g": 250,
                "fat_target_g": 70,
            }
            self.goal_history: list[tuple[str | None, dict]] = [
                (None, copy.deepcopy(self.goal))
            ]
            self.enabled_slots = [
                "breakfast",
                "lunch",
                "dinner",
                "snack",
                "late_night_snack",
            ]
            self.log_post_attempts = 0
            self.log_create_post_attempts = 0
            self.ad_hoc_log_post_attempts = 0
            self.log_delete_attempts = 0
            self.log_put_attempts = 0
            self.log_idempotency_keys: dict[str, tuple[tuple, str]] = {}
            self.epoch = getattr(self, "epoch", 0) + 1
            self.fail_batch_once = body.get("fail_batch_once") is True
            self.batch_fail_once_armed = self.fail_batch_once
            self.fail_log_delete_once = body.get("fail_log_delete_once") is True
            self.log_delete_fail_once_armed = self.fail_log_delete_once
            self.fail_log_put_once = body.get("fail_log_put_once") is True
            self.log_put_fail_once_armed = self.fail_log_put_once
            self.log_post_hold = body.get("log_post_hold") is True
            self.logs_get_attempts = 0
            self.logs_get_in_flight = 0
            self.logs_get_commits = 0
            self.logs_get_hold_armed = False
            self.logs_get_hold_date: str | None = None
            self.logs_get_hold_changed = False
            self.latest_diagnostics_enabled = body.get("latest_slots_401_once") is True
            self.latest_slots_401_armed = self.latest_diagnostics_enabled
            self.latest_slots_read_attempts = 0
            self.latest_slots_401_consumed = 0
            self.track_nutrition_reads = body.get("track_nutrition_reads") is True
            self.nutrition_details_requested_dates: list[str] = []
            for gate in getattr(self, "batch_post_gates", {}).values():
                gate.event.set()
            self.batch_post_gates: dict[str, BatchPostGate] = {}
            self.log_batch_post_commits = 0
            self.log_batch_post_in_flight = 0
            for gate in getattr(self, "logs_get_gates", {}).values():
                gate.event.set()
            self.logs_get_gates: dict[str, LogsGetGate] = {}
            self.api_keys: list[dict] = [
                {
                    "id": "qa-api-key-1",
                    "name": "Native QA existing key",
                    "token_hint": "qa_…0001",
                    "scope": "read",
                    "created_at": "2026-11-01T10:00:00Z",
                    "last_used_at": None,
                    "expires_at": None,
                }
            ]
            self.meals: list[dict] = [
                {
                    "id": "qa-meal-1",
                    "name": "Native QA Meal",
                    "notes": "Fixture meal",
                    "total_quantity": {"amount": "1", "unit": "serving"},
                    "nutrition_summary": {
                        "energy_kcal": "200",
                        "protein_g": "2",
                        "carbs_g": "40",
                        "fat_g": "1",
                        "fiber_g": "2",
                    },
                    "components": [
                        {
                            "id": "qa-meal-component-1",
                            "item": {"type": "product", "id": "qa-apple"},
                            "quantity": {"amount": "100", "unit": "g"},
                            "nutrition_summary": {
                                "energy_kcal": "100",
                                "protein_g": "1",
                                "carbs_g": "20",
                                "fat_g": "0.5",
                                "fiber_g": "2",
                            },
                        }
                    ],
                    "created_at": "2026-11-01T10:00:00Z",
                    "updated_at": "2026-11-01T10:00:00Z",
                }
            ]
            return self.summary()

    def summary(self) -> dict:
        return {
            "ok": True,
            "fixture": "native-completion-qa",
            "today": self.today,
            "historical": self.historical,
            "identity_id": self.identity_id,
            "profile_id": self.profile_id,
            "log_post": self.log_post_mode,
            "capabilities": {
                "fail_batch_once": True,
                "fail_log_delete_once": True,
                "fail_log_put_once": True,
                "log_post_hold": True,
                "logs_get_hold": True,
                "latest_slots_read_401": True,
            },
            "injected_transient_message": TRANSIENT_FAILURE_MESSAGE,
        }

    def session(self) -> dict:
        return {
            "identity": {
                "id": self.identity_id,
                "username": FIXTURE_USERNAME,
                "role": "user",
            },
            "profile": {
                "id": self.profile_id,
                "display_name": "Native QA User",
            },
        }


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "CalCoNativeQAMock/1.0"

    _request_body: bytes | None = None

    @property
    def state(self) -> FixtureState:
        return self.server.state  # type: ignore[attr-defined]

    def handle_one_request(self) -> None:
        self._request_body = None
        super().handle_one_request()

    def log_message(self, fmt: str, *args) -> None:
        pass

    def _body(self) -> bytes:
        if self._request_body is not None:
            return self._request_body
        transfer_encoding = (self.headers.get("Transfer-Encoding") or "").lower()
        if "chunked" in transfer_encoding:
            chunks: list[bytes] = []
            while True:
                line = self.rfile.readline(65537).strip()
                size = int(line.split(b";", 1)[0] or b"0", 16)
                if size == 0:
                    self.rfile.readline(65537)
                    break
                chunks.append(self.rfile.read(size))
                self.rfile.read(2)
            self._request_body = b"".join(chunks)
        else:
            length = int(self.headers.get("Content-Length", "0") or "0")
            self._request_body = self.rfile.read(length) if length else b""
        return self._request_body

    def _json_body(self) -> dict:
        raw = self._body()
        if not raw:
            return {}
        try:
            value = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            return {}
        return value if isinstance(value, dict) else {}

    def _send(self, status: int, payload: object | None = None, headers=None) -> None:
        body = b"" if payload is None else json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        for name, value in (headers or []):
            self.send_header(name, value)
        self.end_headers()
        if body:
            self.wfile.write(body)

    def _error(self, status: int, code: str, message: str) -> None:
        self._send(status, {"error": {"code": code, "message": message}})

    @staticmethod
    def _qa_product_detail(product_id: str) -> dict:
        base = PRODUCT_BASES[product_id]
        summary = {
            "energy_kcal": f"{base['energy']:g}",
            "protein_g": f"{base['protein']:g}",
            "carbs_g": f"{base['carbs']:g}",
            "fat_g": f"{base['fat']:g}",
            "fiber_g": f"{base['fiber']:g}",
        }
        return {
            "id": product_id,
            "source": "local",
            "source_id": product_id,
            "visibility": "private",
            "barcode": QA_APPLE_BARCODE if product_id == "qa-apple" else None,
            "name": base["name"],
            "brand": "Native QA",
            "categories": ["Fruit"],
            "default_quantity": "100",
            "default_unit": "g",
            "nutrition_summary": {"per_100g": summary},
            "nutrients": [
                {
                    "code": item["code"],
                    "amount_per_100g": item["amount"],
                    "unit": item["unit"],
                    "source": "fixture",
                    "confidence": "high",
                }
                for item in base["nutrients"]
            ],
            "servings": [
                {"unit": "serving", "grams_per_unit": "100"}
            ],
            "allowed_units": [
                {"code": "g", "name": "Gram", "kind": "mass"},
                {"code": "serving", "name": "Serving", "kind": "serving"},
            ],
        }

    def _authorized(self) -> bool:
        cookie_header = self.headers.get("Cookie", "")
        for part in cookie_header.split(";"):
            name, _, value = part.strip().partition("=")
            if name == COOKIE_NAME and value == self.state.session_token:
                return True
        return False

    def _reject_legacy_account_header(self) -> bool:
        if self.headers.get(LEGACY_ACCOUNT_HEADER) is None:
            return False
        self._error(
            400,
            "unexpected_account_header",
            "Account-binding headers are not part of the normal API.",
        )
        return True

    def _require_auth(self) -> bool:
        if not self._authorized():
            self._error(401, "unauthorized", "Sign in required.")
            return False
        return True

    def _query(self) -> dict[str, list[str]]:
        return parse_qs(urlparse(self.path).query)

    def _multipart_conversation(self) -> tuple[dict, list[dict]] | None:
        content_type = self.headers.get("Content-Type", "")
        if not content_type.lower().startswith("multipart/form-data"):
            return None
        boundary: str | None = None
        for part in content_type.split(";"):
            name, _, value = part.strip().partition("=")
            if name.lower() == "boundary":
                boundary = value.strip().strip('"')
        if not boundary:
            return None
        raw = self._body()
        conversation: dict | None = None
        photos: list[dict] = []
        for part in raw.split(("--" + boundary).encode("utf-8")):
            if part.startswith(b"--"):
                break
            if part.startswith(b"\r\n"):
                part = part[2:]
            headers, separator, data = part.partition(b"\r\n\r\n")
            if not separator:
                continue
            if data.endswith(b"\r\n"):
                data = data[:-2]
            header_lines = headers.split(b"\r\n")
            if b'name="conversation"' in headers:
                try:
                    conversation = json.loads(data.strip().decode("utf-8"))
                except (UnicodeDecodeError, json.JSONDecodeError):
                    return None
                continue
            if b'name="photos"' not in headers:
                continue
            disposition = ""
            content_type_value: str | None = None
            for line in header_lines:
                name, sep, value = line.decode("utf-8", errors="replace").partition(":")
                if not sep:
                    continue
                header_name = name.strip().lower()
                if header_name == "content-disposition":
                    disposition = value.strip()
                elif header_name == "content-type":
                    content_type_value = value.strip()
            photos.append(
                {
                    "filename": "filename=" in disposition.lower(),
                    "content_type": content_type_value,
                    "data": data,
                }
            )
        if conversation is None:
            return None
        return conversation, photos

    def _log_items_search(self) -> None:
        query = self._query()
        scope = (query.get("scope") or ["all"])[0]
        if scope not in LOG_ITEM_SEARCH_SCOPES:
            self._error(400, "validation", "scope must be one of all, history, my_foods, my_meals.")
            return
        try:
            limit = int((query.get("limit") or ["25"])[0])
        except ValueError:
            self._error(400, "validation", "limit must be an integer.")
            return
        limit = max(1, min(50, limit))
        try:
            offset = int((query.get("offset") or ["0"])[0])
        except ValueError:
            self._error(400, "validation", "offset must be a non-negative integer.")
            return
        if offset < 0:
            self._error(400, "validation", "offset must be a non-negative integer.")
            return
        text = (query.get("q") or [""])[0].strip().casefold()
        with self.state.lock:
            matches = self._log_items_search_matches(scope, text)
        ceiling = min(len(matches), LOG_ITEM_SEARCH_PAGE_CEILING)
        capped = matches[:ceiling]
        items = capped[offset : offset + limit]
        next_offset = offset + limit if offset + limit < ceiling else None
        self._send(200, {"items": items, "next_offset": next_offset})

    def _log_items_search_matches(self, scope: str, text: str) -> list[dict]:
        state = self.state
        rows: list[tuple[tuple, dict]] = []
        if scope == "all":
            if not text:
                return []
            products = [catalog_product_fixture(product_id) for product_id in PRODUCT_BASES]
            products.extend(state.custom_foods)
            for product in products:
                name = str(product["name"])
                if text not in name.casefold():
                    continue
                rows.append(
                    (
                        (log_item_search_tier(name, text), 1, name.casefold(), str(product["id"])),
                        {
                            "type": "product",
                            "product": product_search_item_dto(product),
                            "last_used": None,
                        },
                    )
                )
            for meal in state.meals:
                name = str(meal["name"])
                if text not in name.casefold():
                    continue
                rows.append(
                    (
                        (log_item_search_tier(name, text), 0, name.casefold(), str(meal["id"])),
                        {
                            "type": "meal",
                            "meal": meal_search_item_dto(meal),
                            "last_used": None,
                        },
                    )
                )
            rows.sort(key=lambda row: row[0])
            return [row[1] for row in rows]
        if scope == "history":
            if not text:
                return []
            for index, recent in enumerate(state.recent_items):
                reference = recent.get("item") or {}
                if reference.get("type") != "product":
                    continue
                product = search_product_fixture(state, str(reference.get("id") or ""))
                if product is None:
                    continue
                name = str(product["name"])
                if text not in name.casefold():
                    continue
                last_used = {
                    "log_date": str(recent.get("last_used_date")),
                    "quantity": copy.deepcopy(
                        recent.get("quantity") or {"amount": "100", "unit": "g"}
                    ),
                }
                rows.append(
                    (
                        (last_used["log_date"], 1, -index),
                        {
                            "type": "product",
                            "product": product_search_item_dto(product),
                            "last_used": last_used,
                        },
                    )
                )
            for meal in state.meals:
                latest = meal_last_used(state.logs, str(meal["id"]))
                if latest is None:
                    continue
                name = str(meal["name"])
                if text not in name.casefold():
                    continue
                last_used, log_index = latest
                rows.append(
                    (
                        (last_used["log_date"], 0, log_index),
                        {
                            "type": "meal",
                            "meal": meal_search_item_dto(meal),
                            "last_used": last_used,
                        },
                    )
                )
            rows.sort(key=lambda row: row[0], reverse=True)
            return [row[1] for row in rows]
        if scope == "my_foods":
            for food in state.custom_foods:
                name = str(food["name"])
                if text and text not in name.casefold():
                    continue
                rows.append(
                    (
                        (name.casefold(), str(food["id"])),
                        {
                            "type": "product",
                            "product": product_search_item_dto(food),
                            "last_used": None,
                        },
                    )
                )
            rows.sort(key=lambda row: row[0])
            return [row[1] for row in rows]
        for meal in state.meals:
            name = str(meal["name"])
            if text and text not in name.casefold():
                continue
            rows.append(
                (
                    (name.casefold(), str(meal["id"])),
                    {
                        "type": "meal",
                        "meal": meal_search_item_dto(meal),
                        "last_used": None,
                    },
                )
            )
        rows.sort(key=lambda row: row[0])
        return [row[1] for row in rows]

    def do_GET(self) -> None:  # noqa: N802
        if self._reject_legacy_account_header():
            return
        path = urlparse(self.path).path
        if path == "/__qa/health":
            self._send(200, self.state.summary())
            return
        if path == "/__qa/state":
            with self.state.lock:
                payload = {
                    "log_count": len(self.state.logs),
                    "log_ids": [log["id"] for log in self.state.logs],
                    "logs": [
                        {
                            "id": log["id"],
                            "date": log["log_date"],
                            "meal_slot": log.get("meal_slot"),
                            "amount": log["quantity"]["amount"],
                            "unit": log["quantity"]["unit"],
                        }
                        for log in self.state.logs
                    ],
                    "log_post_attempts": self.state.log_post_attempts,
                    "log_create_post_attempts": self.state.log_create_post_attempts,
                    "ad_hoc_log_post_attempts": self.state.ad_hoc_log_post_attempts,
                    "log_delete_attempts": self.state.log_delete_attempts,
                    "log_put_attempts": self.state.log_put_attempts,
                    "log_batch_post_commits": self.state.log_batch_post_commits,
                    "log_batch_post_in_flight": self.state.log_batch_post_in_flight,
                    "logs_get_attempts": self.state.logs_get_attempts,
                    "logs_get_in_flight": self.state.logs_get_in_flight,
                    "logs_get_hold_armed": self.state.logs_get_hold_armed,
                    "logs_get_hold_changed": self.state.logs_get_hold_changed,
                    "logs_get_commits": self.state.logs_get_commits,
                    "fail_batch_once": self.state.fail_batch_once,
                    "batch_fail_once_armed": self.state.batch_fail_once_armed,
                    "fail_log_delete_once": self.state.fail_log_delete_once,
                    "log_delete_fail_once_armed": self.state.log_delete_fail_once_armed,
                    "fail_log_put_once": self.state.fail_log_put_once,
                    "log_put_fail_once_armed": self.state.log_put_fail_once_armed,
                    "log_post_hold": self.state.log_post_hold,
                    "fixture_epoch": self.state.epoch,
                    "today": self.state.today,
                    "api_key_count": len(self.state.api_keys),
                    "goal_calories": self.state.goal.get("calorie_target"),
                    "goal": self.state.goal,
                    "preferences": {"enabled_meal_slots": list(self.state.enabled_slots)},
                    "custom_food_count": len(self.state.custom_foods),
                    "custom_food_create_count": self.state.custom_food_create_count,
                    "custom_food_update_count": self.state.custom_food_update_count,
                    "custom_food_delete_count": self.state.custom_food_delete_count,
                    "custom_food_delete_attempts": self.state.custom_food_delete_attempts,
                    "last_custom_food_create": copy.deepcopy(self.state.last_custom_food_create),
                    "assistant_enabled": self.state.assistant_enabled,
                    "assistant_supports_images": self.state.assistant_supports_images,
                    "assistant_draft_request_count": self.state.assistant_draft_request_count,
                    "assistant_last_purpose": self.state.assistant_last_purpose,
                    "assistant_photo_parts": self.state.assistant_photo_parts,
                    "assistant_photo_bytes": list(self.state.assistant_photo_bytes),
                    "meal_count": len(self.state.meals),
                    "meals": self.state.meals,
                    "meal_create_count": self.state.meal_create_count,
                    "meal_update_count": self.state.meal_update_count,
                    "meal_delete_count": self.state.meal_delete_count,
                    "meal_delete_attempts": self.state.meal_delete_attempts,
                }
                if self.state.latest_diagnostics_enabled:
                    payload["latest_slots_read_attempts"] = self.state.latest_slots_read_attempts
                    payload["latest_slots_401_armed"] = self.state.latest_slots_401_armed
                    payload["latest_slots_401_consumed"] = self.state.latest_slots_401_consumed
                if self.state.track_nutrition_reads:
                    payload["nutrition_details_requested_dates"] = list(
                        self.state.nutrition_details_requested_dates
                    )
                self._send(200, payload)
            return
        if path == "/api/auth/bootstrap/status":
            self._send(200, {"admin_exists": True})
            return
        if path == "/api/auth/session":
            if not self._authorized():
                self._error(401, "not_found", "No session.")
                return
            self._send(200, self.state.session())
            return
        if not self._require_auth():
            return

        if path in {"/api/logs/recent-items", "/api/logs/last-used"}:
            with self.state.lock:
                self._send(200, {"items": copy.deepcopy(self.state.recent_items)})
            return
        if path == "/api/logs/latest-slots":
            with self.state.lock:
                if self.state.latest_diagnostics_enabled:
                    self.state.latest_slots_read_attempts += 1
                    if self.state.latest_slots_401_armed:
                        self.state.latest_slots_401_armed = False
                        self.state.latest_slots_401_consumed += 1
                        self._error(401, "unauthorized", "Sign in required.")
                        return
                breakfast = [
                    copy.deepcopy(log)
                    for log in self.state.logs
                    if log["log_date"] == self.state.historical
                    and log["meal_slot"] == "breakfast"
                ]
                self._send(
                    200,
                    {
                        "slots": [
                            {
                                "source_date": self.state.historical,
                                "meal_slot": "breakfast",
                                "items": breakfast,
                            }
                        ]
                    },
                )
            return
        if path == "/api/logs/summary":
            query = self._query()
            start = (query.get("from_date") or [self.state.today])[0]
            end = (query.get("to_date") or [self.state.today])[0]
            days = []
            with self.state.lock:
                for log in self.state.logs:
                    if start <= log["log_date"] <= end:
                        days.append(log["log_date"])
            unique = sorted(set(days))
            self._send(
                200,
                {
                    "days": [
                        {
                            "date": day,
                            "energy_kcal": "800",
                            "protein_g": "8",
                            "carbs_g": "160",
                            "fat_g": "4",
                        }
                        for day in unique
                    ]
                },
            )
            return
        if path == "/api/logs":
            requested = (self._query().get("log_date") or [""])[0]
            gate: LogsGetGate | None = None
            token: str | None = None
            epoch: int | None = None
            with self.state.lock:
                self.state.logs_get_attempts += 1
                epoch = self.state.epoch
                if (
                    self.state.logs_get_hold_armed
                    and requested == self.state.logs_get_hold_date
                ):
                    self.state.logs_get_hold_armed = False
                    changed_row = self.state.logs_get_hold_changed
                    self.state.logs_get_hold_changed = False
                    token = uuid.uuid4().hex
                    gate = LogsGetGate(epoch, changed_row)
                    self.state.logs_get_gates[token] = gate
                    self.state.logs_get_in_flight += 1
            if gate is not None:
                # Wait OUTSIDE the state lock: reset/release stay non-blocking
                # and can always reach the gate while this request is parked.
                released = gate.event.wait(timeout=LOGS_GET_HOLD_TIMEOUT_SECONDS)
                with self.state.lock:
                    self.state.logs_get_gates.pop(token, None)
                    generation_matches = self.state.epoch == epoch
                    if generation_matches:
                        self.state.logs_get_in_flight = max(
                            0, self.state.logs_get_in_flight - 1
                        )
                    if released and generation_matches:
                        items = [
                            copy.deepcopy(log)
                            for log in self.state.logs
                            if log["log_date"] == requested
                        ]
                        if getattr(gate, "changed_row", False):
                            items = items + [
                                make_log(
                                    "refresh-log-1",
                                    requested,
                                    "breakfast",
                                    "Native QA Refresh Row",
                                    amount="100",
                                    unit="g",
                                    notes="Simulated remote refresh row",
                                )
                            ]
                        self.state.logs_get_commits += 1
                if not released or not generation_matches:
                    self._error(
                        503,
                        "temporarily_unavailable",
                        TRANSIENT_FAILURE_MESSAGE,
                    )
                    return
                self._send(200, {"log_date": requested, "items": items})
                return
            with self.state.lock:
                items = [
                    copy.deepcopy(log)
                    for log in self.state.logs
                    if log["log_date"] == requested
                ]
                self.state.logs_get_commits += 1
            self._send(200, {"log_date": requested, "items": items})
            return
        if path.startswith("/api/logs/"):
            log_id = path.rsplit("/", 1)[-1]
            with self.state.lock:
                log = next(
                    (item for item in self.state.logs if item["id"] == log_id),
                    None,
                )
            if log is None:
                self._error(404, "not_found", "Log not found.")
            else:
                self._send(200, log)
            return
        if path == "/api/goal":
            date = (self._query().get("date") or [self.state.today])[0]
            with self.state.lock:
                chosen, chosen_effective = self.state.goal_history[0]
                for effective, version in self.state.goal_history:
                    if effective is None or effective <= date:
                        chosen, chosen_effective = version, effective
                payload = copy.deepcopy(chosen)
            payload["requested_date"] = date
            payload["effective_from"] = chosen_effective
            self._send(200, payload)
            return
        if path == "/api/diary-preferences":
            with self.state.lock:
                self._send(200, {"enabled_meal_slots": list(self.state.enabled_slots)})
            return
        if path == "/api/ai/food-assistant/status":
            self._send(
                200,
                {
                    "enabled": self.state.assistant_enabled,
                    "supports_images": self.state.assistant_supports_images,
                    "supports_chat": self.state.assistant_enabled,
                },
            )
            return
        if path == "/api/units":
            self._send(
                200,
                {
                    "items": [
                        {"code": "g", "name": "Gram", "kind": "mass"},
                        {"code": "ml", "name": "Millilitre", "kind": "volume"},
                    ]
                },
            )
            return
        if path == "/api/foods/custom":
            with self.state.lock:
                self._send(200, {"items": copy.deepcopy(self.state.custom_foods)})
            return
        if path == "/api/nutrients":
            self._send(200, {"items": copy.deepcopy(NUTRIENT_CATALOG)})
            return
        if path == "/api/foods/categories":
            self._send(200, {"items": []})
            return
        if path.startswith("/api/foods/barcode/"):
            barcode = path.rsplit("/", 1)[-1]
            if barcode == QA_APPLE_BARCODE:
                self._send(
                    200,
                    {
                        **self._qa_product_detail("qa-apple"),
                        "lookup": {
                            "origin": "open_food_facts",
                            "note": "Imported from Open Food Facts",
                        },
                    },
                )
            else:
                self._error(404, "not_found", "Fixture barcode not found.")
            return
        if path == "/api/log-items/search":
            self._log_items_search()
            return
        if path == "/api/foods/search":
            summaries = {
                "qa-apple": {
                    "energy_kcal": "100",
                    "protein_g": "1",
                    "carbs_g": "20",
                    "fat_g": "0.5",
                    "fiber_g": "2",
                },
                "qa-pear": {
                    "energy_kcal": "80",
                    "protein_g": "0.5",
                    "carbs_g": "18",
                    "fat_g": "0.2",
                    "fiber_g": "3",
                },
            }
            items = []
            with self.state.lock:
                for product_id, base in PRODUCT_BASES.items():
                    items.append(
                        {
                            "id": product_id,
                            "source": "local",
                            "source_id": product_id,
                            "barcode": QA_APPLE_BARCODE if product_id == "qa-apple" else None,
                            "name": base["name"],
                            "brand": "Native QA",
                            "categories": ["Fruit"],
                            "nutrition_summary": {"per_100g": summaries[product_id]},
                        }
                    )
            self._send(200, {"items": items})
            return
        if path in {"/api/foods/qa-apple", "/api/foods/qa-pear"}:
            product_id = path.rsplit("/", 1)[-1]
            self._send(200, self._qa_product_detail(product_id))
            return
        if path.startswith("/api/foods/"):
            food_id = path.rsplit("/", 1)[-1]
            with self.state.lock:
                food = next(
                    (item for item in self.state.custom_foods if item["id"] == food_id),
                    None,
                )
                if food is not None:
                    self._send(200, copy.deepcopy(food))
                    return
            self._error(404, "not_found", "Food not found.")
            return
        if path == "/api/auth/api-keys":
            with self.state.lock:
                self._send(200, {"items": copy.deepcopy(self.state.api_keys)})
            return
        if path == "/api/meals":
            with self.state.lock:
                self._send(
                    200,
                    {
                        "items": [
                            decorate_meal(self.state, meal)
                            for meal in self.state.meals
                        ]
                    },
                )
            return
        if path.startswith("/api/meals/") and path.endswith("/nutrients"):
            meal_id = path.split("/")[-2]
            query = self._query()
            amount = (query.get("amount") or ["100"])[0]
            unit = (query.get("unit") or ["g"])[0]
            with self.state.lock:
                error, nutrients = compute_meal_nutrients(self.state, meal_id, amount, unit)
                if error == "not_found":
                    self._error(404, "not_found", "Meal not found.")
                    return
                if error is not None:
                    self._error(400, "validation", "Unsupported quantity unit.")
                    return
                summary_map = {row["code"]: row["amount"] for row in nutrients}
                summary = {
                    "energy_kcal": summary_map.get("ENERGY_KCAL", "0"),
                    "protein_g": summary_map.get("PROTEIN_G", "0"),
                    "carbs_g": summary_map.get("CARBS_G", "0"),
                    "fat_g": summary_map.get("FAT_G", "0"),
                    "fiber_g": summary_map.get("FIBER_G", "0"),
                }
                preview_nutrients = [
                    {
                        "code": row["code"],
                        "amount": row["amount"],
                        "unit": row["unit"],
                    }
                    for row in nutrients
                ]
                self._send(
                    200,
                    {
                        "meal_id": meal_id,
                        "quantity": {"amount": amount, "unit": unit},
                        "nutrition_summary": summary,
                        "nutrients": preview_nutrients,
                    },
                )
            return
        if path.startswith("/api/meals/"):
            meal_id = path.rsplit("/", 1)[-1]
            with self.state.lock:
                meal = next(
                    (item for item in self.state.meals if item["id"] == meal_id),
                    None,
                )
                if meal is None:
                    self._error(404, "not_found", "Meal not found.")
                    return
                self._send(200, decorate_meal(self.state, meal))
            return
        if path == "/api/nutrition/details":
            # Select the parsed date (including the historical fallback) and
            # record it in the SAME critical section: a concurrent reset can
            # rotate `historical`, and the echoed date must be the one logged.
            with self.state.lock:
                date = (self._query().get("date") or [self.state.historical])[0]
                if self.state.track_nutrition_reads:
                    self.state.nutrition_details_requested_dates.append(date)
            self._send(
                200,
                {
                    "date": date,
                    "reference": {
                        "code": "native-qa-reference",
                        "name": "Native QA synthetic reference",
                        "authority": "Native QA",
                        "jurisdiction": "Test fixture",
                        "population_label": "Synthetic adult",
                        "source_url": "https://example.invalid/native-qa-reference",
                    },
                    "logged_items": 8,
                    "nutrients": [
                        {
                            "code": "ENERGY_KCAL",
                            "name": "Energy",
                            "section": "overview",
                            "known_amount": "800",
                            "unit": "kcal",
                            "reference_amount": "2000",
                            "guidance_kind": "informational",
                            "items_with_data": 8,
                            "coverage": "complete",
                            "status": "available",
                        },
                        {
                            "code": "PROTEIN_G",
                            "name": "Protein",
                            "section": "overview",
                            "known_amount": "8",
                            "unit": "g",
                            "reference_amount": "50",
                            "guidance_kind": "adequacy",
                            "items_with_data": 8,
                            "coverage": "partial",
                            "status": "below_reference",
                        },
                        {
                            "code": "FIBER_G",
                            "name": "Dietary Fiber",
                            "section": "carbohydrates",
                            "known_amount": "28",
                            "unit": "g",
                            "reference_amount": "28",
                            "guidance_kind": "adequacy",
                            "items_with_data": 8,
                            "coverage": "complete",
                            "status": "met_reference",
                        },
                        {
                            "code": "CARBS_G",
                            "name": "Carbohydrates",
                            "section": "carbohydrates",
                            "known_amount": "100",
                            "unit": "g",
                            "reference_amount": "275",
                            "guidance_kind": "adequacy",
                            "items_with_data": 8,
                            "coverage": "complete",
                            "status": "below_reference",
                        },
                        {
                            "code": "FAT_G",
                            "name": "Fat",
                            "section": "fats",
                            "known_amount": "30",
                            "unit": "g",
                            "reference_amount": "78",
                            "guidance_kind": "adequacy",
                            "items_with_data": 8,
                            "coverage": "complete",
                            "status": "below_reference",
                        },
                        {
                            "code": "ADDED_SUGAR_G",
                            "name": "Added Sugars",
                            "section": "carbohydrates",
                            "known_amount": "25",
                            "unit": "g",
                            "reference_amount": "50",
                            "guidance_kind": "maximum",
                            "items_with_data": 8,
                            "coverage": "complete",
                            "status": "within_limit",
                        },
                        {
                            "code": "SODIUM_MG",
                            "name": "Sodium",
                            "section": "limits",
                            "known_amount": "3000",
                            "unit": "mg",
                            "reference_amount": "2300",
                            "guidance_kind": "maximum",
                            "items_with_data": 8,
                            "coverage": "complete",
                            "status": "over_limit",
                        },
                    ],
                },
            )
            return
        self._error(404, "not_found", f"No fixture route for {path}.")

    def do_POST(self) -> None:  # noqa: N802
        self._body()
        if self._reject_legacy_account_header():
            return
        path = urlparse(self.path).path
        if path == "/__qa/reset":
            self._send(200, self.state.reset(self._json_body()))
            return
        if path == "/__qa/logs-get/arm":
            body = self._json_body()
            with self.state.lock:
                target = body.get("log_date")
                if target is None:
                    target = self.state.today
                changed_row = body.get("changed_row") is True
            if not isinstance(target, str) or not target:
                self._error(
                    400,
                    "invalid_log_date",
                    "log_date must be a non-empty ISO date string.",
                )
                return
            with self.state.lock:
                self.state.logs_get_hold_date = target
                self.state.logs_get_hold_armed = True
                self.state.logs_get_hold_changed = changed_row
            self._send(200, {"armed": True, "log_date": target, "changed_row": changed_row})
            return
        if path == "/__qa/logs-get/release":
            # Non-blocking under the lock; the parked GET reacquires the lock
            # before it commits. Also clears a still-unconsumed arm so no hold
            # leaks into a later GET.
            with self.state.lock:
                released = len(self.state.logs_get_gates)
                for gate in self.state.logs_get_gates.values():
                    gate.event.set()
                self.state.logs_get_hold_armed = False
                self.state.logs_get_hold_date = None
                self.state.logs_get_hold_changed = False
            self._send(200, {"released": released})
            return
        if path == "/__qa/log-post/release":
            with self.state.lock:
                released = len(self.state.batch_post_gates)
                for gate in self.state.batch_post_gates.values():
                    gate.event.set()
            self._send(200, {"released": released})
            return
        if path == "/api/auth/login":
            body = self._json_body()
            if (
                body.get("username") != FIXTURE_USERNAME
                or body.get("password") != FIXTURE_PASSWORD
            ):
                self._error(401, "invalid_credentials", "Invalid credentials.")
                return
            self._send(
                200,
                self.state.session(),
                headers=[
                    (
                        "Set-Cookie",
                        f"{COOKIE_NAME}={self.state.session_token}; "
                        "Path=/; HttpOnly; SameSite=Lax",
                    )
                ],
            )
            return
        if path == "/api/auth/logout":
            with self.state.lock:
                self.state.session_token = "qa-session-" + uuid.uuid4().hex
            self._send(204, None)
            return
        if not self._require_auth():
            return

        if path == "/api/ai/chat":
            if not self.state.assistant_enabled:
                self._error(503, "assistant_disabled", "The assistant is disabled.")
                return
            self._send(200, chat_reply(self._json_body()))
            return
        if path == "/api/ai/custom-food/draft":
            parsed = self._multipart_conversation()
            if parsed is None:
                self._error(400, "invalid_multipart", "Missing conversation multipart field.")
                return
            conversation, photos = parsed
            purpose = str(conversation.get("purpose") or "")
            if purpose not in {"custom_food", "ad_hoc_log"}:
                self._error(400, "invalid_purpose", "Unsupported assistant purpose.")
                return
            if not self.state.assistant_enabled:
                self._error(503, "assistant_disabled", "The assistant is disabled.")
                return
            if photos:
                if not self.state.assistant_supports_images:
                    self._error(
                        400,
                        "photos_not_supported",
                        "this assistant does not support photos",
                    )
                    return
                accepted_photos = 0
                for photo in photos:
                    if not photo["filename"]:
                        self._error(
                            400,
                            "photo_file_required",
                            "each photo must be uploaded as a file",
                        )
                        return
                    if accepted_photos >= 4:
                        self._error(
                            400,
                            "too_many_photos",
                            "only four photos can be attached",
                        )
                        return
                    content_type = photo["content_type"]
                    if content_type is None:
                        self._error(
                            400,
                            "photo_type_required",
                            "each photo must include a file type",
                        )
                        return
                    if not photo["data"]:
                        self._error(400, "photo_empty", "photos cannot be empty")
                        return
                    mime_type = content_type.split(";", 1)[0].strip().lower()
                    if mime_type not in {"image/jpeg", "image/png", "image/webp"}:
                        self._error(
                            400,
                            "photo_unsupported_type",
                            "photos must be JPEG, PNG, or WebP",
                        )
                        return
                    accepted_photos += 1
            with self.state.lock:
                self.state.assistant_draft_request_count += 1
                self.state.assistant_last_purpose = purpose
                self.state.assistant_photo_parts = len(photos)
                self.state.assistant_photo_bytes = [
                    photo["data"].hex() for photo in photos
                ]
            draft = {
                "name": "Native QA AI Oats",
                "brand": "Native QA",
                "categories": ["Breakfast"],
                "default_quantity": "50",
                "default_unit": "g",
                "nutrients": [
                    {"code": "ENERGY_KCAL", "amount_per_100g": "380"},
                    {"code": "PROTEIN_G", "amount_per_100g": "13.5"},
                    {"code": "CARBS_G", "amount_per_100g": "60.25"},
                    {"code": "FAT_G", "amount_per_100g": "7.5"},
                ],
                "servings": [{"unit": "bowl", "grams_per_unit": "40"}],
            }
            payload = {
                "assistant_message": "Fixture draft ready for explicit Library review.",
                "status": "draft_ready",
                "draft": draft,
                "warnings": ["Fixture estimate; review before saving."],
            }
            if purpose == "ad_hoc_log":
                payload["suggested_log"] = {
                    "amount": "1",
                    "unit": "bowl",
                    "total_weight_grams": "40",
                }
            else:
                payload["suggested_log"] = None
            self._send(200, payload)
            return
        if path == "/api/logs/last-used":
            with self.state.lock:
                self._send(200, {"items": copy.deepcopy(self.state.recent_items)})
            return
        if path == "/api/logs/batch":
            body = self._json_body()
            items = body.get("items") or []
            gate: BatchPostGate | None = None
            token: str | None = None
            epoch: int | None = None
            with self.state.lock:
                self.state.log_post_attempts += 1
                if self.state.fail_batch_once and self.state.batch_fail_once_armed:
                    self.state.batch_fail_once_armed = False
                    self._error(
                        503,
                        "temporarily_unavailable",
                        TRANSIENT_FAILURE_MESSAGE,
                    )
                    return
                epoch = self.state.epoch
                if self.state.log_post_hold:
                    token = uuid.uuid4().hex
                    gate = BatchPostGate(epoch)
                    self.state.batch_post_gates[token] = gate
                    self.state.log_batch_post_in_flight += 1
            if gate is not None:
                released = gate.event.wait(timeout=BATCH_HOLD_TIMEOUT_SECONDS)
                with self.state.lock:
                    if token is not None:
                        self.state.batch_post_gates.pop(token, None)
                    generation_matches = self.state.epoch == epoch
                    if generation_matches:
                        self.state.log_batch_post_in_flight = max(
                            0, self.state.log_batch_post_in_flight - 1
                        )
                if not released or not generation_matches:
                    self._error(
                        503,
                        "temporarily_unavailable",
                        TRANSIENT_FAILURE_MESSAGE,
                    )
                    return
            with self.state.lock:
                if self.state.epoch != epoch:
                    self._error(
                        503,
                        "temporarily_unavailable",
                        TRANSIENT_FAILURE_MESSAGE,
                    )
                    return
                try:
                    item_list = list(items)
                except TypeError:
                    self._error(400, "validation", "items must be a list.")
                    return
                created: list[dict] = []
                base_number = self.state.next_batch_log_number
                for index, line in enumerate(item_list):
                    if not isinstance(line, dict):
                        self._error(400, "validation", "batch item must be an object.")
                        return
                    item = line.get("item") or {}
                    quantity = line.get("quantity") or {}
                    item_id = str(item.get("id") or "qa-apple")
                    item_type = str(item.get("type") or "product")
                    name = (
                        "Native QA Apple"
                        if item_id == "qa-apple"
                        else "Native QA Pear"
                        if item_id == "qa-pear"
                        else str(item.get("name") or "Native QA meal")
                    )
                    amount = str(quantity.get("amount") or "100")
                    unit = str(quantity.get("unit") or "g")
                    try:
                        amount_value = float(amount)
                    except (TypeError, ValueError):
                        self._error(400, "validation", "quantity amount must be a number.")
                        return
                    if amount_value <= 0:
                        self._error(400, "validation", "quantity amount must be positive.")
                        return
                    if item_type == "product":
                        computed = product_nutrients_for(self.state, item_id, amount, unit)
                        if computed is None:
                            self._error(400, "validation", "Unsupported quantity unit.")
                            return
                    elif item_type == "meal":
                        error, computed = compute_meal_nutrients(
                            self.state, item_id, amount, unit
                        )
                        if error == "not_found":
                            self._error(404, "not_found", "Meal not found.")
                            return
                        if error is not None:
                            self._error(400, "validation", "Unsupported quantity unit.")
                            return
                    else:
                        computed = nutrient_amounts(amount_value)
                    log = make_log(
                        f"batch-log-{base_number + index}",
                        str(line.get("log_date") or self.state.today),
                        str(line.get("meal_slot") or "breakfast"),
                        name,
                        amount=amount,
                        unit=unit,
                        notes=line.get("notes"),
                    )
                    if item_type == "meal":
                        log["item"] = {
                            "type": "meal",
                            "id": item_id,
                            "name": name,
                        }
                    elif item_type == "product":
                        log["item"] = {
                            "type": "product",
                            "id": item_id,
                            "name": name,
                        }
                    else:
                        log["item"] = {
                            "type": item_type,
                            "id": item_id,
                            "name": name,
                        }
                    log["nutrients"] = computed
                    created.append(log)
                for log in created:
                    self.state.logs.append(log)
                self.state.next_batch_log_number = base_number + len(created)
                self.state.log_batch_post_commits += 1
                self._send(201, {"items": created})
            return
        if path == "/api/logs/ad-hoc":
            body = self._json_body()
            quantity = body.get("quantity") or {}
            with self.state.lock:
                self.state.log_post_attempts += 1
                self.state.ad_hoc_log_post_attempts += 1
                log = make_log(
                    "adhoc-log-" + uuid.uuid4().hex[:8],
                    str(body.get("log_date") or self.state.today),
                    str(body.get("meal_slot") or "breakfast"),
                    str(body.get("name") or "Native QA ad-hoc"),
                    amount=str(quantity.get("amount") or "100"),
                    unit=str(quantity.get("unit") or "g"),
                    notes=body.get("notes"),
                )
                log["item"] = {
                    "type": "ad_hoc",
                    "name": str(body.get("name") or "Native QA ad-hoc"),
                    "brand": body.get("brand"),
                }
                log["nutrients"] = [
                    {
                        "code": str(n.get("code") or "ENERGY_KCAL"),
                        "amount": str(n.get("amount") or "0"),
                        "unit": str(n.get("unit") or ""),
                    }
                    for n in (body.get("nutrients") or [])
                ] or log["nutrients"]
                self.state.logs.append(log)
                self._send(201, log)
            return
        if path == "/api/logs":
            body = self._json_body()
            with self.state.lock:
                self.state.log_post_attempts += 1
                self.state.log_create_post_attempts += 1
                item = body.get("item") or {}
                quantity = body.get("quantity") or {}
                amount = str(quantity.get("amount") or "100")
                unit = str(quantity.get("unit") or "g")
                item_type = str(item.get("type") or "product")
                item_id = str(item.get("id") or "qa-apple")
                log_date = str(body.get("log_date") or self.state.today)
                raw_slot = body.get("meal_slot")
                meal_slot = None if raw_slot is None else str(raw_slot)
                notes = body.get("notes")
                raw_key = body.get("idempotency_key")
                idempotency_key = (
                    raw_key if isinstance(raw_key, str) and raw_key else None
                )
                fingerprint = log_create_fingerprint(
                    log_date,
                    meal_slot,
                    body.get("device_timezone"),
                    item_type,
                    item_id,
                    amount,
                    unit,
                    notes,
                )
                if idempotency_key is not None:
                    replay = self.state.log_idempotency_keys.get(idempotency_key)
                    if replay is not None:
                        stored_fingerprint, stored_log_id = replay
                        if stored_fingerprint != fingerprint:
                            self._error(
                                409,
                                "conflict",
                                "idempotency_key was already used with a different request",
                            )
                            return
                        existing = next(
                            (
                                log
                                for log in self.state.logs
                                if log["id"] == stored_log_id
                            ),
                            None,
                        )
                        if existing is not None:
                            self._send(200, existing)
                            return
                        del self.state.log_idempotency_keys[idempotency_key]
                if self.state.log_post_mode == "fail_once" and self.state.log_fail_once_armed:
                    self.state.log_fail_once_armed = False
                    self._error(
                        503,
                        "temporarily_unavailable",
                        "Injected transient failure; retry the submission.",
                    )
                    return
                custom = next(
                    (food for food in self.state.custom_foods if food["id"] == item_id),
                    None,
                )
                name = str(
                    item.get("name")
                    or (custom or {}).get("name")
                    or ("Native QA Meal" if item_type == "meal" else "Native QA Apple")
                )
                try:
                    amount_value = float(amount)
                except (TypeError, ValueError):
                    self._error(400, "validation", "quantity amount must be a number.")
                    return
                if amount_value <= 0:
                    self._error(400, "validation", "quantity amount must be positive.")
                    return
                if item_type == "product":
                    computed = product_nutrients_for(self.state, item_id, amount, unit)
                    if computed is None:
                        self._error(400, "validation", "Unsupported quantity unit.")
                        return
                elif item_type == "meal":
                    error, computed = compute_meal_nutrients(self.state, item_id, amount, unit)
                    if error == "not_found":
                        self._error(404, "not_found", "Meal not found.")
                        return
                    if error is not None:
                        self._error(400, "validation", "Unsupported quantity unit.")
                        return
                else:
                    computed = nutrient_amounts(amount_value)
                log = make_log(
                    "new-log-" + uuid.uuid4().hex[:8],
                    log_date,
                    meal_slot,
                    name,
                    amount=amount,
                    unit=unit,
                    notes=notes,
                )
                log["item"] = {
                    "type": item_type,
                    "id": item_id,
                    "name": name,
                }
                brand = item.get("brand") or (custom or {}).get("brand")
                if brand is not None:
                    log["item"]["brand"] = brand
                log["nutrients"] = computed
                self.state.logs.append(log)
                if idempotency_key is not None:
                    self.state.log_idempotency_keys[idempotency_key] = (
                        fingerprint,
                        log["id"],
                    )
                self._send(201, log)
            return
        if path == "/api/meals":
            body = self._json_body()
            with self.state.lock:
                meal_id = "qa-meal-" + uuid.uuid4().hex[:8]
                meal = make_meal(self.state, meal_id, body)
                self.state.meal_create_count += 1
                self.state.meals.append(meal)
                self._send(201, decorate_meal(self.state, meal))
            return
        if path == "/api/foods/custom":
            body = self._json_body()
            with self.state.lock:
                self.state.last_custom_food_create = copy.deepcopy(body)
                product_id = "qa-custom-" + uuid.uuid4().hex[:8]
                product = make_custom_product(product_id, body)
                self.state.custom_food_create_count += 1
                self.state.custom_foods.append(product)
                self._send(201, {"id": product_id})
            return
        if path == "/api/auth/api-keys":
            body = self._json_body()
            with self.state.lock:
                key_id = "qa-api-key-" + uuid.uuid4().hex[:8]
                token = "qa_" + uuid.uuid4().hex
                record = {
                    "id": key_id,
                    "name": str(body.get("name") or "Native QA key"),
                    "token_hint": token[:10] + "…",
                    "scope": str(body.get("scope") or "read"),
                    "created_at": "2026-11-19T12:00:00Z",
                    "last_used_at": None,
                    "expires_at": None,
                }
                self.state.api_keys.append(record)
                self._send(201, {**record, "token": token})
            return
        self._error(404, "not_found", f"No fixture route for {path}.")

    def do_PUT(self) -> None:  # noqa: N802
        if self._reject_legacy_account_header():
            return
        path = urlparse(self.path).path
        if not self._require_auth():
            return
        if path == "/api/goal":
            body = self._json_body()
            with self.state.lock:
                self.state.goal.update(
                    {
                        "requested_date": body.get("local_date", self.state.today),
                        "effective_from": body.get("local_date", self.state.today),
                        "source": "saved",
                        "calorie_target": body.get(
                            "calorie_target", self.state.goal["calorie_target"]
                        ),
                        "protein_target_g": body.get(
                            "protein_target_g", self.state.goal["protein_target_g"]
                        ),
                        "carbs_target_g": body.get(
                            "carbs_target_g", self.state.goal["carbs_target_g"]
                        ),
                        "fat_target_g": body.get(
                            "fat_target_g", self.state.goal["fat_target_g"]
                        ),
                    }
                )
                effective = str(body.get("local_date") or self.state.today)
                self.state.goal["effective_from"] = effective
                self.state.goal_history = [
                    (when, version)
                    for when, version in self.state.goal_history
                    if when != effective
                ]
                self.state.goal_history.append(
                    (effective, copy.deepcopy(self.state.goal))
                )
                self._send(200, copy.deepcopy(self.state.goal))
            return
        if path == "/api/diary-preferences":
            body = self._json_body()
            with self.state.lock:
                slots = body.get("enabled_meal_slots")
                if isinstance(slots, list):
                    self.state.enabled_slots = [str(slot) for slot in slots]
                self._send(200, {"enabled_meal_slots": list(self.state.enabled_slots)})
            return
        if path.startswith("/api/meals/"):
            meal_id = path.rsplit("/", 1)[-1]
            body = self._json_body()
            with self.state.lock:
                existing = next(
                    (item for item in self.state.meals if item["id"] == meal_id),
                    None,
                )
                if existing is None:
                    self._error(404, "not_found", "Meal not found.")
                    return
                updated = make_meal(self.state, meal_id, body, existing=existing)
                self.state.meal_update_count += 1
                self.state.meals = [
                    updated if item["id"] == meal_id else item
                    for item in self.state.meals
                ]
                self._send(200, decorate_meal(self.state, updated))
            return
        if path.startswith("/api/foods/custom/"):
            product_id = path.rsplit("/", 1)[-1]
            body = self._json_body()
            with self.state.lock:
                for index, food in enumerate(self.state.custom_foods):
                    if food["id"] == product_id:
                        updated = make_custom_product(product_id, body)
                        self.state.custom_food_update_count += 1
                        self.state.custom_foods[index] = updated
                        self._send(200, {"id": product_id})
                        return
            self._error(404, "not_found", "Custom food not found.")
            return
        if path.startswith("/api/logs/"):
            log_id = path.rsplit("/", 1)[-1]
            body = self._json_body()
            with self.state.lock:
                self.state.log_put_attempts += 1
                if (
                    self.state.fail_log_put_once
                    and self.state.log_put_fail_once_armed
                ):
                    self.state.log_put_fail_once_armed = False
                    self._error(
                        503,
                        "temporarily_unavailable",
                        TRANSIENT_FAILURE_MESSAGE,
                    )
                    return
                log = next(
                    (item for item in self.state.logs if item["id"] == log_id),
                    None,
                )
                if log is None:
                    self._error(404, "not_found", "Log not found.")
                    return
                quantity = body.get("quantity") or log["quantity"]
                amount = str(quantity.get("amount") or "100")
                unit = str(quantity.get("unit") or log["quantity"].get("unit") or "g")
                try:
                    amount_value = float(amount)
                except (TypeError, ValueError):
                    self._error(400, "validation", "quantity amount must be a number.")
                    return
                if amount_value <= 0:
                    self._error(400, "validation", "quantity amount must be positive.")
                    return
                item = log.get("item") or {}
                item_type = str(item.get("type") or "product")
                item_id = str(item.get("id") or "qa-apple")
                new_nutrients = None
                if item_type == "product":
                    new_nutrients = product_nutrients_for(
                        self.state, item_id, amount, unit
                    )
                    if new_nutrients is None:
                        self._error(400, "validation", "Unsupported quantity unit.")
                        return
                elif item_type == "meal":
                    error, computed = compute_meal_nutrients(
                        self.state, item_id, amount, unit
                    )
                    if error == "not_found":
                        self._error(404, "not_found", "Meal not found.")
                        return
                    if error is not None:
                        self._error(400, "validation", "Unsupported quantity unit.")
                        return
                    new_nutrients = computed
                elif item_type == "ad_hoc":
                    old_unit = str((log.get("quantity") or {}).get("unit") or "g")
                    if unit != old_unit:
                        self._error(
                            400,
                            "validation",
                            "the unit of an ad-hoc food log cannot be changed.",
                        )
                        return
                    old_amount = float((log.get("quantity") or {}).get("amount") or "0")
                    if old_amount <= 0:
                        self._error(400, "validation", "quantity amount must be positive.")
                        return
                    scale = amount_value / old_amount
                    new_nutrients = [
                        {
                            "code": row.get("code"),
                            "amount": f"{float(row.get('amount') or '0') * scale:g}",
                            "unit": row.get("unit"),
                        }
                        for row in (log.get("nutrients") or [])
                    ]
                if new_nutrients is None:
                    new_nutrients = nutrient_amounts(amount_value)
                log["quantity"] = {"amount": amount, "unit": unit}
                log["nutrients"] = new_nutrients
                if "meal_slot" in body:
                    log["meal_slot"] = body["meal_slot"]
                if "notes" in body:
                    log["notes"] = body["notes"]
                self._send(200, log)
            return
        self._error(404, "not_found", f"No fixture route for {path}.")

    def do_DELETE(self) -> None:  # noqa: N802
        if self._reject_legacy_account_header():
            return
        path = urlparse(self.path).path
        if not self._require_auth():
            return
        if path.startswith("/api/auth/api-keys/"):
            key_id = path.rsplit("/", 1)[-1]
            with self.state.lock:
                before = len(self.state.api_keys)
                self.state.api_keys = [
                    item for item in self.state.api_keys if item["id"] != key_id
                ]
                removed = len(self.state.api_keys) != before
            if removed:
                self._send(204, None)
            else:
                self._error(404, "not_found", "API key not found.")
            return
        if path.startswith("/api/foods/custom/"):
            product_id = path.rsplit("/", 1)[-1]
            with self.state.lock:
                self.state.custom_food_delete_attempts += 1
                before = len(self.state.custom_foods)
                self.state.custom_foods = [
                    food for food in self.state.custom_foods if food["id"] != product_id
                ]
                removed = len(self.state.custom_foods) != before
                if removed:
                    self.state.custom_food_delete_count += 1
            if removed:
                self._send(204, None)
            else:
                self._error(404, "not_found", "Custom food not found.")
            return
        if path.startswith("/api/logs/"):
            log_id = path.rsplit("/", 1)[-1]
            with self.state.lock:
                self.state.log_delete_attempts += 1
                if self.state.log_delete_fail_once_armed:
                    self.state.log_delete_fail_once_armed = False
                    fail_once = True
                    removed = False
                else:
                    fail_once = False
                    before = len(self.state.logs)
                    self.state.logs = [
                        item for item in self.state.logs if item["id"] != log_id
                    ]
                    removed = len(self.state.logs) != before
                    if removed:
                        self.state.log_idempotency_keys = {
                            key: value
                            for key, value in self.state.log_idempotency_keys.items()
                            if value[1] != log_id
                        }
            if fail_once:
                self._error(
                    503,
                    "temporarily_unavailable",
                    TRANSIENT_FAILURE_MESSAGE,
                )
                return
            if removed:
                self._send(204, None)
            else:
                self._error(404, "not_found", "Log not found.")
            return
        if path.startswith("/api/meals/"):
            meal_id = path.rsplit("/", 1)[-1]
            with self.state.lock:
                self.state.meal_delete_attempts += 1
                before = len(self.state.meals)
                self.state.meals = [
                    item for item in self.state.meals if item["id"] != meal_id
                ]
                removed = len(self.state.meals) != before
                if removed:
                    self.state.meal_delete_count += 1
            if removed:
                self._send(204, None)
            else:
                self._error(404, "not_found", "Meal not found.")
            return
        self._error(404, "not_found", f"No fixture route for {path}.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=3932)
    args = parser.parse_args()
    if args.host != "127.0.0.1":
        raise SystemExit("NativeCompletionQAMockServer must bind 127.0.0.1 only.")
    server = ThreadingHTTPServer((args.host, args.port), Handler)
    server.state = FixtureState()  # type: ignore[attr-defined]
    print(
        f"NativeCompletionQAMockServer listening on http://{args.host}:{args.port}",
        flush=True,
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
