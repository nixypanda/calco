"""Send the built import to CalCo. A dry run unless --commit CODE is given, where CODE comes from the dry run."""

from __future__ import annotations

import argparse
import os
import time
from collections import Counter, defaultdict
from contextlib import contextmanager
from dataclasses import dataclass, field
from datetime import date, timedelta
from pathlib import Path
from typing import Any, Iterator

from api import Api, ApiError, Uncertain, per_100g
from build import inputs_hash, outputs_hash
from common import MACROS, NOTE_RE, Stop, digest, norm, read_json, read_jsonl, run_cli, work_dir, write_json
from export import valid_date

BATCH_SIZE = 50
TRIAL_DAYS = 7
RECHECK_SECONDS = (2, 5)


def fingerprint(log: dict[str, Any]) -> str | None:
    match = NOTE_RE.search(log.get("notes") or "")
    return match.group(1) if match else None


def signature(log: dict[str, Any]) -> list[Any]:
    """What the user can edit in CalCo. A change here means the log is now theirs."""
    item = log["item"]
    return [
        log["log_date"], log["meal_slot"], item["type"], item.get("id") or item["name"],
        round(float(log["quantity"]["amount"]), 4), log["quantity"]["unit"], log.get("notes") or "",
    ]


def macros_match(server_log: dict[str, Any], expected: dict[str, float]) -> bool:
    values = {n["code"]: float(n["amount"]) for n in server_log["nutrients"]}
    return all(abs(values.get(c, 0) - expected[c]) <= max(0.1, expected[c] * 0.002) for c in MACROS)


class State:
    """What this import has sent, saved before and after every write."""

    def __init__(self, work: Path, api: Api, new_key: bool) -> None:
        self.path = work / "import-state.json"
        data = read_json(self.path, {"server": api.server, "key_hash": api.key_hash, "foods": {}, "logs": {}})
        if data["server"] != api.server:
            raise Stop(
                f"This work folder was already used with {data['server']}, but CALCO_API_URL is {api.server}. "
                "Use a new work folder for another server."
            )
        if data["key_hash"] != api.key_hash:
            if not new_key:
                raise Stop(
                    "This API key differs from the one used before. If it is a new key for the SAME account, "
                    "run again with --new-key. For another account, use a new work folder."
                )
            data["key_hash"] = api.key_hash
        self.data = data
        self.foods: dict[str, dict[str, Any]] = data["foods"]
        self.logs: dict[str, dict[str, Any]] = data["logs"]

    def save(self) -> None:
        write_json(self.path, self.data)


@dataclass
class Plan:
    create: list[dict[str, Any]] = field(default_factory=list)
    replace: list[tuple[str, dict[str, Any]]] = field(default_factory=list)
    remove: list[tuple[str, str]] = field(default_factory=list)
    adopt: dict[str, dict[str, Any]] = field(default_factory=dict)
    food_create: dict[str, dict[str, Any]] = field(default_factory=dict)
    food_update: dict[str, dict[str, Any]] = field(default_factory=dict)
    food_reuse: dict[str, dict[str, Any]] = field(default_factory=dict)
    food_delete: dict[str, str] = field(default_factory=dict)
    unchanged: int = 0
    edited: list[str] = field(default_factory=list)
    differing: list[str] = field(default_factory=list)
    deleted: list[str] = field(default_factory=list)
    blocked: Counter[str] = field(default_factory=Counter)
    doubled: list[str] = field(default_factory=list)

    def code(self, api: Api, scope: tuple[str, str]) -> str:
        return digest([
            api.server, api.key_hash, scope,
            [(log["fp"], log["hash"]) for log in self.create],
            [(old, log["fp"], log["hash"]) for old, log in self.replace],
            self.remove, self.food_create, self.food_update, self.food_delete,
            {key: value["id"] for key, value in self.food_reuse.items()},
        ], 10)

    def writes(self) -> int:
        return sum(map(len, (self.create, self.replace, self.remove, self.food_create, self.food_update, self.food_delete)))


