from __future__ import annotations

import csv
import json
import os
import tempfile
import unittest
from decimal import Decimal
from pathlib import Path
from unittest import mock

from support import entry, meal_csv, nutrient_csv, run_script, to_csv

from api import Api
from apply import lock
from common import Stop, read_decisions, write_decisions
from prepare import parse_serving, parse_unit


class Case(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)
        self.work = self.dir / "work"

    def prepare(self, *texts: str, flags: tuple[str, ...] = ()):
        paths = []
        for index, text in enumerate(texts):
            paths.append(self.dir / f"export-{index}.csv")
            paths[-1].write_text(text, encoding="utf-8")
        return run_script("prepare.py", *paths, "--work", self.work, *flags)

    def entries(self) -> list[dict]:
        return [json.loads(line) for line in (self.work / "entries.jsonl").read_text().splitlines()]

    def decide(self, **changes: dict[str, str]) -> None:
        """Set columns for the foods whose MFP name matches; '*' covers the rest."""
        rows = read_decisions(self.work / "decisions.csv")
        for row in rows:
            row.update(changes.get(row["mfp_name"], changes.get("*", {})))
        write_decisions(self.work / "decisions.csv", rows)

    def logs(self) -> list[dict]:
        return [json.loads(line) for line in (self.work / "food_logs.jsonl").read_text().splitlines()]


