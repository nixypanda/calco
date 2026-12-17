#!/usr/bin/env bash
# CalCo Postgres -> SQLite cutover runbook wrapper (see docs/sqlite-cutover-runbook.md).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if command -v python3 >/dev/null 2>&1; then
    PYTHON=python3
else
    PYTHON="${PYTHON:-python3}"
fi

exec "$PYTHON" "$SCRIPT_DIR/cutover.py" "$@"
