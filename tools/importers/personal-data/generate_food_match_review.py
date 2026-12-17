#!/usr/bin/env python3
"""Generate a DB food match review CSV from the serving review CSV."""

import argparse
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "src"))

from steps.generate_food_match_review import default_database_url, run

ROOT = Path(__file__).parent
DATA_DIR = ROOT / "data"
INPUT = DATA_DIR / "step-9-out-serving-review.csv"
OUTPUT = DATA_DIR / "step-10-out-food-match-review.csv"
MATCHES_JSONL = DATA_DIR / "existing_food_matches.jsonl"


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate food match review CSV")
    parser.add_argument("--input", default=str(INPUT), help="Input review CSV (step 9)")
    parser.add_argument("--output", default=str(OUTPUT), help="Output review CSV")
    parser.add_argument(
        "--existing-review",
        default=str(OUTPUT),
        help="Existing step-10 review CSV for preserved manual decisions",
    )
    parser.add_argument(
        "--matches-jsonl",
        default=str(MATCHES_JSONL),
        help="Output JSONL for accepted existing-food matches",
    )
    parser.add_argument(
        "--database-url",
        default=default_database_url(),
        help=(
            "SQLite database path or sqlite:// URL for the CalCo catalog "
            "(defaults to DATABASE_URL or repo data/calco.db)"
        ),
    )
    parser.add_argument(
        "--no-barcode-hints",
        action="store_true",
        help="Ignore the local barcode-hints artifact (useful for hermetic runs)",
    )
    args = parser.parse_args()

    result = run(
        args.input,
        args.output,
        existing_review_path=args.existing_review,
        matches_jsonl_path=args.matches_jsonl,
        database_url=args.database_url,
        barcode_hints={} if args.no_barcode_hints else None,
    )
    print(f"Wrote {result['review_rows']} rows to {args.output}")
    print(f"  auto-matched: {result['auto_matched']}")
    print(f"  preserved:    {result['preserved_existing_matches']}")
    print(f"  unmatched:    {result['unmatched']}")
    print(f"  jsonl:        {args.matches_jsonl}")


if __name__ == "__main__":
    main()