class InputCheck(Case):
    def assert_stopped(self, result, *texts: str) -> None:
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        for text in texts:
            self.assertIn(text, result.stderr)
        self.assertFalse(self.work.exists(), "a refused export must leave nothing behind")

    def test_each_partial_export_is_refused_with_what_to_ask_for(self) -> None:
        self.assert_stopped(self.prepare(nutrient_csv([entry()])), "meal", "serving size", "MyFitnessPal support")
        self.assert_stopped(self.prepare(meal_csv([entry()])), "amount", "unit", "MyFitnessPal support")

    def test_together_they_work_in_either_order_without_account_details(self) -> None:
        rows = [entry(), entry(name="Milk", value="2", size="1.0", unit="cup", kcal="240", protein="16", carbs="24", fat="9")]
        first = self.prepare(meal_csv(rows), nutrient_csv(rows))
        self.assertEqual(first.returncode, 0, first.stderr)
        amounts = {row["name"]: (row["amount"], row["unit"], row["meal"]) for row in self.entries()}
        self.assertEqual(amounts, {"Oats": ("50", "g", "Breakfast"), "Milk": ("2", "cup", "Breakfast")})
        for path in self.work.iterdir():
            self.assertNotIn("secret", path.read_text())

    def test_rows_that_differ_between_files_stop_until_the_user_gives_them_up(self) -> None:
        rows = [entry(), entry(name="Milk")]
        self.assert_stopped(self.prepare(nutrient_csv(rows), meal_csv(rows[:1])), "2025-01-01", "only in one of the files")
        accepted = self.prepare(nutrient_csv(rows), meal_csv(rows[:1]), flags=("--leave-out-bad-rows",))
        self.assertEqual(accepted.returncode, 0, accepted.stderr)
        self.assertEqual([row["name"] for row in self.entries()], ["Oats"])
        self.assertIn("Left out at the user's request", accepted.stdout)

    def test_entries_missing_from_both_files_are_caught_by_daily_totals(self) -> None:
        rows = [entry(), entry(name="Milk")]
        lines = nutrient_csv(rows).splitlines(keepends=True)
        without_milk = "".join(line for line in lines if "Milk" not in line)
        self.assert_stopped(self.prepare(without_milk, meal_csv(rows[:1])), "do not add up", "2025-01-01")

    def test_a_bad_row_does_not_hide_other_missing_entries(self) -> None:
        rows = [entry(), entry(name="Bran", value=""), entry(name="Cake", kcal="500")]
        without_cake = "".join(line for line in nutrient_csv(rows).splitlines(keepends=True) if "Cake" not in line)
        self.assert_stopped(self.prepare(without_cake, meal_csv(rows[:2]), flags=("--leave-out-bad-rows",)), "do not add up")
        accepted = self.prepare(nutrient_csv(rows), meal_csv(rows), flags=("--leave-out-bad-rows",))
        self.assertEqual(accepted.returncode, 0, accepted.stderr)
        self.assertNotIn("could not be checked", accepted.stdout)

    def test_a_day_that_cannot_be_checked_is_named(self) -> None:
        rows = [entry(), entry(name="Bran", kcal="")]
        result = self.prepare(nutrient_csv(rows), meal_csv(rows), flags=("--leave-out-bad-rows",))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1 days could not be checked against MFP's calories, because of the entries left out: 2025-01-01", result.stdout)

    def test_one_entry_with_other_calories_in_each_file_is_not_counted_twice(self) -> None:
        rows = [entry(), entry(name="Bran", kcal="300")]
        result = self.prepare(nutrient_csv(rows), meal_csv([rows[0], entry(name="Bran", kcal="310")]), flags=("--leave-out-bad-rows",))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("could not be checked", result.stdout)

    def test_same_food_and_calories_twice_is_paired_only_when_unambiguous(self) -> None:
        by_macros = [entry(meal="Lunch", value="1", protein="1"), entry(meal="Dinner", value="2", protein="9")]
        self.assertEqual(self.prepare(nutrient_csv(by_macros), meal_csv(by_macros[::-1])).returncode, 0)
        self.assertEqual({(r["meal"], r["amount"]) for r in self.entries()}, {("Lunch", "100"), ("Dinner", "200")})
        self.work = self.dir / "other"
        unclear = [entry(meal="Lunch", value="1"), entry(meal="Dinner", value="2")]
        self.assert_stopped(self.prepare(nutrient_csv(unclear), meal_csv(unclear)), "unclear which rows belong together")

    def test_cut_off_or_unrelated_files_are_refused(self) -> None:
        whole = nutrient_csv([entry(), entry(name="Milk")], totals=False)
        self.assert_stopped(self.prepare(whole[:-30], meal_csv([entry()])), "damaged or cut off")
        self.assert_stopped(self.prepare("a,b\n1,2\n"), "not a usable MFP food export")

    def test_files_for_different_periods_are_joined(self) -> None:
        jan, feb = [entry("2025-01-01")], [entry("2025-02-01")]
        texts = [nutrient_csv(jan, totals=False), nutrient_csv(feb, totals=False), meal_csv(feb), meal_csv(jan)]
        self.assertEqual(self.prepare(*texts).returncode, 0)
        self.assertEqual({row["date"] for row in self.entries()}, {"2025-01-01", "2025-02-01"})
        self.work = self.dir / "overlap"
        self.assert_stopped(self.prepare(texts[0], nutrient_csv(jan + feb, totals=False), meal_csv(jan + feb)), "share 1 days")

    def test_an_unused_file_may_not_know_more_entries(self) -> None:
        rows = [entry(), entry(name="Milk")]
        titles = ["date", "food", "meal", "value", "unit", "serving", "calories", "protein", "carbs", "fat"]
        complete = to_csv("diary", titles, [[e["day"], e["name"], e["meal"], e["value"], e["unit"], f"{e['size']} {e['unit']}",
                                             e["kcal"], e["protein"], e["carbs"], e["fat"]] for e in rows[:1]])
        self.assert_stopped(self.prepare(complete, nutrient_csv(rows, totals=False)), "only in one of the files")

    def test_disagreeing_macros_units_and_unknown_rows_stop(self) -> None:
        self.assert_stopped(self.prepare(nutrient_csv([entry()]), meal_csv([entry(protein="60")])), "disagree on protein")
        cups = meal_csv([entry()]).replace("100.0 g", "1.0 cup")
        self.assert_stopped(self.prepare(nutrient_csv([entry()]), cups), "different units")
        quick = nutrient_csv([entry(), entry(name="Snack")], totals=False).replace("Foods,2025-01-01,Snack", "Quick Add,2025-01-01,Snack")
        self.assert_stopped(self.prepare(quick, meal_csv([entry()])), "unknown kind of row")

    def test_one_small_missing_entry_shows_in_the_daily_total(self) -> None:
        rows = [entry(kcal="2000"), entry(name="Tea", kcal="38", protein="0", carbs="0", fat="0")]
        without_tea = "".join(line for line in nutrient_csv(rows).splitlines(keepends=True) if "Tea" not in line)
        self.assert_stopped(self.prepare(without_tea, meal_csv(rows[:1])), "do not add up")

    def test_work_folder_inside_a_repository_is_refused(self) -> None:
        (self.dir / ".git").mkdir()
        result = self.prepare(nutrient_csv([entry()]), meal_csv([entry()]))
        self.assertEqual(result.returncode, 2)
        self.assertIn("inside a git repository", result.stderr)


