"""Shared SQLite codec and text-compatibility helpers.

This module is stdlib-only and is the single place allowed to perform
database id/timestamp/float formatting and the importer's text matching
operations (lowercasing, word characters, trigram similarity and ILIKE).

The text and float helpers are deliberate reimplementations of PostgreSQL
16 semantics (pg_trgm 1.6 similarity, per-character lower(), ILIKE and
float8out with extra_float_digits=1). The food-match review keeps those
semantics so its ranking and notes stay identical to the committed golden
baselines. ``pg_oracle_tables.json`` and ``pg_float8_tables.json`` are frozen
behavior-defining data captured once from PostgreSQL 16.15 (docker
postgres:16-alpine, musl); they are no longer regenerated. The hermetic
tests in ``test_text_compat_oracle.py`` and ``test_calco_db.py`` pin this
behavior against ``tools/importers/tests/golden/pg_trgm_oracle.json``.
"""

from __future__ import annotations

import functools
import json
import math
import struct
import uuid
from datetime import UTC, datetime, timedelta
from pathlib import Path

_DATA_DIR = Path(__file__).resolve().parent
with (_DATA_DIR / "pg_oracle_tables.json").open(encoding="utf-8") as _handle:
    _ORACLE_TABLES = json.load(_handle)
with (_DATA_DIR / "pg_float8_tables.json").open(encoding="utf-8") as _handle:
    _FLOAT8_TABLES = json.load(_handle)

_LOWER_OVERRIDES: dict[int, str] = {
    int(codepoint): str(value)
    for codepoint, value in _ORACLE_TABLES["lower_overrides"]
}
_WORD_CHARS: frozenset[int] = frozenset(
    codepoint
    for start, end in _ORACLE_TABLES["word_ranges"]
    for codepoint in range(int(start), int(end) + 1)
)
_DOUBLE_POW5_INV_SPLIT: tuple[tuple[int, int], ...] = tuple(
    (int(first), int(second))
    for first, second in _FLOAT8_TABLES["double_pow5_inv_split"]
)
_DOUBLE_POW5_SPLIT: tuple[tuple[int, int], ...] = tuple(
    (int(first), int(second))
    for first, second in _FLOAT8_TABLES["double_pow5_split"]
)

_EPOCH = datetime(1970, 1, 1, tzinfo=UTC)
_US_PER_SECOND = 1_000_000
_US_PER_DAY = 86_400 * _US_PER_SECOND
_UUID_BYTES_LEN = 16
_UUID_TEXT_LEN = 36
_UUID_HEX_LEN = 32
_TRGM_BYTES_LEN = 3
_DOUBLE_MANTISSA_BITS = 52
_DOUBLE_EXPONENT_BITS = 11
_DOUBLE_BIAS = 1023
_DOUBLE_POW5_INV_BITCOUNT = 122
_DOUBLE_POW5_BITCOUNT = 121
_D2D_POW2_FAST_THRESHOLD = 3
_D2D_POW5_INV_TRAILING_MAX_Q = 21
_D2D_POW5_TRAILING_MAX_Q = 63
_ROUND_HALF = 5
_ROUND_HALF_100 = 50
_FIXED_DISPLAY_EXP_MIN = -4
_FIXED_DISPLAY_EXP_MAX = 15

def _build_legacy_crc32_table() -> tuple[int, ...]:
    table: list[int] = []
    for index in range(256):
        crc = index
        for _ in range(8):
            if crc & 1:
                crc = (crc >> 1) ^ 0xEDB88320
            else:
                crc >>= 1
        table.append(crc & 0xFFFFFFFF)
    return tuple(table)


_LEGACY_CRC32_TABLE = _build_legacy_crc32_table()


def _legacy_crc32(data: bytes) -> bytes:
    """PostgreSQL COMP_LEGACY_CRC32 reduced to pg_trgm's 3 stored bytes."""
    crc = 0xFFFFFFFF
    for byte in data:
        index = ((crc >> 24) ^ byte) & 0xFF
        crc = (_LEGACY_CRC32_TABLE[index] ^ ((crc << 8) & 0xFFFFFFFF)) & 0xFFFFFFFF
    crc ^= 0xFFFFFFFF
    return (crc & 0xFFFFFF).to_bytes(_TRGM_BYTES_LEN, "little")


