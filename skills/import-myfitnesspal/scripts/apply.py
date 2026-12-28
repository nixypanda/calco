"""Send the built import to CalCo. A dry run unless --commit CODE is given, where CODE comes from the dry run."""

from __future__ import annotations

import argparse
import os
import tempfile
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


def macros_of(server_log: dict[str, Any]) -> list[float]:
    values = {n["code"]: float(n["amount"]) for n in server_log["nutrients"]}
    return [values.get(code, 0.0) for code in MACROS]


def close(one: list[float], two: list[float]) -> bool:
    return all(abs(a - b) <= max(0.1, b * 0.002) for a, b in zip(one, two, strict=True))


def is_what_we_sent(server_log: dict[str, Any], sent: dict[str, Any]) -> bool:
    """A shared note proves nothing: CalCo's own copy feature copies notes."""
    ours, theirs = sent["signature"], signature(server_log)
    if ours[3] is None:  # a custom food whose id is no longer known
        ours, theirs = [*ours[:3], *ours[4:]], [*theirs[:3], *theirs[4:]]
    return ours == theirs and close(macros_of(server_log), sent["macros"])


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
    finish: list[tuple[str, str]] = field(default_factory=list)
    adopt: dict[str, dict[str, Any]] = field(default_factory=dict)
    food_create: dict[str, dict[str, Any]] = field(default_factory=dict)
    food_update: dict[str, dict[str, Any]] = field(default_factory=dict)
    food_reuse: dict[str, dict[str, Any]] = field(default_factory=dict)
    food_delete: dict[str, str] = field(default_factory=dict)
    food_keep: list[str] = field(default_factory=list)
    unchanged: int = 0
    edited: list[str] = field(default_factory=list)
    differing: list[str] = field(default_factory=list)
    deleted: list[str] = field(default_factory=list)
    blocked: Counter[str] = field(default_factory=Counter)
    copies: int = 0
    earlier: Counter[str] = field(default_factory=Counter)

    def code(self, api: Api, scope: tuple[str, str]) -> str:
        return digest([
            api.server, api.key_hash, scope,
            [(log["fp"], log["hash"]) for log in self.create],
            [(old, log["fp"], log["hash"]) for old, log in self.replace],
            self.remove, self.finish, self.food_create, self.food_update, self.food_delete,
            {key: value["id"] for key, value in self.food_reuse.items()},
        ], 10)

    def writes(self) -> int:
        return sum(map(len, (self.create, self.replace, self.remove, self.finish, self.food_create, self.food_update, self.food_delete)))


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
        # Far wider than the scope: a log the user moved must be found, and so must their own use of a custom food.
        first, last = (date.fromisoformat(day) for day in self.export_days)
        margin = timedelta(days=62)
        days = self.days_with_logs((first - margin).isoformat(), max(last + margin, date.today()).isoformat())
        for day in sorted(days | extra_days):
            for log in self.day_logs(day):
                self.server_logs[log["id"]] = log
        for saved in self.state.logs.values():
            for log_id in (saved.get("id"), saved.get("old")):
                if log_id and log_id not in self.server_logs:
                    log = self.api.find(f"/logs/{log_id}")
                    if log is not None:
                        self.server_logs[log["id"]] = log
        for log in sorted(self.server_logs.values(), key=lambda log: log["created_at"]):
            fp = fingerprint(log)
            if fp:
                self.by_fp[fp].append(log)

    def owned_ids(self) -> set[str]:
        return {log_id for saved in self.state.logs.values() for log_id in (saved.get("id"), saved.get("old")) if log_id}

    def find_sent(self, fp: str, sent: dict[str, Any]) -> dict[str, Any] | None:
        """The log that an unanswered request created, if it did."""
        owned = self.owned_ids()
        return next((log for log in self.by_fp.get(fp, []) if log["id"] not in owned and is_what_we_sent(log, sent)), None)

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
        self.foods = foods
        scoped = [log for log in logs if self.in_scope(log["log_date"])]
        if not scoped and not self.state.logs:
            raise Stop("There are no logs to import between these dates.")
        self.read_server({log["log_date"] for log in scoped})
        plan = Plan()
        fresh: list[dict[str, Any]] = []
        for log in scoped:
            self._plan_log(log, plan, fresh)
        self.state.logs.update(plan.adopt)
        self._skip_used_days(fresh, plan)
        self._plan_removals({log["fp"] for log in logs}, plan)
        self._check_catalog([*plan.create, *(log for _old, log in plan.replace)])
        self._plan_foods(foods, logs, plan)
        owned = self.owned_ids()
        plan.copies = sum(log["id"] not in owned for fp in self.entries for log in self.by_fp.get(fp, []))
        plan.create.sort(key=lambda log: (log["log_date"], log["fp"]))
        return plan

    def _plan_log(self, log: dict[str, Any], plan: Plan, fresh: list[dict[str, Any]]) -> None:
        fp, saved = log["fp"], self.state.logs.get(log["fp"])
        if saved is None:
            found = self.find_sent(fp, self._sent(log))
            if found is not None:
                # The local record is gone, but this log is exactly what the import would send.
                plan.adopt[fp] = self._record(log, found) | {"adopted": True}
                plan.unchanged += 1
            elif self.by_fp.get(fp):
                plan.differing.append(fp)
            else:
                fresh.append(log)
            return

        old = self.server_logs.get(saved.get("old") or "")
        current = self.server_logs.get(saved.get("id") or "")
        if saved.get("id") is None:
            current = self.find_sent(fp, saved["sent"])
            if current is not None:
                saved = {**saved, "id": current["id"], "seen": signature(current)}
                plan.adopt[fp] = saved
            elif old is not None:
                plan.replace.append((old["id"], log))
                return
            elif any(copy["id"] not in self.owned_ids() for copy in self.by_fp.get(fp, [])) and not saved.get("old"):
                # Perhaps our lost log after the user edited it. Sending again could make a second copy.
                plan.differing.append(fp)
                return
            else:
                plan.create.append(log)
                return
        if old is not None:
            plan.finish.append((fp, old["id"]))
        if current is None:
            if saved.get("removing") or self.args.resend_deleted:
                plan.create.append(log)
            else:
                plan.deleted.append(fp)
        elif saved["hash"] == log["hash"]:
            plan.unchanged += 1
            if saved.get("removing"):
                plan.adopt[fp] = {name: value for name, value in saved.items() if name != "removing"}
        elif signature(current) != saved["seen"]:
            plan.edited.append(fp)
        else:
            plan.replace.append((current["id"], log))

    def _skip_used_days(self, fresh: list[dict[str, Any]], plan: Plan) -> None:
        """Hold back new entries on days that already have logs this export does not account for."""
        accounted = [saved for fp, saved in self.state.logs.items() if fp in self.entries or self._replaces_earlier(saved)]
        ours = {log_id for saved in accounted for log_id in (saved.get("id"), saved.get("old")) if log_id}
        used = {log["log_date"] for log in self.server_logs.values() if log["id"] not in ours}
        # Sent from an earlier export whose entry has changed since. The same food would be logged twice.
        plan.earlier = Counter(
            saved["date"] for fp, saved in self.state.logs.items() if fp not in self.entries and not self._replaces_earlier(saved)
        )
        used |= set(plan.earlier)
        allowed = set(self.args.add_anyway)
        for log in fresh:
            if log["log_date"] in used and log["log_date"] not in allowed and "all" not in allowed:
                plan.blocked[log["log_date"]] += 1
            else:
                plan.create.append(log)

    def _replaces_earlier(self, saved: dict[str, Any]) -> bool:
        current = self.server_logs.get(saved.get("id") or "")
        untouched = current is None or signature(current) == saved["seen"]
        return saved["date"] in self.args.remove_earlier and untouched

    def _plan_removals(self, wanted: set[str], plan: Plan) -> None:
        for fp, saved in self.state.logs.items():
            if fp in wanted or not self.in_scope(saved["date"]):
                continue
            if fp not in self.entries and saved["date"] not in self.args.remove_earlier:
                continue
            found = {log_id for log_id in (saved.get("id"), saved.get("old")) if log_id in self.server_logs}
            if not saved.get("id"):
                lost = self.find_sent(fp, saved["sent"])
                found |= {lost["id"]} if lost else set()
            for log_id in sorted(found):
                if saved.get("seen") and log_id == saved.get("id") and signature(self.server_logs[log_id]) != saved["seen"]:
                    plan.edited.append(fp)
                else:
                    plan.remove.append((fp, log_id))

    def _check_catalog(self, logs: list[dict[str, Any]]) -> None:
        """Before any write: every catalog food must still give the nutrients the user approved."""
        products: dict[str, dict[str, Any] | None] = {}
        for log in logs:
            kind, _, food_id = log["ref"].partition(":")
            if kind != "catalog":
                continue
            if food_id not in products:
                products[food_id] = self.api.find(f"/foods/{food_id}")
            product = products[food_id]
            values = per_100g(product) if product else {}
            grams = log["quantity"]["amount"]
            if product is None or not close([values.get(c, 0.0) * grams / 100 for c in MACROS], [log["expected"][c] for c in MACROS]):
                raise Stop(
                    f"The catalog food {food_id}, used for {log['key']}, {'no longer exists' if product is None else 'has changed'}. "
                    "Nothing was sent. Run build.py again and show the user the difference."
                )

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
                product = self.api.find(f"/foods/{saved['id']}")
                if product is None or (saved["hash"] == food_hash and not same_nutrition(product, food)):
                    if key in self.args.create_food:
                        plan.food_create[key] = food
                    else:
                        what = "deleted" if product is None else "given other nutrients or servings"
                        questions.append(f"{key}: its custom food was {what} in CalCo. Create a new one? --create-food {key}")
                elif saved["hash"] != food_hash:
                    if saved["status"] == "created":
                        plan.food_update[key] = food
                    else:
                        questions.append(
                            f"{key}: it uses an existing food that this import may not change. "
                            "Undo the change in decisions.csv, or create a separate food with a new name"
                        )
                continue
            if key in reuse:
                product = self.api.find(f"/foods/{reuse[key]}")
                if product is None or not same_food(product, food):
                    raise Stop(f"--reuse-food {key}: that food does not exist or has a different name or nutrients.")
                plan.food_reuse[key] = {"id": product["id"], "status": "reused", "hash": food_hash, "food": food}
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
        self._plan_food_deletes([key for key in self.state.foods if key not in still_used], plan)

    def _plan_food_deletes(self, keys: list[str], plan: Plan) -> None:
        """Delete only foods this import created, and only if the user has not logged them too."""
        owned = self.owned_ids()
        others = {log["item"].get("id") for log in self.server_logs.values() if log["id"] not in owned}
        for key in keys:
            saved = self.state.foods[key]
            if not saved.get("id"):
                continue
            if saved["status"] == "created" and saved["id"] not in others:
                plan.food_delete[key] = saved["id"]
            else:
                plan.food_keep.append(saved["food"]["name"])

    @staticmethod
    def _pairs(items: list[str]) -> Iterator[tuple[str, str]]:
        for item in items:
            key, separator, food_id = item.partition("=")
            if not separator:
                raise Stop("--reuse-food needs KEY=FOOD_ID")
            yield key, food_id

    # --- writing ---------------------------------------------------------

    def _sent(self, log: dict[str, Any]) -> dict[str, Any]:
        kind, _, target = log["ref"].partition(":")
        if kind == "adhoc":
            item = ["ad_hoc", log["name"]]
        else:
            item = ["product", target if kind == "catalog" else self.state.foods.get(target, {}).get("id")]
        quantity = [round(log["quantity"]["amount"], 4), log["quantity"]["unit"]]
        return {
            "signature": [log["log_date"], log["meal_slot"], *item, *quantity, log["notes"]],
            "macros": [log["expected"][code] for code in MACROS],
        }

    def _record(self, log: dict[str, Any], server_log: dict[str, Any] | None) -> dict[str, Any]:
        record: dict[str, Any] = {"id": None, "hash": log["hash"], "date": log["log_date"], "sent": self._sent(log)}
        if log["ref"].startswith("custom:"):
            record["food"] = log["ref"].removeprefix("custom:")
        if server_log is not None:
            record |= {"id": server_log["id"], "seen": signature(server_log)}
        return record

    def commit(self, plan: Plan) -> None:
        self.state.foods.update(plan.food_reuse)
        self.state.save()
        for key, food in plan.food_create.items():
            self.state.foods[key] = {"id": None, "status": "creating", "hash": digest(food), "food": food}
            self.state.save()
            try:
                food_id = self.api.call("POST", "/foods/custom", food)["id"]
            except Uncertain as error:
                raise Stop(f"{error}\nThe custom food {key} may or may not exist now. Run the dry run again; it will check.") from None
            self.state.foods[key] = {"id": food_id, "status": "created", "hash": digest(food), "food": food}
            self.state.save()
            self._remember_version(key)
        for key, food in plan.food_update.items():
            self._update_food(key, food)
        for fp, log_id in plan.remove:
            self._remove_log(fp, log_id)
        for fp, old_id in plan.finish:
            self._delete(f"/logs/{old_id}")
            self.state.logs[fp].pop("old", None)
            self.state.save()
        old_ids = {log["fp"]: old_id for old_id, log in plan.replace}
        self._send([*plan.create, *(log for _old, log in plan.replace)], old_ids)
        for key, food_id in plan.food_delete.items():
            self._delete(f"/foods/custom/{food_id}")
            self.state.foods.pop(key)
            self.state.save()

    def _update_food(self, key: str, food: dict[str, Any]) -> None:
        saved = self.state.foods[key]
        path = f"/foods/{saved['id']}"
        changed = Stop(f"The custom food {key} was changed in CalCo since the import, so it was not overwritten.")
        if not saved.get("updated_at"):
            # The version was never learned, and CalCo treats a missing version as "overwrite".
            product = self.api.find(path)
            if product is None or not (same_food(product, saved["food"]) or same_food(product, food)):
                raise changed
            saved["updated_at"] = product["updated_at"]
        try:
            self.api.call("PUT", f"/foods/custom/{saved['id']}", {**food, "expected_updated_at": saved["updated_at"]})
        except ApiError as error:
            if error.status != 409:
                raise
            # Our own earlier change, if its answer was lost, looks like someone else's.
            product = self.api.find(path)
            if product is None or not same_food(product, food):
                raise changed from None
        saved |= {"hash": digest(food), "food": food, "updated_at": None}
        self.state.save()
        self._remember_version(key)

    def _remove_log(self, fp: str, log_id: str) -> None:
        # Marked first: otherwise a crash after the delete would look like the user deleted the log.
        self.state.logs[fp]["removing"] = True
        self.state.save()
        self._delete(f"/logs/{log_id}")
        saved = self.state.logs[fp]
        for name in ("id", "old"):
            if saved.get(name) == log_id:
                saved[name] = None
        if not saved.get("id") and not saved.get("old"):
            self.state.logs.pop(fp)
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

    def _send(self, logs: list[dict[str, Any]], old_ids: dict[str, str]) -> None:
        """Send logs in batches. A replaced log is deleted only after its replacement exists, so none can be lost."""
        logs = sorted(logs, key=lambda log: (log["log_date"], log["fp"]))
        products = [log for log in logs if log["ref"] != "adhoc"]
        batches = [products[i : i + BATCH_SIZE] for i in range(0, len(products), BATCH_SIZE)]
        batches += [[log] for log in logs if log["ref"] == "adhoc"]
        sent = 0
        for batch in batches:
            before = {log["fp"]: self.state.logs.get(log["fp"]) for log in batch}
            for log in batch:
                self.state.logs[log["fp"]] = self._record(log, None) | self._old(log, old_ids)
            self.state.save()
            try:
                if batch[0]["ref"] == "adhoc":
                    answers = [self.api.call("POST", "/logs/ad-hoc", self._body(batch[0]))]
                else:
                    answers = self.api.call("POST", "/logs/batch", {"items": [self._body(log) for log in batch]})["items"]
            except Uncertain as error:
                found = self._recheck(batch, old_ids)
                raise Stop(
                    f"{error}\nAfter checking the server: {found} of these {len(batch)} logs arrived. "
                    "Nothing was sent twice. Run the dry run again to continue."
                ) from None
            except ApiError:
                # Refused as a whole, so nothing changed.
                for fp, record in before.items():
                    if record is None:
                        self.state.logs.pop(fp)
                    else:
                        self.state.logs[fp] = record
                self.state.save()
                raise
            self._store(batch, answers, old_ids)
            for log in batch:
                old_id = self.state.logs[log["fp"]].get("old")
                if old_id:
                    self._delete(f"/logs/{old_id}")
                    self.state.logs[log["fp"]].pop("old")
                    self.state.save()
            sent += len(batch)
            print(f"  sent {sent} of {len(logs)} logs", flush=True)

    @staticmethod
    def _old(log: dict[str, Any], old_ids: dict[str, str]) -> dict[str, str]:
        return {"old": old_ids[log["fp"]]} if log["fp"] in old_ids else {}

    def _store(self, batch: list[dict[str, Any]], answers: list[dict[str, Any]], old_ids: dict[str, str]) -> int:
        owned = self.owned_ids()
        candidates: dict[str | None, list[dict[str, Any]]] = defaultdict(list)
        for answer in answers:
            if answer["id"] not in owned:
                candidates[fingerprint(answer)].append(answer)
        found = 0
        for log in batch:
            match = next((a for a in candidates[log["fp"]] if is_what_we_sent(a, self._sent(log))), None)
            if match is not None:
                self.state.logs[log["fp"]] = self._record(log, match) | self._old(log, old_ids)
            found += bool(self.state.logs[log["fp"]].get("id"))
        self.state.save()
        return found

    def _recheck(self, batch: list[dict[str, Any]], old_ids: dict[str, str]) -> int:
        found = 0
        for seconds in RECHECK_SECONDS:
            time.sleep(seconds)
            try:
                answers = [log for day in sorted({log["log_date"] for log in batch}) for log in self.day_logs(day)]
            except Stop:
                continue
            found = self._store(batch, answers, old_ids)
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
        for fp, saved in self.state.logs.items():
            if not saved.get("id"):
                lost = self.find_sent(fp, saved["sent"])
                if lost is not None:
                    plan.adopt[fp] = {**saved, "id": lost["id"], "seen": signature(lost)}
        self.state.logs.update(plan.adopt)
        for fp, saved in self.state.logs.items():
            for log_id in (saved.get("id"), saved.get("old")):
                if log_id in self.server_logs:
                    plan.remove.append((fp, log_id))
            current = self.server_logs.get(saved.get("id") or "")
            if current is not None and signature(current) != saved["seen"]:
                plan.edited.append(fp)
        plan.remove.sort()
        self._plan_food_deletes(list(self.state.foods), plan)
        known = {saved["food"] for saved in self.state.logs.values() if saved.get("food")} - self.state.foods.keys()
        plan.food_keep += sorted(known)
        owned = self.owned_ids()
        plan.copies = sum(log["id"] not in owned for copies in self.by_fp.values() for log in copies)
        return plan

    def commit_undo(self, plan: Plan) -> None:
        for fp, log_id in plan.remove:
            self._remove_log(fp, log_id)
        for key, food_id in plan.food_delete.items():
            self._delete(f"/foods/custom/{food_id}")
            self.state.foods.pop(key)
            self.state.save()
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
        return any(saved.get("id") for saved in self.state.logs.values())


