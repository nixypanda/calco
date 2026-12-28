"""Runs the MyFitnessPal import skill against a real backend and a throwaway database."""

from __future__ import annotations

import json
import re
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
        if when == "before":
            self.close_connection = True
            return
        headers = {k: v for k, v in self.headers.items() if k.lower() in ("authorization", "content-type", "accept")}
        request = urllib.request.Request(proxy.target + self.path, data=body, headers=headers, method=self.command)
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                status, data = response.status, response.read()
        except urllib.error.HTTPError as error:
            status, data = error.code, error.read()
        if when == "after":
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
        self.proxy.drop = None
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
        result = run_script(name, *args, "--work", self.work, env=self.env)
        self.assertEqual(result.returncode == 0, ok, result.stdout + result.stderr)
        self.assertNotIn(self.env["CALCO_API_KEY"], result.stdout + result.stderr)
        return result.stdout + result.stderr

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
        self.assertIn("already has other CalCo logs: 2 logs on 1 days", self.trial())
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


if __name__ == "__main__":
    unittest.main()
