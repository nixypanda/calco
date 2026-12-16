"""Canonical value rendering and table checksums for SQLite-switch validation.

This module intentionally uses only the Python standard library: the Phase 0
freeze manifest uses it now, and the later PostgreSQL -> SQLite migrator and its
verification report reuse it unchanged.

Table checksums compare EXACT stored values, not the 6-dp wire rendering.
PostgreSQL ``double precision`` and SQLite ``REAL`` are the same IEEE-754
binary64 value, so exact equality is the stronger oracle; wire-format equality
is covered by API snapshots instead.

- :func:`canonical_value` and :func:`canonical_row` use a tagged, collision-free
  encoding in which every value carries its type: ints, floats, strings, bools,
  null, bytes, UUIDs, timestamps, dates, objects, and lists are distinguished.
  Floats use exact ``float.hex`` bits, so ``1.0``, ``"1"`` and ``1`` cannot
  collide; nested JSON numbers keep their type and full binary64 precision.
  NaN and infinities raise. Object keys are sorted; array order is preserved.
  Negative zero is normalized to positive zero before encoding because IEEE
  numeric equality treats ``-0.0 == 0.0`` and database engines are not required
  to preserve the sign of zero; the wire helper also renders negative zero as
  ``"0"``.
- :func:`canonical_row_typed` is the engine adapter used by freeze/migrator
  verification. It takes logical column types ``uuid``, ``timestamp``,
  ``date``, ``float``, ``int``, ``text``, or ``json`` and normalizes both
  engines' native shapes to one form: UUID from ``uuid.UUID`` / string in any
  case or hyphenation / 16 raw bytes; timestamp from an aware ``datetime`` or
  SQLite int microseconds since the Unix epoch; date from ``date`` or a strict
  ``YYYY-MM-DD`` string; JSON from dict/list or JSON text (parsed, rejecting
  invalid JSON); float from float/int (int converted to float only for float
  columns); int from int; text from str. NULL is the null tag for every type.
- :func:`table_checksum` accepts ``column_types`` and encodes each row through
  :func:`canonical_row_typed`. The untyped ``column_types=None`` fallback is
  retained only for compatibility with callers that lack schema metadata; it
  infers tags from Python values and cannot normalize engine-native timestamp
  shapes, so typed callers MUST pass ``column_types`` over raw DB values (never
  pre-rounded wire amounts).
- :func:`canonical_amount` remains the wire-format helper for manifest/report
  display and tests. It enforces the backend ``Amount`` range (finite and
  ``abs <= MAX_ABS``, the Rust ``MAX_ABS`` binary64 constant), routes ints
  through ``float`` and Decimals through ``str`` -> ``float`` like the Rust
  implementation, and matches Rust's shortest-decimal tie rule (Rust rounds an
  exact shortest-decimal midpoint away from zero; Python ``repr`` rounds to
  even, so ties are adjusted before applying the 6-dp half-even wire rounding).
- Timestamps are UTC RFC 3339 with exactly six fractional digits:
  ``YYYY-MM-DDTHH:MM:SS.ffffffZ``. Naive datetimes are rejected rather than
  interpreted in local time.
- Row encodings are canonical compact JSON with sorted object keys and fixed
  separators; rows are sorted before hashing, making checksums row-order
  independent and multiset-sensitive.
"""

from __future__ import annotations

import hashlib
import json
import math
import re
import uuid
from datetime import date, datetime, timedelta, timezone
from decimal import Decimal
from typing import Any, Iterable, Mapping

__all__ = [
    "MAX_ABS",
    "canonical_amount",
    "canonical_row",
    "canonical_row_typed",
    "canonical_timestamp",
    "canonical_uuid",
    "canonical_value",
    "table_checksum",
]

# Largest magnitude the backend Amount may hold: the exact Rust constant
# ``MAX_ABS`` (2^96 - 1 rounded to nearest f64).
MAX_ABS = 7.9228162514264337593543950335e28

_UUID_HYPHENATED = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-"
    r"[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
)
_UUID_RAW_HEX = re.compile(r"^[0-9a-fA-F]{32}$")
_DATE_STRICT = re.compile(r"^\d{4}-\d{2}-\d{2}$")

_LOGICAL_COLUMN_TYPES = frozenset(
    {"uuid", "timestamp", "date", "float", "int", "text", "json"}
)
_MICROS_PER_SECOND = 1_000_000
_EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)


