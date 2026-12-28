"""Read MFP's CSV exports, check they are sufficient, and join them."""

from __future__ import annotations

import csv
import io
import re
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from datetime import date
from decimal import Decimal
from pathlib import Path
from typing import Any

from common import MACROS, NUTRIENTS, Stop, clean, norm, number

TEXT_FIELDS = {
    "date": ("date",),
    "name": ("description", "food", "food_name"),
    "meal": ("meal",),
    "brand": ("brand",),
    "value": ("value", "quantity"),
    "unit": ("unit", "units"),
    "serving": ("serving", "serving_size"),
    "item_type": ("item_type",),
}
REQUIRED = {
    "date": "date of each food entry",
    "meal": "meal (breakfast, lunch, ...)",
    "name": "food name",
    "value": "amount (the 'value' column)",
    "unit": "unit (the 'unit' column)",
    "serving": "serving size (the 'serving' column, such as '100.0 g')",
    "ENERGY_KCAL": "calories",
    "PROTEIN_G": "protein",
    "CARBS_G": "carbohydrates",
    "FAT_G": "fat",
}
PROBLEMS_SHOWN = 12


@dataclass
class Export:
    path: Path
    fields: set[str]
    foods: list[dict[str, str]] = field(default_factory=list)
    totals: dict[str, dict[str, Decimal]] = field(default_factory=dict)


@dataclass
class Problem:
    date: str
    reason: str


class InsufficientExport(Stop):
    pass


def _column_map(header: list[str]) -> dict[str, int]:
    names = [re.sub(r"[^a-z0-9]+", "_", norm(cell)).strip("_") for cell in header]
    aliases = {**TEXT_FIELDS, **{code: spec[1] for code, spec in NUTRIENTS.items()}}
    found: dict[str, int] = {}
    for target, options in aliases.items():
        for option in options:
            if option in names:
                found[target] = names.index(option)
                break
    return found


def read_export(path: Path) -> Export:
    try:
        text = path.read_text(encoding="utf-8-sig")
    except (OSError, UnicodeDecodeError) as error:
        raise Stop(f"Cannot read {path.name} as a UTF-8 CSV: {error}") from None
    try:
        rows = list(csv.reader(io.StringIO(text, newline=""), strict=True))
    except csv.Error as error:
        raise Stop(f"{path.name} is not a valid CSV ({error}). It may be cut off; download it again.") from None

    # MFP puts a title line above the real header.
    for index, row in enumerate(rows[:10]):
        columns = _column_map(row)
        if "date" in columns and ("name" in columns or "ENERGY_KCAL" in columns):
            break
    else:
        raise InsufficientExport(
            f"{path.name} has no header with a date and a food or calorie column, so it is not a usable MFP food export."
        )
    if "name" not in columns:
        raise InsufficientExport(
            f"{path.name} has no food names, only totals. MFP's 'Export data' page gives meal totals; "
            "a data request to MFP support gives each food."
        )
    width = len(rows[index])
    result = Export(path, set(columns) - {"item_type"})
    for line, row in enumerate(rows[index + 1 :], start=index + 2):
        if not any(cell.strip() for cell in row):
            continue
        if len(row) != width:
            raise Stop(f"{path.name}, CSV row {line}: {len(row)} cells instead of {width}. The file looks damaged or cut off.")
        record = {target: row[position] for target, position in columns.items()}
        kind = norm(record.pop("item_type", "Foods"))
        if kind == "foods":
            result.foods.append(record)
        elif kind == "daily nutrition totals":
            totals = {code: _number_or_zero(record.get(code)) for code in MACROS}
            day = result.totals.setdefault(clean(record["date"]), dict.fromkeys(MACROS, Decimal(0)))
            for code in MACROS:
                day[code] += totals[code]
    if not result.foods:
        raise InsufficientExport(f"{path.name} contains no food entries.")
    return result


