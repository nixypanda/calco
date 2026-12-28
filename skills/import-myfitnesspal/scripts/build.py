"""Turn approved decisions into custom_foods.jsonl and food_logs.jsonl, and compare them with MFP. Writes nothing to CalCo."""

from __future__ import annotations

import argparse
import hashlib
from collections import Counter, defaultdict
from decimal import Decimal
from pathlib import Path
from typing import Any
from uuid import UUID

from api import Api, per_100g
from common import (
    ACTIONS, FIX_COLUMNS, MACROS, MEAL_SLOTS, NOTE_PREFIX, NUTRIENTS, SERVING_CODES, SLOT_CODES, Stop,
    basis_size, clean, norm, number, read_decisions, read_json, read_jsonl, rounded, run_cli, work_dir,
    write_json, write_jsonl, write_text,
)

INPUTS = ("entries.jsonl", "foods.json", "decisions.csv", "settings.json")


def inputs_hash(work: Path) -> str:
    return hashlib.sha256(b"\0".join((work / name).read_bytes() for name in INPUTS)).hexdigest()


class Decision:
    def __init__(self, row: dict[str, str], food: dict[str, Any]) -> None:
        self.key, self.unit, self.food = row["key"], food["unit"], food
        self.action, self.approved = row["action"].casefold(), row["status"].casefold() == "approved"
        self.catalog_id, self.same_as = row["catalog_id"], row["same_as"]
        self.name = clean(row["food_name"]) or food["name"]
        self.brand = clean(row["food_brand"]) or None
        self.errors: list[str] = []
        self.grams = self._number(row, "grams_per_unit")
        self.grams_source = row["grams_source"].casefold()
        if self.unit == "g":
            if self.grams not in (None, Decimal(1)):
                self.errors.append("grams_per_unit must stay blank, because the unit is already grams")
            self.grams = Decimal(1)
        self.fixes = {code: self._number(row, column) for code, column in FIX_COLUMNS.items()}
        self._check()

    def _number(self, row: dict[str, str], column: str) -> Decimal | None:
        try:
            return number(row[column])
        except ValueError as error:
            self.errors.append(f"{column}: {error}")
            return None

    def _check(self) -> None:
        if self.action not in ACTIONS:
            self.errors.append("no decision yet" if not self.action else f"unknown action '{self.action}'")
            return
        if not self.approved:
            self.errors.append("not approved by the user yet")
        if self.action == "catalog":
            try:
                self.catalog_id = str(UUID(self.catalog_id))
            except ValueError:
                self.errors.append("catalog_id is not a CalCo food id")
        elif self.catalog_id:
            self.errors.append("catalog_id is set, but the action is not 'catalog'")
        if self.same_as and self.action != "custom":
            self.errors.append("same_as is only for the action 'custom'")
        if self.action in ("catalog", "custom") and self.unit != "g":
            if not self.grams:
                self.errors.append(f"grams_per_unit is needed: how many grams is 1 {self.unit}?")
            elif self.grams_source not in ("known", "estimated"):
                self.errors.append("grams_source must be 'known' or 'estimated'")

    def macro(self, code: str) -> Decimal | None:
        """Nutrient per one MFP unit, preferring the user's fix."""
        value = self.fixes.get(code)
        if value is None and code in self.food["per_basis"]:
            value = Decimal(self.food["per_basis"][code])
        return None if value is None else value / basis_size(self.unit)


