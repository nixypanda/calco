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
# Rows of these kinds are not food. Any other kind stops the run, because it may hold food.
NOT_FOOD = {"exercise", "measurement", "measurements", "water", "notes", "note"}


@dataclass
class Export:
    path: Path
    fields: set[str]
    foods: list[dict[str, str]] = field(default_factory=list)
    totals: dict[str, dict[str, Decimal]] = field(default_factory=dict)
    problems: list[Problem] = field(default_factory=list)

    @property
    def label(self) -> str:
        return self.path.name

    @property
    def days(self) -> set[str]:
        return {clean(row["date"]) for row in self.foods}


@dataclass
class Problem:
    date: str
    reason: str
    # What the unusable row says it holds, None where that is unclear. Lets the rest of its day still be checked.
    nutrients: dict[str, Decimal | None] = field(default_factory=lambda: dict.fromkeys(MACROS))


def readable(row: dict[str, str]) -> dict[str, Decimal | None]:
    found: dict[str, Decimal | None] = {}
    for code in MACROS:
        try:
            found[code] = number(row.get(code))
        except ValueError:
            found[code] = None
    return found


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
        elif kind not in NOT_FOOD:
            result.problems.append(Problem(clean(record["date"]), f"unknown kind of row: '{kind or 'blank'}'", readable(record)))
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


def _append_periods(exports: list[Export]) -> list[Export]:
    """Join files of the same kind that cover different days, such as one file per year."""
    needed = frozenset(REQUIRED)
    groups: dict[frozenset[str], list[Export]] = defaultdict(list)
    for export in exports:
        groups[frozenset(export.fields & needed)].append(export)
    merged = []
    for members in groups.values():
        members.sort(key=lambda export: min(export.days))
        whole = members[0]
        for other in members[1:]:
            overlap = sorted(whole.days & other.days)
            if overlap:
                raise Stop(
                    f"{whole.label} and {other.label} hold the same kind of data and share {len(overlap)} days, starting "
                    f"{overlap[0]}. Using both could count entries twice. Give only one of them if it covers everything; "
                    "otherwise ask MFP for one export of the whole diary."
                )
            whole = Export(
                Path(f"{whole.label} + {other.label}"), whole.fields | other.fields, whole.foods + other.foods,
                _merge_totals([whole, other]), whole.problems + other.problems,
            )
        merged.append(whole)
    return merged


def _merge_totals(exports: list[Export]) -> dict[str, dict[str, Decimal]]:
    totals: dict[str, dict[str, Decimal]] = {}
    for export in exports:
        for day, values in export.totals.items():
            if day in totals and any(abs(totals[day][code] - values[code]) > 1 for code in MACROS):
                raise InsufficientExport(f"The files give different daily totals for {day}. Ask MFP for a new export.")
            totals.setdefault(day, values)
    return totals


def load_exports(paths: list[Path]) -> tuple[list[dict[str, str]], list[Problem], dict[str, dict[str, Decimal]], list[str]]:
    """Return joined food rows, row problems, daily totals and remarks."""
    if len({path.resolve() for path in paths}) < len(paths):
        raise Stop("The same file was given twice.")
    exports = [read_export(path) for path in paths]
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
    exports = _append_periods(exports)
    # Decided by content, so the order of the files never changes the result.
    exports.sort(key=lambda e: (-len(needed & e.fields), -len(e.fields), sorted(e.fields)))
    base, others = exports[0], exports[1:]
    joined = [dict(row) for row in base.foods]
    have = set(base.fields)
    remarks: list[str] = []
    problems = [problem for export in exports for problem in export.problems]
    for other in others:
        adds = other.fields - have
        if adds & needed:
            joined, new_problems = _join(joined, have, other, adds)
            problems += new_problems
            have |= adds
        else:
            extra = _rows_not_in(joined, other)
            problems += extra
            if not extra:
                remarks.append(f"{other.label} holds nothing that the other files lack, so it was not used")
    return joined, problems, _merge_totals(exports), remarks