# ─── Amount wire helper ─────────────────────────────────────────────────────


def _increment_digits(digits: list[int]) -> list[int]:
    result = list(digits)
    index = len(result)
    while True:
        if index == 0:
            result.insert(0, 1)
            return result
        index -= 1
        if result[index] == 9:
            result[index] = 0
        else:
            result[index] += 1
            return result


def _trim_trailing_zeros(digits: list[int]) -> None:
    while digits and digits[-1] == 0:
        digits.pop()


def _round_half_even(
    negative: bool,
    digits: list[int],
    point_pos: int,
    dp: int = 6,
) -> tuple[bool, list[int], int]:
    """Round shortest-decimal digits to ``dp`` places, half-to-even.

    ``digits`` are significant decimal digits (no leading/trailing zeros) and
    ``point_pos`` is the decimal position of the first digit, i.e. the value is
    ``digits[0].digits[1..] * 10**(point_pos - 1)``. Mirrors the Rust
    ``rounded_shortest`` algorithm one-for-one.
    """
    if not digits:
        return False, [], 1

    keep_count = point_pos + dp
    if keep_count >= len(digits):
        return negative, list(digits), point_pos
    if keep_count < 0:
        # Even the first significant digit lies below half the last kept unit.
        return False, [], 1

    kept_len = keep_count
    first_dropped = digits[kept_len]
    if first_dropped > 5:
        round_up = True
    elif first_dropped < 5:
        round_up = False
    elif any(digit != 0 for digit in digits[kept_len + 1 :]):
        round_up = True
    else:
        # Exact tie: round to even.
        round_up = kept_len > 0 and digits[kept_len - 1] % 2 == 1

    if not round_up:
        kept = list(digits[:kept_len])
        _trim_trailing_zeros(kept)
        return negative, kept, point_pos

    if kept_len == 0:
        # Rounded up from zero to one unit in the last kept place.
        return negative, [1], 1 - dp

    incremented = _increment_digits(digits[:kept_len])
    overflowed = len(incremented) > kept_len
    _trim_trailing_zeros(incremented)
    if overflowed:
        point_pos += 1
    return negative, incremented, point_pos


def _expand_decimal(negative: bool, digits: list[int], point_pos: int) -> str:
    if not digits:
        return "0"
    digit_text = "".join(str(digit) for digit in digits)
    prefix = "-" if negative else ""
    if point_pos <= 0:
        return f"{prefix}0.{'0' * (-point_pos)}{digit_text}"
    if point_pos >= len(digit_text):
        return f"{prefix}{digit_text}{'0' * (point_pos - len(digit_text))}"
    return f"{prefix}{digit_text[:point_pos]}.{digit_text[point_pos:]}"


def _decimal_from_digits(digits: list[int], point_pos: int) -> Decimal:
    if not digits:
        return Decimal(0)
    return Decimal("".join(str(digit) for digit in digits)).scaleb(
        point_pos - len(digits)
    )


def _shortest_float_decimal(value: float) -> tuple[bool, list[int], int]:
    """Shortest round-trip decimal digits matching Rust's ``{:e}`` formatter.

    Python's ``repr`` emits the shortest decimal string that round-trips to the
    same binary float but breaks exact shortest-decimal ties to even. Rust's
    ``flt2dec`` shortest formatter breaks those ties away from zero (for
    example ``float.fromhex("0x1.30d74fb55d062p+49")``: Python gives
    ``...876.2`` while Rust ``{:e}`` gives ``6.703525801968763e14``). We detect
    the exact midpoint between Python's representation and the next magnitude
    at the same last-digit place and choose the away-from-zero neighbor when it
    round-trips to the same float.
    """
    text = repr(value)
    negative = text.startswith("-")
    if negative:
        text = text[1:]

    if "e" in text or "E" in text:
        mantissa, exponent_text = re.split(r"[eE]", text, maxsplit=1)
        exponent = int(exponent_text)
    else:
        mantissa = text
        exponent = 0

    if "." in mantissa:
        int_part, frac_part = mantissa.split(".", 1)
    else:
        int_part, frac_part = mantissa, ""

    raw_digits = int_part + frac_part
    stripped = raw_digits.lstrip("0")
    if not stripped:
        return False, [], 1
    leading_zeros = len(raw_digits) - len(stripped)
    point_pos = len(int_part) + exponent - leading_zeros
    stripped = stripped.rstrip("0")
    digits = [int(ch) for ch in stripped]

    # Match Rust's shortest-decimal midpoint tie rule (away from zero).
    if digits:
        exact = Decimal.from_float(abs(value))
        current = _decimal_from_digits(digits, point_pos)
        up = _increment_digits(digits)
        up_point_pos = point_pos
        if len(up) > len(digits):
            up_point_pos += 1
        _trim_trailing_zeros(up)
        if up:
            up_value = _decimal_from_digits(up, up_point_pos)
            if exact * 2 == current + up_value and float(up_value) == abs(value):
                return negative, up, up_point_pos

    return negative, digits, point_pos


