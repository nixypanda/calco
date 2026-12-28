"""Made-up MFP exports for the tests. Nothing here comes from a real diary."""

from __future__ import annotations

import csv
import io
import os
import subprocess
import sys
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

NUTRIENT_FILE = ["username", "email", "item_type", "date", "description", "value", "unit",
                 "calories", "fat_g", "carbs_g", "protein_g", "iron_pct_daily_value"]
MEAL_FILE = ["date", "food", "brand", "meal", "serving", "calories", "protein", "carbohydrates", "fat"]


def entry(day="2025-01-01", name="Oats", meal="Breakfast", value="0.5", unit="g", size="100.0", brand="Acme",
          kcal="190", protein="6.5", carbs="33", fat="3.5", iron="10"):
    return locals().copy()


def to_csv(title: str, fields: list[str], rows: list[list[str]]) -> str:
    buffer = io.StringIO()
    writer = csv.writer(buffer)
    writer.writerow([title] + [""] * (len(fields) - 1))
    writer.writerow(fields)
    writer.writerows(rows)
    return buffer.getvalue()


def nutrient_csv(entries, totals=True) -> str:
    rows = [["secret-user", "secret@example.com", "Foods", e["day"], e["name"], e["value"], e["unit"],
             e["kcal"], e["fat"], e["carbs"], e["protein"], e["iron"]] for e in entries]
    if totals:
        for day in sorted({e["day"] for e in entries}):
            sums = [str(sum(float(e[k] or 0) for e in entries if e["day"] == day)) for k in ("kcal", "fat", "carbs", "protein")]
            rows.append(["secret-user", "secret@example.com", "Daily Nutrition Totals", day, "", "", "", *sums, ""])
    return to_csv("secret-user data", NUTRIENT_FILE, rows)


def meal_csv(entries) -> str:
    return to_csv("Updated secret-user data", MEAL_FILE, [
        [e["day"], e["name"], e["brand"], e["meal"], f"{e['size']} {e['unit']}", e["kcal"],
         e["protein"] or "None", e["carbs"] or "None", e["fat"] or "None"] for e in entries])


def run_script(name: str, *args: object, env: dict[str, str] | None = None, started=None) -> subprocess.CompletedProcess[str]:
    clean = {k: v for k, v in os.environ.items() if not k.startswith("CALCO_")}
    command = [sys.executable, str(SCRIPTS / name), *map(str, args)]
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=clean | (env or {})) as process:
        if started:
            started(process)
        stdout, stderr = process.communicate()
    return subprocess.CompletedProcess(command, process.returncode, stdout, stderr)
