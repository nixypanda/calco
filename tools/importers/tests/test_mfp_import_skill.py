"""Runs the MyFitnessPal import skill against a real backend and a throwaway database."""

from __future__ import annotations

import json
import re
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
        name = f"user{self._testMethodName[-20:].replace('_', '')}"
        password = "calco-import-test"
        self.backend_call("POST", "/admin/users", self.backend.admin_cookie, {
            "username": name, "display_name": name, "initial_password": password})
        _status, _body, self.cookie = http_json(
            "POST", f"{self.backend.api_url}/auth/login", payload={"username": name, "password": password})
        self.env = {"CALCO_API_URL": self.proxy.url, "CALCO_API_KEY": self.new_key("read_write")}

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
                self.assertIn("earlier export", self.commit())
                self.assertEqual([log["log_date"] for log in self.logs()], DAYS[:2])
                first = self.logs()[0]["id"]
                self.commit("--remove-earlier", DAYS[0])
                self.assertEqual([log["log_date"] for log in self.logs()], DAYS[:2])
                self.assertNotEqual(self.logs()[0]["id"], first)
                self.commit("--undo")
                self.assertEqual(self.logs(), [])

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
        self.assertIn("not overwritten", self.commit(ok=False))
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