class Importer:
    def __init__(self, work: Path, api: Api, args: argparse.Namespace) -> None:
        self.work, self.api, self.args = work, api, args
        self.state = State(work, api, args.new_key)
        self.entries = {entry["fp"]: entry for entry in read_jsonl(work / "entries.jsonl")}
        days = sorted(entry["date"] for entry in self.entries.values())
        self.scope = (args.start or days[0], args.end or days[-1])
        self.export_days = (days[0], days[-1])
        self.server_logs: dict[str, dict[str, Any]] = {}
        self.by_fp: dict[str, list[dict[str, Any]]] = defaultdict(list)

    # --- reading ---------------------------------------------------------

    def day_logs(self, day: str) -> list[dict[str, Any]]:
        return self.api.call("GET", "/logs", query={"log_date": day})["items"]

    def days_with_logs(self, start: str, end: str) -> set[str]:
        found: set[str] = set()
        cursor, last = date.fromisoformat(start), date.fromisoformat(end)
        while cursor <= last:
            stop = min(cursor + timedelta(days=360), last)
            query = {"from_date": cursor.isoformat(), "to_date": stop.isoformat()}
            found |= {day["date"] for day in self.api.call("GET", "/logs/summary", query=query)["days"]}
            cursor = stop + timedelta(days=1)
        return found

    def read_server(self, extra_days: set[str]) -> None:
        # The whole export range, not only the scope: a log the user moved to another day must still be found.
        for day in sorted(self.days_with_logs(*self.export_days) | extra_days):
            for log in self.day_logs(day):
                self.server_logs[log["id"]] = log
        for saved in self.state.logs.values():
            if saved.get("id") and saved["id"] not in self.server_logs:
                log = self.api.find(f"/logs/{saved['id']}")
                if log is not None:
                    self.server_logs[log["id"]] = log
        for log in self.server_logs.values():
            fp = fingerprint(log)
            if fp in self.entries:
                self.by_fp[fp].append(log)

    def in_scope(self, day: str) -> bool:
        return self.scope[0] <= day <= self.scope[1]

    # --- planning --------------------------------------------------------

    def load_build(self) -> tuple[list[dict[str, Any]], dict[str, dict[str, Any]]]:
        build = read_json(self.work / "build.json")
        if build["inputs"] != inputs_hash(self.work) or build["outputs"] != outputs_hash(self.work):
            raise Stop("Decisions or outputs changed after the last build. Run build.py again.")
        if build["server"] not in (None, self.api.server):
            raise Stop(f"The build checked catalog foods on {build['server']}, not {self.api.server}. Run build.py again.")
        foods = {row["key"]: row["food"] for row in read_jsonl(self.work / "custom_foods.jsonl")}
        logs = read_jsonl(self.work / "food_logs.jsonl")
        for log in logs:
            food = foods.get(log["ref"].removeprefix("custom:")) if log["ref"].startswith("custom:") else None
            log["hash"] = digest([{k: v for k, v in log.items() if k != "expected"}, food])
        return logs, foods

    def plan(self) -> Plan:
        logs, foods = self.load_build()
        scoped = [log for log in logs if self.in_scope(log["log_date"])]
        if not scoped and not self.state.logs:
            raise Stop("There are no logs to import between these dates.")
        self.read_server({log["log_date"] for log in scoped})
        plan = Plan()
        fresh: list[dict[str, Any]] = []
        for log in scoped:
            self._plan_log(log, plan, fresh)
        self._skip_used_days(fresh, plan)
        self._plan_removals({log["fp"] for log in logs}, plan)
        self._plan_foods(foods, logs, plan)
        plan.create.sort(key=lambda log: (log["log_date"], log["fp"]))
        return plan

    def _plan_log(self, log: dict[str, Any], plan: Plan, fresh: list[dict[str, Any]]) -> None:
        fp, saved = log["fp"], self.state.logs.get(log["fp"])
        copies = self.by_fp.get(fp, [])
        if len(copies) > 1:
            plan.doubled.append(fp)
        current = self.server_logs.get(saved["id"]) if saved and saved.get("id") else None
        if current is None and copies:
            current = copies[0]
            if saved and not saved.get("replacing"):
                # Sent, but the answer was lost.
                saved = {**saved, "id": current["id"], "seen": signature(current)}
                plan.adopt[fp] = saved
            elif not saved:
                self._plan_unknown(log, current, plan)
                return
        if saved is None:
            fresh.append(log)
        elif current is None:
            if saved.get("id") and not saved.get("replacing") and not self.args.resend_deleted:
                plan.deleted.append(fp)
            else:
                plan.create.append(log)
        elif saved.get("replacing"):
            plan.replace.append((current["id"], log))
        elif saved["hash"] == log["hash"]:
            plan.unchanged += 1
        elif signature(current) != saved["seen"]:
            plan.edited.append(fp)
        else:
            plan.replace.append((current["id"], log))

    def _plan_unknown(self, log: dict[str, Any], current: dict[str, Any], plan: Plan) -> None:
        """The server has this entry, but the local record is gone or comes from another folder."""
        if macros_match(current, log["expected"]):
            plan.unchanged += 1
            plan.adopt[log["fp"]] = self._record(log, current)
        else:
            plan.differing.append(log["fp"])

    def _skip_used_days(self, fresh: list[dict[str, Any]], plan: Plan) -> None:
        ours = {saved["id"] for saved in self.state.logs.values() if saved.get("id")}
        ours |= {log["id"] for copies in self.by_fp.values() for log in copies}
        used = {log["log_date"] for log in self.server_logs.values() if log["id"] not in ours}
        allowed = set(self.args.add_anyway)
        for log in fresh:
            if log["log_date"] in used and log["log_date"] not in allowed and "all" not in allowed:
                plan.blocked[log["log_date"]] += 1
            else:
                plan.create.append(log)

    def _plan_removals(self, wanted: set[str], plan: Plan) -> None:
        for fp, saved in self.state.logs.items():
            if fp in wanted or fp not in self.entries or not self.in_scope(self.entries[fp]["date"]):
                continue
            found = self.by_fp.get(fp, [])
            current = self.server_logs.get(saved.get("id") or "") or (found[0] if found else None)
            if current is None:
                continue
            if saved.get("seen") and signature(current) != saved["seen"]:
                plan.edited.append(fp)
            else:
                plan.remove.append((fp, current["id"]))

    def _plan_foods(self, foods: dict[str, dict[str, Any]], logs: list[dict[str, Any]], plan: Plan) -> None:
        changing = [*plan.create, *(log for _old, log in plan.replace)]
        needed = {log["ref"].removeprefix("custom:") for log in changing if log["ref"].startswith("custom:")}
        reuse = dict(self._pairs(self.args.reuse_food))
        everyone: list[dict[str, Any]] | None = None
        questions: list[str] = []
        for key in sorted(needed):
            food, saved = foods[key], self.state.foods.get(key, {})
            food_hash = digest(food)
            if saved.get("id"):
                if self.api.find(f"/foods/{saved['id']}") is None:
                    if key in self.args.create_food:
                        plan.food_create[key] = food
                    else:
                        questions.append(f"{key}: its custom food was deleted in CalCo. Create it again? --create-food {key}")
                elif saved["hash"] != food_hash:
                    if saved["status"] == "created":
                        plan.food_update[key] = food
                    else:
                        questions.append(f"{key}: it uses an existing food that this import may not change. Undo the change in decisions.csv, or rename the food")
                continue
            if key in reuse:
                product = self.api.find(f"/foods/{reuse[key]}")
                if product is None or not same_food(product, food):
                    raise Stop(f"--reuse-food {key}: that food does not exist or has a different name or nutrients.")
                plan.food_reuse[key] = {"id": product["id"], "status": "reused", "hash": food_hash}
                continue
            if key in self.args.create_food:
                plan.food_create[key] = food
                continue
            if everyone is None:
                everyone = self.api.call("GET", "/foods/custom")["items"]
            twins = [p for p in everyone if norm(p["name"]) == norm(food["name"]) and norm(p["brand"]) == norm(food["brand"])]
            if not twins:
                plan.food_create[key] = food
                continue
            for twin in twins:
                same = same_food(twin, food)
                choice = f"reuse it with --reuse-food {key}={twin['id']}, or " if same else ""
                questions.append(
                    f"{key}: CalCo already has a custom food '{twin['name']}' from {twin['created_at'][:10]} with "
                    f"{'the same' if same else 'different'} nutrients. {choice}create another with --create-food {key}"
                )
        if questions:
            raise Stop("Ask the user about these custom foods first. Nothing was sent.\n  " + "\n  ".join(questions))

        still_used = {log["ref"].removeprefix("custom:") for log in logs if log["ref"].startswith("custom:")}
        going = {fp for fp, _id in plan.remove} | {log["fp"] for _old, log in plan.replace}
        still_used |= {saved["food"] for fp, saved in self.state.logs.items() if saved.get("food") and fp not in going}
        for key, saved in self.state.foods.items():
            if key not in still_used and saved.get("id") and saved["status"] == "created":
                plan.food_delete[key] = saved["id"]

    @staticmethod
    def _pairs(items: list[str]) -> Iterator[tuple[str, str]]:
        for item in items:
            key, separator, food_id = item.partition("=")
            if not separator:
                raise Stop("--reuse-food needs KEY=FOOD_ID")
            yield key, food_id

    # --- writing ---------------------------------------------------------

    def _record(self, log: dict[str, Any], server_log: dict[str, Any] | None) -> dict[str, Any]:
        record: dict[str, Any] = {"id": None, "hash": log["hash"], "date": log["log_date"]}
        if log["ref"].startswith("custom:"):
            record["food"] = log["ref"].removeprefix("custom:")
        if server_log is not None:
            record |= {"id": server_log["id"], "seen": signature(server_log)}
        return record

    def commit(self, plan: Plan) -> None:
        self.state.logs.update(plan.adopt)
        self.state.foods.update(plan.food_reuse)
        self.state.save()
        for key, food in plan.food_create.items():
            self.state.foods[key] = {"id": None, "status": "creating", "hash": digest(food)}
            self.state.save()
            try:
                food_id = self.api.call("POST", "/foods/custom", food)["id"]
            except Uncertain as error:
                raise Stop(f"{error}\nThe custom food {key} may or may not exist now. Run the dry run again; it will check.") from None
            self.state.foods[key] = {"id": food_id, "status": "created", "hash": digest(food)}
            self.state.save()
            self._remember_version(key)
        for key, food in plan.food_update.items():
            saved = self.state.foods[key]
            body = {**food, "expected_updated_at": saved.get("updated_at")}
            try:
                self.api.call("PUT", f"/foods/custom/{saved['id']}", body)
            except ApiError as error:
                if error.status != 409:
                    raise
                raise Stop(f"The custom food {key} was changed in CalCo since the import, so it was not overwritten.") from None
            saved["hash"] = digest(food)
            self.state.save()
            self._remember_version(key)
        for fp, log_id in plan.remove:
            self._delete(f"/logs/{log_id}")
            self.state.logs.pop(fp, None)
            self.state.save()
        for old_id, log in plan.replace:
            # Marked first: without it, a crash after the delete would look like the user deleted the log.
            saved = self.state.logs.setdefault(log["fp"], self._record(log, None))
            saved |= {"id": old_id, "replacing": True}
            self.state.save()
            self._delete(f"/logs/{old_id}")
        self._send([*plan.create, *(log for _old, log in plan.replace)])
        for key, food_id in plan.food_delete.items():
            self._delete(f"/foods/custom/{food_id}")
            self.state.foods.pop(key)
            self.state.save()

    def _remember_version(self, key: str) -> None:
        saved = self.state.foods[key]
        product = self.api.find(f"/foods/{saved['id']}")
        if product is not None:
            saved["updated_at"] = product["updated_at"]
            self.state.save()

    def _delete(self, path: str) -> None:
        try:
            self.api.call("DELETE", path)
        except ApiError as error:
            if error.status != 404:
                raise

    def _send(self, logs: list[dict[str, Any]]) -> None:
        logs = sorted(logs, key=lambda log: (log["log_date"], log["fp"]))
        products = [log for log in logs if log["ref"] != "adhoc"]
        batches = [products[i : i + BATCH_SIZE] for i in range(0, len(products), BATCH_SIZE)]
        batches += [[log] for log in logs if log["ref"] == "adhoc"]
        sent = 0
        for batch in batches:
            for log in batch:
                self.state.logs[log["fp"]] = self._record(log, None)
            self.state.save()
            try:
                if batch[0]["ref"] == "adhoc":
                    answers = [self.api.call("POST", "/logs/ad-hoc", self._body(batch[0]))]
                else:
                    answers = self.api.call("POST", "/logs/batch", {"items": [self._body(log) for log in batch]})["items"]
            except Uncertain as error:
                found = self._recheck(batch)
                raise Stop(
                    f"{error}\nAfter checking the server: {found} of these {len(batch)} logs arrived. "
                    "Nothing was sent twice. Run the dry run again to continue."
                ) from None
            self._store(batch, answers)
            sent += len(batch)
            print(f"  sent {sent} of {len(logs)} logs", flush=True)

    def _store(self, batch: list[dict[str, Any]], answers: list[dict[str, Any]]) -> int:
        by_fp = {fingerprint(answer): answer for answer in answers}
        found = 0
        for log in batch:
            if log["fp"] in by_fp:
                self.state.logs[log["fp"]] = self._record(log, by_fp[log["fp"]])
                found += 1
        self.state.save()
        return found

    def _recheck(self, batch: list[dict[str, Any]]) -> int:
        found = 0
        for seconds in RECHECK_SECONDS:
            time.sleep(seconds)
            try:
                answers = [log for day in sorted({log["log_date"] for log in batch}) for log in self.day_logs(day)]
            except Stop:
                continue
            found = self._store(batch, answers)
            if found == len(batch):
                break
        return found

    def _body(self, log: dict[str, Any]) -> dict[str, Any]:
        body = {k: log[k] for k in ("log_date", "meal_slot", "quantity", "notes")}
        kind, _, target = log["ref"].partition(":")
        if kind == "adhoc":
            return body | {k: log[k] for k in ("name", "brand", "nutrients")}
        food_id = self.state.foods[target]["id"] if kind == "custom" else target
        return body | {"item": {"type": "product", "id": food_id}}

    # --- undo ------------------------------------------------------------

    def plan_undo(self) -> Plan:
        self.read_server(set())
        plan = Plan()
        found = {log["id"]: fp for fp, copies in self.by_fp.items() for log in copies}
        for fp, saved in self.state.logs.items():
            if saved.get("id") in self.server_logs:
                found[saved["id"]] = fp
                if saved.get("seen") and signature(self.server_logs[saved["id"]]) != saved["seen"]:
                    plan.edited.append(fp)
        plan.remove = sorted((fp, log_id) for log_id, fp in found.items())
        plan.food_delete = {k: v["id"] for k, v in self.state.foods.items() if v.get("id") and v["status"] == "created"}
        return plan

    def commit_undo(self, plan: Plan) -> None:
        for fp, log_id in plan.remove:
            self._delete(f"/logs/{log_id}")
            self.state.logs.pop(fp, None)
            self.state.save()
        for food_id in plan.food_delete.values():
            self._delete(f"/foods/custom/{food_id}")
        self.state.logs.clear()
        self.state.foods.clear()
        self.state.save()

    # --- output ----------------------------------------------------------

    def show_account(self) -> None:
        today = date.today()
        query = {"from_date": (today - timedelta(days=60)).isoformat(), "to_date": today.isoformat()}
        items = self.api.call("GET", "/logs/recent-items", query=query)["items"]
        print(f"Server: {self.api.server}")
        if items:
            names = ", ".join(f"{item['item']['name']} ({item['last_used_date']})" for item in items[:6])
            print(f"Recently logged in this account: {names}")
        else:
            print("Recently logged in this account: nothing in the last 60 days")

    def has_trial(self) -> bool:
        return bool(self.by_fp) or any(saved.get("id") for saved in self.state.logs.values())