class Fingerprints(Case):
    def test_repeats_stay_separate_and_file_order_does_not_matter(self) -> None:
        rows = [entry(kcal="190.501"), entry(kcal="190.501"), entry(day="2025-01-02", kcal="190.501")]
        self.prepare(nutrient_csv(rows), meal_csv(rows).replace("190.501", "190.5"))
        first = {row["fp"] for row in self.entries()}
        self.assertEqual(len(first), 3)
        self.work = self.dir / "again"
        self.prepare(meal_csv(rows[::-1]).replace("190.501", "190.5"), nutrient_csv(rows[::-1]))
        self.assertEqual({row["fp"] for row in self.entries()}, first)

    def test_a_new_run_keeps_decisions(self) -> None:
        self.prepare(nutrient_csv([entry()]), meal_csv([entry()]))
        self.decide(Oats={"action": "skip", "status": "approved", "note": "mine"})
        rows = [entry(), entry(name="Milk", day="2025-01-02")]
        self.prepare(nutrient_csv(rows), meal_csv(rows))
        saved = {row["mfp_name"]: row["note"] for row in read_decisions(self.work / "decisions.csv")}
        self.assertEqual(saved, {"Oats": "mine", "Milk": ""})


class Build(Case):
    def build(self, *args: str):
        return run_script("build.py", "--work", self.work, *args)

    def start(self, *rows: dict) -> None:
        result = self.prepare(nutrient_csv(list(rows)), meal_csv(list(rows)))
        self.assertEqual(result.returncode, 0, result.stderr)

    def assert_blocked(self, result, text: str) -> None:
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertIn(text, result.stderr)
        self.assertFalse((self.work / "food_logs.jsonl").exists())

    def test_undecided_or_unapproved_foods_stop_the_build(self) -> None:
        self.start(entry())
        self.assert_blocked(self.build(), "no decision yet")
        self.decide(Oats={"action": "adhoc", "status": "proposed"})
        self.assert_blocked(self.build(), "not approved")

    def test_custom_food_keeps_nutrients_whatever_the_estimated_weight(self) -> None:
        self.start(entry(name="Dal", value="2", size="1.0", unit="bowl", kcal="400", protein="20", carbs="50", fat="12", iron="50"))
        for grams in ("150", "310"):
            self.decide(Dal={"action": "custom", "status": "approved", "grams_per_unit": grams, "grams_source": "estimated"})
            self.assertEqual(self.build().returncode, 0)
            log = self.logs()[0]
            self.assertEqual(log["quantity"], {"amount": 2.0, "unit": "serving"})
            food = json.loads((self.work / "custom_foods.jsonl").read_text())["food"]
            self.assertEqual(food["servings"], [{"unit": "serving", "grams_per_unit": float(grams)}])
            per100 = {n["code"]: n["amount_per_100g"] for n in food["nutrients"]}
            self.assertAlmostEqual(per100["ENERGY_KCAL"] * float(grams) * 2 / 100, 400, places=3)
            self.assertAlmostEqual(per100["IRON_MG"] * float(grams) * 2 / 100, 9, places=3)

    def test_impossible_weight_is_refused_for_a_public_food(self) -> None:
        self.start(entry(name="Dal", value="1", size="1.0", unit="bowl", kcal="400"))
        self.decide(Dal={"action": "custom", "status": "approved", "grams_per_unit": "20", "grams_source": "estimated"})
        self.assert_blocked(self.build(), "impossible food")

    def test_blank_macro_needs_a_value_from_the_user(self) -> None:
        self.start(entry(fat=""))
        for action in ("adhoc", "custom"):
            self.decide(Oats={"action": action, "status": "approved", "fix_fat_g": ""})
            self.assert_blocked(self.build(), "fix_fat_g")
        self.decide(Oats={"fix_fat_g": "7"})
        self.assertEqual(self.build().returncode, 0)
        self.assertAlmostEqual(self.logs()[0]["expected"]["FAT_G"], 3.5)

    def test_unknown_meal_and_zero_amount(self) -> None:
        self.start(entry(meal="Supplements"), entry(name="Milk", value="0"))
        self.decide(**{"*": {"action": "adhoc", "status": "approved"}})
        self.assert_blocked(self.build(), "Supplements")
        result = self.build("--meal", "Supplements=snack")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([log["meal_slot"] for log in self.logs()], ["snack"])
        self.assertIn("1 entries left out: zero amount", result.stdout)

    def test_two_public_foods_with_one_name_must_be_joined_or_renamed(self) -> None:
        self.start(entry(), entry(value="1", size="1.0", unit="cup", kcal="304", protein="10.4", carbs="52.8", fat="5.6"))
        rows = read_decisions(self.work / "decisions.csv")
        for row in rows:
            row |= {"action": "custom", "status": "approved"}
            if row["mfp_unit"] == "cup":
                row |= {"grams_per_unit": "80", "grams_source": "known"}
        write_decisions(self.work / "decisions.csv", rows)
        self.assert_blocked(self.build(), "same name")
        grams, cup = sorted(rows, key=lambda row: row["mfp_unit"] == "cup")
        cup["same_as"] = grams["key"]
        write_decisions(self.work / "decisions.csv", rows)
        self.assertEqual(self.build().returncode, 0)
        self.assertEqual({log["ref"] for log in self.logs()}, {f"custom:{grams['key']}"})
        self.assertEqual({log["quantity"]["amount"] for log in self.logs()}, {50.0, 80.0})


