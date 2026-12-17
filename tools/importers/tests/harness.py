"""Harness for the end-to-end importer pipeline test.

Creates throwaway SQLite databases under temporary directories, boots the
backend against them, drives the real importer CLIs, and captures a canonical
logical snapshot of the result.

Run inside the project dev shell so ``sqlx``, ``cargo`` and ``uv`` are on PATH
(``just test-importers-e2e``).
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
IMPORTERS_DIR = REPO_ROOT / "tools" / "importers"
DATA_SOURCES_DIR = IMPORTERS_DIR / "data-sources"
PERSONAL_DIR = IMPORTERS_DIR / "personal-data"
FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"
GOLDEN_DIR = Path(__file__).resolve().parent / "golden"
SQLITE_MIGRATIONS_DIR = REPO_ROOT / "backend" / "migrations" / "sqlite"

sys.path.insert(0, str(PERSONAL_DIR / "src"))

from calco_db import from_db_id, from_db_ts, pg_float8_text, to_db_id  # noqa: E402

BACKEND_BINARY = REPO_ROOT / "backend" / "target" / "debug" / "calco-backend"
COOKIE_NAME = "calco_session"
BACKEND_PORT_FORBIDDEN = 3001


class HarnessError(RuntimeError):
    """Raised when the harness cannot set up or drive the pipeline."""


def _env(**overrides: str) -> dict[str, str]:
    env = dict(os.environ)
    env.update(overrides)
    return env


def run(
    cmd: list[str],
    *,
    env: dict[str, str] | None = None,
    cwd: Path = REPO_ROOT,
    check: bool = True,
) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        cmd,
        cwd=str(cwd),
        env=env or dict(os.environ),
        text=True,
        capture_output=True,
    )
    if check and result.returncode != 0:
        raise HarnessError(
            f"command failed ({result.returncode}): {' '.join(cmd)}\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    return result


def _sqlite_path(database_url: str) -> Path:
    if database_url.startswith("sqlite://"):
        raw = database_url[len("sqlite://") :]
    elif database_url.startswith("sqlite:"):
        raw = database_url[len("sqlite:") :]
    else:
        raw = database_url
    raw = raw.split("?", 1)[0].split("#", 1)[0]
    path = Path(raw)
    if not path.is_file():
        raise HarnessError(f"SQLite database file not found: {path}")
    return path


def open_readonly(database_url: str) -> sqlite3.Connection:
    path = _sqlite_path(database_url)
    connection = sqlite3.connect(
        f"{path.resolve().as_uri()}?mode=ro",
        uri=True,
        timeout=5.0,
    )
    connection.execute("PRAGMA query_only = ON")
    return connection


def fetch_rows(
    database_url: str,
    sql: str,
    params: tuple[object, ...] = (),
) -> list[tuple[object, ...]]:
    """Run a parameterized read-only query against a SQLite database."""
    connection = open_readonly(database_url)
    try:
        return connection.execute(sql, params).fetchall()
    except sqlite3.Error as exc:
        raise HarnessError(f"SQLite query failed: {exc}") from exc
    finally:
        connection.close()


def free_port() -> int:
    while True:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
            sock.bind(("127.0.0.1", 0))
            port = int(sock.getsockname()[1])
        if port != BACKEND_PORT_FORBIDDEN:
            return port


class FreshSQLiteDatabase:
    """A throwaway SQLite file created for (and deleted after) one test run."""

    def __init__(self, label: str) -> None:
        self.label = label
        self.path: Path | None = None
        self.url = ""
        self._tmpdir: tempfile.TemporaryDirectory[str] | None = None

    def __enter__(self) -> "FreshSQLiteDatabase":
        tmpdir = tempfile.TemporaryDirectory(prefix=f"calco-e2e-{self.label}-")
        try:
            self.path = Path(tmpdir.name) / "calco.db"
            # sqlx-cli's SQLite backend requires the database file to exist.
            self.path.touch()
            self.url = f"sqlite://{self.path}"
            run(
                [
                    "sqlx",
                    "migrate",
                    "run",
                    "--source",
                    str(SQLITE_MIGRATIONS_DIR),
                    "--database-url",
                    self.url,
                ]
            )
        except Exception:
            tmpdir.cleanup()
            raise
        self._tmpdir = tmpdir
        return self

    def __exit__(self, *exc: object) -> None:
        if self._tmpdir is not None:
            self._tmpdir.cleanup()
            self._tmpdir = None


def http_json(
    method: str,
    url: str,
    *,
    cookie: str | None = None,
    payload: object | None = None,
) -> tuple[int, object, str | None]:
    data = json.dumps(payload).encode() if payload is not None else None
    request = urllib.request.Request(url, data=data, method=method)
    request.add_header("Accept", "application/json")
    if data is not None:
        request.add_header("Content-Type", "application/json")
    if cookie is not None:
        request.add_header("Cookie", f"{COOKIE_NAME}={cookie}")
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            body = response.read().decode()
            session = _session_from_headers(response.headers.get_all("Set-Cookie") or [])
            return response.status, (json.loads(body) if body else None), session
    except urllib.error.HTTPError as error:
        body = error.read().decode()
        return error.code, body, None


def _session_from_headers(headers: list[str]) -> str | None:
    for header in headers:
        first = header.split(";", 1)[0].strip()
        if first.startswith(f"{COOKIE_NAME}="):
            return first[len(COOKIE_NAME) + 1 :]
    return None


class Backend:
    """Builds once with the SQLite engine, then runs against a fresh database."""

    def __init__(self, database_url: str) -> None:
        self.database_url = database_url
        self.port = free_port()
        self.process: subprocess.Popen[bytes] | None = None
        self.admin_cookie: str | None = None
        self.user_cookie: str | None = None
        self._log_path: Path | None = None

    @property
    def api_url(self) -> str:
        return f"http://127.0.0.1:{self.port}/api"

    def __enter__(self) -> "Backend":
        run(
            [
                "cargo",
                "build",
                "--locked",
                "--manifest-path",
                str(REPO_ROOT / "backend" / "Cargo.toml"),
                "--no-default-features",
                "--features",
                "engine-sqlite",
            ]
        )
        fd, log_name = tempfile.mkstemp(prefix="calco-e2e-backend-", suffix=".log")
        os.close(fd)
        self._log_path = Path(log_name)
        self._log = self._log_path.open("wb")
        try:
            self.process = subprocess.Popen(
                [str(BACKEND_BINARY)],
                cwd=str(REPO_ROOT),
                env=_env(
                    DATABASE_URL=self.database_url,
                    APP_HOST="127.0.0.1",
                    APP_PORT=str(self.port),
                    SESSION_COOKIE_SECURE="false",
                ),
                stdout=self._log,
                stderr=subprocess.STDOUT,
            )
            self._wait_until_ready(self._log_path)
            self._bootstrap_credentials()
        except BaseException:
            self._cleanup()
            raise
        return self

    def _wait_until_ready(self, log_path: Path) -> None:
        deadline = time.time() + 60
        while time.time() < deadline:
            if self.process is not None and self.process.poll() is not None:
                raise HarnessError(
                    f"backend exited early; see {log_path}:\n"
                    f"{log_path.read_text(errors='replace')[-2000:]}"
                )
            try:
                status, _body, _session = http_json(
                    "GET", f"{self.api_url}/auth/bootstrap/status"
                )
                if status == 200:
                    return
            except OSError:
                pass
            time.sleep(0.25)
        raise HarnessError(f"backend did not become ready; see {log_path}")

    def _bootstrap_credentials(self) -> None:
        status, _body, session = http_json(
            "POST",
            f"{self.api_url}/auth/bootstrap/admin",
            payload={"username": "admin", "password": "adminpass123"},
        )
        if status != 201 or session is None:
            raise HarnessError(f"admin bootstrap failed: {status}")
        self.admin_cookie = session

        status, body, _session = http_json(
            "POST",
            f"{self.api_url}/admin/users",
            cookie=self.admin_cookie,
            payload={
                "username": "me",
                "display_name": "me",
                "initial_password": "calco-import-test",
            },
        )
        if status != 201:
            raise HarnessError(f"user creation failed: {status} {body}")

        status, _body, session = http_json(
            "POST",
            f"{self.api_url}/auth/login",
            payload={"username": "me", "password": "calco-import-test"},
        )
        if status != 200 or session is None:
            raise HarnessError(f"user login failed: {status}")
        self.user_cookie = session

    def _cleanup(self) -> None:
        if self.process is not None:
            if self.process.poll() is None:
                self.process.terminate()
                try:
                    self.process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    self.process.wait()
            self.process = None
        if getattr(self, "_log", None) is not None:
            self._log.close()
            self._log = None
        if self._log_path is not None:
            self._log_path.unlink(missing_ok=True)
            self._log_path = None

    def __exit__(self, *exc: object) -> None:
        self._cleanup()


def _uv(project: Path, args: list[str]) -> list[str]:
    return ["uv", "run", "--project", str(project), *args]


def run_catalog_import(backend: Backend, work_dir: Path) -> None:
    """Copy fixtures, merge sources, and upload the merged catalog."""
    processed_dir = work_dir / "processed"
    processed_dir.mkdir(parents=True, exist_ok=True)
    for source in sorted((FIXTURES_DIR / "catalog" / "processed").glob("*.jsonl")):
        shutil.copy(source, processed_dir / source.name)

    assert backend.admin_cookie is not None
    env = _env(
        CALCO_DATA_DIR=str(work_dir),
        CALCO_API_URL=backend.api_url,
        CALCO_SESSION_TOKEN=backend.admin_cookie,
    )
    run(_uv(DATA_SOURCES_DIR, ["calco-import", "merge"]), env=env)
    run(_uv(DATA_SOURCES_DIR, ["calco-import", "upload", "merged"]), env=env)


def run_personal_import(backend: Backend, work_dir: Path) -> None:
    """Run the MFP serving review, matching, food creation, and history import."""
    step8 = work_dir / "step-8-out-canonicalize_food_descriptions.csv"
    step9 = work_dir / "step-9-out-serving-review.csv"
    step10 = work_dir / "step-10-out-food-match-review.csv"
    foods_to_create = work_dir / "foods_to_create.jsonl"
    empty_review = work_dir / "empty-review.csv"

    shutil.copy(
        FIXTURES_DIR / "personal" / "step-8-out-canonicalize_food_descriptions.csv",
        step8,
    )
    empty_review.write_text("")

    assert backend.user_cookie is not None
    run(
        _uv(
            PERSONAL_DIR,
            [
                "python",
                "generate_serving_review.py",
                "--input",
                str(step8),
                "--output",
                str(step9),
                "--existing-review",
                str(FIXTURES_DIR / "personal" / "existing-step-9-review.csv"),
            ],
        ),
        cwd=PERSONAL_DIR,
    )
    run(
        _uv(
            PERSONAL_DIR,
            [
                "python",
                "generate_food_match_review.py",
                "--input",
                str(step9),
                "--output",
                str(step10),
                "--existing-review",
                str(empty_review),
                "--matches-jsonl",
                str(work_dir / "existing_food_matches.jsonl"),
                "--database-url",
                backend.database_url,
                "--no-barcode-hints",
            ],
        ),
        cwd=PERSONAL_DIR,
    )
    run(
        _uv(
            PERSONAL_DIR,
            [
                "python",
                "generate_foods_to_create.py",
                "--input",
                str(step10),
                "--output",
                str(foods_to_create),
                "--selection",
                "all-unmatched",
            ],
        ),
        cwd=PERSONAL_DIR,
    )
    run(
        _uv(
            PERSONAL_DIR,
            [
                "python",
                "create_foods.py",
                "--api-url",
                f"http://127.0.0.1:{backend.port}",
                "--visibility",
                "private",
                "--input",
                str(foods_to_create),
                "--review-csv",
                str(step10),
                "--session-token",
                backend.user_cookie,
            ],
        ),
        cwd=PERSONAL_DIR,
    )
    run(
        _uv(
            PERSONAL_DIR,
            [
                "python",
                "import_history.py",
                "--api-url",
                f"http://127.0.0.1:{backend.port}",
                "--history-csv",
                str(step8),
                "--review-csv",
                str(step10),
                "--session-token",
                backend.user_cookie,
            ],
        ),
        cwd=PERSONAL_DIR,
    )


_SNAPSHOT_QUERIES = (
    "SELECT source||'|'||source_id||'|'||name||'|'||coalesce(brand,'')||'|'||"
    "coalesce(barcode,'')||'|'||"
    "coalesce((SELECT string_agg(pc.category, ',' ORDER BY pc.category) "
    "FROM product_categories pc WHERE pc.product_id = products.id), '')||'|'||"
    "coalesce(default_quantity::text,'')||'|'||coalesce(default_unit,'') "
    "FROM products WHERE deleted_at IS NULL ORDER BY source, source_id",
    "SELECT p.source||'|'||p.source_id||'|'||n.code||'|'||pn.amount_per_100g::text "
    "FROM product_nutrients pn JOIN products p ON p.id = pn.product_id "
    "JOIN nutrients n ON n.id = pn.nutrient_id "
    "ORDER BY p.source, p.source_id, n.code",
    "SELECT p.source||'|'||p.source_id||'|'||ps.unit||'|'||ps.grams_per_unit::text "
    "FROM product_servings ps JOIN products p ON p.id = ps.product_id "
    "ORDER BY p.source, p.source_id, ps.unit",
    "SELECT log_date::text||'|'||coalesce(meal_slot,'')||'|'||item_name||'|'||"
    "coalesce(item_brand,'')||'|'||quantity::text||'|'||unit||'|'||coalesce(notes,'') "
    "FROM food_logs ORDER BY log_date, meal_slot, item_name, quantity, unit, notes",
    "SELECT l.log_date::text||'|'||l.item_name||'|'||coalesce(l.notes,'')||'|'||"
    "n.code||'|'||ln.amount::text||'|'||ln.unit "
    "FROM food_log_nutrients ln JOIN food_logs l ON l.id = ln.food_log_id "
    "JOIN nutrients n ON n.id = ln.nutrient_id "
    "ORDER BY l.log_date, l.item_name, l.notes, n.code",
)


_SNAPSHOT_SECTION_NAMES = (
    "products",
    "product_nutrients",
    "servings",
    "food_logs",
    "log_nutrients",
)


def _text_key(value: object) -> tuple[int, str]:
    return (1, "") if value is None else (0, str(value))


def _number_key(value: object) -> tuple[int, float]:
    return (1, 0.0) if value is None else (0, float(value))


def _snapshot_products(database_url: str) -> list[str]:
    products = fetch_rows(
        database_url,
        "SELECT id, source, source_id, name, brand, barcode, "
        "default_quantity, default_unit FROM products WHERE deleted_at IS NULL",
    )
    category_rows = fetch_rows(
        database_url,
        "SELECT product_id, category FROM product_categories",
    )
    categories_by_product: dict[object, list[str]] = {}
    for product_id, category in category_rows:
        if category is None:
            continue
        categories_by_product.setdefault(product_id, []).append(str(category))
    ordered: list[
        tuple[
            tuple[int, str, int, str],
            tuple[object, object, object, object, object, object, object, object],
        ]
    ] = []
    for row in products:
        product_id, source, source_id, name, brand, barcode, quantity, unit = row
        if source is None or source_id is None or name is None:
            continue
        ordered.append(
            (
                _text_key(source) + _text_key(source_id),
                row,
            )
        )
    ordered.sort(key=lambda item: item[0])
    lines: list[str] = []
    for _key, row in ordered:
        product_id, source, source_id, name, brand, barcode, quantity, unit = row
        categories = sorted(categories_by_product.get(product_id, []))
        lines.append(
            "|".join(
                [
                    str(source),
                    str(source_id),
                    str(name),
                    "" if brand is None else str(brand),
                    "" if barcode is None else str(barcode),
                    ",".join(categories),
                    "" if quantity is None else pg_float8_text(quantity),
                    "" if unit is None else str(unit),
                ]
            )
        )
    return lines


def _snapshot_product_nutrients(database_url: str) -> list[str]:
    rows = fetch_rows(
        database_url,
        "SELECT p.source, p.source_id, n.code, pn.amount_per_100g "
        "FROM product_nutrients pn "
        "JOIN products p ON p.id = pn.product_id "
        "JOIN nutrients n ON n.id = pn.nutrient_id",
    )
    kept: list[
        tuple[
            tuple[int, str, int, str, int, str],
            tuple[object, object, object, object],
        ]
    ] = []
    for source, source_id, code, amount in rows:
        if source is None or source_id is None or code is None or amount is None:
            continue
        key = (
            _text_key(source)
            + _text_key(source_id)
            + _text_key(code)
        )
        kept.append((key, (source, source_id, code, amount)))
    kept.sort(key=lambda item: item[0])
    return [
        "|".join(
            [
                str(source),
                str(source_id),
                str(code),
                pg_float8_text(amount),
            ]
        )
        for _key, (source, source_id, code, amount) in kept
    ]


def _snapshot_servings(database_url: str) -> list[str]:
    rows = fetch_rows(
        database_url,
        "SELECT p.source, p.source_id, ps.unit, ps.grams_per_unit "
        "FROM product_servings ps JOIN products p ON p.id = ps.product_id",
    )
    kept: list[
        tuple[
            tuple[int, str, int, str, int, str],
            tuple[object, object, object, object],
        ]
    ] = []
    for source, source_id, unit, grams in rows:
        if source is None or source_id is None or unit is None or grams is None:
            continue
        key = _text_key(source) + _text_key(source_id) + _text_key(unit)
        kept.append((key, (source, source_id, unit, grams)))
    kept.sort(key=lambda item: item[0])
    return [
        "|".join(
            [
                str(source),
                str(source_id),
                str(unit),
                pg_float8_text(grams),
            ]
        )
        for _key, (source, source_id, unit, grams) in kept
    ]


def _snapshot_food_logs(database_url: str) -> list[str]:
    rows = fetch_rows(
        database_url,
        "SELECT log_date, meal_slot, item_name, item_brand, quantity, unit, notes "
        "FROM food_logs",
    )
    kept: list[
        tuple[
            tuple[
                int,
                str,
                int,
                str,
                int,
                str,
                int,
                float,
                int,
                str,
                int,
                str,
            ],
            tuple[object, object, object, object, object, object, object],
        ]
    ] = []
    for row in rows:
        log_date, meal_slot, item_name, item_brand, quantity, unit, notes = row
        if (
            log_date is None
            or item_name is None
            or quantity is None
            or unit is None
        ):
            continue
        key = (
            _text_key(log_date)
            + _text_key(meal_slot)
            + _text_key(item_name)
            + _number_key(quantity)
            + _text_key(unit)
            + _text_key(notes)
        )
        kept.append((key, row))
    kept.sort(key=lambda item: item[0])
    lines: list[str] = []
    for _key, row in kept:
        log_date, meal_slot, item_name, item_brand, quantity, unit, notes = row
        lines.append(
            "|".join(
                [
                    str(log_date),
                    "" if meal_slot is None else str(meal_slot),
                    str(item_name),
                    "" if item_brand is None else str(item_brand),
                    pg_float8_text(quantity),
                    str(unit),
                    "" if notes is None else str(notes),
                ]
            )
        )
    return lines


def _snapshot_log_nutrients(database_url: str) -> list[str]:
    rows = fetch_rows(
        database_url,
        "SELECT l.log_date, l.item_name, l.notes, n.code, ln.amount, ln.unit "
        "FROM food_log_nutrients ln "
        "JOIN food_logs l ON l.id = ln.food_log_id "
        "JOIN nutrients n ON n.id = ln.nutrient_id",
    )
    kept: list[
        tuple[
            tuple[int, str, int, str, int, str, int, str],
            tuple[object, object, object, object, object, object],
        ]
    ] = []
    for log_date, item_name, notes, code, amount, unit in rows:
        if (
            log_date is None
            or item_name is None
            or code is None
            or amount is None
            or unit is None
        ):
            continue
        key = (
            _text_key(log_date)
            + _text_key(item_name)
            + _text_key(notes)
            + _text_key(code)
        )
        kept.append((key, (log_date, item_name, notes, code, amount, unit)))
    kept.sort(key=lambda item: item[0])
    lines: list[str] = []
    for _key, (log_date, item_name, notes, code, amount, unit) in kept:
        lines.append(
            "|".join(
                [
                    str(log_date),
                    str(item_name),
                    "" if notes is None else str(notes),
                    str(code),
                    pg_float8_text(amount),
                    str(unit),
                ]
            )
        )
    return lines


_SNAPSHOT_SECTIONS = {
    "products": _snapshot_products,
    "product_nutrients": _snapshot_product_nutrients,
    "servings": _snapshot_servings,
    "food_logs": _snapshot_food_logs,
    "log_nutrients": _snapshot_log_nutrients,
}


def snapshot(database_url: str) -> str:
    """Return a deterministic, UUID-independent digest of the imported state."""
    lines: list[str] = []
    for query, name in zip(_SNAPSHOT_QUERIES, _SNAPSHOT_SECTION_NAMES):
        lines.append(f"-- {query}")
        lines.extend(_SNAPSHOT_SECTIONS[name](database_url))
    joined = "\n".join(lines)
    digest = hashlib.sha256(joined.encode()).hexdigest()
    return f"{digest}\n{joined}"


def format_db_timestamp(value: int) -> str:
    """Format a stored microsecond timestamp as UTC RFC3339 with 6 digits/Z."""
    return from_db_ts(value).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def seeded_nutrient_diagnostics(database_url: str) -> tuple[str, str]:
    rows = fetch_rows(
        database_url,
        "SELECT id, created_at FROM nutrients WHERE code = ?",
        ("ENERGY_KCAL",),
    )
    if len(rows) != 1:
        raise HarnessError(f"expected one seeded ENERGY_KCAL nutrient, got {rows!r}")
    nutrient_id = rows[0][0]
    created_at = rows[0][1]
    if not isinstance(nutrient_id, bytes) or not isinstance(created_at, int):
        raise HarnessError("unexpected seeded nutrient storage types")
    id_text = from_db_id(nutrient_id)
    ts_text = format_db_timestamp(created_at)
    if id_text != "a0495ff1-13dc-5f34-bf05-f542e23dd568":
        raise HarnessError(f"unexpected seeded nutrient id: {id_text}")
    if ts_text != "2026-01-01T00:00:00.000000Z":
        raise HarnessError(f"unexpected seeded nutrient timestamp: {ts_text}")
    return id_text, ts_text


def product_reference_map(database_url: str) -> dict[str, str]:
    """Map canonical product UUID text to a deterministic catalog reference."""
    rows = fetch_rows(
        database_url,
        "SELECT id, source, source_id, name FROM products",
    )
    references: dict[str, str] = {}
    reference_owners: dict[str, str] = {}
    for product_id, source, source_id, name in rows:
        if not isinstance(product_id, bytes):
            raise HarnessError("unexpected product id storage type")
        id_text = from_db_id(product_id)
        if id_text in references:
            message = f"duplicate product id in reference map: {id_text}"
            raise HarnessError(message)
        reference = (
            f"{source}:{source_id}" if source_id else f"{source}:{name}"
        )
        if reference in reference_owners:
            message = (
                f"product reference map is not injective: {reference!r} "
                f"belongs to {reference_owners[reference]} and {id_text}"
            )
            raise HarnessError(message)
        reference_owners[reference] = id_text
        references[id_text] = reference
    return references


def canonical_product_reference(product_id: str, references: dict[str, str]) -> str:
    canonical = from_db_id(to_db_id(product_id))
    reference = references.get(canonical)
    if reference is None:
        raise HarnessError(f"product id has no catalog reference: {canonical}")
    return reference
