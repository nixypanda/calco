"""Strict URL guard tests: no libpq query/fragment/keyword bypasses."""

from __future__ import annotations

import pytest

import db_guard
from db_guard import (
    DbGuardError,
    maintenance_url,
    require_dev_source,
    require_validation_backend,
    require_validation_target,
)


def test_require_validation_target_accepts_canonical_urls() -> None:
    assert (
        require_validation_target(
            "postgres://calco:calco@localhost:5432/calco_validation"
        )
        == "calco_validation"
    )
    assert (
        require_validation_target(
            "postgresql://calco:calco@127.0.0.1:5432/calco_validation"
        )
        == "calco_validation"
    )


@pytest.mark.parametrize(
    "url",
    [
        "postgres://calco:calco@localhost:5432/calco_validation?dbname=calco",
        "postgres://calco:calco@localhost:5432/calco_validation?x=y",
        "postgres://calco:calco@localhost:5432/calco_validation#frag",
        "postgres://calco:calco@localhost:5432/calco_validation?",
        "postgres://calco:calco@localhost:5432/calco_validation#",
        "postgresql://",
        "postgres://",
        "postgres://calco:calco@localhost:5432/calco_validation/",
        "postgres://calco:calco@localhost:5432/CALCO",
        "postgres://calco:calco@localhost:5432/CALCO_VALIDATION",
        "postgres://calco:calco@localhost:5432/cal%63o",
        "postgres://calco:calco@localhost:5432/calco",
        "postgres://calco:calco@localhost:5432/other_db",
        "postgres://calco:calco@localhost:5432/calco_validation/extra",
        "dbname=calco host=localhost port=5432",
        "postgres://calco:calco@localhost:5432/calco_validation\n",
        "postgres://[::1/calco_validation",
        "sqlite:///calco_validation",
    ],
)
def test_require_validation_target_rejects_invalid_and_bypass_urls(url: str) -> None:
    with pytest.raises(DbGuardError):
        require_validation_target(url)


def test_require_dev_source_accepts_valid_and_rejects_strict_shape_errors() -> None:
    assert require_dev_source("postgres://calco:calco@localhost:5432/calco") == "calco"
    assert (
        require_dev_source("postgresql://calco:calco@localhost:5432/calco")
        == "calco"
    )
    for url in (
        "postgres://calco:calco@localhost:5432/calco?dbname=calco_validation",
        "postgres://calco:calco@localhost:5432/calco?x=y",
        "postgres://calco:calco@localhost:5432/calco#frag",
        "postgresql://",
        "postgres://calco:calco@localhost:5432/calco/",
        "postgres://calco:calco@localhost:5432/CALCO",
        "postgres://calco:calco@localhost:5432/cal%63o",
        "dbname=calco host=localhost port=5432",
    ):
        with pytest.raises(DbGuardError):
            require_dev_source(url)


def test_maintenance_url_preserves_credentials_and_replaces_database() -> None:
    assert (
        maintenance_url("postgres://user:p%40ss@db.example:5433/calco_validation")
        == "postgres://user:p%40ss@db.example:5433/postgres"
    )
    for url in (
        "postgres://localhost:5432/calco_validation?dbname=calco",
        "postgres://localhost:5432/calco_validation#frag",
        "dbname=calco_validation",
    ):
        with pytest.raises(DbGuardError):
            maintenance_url(url)


def test_require_validation_backend_accepts_loopback_http_only() -> None:
    assert (
        require_validation_backend("http://127.0.0.1:3101")
        == "http://127.0.0.1:3101"
    )
    assert (
        require_validation_backend("http://localhost:3101") == "http://localhost:3101"
    )
    assert (
        require_validation_backend("http://127.0.0.1:4101")
        == "http://127.0.0.1:4101"
    )


@pytest.mark.parametrize(
    "url",
    [
        "http://127.0.0.1:3001",
        "http://localhost:3001",
        "http://127.0.0.1",
        "http://localhost",
        "http://127.0.0.1:3101/",
        "http://127.0.0.1:3101/api",
        "http://127.0.0.1:3101?x=y",
        "http://127.0.0.1:3101#frag",
        "https://127.0.0.1:3101",
        "http://evil.example:3101",
        "http://0.0.0.0:3101",
        "http://user@127.0.0.1:3101",
        "http://user:pass@localhost:3101",
        "http://[::1]:3101",
        "http://[::1:3101",
        "http://127.0.0.1:notaport",
        "127.0.0.1:3101",
        "",
    ],
)
def test_require_validation_backend_rejects_unsafe_urls(url: str) -> None:
    with pytest.raises(DbGuardError):
        require_validation_backend(url)
