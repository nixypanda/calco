#!/usr/bin/env python3
"""Literal conversion helpers for the SQLite dev database.

Ids are stored as 16-byte BLOBs and timestamps as signed integer microseconds
since the Unix epoch. These helpers convert between those storage encodings and
human-readable UUID text / RFC 3339 timestamps using exact integer arithmetic.

Timestamp parsing matches the backend's chrono RFC 3339 parser for the parts
that are representable at microsecond precision: the date/time separator may be
``T``, lowercase ``t``, or a single space; the UTC designator may be ``Z`` or
lowercase ``z``; and a leap second (``:60``) is normalized to the following
whole second plus its fractional part (chrono's leap-second interpretation).
Fractional seconds are limited to 1-6 digits because storage is integer
microseconds. Supported forward years are 0001-9999 and reverse conversion is
limited to UTC years 0001-9999; values outside that range are rejected with a
clean error instead of overflowing.
"""

from __future__ import annotations

import re
import sys
from datetime import datetime, timedelta, timezone

_EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)
_UUID_RE = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-"
    r"[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
)
_BLOB_RE = re.compile(r"^[Xx]'([0-9a-fA-F]{32})'$")
_RFC3339_RE = re.compile(
    r"^(?P<year>\d{4})-(?P<month>\d{2})-(?P<day>\d{2})"
    r"[Tt ](?P<hour>\d{2}):(?P<minute>\d{2}):(?P<second>\d{2})"
    r"(?:\.(?P<fraction>\d{1,6}))?"
    r"(?P<zone>[Zz]|[+-]\d{2}:\d{2})$"
)
_INT_RE = re.compile(r"^[+-]?[0-9]+$")


class HelperError(ValueError):
    """Invalid helper input."""


def uuid_to_blob_literal(value: str) -> str:
    if not _UUID_RE.fullmatch(value):
        raise HelperError(f"invalid UUID: {value!r}")
    return "X'" + value.replace("-", "").upper() + "'"


def blob_literal_to_uuid(value: str) -> str:
    match = _BLOB_RE.fullmatch(value)
    if not match:
        raise HelperError(
            "invalid id blob literal: expected X'<32 hex digits>'"
        )
    hex_value = match.group(1).lower()
    return (
        f"{hex_value[0:8]}-{hex_value[8:12]}-{hex_value[12:16]}-"
        f"{hex_value[16:20]}-{hex_value[20:32]}"
    )


def rfc3339_to_micros(value: str) -> int:
    match = _RFC3339_RE.fullmatch(value)
    if not match:
        raise HelperError(
            "invalid RFC 3339 timestamp: expected "
            "YYYY-MM-DDTHH:MM:SS[.ffffff](Z|+HH:MM|-HH:MM) "
            "(T/t/space separator and Z/z UTC designator; years 0001-9999; "
            "1-6 fractional digits)"
        )
    year = int(match.group("year"))
    month = int(match.group("month"))
    day = int(match.group("day"))
    hour = int(match.group("hour"))
    minute = int(match.group("minute"))
    second = int(match.group("second"))
    fraction = match.group("fraction") or ""
    microsecond = int(fraction.ljust(6, "0")) if fraction else 0
    zone = match.group("zone")
    if zone in ("Z", "z"):
        offset = timedelta(0)
    else:
        sign = 1 if zone[0] == "+" else -1
        offset_hours = int(zone[1:3])
        offset_minutes = int(zone[4:6])
        if offset_hours > 23 or offset_minutes > 59:
            raise HelperError(f"invalid RFC 3339 offset: {zone!r}")
        offset = sign * timedelta(
            hours=offset_hours, minutes=offset_minutes
        )
    if second > 60:
        raise HelperError(f"invalid RFC 3339 second: {second:02d}")
    try:
        if second == 60:
            # Match chrono's leap-second handling: normalize :60 to the
            # following whole second (preserving the fractional part).
            base = datetime(
                year, month, day, hour, minute, 59, microsecond,
                tzinfo=timezone(offset),
            )
            local = base + timedelta(microseconds=1_000_000)
        else:
            local = datetime(
                year, month, day, hour, minute, second, microsecond,
                tzinfo=timezone(offset),
            )
        utc = local.astimezone(timezone.utc)
        delta = utc - _EPOCH
    except (ValueError, OverflowError) as exc:
        raise HelperError(
            "invalid or out-of-range RFC 3339 timestamp "
            f"(supported years 0001-9999): {exc}"
        ) from exc
    return (delta.days * 86400 + delta.seconds) * 1_000_000 + delta.microseconds


def micros_to_rfc3339(value: int) -> str:
    try:
        moment = _EPOCH + timedelta(microseconds=value)
    except (OverflowError, ValueError) as exc:
        raise HelperError(
            "timestamp microseconds out of supported range "
            f"(UTC years 0001-9999): {value}"
        ) from exc
    return (
        f"{moment.year:04d}-{moment.month:02d}-{moment.day:02d}"
        f"T{moment.hour:02d}:{moment.minute:02d}:{moment.second:02d}"
        f".{moment.microsecond:06d}Z"
    )


def parse_micros(value: str) -> int:
    if not _INT_RE.fullmatch(value):
        raise HelperError(f"invalid integer microseconds: {value!r}")
    return int(value, 10)


def _run_db_id(args: list[str]) -> str:
    if args and args[0] == "--reverse":
        if len(args) != 2:
            raise HelperError("usage: db-id --reverse \"X'<32 hex>'\"")
        return blob_literal_to_uuid(args[1])
    if len(args) != 1:
        raise HelperError("usage: db-id <uuid> | db-id --reverse \"X'<32 hex>'\"")
    if args[0] == "--reverse":
        raise HelperError("usage: db-id --reverse \"X'<32 hex>'\"")
    return uuid_to_blob_literal(args[0])


def _run_db_ts(args: list[str]) -> str:
    if args and args[0] == "--reverse":
        if len(args) != 2:
            raise HelperError("usage: db-ts --reverse <microseconds>")
        return micros_to_rfc3339(parse_micros(args[1]))
    if len(args) != 1:
        raise HelperError("usage: db-ts <rfc3339> | db-ts --reverse <microseconds>")
    if args[0] == "--reverse":
        raise HelperError("usage: db-ts --reverse <microseconds>")
    return str(rfc3339_to_micros(args[0]))


def main(argv: list[str] | None = None) -> int:
    raw_args = list(sys.argv[1:] if argv is None else argv)
    if not raw_args:
        print("error: missing command (expected id or ts)", file=sys.stderr)
        return 2
    command, args = raw_args[0], raw_args[1:]
    try:
        if command in ("id", "db-id"):
            print(_run_db_id(args))
        elif command in ("ts", "db-ts"):
            print(_run_db_ts(args))
        else:
            raise HelperError(f"unknown helper command: {command!r}")
    except HelperError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
