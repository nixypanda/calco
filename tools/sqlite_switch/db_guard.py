"""Strict database URL guards for Phase 0 validation tooling (stdlib only).

libpq accepts query parameters such as ``?dbname=calco`` that override the
database named in the URL path. Every tool therefore rejects URLs with any
query string/fragment, keyword DSNs, malformed paths, and non-allowlisted
validation targets before connecting.
"""

from __future__ import annotations

import re
import urllib.parse

__all__ = [
    "DbGuardError",
    "DEV_DATABASE",
    "maintenance_url",
    "require_dev_source",
    "require_migration_source",
    "require_validation_backend",
    "require_validation_target",
]

VALIDATION_DATABASE = "calco_validation"
DEV_DATABASE = "calco"
_SAFE_DB_NAME = re.compile(r"^[a-z0-9_]+$")
_ALLOWED_SCHEMES = ("postgres", "postgresql")


class DbGuardError(ValueError):
    """Refused database URL (invalid shape or forbidden target)."""


def _parse_strict(url: str) -> tuple[urllib.parse.SplitResult, str]:
    if not isinstance(url, str) or not url:
        raise DbGuardError("db_guard: database URL must be a non-empty string")
    if url != url.strip() or any(ch.isspace() for ch in url):
        raise DbGuardError("db_guard: database URL must not contain whitespace")
    if "?" in url or "#" in url:
        raise DbGuardError(
            "db_guard: database URL must not include a query string or fragment"
        )
    if "://" not in url:
        raise DbGuardError(
            "db_guard: keyword DSNs are not accepted; use a postgres:// URL"
        )
    try:
        parts = urllib.parse.urlsplit(url)
    except ValueError as exc:
        raise DbGuardError(f"db_guard: malformed database URL: {exc}") from exc
    if parts.scheme not in _ALLOWED_SCHEMES:
        raise DbGuardError(
            f"db_guard: unsupported database URL scheme {parts.scheme!r}; "
            "expected postgres:// or postgresql://"
        )
    if parts.query or parts.fragment:
        raise DbGuardError(
            "db_guard: database URL must not include a query string or fragment"
        )
    if not parts.netloc or not parts.hostname:
        raise DbGuardError("db_guard: database URL must include a host")
    try:
        _ = parts.port
    except ValueError as exc:
        raise DbGuardError(f"db_guard: invalid database URL port: {exc}") from exc
    # Validate the raw path before any percent-decoding: reject trailing
    # slashes, uppercase, encoded bytes, and multi-segment paths.
    if not parts.path.startswith("/") or not _SAFE_DB_NAME.fullmatch(parts.path[1:]):
        raise DbGuardError(
            f"db_guard: database path must be '/' followed by [a-z0-9_]+, "
            f"got {parts.path!r}"
        )
    db_name = parts.path[1:]
    return parts, db_name


def require_validation_target(url: str) -> str:
    """Validate a write target URL; allowlist exactly ``calco_validation``."""
    _parts, db_name = _parse_strict(url)
    if db_name != VALIDATION_DATABASE:
        raise DbGuardError(
            f"db_guard: refusing database {db_name!r}; writes are only allowed "
            f"against {VALIDATION_DATABASE!r} (forbidden/unknown target)"
        )
    return db_name


def require_dev_source(url: str) -> str:
    """Validate the read-only catalog source URL with the same strict parsing."""
    _parts, db_name = _parse_strict(url)
    return db_name


def require_migration_source(
    url: str, *, allow_source_database: str | None = None
) -> str:
    """Validate a read-only Postgres migration source URL.

    Only ``calco_validation`` is allowed by default. Production/cutover restores
    must opt in explicitly with ``allow_source_database=<name>``. The developer
    database ``calco`` is never accepted, even if someone tries to allowlist it.
    """
    _parts, db_name = _parse_strict(url)
    if db_name == DEV_DATABASE:
        raise DbGuardError(
            "db_guard: refusing dev database 'calco' as a migration source"
        )
    if allow_source_database is not None:
        if (
            not isinstance(allow_source_database, str)
            or not _SAFE_DB_NAME.fullmatch(allow_source_database)
        ):
            raise DbGuardError(
                "db_guard: --allow-source-database must be a lowercase "
                "[a-z0-9_]+ database name"
            )
        if allow_source_database == DEV_DATABASE:
            raise DbGuardError(
                "db_guard: dev database 'calco' may never be an allowed "
                "migration source"
            )
    if db_name == VALIDATION_DATABASE:
        return db_name
    if allow_source_database is not None and db_name == allow_source_database:
        return db_name
    raise DbGuardError(
        f"db_guard: refusing migration source database {db_name!r}; only "
        f"{VALIDATION_DATABASE!r} is allowed by default (pass "
        "--allow-source-database=<name> for an explicit cutover source)"
    )


def maintenance_url(url: str) -> str:
    """Return a URL with the same host/credentials and database ``postgres``."""
    parts, _db_name = _parse_strict(url)
    return urllib.parse.urlunsplit(
        (parts.scheme, parts.netloc, "/postgres", "", "")
    )


def require_validation_backend(url: str) -> str:
    """Validate the validation backend base URL and return it normalized.

    Only plain http URLs on loopback (``127.0.0.1`` or ``localhost``) with an
    explicit port other than the dev backend's 3001 are accepted. No userinfo,
    path, query string, or fragment is allowed.
    """
    if not isinstance(url, str) or not url:
        raise DbGuardError("db_guard: backend URL must be a non-empty string")
    if url != url.strip() or any(ch.isspace() for ch in url):
        raise DbGuardError("db_guard: backend URL must not contain whitespace")
    if "?" in url or "#" in url:
        raise DbGuardError("db_guard: backend URL must not include a query string or fragment")
    if "://" not in url:
        raise DbGuardError("db_guard: backend URL must be an http:// URL")
    try:
        parts = urllib.parse.urlsplit(url)
    except ValueError as exc:
        raise DbGuardError(f"db_guard: malformed backend URL: {exc}") from exc
    if parts.scheme != "http":
        raise DbGuardError(
            f"db_guard: unsupported backend URL scheme {parts.scheme!r}; expected http://"
        )
    if parts.username is not None or parts.password is not None:
        raise DbGuardError("db_guard: backend URL must not include userinfo")
    if parts.path != "":
        raise DbGuardError("db_guard: backend URL must not include a path")
    if parts.query or parts.fragment:
        raise DbGuardError("db_guard: backend URL must not include a query string or fragment")
    if not parts.netloc:
        raise DbGuardError("db_guard: backend URL must include host and port")
    try:
        port = parts.port
    except ValueError as exc:
        raise DbGuardError(f"db_guard: invalid backend URL port: {exc}") from exc
    host = parts.hostname
    if host not in ("127.0.0.1", "localhost"):
        raise DbGuardError(
            f"db_guard: validation backend host must be 127.0.0.1 or localhost, got {host!r}"
        )
    if port is None:
        raise DbGuardError("db_guard: backend URL must include an explicit port")
    if port == 3001:
        raise DbGuardError("db_guard: refusing port 3001 (developer backend)")
    return f"http://{host}:{port}"