def same_food(product: dict[str, Any], food: dict[str, Any]) -> bool:
    return (
        norm(product["name"]) == norm(food["name"]) and norm(product["brand"]) == norm(food["brand"])
        and same_nutrition(product, food)
    )


def same_nutrition(product: dict[str, Any], food: dict[str, Any]) -> bool:
    ours, theirs = {n["code"]: n["amount_per_100g"] for n in food["nutrients"]}, per_100g(product)
    servings = lambda items: {s["unit"]: round(float(s["grams_per_unit"]), 4) for s in items}  # noqa: E731
    return (
        ours.keys() == theirs.keys() and all(abs(ours[c] - theirs[c]) < 0.001 for c in ours)
        and servings(product["servings"]) == servings(food["servings"])
    )


def listing(title: str, fps: list[str], importer: Importer) -> None:
    if fps:
        print(f"{title}: {len(fps)}")
        for fp in fps[:10]:
            entry = importer.entries.get(fp)
            if entry:
                print(f"  - {entry['date']} {entry['meal']}: {entry['name']}")
            else:
                print(f"  - {importer.state.logs[fp]['date']}: an entry that is no longer in the export")
        if len(fps) > 10:
            print(f"  ... and {len(fps) - 10} more")


def show_foods(plan: Plan, importer: Importer) -> None:
    if plan.food_delete:
        print(f"Custom foods to delete: {len(plan.food_delete)}. Other users who logged them can no longer edit those logs")
        for key in plan.food_delete:
            print(f"  - {importer.state.foods[key]['food']['name']}")
    if plan.food_keep:
        print("Custom foods that stay, because this import did not create them or the user logged them too: "
              + ", ".join(plan.food_keep))
    if plan.copies:
        print(f"Logs with an import note that this import did not send, such as copies made in CalCo; left alone: {plan.copies}")


