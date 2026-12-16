from __future__ import annotations

import sqlite3
from contextlib import contextmanager

import pytest

from checks import schema_parity as sp

NOW = 1_700_000_000_000_000
_UNSET = object()


def B(n: int) -> bytes:
    """Deterministic 16-byte UUID-like blob for test rows."""
    return n.to_bytes(16, "big")


def _insert(conn: sqlite3.Connection, table: str, values: dict[str, object]) -> None:
    columns = ", ".join(values)
    placeholders = ", ".join("?" for _ in values)
    conn.execute(
        f"INSERT INTO {table} ({columns}) VALUES ({placeholders})",
        tuple(values.values()),
    )


def nutrient_id(conn: sqlite3.Connection, code: str = "ENERGY_KCAL") -> bytes:
    row = conn.execute("SELECT id FROM nutrients WHERE code = ?", (code,)).fetchone()
    assert row is not None
    return row[0]


def mk_identity(
    conn: sqlite3.Connection,
    *,
    id: object = B(1),
    username: object = "alice",
    password_hash: object = "hash",
    role: object = "user",
    status: object = "active",
    created_at: object = NOW,
    updated_at: object = NOW,
    session_security_stamp: object = B(90),
) -> None:
    _insert(
        conn,
        "identities",
        {
            "id": id,
            "username": username,
            "password_hash": password_hash,
            "role": role,
            "status": status,
            "created_at": created_at,
            "updated_at": updated_at,
            "session_security_stamp": session_security_stamp,
        },
    )


def mk_user(
    conn: sqlite3.Connection,
    *,
    id: object = B(2),
    identity_id: object = B(1),
    display_name: object = "Alice",
    created_at: object = NOW,
    updated_at: object = NOW,
) -> None:
    _insert(
        conn,
        "user_profiles",
        {
            "id": id,
            "identity_id": identity_id,
            "display_name": display_name,
            "created_at": created_at,
            "updated_at": updated_at,
        },
    )


def mk_session(
    conn: sqlite3.Connection,
    *,
    id: object = B(3),
    identity_id: object = B(1),
    session_token_hash: object = "token-hash",
    created_at: object = NOW,
    last_seen_at: object = NOW,
    expires_at: object = NOW + 1000,
    revoked_at: object = None,
    identity_security_stamp: object = B(91),
) -> None:
    _insert(
        conn,
        "sessions",
        {
            "id": id,
            "identity_id": identity_id,
            "session_token_hash": session_token_hash,
            "created_at": created_at,
            "last_seen_at": last_seen_at,
            "expires_at": expires_at,
            "revoked_at": revoked_at,
            "identity_security_stamp": identity_security_stamp,
        },
    )


def mk_auth_event(
    conn: sqlite3.Connection,
    *,
    id: object = B(4),
    actor_identity_id: object = None,
    target_identity_id: object = None,
    event_type: object = "login",
    metadata: object = "{}",
    created_at: object = NOW,
) -> None:
    _insert(
        conn,
        "auth_audit_events",
        {
            "id": id,
            "actor_identity_id": actor_identity_id,
            "target_identity_id": target_identity_id,
            "event_type": event_type,
            "metadata": metadata,
            "created_at": created_at,
        },
    )


def mk_product(
    conn: sqlite3.Connection,
    *,
    id: object = B(10),
    source: object = "OFF",
    source_id: object = _UNSET,
    user_id: object = None,
    visibility: object = "global",
    barcode: object = None,
    name: object = "Food",
    brand: object = None,
    default_quantity: object = None,
    default_unit: object = None,
    deleted_at: object = None,
    created_at: object = NOW,
    updated_at: object = NOW,
) -> None:
    if source_id is _UNSET:
        source_id = (
            None
            if source == "USER"
            else f"src-{id.hex() if isinstance(id, bytes) else id}"
        )
    _insert(
        conn,
        "products",
        {
            "id": id,
            "source": source,
            "source_id": source_id,
            "user_id": user_id,
            "visibility": visibility,
            "barcode": barcode,
            "name": name,
            "brand": brand,
            "default_quantity": default_quantity,
            "default_unit": default_unit,
            "deleted_at": deleted_at,
            "created_at": created_at,
            "updated_at": updated_at,
        },
    )


def mk_product_nutrient(
    conn: sqlite3.Connection,
    *,
    product_id: object = B(10),
    nutrient: object = _UNSET,
    amount_per_100g: object = 10.0,
    source: object = None,
    confidence: object = None,
    created_at: object = NOW,
    updated_at: object = NOW,
) -> None:
    if nutrient is _UNSET:
        nutrient = nutrient_id(conn)
    _insert(
        conn,
        "product_nutrients",
        {
            "product_id": product_id,
            "nutrient_id": nutrient,
            "amount_per_100g": amount_per_100g,
            "source": source,
            "confidence": confidence,
            "created_at": created_at,
            "updated_at": updated_at,
        },
    )


def mk_product_serving(
    conn: sqlite3.Connection,
    *,
    id: object = B(11),
    product_id: object = B(10),
    unit: object = "serving",
    grams_per_unit: object = 100.0,
    created_at: object = NOW,
    position: object = 0,
) -> None:
    _insert(
        conn,
        "product_servings",
        {
            "id": id,
            "product_id": product_id,
            "unit": unit,
            "grams_per_unit": grams_per_unit,
            "created_at": created_at,
            "position": position,
        },
    )


