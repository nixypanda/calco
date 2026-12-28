"""Check MFP exports, join them, group entries by food, and flag problems.

Writes nothing unless the exports are sufficient. Prints no account details.
"""

from __future__ import annotations

import argparse
import re
from collections import Counter, defaultdict
from decimal import Decimal
from pathlib import Path
from typing import Any

from common import (
    DECISION_COLUMNS, MACROS, MASS_UNITS, MEAL_SLOTS, NUTRIENTS, SERVING_CODES, VOLUME_UNITS,
    basis_size, clean, digest, norm, number, read_decisions, read_json, run_cli, text_of, work_dir,
    write_decisions, write_json, write_jsonl, write_text,
)
from export import InsufficientExport, Problem, day_mismatches, describe, load_exports, readable, request_message, valid_date


def parse_unit(raw: str) -> tuple[str, Decimal]:
    """Return the unit CalCo decisions use and the factor to reach it."""
    unit = norm(raw)
    bare = re.sub(r"\s*\(.*\)$|,.*$", "", unit).strip()
    for candidate in (unit, bare):
        if candidate in MASS_UNITS:
            return "g", MASS_UNITS[candidate]
        if candidate in VOLUME_UNITS:
            return "ml", VOLUME_UNITS[candidate]
    if unit in SERVING_CODES:
        return SERVING_CODES[unit], Decimal(1)
    return unit or "serving", Decimal(1)


def parse_serving(raw: str) -> tuple[Decimal, str]:
    """Split a serving such as '100.0 g', '1,000 g' or '1 1/2 cup' into its size and unit."""
    text = clean(raw)
    fraction = re.match(r"(?:(\d+) )?(\d+)/([1-9]\d*)(?=\s|$)", text)
    if fraction:
        whole, top, bottom = (Decimal(part or 0) for part in fraction.groups())
        return whole + top / bottom, text[fraction.end():].strip()
    plain = re.match(r"\d[\d,]*(?:\.\d+)?(?=\s|$)", text)
    size = number(plain.group(0)) if plain else None
    if size is None:
        raise ValueError("serving does not start with a number")
    return size, text[plain.end():].strip()


def parse_row(row: dict[str, str]) -> dict[str, Any]:
    """Turn one joined row into typed values. ValueError explains a bad row."""
    day = valid_date(row["date"])
    if day is None:
        raise ValueError("date is not YYYY-MM-DD")
    name, meal = clean(row["name"]), clean(row["meal"])
    if not name:
        raise ValueError("food name is blank")
    if not meal:
        raise ValueError("meal is blank")
    value = number(row["value"])
    if value is None:
        raise ValueError("amount is blank")
    # MFP splits the amount eaten: 'value' servings of the size in 'serving'.
    size, size_unit = parse_serving(row["serving"])
    unit, factor = parse_unit(row["unit"] or size_unit)
    if norm(row["unit"]) and norm(size_unit) and norm(row["unit"]) != norm(size_unit) and parse_unit(size_unit) != (unit, factor):
        raise ValueError("the unit and the serving name different units")
    nutrients: dict[str, Decimal | None] = {}
    for code, (_unit, _aliases, daily_value) in NUTRIENTS.items():
        if code not in row:
            continue
        amount = number(row[code])
        if amount is not None and daily_value is not None:
            amount = amount * daily_value / 100
        nutrients[code] = amount
    if nutrients.get("ENERGY_KCAL") is None:
        raise ValueError("calories are blank")
    return {
        "date": day, "meal": meal, "name": name, "brand": clean(row.get("brand")),
        "unit": unit, "amount": value * size * factor, "nutrients": nutrients,
    }


def add_fingerprints(rows: list[dict[str, Any]]) -> None:
    """Identify each entry by what MFP recorded, so any later decision keeps the same fingerprint."""
    seen: Counter[str] = Counter()
    order = sorted(rows, key=lambda r: (r["brand"], [str(v) for v in r["nutrients"].values()]))
    for row in order:
        source = [
            row["date"], norm(row["meal"]), norm(row["name"]), row["unit"],
            text_of(round(row["amount"], 3)), text_of(round(row["nutrients"]["ENERGY_KCAL"], 0)),
        ]
        base = digest(source)
        seen[base] += 1
        row["repeat"] = seen[base]
        row["fp"] = digest([*source, seen[base]])


def food_key(row: dict[str, Any]) -> str:
    identity = [norm(row["name"]), norm(row["brand"]), row["unit"]]
    slug = re.sub(r"[^a-z0-9]+", "-", identity[0]).strip("-")[:32].strip("-") or "food"
    return f"{slug}-{digest(identity, 6)}"