def to_db_id(value: str) -> bytes:
    """Encode a canonical UUID string as 16 big-endian bytes."""
    if not isinstance(value, str):
        message = f"UUID value must be str, got {type(value).__name__}"
        raise TypeError(message)
    length = len(value)
    if length == _UUID_TEXT_LEN:
        if (
            value[8] != "-"
            or value[13] != "-"
            or value[18] != "-"
            or value[23] != "-"
        ):
            message = f"Invalid UUID string: {value!r}"
            raise ValueError(message)
        hex_part = value.replace("-", "")
    elif length == _UUID_HEX_LEN:
        hex_part = value
    else:
        message = f"Invalid UUID string: {value!r}"
        raise ValueError(message)
    if len(hex_part) != _UUID_HEX_LEN or any(
        ch not in "0123456789abcdefABCDEF" for ch in hex_part
    ):
        message = f"Invalid UUID string: {value!r}"
        raise ValueError(message)
    return uuid.UUID(value).bytes


def from_db_id(value: bytes) -> str:
    """Decode 16 stored UUID bytes as lowercase hyphenated text."""
    if not isinstance(value, bytes):
        message = f"UUID value must be bytes, got {type(value).__name__}"
        raise TypeError(message)
    if len(value) != _UUID_BYTES_LEN:
        message = f"UUID must be 16 bytes, got {len(value)}"
        raise ValueError(message)
    return str(uuid.UUID(bytes=value))


def to_db_ts(value: datetime) -> int:
    """Encode a timezone-aware datetime as signed microseconds since epoch."""
    if not isinstance(value, datetime):
        message = f"Timestamp value must be datetime, got {type(value).__name__}"
        raise TypeError(message)
    if value.tzinfo is None or value.utcoffset() is None:
        message = "Timestamp must be timezone-aware"
        raise ValueError(message)
    utc = value.astimezone(UTC)
    delta = utc - _EPOCH
    return (delta.days * 86400 + delta.seconds) * _US_PER_SECOND + delta.microseconds


def from_db_ts(value: int) -> datetime:
    """Decode signed microseconds since epoch as an aware UTC datetime."""
    if isinstance(value, bool) or not isinstance(value, int):
        message = f"Timestamp value must be int, got {type(value).__name__}"
        raise TypeError(message)
    if value < _TS_MIN_US or value > _TS_MAX_US:
        message = f"Timestamp out of range: {value}"
        raise ValueError(message)
    days, remainder = divmod(value, _US_PER_DAY)
    seconds, micros = divmod(remainder, _US_PER_SECOND)
    return _EPOCH + timedelta(
        days=days,
        seconds=seconds,
        microseconds=micros,
    )


_TS_MIN_US = to_db_ts(datetime.min.replace(tzinfo=UTC))
_TS_MAX_US = to_db_ts(datetime.max.replace(tzinfo=UTC))


def _pow5bits(exp: int) -> int:
    return (((exp * 1217359) >> 19) + 1)


def _log10_pow2(exp: int) -> int:
    return (exp * 78913) >> 18


def _log10_pow5(exp: int) -> int:
    return (exp * 732923) >> 20


def _multiple_of_power_of_5(value: int, power: int) -> bool:
    for _ in range(power):
        value, remainder = divmod(value, 5)
        if remainder != 0:
            return False
    return True


def _multiple_of_power_of_2(value: int, power: int) -> bool:
    return (value & ((1 << power) - 1)) == 0


def _mul_shift(value: int, multiplier: tuple[int, int], shift: int) -> int:
    low = value * multiplier[0]
    high = value * multiplier[1]
    return ((low >> 64) + high) >> (shift - 64)


def _mul_shift_all(
    value: int,
    multiplier: tuple[int, int],
    shift: int,
    mm_shift: int,
) -> tuple[int, int, int]:
    vp = _mul_shift(4 * value + 2, multiplier, shift)
    vm = _mul_shift(4 * value - 1 - mm_shift, multiplier, shift)
    vr = _mul_shift(4 * value, multiplier, shift)
    return vr, vp, vm