def mk_product_category(
    conn: sqlite3.Connection,
    *,
    product_id: object = B(10),
    category: object = "dairy",
) -> None:
    _insert(
        conn,
        "product_categories",
        {"product_id": product_id, "category": category},
    )


def mk_food_log(
    conn: sqlite3.Connection,
    *,
    id: object = B(20),
    user_id: object = B(2),
    meal_slot: object = None,
    item_product_id: object = None,
    item_meal_id: object = None,
    quantity: object = 100.0,
    unit: object = "g",
    notes: object = None,
    created_at: object = NOW,
    updated_at: object = NOW,
    item_name: object = "Food",
    item_brand: object = None,
    log_date: object = "2026-12-15",
    device_timezone: object = None,
    idempotency_key: object = None,
    request_fingerprint: object = None,
) -> None:
    _insert(
        conn,
        "food_logs",
        {
            "id": id,
            "user_id": user_id,
            "meal_slot": meal_slot,
            "item_product_id": item_product_id,
            "item_meal_id": item_meal_id,
            "quantity": quantity,
            "unit": unit,
            "notes": notes,
            "created_at": created_at,
            "updated_at": updated_at,
            "item_name": item_name,
            "item_brand": item_brand,
            "log_date": log_date,
            "device_timezone": device_timezone,
            "idempotency_key": idempotency_key,
            "request_fingerprint": request_fingerprint,
        },
    )


def mk_food_log_nutrient(
    conn: sqlite3.Connection,
    *,
    food_log_id: object = B(20),
    nutrient: object = _UNSET,
    amount: object = 10.0,
    unit: object = "g",
) -> None:
    if nutrient is _UNSET:
        nutrient = nutrient_id(conn)
    _insert(
        conn,
        "food_log_nutrients",
        {
            "food_log_id": food_log_id,
            "nutrient_id": nutrient,
            "amount": amount,
            "unit": unit,
        },
    )


def mk_meal(
    conn: sqlite3.Connection,
    *,
    id: object = B(30),
    user_id: object = B(2),
    name: object = "Meal",
    notes: object = None,
    total_quantity_amount: object = None,
    total_quantity_unit: object = None,
    created_at: object = NOW,
    updated_at: object = NOW,
) -> None:
    _insert(
        conn,
        "meals",
        {
            "id": id,
            "user_id": user_id,
            "name": name,
            "notes": notes,
            "total_quantity_amount": total_quantity_amount,
            "total_quantity_unit": total_quantity_unit,
            "created_at": created_at,
            "updated_at": updated_at,
        },
    )


def mk_meal_component(
    conn: sqlite3.Connection,
    *,
    id: object = B(31),
    meal_id: object = B(30),
    component_product_id: object = B(10),
    component_meal_id: object = None,
    quantity: object = 100.0,
    unit: object = "g",
    created_at: object = NOW,
) -> None:
    _insert(
        conn,
        "meal_components",
        {
            "id": id,
            "meal_id": meal_id,
            "component_product_id": component_product_id,
            "component_meal_id": component_meal_id,
            "quantity": quantity,
            "unit": unit,
            "created_at": created_at,
        },
    )


def mk_import(
    conn: sqlite3.Connection,
    *,
    id: object = B(40),
    source: object = "OFF",
    status: object = "pending",
    created_by: object = None,
    created_at: object = NOW,
    committed_at: object = None,
    failed_at: object = None,
    products_created: object = None,
    products_updated: object = None,
    nutrients_written: object = None,
    servings_written: object = None,
    errors_logged: object = None,
) -> None:
    _insert(
        conn,
        "imports",
        {
            "id": id,
            "source": source,
            "status": status,
            "created_by": created_by,
            "created_at": created_at,
            "committed_at": committed_at,
            "failed_at": failed_at,
            "products_created": products_created,
            "products_updated": products_updated,
            "nutrients_written": nutrients_written,
            "servings_written": servings_written,
            "errors_logged": errors_logged,
        },
    )


def mk_staging_product(
    conn: sqlite3.Connection,
    *,
    import_id: object = B(40),
    source: object = "OFF",
    source_id: object = "s1",
    barcode: object = None,
    name: object = "Staged",
    brand: object = None,
    raw_payload: object = None,
    row_number: object = None,
) -> None:
    _insert(
        conn,
        "staging_products",
        {
            "import_id": import_id,
            "source": source,
            "source_id": source_id,
            "barcode": barcode,
            "name": name,
            "brand": brand,
            "raw_payload": raw_payload,
            "row_number": row_number,
        },
    )


def mk_staging_category(
    conn: sqlite3.Connection,
    *,
    import_id: object = B(40),
    source: object = "OFF",
    source_id: object = "s1",
    category: object = "dairy",
) -> None:
    _insert(
        conn,
        "staging_product_categories",
        {
            "import_id": import_id,
            "source": source,
            "source_id": source_id,
            "category": category,
        },
    )


def mk_staging_nutrient(
    conn: sqlite3.Connection,
    *,
    import_id: object = B(40),
    source: object = "OFF",
    source_id: object = "s1",
    nutrient_code: object = "ENERGY_KCAL",
    amount_per_100g: object = 10.0,
    raw_payload: object = None,
    row_number: object = None,
) -> None:
    _insert(
        conn,
        "staging_product_nutrients",
        {
            "import_id": import_id,
            "source": source,
            "source_id": source_id,
            "nutrient_code": nutrient_code,
            "amount_per_100g": amount_per_100g,
            "raw_payload": raw_payload,
            "row_number": row_number,
        },
    )


