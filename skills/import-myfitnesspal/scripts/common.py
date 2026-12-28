"""Shared pieces of the MyFitnessPal import scripts. Standard library only."""

from __future__ import annotations

import csv
import hashlib
import io
import json
import os
import re
import sys
import tempfile
from decimal import Decimal, InvalidOperation
from pathlib import Path
from typing import Any, Callable, Iterable

MACROS = ("ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G")

# CalCo nutrient code -> (unit, MFP column aliases, daily value for "% daily value" columns)
NUTRIENTS: dict[str, tuple[str, tuple[str, ...], int | None]] = {
    "ENERGY_KCAL": ("kcal", ("calories",), None),
    "PROTEIN_G": ("g", ("protein_g", "protein"), None),
    "CARBS_G": ("g", ("carbs_g", "carbohydrates", "carbs"), None),
    "FAT_G": ("g", ("fat_g", "fat"), None),
    "FIBER_G": ("g", ("fiber_g", "fiber"), None),
    "SUGAR_G": ("g", ("sugar_g", "sugar"), None),
    "SATURATED_FAT_G": ("g", ("saturated_fat_g", "saturated_fat"), None),
    "TRANS_FAT_G": ("g", ("trans_fat_g", "trans_fat"), None),
    "MONOUNSATURATED_FAT_G": ("g", ("monounsaturated_fat_g", "monounsaturated_fat"), None),
    "POLYUNSATURATED_FAT_G": ("g", ("polyunsaturated_fat_g", "polyunsaturated_fat"), None),
    "CHOLESTEROL_MG": ("mg", ("cholesterol_mg",), None),
    "SODIUM_MG": ("mg", ("sodium_mg",), None),
    "CALCIUM_MG": ("mg", ("calcium_mg",), None),
    "POTASSIUM_MG": ("mg", ("potassium_mg",), None),
    "VITAMIN_D_UG": ("ug", ("vitamin_d_pct_daily_value",), 20),
    "IRON_MG": ("mg", ("iron_pct_daily_value",), 18),
    "VITAMIN_A_UG": ("ug", ("vitamin_a_pct_daily_value",), 900),
    "VITAMIN_C_MG": ("mg", ("vitamin_c_pct_daily_value",), 90),
}

MASS_UNITS = {
    **dict.fromkeys(("g", "gm", "gms", "gr", "gram", "grams", "gram(s)", "gramme", "grammes"), Decimal(1)),
    **dict.fromkeys(("kg", "kgs", "kg(s)", "kilogram", "kilograms", "kilogram(s)"), Decimal(1000)),
    **dict.fromkeys(("mg", "milligram", "milligrams"), Decimal("0.001")),
    **dict.fromkeys(("oz", "ounce", "ounces", "ounce(s)"), Decimal("28.349523125")),
    **dict.fromkeys(("lb", "lbs", "pound", "pounds", "lb(s)"), Decimal("453.59237")),
}
VOLUME_UNITS = {
    **dict.fromkeys(("ml", "milliliter", "milliliters", "millilitre", "millilitres", "ml(s)"), Decimal(1)),
    **dict.fromkeys(("l", "liter", "liters", "litre", "litres", "liter(s)"), Decimal(1000)),
}
# CalCo has a fixed unit list. Every other MFP unit is logged as "serving".
SERVING_CODES = {
    **dict.fromkeys(("cup", "cups", "cup(s)"), "cup"),
    **dict.fromkeys(("tbsp", "tbs", "tablespoon", "tablespoons", "tbsp(s)"), "tbsp"),
    **dict.fromkeys(("tsp", "teaspoon", "teaspoons", "tsp(s)"), "tsp"),
    **dict.fromkeys(("piece", "pieces", "piece(s)"), "piece"),
    **dict.fromkeys(("packet", "packets", "packet(s)"), "packet"),
    "ml": "ml",
}
MEAL_SLOTS = {"breakfast": "breakfast", "lunch": "lunch", "dinner": "dinner", "snack": "snack", "snacks": "snack"}
SLOT_CODES = ("breakfast", "lunch", "dinner", "snack", "late_night_snack")

NOTE_PREFIX = "mfp-import:"
NOTE_RE = re.compile(r"mfp-import:([0-9a-f]{16})\b")

DECISION_COLUMNS = [
    "key", "mfp_name", "mfp_brand", "mfp_unit", "times_logged", "basis",
    "mfp_kcal", "mfp_protein_g", "mfp_carbs_g", "mfp_fat_g",
    "action", "status", "catalog_id", "same_as", "food_name", "food_brand",
    "grams_per_unit", "grams_source",
    "fix_kcal", "fix_protein_g", "fix_carbs_g", "fix_fat_g", "note",
]
FIX_COLUMNS = dict(zip(MACROS, ("fix_kcal", "fix_protein_g", "fix_carbs_g", "fix_fat_g")))
ACTIONS = ("catalog", "custom", "adhoc", "skip")