def custom_food(decision: Decision) -> tuple[dict[str, Any] | None, list[str]]:
    errors, nutrients = [], []
    grams = decision.grams or Decimal(1)
    values: dict[str, Decimal] = {}
    for code in NUTRIENTS:
        per_unit = decision.macro(code)
        if per_unit is None:
            if code in MACROS:
                errors.append(f"MFP has no {code}; fill in {FIX_COLUMNS[code]} (0 only if it really is zero)")
            continue
        values[code] = per_unit / grams * 100
        nutrients.append({"code": code, "amount_per_100g": rounded(values[code]), "source": "MyFitnessPal"})
    if not errors:
        heavy = values["PROTEIN_G"] + values["CARBS_G"] + values["FAT_G"]
        if values["ENERGY_KCAL"] > 910 or heavy > 105:
            errors.append(
                f"impossible food: {values['ENERGY_KCAL']:.0f} kcal and {heavy:.0f} g of macros per 100 g. "
                "The weight is too low or the nutrients are wrong"
            )
    if errors:
        return None, errors
    servings = []
    if decision.unit != "g":
        servings = [{"unit": serving_code(decision.unit), "grams_per_unit": rounded(grams)}]
    return {
        "name": decision.name, "brand": decision.brand, "categories": [],
        "nutrients": nutrients, "servings": servings,
    }, []


def serving_code(unit: str) -> str:
    return SERVING_CODES.get(unit, "serving")


def adhoc_nutrients(decision: Decision, entry: dict[str, Any], amount: Decimal) -> tuple[list[dict[str, Any]], list[str]]:
    result, errors = [], []
    for code, (unit, _aliases, _daily) in NUTRIENTS.items():
        fix, own = decision.fixes.get(code), entry["nutrients"].get(code)
        if fix is not None:
            value = fix / basis_size(decision.unit) * amount
        elif own is not None:
            value = Decimal(own)
        elif code in MACROS:
            average = decision.macro(code)
            if average is None:
                errors.append(f"MFP has no {code}; fill in {FIX_COLUMNS[code]} (0 only if it really is zero)")
                continue
            value = average * amount
        else:
            continue
        result.append({"code": code, "amount": rounded(value), "unit": unit})
    return result, errors


def apply_settings(work: Path, args: argparse.Namespace, entries: list[dict[str, Any]]) -> dict[str, Any]:
    settings = read_json(work / "settings.json")
    for item in args.meal:
        meal, separator, slot = item.rpartition("=")
        if not separator or slot not in (*SLOT_CODES, "none"):
            raise Stop(f"--meal needs NAME=SLOT, where SLOT is one of: {', '.join(SLOT_CODES)}, none")
        settings["meals"][norm(meal)] = slot
    known = {entry["fp"] for entry in entries}
    for fp in args.drop_entry:
        if fp not in known:
            raise Stop(f"No entry has the fingerprint {fp}")
    settings["dropped_entries"] = sorted({*settings["dropped_entries"], *args.drop_entry} - set(args.keep_entry))
    write_json(work / "settings.json", settings)
    return settings


