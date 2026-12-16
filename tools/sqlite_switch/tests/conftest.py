"""Make the tool modules importable when pytest runs from tools/sqlite_switch."""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