def same_food(product: dict[str, Any], food: dict[str, Any]) -> bool:
    ours, theirs = {n["code"]: n["amount_per_100g"] for n in food["nutrients"]}, per_100g(product)
    servings = lambda items: {s["unit"]: round(float(s["grams_per_unit"]), 4) for s in items}  # noqa: E731
    return (
        norm(product["name"]) == norm(food["name"]) and norm(product["brand"]) == norm(food["brand"])
        and ours.keys() == theirs.keys() and all(abs(ours[c] - theirs[c]) < 0.001 for c in ours)
        and servings(product["servings"]) == servings(food["servings"])
    )


def listing(title: str, fps: list[str], entries: dict[str, dict[str, Any]]) -> None:
    if fps:
        print(f"{title}: {len(fps)}")
        for fp in fps[:10]:
            print(f"  - {entries[fp]['date']} {entries[fp]['meal']}: {entries[fp]['name']}")
        if len(fps) > 10:
            print(f"  ... and {len(fps) - 10} more")


def show(plan: Plan, importer: Importer) -> None:
    entries = importer.entries
    print(f"Days: {importer.scope[0]} to {importer.scope[1]}")
    print(f"Logs to add: {len(plan.create)}")
    listing("Logs to replace, because a decision changed", [log["fp"] for _old, log in plan.replace], entries)
    listing("Logs to remove, because a decision changed", [fp for fp, _id in plan.remove], entries)
    print(f"Already in CalCo: {plan.unchanged}")
    for title, foods in (
        ("Custom foods to create, visible to EVERY CalCo user", plan.food_create),
        ("Custom foods to change", plan.food_update),
    ):
        if foods:
            print(f"{title}: {len(foods)}")
            for food in foods.values():
                print(f"  - {food['name']}" + (f" [{food['brand']}]" if food["brand"] else ""))
    if plan.food_delete:
        print(f"Custom foods to delete, because nothing uses them now: {', '.join(plan.food_delete)}")
    listing("Changed by the user in CalCo, left alone", plan.edited, entries)
    listing("Deleted by the user in CalCo, not sent again", plan.deleted, entries)
    listing("Already in CalCo with other values, left alone", plan.differing, entries)
    listing("In CalCo more than once; the user should delete the extra copy", plan.doubled, entries)
    if plan.blocked:
        print(f"Skipped, because the day already has other CalCo logs: {sum(plan.blocked.values())} logs on {len(plan.blocked)} days")
        for day, count in sorted(plan.blocked.items())[:15]:
            print(f"  - {day}: {count} logs")
        if len(plan.blocked) > 15:
            print(f"  ... and {len(plan.blocked) - 15} more days")
        print("  Add them only if the user wants both: --add-anyway DATE (or 'all')")


