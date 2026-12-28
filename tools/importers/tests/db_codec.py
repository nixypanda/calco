"""How the backend stores ids, timestamps and numbers in SQLite. The only place in the tooling that converts them."""

from __future__ import annotations

import uuid
from datetime import datetime, timedelta, timezone

_EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)


def to_db_id(value: str) -> bytes:
    return uuid.UUID(value).bytes


def from_db_id(value: bytes) -> str:
    return str(uuid.UUID(bytes=value))


def to_db_ts(value: datetime) -> int:
    return (value - _EPOCH) // timedelta(microseconds=1)


def from_db_ts(value: int) -> datetime:
    return _EPOCH + timedelta(microseconds=value)


def number_text(value: float) -> str:
    return repr(float(value)).removesuffix(".0")