class Stop(Exception):
    """The run cannot continue safely. The message is shown to the user."""


def run_cli(main: Callable[[], int | None]) -> None:
    try:
        sys.exit(main() or 0)
    except Stop as stop:
        print(f"STOPPED: {stop}", file=sys.stderr)
        sys.exit(2)


def clean(value: str | None) -> str:
    return " ".join((value or "").replace("\xa0", " ").split())


def norm(value: str | None) -> str:
    return clean(value).casefold()


def number(value: str | None) -> Decimal | None:
    """Parse a non-negative MFP number. Blank and textual blanks give None."""
    text = clean(value).rstrip("%").strip()
    if text.casefold() in ("", "none", "nan", "null", "n/a", "--"):
        return None
    if re.fullmatch(r"\d{1,3}(,\d{3})+(\.\d+)?", text):
        text = text.replace(",", "")
    try:
        parsed = Decimal(text)
    except InvalidOperation:
        raise ValueError(f"not a number: {text!r}") from None
    if not parsed.is_finite() or parsed < 0:
        raise ValueError(f"not a usable number: {text!r}")
    return parsed


def text_of(value: Decimal) -> str:
    text = format(value, "f")
    return (text.rstrip("0").rstrip(".") if "." in text else text) or "0"


def rounded(value: Decimal, places: int = 6) -> float:
    return float(round(value, places))


def digest(value: Any, length: int = 16) -> str:
    data = json.dumps(value, sort_keys=True, ensure_ascii=True, separators=(",", ":"))
    return hashlib.sha256(data.encode()).hexdigest()[:length]


def basis_size(unit: str) -> int:
    return 100 if unit in ("g", "ml") else 1


# --- files ---------------------------------------------------------------


def work_dir(raw: str, *, create: bool = False) -> Path:
    path = Path(raw).expanduser().resolve()
    for parent in (path, *path.parents):
        if (parent / ".git").exists():
            raise Stop(
                f"{path} is inside a git repository ({parent}). The work folder holds your "
                "food diary; choose one outside any repository, such as ~/mfp-import."
            )
    if create:
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
    elif not path.is_dir():
        raise Stop(f"Work folder {path} does not exist. Run prepare.py first.")
    return path


def write_text(path: Path, text: str) -> None:
    """Replace a file in one step, so an interrupted run never leaves half a file."""
    handle, temp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(handle, "w", encoding="utf-8", newline="") as stream:
            stream.write(text)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp, path)
    except BaseException:
        Path(temp).unlink(missing_ok=True)
        raise


def write_json(path: Path, value: Any) -> None:
    write_text(path, json.dumps(value, indent=1, ensure_ascii=False, sort_keys=True) + "\n")


def read_json(path: Path, default: Any = None) -> Any:
    if not path.exists():
        if default is None:
            raise Stop(f"{path.name} is missing from the work folder. Run the earlier step first.")
        return default
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except ValueError as error:
        raise Stop(f"{path} is damaged ({error}). Restore it before continuing.") from None


def write_jsonl(path: Path, rows: Iterable[Any]) -> None:
    write_text(path, "".join(json.dumps(row, ensure_ascii=False, sort_keys=True) + "\n" for row in rows))


def read_jsonl(path: Path) -> list[Any]:
    if not path.exists():
        raise Stop(f"{path.name} is missing from the work folder. Run the earlier step first.")
    # Not splitlines(): it also breaks on U+2028, which is legal inside a JSON string.
    return [json.loads(line) for line in path.read_text(encoding="utf-8").split("\n") if line.strip()]


def read_decisions(path: Path) -> list[dict[str, str]]:
    if not path.exists():
        return []
    with path.open(encoding="utf-8-sig", newline="") as handle:
        reader = csv.DictReader(handle)
        rows = [{k: (v or "").strip() for k, v in row.items() if k is not None} for row in reader]
        fields = reader.fieldnames or []
    missing = [column for column in DECISION_COLUMNS if column not in fields]
    if missing:
        raise Stop(f"decisions.csv has lost columns: {', '.join(missing)}. Restore them; do not rebuild the file.")
    keys = [row["key"] for row in rows]
    repeated = sorted({key for key in keys if keys.count(key) > 1})
    if repeated:
        raise Stop(f"decisions.csv lists some foods twice: {', '.join(repeated)}")
    return rows


def write_decisions(path: Path, rows: list[dict[str, str]]) -> None:
    extra = [column for column in (rows[0] if rows else {}) if column not in DECISION_COLUMNS]
    buffer = io.StringIO()
    writer = csv.DictWriter(buffer, fieldnames=DECISION_COLUMNS + extra, lineterminator="\n", restval="")
    writer.writeheader()
    writer.writerows(rows)
    write_text(path, buffer.getvalue())