def canonical_amount(x: float | int | Decimal) -> str:
    """Render an amount using the backend's canonical wire string rule.

    Matches ``backend/src/shared/amount.rs``: finite and ``abs <= MAX_ABS``;
    int inputs convert to f64, Decimal inputs convert via ``str`` to f64; wire
    rounding is half-to-even at 6 dp on the shortest decimal representation.
    """
    if isinstance(x, bool):
        raise TypeError("amount must be a number, not bool")
    if isinstance(x, float):
        value = x
    elif isinstance(x, int):
        try:
            value = float(x)
        except OverflowError as exc:
            raise ValueError(
                f"amount must be finite and within MAX_ABS, got {x!r}"
            ) from exc
    elif isinstance(x, Decimal):
        if not x.is_finite():
            raise ValueError(f"amount must be finite, got {x!r}")
        try:
            value = float(str(x))
        except (OverflowError, ValueError) as exc:
            raise ValueError(f"amount must be a valid finite number, got {x!r}") from exc
    else:
        raise TypeError(
            f"amount must be float, int, or Decimal, got {type(x).__name__}"
        )

    if not math.isfinite(value):
        raise ValueError(f"amount must be finite, got {value!r}")
    if abs(value) > MAX_ABS:
        raise ValueError(
            f"amount magnitude {value!r} exceeds Amount MAX_ABS {MAX_ABS!r}"
        )
    if value == 0.0:
        return "0"

    negative, digits, point_pos = _shortest_float_decimal(value)
    negative, rounded, rounded_point = _round_half_even(
        negative, digits, point_pos, 6
    )
    if not rounded:
        return "0"
    return _expand_decimal(negative, rounded, rounded_point)


# ─── Scalar helpers ─────────────────────────────────────────────────────────


def canonical_timestamp(dt: datetime) -> str:
    """Render an aware datetime as UTC RFC 3339 with microseconds and ``Z``."""
    if not isinstance(dt, datetime):
        raise TypeError(f"timestamp must be datetime, got {type(dt).__name__}")
    if dt.tzinfo is None or dt.utcoffset() is None:
        raise ValueError("timestamp must be timezone-aware; refusing local-time assumption")
    utc = dt.astimezone(timezone.utc)
    return (
        f"{utc.year:04d}-{utc.month:02d}-{utc.day:02d}"
        f"T{utc.hour:02d}:{utc.minute:02d}:{utc.second:02d}.{utc.microsecond:06d}Z"
    )


def canonical_uuid(x: str | bytes | uuid.UUID) -> str:
    """Render a UUID as lowercase hyphenated 8-4-4-4-12.

    ``bytes`` inputs are exactly 16 raw RFC 4122 bytes. Malformed strings,
    wrong-length bytes, and other types raise rather than guessing.
    """
    if isinstance(x, uuid.UUID):
        return str(x).lower()
    if isinstance(x, bytes):
        if len(x) != 16:
            raise ValueError(f"UUID bytes must be exactly 16 bytes, got {len(x)}")
        return str(uuid.UUID(bytes=x)).lower()
    if isinstance(x, str):
        if _UUID_RAW_HEX.fullmatch(x):
            return str(uuid.UUID(hex=x)).lower()
        if _UUID_HYPHENATED.fullmatch(x):
            return str(uuid.UUID(hex=x.replace("-", ""))).lower()
        raise ValueError(f"malformed UUID string: {x!r}")
    if x is None:
        raise TypeError("UUID must not be None")
    raise TypeError(
        f"UUID must be str, 16-byte bytes, or uuid.UUID, got {type(x).__name__}"
    )