def mk_staging_serving(
    conn: sqlite3.Connection,
    *,
    import_id: object = B(40),
    source: object = "OFF",
    source_id: object = "s1",
    unit: object = "serving",
    grams_per_unit: object = 100.0,
    raw_payload: object = None,
    row_number: object = None,
) -> None:
    _insert(
        conn,
        "staging_product_servings",
        {
            "import_id": import_id,
            "source": source,
            "source_id": source_id,
            "unit": unit,
            "grams_per_unit": grams_per_unit,
            "raw_payload": raw_payload,
            "row_number": row_number,
        },
    )


def mk_import_error(
    conn: sqlite3.Connection,
    *,
    id: object = B(41),
    import_id: object = B(40),
    row_number: object = None,
    error: object = "bad row",
    raw_payload: object = None,
    created_at: object = NOW,
) -> None:
    _insert(
        conn,
        "import_errors",
        {
            "id": id,
            "import_id": import_id,
            "row_number": row_number,
            "error": error,
            "raw_payload": raw_payload,
            "created_at": created_at,
        },
    )


def mk_goal(
    conn: sqlite3.Connection,
    *,
    id: object = B(50),
    user_id: object = B(2),
    effective_from: object = "2026-01-01",
    calorie_target: object = 2000.0,
    protein_target_g: object = 100.0,
    carbs_target_g: object = 200.0,
    fat_target_g: object = 70.0,
    created_at: object = NOW,
    updated_at: object = NOW,
) -> None:
    _insert(
        conn,
        "goal_target_versions",
        {
            "id": id,
            "user_id": user_id,
            "effective_from": effective_from,
            "calorie_target": calorie_target,
            "protein_target_g": protein_target_g,
            "carbs_target_g": carbs_target_g,
            "fat_target_g": fat_target_g,
            "created_at": created_at,
            "updated_at": updated_at,
        },
    )


def mk_diary_prefs(
    conn: sqlite3.Connection,
    *,
    user_id: object = B(2),
    created_at: object = NOW,
    updated_at: object = NOW,
) -> None:
    _insert(
        conn,
        "diary_preferences",
        {
            "user_id": user_id,
            "created_at": created_at,
            "updated_at": updated_at,
        },
    )


def mk_diary_slot(
    conn: sqlite3.Connection,
    *,
    user_id: object = B(2),
    meal_slot: object = "lunch",
) -> None:
    _insert(
        conn,
        "diary_preference_meal_slots",
        {"user_id": user_id, "meal_slot": meal_slot},
    )


def mk_api_key(
    conn: sqlite3.Connection,
    *,
    id: object = B(60),
    identity_id: object = B(1),
    identity_security_stamp: object = B(90),
    name: object = "key",
    token_hash: object = "token-hash",
    token_hint: object = "hint",
    scope: object = "read",
    created_at: object = NOW,
    last_used_at: object = None,
    expires_at: object = None,
    revoked_at: object = None,
) -> None:
    _insert(
        conn,
        "api_keys",
        {
            "id": id,
            "identity_id": identity_id,
            "identity_security_stamp": identity_security_stamp,
            "name": name,
            "token_hash": token_hash,
            "token_hint": token_hint,
            "scope": scope,
            "created_at": created_at,
            "last_used_at": last_used_at,
            "expires_at": expires_at,
            "revoked_at": revoked_at,
        },
    )


@pytest.fixture
def db(tmp_path):
    path = tmp_path / "calco.db"
    sp.apply_baseline(path)
    conn = sqlite3.connect(path)
    conn.execute("PRAGMA foreign_keys = ON")
    try:
        yield conn
    finally:
        conn.close()


@contextmanager
def raises_integrity(expected: str):
    with pytest.raises(sqlite3.IntegrityError) as excinfo:
        yield
    message = str(excinfo.value)
    assert expected in message, (
        f"expected {expected!r} in IntegrityError {message!r}"
    )


def test_all_tables_strict_reject_text_in_integer_and_blob(db):
    assert db.execute("PRAGMA foreign_keys").fetchone()[0] == 1

    with raises_integrity(
        "cannot store TEXT value in INTEGER column identities.created_at"
    ):
        mk_identity(db, created_at="not-an-integer")
    with raises_integrity("cannot store TEXT value in BLOB column identities.id"):
        mk_identity(db, id="x" * 16)
    with raises_integrity(
        "cannot store TEXT value in BLOB column identities.session_security_stamp"
    ):
        mk_identity(db, session_security_stamp="x" * 16)
    with raises_integrity(
        "cannot store TEXT value in REAL column products.default_quantity"
    ):
        mk_product(db, default_quantity="not-a-real")

    # Wrong-length blobs are rejected by the length CHECK, not accepted.
    with raises_integrity("CHECK constraint failed: uuid_id"):
        mk_identity(db, id=B(5)[:15])
    with raises_integrity("CHECK constraint failed: uuid_id"):
        mk_identity(db, id=B(5) + b"x")

    mk_identity(db, id=B(1), username="valid")
    mk_user(db, id=B(2), identity_id=B(1))