def comparison(logs: list[dict[str, Any]], entries: dict[str, dict[str, Any]], names: dict[str, str]) -> str:
    """Compare what CalCo will show with what MFP recorded, per entry first: daily sums can hide opposite errors."""
    by_food: dict[str, list[float]] = defaultdict(lambda: [0.0] * 8)
    by_day: dict[str, list[float]] = defaultdict(lambda: [0.0, 0.0])
    differing = 0
    for log in logs:
        entry = entries[log["fp"]]
        want = [float(entry["nutrients"].get(code) or 0) for code in MACROS]
        got = [log["expected"][code] for code in MACROS]
        for index in range(4):
            by_food[log["key"]][index] += want[index]
            by_food[log["key"]][index + 4] += abs(got[index] - want[index])
        by_day[log["log_date"]][0] += want[0]
        by_day[log["log_date"]][1] += got[0]
        differing += abs(got[0] - want[0]) > max(10, want[0] * 0.05)
    lines = ["## Difference from MFP", f"- {differing} of {len(logs)} logs differ by more than 5% (and 10 kcal)"]
    kcal_of = lambda sums: sums[4] + 4 * sums[5] + 4 * sums[6] + 9 * sums[7]  # noqa: E731
    worst = sorted(by_food.items(), key=lambda item: -kcal_of(item[1]))[:15]
    for key, sums in worst:
        if kcal_of(sums) < 1:
            continue
        lines.append(
            f"  - {names[key]} ({key}): off by {sums[4]:.0f} of {sums[0]:.0f} kcal, {sums[5]:.0f} of {sums[1]:.0f} g protein, "
            f"{sums[6]:.0f} of {sums[2]:.0f} g carbs, {sums[7]:.0f} of {sums[3]:.0f} g fat in total"
        )
    far = sorted((d for d, (want, got) in by_day.items() if abs(got - want) > max(25, want * 0.05)))
    lines.append(f"- {len(far)} of {len(by_day)} days differ by more than 5% (and 25 kcal)")
    lines += [f"  - {d}: MFP {by_day[d][0]:.0f}, CalCo {by_day[d][1]:.0f} kcal" for d in far[:15]]
    return "\n".join(lines)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", required=True)
    parser.add_argument("--meal", action="append", default=[], metavar="NAME=SLOT", help="where an unusual MFP meal goes")
    parser.add_argument("--drop-entry", action="append", default=[], metavar="FINGERPRINT", help="leave out one entry")
    parser.add_argument("--keep-entry", action="append", default=[], metavar="FINGERPRINT", help="undo --drop-entry")
    args = parser.parse_args()
    work = work_dir(args.work)
    for name in ("custom_foods.jsonl", "food_logs.jsonl", "build.json"):
        (work / name).unlink(missing_ok=True)

    entries = read_jsonl(work / "entries.jsonl")
    foods = {food["key"]: food for food in read_json(work / "foods.json")}
    settings = apply_settings(work, args, entries)
    rows = {row["key"]: row for row in read_decisions(work / "decisions.csv")}
    lost = [key for key in foods if key not in rows]
    if lost:
        raise Stop(f"decisions.csv has no row for {len(lost)} foods. Run prepare.py again to add them.")
    decisions = {key: Decision(rows[key], food) for key, food in foods.items()}

    errors: list[str] = [f"{key}: {error}" for key, d in decisions.items() for error in d.errors]
    for key, d in decisions.items():
        target = decisions.get(d.same_as)
        if d.same_as and (target is None or target.action != "custom" or target.same_as or target is d):
            errors.append(f"{key}: same_as points to a food that is not in this export; decide on this food by itself"
                          if d.same_as in rows and target is None else f"{key}: same_as must name another food whose action is 'custom' and that has no same_as")

    api: Api | None = None
    products: dict[str, dict[str, Any]] = {}
    for d in decisions.values():
        if d.action != "catalog" or d.errors or d.catalog_id in products:
            continue
        api = api or Api.from_env()
        product = api.find(f"/foods/{d.catalog_id}")
        if product is None:
            errors.append(f"{d.key}: catalog food {d.catalog_id} does not exist on this server")
        else:
            products[d.catalog_id] = product

    customs: dict[str, dict[str, Any]] = {}
    for key, d in decisions.items():
        if d.action == "custom" and not d.same_as and not d.errors:
            payload, problems = custom_food(d)
            errors += [f"{key}: {problem}" for problem in problems]
            if payload is not None:
                customs[key] = payload
    labels = Counter((norm(p["name"]), norm(p["brand"])) for p in customs.values())
    for key, payload in customs.items():
        if labels[norm(payload["name"]), norm(payload["brand"])] > 1:
            errors.append(f"{key}: another custom food has the same name; rename one, or join them with same_as")

    logs: list[dict[str, Any]] = []
    skipped: Counter[str] = Counter()
    for entry in entries:
        d, amount = decisions[entry["key"]], Decimal(entry["amount"])
        if entry["fp"] in settings["dropped_entries"]:
            skipped["dropped by the user"] += 1
            continue
        if d.action == "skip":
            skipped["food skipped"] += 1
            continue
        if amount <= 0:
            skipped["zero amount"] += 1
            continue
        slot = settings["meals"].get(norm(entry["meal"])) or MEAL_SLOTS.get(norm(entry["meal"]))
        if slot is None:
            errors.append(f"meal '{entry['meal']}' has no CalCo slot; run with --meal \"{entry['meal']}=SLOT\"")
            continue
        if d.errors:
            continue
        log: dict[str, Any] = {
            "fp": entry["fp"], "key": entry["key"], "log_date": entry["date"],
            "meal_slot": None if slot == "none" else slot, "notes": NOTE_PREFIX + entry["fp"],
        }
        in_grams = {"amount": rounded(amount * (d.grams or 1)), "unit": "g"}
        if d.action == "adhoc":
            nutrients, problems = adhoc_nutrients(d, entry, amount)
            if problems:
                errors += [f"{d.key}: {problem}" for problem in problems]
                continue
            unit = "g" if d.unit == "g" else serving_code(d.unit)
            log |= {"ref": "adhoc", "name": d.name, "brand": d.brand, "nutrients": nutrients,
                    "quantity": {"amount": rounded(amount), "unit": unit}}
            log["expected"] = {n["code"]: n["amount"] for n in nutrients if n["code"] in MACROS}
        else:
            if d.action == "catalog":
                if d.catalog_id not in products:
                    continue
                per100, log["ref"], log["quantity"] = per_100g(products[d.catalog_id]), f"catalog:{d.catalog_id}", in_grams
            else:
                owner = d.same_as or d.key
                if owner not in customs:
                    continue
                per100 = {n["code"]: n["amount_per_100g"] for n in customs[owner]["nutrients"]}
                log["ref"] = f"custom:{owner}"
                own_unit = not d.same_as and d.unit != "g"
                log["quantity"] = {"amount": rounded(amount), "unit": serving_code(d.unit)} if own_unit else in_grams
            log["expected"] = {code: per100.get(code, 0.0) * in_grams["amount"] / 100 for code in MACROS}
        if log["quantity"]["amount"] <= 0:
            skipped["amount too small to log"] += 1
            continue
        logs.append(log)

    if errors:
        unique = list(dict.fromkeys(errors))
        shown = "\n".join(f"  {error}" for error in unique[:40])
        more = f"\n  ... and {len(unique) - 40} more" if len(unique) > 40 else ""
        raise Stop(f"{len(unique)} things to settle before building. No output was written.\n{shown}{more}")
    if not logs:
        raise Stop("Every entry is skipped, so there is nothing to import.")

    used = {log["ref"].removeprefix("custom:") for log in logs if log["ref"].startswith("custom:")}
    customs = {key: payload for key, payload in customs.items() if key in used}
    names = {key: d.name for key, d in decisions.items()}
    kinds = Counter(log["ref"].split(":")[0] for log in logs)
    lines = [
        "# Build check", "",
        f"- {len(logs)} food logs: {kinds['catalog']} catalog, {kinds['custom']} custom, {kinds['adhoc']} ad-hoc",
        f"- {len(customs)} custom foods to create",
        *[f"- {n} entries left out: {reason}" for reason, n in skipped.items()],
        "", comparison(logs, {entry["fp"]: entry for entry in entries}, names),
        "", "## Custom foods, visible to every CalCo user",
    ]
    for key, payload in customs.items():
        estimated = " (weight is an estimate)" if decisions[key].grams_source == "estimated" else ""
        lines.append(f"- {payload['name']}" + (f" [{payload['brand']}]" if payload["brand"] else "") + estimated)
    text = "\n".join(lines) + "\n"

    write_jsonl(work / "custom_foods.jsonl", [{"key": key, "food": payload} for key, payload in customs.items()])
    write_jsonl(work / "food_logs.jsonl", logs)
    write_text(work / "build-check.md", text)
    write_json(work / "build.json", {
        "inputs": inputs_hash(work),
        "outputs": outputs_hash(work),
        "server": api.server if api else None,
    })
    print(text)


def outputs_hash(work: Path) -> str:
    return hashlib.sha256(
        (work / "custom_foods.jsonl").read_bytes() + b"\0" + (work / "food_logs.jsonl").read_bytes()
    ).hexdigest()


if __name__ == "__main__":
    run_cli(main)
