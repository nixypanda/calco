"""Show CalCo catalog candidates for foods that still need a decision. Reads only."""

from __future__ import annotations

import argparse
import re
from typing import Any

from api import Api, per_100g
from common import MACROS, Stop, read_decisions, read_json, run_cli, work_dir


def default_query(name: str) -> str:
    return re.sub(r"\s*[(\[][^)\]]*[)\]]", "", name).strip() or name


def describe_food(food: dict[str, Any]) -> str:
    values = "/".join(food["per_basis"].get(code, "?")[:7] for code in MACROS)
    brand = f" [{food['brand']}]" if food["brand"] else ""
    flags = f"\n  flags: {'; '.join(food['flags'])}" if food["flags"] else ""
    return (
        f"## {food['key']}: {food['name']}{brand}\n"
        f"  logged {food['times_logged']}x, usually {food['typical_amount']} {food['unit']}; "
        f"kcal/protein/carbs/fat per {food['basis']}: {values}{flags}"
    )


def describe_candidate(product: dict[str, Any], food: dict[str, Any]) -> str:
    values = per_100g(product)
    brand = f" [{product['brand']}]" if product.get("brand") else ""
    line = f"  - {product['id']} {product['name']}{brand} ({product['source']}): " + "/".join(
        f"{values[code]:g}" if code in values else "?" for code in MACROS
    )
    servings = ", ".join(f"1 {s['unit']} = {float(s['grams_per_unit']):g} g" for s in product.get("servings", []))
    if servings:
        line += f"; {servings}"
    kcal, own = values.get("ENERGY_KCAL"), food["per_basis"].get("ENERGY_KCAL")
    if food["unit"] != "g" and kcal and own:
        # The weight at which this candidate would have the calories MFP recorded.
        per_unit = float(own) / (100 if food["unit"] == "ml" else 1)
        line += f"; same calories if 1 {food['unit']} = {per_unit / kcal * 100:.0f} g"
    return line


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", required=True)
    parser.add_argument("--count", type=int, default=20, help="how many undecided foods to show")
    parser.add_argument("--key", action="append", default=[], help="only this food; repeatable")
    parser.add_argument("--query", help="search text to use instead of the MFP name; needs one --key")
    parser.add_argument("--results", type=int, default=5)
    args = parser.parse_args()
    if args.query and len(args.key) != 1:
        raise Stop("--query needs exactly one --key.")

    work = work_dir(args.work)
    foods = {food["key"]: food for food in read_json(work / "foods.json")}
    unknown = [key for key in args.key if key not in foods]
    if unknown:
        raise Stop(f"No such food: {', '.join(unknown)}")
    undecided = {row["key"] for row in read_decisions(work / "decisions.csv") if not row["action"]}
    wanted = args.key or [key for key in foods if key in undecided][: args.count]
    if not wanted:
        print("Every food has a proposed action.")
        return
    api = Api.from_env()
    for key in wanted:
        food = foods[key]
        query = (args.query or default_query(food["name"]))[:200]
        print(describe_food(food))
        items = api.call("GET", "/foods/search", query={"q": query})["items"]
        if not items:
            print("  no catalog results")
        for item in items[: args.results]:
            product = api.find(f"/foods/{item['id']}")
            if product is not None:
                print(describe_candidate(product, food))


if __name__ == "__main__":
    run_cli(main)