def test_id_length_check_rejects_short_long_and_text(db):
    mk_identity(db, id=B(1), username="alice")
    for bad in (B(2)[:15], B(2) + b"x"):
        with raises_integrity("CHECK constraint failed: uuid_id"):
            mk_user(db, id=bad, identity_id=B(1))
    with raises_integrity("cannot store TEXT value in BLOB column user_profiles.id"):
        mk_user(db, id="x" * 16, identity_id=B(1))

    mk_user(db, id=B(2), identity_id=B(1))
    for bad in (B(20)[:15], B(20) + b"x"):
        with raises_integrity("CHECK constraint failed: uuid_id"):
            mk_food_log(db, id=bad, user_id=B(2))

    # Test the FK child length check with foreign_keys OFF so the row can only
    # fail the uuid_user_id CHECK, not the foreign key.
    path = db.execute("PRAGMA database_list").fetchone()[2]
    db.commit()
    no_fk = sqlite3.connect(path)
    try:
        assert no_fk.execute("PRAGMA foreign_keys").fetchone()[0] == 0
        for bad in (B(20)[:15], B(20) + b"x"):
            with raises_integrity("CHECK constraint failed: uuid_user_id"):
                mk_food_log(no_fk, id=B(21), user_id=bad)
        with raises_integrity(
            "cannot store TEXT value in BLOB column food_logs.user_id"
        ):
            mk_food_log(no_fk, id=B(22), user_id="y" * 16)
    finally:
        no_fk.close()

    with raises_integrity("CHECK constraint failed: uuid_id"):
        mk_food_log(db, id=B(22) + b"x", user_id=B(2))
    mk_food_log(db, id=B(20), user_id=B(2))


def test_timestamp_must_be_positive_integer_micros(db):
    for bad in (0, -1):
        with raises_integrity("CHECK constraint failed: ts_created_at"):
            mk_identity(db, id=B(1), username="alice", created_at=bad)
    with raises_integrity("NOT NULL constraint failed: identities.created_at"):
        mk_identity(db, id=B(1), username="alice", created_at=None)

    mk_identity(db, id=B(1), username="alice")
    for bad in (0, -1):
        with raises_integrity("CHECK constraint failed: ts_expires_at"):
            mk_session(db, id=B(3), expires_at=bad)
    with raises_integrity("NOT NULL constraint failed: sessions.expires_at"):
        mk_session(db, id=B(3), expires_at=None)
    with raises_integrity("CHECK constraint failed: ts_revoked_at"):
        mk_session(db, id=B(4), session_token_hash="t2", revoked_at=0)
    mk_session(db, id=B(3), revoked_at=None)

    mk_product(db, id=B(10), deleted_at=None)
    for bad in (0, -1):
        with raises_integrity("CHECK constraint failed: ts_deleted_at"):
            mk_product(db, id=B(11), deleted_at=bad)
    with raises_integrity("CHECK constraint failed: ts_created_at"):
        mk_product(db, id=B(12), created_at=0)


def test_date_glob_rejects_malformed_dates(db):
    mk_identity(db, id=B(1), username="alice")
    mk_user(db, id=B(2), identity_id=B(1))
    bad_dates = [
        "2026-1-1",
        "2026-12-1",
        "abcd-ef-gh",
        "x2026-12-15",
        "2026-12-15x",
        "2026/12/15",
        "2026-12-15 ",
    ]
    mk_food_log(db, id=B(20), user_id=B(2), log_date="2026-12-15")
    for index, bad_date in enumerate(bad_dates):
        with raises_integrity("CHECK constraint failed: date_log_date"):
            mk_food_log(db, id=B(21 + index), user_id=B(2), log_date=bad_date)

    mk_goal(db, id=B(50), user_id=B(2), effective_from="2026-12-15")
    for index, bad_date in enumerate(bad_dates):
        with raises_integrity("CHECK constraint failed: date_effective_from"):
            mk_goal(
                db,
                id=B(51 + index),
                user_id=B(2),
                effective_from=bad_date,
            )


def test_json_valid_check_rejects_invalid_json(db):
    valid_json = ["{}", '{"a": 1}', "1", '"x"', "null", "[]"]
    invalid_json = ["not json", "{", '{"a": 1} garbage', "[1,]", "true false"]

    for index, value in enumerate(valid_json):
        mk_auth_event(db, id=B(100 + index), metadata=value)
    for index, value in enumerate(invalid_json):
        with raises_integrity("CHECK constraint failed: json_metadata"):
            mk_auth_event(db, id=B(120 + index), metadata=value)

    mk_import(db, id=B(40))
    for index, value in enumerate(valid_json):
        mk_staging_product(
            db,
            import_id=B(40),
            source_id=f"valid-{index}",
            raw_payload=value,
        )
    for index, value in enumerate(invalid_json):
        with raises_integrity("CHECK constraint failed: json_raw_payload"):
            mk_staging_product(
                db,
                import_id=B(40),
                source_id=f"bad-{index}",
                raw_payload=value,
            )
    mk_staging_product(db, import_id=B(40), source_id="null-raw", raw_payload=None)


def test_fingerprint_check_enforces_64_lowercase_hex(db):
    mk_identity(db, id=B(1), username="alice")
    mk_user(db, id=B(2), identity_id=B(1))
    valid = "0123456789abcdef" * 4
    assert len(valid) == 64
    mk_food_log(
        db,
        id=B(20),
        user_id=B(2),
        idempotency_key="k-valid",
        request_fingerprint=valid,
    )

    bad_fingerprints = ["0" * 63, "0" * 65, "A" * 64, "g" * 64, ""]
    for index, fingerprint in enumerate(bad_fingerprints):
        with raises_integrity(
            "CHECK constraint failed: food_logs_request_fingerprint_format"
        ):
            mk_food_log(
                db,
                id=B(21 + index),
                user_id=B(2),
                idempotency_key=f"k-bad-{index}",
                request_fingerprint=fingerprint,
            )

    mk_food_log(db, id=B(30), user_id=B(2), idempotency_key=None, request_fingerprint=None)
    mk_food_log(db, id=B(31), user_id=B(2), idempotency_key="k-null-fp", request_fingerprint=None)


