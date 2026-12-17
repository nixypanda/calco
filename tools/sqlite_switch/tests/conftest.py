"""Make the tool modules importable when pytest runs from tools/sqlite_switch."""

from __future__ import annotations

import sys
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))


def pytest_terminal_summary(terminalreporter, exitstatus, config) -> None:  # type: ignore[no-untyped-def]
    """Print how many Phase 6 integration tests actually ran (vs skipped)."""
    counts: dict[str, int] = defaultdict(int)
    total = 0
    for category in ("passed", "failed", "error", "skipped", "xfailed", "xpassed"):
        for report in terminalreporter.stats.get(category, []):
            nodeid = getattr(report, "nodeid", "")
            if "test_phase6_mutations.py" in nodeid:
                counts[category] += 1
                total += 1
    if total:
        terminalreporter.write_line(
            "Phase 6 integration tests: "
            f"{total} total — passed={counts['passed']} failed={counts['failed']} "
            f"error={counts['error']} skipped={counts['skipped']}"
        )