def _d2d_small_int(
    ieee_mantissa: int,
    ieee_exponent: int,
) -> tuple[int, int] | None:
    e2 = ieee_exponent - _DOUBLE_BIAS - _DOUBLE_MANTISSA_BITS
    if -_DOUBLE_MANTISSA_BITS <= e2 <= 0:
        mask = (1 << -e2) - 1
        if (ieee_mantissa & mask) == 0:
            m2 = (1 << _DOUBLE_MANTISSA_BITS) | ieee_mantissa
            return (m2 >> -e2, 0)
    return None


def _d2d(ieee_mantissa: int, ieee_exponent: int) -> tuple[int, int]:
    if ieee_exponent == 0:
        e2 = 1 - _DOUBLE_BIAS - _DOUBLE_MANTISSA_BITS - 2
        m2 = ieee_mantissa
    else:
        e2 = ieee_exponent - _DOUBLE_BIAS - _DOUBLE_MANTISSA_BITS - 2
        m2 = (1 << _DOUBLE_MANTISSA_BITS) | ieee_mantissa
    # PostgreSQL defines STRICTLY_SHORTEST 0, so acceptBounds is false.
    accept_bounds = False
    mv = 4 * m2
    mm_shift = 1 if (ieee_mantissa != 0 or ieee_exponent <= 1) else 0
    vm_is_trailing_zeros = False
    vr_is_trailing_zeros = False

    if e2 >= 0:
        q_pow2 = _log10_pow2(e2) - (1 if e2 > _D2D_POW2_FAST_THRESHOLD else 0)
        k = _DOUBLE_POW5_INV_BITCOUNT + _pow5bits(q_pow2) - 1
        shift = -e2 + q_pow2 + k
        e10 = q_pow2
        vr, vp, vm = _mul_shift_all(
            m2,
            _DOUBLE_POW5_INV_SPLIT[q_pow2],
            shift,
            mm_shift,
        )
        if q_pow2 <= _D2D_POW5_INV_TRAILING_MAX_Q:
            mv_mod5 = mv % 5
            if mv_mod5 == 0:
                vr_is_trailing_zeros = _multiple_of_power_of_5(mv, q_pow2)
            elif accept_bounds:
                vm_is_trailing_zeros = _multiple_of_power_of_5(
                    mv - 1 - mm_shift,
                    q_pow2,
                )
            elif _multiple_of_power_of_5(mv + 2, q_pow2):
                vp -= 1
    else:
        q_pow5 = _log10_pow5(-e2) - (1 if -e2 > 1 else 0)
        index = -e2 - q_pow5
        k = _pow5bits(index) - _DOUBLE_POW5_BITCOUNT
        shift = q_pow5 - k
        e10 = q_pow5 + e2
        vr, vp, vm = _mul_shift_all(
            m2,
            _DOUBLE_POW5_SPLIT[index],
            shift,
            mm_shift,
        )
        if q_pow5 <= 1:
            vr_is_trailing_zeros = True
            if accept_bounds:
                vm_is_trailing_zeros = mm_shift == 1
            else:
                vp -= 1
        elif q_pow5 < _D2D_POW5_TRAILING_MAX_Q:
            vr_is_trailing_zeros = _multiple_of_power_of_2(mv, q_pow5 - 1)

    removed = 0
    last_removed_digit = 0
    if vm_is_trailing_zeros or vr_is_trailing_zeros:
        while True:
            vp_div10, _ = divmod(vp, 10)
            vm_div10, vm_mod10 = divmod(vm, 10)
            if vp_div10 <= vm_div10:
                break
            vr_div10, vr_mod10 = divmod(vr, 10)
            vm_is_trailing_zeros = vm_is_trailing_zeros and vm_mod10 == 0
            vr_is_trailing_zeros = vr_is_trailing_zeros and last_removed_digit == 0
            last_removed_digit = vr_mod10
            vr = vr_div10
            vp = vp_div10
            vm = vm_div10
            removed += 1
        if vm_is_trailing_zeros:
            while True:
                vm_div10, vm_mod10 = divmod(vm, 10)
                if vm_mod10 != 0:
                    break
                vp_div10, _ = divmod(vp, 10)
                vr_div10, vr_mod10 = divmod(vr, 10)
                vr_is_trailing_zeros = (
                    vr_is_trailing_zeros and last_removed_digit == 0
                )
                last_removed_digit = vr_mod10
                vr = vr_div10
                vp = vp_div10
                vm = vm_div10
                removed += 1
        if vr_is_trailing_zeros and last_removed_digit == _ROUND_HALF and vr % 2 == 0:
            last_removed_digit = 4
        round_up = (
            (vr == vm and (not accept_bounds or not vm_is_trailing_zeros))
            or last_removed_digit >= _ROUND_HALF
        )
        output = vr + (1 if round_up else 0)
    else:
        round_up = False
        vp_div100, _ = divmod(vp, 100)
        vm_div100, _ = divmod(vm, 100)
        if vp_div100 > vm_div100:
            vr_div100, vr_mod100 = divmod(vr, 100)
            round_up = vr_mod100 >= _ROUND_HALF_100
            vr = vr_div100
            vp = vp_div100
            vm = vm_div100
            removed += 2
        while True:
            vp_div10, _ = divmod(vp, 10)
            vm_div10, _ = divmod(vm, 10)
            if vp_div10 <= vm_div10:
                break
            vr_div10, vr_mod10 = divmod(vr, 10)
            round_up = vr_mod10 >= _ROUND_HALF
            vr = vr_div10
            vp = vp_div10
            vm = vm_div10
            removed += 1
        output = vr + (1 if (vr == vm or round_up) else 0)
    return output, e10 + removed