def _float_tag(value: float) -> list[Any]:
    if not isinstance(value, float):
        raise TypeError(f"float tag requires float, got {type(value).__name__}")
    if not math.isfinite(value):
        raise ValueError(f"float must be finite, got {value!r}")
    # IEEE numeric equality treats -0.0 and 0.0 as equal; normalize so engines
    # that preserve or drop the sign of zero checksum identically.
    if value == 0.0:
        value = 0.0
    return ["float", float.hex(value)]


def _decimal_tag(value: Decimal) -> list[Any]:
    if not value.is_finite():
        raise ValueError(f"decimal must be finite, got {value!r}")
    if value == 0:
        return ["decimal", "0"]
    normalized = value.normalize()
    text = format(normalized, "f")
    if "." in text:
        text = text.rstrip("0").rstrip(".")
    if text in {"-0", ""}:
        text = "0"
    return ["decimal", text]


def _canonical_date_value(value: date | str) -> str:
    if isinstance(value, datetime):
        raise TypeError("date column requires date or YYYY-MM-DD string, got datetime")
    if isinstance(value, date):
        return value.isoformat()
    if isinstance(value, str):
        if not _DATE_STRICT.fullmatch(value):
            raise ValueError(f"date must be YYYY-MM-DD, got {value!r}")
        try:
            date.fromisoformat(value)
        except ValueError as exc:
            raise ValueError(f"invalid calendar date: {value!r}") from exc
        return value
    raise TypeError(
        f"date must be date or YYYY-MM-DD string, got {type(value).__name__}"
    )


def _canonical_json_scalar_value(parsed: Any) -> Any:
    return canonical_value(parsed)


def canonical_value(v: Any) -> Any:
    """Convert a Python value into a tagged, collision-free JSON-safe value.

    Every type gets its own tag so ``1.0``, ``"1"``, ``1`` and ``true`` are
    distinct; floats encode exact IEEE-754 bits via ``float.hex`` (negative zero
    normalized to positive zero); nested JSON numbers keep type and full
    precision rather than wire 6-dp rounding. Unknown types raise loudly.
    """
    if v is None:
        return ["null"]
    if isinstance(v, bool):
        return ["bool", v]
    if isinstance(v, int):
        return ["int", str(v)]
    if isinstance(v, float):
        return _float_tag(v)
    if isinstance(v, Decimal):
        return _decimal_tag(v)
    if isinstance(v, str):
        return ["str", v]
    if isinstance(v, datetime):
        return ["timestamp", canonical_timestamp(v)]
    if isinstance(v, date):
        return ["date", v.isoformat()]
    if isinstance(v, uuid.UUID):
        return ["uuid", canonical_uuid(v)]
    if isinstance(v, bytes):
        return ["bytes", v.hex()]
    if isinstance(v, dict):
        entries: list[list[Any]] = []
        for key in v:
            if not isinstance(key, str):
                raise TypeError(
                    f"JSON object keys must be strings, got {type(key).__name__}"
                )
        for key in sorted(v):
            entries.append([key, canonical_value(v[key])])
        return ["object", entries]
    if isinstance(v, list):
        return ["list", [canonical_value(item) for item in v]]
    raise TypeError(f"unsupported value type for canonical JSON: {type(v).__name__}")


def canonical_row(row: dict[str, Any]) -> bytes:
    """Encode one row as unambiguous tagged canonical compact JSON."""
    if not isinstance(row, dict):
        raise TypeError(f"row must be a dict, got {type(row).__name__}")
    value = canonical_value(row)
    return json.dumps(
        value,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=False,
        allow_nan=False,
    ).encode("utf-8")


# ─── Engine adapters (PostgreSQL / SQLite native shapes) ───────────────────