def test_idempotency_fields_check_requires_key_when_fingerprint_present(db):
    mk_identity(db, id=B(1), username="alice")
    mk_user(db, id=B(2), identity_id=B(1))
    fingerprint = "abcdef0123456789" * 4
    with raises_integrity(
        "CHECK constraint failed: food_logs_idempotency_fields"
    ):
        mk_food_log(
            db,
            id=B(20),
            user_id=B(2),
            idempotency_key=None,
            request_fingerprint=fingerprint,
        )
    mk_food_log(db, id=B(21), user_id=B(2), idempotency_key="key-only")
    mk_food_log(db, id=B(22), user_id=B(2), idempotency_key=None)


def test_idempotency_key_length_check(db):
    mk_identity(db, id=B(1), username="alice")
    mk_user(db, id=B(2), identity_id=B(1))
    with raises_integrity(
        "CHECK constraint failed: food_logs_idempotency_key_length"
    ):
        mk_food_log(db, id=B(20), user_id=B(2), idempotency_key="")
    with raises_integrity(
        "CHECK constraint failed: food_logs_idempotency_key_length"
    ):
        mk_food_log(db, id=B(21), user_id=B(2), idempotency_key="k" * 129)
    mk_food_log(db, id=B(22), user_id=B(2), idempotency_key="k")
    mk_food_log(db, id=B(23), user_id=B(2), idempotency_key="k" * 128)
    mk_food_log(db, id=B(24), user_id=B(2), idempotency_key=None)


def test_partial_unique_index_allows_two_nulls_and_rejects_duplicate(db):
    mk_identity(db, id=B(1), username="alice")
    mk_user(db, id=B(2), identity_id=B(1), display_name="Alice")
    mk_identity(db, id=B(3), username="bob")
    mk_user(db, id=B(4), identity_id=B(3), display_name="Bob")

    mk_food_log(db, id=B(20), user_id=B(2), idempotency_key=None)
    mk_food_log(db, id=B(21), user_id=B(2), idempotency_key=None)
    mk_food_log(db, id=B(22), user_id=B(2), idempotency_key="dup-key")
    with raises_integrity(
        "UNIQUE constraint failed: food_logs.user_id, food_logs.idempotency_key"
    ):
        mk_food_log(db, id=B(23), user_id=B(2), idempotency_key="dup-key")
    mk_food_log(db, id=B(24), user_id=B(4), idempotency_key="dup-key")


def test_single_admin_partial_index(db):
    mk_identity(db, id=B(1), username="admin1", role="admin", status="active")
    with raises_integrity("UNIQUE constraint failed: identities.role"):
        mk_identity(db, id=B(2), username="admin2", role="admin", status="disabled")
    mk_identity(db, id=B(3), username="user1", role="user", status="active")
    mk_identity(db, id=B(4), username="user2", role="user", status="disabled")


def test_exactly_one_item_and_meal_component_item_checks(db):
    mk_identity(db, id=B(1), username="alice")
    mk_user(db, id=B(2), identity_id=B(1))
    mk_product(db, id=B(10))
    mk_meal(db, id=B(30), user_id=B(2))
    mk_meal(db, id=B(31), user_id=B(2))

    mk_food_log(db, id=B(20), user_id=B(2))
    mk_food_log(db, id=B(21), user_id=B(2), item_product_id=B(10))
    mk_food_log(db, id=B(22), user_id=B(2), item_meal_id=B(30))
    with raises_integrity("CHECK constraint failed: exactly_one_item"):
        mk_food_log(
            db,
            id=B(23),
            user_id=B(2),
            item_product_id=B(10),
            item_meal_id=B(30),
        )

    mk_meal_component(db, id=B(40), meal_id=B(30), component_product_id=B(10))
    mk_meal_component(
        db,
        id=B(41),
        meal_id=B(30),
        component_product_id=None,
        component_meal_id=B(31),
    )
    with raises_integrity(
        "CHECK constraint failed: meal_components_item_check"
    ):
        mk_meal_component(
            db,
            id=B(42),
            meal_id=B(30),
            component_product_id=B(10),
            component_meal_id=B(31),
        )
    with raises_integrity(
        "CHECK constraint failed: meal_components_item_check"
    ):
        mk_meal_component(
            db,
            id=B(43),
            meal_id=B(30),
            component_product_id=None,
            component_meal_id=None,
        )