def _format_float8_shortest(mantissa: int, exponent: int, negative: bool) -> str:
    digits = str(mantissa)
    digit_length = len(digits)
    display_exponent = exponent + digit_length - 1
    prefix = "-" if negative else ""
    if (
        _FIXED_DISPLAY_EXP_MIN <= display_exponent < _FIXED_DISPLAY_EXP_MAX
    ):
        position = digit_length + exponent
        if position <= 0:
            body = "0." + "0" * (-position) + digits
        elif position >= digit_length:
            body = digits + "0" * (position - digit_length)
        else:
            body = digits[:position] + "." + digits[position:]
        return prefix + body
    if exponent == 0:
        while (mantissa & 1) == 0:
            quotient, remainder = divmod(mantissa, 10)
            if remainder != 0:
                break
            mantissa = quotient
            digit_length -= 1
        digits = str(mantissa)
        assert len(digits) == digit_length
    mantissa_text = (
        digits[0] + "." + digits[1:] if len(digits) > 1 else digits
    )
    exponent_sign = "-" if display_exponent < 0 else "+"
    return (
        f"{prefix}{mantissa_text}e{exponent_sign}"
        f"{abs(display_exponent):02d}"
    )


def _double_to_shortest_decimal_buf(number: float) -> str:
    bits = struct.unpack(">Q", struct.pack(">d", number))[0]
    negative = (bits >> (_DOUBLE_MANTISSA_BITS + _DOUBLE_EXPONENT_BITS)) != 0
    ieee_mantissa = bits & ((1 << _DOUBLE_MANTISSA_BITS) - 1)
    ieee_exponent = (bits >> _DOUBLE_MANTISSA_BITS) & (
        (1 << _DOUBLE_EXPONENT_BITS) - 1
    )
    if ieee_exponent == (1 << _DOUBLE_EXPONENT_BITS) - 1:
        message = "non-finite float8 value"
        raise ValueError(message)
    if ieee_exponent == 0 and ieee_mantissa == 0:
        return "-0" if negative else "0"
    small = _d2d_small_int(ieee_mantissa, ieee_exponent)
    if small is not None:
        mantissa, exponent = small
    else:
        mantissa, exponent = _d2d(ieee_mantissa, ieee_exponent)
    return _format_float8_shortest(mantissa, exponent, negative)