def show(plan: Plan, importer: Importer) -> None:
    print(f"Days: {importer.scope[0]} to {importer.scope[1]}")
    print(f"Logs to add: {len(plan.create)}")
    listing("Logs to replace, because a decision changed", [log["fp"] for _old, log in plan.replace], importer)
    listing("Logs to remove, because a decision changed", [fp for fp, _id in plan.remove], importer)
    print(f"Already in CalCo: {plan.unchanged}")
    for title, foods in (
        ("Custom foods to create, visible to EVERY CalCo user", plan.food_create),
        ("Custom foods to change", plan.food_update),
    ):
        if foods:
            print(f"{title}: {len(foods)}")
            for food in foods.values():
                print(f"  - {food['name']}" + (f" [{food['brand']}]" if food["brand"] else ""))
    if plan.finish:
        print(f"Old versions of replaced logs still to delete: {len(plan.finish)}")
    show_foods(plan, importer)
    listing("Changed by the user in CalCo, left alone", plan.edited, importer)
    listing("Deleted by the user in CalCo, not sent again", plan.deleted, importer)
    listing("Already in CalCo with other values, left alone", plan.differing, importer)
    if plan.earlier:
        print(f"Imported from an earlier export, but missing or changed in this one: {sum(plan.earlier.values())} logs")
        for day, count in sorted(plan.earlier.items())[:15]:
            print(f"  - {day}: {count} logs")
        print("  They stay, and new entries on those days are held back. To use this export for such a day instead: "
              "--remove-earlier DATE")
    if plan.blocked:
        print(f"Skipped, because the day already has other logs: {sum(plan.blocked.values())} logs on {len(plan.blocked)} days")
        for day, count in sorted(plan.blocked.items())[:15]:
            print(f"  - {day}: {count} logs")
        if len(plan.blocked) > 15:
            print(f"  ... and {len(plan.blocked) - 15} more days")
        print("  Add them only if the user wants both: --add-anyway DATE (or 'all')")


