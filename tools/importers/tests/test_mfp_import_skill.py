"""Runs the MyFitnessPal import skill against a real backend and a throwaway database."""

from __future__ import annotations

import json
import re
import secrets
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from harness import REPO_ROOT, Backend, FreshSQLiteDatabase, http_json, run_catalog_import

sys.path.insert(0, str(REPO_ROOT / "skills" / "import-myfitnesspal" / "tests"))

from support import entry, meal_csv, nutrient_csv, run_script  # noqa: E402

from common import read_decisions, write_decisions  # noqa: E402

DAYS = [f"2025-03-{day:02d}" for day in range(1, 21)]


class LossyProxy(ThreadingHTTPServer):
    """Forwards to the backend. Can drop a request before, or its answer after, the backend sees it."""

    def __init__(self, target: str) -> None:
        self.target = target
        self.drop: tuple[str, str, str] | None = None
        self.kill: tuple[int, str] | None = None
        self.client: subprocess.Popen[str] | None = None
        self.writes = 0
        super().__init__(("127.0.0.1", 0), _ProxyHandler)
        threading.Thread(target=self.serve_forever, daemon=True).start()

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.server_port}"


class _ProxyHandler(BaseHTTPRequestHandler):
    def _forward(self) -> None:
        proxy: LossyProxy = self.server  # type: ignore[assignment]
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)) or None
        when = None
        if proxy.drop and proxy.drop[0] == self.command and self.path.startswith(proxy.drop[1]):
            when, proxy.drop = proxy.drop[2], None
        killed = None
        if self.command != "GET":
            proxy.writes += 1
            if proxy.kill and proxy.kill[0] == proxy.writes and proxy.client:
                killed = proxy.kill[1]
        if killed == "before":
            proxy.client.kill()
        if "before" in (when, killed):
            self.close_connection = True
            return
        headers = {k: v for k, v in self.headers.items() if k.lower() in ("authorization", "content-type", "accept")}
        request = urllib.request.Request(proxy.target + self.path, data=body, headers=headers, method=self.command)
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                status, data = response.status, response.read()
        except urllib.error.HTTPError as error:
            status, data = error.code, error.read()
        if killed == "after":
            proxy.client.kill()
        if "after" in (when, killed):
            self.close_connection = True
            return
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = do_PUT = do_DELETE = _forward  # noqa: N815

    def log_message(self, *_args: object) -> None:
        pass