@contextmanager
def lock(work: Path) -> Iterator[None]:
    path = work / "import.lock"
    try:
        os.close(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
    except FileExistsError:
        raise Stop(f"Another import seems to be running. If none is, delete {path} and try again.") from None
    try:
        yield
    finally:
        path.unlink(missing_ok=True)


def day(value: str) -> str:
    parsed = valid_date(value)
    if parsed is None:
        raise argparse.ArgumentTypeError("use YYYY-MM-DD")
    return parsed


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", required=True)
    parser.add_argument("--from", dest="start", type=day, help="first day to import")
    parser.add_argument("--to", dest="end", type=day, help="last day to import")
    parser.add_argument("--commit", metavar="CODE", help="write what the dry run with this code showed")
    parser.add_argument("--undo", action="store_true", help="remove every log and food this import created")
    parser.add_argument("--add-anyway", action="append", default=[], metavar="DATE", help="import a day that has other logs")
    parser.add_argument("--resend-deleted", action="store_true", help="bring back imported logs the user deleted")
    parser.add_argument("--create-food", action="append", default=[], metavar="KEY")
    parser.add_argument("--reuse-food", action="append", default=[], metavar="KEY=FOOD_ID")
    parser.add_argument("--new-key", action="store_true", help="this is a new key for the same account")
    args = parser.parse_args()

    work = work_dir(args.work)
    with lock(work):
        importer = Importer(work, Api.from_env(), args)
        importer.show_account()
        if args.undo:
            plan = importer.plan_undo()
            print(f"Undo: delete {len(plan.remove)} logs and {len(plan.food_delete)} custom foods created by this import")
            listing("These include logs the user changed in CalCo", plan.edited, importer.entries)
            code = plan.code(importer.api, ("undo", "undo"))
        else:
            plan = importer.plan()
            show(plan, importer)
            code = plan.code(importer.api, importer.scope)
            span = (date.fromisoformat(importer.scope[1]) - date.fromisoformat(importer.scope[0])).days + 1
            if args.commit and plan.create and span > TRIAL_DAYS and not importer.has_trial():
                raise Stop(f"Import a trial of at most {TRIAL_DAYS} days first, with --from and --to, and let the user check it in CalCo.")
        if not args.commit:
            if plan.writes():
                print(f"\nDRY RUN, nothing was sent. After the user approves exactly this, add: --commit {code}")
            else:
                print("\nNothing to send.")
            return
        if args.commit != code:
            raise Stop("This is not what the user approved: something changed since that dry run, or the options differ. Show the new dry run first.")
        if args.undo:
            importer.commit_undo(plan)
        else:
            importer.commit(plan)
        print("Done.")


if __name__ == "__main__":
    run_cli(main)