class Pieces(unittest.TestCase):
    def test_units(self) -> None:
        for raw, expected in {
            "Gram(s)": ("g", 1), "kg(s)": ("g", 1000), "ounce": ("g", Decimal("28.349523125")), "mL": ("ml", 1),
            "cups": ("cup", 1), "cup cooked": ("cup cooked", 1), 'medium (7" long)': ('medium (7" long)', 1),
            "fl oz": ("fl oz", 1), "": ("serving", 1),
        }.items():
            with self.subTest(raw):
                self.assertEqual(parse_unit(raw), expected)

    def test_servings(self) -> None:
        for raw, expected in {"1,000.0 g": (1000, "g"), "1/2 cup": (Decimal("0.5"), "cup"), "1 1/2 cup": (Decimal("1.5"), "cup"),
                              '1.0 medium (7" long)': (1, 'medium (7" long)')}.items():
            with self.subTest(raw):
                self.assertEqual(parse_serving(raw), expected)
        with self.assertRaises(ValueError):
            parse_serving("a cup")

    def test_the_import_lock_holds_across_shells_with_their_own_temporary_folder(self) -> None:
        with tempfile.TemporaryDirectory() as home, tempfile.TemporaryDirectory() as other:
            server = {"CALCO_API_URL": "http://localhost:1", "CALCO_API_KEY": "key", "HOME": home}
            with mock.patch.dict(os.environ, server), lock(Api.from_env()):
                result = run_script("apply.py", "--work", other, env=server | {"TMPDIR": other})
        self.assertIn("Another import to this server is running", result.stdout + result.stderr)

    def test_an_unwritable_lock_folder_stops_with_a_message(self) -> None:
        with tempfile.TemporaryDirectory() as home:
            (Path(home) / ".cache").write_text("in the way")
            result = run_script("apply.py", "--work", home, env={
                "CALCO_API_URL": "http://localhost:1", "CALCO_API_KEY": "key", "HOME": home})
        self.assertEqual(result.returncode, 2)
        self.assertIn("STOPPED: Cannot write", result.stderr)

    def test_the_key_is_only_sent_over_https_or_to_this_machine(self) -> None:
        self.assertEqual(Api("https://Calco.example.com/api/", "k").server, "https://calco.example.com")
        self.assertEqual(Api("http://127.0.0.1:3001", "k").server, "http://127.0.0.1:3001")
        for url in ("http://calco.example.com", "calco.example.com", "https://u:p@calco.example.com", "http://localhost.evil.com", "http://[::1"):
            with self.subTest(url), self.assertRaises(Stop):
                Api(url, "k")
        with self.assertRaises(Stop) as raised:
            Api("https://calco.example.com", "secret\nkey")
        self.assertNotIn("secret", str(raised.exception))


if __name__ == "__main__":
    unittest.main()