@contextmanager
def lock(api: Api) -> Iterator[None]:
    """One import at a time per server, whichever work folder it uses."""
    user = getattr(os, "getuid", lambda: 0)()
    path = Path(tempfile.gettempdir()) / f"calco-mfp-import-{user}-{digest(api.server)}.lock"
    busy = Stop("Another import to this server is running. Wait for it to finish.")
    with path.open("a+") as handle:
        try:
            if os.name == "nt":
                import msvcrt

                msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl

                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            raise busy from None
        # The system releases the lock when the process ends, even if it is killed.
        yield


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
    parser.add_argument("--remove-earlier", action="append", default=[], metavar="DATE",
                        help="replace this day's logs from an earlier export with this export's")
    parser.add_argument("--resend-deleted", action="store_true", help="bring back imported logs the user deleted")
    parser.add_argument("--create-food", action="append", default=[], metavar="KEY")
    parser.add_argument("--reuse-food", action="append", default=[], metavar="KEY=FOOD_ID")
    parser.add_argument("--new-key", action="store_true", help="this is a new key for the same account")
    args = parser.parse_args()

    work = work_dir(args.work)
    api = Api.from_env()
    with lock(api):
        importer = Importer(work, api, args)
        importer.show_account()
        if args.undo:
            plan = importer.plan_undo()
            print(f"Undo: delete {len(plan.remove)} logs and {len(plan.food_delete)} custom foods that this import sent")
            adopted = sum(bool(saved.get("adopted")) for saved in importer.state.logs.values())
            if adopted:
                print(f"  {adopted} of the logs were recognised in CalCo, not recorded here. Another work folder may have sent them")
            listing("These include logs the user changed in CalCo", plan.edited, importer)
            show_foods(plan, importer)
            code = plan.code(importer.api, ("undo", "undo"))
        else:
            plan = importer.plan()
            show(plan, importer)
            code = plan.code(importer.api, importer.scope)
            span = (date.fromisoformat(importer.scope[1]) - date.fromisoformat(importer.scope[0])).days + 1
            if args.commit and plan.create and span > TRIAL_DAYS and not importer.has_trial():
                raise Stop(f"Import a trial of at most {TRIAL_DAYS} days first, with --from and --to, and let the user check it in CalCo.")
        if plan.adopt:
            # Only the local record: without it, a later undo would not know these logs.
            importer.state.save()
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