def pg_float8_text(value: float | int) -> str:
    """Format a finite binary64 value exactly like PostgreSQL float8out.

    Matches PostgreSQL 16 float8out_internal with extra_float_digits=1
    (Ryu d2s with STRICTLY_SHORTEST=0) on the local musl calibration target.
    """
    if isinstance(value, bool):
        message = "bool is not a float8 value"
        raise ValueError(message)
    if not isinstance(value, (int, float)):
        message = f"value must be int or float, got {type(value).__name__}"
        raise TypeError(message)
    try:
        number = float(value)
    except OverflowError as exc:
        message = f"value cannot be represented as float8: {value!r}"
        raise ValueError(message) from exc
    if not math.isfinite(number):
        message = f"non-finite float8 value: {value!r}"
        raise ValueError(message)
    return _double_to_shortest_decimal_buf(number)


@functools.lru_cache(maxsize=65536)
def pg_lower(text: str) -> str:
    """PostgreSQL simple per-character lowercase."""
    if text.isascii():
        return text.lower()
    result: list[str] = []
    for char in text:
        override = _LOWER_OVERRIDES.get(ord(char))
        if override is not None:
            result.append(override)
        else:
            result.append(char.lower())
    return "".join(result)


def pg_isalnum(ch: str) -> bool:
    """PostgreSQL pg_trgm word-character predicate for one character."""
    if not isinstance(ch, str):
        message = f"character must be str, got {type(ch).__name__}"
        raise TypeError(message)
    if len(ch) != 1:
        return False
    return ord(ch) in _WORD_CHARS


@functools.lru_cache(maxsize=65536)
def pg_trigrams(text: str) -> frozenset[bytes]:
    """PostgreSQL pg_trgm trigram set (lowercased, padded, deduplicated)."""
    trigrams: set[bytes] = set()

    def add_word(word_chars: list[str]) -> None:
        if not word_chars:
            return
        lowered = pg_lower("".join(word_chars))
        padded = "  " + lowered + " "
        for start in range(len(padded) - 2):
            window = padded[start : start + 3]
            encoded = window.encode("utf-8")
            if len(encoded) == _TRGM_BYTES_LEN:
                trigrams.add(encoded)
            else:
                trigrams.add(_legacy_crc32(encoded))

    word: list[str] = []
    for char in text:
        if pg_isalnum(char):
            word.append(char)
        else:
            add_word(word)
            word = []
    add_word(word)
    return frozenset(trigrams)


def pg_similarity(a: str, b: str) -> float:
    """pg_trgm similarity rounded to float32, returned as Python float."""
    trigrams_a = pg_trigrams(a)
    trigrams_b = pg_trigrams(b)
    if not trigrams_a or not trigrams_b:
        return 0.0
    shared = len(trigrams_a & trigrams_b)
    union = len(trigrams_a) + len(trigrams_b) - shared
    raw = shared / union
    return struct.unpack(">f", struct.pack(">f", raw))[0]


def pg_ilike(text: str, pattern: str) -> bool:
    """PostgreSQL ILIKE matching with %, _ and backslash escapes."""
    lowered_text = pg_lower(text)
    lowered_pattern = pg_lower(pattern)
    tokens: list[tuple[str, str | None]] = []
    index = 0
    while index < len(lowered_pattern):
        char = lowered_pattern[index]
        if char == "\\":
            if index + 1 >= len(lowered_pattern):
                message = "LIKE pattern must not end with escape character"
                raise ValueError(message)
            tokens.append(("literal", lowered_pattern[index + 1]))
            index += 2
        elif char == "%":
            tokens.append(("any", None))
            index += 1
        elif char == "_":
            tokens.append(("one", None))
            index += 1
        else:
            tokens.append(("literal", char))
            index += 1

    length = len(lowered_text)
    matches = [False] * (length + 1)
    matches[0] = True
    for kind, literal in tokens:
        if kind == "any":
            seen = False
            next_matches: list[bool] = []
            for value in matches:
                seen = seen or value
                next_matches.append(seen)
            matches = next_matches
        elif kind == "one":
            matches = [False, *matches[:-1]]
        else:
            assert literal is not None
            matches = [False] + [
                matches[index - 1] and lowered_text[index - 1] == literal
                for index in range(1, length + 1)
            ]
    return matches[length]