class MfpImportSkill(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.database = cls.enterClassContext(FreshSQLiteDatabase("mfp"))
        cls.backend = cls.enterClassContext(Backend(cls.database.url))
        with tempfile.TemporaryDirectory() as folder:
            run_catalog_import(cls.backend, Path(folder))
        cls.proxy = LossyProxy(f"http://127.0.0.1:{cls.backend.port}")
        cls.addClassCleanup(cls.proxy.server_close)
        cls.addClassCleanup(cls.proxy.shutdown)

    def setUp(self) -> None:
        """A new account per test, so tests see only their own logs."""
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.work = Path(folder.name) / "work"
        self.proxy.drop = self.proxy.kill = None
        name = f"user{secrets.token_hex(8)}"
        password = "calco-import-test"
        self.backend_call("POST", "/admin/users", self.backend.admin_cookie, {
            "username": name, "display_name": name, "initial_password": password})
        _status, _body, self.cookie = http_json(
            "POST", f"{self.backend.api_url}/auth/login", payload={"username": name, "password": password})
        self.env = {"CALCO_API_URL": self.proxy.url, "CALCO_API_KEY": self.new_key("read_write"), "HOME": folder.name}

    def backend_call(self, method: str, path: str, cookie: str | None = None, payload: object = None):
        status, body, _session = http_json(method, self.backend.api_url + path, cookie=cookie or self.cookie, payload=payload)
        self.assertLess(status, 300, body)
        return body

    def new_key(self, scope: str) -> str:
        return self.backend_call("POST", "/auth/api-keys", None, {"name": f"test {scope}", "scope": scope})["token"]

    def prepare(self, brand: str) -> None:
        """Rice (grams, catalog), Dal (bowls, custom) and one Cake (once, ad-hoc). Brand keeps tests apart: custom foods are shared."""
        rows = []
        for day in DAYS:
            rows += [
                entry(day, "Rice", "Lunch", "1.5", "g", "100.0", brand, "195", "4", "42", "0.5"),
                entry(day, "Dal", "Dinner", "2", "bowl", "1.0", brand, "400", "20", "50", "12"),
            ]
        rows.append(entry(DAYS[0], "Dal", "Dinner", "2", "bowl", "1.0", brand, "400", "20", "50", "12"))
        rows.append(entry(DAYS[1], "Cake", "Snacks", "1", "slice", "1.0", brand, "300", "4", "40", "14"))
        paths = [self.work.parent / "a.csv", self.work.parent / "b.csv"]
        paths[0].write_text(nutrient_csv(rows))
        paths[1].write_text(meal_csv(rows))
        self.script("prepare.py", *paths)
        rice = self.backend_call("GET", "/foods/search?q=rice")["items"][0]["id"]
        self.decide("Rice", action="catalog", catalog_id=rice)
        self.decide("Dal", action="custom", grams_per_unit="200", grams_source="estimated")
        self.decide("Cake", action="adhoc")
        self.script("build.py")

    def decide(self, name: str, **changes: str) -> None:
        rows = read_decisions(self.work / "decisions.csv")
        for row in rows:
            if row["mfp_name"] == name:
                row |= {"status": "approved", **changes}
        write_decisions(self.work / "decisions.csv", rows)

    def script(self, name: str, *args: object, ok: bool = True) -> str:
        result = run_script(name, *args, "--work", self.work, env=self.env, started=self.watch)
        self.assertEqual(result.returncode == 0, ok, result.stdout + result.stderr)
        self.assertNotIn(self.env["CALCO_API_KEY"], result.stdout + result.stderr)
        return result.stdout + result.stderr

    def watch(self, process: subprocess.Popen[str]) -> None:
        self.proxy.client, self.proxy.writes = process, 0

    def commit(self, *args: str, ok: bool = True) -> str:
        code = re.search(r"--commit (\w+)", self.script("apply.py", *args))
        self.assertIsNotNone(code)
        return self.script("apply.py", *args, "--commit", code.group(1), ok=ok)

    def trial(self) -> str:
        return self.commit("--from", DAYS[0], "--to", DAYS[6])

    def logs(self) -> list[dict]:
        return [log for day in DAYS for log in self.backend_call("GET", f"/logs?log_date={day}")["items"]]

    def assert_complete(self) -> None:
        logs = self.logs()
        self.assertEqual(Counter(log["item"]["name"] for log in logs)["Dal"], 21)
        self.assertEqual(len(logs), 42)
        self.assertEqual(len({log["notes"] for log in logs}), 42)

    def customs(self, brand: str) -> list[dict]:
        return [f for f in self.backend_call("GET", "/foods/custom")["items"] if f["brand"] == brand]

    def test_trial_then_rest_then_rerun(self) -> None:
        self.prepare("first")
        self.decide("Dal", food_brand="first")
        self.script("build.py")
        self.assertIn("trial", self.commit(ok=False))
        self.assertEqual(self.logs(), [])
        self.trial()
        self.assertEqual({log["log_date"] for log in self.logs()}, set(DAYS[:7]))
        self.commit()
        self.assert_complete()
        self.assertEqual(len(self.customs("first")), 1)
        dal = next(log for log in self.logs() if log["item"]["name"] == "Dal")
        self.assertEqual((dal["quantity"], dal["meal_slot"]), ({"amount": "2", "unit": "serving"}, "dinner"))
        self.assertAlmostEqual(float(next(n["amount"] for n in dal["nutrients"] if n["code"] == "ENERGY_KCAL")), 400, places=2)
        self.assertIn("Nothing to send", self.script("apply.py"))

        # The local record is lost: the server's fingerprints still prevent copies.
        (self.work / "import-state.json").unlink()
        self.assertIn("Nothing to send", self.script("apply.py"))
        self.assert_complete()

    def test_lost_answers_and_lost_requests_never_duplicate(self) -> None:
        self.prepare("lossy")
        self.decide("Dal", food_brand="lossy")
        self.script("build.py")
        window = ("--from", DAYS[0], "--to", DAYS[6])
        self.proxy.drop = ("POST", "/api/foods/custom", "after")
        self.commit(*window, ok=False)
        question = self.script("apply.py", *window, ok=False)
        self.assertIn("--reuse-food", question)
        choice = ("--reuse-food", re.search(r"--reuse-food (\S+=\S+),", question).group(1))
        self.proxy.drop = ("POST", "/api/logs/batch", "after")
        self.assertIn("arrived", self.commit(*window, *choice, ok=False))
        self.proxy.drop = ("POST", "/api/logs/ad-hoc", "after")
        self.commit(*window, ok=False)
        self.proxy.drop = ("POST", "/api/logs/batch", "before")
        self.commit(ok=False)
        self.commit()
        self.assert_complete()
        self.assertEqual(len(self.customs("lossy")), 1)

    def test_changed_decision_replaces_logs_but_not_the_users_own_edits(self) -> None:
        self.prepare("changed")
        self.decide("Dal", food_brand="changed")
        self.script("build.py")
        self.trial()
        dals = [log for log in self.logs() if log["item"]["name"] == "Dal"]
        self.backend_call("PUT", f"/logs/{dals[0]['id']}", None, {"quantity": {"amount": 5, "unit": "serving"}})
        self.backend_call("DELETE", f"/logs/{dals[1]['id']}")
        self.decide("Dal", fix_kcal="250")
        self.decide("Cake", action="skip")
        self.script("build.py")
        window = ("--from", DAYS[0], "--to", DAYS[6])
        self.proxy.drop = ("DELETE", "/api/logs", "after")
        self.commit(*window, ok=False)
        self.commit(*window)
        after = [log for log in self.logs() if log["item"]["name"] == "Dal"]
        kcal = Counter(round(float(n["amount"])) for log in after for n in log["nutrients"] if n["code"] == "ENERGY_KCAL")
        self.assertEqual(kcal, {500: 6, 1000: 1})
        self.assertNotIn("Cake", {log["item"]["name"] for log in self.logs()})
        self.assertEqual(len(self.customs("changed")), 1)
        self.assertIn("Nothing to send", self.script("apply.py", *window))

    def test_days_with_other_logs_are_skipped_and_undo_keeps_them(self) -> None:
        self.prepare("mixed")
        self.decide("Dal", food_brand="mixed")
        self.script("build.py")
        rice = self.backend_call("GET", "/foods/search?q=rice")["items"][0]["id"]
        mine = self.backend_call("POST", "/logs", None, {
            "log_date": DAYS[2], "item": {"type": "product", "id": rice}, "quantity": {"amount": 10, "unit": "g"},
            "notes": "mfp_import_fingerprint=old"})
        self.assertIn("already has other logs: 2 logs on 1 days", self.trial())
        self.assertEqual([log["id"] for log in self.logs() if log["log_date"] == DAYS[2]], [mine["id"]])
        self.commit("--undo")
        self.assertEqual([log["id"] for log in self.logs()], [mine["id"]])
        self.assertEqual(self.customs("mixed"), [])

    def test_wrong_code_wrong_scope_and_changed_key_write_nothing(self) -> None:
        self.prepare("guard")
        window = ("--from", DAYS[0], "--to", DAYS[6])
        code = re.search(r"--commit (\w+)", self.script("apply.py", *window)).group(1)
        self.script("apply.py", "--from", DAYS[0], "--to", DAYS[5], "--commit", code, ok=False)
        good, self.env["CALCO_API_KEY"] = self.env["CALCO_API_KEY"], self.new_key("read")
        self.assertIn("read_write", self.commit(*window, ok=False))
        self.env["CALCO_API_KEY"] = good
        self.assertIn("--new-key", self.script("apply.py", *window, ok=False))
        self.assertEqual(self.logs(), [])
        self.assertNotIn(good, json.dumps([p.read_text() for p in self.work.iterdir()]))

    def small_import(self, brand: str, rows: list[dict], action: str = "adhoc") -> None:
        """Prepare, decide and build a few entries in the current work folder."""
        paths = [self.work.parent / "a.csv", self.work.parent / "b.csv"]
        paths[0].write_text(nutrient_csv(rows))
        paths[1].write_text(meal_csv(rows))
        self.script("prepare.py", *paths)
        for name in {row["name"] for row in rows}:
            self.decide(name, action=action, food_brand=brand)
        self.script("build.py")

    def summary(self) -> list[tuple]:
        return sorted((log["log_date"], log["item"]["name"], next(n["amount"] for n in log["nutrients"] if n["code"] == "ENERGY_KCAL"))
                      for log in self.logs())

    def test_killed_at_any_write_loses_and_doubles_nothing(self) -> None:
        rows = [entry(day, name, kcal="190") for day in DAYS[:2] for name in ("Oats", "Bran")]
        imported = sorted((row["day"], row["name"], "190") for row in rows)
        changed = sorted((day, name, "210" if name == "Oats" else kcal) for day, name, kcal in imported)

        def sweep(args: tuple[str, ...], reset, expected: list[tuple]) -> None:
            for moment in ("before", "after"):
                for number in range(1, 30):
                    reset()
                    code = re.search(r"--commit (\w+)", self.script("apply.py", *args)).group(1)
                    self.proxy.kill = (number, moment)
                    result = run_script("apply.py", *args, "--commit", code, "--work", self.work, env=self.env, started=self.watch)
                    self.proxy.kill = None
                    if result.returncode == 0:
                        break
                    output = self.script("apply.py", *args)
                    if "--reuse-food" in output:
                        self.fail("adoption of foods is covered by the lost-answer test")
                    if "--commit" in output:
                        self.commit(*args)
                    with self.subTest(args=args, moment=moment, write=number):
                        self.assertEqual(self.summary(), expected)
                else:
                    self.fail("the sweep never reached the last write")

        def clear() -> None:
            if (self.work / "import-state.json").exists() and "--commit" in self.script("apply.py", "--undo"):
                self.commit("--undo")

        self.small_import("sweep", rows)
        self.decide("Bran", action="catalog", catalog_id=self.own_food("sweep"))
        self.script("build.py")
        sweep((), clear, imported)

        def back_to_first() -> None:
            clear()
            self.decide("Oats", fix_kcal="")
            self.script("build.py")
            self.commit()
            self.decide("Oats", fix_kcal="420")
            self.script("build.py")

        sweep((), back_to_first, changed)
        sweep(("--undo",), back_to_first, [])

    def own_food(self, brand: str, kcal: str = "380") -> str:
        nutrients = [{"code": code, "amount_per_100g": value} for code, value in
                     (("ENERGY_KCAL", kcal), ("PROTEIN_G", "13"), ("CARBS_G", "66"), ("FAT_G", "7"))]
        return self.backend_call("POST", "/foods/custom", None, {
            "name": "Bran", "brand": brand, "nutrients": nutrients, "servings": []})["id"]

    def test_an_export_that_changed_an_entry_does_not_add_a_second_copy(self) -> None:
        for change in ({"kcal": "191"}, {"meal": "Lunch"}, {"value": "0.6"}):
            with self.subTest(change):
                self.small_import("newer", [entry(DAYS[0])])
                self.commit()
                self.small_import("newer", [entry(DAYS[0], **change), entry(DAYS[1])])
                output = self.script("apply.py")
                self.assertIn("earlier export", output)
                self.assertIn("Nothing to send", output)
                first = self.logs()[0]["id"]
                self.commit("--remove-earlier", DAYS[0])
                self.assertEqual([log["log_date"] for log in self.logs()], DAYS[:2])
                self.assertNotEqual(self.logs()[0]["id"], first)
                self.commit("--undo")
                self.assertEqual(self.logs(), [])

    def test_add_anyway_never_adds_a_second_copy_of_a_changed_entry(self) -> None:
        self.small_import("anyway", [entry(DAYS[0])])
        self.commit()
        self.backend_call("POST", "/logs", None, {
            "log_date": DAYS[1], "item": {"type": "product", "id": self.own_food("anyway")}, "quantity": {"amount": 10, "unit": "g"}})
        self.small_import("anyway", [entry(DAYS[0], kcal="191"), entry(DAYS[1], "Rye")])
        self.assertIn("1 new entries held back", self.commit("--add-anyway", "all"))
        self.assertEqual([(day, name) for day, name, _kcal in self.summary()], [(DAYS[0], "Oats"), (DAYS[1], "Bran"), (DAYS[1], "Rye")])
        self.assertIn("Nothing to send", self.script("apply.py", "--add-anyway", DAYS[0]))
        self.commit("--remove-earlier", DAYS[0])
        self.assertEqual(self.summary()[0], (DAYS[0], "Oats", "191"))
        self.assertEqual(len(self.logs()), 3)

    def test_a_reused_food_can_be_corrected_with_a_separate_food(self) -> None:
        self.small_import("reused", [entry(DAYS[0])], action="custom")
        self.proxy.drop = ("POST", "/api/foods/custom", "after")
        self.commit(ok=False)
        first = self.customs("reused")[0]["id"]
        self.commit("--reuse-food", self.reuse_choice(self.script("apply.py", ok=False)))
        self.decide("Oats", fix_kcal="420", food_name="Better oats")
        self.script("build.py")
        self.assertIn("--create-food", self.script("apply.py", ok=False))
        self.commit("--create-food", self.food_key())
        self.assertEqual(self.summary(), [(DAYS[0], "Better oats", "210")])
        self.assertIn(first, {food["id"] for food in self.customs("reused")})
        self.assertIn("Nothing to send", self.script("apply.py"))

    def test_repeating_create_food_after_a_lost_answer_finds_the_first_food(self) -> None:
        self.small_import("repeat", [entry(DAYS[0])], action="custom")
        create = ("--create-food", self.food_key())
        self.proxy.drop = ("POST", "/api/foods/custom", "before")
        self.commit(*create, ok=False)
        self.proxy.drop = ("POST", "/api/foods/custom", "after")
        self.commit(*create, ok=False)
        self.commit("--reuse-food", self.reuse_choice(self.script("apply.py", *create, ok=False)))
        self.assertEqual(len(self.customs("repeat")), 1)
        self.assertEqual(len(self.logs()), 1)

    def test_undo_reports_a_food_whose_creation_got_no_answer(self) -> None:
        self.small_import("orphan", [entry(DAYS[0])])
        self.commit()
        self.small_import("orphan", [entry(DAYS[0]), entry(DAYS[1], "Bran")])
        self.decide("Bran", action="custom")
        self.script("build.py")
        self.proxy.drop = ("POST", "/api/foods/custom", "after")
        self.commit(ok=False)
        self.assertIn("whole import", self.script("apply.py", "--undo", "--from", DAYS[1], ok=False))
        self.assertRegex(self.commit("--undo"), "left behind.*Bran")
        self.assertEqual(self.logs(), [])
        self.assertRegex(self.script("apply.py", "--undo"), "left behind.*Bran")
        self.backend_call("DELETE", f"/foods/custom/{self.customs('orphan')[0]['id']}")
        self.assertNotIn("left behind", self.script("apply.py", "--undo"))

    def add_own_log(self, day: str, brand: str) -> None:
        self.backend_call("POST", "/logs", None, {
            "log_date": day, "item": {"type": "product", "id": self.own_food(brand)}, "quantity": {"amount": 10, "unit": "g"}})

    def names(self) -> list[tuple]:
        return [(day, name) for day, name, _kcal in self.summary()]

    def replace_with_lost_answer(self, brand: str) -> list[dict]:
        """Import Oats, correct it, and lose the answer. The recheck is cut off too, so the record stays open."""
        self.small_import(brand, [entry(DAYS[0])])
        self.commit()
        self.decide("Oats", fix_kcal="420")
        self.script("build.py")
        code = re.search(r"--commit (\w+)", self.script("apply.py")).group(1)
        self.proxy.kill = (1, "after")
        run_script("apply.py", "--commit", code, "--work", self.work, env=self.env, started=self.watch)
        self.proxy.kill = None
        return sorted(self.logs(), key=lambda log: log["created_at"])

    def test_remove_earlier_removes_nothing_it_cannot_replace(self) -> None:
        self.small_import("own", [entry(DAYS[0])])
        self.commit()
        self.add_own_log(DAYS[0], "own")
        self.small_import("own", [entry(DAYS[0], kcal="191")])
        output = self.script("apply.py", "--remove-earlier", DAYS[0])
        self.assertIn("NOT applied", output)
        self.assertIn("Nothing to send", output)
        self.commit("--remove-earlier", DAYS[0], "--add-anyway", DAYS[0])
        self.assertEqual(self.summary(), [(DAYS[0], "Bran", "38"), (DAYS[0], "Oats", "191")])

    def test_remove_earlier_waits_for_a_log_the_user_edited(self) -> None:
        names = ("Oats", "Rye", "Milk")
        self.small_import("edited", [entry(DAYS[0], name) for name in names])
        self.commit()
        oats = next(log for log in self.logs() if log["item"]["name"] == "Oats")
        self.backend_call("PUT", f"/logs/{oats['id']}", None, {"meal_slot": "dinner"})
        self.small_import("edited", [entry(DAYS[0], name, kcal="191") for name in names])
        self.assertIn("Nothing to send", self.script("apply.py", "--remove-earlier", DAYS[0], "--add-anyway", "all"))
        self.backend_call("DELETE", f"/logs/{oats['id']}")
        self.commit("--remove-earlier", DAYS[0])
        self.assertEqual(self.summary(), sorted((DAYS[0], name, "191") for name in names))

    def test_an_entry_that_moved_to_another_day_is_not_added_twice(self) -> None:
        rest = [entry(DAYS[2], "Rye")]
        self.small_import("moved", [entry(DAYS[0]), *rest])
        self.commit()
        self.small_import("moved", [entry(DAYS[1]), *rest])
        output = self.script("apply.py", "--add-anyway", "all")
        self.assertIn(f"{DAYS[1]}: Oats, imported on {DAYS[0]}", output)
        self.assertIn("Nothing to send", output)
        self.add_own_log(DAYS[1], "moved")
        self.assertIn(f"{DAYS[0]}: Oats, perhaps moved to {DAYS[1]}", self.script("apply.py", "--remove-earlier", DAYS[0]))
        self.commit("--remove-earlier", DAYS[0], "--add-anyway", DAYS[1])
        self.assertEqual(self.names(), [(DAYS[1], "Bran"), (DAYS[1], "Oats"), (DAYS[2], "Rye")])

    def test_a_moved_entry_is_found_among_the_same_food_on_other_days(self) -> None:
        days = DAYS[:6]
        self.small_import("daily", [entry(day) for day in days])
        self.commit("--from", DAYS[3], "--to", DAYS[5])
        moved = [day for day in days if day != DAYS[4]] + [DAYS[5]]
        self.small_import("daily", [entry(day) for day in moved])
        output = self.commit()
        self.assertIn(f"{DAYS[5]}: Oats, imported on {DAYS[4]}", output)
        self.assertEqual(self.names(), [(day, "Oats") for day in days])
        self.commit("--remove-earlier", DAYS[4])
        self.assertEqual(self.names(), [(day, "Oats") for day in sorted(moved)])

    def test_a_deleted_and_a_moved_entry_are_both_settled_before_the_new_one_is_added(self) -> None:
        self.small_import("settle", [entry(DAYS[2]), entry(DAYS[5])])
        self.commit()
        self.small_import("settle", [entry(DAYS[3]), entry(DAYS[12], "Rye")])
        self.assertIn(f"{DAYS[3]}: Oats, imported on {DAYS[2]}, {DAYS[5]}", self.commit())
        self.assertIn("NOT added in this run", self.commit("--remove-earlier", DAYS[2]))
        self.assertEqual(self.names(), [(DAYS[5], "Oats"), (DAYS[12], "Rye")])
        self.commit("--remove-earlier", DAYS[5])
        self.assertEqual(self.names(), [(DAYS[3], "Oats"), (DAYS[12], "Rye")])

    def test_several_days_moved_by_one_day_are_replaced_together(self) -> None:
        amounts = ("0.5", "0.8", "0.6")
        self.small_import("shifted", [entry(day, value=value) for day, value in zip(DAYS, amounts)])
        self.commit()
        self.small_import("shifted", [entry(day, value=value) for day, value in zip(DAYS[1:], amounts)])
        self.assertIn("Nothing to send", self.script("apply.py", "--add-anyway", "all"))
        output = self.script("apply.py", "--remove-earlier", DAYS[2])
        self.assertIn("Nothing to send", output)
        advice = re.search(r"use them together: (.*)", output).group(1).split()
        # The first day is outside the newer export, and here its food did move.
        self.assertEqual(advice[-2:], ["--keep-both", "all"])
        self.commit(*advice[:-2], "--remove-earlier", DAYS[0])
        self.assertEqual([(log["log_date"], log["quantity"]["amount"]) for log in self.logs()],
                         [(day, amount) for day, amount in zip(DAYS[1:], ("50", "80", "60"))])

    def test_a_moved_entry_is_recognised_when_the_newer_export_adds_a_brand(self) -> None:
        self.small_import("branded", [entry(day, brand="") for day in DAYS[:3]])
        self.commit()
        self.small_import("branded", [entry(day) for day in (DAYS[0], DAYS[1], DAYS[3])])
        self.assertIn(f"{DAYS[3]}: Oats, imported on {DAYS[2]}", self.script("apply.py"))
        self.commit("--remove-earlier", DAYS[2])
        self.assertEqual(self.names(), [(day, "Oats") for day in (DAYS[0], DAYS[1], DAYS[3])])

    def test_a_refusal_names_the_edited_log_that_causes_it(self) -> None:
        self.small_import("cause", [*(entry(day) for day in DAYS[:3]), entry(DAYS[4], "Rye")])
        self.commit()
        edited = next(log for log in self.logs() if log["log_date"] == DAYS[2])
        self.backend_call("PUT", f"/logs/{edited['id']}", None, {"meal_slot": "dinner"})
        self.small_import("cause", [*(entry(day, kcal="191") for day in DAYS[:2]), entry(DAYS[4], "Rye")])
        output = self.script("apply.py", "--remove-earlier", DAYS[0])
        self.assertIn(f"First settle {DAYS[2]}", output)
        advice = re.search(r"use them together: (.*)", output).group(1).split()
        self.commit(*advice, "--keep-both", DAYS[2])
        self.assertEqual([kcal for _day, _name, kcal in self.summary()], ["191", "191", "190", "190"])

    def test_a_lost_record_still_finds_a_moved_custom_food_with_another_average(self) -> None:
        self.small_import("average", [entry(DAYS[0])], action="custom")
        self.commit()
        (self.work / "import-state.json").unlink()
        self.small_import("average", [entry(DAYS[1]), entry(DAYS[2], value="1", kcal="420")], action="custom")
        self.commit("--create-food", self.food_key())
        self.assertEqual([log["log_date"] for log in self.logs()], [DAYS[0], DAYS[2]])
        self.assertIn(f"{DAYS[1]}: Oats, imported on {DAYS[0]}", self.script("apply.py"))

    def test_an_export_that_starts_later_can_be_added_in_one_step(self) -> None:
        self.small_import("later", [entry(day) for day in DAYS[:4]])
        self.commit()
        self.small_import("later", [entry(day) for day in (DAYS[2], DAYS[4], DAYS[5])])
        self.assertIn("--keep-both all", self.script("apply.py"))
        # Day 4 is inside the export, so it still needs its own answer.
        self.assertIn("Nothing to send", self.script("apply.py", "--keep-both", "all"))
        self.commit("--keep-both", "all", "--remove-earlier", "all")
        self.assertEqual(self.names(), [(day, "Oats") for day in (*DAYS[:3], DAYS[4], DAYS[5])])

    def test_printed_advice_keeps_days_the_newer_export_does_not_cover(self) -> None:
        self.small_import("partial", [entry(day, name) for day in DAYS[:6] for name in ("Oats", "Rye")])
        self.commit()
        rows = [entry(day, name) for day in DAYS[4:6] for name in ("Oats", "Rye")]
        self.small_import("partial", [entry(DAYS[4], kcal="191"), *rows[1:]])
        for asked in (DAYS[4], "all"):
            output = self.script("apply.py", "--remove-earlier", asked)
            advice = re.search(r"use them together: (.*)", output).group(1).split()
            self.assertEqual(advice, ["--remove-earlier", DAYS[4], "--keep-both", "all"])
        self.commit(*advice)
        self.assertEqual(self.names(), sorted((day, name) for day in DAYS[:6] for name in ("Oats", "Rye")))
        self.assertIn((DAYS[4], "Oats", "191"), self.summary())

    def test_keep_both_all_is_not_remembered_for_the_next_export(self) -> None:
        self.small_import("remember", [entry(DAYS[0]), entry(DAYS[1], "Rye")])
        self.commit()
        self.small_import("remember", [entry(DAYS[5]), entry(DAYS[5], "Rye")])
        self.commit("--keep-both", "all")
        self.small_import("remember", [entry(DAYS[0]), entry(DAYS[2], "Rye"), entry(DAYS[5]), entry(DAYS[5], "Rye")])
        output = self.script("apply.py")
        self.assertIn(f"{DAYS[2]}: Rye, imported on {DAYS[1]}", output)
        self.assertIn("Nothing to send", output)

    def test_remove_earlier_all_leaves_days_outside_the_export_alone(self) -> None:
        self.small_import("every", [entry(DAYS[0], "Rye"), entry(DAYS[1]), entry(DAYS[3], "Milk")])
        self.commit()
        self.small_import("every", [entry(DAYS[1], kcal="191"), entry(DAYS[2]), entry(DAYS[3], "Milk")])
        self.commit("--remove-earlier", "all")
        self.assertEqual(self.names(), [(DAYS[0], "Rye"), (DAYS[1], "Oats"), (DAYS[2], "Oats"), (DAYS[3], "Milk")])
        self.assertEqual(self.summary()[1][2], "191")

    def test_a_date_corrected_back_is_not_added_twice(self) -> None:
        self.small_import("back", [entry(DAYS[0])])
        self.commit()
        self.small_import("back", [entry(DAYS[1])])
        self.commit("--remove-earlier", DAYS[0])
        self.small_import("back", [entry(DAYS[0])])
        self.assertIn(f"{DAYS[0]}: Oats, imported on {DAYS[1]}", self.script("apply.py"))
        self.commit("--remove-earlier", DAYS[1])
        self.assertEqual(self.names(), [(DAYS[0], "Oats")])

    def test_a_reused_food_is_not_deleted_with_its_old_key(self) -> None:
        self.small_import("samefood", [entry(DAYS[0])], action="custom")
        self.commit()
        first = self.customs("samefood")[0]["id"]
        self.small_import("samefood", [entry(DAYS[0], brand="Named"), entry(DAYS[1], brand="Named")], action="custom")
        self.commit("--reuse-food", self.reuse_choice(self.script("apply.py", ok=False)))
        self.assertEqual({log["item"]["id"] for log in self.logs()}, {first})
        self.assertEqual([food["id"] for food in self.customs("samefood")], [first])
        self.assertIn("Nothing to send", self.script("apply.py"))
        self.commit("--undo")
        self.assertEqual(self.customs("samefood"), [])

    def test_remove_earlier_ignores_days_that_were_skipped_before(self) -> None:
        self.add_own_log(DAYS[1], "skipped")
        self.small_import("skipped", [entry(day) for day in DAYS[:4]])
        self.commit()
        self.small_import("skipped", [entry(day) for day in (DAYS[0], DAYS[1], DAYS[2])])
        self.commit("--remove-earlier", DAYS[3])
        self.assertEqual(self.names(), [(DAYS[0], "Oats"), (DAYS[1], "Bran"), (DAYS[2], "Oats")])

    def test_a_moved_entry_the_user_edited_says_who_can_remove_it(self) -> None:
        self.small_import("movededit", [entry(DAYS[0])])
        self.commit()
        log = self.logs()[0]
        self.backend_call("PUT", f"/logs/{log['id']}", None, {"meal_slot": "dinner"})
        self.small_import("movededit", [entry(DAYS[1])])
        output = self.script("apply.py", "--remove-earlier", DAYS[0])
        self.assertIn("deleting it in CalCo", output)
        self.assertIn("Nothing to send", output)
        self.backend_call("DELETE", f"/logs/{log['id']}")
        self.commit()
        self.assertEqual(self.names(), [(DAYS[1], "Oats")])

    def test_food_eaten_again_can_be_kept_on_both_days(self) -> None:
        self.small_import("both", [entry(DAYS[0])])
        self.commit()
        self.small_import("both", [entry(DAYS[1]), entry(DAYS[2])])
        self.assertIn("Nothing to send", self.script("apply.py"))
        self.commit("--keep-both", DAYS[0])
        self.assertEqual(self.names(), [(day, "Oats") for day in DAYS[:3]])
        # The answer is remembered for later exports.
        self.small_import("both", [entry(day) for day in DAYS[1:4]])
        self.commit()
        self.assertEqual(self.names(), [(day, "Oats") for day in DAYS[:4]])

    def test_an_edited_replacement_with_a_lost_answer_is_not_sent_again(self) -> None:
        old, new = self.replace_with_lost_answer("lostedit")
        self.backend_call("PUT", f"/logs/{new['id']}", None, {"meal_slot": "dinner"})
        output = self.script("apply.py")
        self.assertIn("may have left two logs", output)
        self.assertIn("Nothing to send", output)
        self.backend_call("DELETE", f"/logs/{old['id']}")
        self.assertIn("Nothing to send", self.script("apply.py"))
        self.assertEqual([log["id"] for log in self.logs()], [new["id"]])

    def test_an_old_local_record_does_not_resend_what_is_in_calco(self) -> None:
        self.small_import("stale", [entry(DAYS[0])])
        self.commit()
        backup = (self.work / "import-state.json").read_text()
        self.decide("Oats", fix_kcal="420")
        self.script("build.py")
        self.commit()
        for changes in ({}, {"meal_slot": "dinner"}):
            if changes:
                self.backend_call("PUT", f"/logs/{self.logs()[0]['id']}", None, changes)
            (self.work / "import-state.json").write_text(backup)
            self.assertIn("Nothing to send", self.script("apply.py", "--resend-deleted"))
        self.assertEqual(self.summary(), [(DAYS[0], "Oats", "210")])

    def test_a_lost_record_and_a_newer_export_do_not_add_a_second_copy(self) -> None:
        self.small_import("nostate", [entry(DAYS[0]), entry(DAYS[3], "Rye")])
        self.commit()
        (self.work / "import-state.json").unlink()
        self.add_own_log(DAYS[1], "nostate")
        self.small_import("nostate", [entry(DAYS[0], kcal="191"), entry(DAYS[1]), entry(DAYS[2], "Rye")])
        output = self.script("apply.py", "--add-anyway", "all")
        self.assertIn("neither this export nor the local record", output)
        self.assertIn("Nothing to send", output)
        rye = next(log for log in self.logs() if log["item"]["name"] == "Rye")
        self.backend_call("DELETE", f"/logs/{rye['id']}")
        self.commit("--add-anyway", "all")
        self.assertEqual(self.names(), [(DAYS[0], "Oats"), (DAYS[1], "Bran"), (DAYS[2], "Rye")])

    def test_a_newer_export_does_not_overwrite_a_renamed_food_or_get_stuck(self) -> None:
        self.small_import("renamed", [entry(DAYS[0])], action="custom")
        self.commit()
        food = self.customs("renamed")[0]
        self.backend_call("PUT", f"/foods/custom/{food['id']}", None, {
            "name": "Mine", "brand": "renamed", "servings": [],
            "nutrients": [{"code": n["code"], "amount_per_100g": n["amount_per_100g"]} for n in food["nutrients"]]})
        self.small_import("renamed", [entry(DAYS[0]), entry(DAYS[1], kcal="200")], action="custom")
        self.assertIn("--create-food", self.script("apply.py", ok=False))
        self.commit("--create-food", self.food_key())
        self.assertEqual(len(self.logs()), 2)
        self.assertEqual({food["name"] for food in self.customs("renamed")}, {"Mine", "Oats"})
        self.assertRegex(self.commit("--undo"), "stay.*Mine")
        self.assertEqual([food["name"] for food in self.customs("renamed")], ["Mine"])

    def test_undo_needs_new_approval_after_the_user_edits_a_log(self) -> None:
        self.small_import("undoedit", [entry(DAYS[0])])
        self.commit()
        code = re.search(r"--commit (\w+)", self.script("apply.py", "--undo")).group(1)
        self.backend_call("PUT", f"/logs/{self.logs()[0]['id']}", None, {"meal_slot": "dinner"})
        self.assertIn("not what the user approved", self.script("apply.py", "--undo", "--commit", code, ok=False))
        self.assertEqual(len(self.logs()), 1)

    def food_key(self) -> str:
        return json.loads((self.work / "custom_foods.jsonl").read_text().splitlines()[0])["key"]

    def reuse_choice(self, output: str) -> str:
        return re.search(r"--reuse-food (\S+=\S+),", output).group(1)

    def test_copies_the_user_made_in_calco_survive_changes_and_undo(self) -> None:
        self.small_import("copies", [entry(DAYS[0]), entry(DAYS[1])], action="custom")
        self.commit()
        original = self.logs()[0]
        copy = {"log_date": DAYS[3], "meal_slot": "dinner", "item": {"type": "product", "id": original["item"]["id"]},
                "quantity": original["quantity"], "notes": original["notes"]}
        copied = self.backend_call("POST", "/logs", None, copy)["id"]
        self.backend_call("DELETE", f"/logs/{original['id']}")
        self.decide("Oats", fix_kcal="420")
        self.script("build.py")
        output = self.commit()
        self.assertIn("Deleted by the user", output)
        self.assertEqual([log["log_date"] for log in self.logs()], [DAYS[1], DAYS[3]])
        self.assertIn("Custom foods that stay", self.commit("--undo"))
        self.assertEqual([log["id"] for log in self.logs()], [copied])
        self.assertEqual(len(self.customs("copies")), 1)

    def test_foods_changed_behind_the_import(self) -> None:
        # The answer to our own change is lost: that must not look like the user's change.
        self.small_import("behind", [entry(DAYS[0])], action="custom")
        self.commit()
        self.decide("Oats", fix_kcal="420")
        self.script("build.py")
        self.proxy.drop = ("PUT", "/api/foods/custom", "after")
        self.commit(ok=False)
        self.commit()
        self.assertEqual(self.summary(), [(DAYS[0], "Oats", "210")])
        # The user's own change is kept.
        food = self.customs("behind")[0]
        body = {"name": "Mine", "brand": "behind", "servings": [],
                "nutrients": [{"code": n["code"], "amount_per_100g": n["amount_per_100g"]} for n in food["nutrients"]]}
        self.backend_call("PUT", f"/foods/custom/{food['id']}", None, body)
        self.decide("Oats", fix_kcal="400")
        self.script("build.py")
        self.assertIn("not overwritten", self.script("apply.py", ok=False))
        self.assertEqual(self.customs("behind")[0]["name"], "Mine")

        # A catalog food that changes after the dry run was not what the user approved.
        shared = self.own_food("behind")
        self.decide("Oats", action="catalog", catalog_id=shared, fix_kcal="", food_brand="")
        self.script("build.py")
        code = re.search(r"--commit (\w+)", self.script("apply.py")).group(1)
        body = {"name": "Bran", "brand": "behind", "servings": [], "nutrients": [
            {"code": code_, "amount_per_100g": 5} for code_ in ("ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G")]}
        self.backend_call("PUT", f"/foods/custom/{shared}", None, body)
        self.assertIn("has changed", self.script("apply.py", "--commit", code, ok=False))
        self.assertEqual(self.summary(), [(DAYS[0], "Oats", "210")])


if __name__ == "__main__":
    unittest.main()