def _encode_typed_value(column_type: str, value: Any) -> Any:
    if value is None:
        return ["null"]

    if column_type == "uuid":
        if isinstance(value, uuid.UUID):
            return ["uuid", canonical_uuid(value)]
        if isinstance(value, str):
            return ["uuid", canonical_uuid(value)]
        if isinstance(value, bytes):
            return ["uuid", canonical_uuid(value)]
        raise TypeError(
            f"uuid column value must be UUID/str/16 bytes, got {type(value).__name__}"
        )

    if column_type == "timestamp":
        if isinstance(value, datetime):
            return ["timestamp", canonical_timestamp(value)]
        if isinstance(value, int) and not isinstance(value, bool):
            seconds, micros = divmod(value, _MICROS_PER_SECOND)
            try:
                moment = _EPOCH + timedelta(seconds=seconds, microseconds=micros)
            except (OverflowError, ValueError) as exc:
                raise ValueError(f"timestamp microseconds out of range: {value!r}") from exc
            return ["timestamp", canonical_timestamp(moment)]
        raise TypeError(
            "timestamp column value must be an aware datetime or int microseconds, "
            f"got {type(value).__name__}"
        )

    if column_type == "date":
        return ["date", _canonical_date_value(value)]

    if column_type == "float":
        if isinstance(value, bool):
            raise TypeError("float column value must be float or int, got bool")
        if isinstance(value, (int, float)):
            try:
                number = float(value)
            except OverflowError as exc:
                raise ValueError(f"float column value out of range: {value!r}") from exc
            return _float_tag(number)
        raise TypeError(
            f"float column value must be float or int, got {type(value).__name__}"
        )

    if column_type == "int":
        if isinstance(value, bool) or not isinstance(value, int):
            raise TypeError(
                f"int column value must be int, got {type(value).__name__}"
            )
        return ["int", str(value)]

    if column_type == "text":
        if not isinstance(value, str):
            raise TypeError(
                f"text column value must be str, got {type(value).__name__}"
            )
        return ["str", value]

    if column_type == "json":
        if isinstance(value, str):
            try:
                parsed = json.loads(
                    value,
                    parse_constant=lambda token: (_ for _ in ()).throw(
                        ValueError(f"invalid JSON constant {token!r}")
                    ),
                )
            except json.JSONDecodeError as exc:
                raise ValueError(f"invalid JSON text: {exc}") from exc
            return _canonical_json_scalar_value(parsed)
        if isinstance(value, (dict, list)):
            return _canonical_json_scalar_value(value)
        raise TypeError(
            "json column value must be dict/list or JSON text string, "
            f"got {type(value).__name__}"
        )

    raise ValueError(f"unknown logical column type: {column_type!r}")


def canonical_row_typed(
    row: Mapping[str, Any], column_types: Mapping[str, str]
) -> bytes:
    """Encode one engine row using logical column types to one canonical form.

    ``column_types`` maps every row column to one of ``uuid``, ``timestamp``,
    ``date``, ``float``, ``int``, ``text``, or ``json``. Both PostgreSQL-shaped
    and SQLite-shaped native values normalize to identical bytes.
    """
    if not isinstance(row, Mapping):
        raise TypeError(f"row must be a mapping, got {type(row).__name__}")
    if not isinstance(column_types, Mapping):
        raise TypeError(
            f"column_types must be a mapping, got {type(column_types).__name__}"
        )
    if set(row.keys()) != set(column_types.keys()):
        missing_types = sorted(set(row.keys()) - set(column_types.keys()))
        missing_values = sorted(set(column_types.keys()) - set(row.keys()))
        raise ValueError(
            "row/column_types mismatch: columns without types "
            f"{missing_types}, types without columns {missing_values}"
        )
    entries: list[list[Any]] = []
    for column in sorted(column_types):
        column_type = column_types[column]
        if column_type not in _LOGICAL_COLUMN_TYPES:
            raise ValueError(
                f"unknown logical column type for {column!r}: {column_type!r}"
            )
        entries.append([column, _encode_typed_value(column_type, row[column])])
    payload = ["object", entries]
    return json.dumps(
        payload,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=False,
        allow_nan=False,
    ).encode("utf-8")


def table_checksum(
    rows: Iterable[Mapping[str, Any]],
    column_types: Mapping[str, str] | None = None,
) -> str:
    """SHA-256 hex of sorted canonical row encodings (order-independent).

    Pass ``column_types`` (logical types required by
    :func:`canonical_row_typed`) for freeze/migrator verification over raw DB
    rows. ``column_types=None`` is a legacy untyped fallback for callers
    without schema metadata; it uses :func:`canonical_row` and therefore cannot
    treat engine-native timestamp/uuid shapes as equivalent.
    """
    if column_types is not None:
        encoded_rows = sorted(
            canonical_row_typed(row, column_types) for row in rows
        )
    else:
        encoded_rows = sorted(canonical_row(dict(row)) for row in rows)
    # canonical row output is JSON, which escapes literal newlines, so the
    # newline separator is unambiguous between rows.
    payload = b"\n".join(encoded_rows)
    return hashlib.sha256(payload).hexdigest()