def _number_or_zero(value: str | None) -> Decimal:
    try:
        return number(value) or Decimal(0)
    except ValueError:
        return Decimal(0)


def request_message(missing: list[str]) -> str:
    wanted = "\n".join(f"- {item}" for item in missing)
    return (
        "Message you can send to MyFitnessPal support:\n\n"
        "  Hello, I requested a copy of my data, but the food diary export is incomplete.\n"
        "  Please send a CSV with one row per food entry, for my whole diary, that includes:\n"
        + "\n".join(f"  {line}" for line in wanted.splitlines())
        + "\n  Each entry should be in the file once, with the same entries in every file you send."
    )


def load_exports(paths: list[Path]) -> tuple[list[dict[str, str]], list[Problem], dict[str, dict[str, Decimal]], list[str]]:
    """Return joined food rows, row problems, daily totals and remarks."""
    exports = [read_export(path) for path in paths]
    remarks: list[str] = []
    covered = set().union(*(export.fields for export in exports))
    missing = [text for name, text in REQUIRED.items() if name not in covered]
    if missing:
        raise InsufficientExport(
            "These exports do not contain enough data. Missing: "
            + "; ".join(missing)
            + ".\nIf MFP sent you another CSV, run this again with all of them.\n\n"
            + request_message(missing)
        )

    needed = set(REQUIRED)
    complete = [export for export in exports if needed <= export.fields]
    if len(complete) > 1:
        raise Stop(
            "More than one of these files is complete by itself: "
            + ", ".join(export.path.name for export in complete)
            + ". Importing both could count entries twice. Give only the newest one."
        )
    base = complete[0] if complete else max(exports, key=lambda export: (len(needed & export.fields), len(export.fields)))
    joined = [dict(row) for row in base.foods]
    have = set(base.fields)
    problems: list[Problem] = []
    for other in exports:
        if other is base:
            continue
        adds = other.fields - have
        if not adds & needed:
            remarks.append(f"{other.path.name} adds nothing that is required, so it was not used.")
            continue
        joined, new_problems = _join(joined, have, other, adds)
        problems += new_problems
        have |= adds
    totals = next((export.totals for export in exports if export.totals), {})
    return joined, problems, totals, remarks


def _calories(row: dict[str, str]) -> Decimal | None:
    try:
        return number(row.get("ENERGY_KCAL"))
    except ValueError:
        return None


def _join(
    base: list[dict[str, str]], base_fields: set[str], other: Export, adds: set[str]
) -> tuple[list[dict[str, str]], list[Problem]]:
    if not {"date", "name", "ENERGY_KCAL"} <= base_fields & other.fields:
        raise InsufficientExport(
            f"{other.path.name} cannot be matched to the other file: both need date, food name and calories."
        )
    day_name = lambda row: (clean(row["date"]), norm(row["name"]))  # noqa: E731
    left: dict[Any, list[dict[str, str]]] = defaultdict(list)
    right: dict[Any, list[dict[str, str]]] = defaultdict(list)
    for row in base:
        left[day_name(row)].append(row)
    for row in other.foods:
        right[day_name(row)].append(row)

    shared = [code for code in MACROS[1:] if code in base_fields and code in other.fields]
    paired: dict[int, dict[str, str]] = {}
    problems: list[Problem] = []
    for key in {**left, **right}:
        day = key[0]
        rows_a, rows_b = left.get(key, []), right.get(key, [])
        while rows_a:
            cal = _calories(rows_a[0])
            within = lambda row, gap: (  # noqa: E731
                (c := _calories(row)) == cal or (c is not None and cal is not None and abs(c - cal) <= gap)  # noqa: B023
            )
            # MFP's files store the same calories with different precision.
            same = lambda row: within(row, Decimal("0.01"))  # noqa: E731, B023
            near = lambda row: within(row, 1)  # noqa: E731, B023
            # Equal calories first. If a file rounds to whole numbers, a lone pair within 1 kcal also counts.
            group_a, group_b = [r for r in rows_a if same(r)], [r for r in rows_b if same(r)]
            if not group_b:
                near_a, near_b = [r for r in rows_a if near(r)], [r for r in rows_b if near(r)]
                if len(near_a) == len(near_b) == 1:
                    group_a, group_b = near_a, near_b
            pairs = _pair(group_a, group_b, adds, shared)
            if isinstance(pairs, str):
                problems += [Problem(day, pairs)] * max(len(group_a), len(group_b))
            else:
                for one, two in pairs:
                    paired[id(one)] = {**one, **{name: two[name] for name in adds}}
            rows_a = [r for r in rows_a if not any(r is x for x in group_a)]
            rows_b = [r for r in rows_b if not any(r is x for x in group_b)]
        problems += [Problem(day, "entry is only in one of the files")] * len(rows_b)
    return [paired[id(row)] for row in base if id(row) in paired], problems