def test_origin_consistent_check(db):
    mk_identity(db, id=B(1), username="alice")
    mk_user(db, id=B(2), identity_id=B(1))

    mk_product(db, id=B(10), source="USER", user_id=B(2), source_id=None, barcode=None)
    with raises_integrity(
        "CHECK constraint failed: products_origin_consistent"
    ):
        mk_product(db, id=B(11), source="USER", user_id=None, source_id=None)
    with raises_integrity(
        "CHECK constraint failed: products_origin_consistent"
    ):
        mk_product(db, id=B(12), source="USER", user_id=B(2), source_id="x")
    with raises_integrity(
        "CHECK constraint failed: products_origin_consistent"
    ):
        mk_product(db, id=B(13), source="USER", user_id=B(2), barcode="123")

    for index, source in enumerate(("OFF", "USDA", "IFCT", "INDB")):
        mk_product(
            db,
            id=B(20 + index),
            source=source,
            source_id=f"src-{source}",
            user_id=None,
            barcode="123" if source == "OFF" else None,
        )
        with raises_integrity(
            "CHECK constraint failed: products_origin_consistent"
        ):
            mk_product(
                db,
                id=B(30 + index),
                source=source,
                source_id=f"user-{source}",
                user_id=B(2),
            )
        with raises_integrity(
            "CHECK constraint failed: products_origin_consistent"
        ):
            mk_product(
                db,
                id=B(40 + index),
                source=source,
                source_id=None,
                user_id=None,
            )
        with raises_integrity(
            "CHECK constraint failed: products_origin_consistent"
        ):
            mk_product(
                db,
                id=B(50 + index),
                source=source,
                source_id="",
                user_id=None,
            )
        with raises_integrity(
            "CHECK constraint failed: products_origin_consistent"
        ):
            mk_product(
                db,
                id=B(60 + index),
                source=source,
                source_id="   ",
                user_id=None,
            )


def test_enum_and_numeric_checks_enforced(db):
    mk_identity(db, id=B(1), username="alice")
    mk_user(db, id=B(2), identity_id=B(1))
    mk_diary_prefs(db, user_id=B(2))
    mk_product(db, id=B(10))
    mk_import(db, id=B(40))

    # products_source_known and products_origin_consistent overlap for an
    # unknown source (origin implies source_known); keep all other fields valid
    # and pin the constraint SQLite reports first by declaration order.
    with raises_integrity("CHECK constraint failed: products_source_known"):
        mk_product(
            db,
            id=B(11),
            source="BOGUS",
            source_id="bogus",
            user_id=None,
            barcode=None,
            visibility="global",
        )
    with raises_integrity(
        "CHECK constraint failed: products_visibility_global_only"
    ):
        mk_product(db, id=B(12), source="OFF", source_id="vis", visibility="user_private")
    with raises_integrity(
        "CHECK constraint failed: products_default_quantity_positive"
    ):
        mk_product(db, id=B(13), source="OFF", source_id="dq0", default_quantity=0)
    with raises_integrity(
        "CHECK constraint failed: products_default_quantity_positive"
    ):
        mk_product(db, id=B(14), source="OFF", source_id="dqneg", default_quantity=-1)

    with raises_integrity("CHECK constraint failed: api_keys_scope_check"):
        mk_api_key(db, id=B(60), scope="admin", token_hash="tok-scope")
    mk_api_key(db, id=B(61), scope="read_write", token_hash="tok-good")
    with raises_integrity("CHECK constraint failed: api_keys_name_length"):
        mk_api_key(db, id=B(62), name="", token_hash="tok-empty-name")
    with raises_integrity("CHECK constraint failed: api_keys_name_length"):
        mk_api_key(db, id=B(63), name="n" * 65, token_hash="tok-long-name")
    with raises_integrity(
        "CHECK constraint failed: api_keys_expiry_after_creation"
    ):
        mk_api_key(
            db,
            id=B(64),
            token_hash="tok-expired",
            expires_at=NOW,
        )
    with raises_integrity(
        "CHECK constraint failed: api_keys_expiry_after_creation"
    ):
        mk_api_key(
            db,
            id=B(65),
            token_hash="tok-expired-2",
            expires_at=NOW - 1,
        )
    mk_api_key(db, id=B(66), token_hash="tok-expires", expires_at=NOW + 1)

    mk_diary_slot(db, user_id=B(2), meal_slot="lunch")
    with raises_integrity(
        "CHECK constraint failed: diary_preference_meal_slots_meal_slot_check"
    ):
        mk_diary_slot(db, user_id=B(2), meal_slot="brunch")
    with raises_integrity(
        "CHECK constraint failed: diary_preference_meal_slots_meal_slot_check"
    ):
        mk_diary_slot(db, user_id=B(2), meal_slot="")

    with raises_integrity(
        "CHECK constraint failed: product_nutrients_amount_non_negative"
    ):
        mk_product_nutrient(db, product_id=B(10), amount_per_100g=-1)
    mk_product_nutrient(db, product_id=B(10), amount_per_100g=0)

    with raises_integrity(
        "CHECK constraint failed: product_servings_grams_per_unit_positive"
    ):
        mk_product_serving(db, id=B(70), grams_per_unit=0, unit="zero", position=1)
    with raises_integrity(
        "CHECK constraint failed: product_servings_grams_per_unit_positive"
    ):
        mk_product_serving(db, id=B(71), grams_per_unit=-1, unit="neg", position=2)
    with raises_integrity(
        "CHECK constraint failed: product_servings_position_non_negative"
    ):
        mk_product_serving(db, id=B(72), unit="negpos", position=-1)
    mk_product_serving(db, id=B(73), grams_per_unit=1.5, unit="serving", position=0)

    with raises_integrity(
        "CHECK constraint failed: staging_product_servings_grams_per_unit_positive"
    ):
        mk_staging_serving(db, grams_per_unit=0)

    for index, column in enumerate(
        (
            "products_created",
            "products_updated",
            "nutrients_written",
            "servings_written",
            "errors_logged",
        )
    ):
        with raises_integrity(f"CHECK constraint failed: imports_{column}_check"):
            mk_import(db, id=B(100 + index), **{column: -1})
    mk_import(
        db,
        id=B(110),
        products_created=0,
        products_updated=0,
        nutrients_written=0,
        servings_written=0,
        errors_logged=0,
    )

    with raises_integrity(
        "CHECK constraint failed: product_categories_category_check"
    ):
        mk_product_category(db, product_id=B(10), category="")
    with raises_integrity(
        "CHECK constraint failed: product_categories_category_check"
    ):
        mk_product_category(db, product_id=B(10), category="   ")
    mk_product_category(db, product_id=B(10), category="dairy")

    mk_staging_product(db, import_id=B(40), source_id="s1")
    with raises_integrity(
        "CHECK constraint failed: staging_product_categories_category_check"
    ):
        mk_staging_category(db, import_id=B(40), source_id="s1", category=" ")
    mk_staging_category(db, import_id=B(40), source_id="s1", category="dairy")