def _rows_not_in(base: list[dict[str, str]], other: Export) -> list[Problem]:
    """An unused file must not know about entries that the used ones lack."""
    kcal: dict[Any, list[Decimal | None]] = defaultdict(list)
    for row in base:
        kcal[clean(row["date"]), norm(row["name"])].append(_calories(row))
    problems = []
    for row in other.foods:
        known, want = kcal[clean(row["date"]), norm(row["name"])], _calories(row)
        match = next((k for k in known if want is None or (k is not None and abs(k - want) <= 1)), "none")
        if match == "none":
            problems.append(Problem(clean(row["date"]), "entry is only in one of the files", readable(row)))
        else:
            known.remove(match)
    return problems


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
        unmatched: list[Problem] = []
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
                found = [Problem(day, pairs, readable(row)) for row in max(group_a, group_b, key=len)]
                problems += found
                unmatched += [] if group_b else found
            else:
                for one, two in pairs:
                    differing = [code for code in shared if _disagree(one[code], two[code])]
                    if differing:
                        problems.append(Problem(day, f"the files disagree on {REQUIRED[differing[0]]} for the same entry",
                                                readable(one) | dict.fromkeys(differing)))
                        continue
                    paired[id(one)] = {**one, **{name: two.get(name, "") for name in adds}}
            rows_a = [r for r in rows_a if not any(r is x for x in group_a)]
            rows_b = [r for r in rows_b if not any(r is x for x in group_b)]
        for row in rows_b:
            problem = Problem(day, "entry is only in one of the files", readable(row))
            if unmatched:
                # Probably one entry with different calories in each file. Counting both would double it.
                unmatched.pop().nutrients = dict.fromkeys(MACROS)
                problem.nutrients = dict.fromkeys(MACROS, Decimal(0))
            problems.append(problem)
    return [paired[id(row)] for row in base if id(row) in paired], problems


def _disagree(one: str, two: str) -> bool:
    try:
        a, b = number(one), number(two)
    except ValueError:
        return True
    return a is not None and b is not None and abs(a - b) > 1


def _pair(
    group_a: list[dict[str, str]], group_b: list[dict[str, str]], adds: set[str], shared: list[str]
) -> list[tuple[dict[str, str], dict[str, str]]] | str:
    if not group_b:
        return "entry is only in one of the files"
    if len(group_a) != len(group_b):
        return "the files list this entry a different number of times"
    if len(group_a) == 1:
        return [(group_a[0], group_b[0])]
    interchangeable_b = len({tuple(clean(row.get(name)) for name in sorted(adds)) for row in group_b}) == 1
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


def day_mismatches(
    rows: list[dict[str, Any]], totals: dict[str, dict[str, Decimal]], unusable: list[Problem]
) -> list[Problem]:
    """Compare food rows, with the unusable ones as far as they are readable, with MFP's own daily totals."""
    if not totals:
        return []
    unclear = {(problem.date, code) for problem in unusable for code, value in problem.nutrients.items() if value is None}
    unusable_days = {problem.date for problem in unusable}
    rows = [*rows, *({"date": p.date, "nutrients": p.nutrients} for p in unusable if valid_date(p.date))]
    sums: dict[str, dict[str, Decimal]] = defaultdict(lambda: dict.fromkeys(MACROS, Decimal(0)))
    count = Counter(row["date"] for row in rows)
    for row in rows:
        for code in MACROS:
            sums[row["date"]][code] += row["nutrients"].get(code) or Decimal(0)
    problems = []
    for day in sorted({*sums, *totals}):
        if day not in totals:
            if day in unusable_days:
                continue
            problems.append(Problem(day, "has food entries but no daily total"))
            continue
        # Room only for whole-number rounding, so that even one small missing entry shows.
        slack = 1 + Decimal(count[day]) / 2
        for code in MACROS:
            if (day, code) in unclear:
                continue
            want, got = totals[day][code], sums[day][code] if day in sums else Decimal(0)
            if abs(want - got) > slack:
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