def _pair(
    group_a: list[dict[str, str]], group_b: list[dict[str, str]], adds: set[str], shared: list[str]
) -> list[tuple[dict[str, str], dict[str, str]]] | str:
    if not group_b:
        return "entry is only in one of the files"
    if len(group_a) != len(group_b):
        return "the files list this entry a different number of times"
    if len(group_a) == 1:
        return [(group_a[0], group_b[0])]
    interchangeable_b = len({tuple(clean(row[name]) for name in sorted(adds)) for row in group_b}) == 1
    interchangeable_a = len({tuple(sorted((k, clean(v)) for k, v in row.items())) for row in group_a}) == 1
    if interchangeable_a or interchangeable_b:
        return list(zip(group_a, group_b))
    if shared:
        signature = lambda row: tuple(str(_number_or_zero(row[code]).normalize()) for code in shared)  # noqa: E731
        a, b = Counter(map(signature, group_a)), Counter(map(signature, group_b))
        if a == b and max(a.values()) == 1:
            by_signature = {signature(row): row for row in group_b}
            return [(row, by_signature[signature(row)]) for row in group_a]
    return "same food and calories logged twice that day, and it is unclear which rows belong together"


def day_mismatches(rows: list[dict[str, Any]], totals: dict[str, dict[str, Decimal]]) -> list[Problem]:
    """Compare parsed food rows with MFP's own daily totals."""
    if not totals:
        return []
    sums: dict[str, dict[str, Decimal]] = defaultdict(lambda: dict.fromkeys(MACROS, Decimal(0)))
    for row in rows:
        for code in MACROS:
            sums[row["date"]][code] += row["nutrients"].get(code) or Decimal(0)
    problems = []
    for day in sorted({*sums, *totals}):
        if day not in totals:
            problems.append(Problem(day, "has food entries but no daily total"))
            continue
        for code, slack in zip(MACROS, (5, 1, 1, 1)):
            want, got = totals[day][code], sums[day][code] if day in sums else Decimal(0)
            if abs(want - got) > max(Decimal(slack), want / 50):
                name = REQUIRED[code]
                problems.append(Problem(day, f"entries add up to {got:.0f} {name}, but MFP's total is {want:.0f}"))
                break
    return problems


def valid_date(value: str) -> str | None:
    text = clean(value)
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", text):
        return None
    try:
        return date.fromisoformat(text).isoformat()
    except ValueError:
        return None


def describe(problems: list[Problem]) -> str:
    counts = Counter((problem.date or "no date", problem.reason) for problem in problems)
    lines = [f"  {day}: {reason}" + (f" ({n} rows)" if n > 1 else "") for (day, reason), n in sorted(counts.items())]
    if len(lines) > PROBLEMS_SHOWN:
        lines = [*lines[:PROBLEMS_SHOWN], f"  ... and {len(lines) - PROBLEMS_SHOWN} more"]
    return "\n".join(lines)