def test_fk_on_delete_cascade_and_set_null(db):
    assert db.execute("PRAGMA foreign_keys").fetchone()[0] == 1

    def actions(table: str) -> dict[tuple[str, str], tuple[str, str]]:
        rows = db.execute(f"PRAGMA foreign_key_list({table})").fetchall()
        return {
            (row[3], row[2]): (row[5], row[6])
            for row in rows
        }

    assert actions("meal_components") == {
        ("meal_id", "meals"): ("NO ACTION", "CASCADE"),
        ("component_product_id", "products"): ("NO ACTION", "SET NULL"),
        ("component_meal_id", "meals"): ("NO ACTION", "SET NULL"),
    }
    assert actions("meals")[("user_id", "user_profiles")] == ("NO ACTION", "CASCADE")
    assert actions("goal_target_versions")[("user_id", "user_profiles")] == (
        "NO ACTION",
        "CASCADE",
    )
    assert actions("diary_preferences")[("user_id", "user_profiles")] == (
        "NO ACTION",
        "CASCADE",
    )
    assert actions("diary_preference_meal_slots")[("user_id", "diary_preferences")] == (
        "NO ACTION",
        "CASCADE",
    )
    assert actions("product_nutrients")[("product_id", "products")] == (
        "NO ACTION",
        "CASCADE",
    )
    assert actions("product_categories")[("product_id", "products")] == (
        "NO ACTION",
        "CASCADE",
    )
    assert actions("product_servings")[("product_id", "products")] == (
        "NO ACTION",
        "CASCADE",
    )
    assert actions("sessions")[("identity_id", "identities")] == (
        "NO ACTION",
        "NO ACTION",
    )
    assert actions("food_logs")[("user_id", "user_profiles")] == (
        "NO ACTION",
        "NO ACTION",
    )

    # Delete user profile cascades meals, goals, diary preferences + slots.
    mk_identity(db, id=B(1), username="alice")
    mk_user(db, id=B(2), identity_id=B(1))
    mk_meal(db, id=B(30), user_id=B(2))
    mk_goal(db, id=B(50), user_id=B(2))
    mk_diary_prefs(db, user_id=B(2))
    mk_diary_slot(db, user_id=B(2), meal_slot="lunch")
    mk_diary_slot(db, user_id=B(2), meal_slot="dinner")
    db.execute("DELETE FROM user_profiles WHERE id = ?", (B(2),))
    assert db.execute("SELECT COUNT(*) FROM meals").fetchone()[0] == 0
    assert db.execute("SELECT COUNT(*) FROM goal_target_versions").fetchone()[0] == 0
    assert db.execute("SELECT COUNT(*) FROM diary_preferences").fetchone()[0] == 0
    assert (
        db.execute("SELECT COUNT(*) FROM diary_preference_meal_slots").fetchone()[0]
        == 0
    )

    # Delete product cascades product_nutrients/product_categories/product_servings.
    mk_product(db, id=B(10), source="OFF", source_id="p10")
    mk_product_nutrient(db, product_id=B(10))
    mk_product_category(db, product_id=B(10), category="dairy")
    mk_product_serving(db, id=B(11), product_id=B(10))
    db.execute("DELETE FROM products WHERE id = ?", (B(10),))
    assert db.execute("SELECT COUNT(*) FROM product_nutrients").fetchone()[0] == 0
    assert db.execute("SELECT COUNT(*) FROM product_categories").fetchone()[0] == 0
    assert db.execute("SELECT COUNT(*) FROM product_servings").fetchone()[0] == 0

    # Delete meal cascades its component rows.
    mk_identity(db, id=B(3), username="bob")
    mk_user(db, id=B(4), identity_id=B(3))
    mk_product(db, id=B(12), source="OFF", source_id="p12")
    mk_meal(db, id=B(31), user_id=B(4))
    mk_meal_component(
        db, id=B(40), meal_id=B(31), component_product_id=B(12)
    )
    db.execute("DELETE FROM meals WHERE id = ?", (B(31),))
    assert db.execute("SELECT COUNT(*) FROM meal_components").fetchone()[0] == 0
    assert db.execute("SELECT COUNT(*) FROM products WHERE id = ?", (B(12),)).fetchone()[0] == 1

    # The FK actions are ON DELETE SET NULL, but the XOR item CHECK means a hard
    # delete of the referenced product/meal would leave both columns NULL and is
    # rejected (the same constraint interaction as Postgres). Verify the SET NULL
    # action metadata above and that the deletion is blocked rather than
    # producing an invalid component row.
    mk_meal(db, id=B(32), user_id=B(4))
    mk_meal_component(
        db, id=B(41), meal_id=B(32), component_product_id=B(12)
    )
    with raises_integrity(
        "CHECK constraint failed: meal_components_item_check"
    ):
        db.execute("DELETE FROM products WHERE id = ?", (B(12),))
    assert db.execute("SELECT COUNT(*) FROM meal_components WHERE id = ?", (B(41),)).fetchone()[0] == 1

    mk_meal(db, id=B(33), user_id=B(4))
    mk_meal_component(
        db,
        id=B(42),
        meal_id=B(33),
        component_product_id=None,
        component_meal_id=B(32),
    )
    with raises_integrity(
        "CHECK constraint failed: meal_components_item_check"
    ):
        db.execute("DELETE FROM meals WHERE id = ?", (B(32),))

    # Identity delete is NO ACTION while a session exists.
    mk_identity(db, id=B(5), username="carol")
    mk_session(db, id=B(6), identity_id=B(5), session_token_hash="tok-carol")
    with raises_integrity("FOREIGN KEY constraint failed"):
        db.execute("DELETE FROM identities WHERE id = ?", (B(5),))
    db.execute("DELETE FROM sessions WHERE id = ?", (B(6),))
    db.execute("DELETE FROM identities WHERE id = ?", (B(5),))

    # Import delete cascades staging rows and import_errors.
    mk_import(db, id=B(40))
    mk_staging_product(db, import_id=B(40), source_id="imp")
    mk_staging_category(db, import_id=B(40), source_id="imp", category="dairy")
    mk_staging_nutrient(db, import_id=B(40), source_id="imp")
    mk_staging_serving(db, import_id=B(40), source_id="imp")
    mk_import_error(db, id=B(41), import_id=B(40))
    db.execute("DELETE FROM imports WHERE id = ?", (B(40),))
    for table in (
        "staging_products",
        "staging_product_categories",
        "staging_product_nutrients",
        "staging_product_servings",
        "import_errors",
    ):
        assert db.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] == 0