def macro_gap(nutrients: dict[str, Any]) -> bool:
    values = [nutrients.get(code) for code in MACROS]
    if any(value is None for value in values):
        return False
    kcal, protein, carbs, fat = (Decimal(v) for v in values)
    gap = abs(kcal - (4 * protein + 4 * carbs + 9 * fat))
    return gap > 20 and gap > max(kcal, Decimal(1)) / 4


def summarize(key: str, rows: list[dict[str, Any]]) -> dict[str, Any]:
    first = rows[0]
    size = basis_size(first["unit"])
    per_basis: dict[str, str] = {}
    flags: list[str] = []
    for code in NUTRIENTS:
        known = [r for r in rows if r["nutrients"].get(code) is not None and r["amount"] > 0]
        eaten = sum((r["amount"] for r in known), Decimal(0))
        if eaten:
            per_basis[code] = text_of(round(sum(r["nutrients"][code] for r in known) / eaten * size, 6))
        elif code in MACROS:
            flags.append(f"no {code} in any entry")
    if any(r["nutrients"].get(code) is None for r in rows for code in MACROS) and not flags:
        flags.append("some entries lack a macro")
    if macro_gap(per_basis):
        flags.append("calories do not fit the macros (alcohol, fibre or bad data)")
    kcal = [r["nutrients"]["ENERGY_KCAL"] / r["amount"] for r in rows if r["amount"] > 0]
    if kcal and max(kcal) > min(kcal) * Decimal("1.15") and (max(kcal) - min(kcal)) * size > 5:
        flags.append("calories per amount differ between entries")
    if first["unit"] == "g" and Decimal(per_basis.get("ENERGY_KCAL", 0)) > 910:
        flags.append("impossible calories per gram; the unit is probably not grams")
    if first["unit"] != "g":
        flags.append("no weight in grams")
    return {
        "key": key, "name": first["name"], "brand": first["brand"], "unit": first["unit"],
        "times_logged": len(rows), "days": len({r["date"] for r in rows}),
        "kcal_total": text_of(round(sum(r["nutrients"]["ENERGY_KCAL"] for r in rows), 1)),
        "typical_amount": text_of(round(sorted(r["amount"] for r in rows)[len(rows) // 2], 3)),
        "basis": f"{size} {first['unit']}", "per_basis": per_basis, "flags": flags,
    }


def report(foods: list[dict[str, Any]], rows: list[dict[str, Any]], notes: list[str], left_out: list[Problem]) -> str:
    total_kcal = sum(Decimal(f["kcal_total"]) for f in foods) or Decimal(1)
    days = {r["date"] for r in rows}
    lines = ["# MFP export check", "", f"- {len(rows)} entries, {len(foods)} foods, {len(days)} days ({min(days)} to {max(days)})"]
    lines += [f"- {note}" for note in notes]
    for count in (20, 50, 100):
        if count < len(foods):
            share = sum(f["times_logged"] for f in foods[:count]) / len(rows)
            lines.append(f"- The {count} most logged foods cover {share:.0%} of entries")
    lines += ["", "## Flags"]
    counts = Counter(flag for food in foods for flag in food["flags"])
    lines += [f"- {flag}: {n} foods" for flag, n in counts.most_common()] or ["- none"]
    unknown = Counter(r["meal"] for r in rows if norm(r["meal"]) not in MEAL_SLOTS)
    lines += [f"- meal '{meal}' needs a CalCo meal slot: {n} entries" for meal, n in unknown.items()]
    zero = [r for r in rows if r["amount"] <= 0]
    if zero:
        lines.append(f"- zero amount, cannot be logged: {len(zero)} entries")
    repeats = [r for r in rows if r["repeat"] > 1]
    if repeats:
        lines.append(f"- possible repeats (same food, amount and meal), kept unless the user drops them: {len(repeats)}")
        lines += [f"  - {r['fp']}: {r['date']} {r['meal']}, {r['name']}" for r in repeats[:20]]
    once = [f for f in foods if f["times_logged"] == 1]
    once_keys = {f["key"] for f in once}
    once_days = {r["date"] for r in rows if r["key"] in once_keys}
    once_kcal = sum(Decimal(f["kcal_total"]) for f in once)
    lines += [
        "", "## Foods logged once",
        f"- {len(once)} foods, {once_kcal / total_kcal:.1%} of all calories, on {len(once_days)} of {len(days)} days",
        f"- {sum('no weight in grams' in f['flags'] for f in once)} of them have no weight in grams",
    ]
    lines += [f"  - {f['key']}: {f['kcal_total']} kcal" for f in sorted(once, key=lambda f: -Decimal(f["kcal_total"]))[:10]]
    if left_out:
        lines += ["", "## Left out at the user's request", describe(left_out)]
    return "\n".join(lines) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exports", nargs="+", type=Path, help="every MFP CSV you received")
    parser.add_argument("--work", required=True, help="private folder for all working files")
    parser.add_argument("--leave-out-bad-rows", action="store_true", help="only after the user agrees to lose those entries")
    parser.add_argument("--accept-day-differences", action="store_true", help="only after the user accepts days that do not add up")
    args = parser.parse_args()

    # Checked before reading, but not created yet: insufficient input must leave nothing behind.
    work = work_dir(args.work) if Path(args.work).expanduser().is_dir() else None
    joined, problems, totals, notes = load_exports(args.exports)

    rows: list[dict[str, Any]] = []
    for raw in joined:
        try:
            rows.append(parse_row(raw))
        except ValueError as error:
            problems.append(Problem(clean(raw["date"]), str(error), readable(raw)))
    if problems and not args.leave_out_bad_rows:
        raise InsufficientExport(
            f"{len(problems)} food entries cannot be used. Nothing was written.\n{describe(problems)}\n\n"
            "Ask MFP for a corrected export, or, if the user agrees to lose these entries, "
            "run again with --leave-out-bad-rows.\n\n"
            + request_message(["every food entry, with date, meal, amount, unit, serving, calories and macros"])
        )
    if not rows:
        raise InsufficientExport("No usable food entries remain.")

    parsed_totals = {valid_date(day) or day: values for day, values in totals.items()}
    mismatches = day_mismatches(rows, parsed_totals, problems)
    unchecked = sorted({p.date for p in problems if p.nutrients["ENERGY_KCAL"] is None or p.date not in parsed_totals})
    if mismatches and not args.accept_day_differences:
        raise InsufficientExport(
            f"On {len(mismatches)} days the food entries do not add up to MFP's own daily totals, so entries are "
            f"probably missing. Nothing was written.\n{describe(mismatches)}\n\n"
            "Ask MFP for a complete export, or, if the user accepts these days as they are, "
            "run again with --accept-day-differences.\n\n"
            + request_message(["every food entry for: " + ", ".join(p.date for p in mismatches[:31])])
        )
    if not totals:
        notes.append("The export has no daily totals, so missing entries cannot be detected")
    elif mismatches:
        notes.append(f"{len(mismatches)} days do not add up to MFP's totals; the user accepted this")
    elif problems:
        notes.append("Together with the entries left out below, food entries add up to MFP's daily totals, apart from rounding"
                     + (" and the days named next" if unchecked else ""))
    else:
        notes.append("Food entries add up to MFP's daily totals, apart from rounding")
    if totals and unchecked:
        shown = ", ".join(day or "no date" for day in unchecked[:10]) + (" ..." if len(unchecked) > 10 else "")
        notes.append(f"{len(unchecked)} days could not be checked against MFP's calories, because of the entries left out: {shown}. "
                     "More entries may be missing there")

    add_fingerprints(rows)
    groups: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for row in rows:
        row["key"] = food_key(row)
        groups[row["key"]].append(row)
    foods = [summarize(key, members) for key, members in groups.items()]
    foods.sort(key=lambda f: (-f["times_logged"], f["key"]))

    work = work or work_dir(args.work, create=True)
    decisions = read_decisions(work / "decisions.csv")
    known = {row["key"] for row in decisions}
    added = [
        dict.fromkeys(DECISION_COLUMNS, "") | {
            "key": f["key"], "mfp_name": f["name"], "mfp_brand": f["brand"], "mfp_unit": f["unit"],
            "times_logged": str(f["times_logged"]), "basis": f["basis"],
            "mfp_kcal": f["per_basis"].get("ENERGY_KCAL", ""), "mfp_protein_g": f["per_basis"].get("PROTEIN_G", ""),
            "mfp_carbs_g": f["per_basis"].get("CARBS_G", ""), "mfp_fat_g": f["per_basis"].get("FAT_G", ""),
        }
        for f in foods if f["key"] not in known
    ]
    rows.sort(key=lambda r: (r["date"], r["meal"], r["name"], r["fp"]))
    write_jsonl(work / "entries.jsonl", [
        {**row, "amount": text_of(row["amount"]),
         "nutrients": {code: None if v is None else text_of(v) for code, v in row["nutrients"].items()}}
        for row in rows
    ])
    write_json(work / "foods.json", foods)
    write_decisions(work / "decisions.csv", decisions + added)
    settings = read_json(work / "settings.json", {"meals": {}, "dropped_entries": []})
    write_json(work / "settings.json", settings)
    text = report(foods, rows, notes, problems)
    write_text(work / "export-check.md", text)
    print(text)
    print(f"decisions.csv: {len(added)} foods added, {len(decisions)} kept as they were.\nWork folder: {work}")


if __name__ == "__main__":
    run_cli(main)