def test_seed_units_and_nutrients_present(db):
    expected_units = {
        "g",
        "kg",
        "mg",
        "ug",
        "ml",
        "l",
        "serving",
        "piece",
        "packet",
        "cup",
        "tbsp",
        "tsp",
    }
    units = {
        row[0]: (row[1], row[2], row[3])
        for row in db.execute("SELECT code, name, kind, canonical_grams FROM units")
    }
    assert set(units) == expected_units
    assert units["g"] == ("Gram", "mass", 1.0)
    assert units["kg"] == ("Kilogram", "mass", 1000.0)
    assert units["mg"] == ("Milligram", "mass", 0.001)
    assert units["ug"] == ("Microgram", "mass", 0.000001)
    for code in expected_units - {"g", "kg", "mg", "ug"}:
        assert units[code][2] is None

    nutrients = db.execute(
        "SELECT id, code, name, unit, category FROM nutrients ORDER BY code"
    ).fetchall()
    assert len(nutrients) == 26
    codes = {row[1] for row in nutrients}
    assert "ADDED_SUGAR_G" in codes
    assert len(codes) == 26
    ids = [row[0] for row in nutrients]
    assert len(set(ids)) == 26
    assert all(isinstance(value, bytes) and len(value) == 16 for value in ids)
    by_code = {row[1]: row for row in nutrients}
    assert by_code["ENERGY_KCAL"][2:5] == ("Energy", "kcal", "macro")
    assert by_code["ADDED_SUGAR_G"][2:5] == ("Added Sugars", "g", "macro")

    index_sql = db.execute(
        "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'nutrients_code_idx'"
    ).fetchone()
    assert index_sql is not None and "UNIQUE" in index_sql[0].upper()

    with raises_integrity("UNIQUE constraint failed: nutrients.code"):
        db.execute(
            "INSERT INTO nutrients (id, code, name, unit, category, created_at) "
            "VALUES (?, ?, ?, ?, ?, ?)",
            (B(200), "ENERGY_KCAL", "Dup", "kcal", "macro", NOW),
        )
    with raises_integrity("UNIQUE constraint failed: units.code"):
        db.execute(
            "INSERT INTO units (code, name, kind, canonical_grams) VALUES (?, ?, ?, ?)",
            ("g", "Dup", "mass", 1.0),
        )


def test_fresh_baseline_has_no_pg_only_objects(db):
    rows = db.execute(
        "SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL"
    ).fetchall()
    for object_type, name, sql in rows:
        lowered = sql.lower()
        assert "gen_random_uuid" not in lowered
        assert "pg_trgm" not in lowered
        assert "using gin" not in lowered
        assert "trgm" not in name.lower()

    assert db.execute(
        "SELECT COUNT(*) FROM sqlite_master WHERE name = '_sqlx_migrations'"
    ).fetchone()[0] == 0

    tables = [
        row[0]
        for row in db.execute(
            "SELECT name FROM sqlite_master WHERE type = 'table' "
            "AND name NOT LIKE 'sqlite_%'"
        )
    ]
    for table in tables:
        for _cid, name, _type, _notnull, default, _pk in db.execute(
            f"PRAGMA table_info({table})"
        ):
            if name == "id" or name.endswith("_at"):
                assert default is None, f"{table}.{name} has default {default!r}"

    with raises_integrity("NOT NULL constraint failed: identities.id"):
        db.execute(
            "INSERT INTO identities "
            "(username, password_hash, role, status, created_at, updated_at, "
            "session_security_stamp) VALUES (?, ?, ?, ?, ?, ?, ?)",
            ("no-id", "hash", "user", "active", NOW, NOW, B(90)),
        )
