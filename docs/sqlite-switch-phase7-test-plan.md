# SQLite switch Phase 7 — Python tooling test plan

Scope: port the Python import tooling and its end-to-end harness from
PostgreSQL to SQLite (plan §5). No backend production changes. The importer
pipeline and food-match review must produce **identical logical results** to
today's PostgreSQL implementation.

Hard rules for implementation and review:

- Never connect to or write the dev/production database `calco`.
- PostgreSQL is read-only and only `calco_validation` may be queried, with
  `default_transaction_read_only=on`, for oracle/parity checks.
- No backend may bind port 3001. The harness uses a free loopback port.
- The e2e harness uses throwaway SQLite files under a temporary directory; it
  must never touch `data/calco.db` or any developer database.
- Run commands inside the project shell: `nix develop -c ...`.

## Fixed decisions

1. **Parity oracle:** the PG pipeline output captured **before any code
   change** is the golden baseline. The SQLite pipeline must match it
   byte-for-byte for snapshots and exactly for canonicalized match decisions.
2. **Fuzzy matching is a pg_trgm-exact port, not rapidfuzz.** Measurements
   below show rapidfuzz metrics are not numerically or threshold-equivalent to
   `pg_trgm`. `rapidfuzz` stays only in `tools/importers/data-sources` (where it
   already implements merge scoring, unrelated to pg_trgm).
3. **Shared codec/compat module:** `tools/importers/personal-data/src/calco_db.py`
   (stdlib only), imported by the personal-data tooling, tests, and harness via
   `PERSONAL_DIR / "src"` on `sys.path`. Single place for UUID/timestamp/float
   formatting and PostgreSQL text/trigram compatibility.
4. **Golden baseline files** are committed under
   `tools/importers/tests/golden/`:
   - `pipeline_snapshot.txt` — exact output of `snapshot()` from the current
     PG harness (`<sha256>\n-- ...` including all header comment lines and
     trailing newline).
   - `food_match_review.jsonl` — canonicalized final step-10 rows from the
     same PG run: all non-id columns preserved; every id column replaced by a
     deterministic reference (`matched_food_name`/`created_food_name` or
     `source:source_id`) after asserting the id is a valid UUID. Include the
     `existing_food_matches.jsonl` decisions in the same canonical file (or a
     sibling `existing_food_matches.jsonl`).
   - `pg_trgm_oracle.json` — frozen similarity/lower/ILIKE/float8 oracle
     vectors captured read-only from `calco_validation` (live oracle test must
     also be run; see §4/§5).
   Capture these with the **unchanged** importer code and existing PG harness
   before editing tooling. Include the commit hash and `calco_validation` PG
   version/pg_trgm version in a short provenance comment/JSON field.

---

## 1. Postgres dependency inventory

`psycopg` is not used anywhere in the repository. `tools/sqlite_switch/**` is
Postgres-facing Phase 0–6/9 tooling (migrator, validation oracle, API snapshot)
and is intentionally **not** ported in Phase 7; it is removed in cleanup §10.

### 1.1 Files to port

| Location | Postgres dependency | Becomes |
|---|---|---|
| `tools/importers/tests/harness.py:1-8` | Docstring requires `psql`/`sqlx`/PG | SQLite temp files, `sqlx migrate` for `migrations/sqlite`, `cargo` + `uv` only |
| `tools/importers/tests/harness.py:17,21` | `subprocess`, `uuid` for DB name | `subprocess` still used for CLI/backend; `sqlite3`, `tempfile`; no `uuid` DB naming |
| `tools/importers/tests/harness.py:30,68` | `DEFAULT_PG_URL`, `CALCO_TEST_PG_URL` maintenance DB | Removed; no maintenance connection/URL |
| `tools/importers/tests/harness.py:67-85` | `_database_url`, `_psql`, `query` shell out to `psql -A -t` | `sqlite3` read helper / fetch-functions against temp SQLite path; parameterized SQL; no `psql` |
| `tools/importers/tests/harness.py:94-137` | `FreshDatabase`: `psql CREATE DATABASE`, `sqlx migrate --source migrations/postgres`, `psql DROP DATABASE ... WITH (FORCE)` | `FreshSQLiteDatabase`: temp dir + empty `calco.db` file (touch it; sqlx-cli sqlite fails on missing file), `sqlx migrate run --source backend/migrations/sqlite --database-url sqlite:///abs/path.db`, cleanup temp dir (including `-wal`/`-shm`) |
| `tools/importers/tests/harness.py:187,194` | `cargo build` defaults to engine-postgres; passes `DATABASE_URL` | Build `--locked --no-default-features --features engine-sqlite`; pass `sqlite:///...` URL; keep free loopback port (`!= 3001`) |
| `tools/importers/tests/harness.py:334-336` | passes `backend.database_url` to step-10 CLI | Same argument is now a SQLite URL/path consumed by the SQLite repository |
| `tools/importers/tests/harness.py:397-419` | 5 snapshot SQL queries: `string_agg(pc.category, ',' ORDER BY pc.category)` (400), `default_quantity::text` (402), `pn.amount_per_100g::text` (404), `ps.grams_per_unit::text` (408), `log_date::text`, `quantity::text` (411-412), `ln.amount::text` (414-415), PG `ORDER BY` NULLS-LAST and implicit text casts | Fetch typed rows with `sqlite3`, format in Python: join categories sorted; amounts via `calco_db.pg_float8_text`; dates already TEXT; implement PG order explicitly including NULLS LAST. **Keep the exact original PG SQL strings as `-- {query}` header lines** so snapshot bytes stay identical |
| `tools/importers/tests/harness.py:422-430` | `snapshot()` shells out to `psql` per query | Pure Python over SQLite; same digest/joined-text format; human-readable id/ts rendering via `calco_db.from_db_id`/`from_db_ts` wherever ids/timestamps are surfaced |
| `tools/importers/tests/test_import_pipeline.py:11` | Docstring requires Postgres | Updated: SQLite temp files, Rust toolchain, `uv`, no Postgres |
| `tools/importers/tests/test_import_pipeline.py:22-29,37-59` | Imports `FreshDatabase`/`query`; drives it twice | Uses temp SQLite harness; keeps idempotence + two-fresh-DB determinism; adds golden byte-equality assertions |
| `tools/importers/tests/test_import_pipeline.py:64-67` | `SELECT count(*)::text FROM products ...` | `sqlite3` `SELECT count(*)`, format `str(int)` → `"7"` |
| `tools/importers/tests/test_import_pipeline.py:71-75` | `ps.unit||'|'||round(ps.grams_per_unit)::int::text` | SQLite select `(unit, grams_per_unit)`, Python rounding/int formatting preserving `"cup|150"`, `"serving|100"` |
| `tools/importers/tests/test_import_pipeline.py:80-84` | `string_agg(pc.category, ',' ORDER BY pc.category)` | SQLite rows + Python `','.join(sorted(categories))` → `["dairy"]` |
| `tools/importers/tests/test_import_pipeline.py:88-96` | `count(*)::text` and barcode selects | SQLite queries + Python formatting; same expected values |
| `tools/importers/tests/test_import_pipeline.py:100-113` | `round(...)::int::text`, `count(*)::text||'|'||round(coalesce(sum(quantity),0))::int::text` | SQLite aggregate + Python int formatting; same expected `"serving|200"`, `"1|120"` |
| `tools/importers/personal-data/src/steps/generate_food_match_review.py:9,14` | `subprocess` (psql), `urlparse` | Remove subprocess; use `sqlite3`; tiny SQLite URL/path parser |
| `tools/importers/personal-data/src/steps/generate_food_match_review.py:22,177,278` | `NUTRIENT_CODE_SQL` + `n.code = ANY(ARRAY['...'])` | Parameterized `IN (?,?,?,?)` or Python filter on macro codes; order nutrients by `n.code` |
| `tools/importers/personal-data/src/steps/generate_food_match_review.py:47,879-880` | `DEFAULT_DATABASE_URL = "postgresql://..."`, `DATABASE_URL` fallback | Default SQLite dev path/URL (repo `data/calco.db` or `sqlite://...` per §6), `DATABASE_URL` override; reject non-SQLite URL clearly; never create missing file |
| `tools/importers/personal-data/src/steps/generate_food_match_review.py:141-221` | `PsqlCatalogRepository`; `p.id::text` (161); `json_agg(json_build_object(...) ORDER BY n.code)` (166-178); servings `json_agg(... ORDER BY ps.unit)` (179-189); `psql --csv` subprocess (197-214); error text `psql barcode lookup failed` (218); `_parse_psql_candidates` (220) | SQLite repository: select product row + nutrients/servings rows; `id` BLOB → `from_db_id`; assemble `ProductCandidate`; apply PG-compatible decimal conversions (§4.3); parameterized barcode; SQLite error messages; remove psql parser |
| `tools/importers/personal-data/src/steps/generate_food_match_review.py:223-320` | `_search_once`: `GREATEST(similarity(lower(p.name),...), similarity(lower(coalesce(brand,'')),...))` (236-239); `lower(p.name) % lower(normalized)` threshold (244); `ILIKE` WHERE (245-246); `similarity(...) >= 0.18` (247); rank `CASE` with `lower`/`ILIKE` prefix/contains (249-259); outer `c.id::text` (262); `json_agg`/`ANY` (267-290); `psql` subprocess (295-314); error text (318) | SQLite repository: Python `pg_similarity` + `pg_ilike` + `pg_lower` (§4/§5); preserve 0.3/0.18 thresholds, rank order, inner `LIMIT 25`, outer `ORDER BY sim DESC, lower(name)`; deterministic tie-breaker; fetch nutrients/servings only for the selected top candidates; remove psql |
| `tools/importers/personal-data/src/steps/generate_food_match_review.py:323-362,365-381` | `_parse_psql_candidates` parses psql CSV + JSON; comment says psql renders float8 shortest text | Remove psql CSV parser; keep `_to_decimal` (accepts exponent forms, rejects non-finite/blank) and move float-text formatting into `calco_db.pg_float8_text`; repository builds `ProductCandidate` directly |
| `tools/importers/personal-data/src/steps/generate_food_match_review.py:978-979` | `database_url_db_name` used in psql errors | Replace with SQLite path/name error helper (no PG URL parsing) |
| `tools/importers/personal-data/generate_food_match_review.py:34-37` | CLI default/help says "Postgres connection string" | SQLite database path/URL help/default; `--no-barcode-hints` unchanged |
| `tools/importers/personal-data/src/test_generate_food_match_review.py:19` | imports `_parse_psql_candidates` | Import new repository/helper functions; SQLite fixture tests |
| `tools/importers/personal-data/src/test_generate_food_match_review.py:781-850` | `Float8PsqlParsingTests` psql CSV/float8 parsing tests | Keep `_to_decimal` exponent/non-finite cases; replace CSV parser test with `pg_float8_text`/SQLite amount parity tests (integer-valued floats, `1e15`, `1e-06`, `1e20`, tie value) |

### 1.2 Postgres-era verification scripts/tests to remove

Per plan §5, archive/remove Part 1 migration verification tooling now that
Part 1 is complete (git history keeps it; `verify_array_backfill.py` was
already deleted at `d08bbabe`):

| Location | Dependency / action |
|---|---|
| `tools/verify_float8_migration.py` (lines 8,13,16,20,66-67,117,120-141,146-172,210-220,241,321-323,332-333,360-365) | Whole file is psql/Postgres-specific (`information_schema`, `CREATE SCHEMA`, `::numeric`, `::text`, `psql`, `DATABASE_URL` PG default) — delete |
| `tools/tests/test_verify_float8_migration.py` (lines 3-11,36,39-66,69-77,89-175) | Creates/drops PG databases, psql schema, tests script — delete (and remove empty `tools/tests/` / stale `__pycache__`) |
| `justfile:309-311` | `test-verify-tools` recipe references deleted test — delete recipe |
| `docs/imports.md:292-310` | E2E prerequisites mention PostgreSQL/`psql`/`sqlx`/`CALCO_TEST_PG_URL` wrap-up — update to SQLite/temp files/no Postgres; update `docs/personal-data-import.md:53-62` step-3 docs for SQLite default/`--database-url` help |

Do **not** delete `tools/sqlite_switch/**`.

### 1.3 Retained Postgres-facing tooling (out of scope; inventory)

These stay unchanged in Phase 7 and are removed/archived in §10 cleanup
(migrator stays through cutover §7/§9):

- `tools/sqlite_switch/pgtools.py:50-160` — `psql` invocation, readonly env,
  `json_agg(row_to_json)` at 158.
- `tools/sqlite_switch/db_guard.py:27,37,45-54,97,134,150` — Postgres URL
  guards/allowlists (safety; keep).
- `tools/sqlite_switch/freeze.py:46-47,52-54,76-79,130-132,206,263,293,313,377-380`
  — PG URLs, `information_schema`, `json_agg`/`row_to_json`, `SHOW
  server_version`, `pg_dump`/`pg_restore`.
- `tools/sqlite_switch/load.py:28,36-83,102-103` — drop/create DB,
  `pg_restore`, `ANALYZE`.
- `tools/sqlite_switch/migrate.py:4,53-60,99,421-457,513-553,716-775,844-884,921,996-1006,1057`
  — read-only psql/COPY snapshot, COPY escaping, `information_schema`,
  `::text`, `extract(epoch ... )::bigint`, `row_to_json` oracle.
- `tools/sqlite_switch/seed_fake_year.py:1619,1839-1881,2101-2156,2406-2424,2509-2562`
  — `DATABASE_URL`, psql backdating/analyze/reset/copy global catalog.
- `tools/sqlite_switch/api_snapshot.py:71,1486-1507` — `pgtools` import,
  read-only `pg_query_scalar` barcode preflight.
- `tools/sqlite_switch/checks/schema_parity.py:41,730-741,793-798,1155` —
  PG URL, `information_schema`, `json_agg`/`json_build_object`, `::text`.
- `tools/sqlite_switch/checks/phase0_acceptance.py:46-55,183,199,273,359-372,484,542,712,802,872,981,1044,1117,1311,1380,1458,1496`
  — psql/readonly queries, `json_agg`, `row_to_json`, casts, URL guards.
- `tools/sqlite_switch/checks/phase6_after.py:69,77-78,687,7655` —
  `pgtools`/`run_psql`, PG URLs.
- `tools/sqlite_switch/tests/test_api_snapshot.py:911-940`,
  `test_db_guard.py` (PG URL guard tests), `test_migrate_converters.py:1-...`,
  `test_migration_layout.py`, `test_phase6_mutations.py`,
  `test_phase6_unit.py:140,176` — retained with the validation tooling.

### 1.4 Verified no Postgres dependency (do not touch)

- `tools/importers/data-sources/**`: talks to the HTTP import API only; its
  `rapidfuzz` usage (`merge.py:7,124,164-190`) is merge scoring, unrelated to
  pg_trgm and must stay.
- `tools/importers/personal-data/{create_foods.py,import_history.py,src/history_import.py,src/clean.py,src/mfp_nutrients.py,src/steps/*.py}`
  other than `generate_food_match_review.py`: HTTP/CSV only. `create_foods.py:14,223`
  uses `uuid.uuid4()` only for a throwaway password, not DB conversion.
- `backend/scripts/check_engine_test_parity.py`: Rust test metadata only.
- `frontend-ios/scripts/**`: no DB access (`uuid` only in temp names/test mock).

---

## 2. Measured oracle facts (PG 16.15, pg_trgm 1.6, `calco_validation`)

These measurements justify the requirements below; repeatable checks are
part of the acceptance tests.

- **Environment:** DB `datcollate = datctype = en_US.utf8` on Alpine/musl, but
  `ORDER BY` on the observed server behaves as UTF-8 byte / code-point order.
  Verified with mixed ASCII/punctuation/case/accented/CJK strings; SQLite
  `BINARY`/Python `str` ordering matches for text ties. `pg_trgm.similarity_threshold`
  is the default `0.3`.
- **pg_trgm trigger/trigram generation (`show_trgm`, source-verified):**
  - IGNORECASE/`lowerstr_with_len`: simple per-character lowercase
    (`towlower` semantics); SQL `lower()` on text columns uses the same
    simple lowercase.
  - Word characters: `t_isalnum_with_len` (ASCII `isalnum`; multibyte libc
    `iswalnum`). Words are maximal runs of word chars; each word is padded
    with two leading and one trailing space; every 3-character window is a
    trigram; a word of `n` chars yields `n+1` trigrams; duplicates are removed.
  - If all 3 characters of a trigram are one-byte ASCII, the stored trigram is
    the 3 raw bytes. Otherwise it is `legacy_crc32(utf8_bytes)` (Postgres
    `COMP_LEGACY_CRC32`: table `pg_crc32_table`, init `0xFFFFFFFF`, update
    `idx=((crc>>24)^byte)&0xff; crc=table[idx]^(crc<<8)`, final xor
    `0xFFFFFFFF`), stored as the 3 low bytes copied from a little-endian
    uint32 (i.e. `(crc & 0xffffff).to_bytes(3, "little")`). `show_trgm` prints
    hashed entries as `0x%06x` big-endian over those bytes (e.g. `Café` →
    `{"  c"," ca",0x544980,caf,0xef5960}`; `東京` → 3 hashes).
  - Empty trigram set (empty/non-word-only text) gives similarity `0`, even
    for two punctuation-only strings; the formula is `count / (len1+len2-count)`
    computed in **float4 (single precision)**.
- **rapidfuzz is not equivalent:** on a 1,956-pair curated corpus (ASCII,
  punctuation, short strings, unicode, fixtures/catalog names), compared to
  PG `float4send(similarity(...))` oracle bits:
  - exact Python port: **0 bit mismatches**, 0 threshold/predicate mismatches;
  - naive textbook trigram port (Python `.lower()` + regex word split +
    double Jaccard): **8 bit mismatches** (e.g. `İstanbul`/`istanbul`,
    `ΑΣ`/`ας`, `ΑΣ`/`ασ`, Hindi decomposed text), 2 threshold mismatches;
  - `rapidfuzz.fuzz.ratio / 100`: 1,417/1,956 bit-equal (only exact-1 pairs
    etc.), 319 mismatches at `>= 0.18`, 107 at `>= 0.3`;
  - `rapidfuzz.distance.Indel.normalized_similarity`: same 1,417 bit-equal,
    319 / 107 threshold mismatches;
  - `rapidfuzz.distance.Levenshtein.normalized_similarity`: 1,511 bit-equal,
    149 / 43 threshold mismatches.
  **Decision: rapidfuzz must not replace pg_trgm similarity.** Implement the
  exact port above.
- **Case/lower/ILIKE:** PostgreSQL simple lowercase differs from Python
  `.lower()`/`.casefold()`:
  - `İ` → `i` (Python `.lower()` → `i` + U+0307 combining dot);
  - `ΑΣ` → `ασ` (Python whole-string `.lower()` → `ας`, context final sigma);
  - `Σ` → `σ`; `Σ ILIKE ς` is false; `ẞ` → `ß`; `K` → `k`;
  - `.casefold()` maps `ß`→`ss`, which is wrong for pg_trgm/ILIKE.
  Across 7,424 tested cased/alnum code points, Python per-char lower differed
  from PG on 97 code points (mostly newer Unicode/version skew and enclosed
  alphanumerics), Python `isalnum()` differed from PG word chars on 421
  (Python-alnum but not PG) + 54 (PG word but not Python, e.g. some combining
  marks/enclosed symbols). Do not assume `str.lower()`/`str.isalnum()` are
  equivalent; calibrate/override against the oracle.
  - ILIKE is ASCII and Unicode case-insensitive via simple lowercase, `%`
    matches any sequence (including empty/newlines), `_` matches one Unicode
    character (not byte), `\` is the default escape; patterns are built by raw
    concatenation in the current code, so `%`, `_`, `\` in query text retain
    wildcard/escape meaning:
    - `'2% milk' ILIKE '%2% milk%'` → true, `'2% milk' ILIKE '%2 milk%'` → false,
      `'2 milk' ILIKE '%2%milk%'` → true;
    - `'a_b'` and `'axb'` both match `'%a_b%'`;
    - `'abc%'` matches `'%abc\%'` (backslash escapes `%`), `'abc'` does not;
    - `'Ä'`, `'İ'`, `'Σ'`, `'ẞ'`, `'K'` each ILIKE their simple-lower ASCII/Greek
      counterpart (`'ä'`, `'i'`, `'σ'`, `'ß'`, `'k'`); `'é'` does not match `'%e%'`;
    - `ILIKE` is case-insensitive; `LIKE` is case-sensitive; the importer uses
      only `ILIKE` for matching and must not add `LIKE`/SQLite `lower()`
      (SQLite `LIKE` is case-insensitive ASCII and `lower()` is ASCII-only).
- **Postgres `float8::text` formatting (used in snapshots/psql paths):**
  Python `repr(float)` is not identical. On 524 edge/random finite doubles,
  PG matched Python digits but differed on 7 formatting cases:
  `0.0`/`-0.0` → `"0"`, `130.0` → `"130"`, `1.0` → `"1"`, `1e15` →
  `"1e+15"` (Python `"1000000000000000.0"`), `1e14` →
  `"100000000000000"`, `123456789012345.0` → `"123456789012345"`,
  `1234567890123456.0` → `"1.234567890123456e+15"`; `1e-05` → `"1e-05"`,
  `1e-04` → `"0.0001"`, `52.345` → `"52.345"`, `1e-06` → `"1e-06"`,
  `1e20` → `"1e+20"`, `6.703525801968763e14` → `"670352580196876.2"`.
  Scientific threshold is decimal exponent ≥ 15 or ≤ -5; plain integrals
  omit `.0`. A `pg_float8_text` helper must match PG on a committed oracle
  vector, not just Python `repr`.
- **Candidate-search parity on real data:** running the exact port over the
  9,876 active/global products and 56 `_search_terms` queries (fixtures +
  common foods) from `calco_validation` matched PG's candidate rows/order
  groups for all 56 terms (0 mismatches), and the validation catalog's 117
  distinct name/brand characters (37 non-ASCII). Caveat: duplicate product
  names exist (e.g. multiple `Curd`/`Almond`/`Greek Yogurt Natural` rows);
  PG's order among ties on `(sim, lower(name))` is unspecified/not stable.
  Add a deterministic tie-break after PG's sort keys and make oracle tests
  tie-aware (§4.4).
- **Oracle SQL construction trap:** `convert_from(decode(...,'UTF8'),'UTF8')`
  has no collation derivation, so `lower()`/`ILIKE` on it use C behavior and
  do not case-fold Unicode (`'Ä' ILIKE '%ä%'` false). In oracle queries wrap
  expressions with `COLLATE "default"` (verified true) or use properly
  escaped literal strings. Assert the oracle setup catches this.

---

## 3. Shared helper module specification

Create `tools/importers/personal-data/src/calco_db.py` (stdlib-only; no
`sqlite3` needed inside). It is the **only** allowed place for DB id/timestamp
conversion and PG-compat formatting/matching. Public API:

### 3.1 `to_db_id(value: str) -> bytes`

- Accepts only `str` (`TypeError` for `None`, `bytes`, `uuid.UUID`, ints).
- Accepted forms: canonical hyphenated `8-4-4-4-12` (case-insensitive hex) or
  32 hex digits (case-insensitive). Reject braces, `urn:uuid:`, whitespace,
  wrong lengths, non-hex with `ValueError`. Nil/any 16-byte UUID allowed.
- Returns exactly 16 big-endian RFC 4122 bytes (`uuid.UUID(...).bytes`), same
  bytes Postgres `uuid_send` and sqlx SQLite BLOB use.
- Bind as SQLite parameter `?`; never inline text/BLOB ids into SQL strings.

### 3.2 `from_db_id(value: bytes) -> str`

- Accepts only `bytes` (`TypeError` otherwise, including `None`, `str`,
  `bytearray`, `memoryview`); `ValueError` unless `len(value) == 16`.
- Returns lowercase hyphenated `8-4-4-4-12` (`str(uuid.UUID(bytes=value))`).
  No variant/version bit rejection (matches sqlx `Uuid` decode of any
  `X'...'` stored id).

### 3.3 `to_db_ts(value: datetime) -> int`

- Accepts only timezone-aware `datetime` (`tzinfo` not None and
  `utcoffset()` not None); reject naive datetimes and all non-datetime types
  (`TypeError` for non-datetime, `ValueError` for naive).
- Convert via `.astimezone(timezone.utc)` (respects `fold`/DST/offsets with
  seconds) and compute exact **signed** integer microseconds since
  `1970-01-01T00:00:00Z` using integer calendar arithmetic:
  `((utc - epoch).days * 86400 + (utc - epoch).seconds) * 1_000_000 + (utc - epoch).microseconds`.
  Never use `datetime.timestamp()` float conversion.
- **Sub-µs rule:** Python `datetime` resolution is integer microseconds; no
  rounding/truncation is performed. Any input carrying sub-µs precision
  (e.g. a float/Decimal epoch, ISO string with >6 fractional digits, or future
  numeric API) is rejected with `TypeError`/`ValueError` — never rounded or
  truncated. This avoids the PG (round to µs) vs Rust `DbTimestamp` (truncate
  to µs) ambiguity. Importers only read timestamps; backend remains owner of
  timestamp writes.
- Supports every aware datetime from year 1 to 9999 (negative before epoch,
  zero at epoch); result fits i64. Note SQLite schema has `CHECK (x > 0)` for
  stored timestamps; helper itself is a pure signed codec and must not clamp
  (tests cover pre-epoch; inserting non-positive into schema fails as expected).

### 3.4 `from_db_ts(value: int) -> datetime`

- Accepts only `int` and rejects `bool` (`TypeError` for bool/float/str/None).
  `ValueError` if outside the aware-UTC `datetime.min`..`datetime.max`
  microsecond range (`_TS_MIN_US`, `_TS_MAX_US` constants derived with
  `to_db_ts`).
- Returns timezone-aware UTC `datetime` (`tzinfo=timezone.utc`) with exact
  microsecond component, computed with integer `divmod`/`timedelta`, no
  platform `fromtimestamp`/float.

### 3.5 Text/formatting helpers in the same module

- `pg_float8_text(value: float | int) -> str` — exact PG `float8out` text for
  finite binary64 values (rules/examples in §2); reject `bool`, non-finite
  (`ValueError`). Used by snapshot/regression rendering and Decimal conversion
  from SQLite REAL.
- `pg_lower(text: str) -> str` — PG simple lowercase (1:1, per character, no
  context-final-sigma, no casefold expansion). Implementation uses per-char
  Python mapping plus explicit overrides calibrated against the oracle
  (at minimum `İ→i` and the difference list for the required corpus/cased
  code points; see §4.5). ASCII fast path must match.
- `pg_isalnum(ch: str) -> bool` — PG `t_isalnum` word-char predicate
  (`True` only for single-character word chars); ASCII `ch.isalnum()`;
  non-ASCII calibrated override table against the oracle corpus/catalog
  characters (see §4.5). Expose helper `pg_trigrams(text: str) -> frozenset[bytes]`
  for tests/debug (3-byte entries per §2).
- `pg_similarity(a: str, b: str) -> float` — returns the float32-rounded
  similarity value as a Python float (exact equality to
  `struct.unpack(">f", bytes.fromhex(pg_float4send_hex))[0]`); `0.0` when
  either trigram set empty. Must not return an unrounded double (e.g. ratio
  3/10 must be `0.30000001192092896`, not `0.3`).
- `pg_ilike(text: str, pattern: str) -> bool` — PG ILIKE semantics (§5),
  implemented via `pg_lower` and a pattern matcher for `%`, `_`, `\`; dangling
  trailing escape raises `ValueError` (PG errors; in production patterns end
  with appended `%`, so normally unreachable).

### 3.6 Helper unit tests and no-inline-conversion check

Add `tools/importers/personal-data/src/test_calco_db.py` (hermetic) and
`tools/importers/tests/test_pg_oracle_parity.py` (live read-only PG oracle;
see §4/§5):

- **UUID:** round-trip canonical lower/upper/hyphenless, nil `000...`/`fff...`,
  v4/v7 samples, random 16-byte round-trips; `from_db_id` always lowercase
  hyphenated; reject wrong lengths (0,15,17), non-bytes/NULL, str input,
  malformed strings (`"not-a-uuid"`, `{...}`, `urn:...`, whitespace, 33 hex).
  Integration test writes a row with `to_db_id` into temp SQLite baseline and
  reads it back; writing a TEXT id into BLOB column fails STRICT/CHECK.
- **Timestamps:** round-trip epoch 0, ±1 µs, ±1 s, `1969-12-31T23:59:59.999999Z`,
  `1970-01-01T00:00:00.000001Z`, year 1/min, 9999/max, leap days, microsecond
  edges, half-hour/odd-second offsets (`Asia/Kolkata`, historical zoneinfo
  offsets), DST spring/fall fold (UTC conversion equality), aware datetime in
  non-UTC zones -> same int as UTC form, `from_db_ts` returns UTC aware with
  exact µs; naive -> ValueError; non-datetime/float/Decimal/str -> TypeError;
  `bool` int rejected; out-of-range ±(max+1) -> ValueError; sub-µs-like
  float/Decimal inputs rejected (no rounding). Deterministic known vector:
  `1767225600000000` ↔ `2026-01-01T00:00:00.000000+00:00`.
- **Float text:** committed PG oracle vector (edge list from §2 + 500 random
  finite doubles captured read-only from `calco_validation`); exact string
  equality; reject non-finite/bool.
- **SQLite schema check:** a test builds temp SQLite from
  `backend/migrations/sqlite/0001_baseline.sql` with `sqlite3.executescript`,
  verifies `to_db_id`/`to_db_ts` values satisfy STRICT/CHECK constraints and
  `from_db_id`/`from_db_ts` reproduce seeded nutrient
  `a0495ff1-13dc-5f34-bf05-f542e23dd568` / `2026-01-01T00:00:00.000000Z`
  (timestamps rendered by snapshot convention).
- **No inline conversions / no Postgres:** add
  `tools/importers/tests/test_tooling_hygiene.py` scanning all
  `tools/importers/**/*.py` (excluding `.venv`, data, caches; allowlist only
  the oracle test file and `calco_db.py` itself) and failing if code/string
  tokens contain `psql`, `psycopg`, `postgres://`, `postgresql://`, `::text`,
  `::int`, `::bigint`, `::uuid`, `::json`, `::numeric`, `::timestamptz`,
  `string_agg`, `json_agg`, `json_build_object`, `similarity(`, `ILIKE`,
  `ANY(ARRAY`, `CREATE DATABASE`, `DROP DATABASE`, `information_schema`,
  `CALCO_TEST_PG_URL`, `uuid_send`, `extract(epoch`. Separately fail if
  importer/harness code other than `calco_db.py` contains inline conversions
  (`uuid.UUID(`, `bytes.fromhex`, `.hex()`, `fromisoformat`, `.timestamp(`,
  `fromtimestamp`, `X'...'` id/ts literals) — allow only `uuid.uuid4` in
  `create_foods.py` (password). Comments/docstrings ignored by the scanner;
  string literals included. Document any extension in the allowlist with a
  reason.

---

## 4. Fuzzy matching and SQLite catalog repository parity

### 4.1 Required implementation

Implement pg_trgm-exact matching in `calco_db.py` per §2 (lowercase →
word-split with `pg_isalnum` → pad `"  "+word+" "` → 3-char windows → ASCII
raw bytes else legacy-CRC32 3 little-endian low bytes → set → `|A∩B|/|A∪B|`
with float32 division). Keep thresholds exactly:

- candidate inclusion: `pg_similarity(name, normalized_query) >= 0.18`
  (also `%`/0.3 and ILIKE disjuncts in WHERE);
- `%` operator condition: `pg_similarity(name, normalized_query) >= 0.3`
  (matches `pg_trgm.similarity_threshold` default; assert oracle setting is
  0.3; preserve float32 boundary semantics including exact-boundary pairs);
- `sim = max(sim_name, sim_brand)` where `sim_name =
  pg_similarity(name, normalized_query)` and `sim_brand =
  pg_similarity(coalesce(brand, ""), query)` (PG applies `lower()` first, but
  pg_similarity lowercases internally; passing raw strings is equivalent —
  use `pg_lower` where SQL compares/ranks text).

### 4.2 Repository query translation (`generate_food_match_review.py`)

- Replace `PsqlCatalogRepository` with a SQLite repository (e.g.
  `SqliteCatalogRepository`) accepting `sqlite:///abs/path.db` or plain path
  (reject `postgres://`/`postgresql://` and unknown schemes with clear
  `ValueError`; reject missing file, never create it; open read-only URI
  when querying). Keep `CatalogRepository` interface so `FakeRepo` tests work.
- Load active global products (`deleted_at IS NULL AND visibility='global'`)
  and evaluate WHERE/rank/sim in Python; preserve exact original semantics:
  - WHERE: `sim_name >= 0.3 OR pg_ilike(name, "%"+query+"%") OR
    pg_ilike(name, "%"+normalized_query+"%") OR sim_name >= 0.18`;
  - rank `CASE`: 0 if `pg_lower(name)==pg_lower(query)`, 1 if
    `pg_lower(name)==pg_lower(normalized_query)`, 2 if
    `pg_ilike(name, query+"%")`, 3 if `pg_ilike(name, "%"+query+"%")`, else 4;
  - inner order `(rank ASC, sim DESC, pg_lower(name) ASC)` + deterministic
    tie-break; `LIMIT 25`; outer order `(sim DESC, pg_lower(name) ASC)` +
    same tie-break. Use the same deterministic tie-break (recommended:
    ascending 16-byte lowercase id / `from_db_id(id)` hex) after the PG keys;
    document that it only resolves PG-unspecified ties.
  - `search_global_products` loop over terms unchanged: strip term, skip
    empty, `normalized = _normalize_description(query) or query.lower()`
    (keep existing Python preprocessing), merge via `setdefault(id)` in term
    order, stop once `len(candidates_by_id) >= MAX_CANDIDATES` (40), return in
    insertion order. Do not reorder/break the loop.
- **Barcode lookup:** SQLite select product(s) by barcode (`deleted_at IS NULL
  AND visibility='global' AND barcode = ?`), macro nutrient rows
  (`n.code IN ('ENERGY_KCAL','PROTEIN_G','CARBS_G','FAT_G') ORDER BY n.code`),
  servings (`ORDER BY ps.unit`); if multiple products share a barcode (0
  duplicates exist in current `calco_validation`), apply deterministic
  tie-break `ORDER BY id` and document. No `json_agg`; build
  `ProductCandidate` directly.
- **Amount/Decimal parity (do not miss formatting):**
  - `id` = `from_db_id(blob)`.
  - `default_quantity`: old psql CSV passed PG `float8out` text to
    `_to_decimal`; SQLite REAL must go through
    `_to_decimal(pg_float8_text(value))` so Decimal scale/text matches (e.g.
    `3.0` → `"3"`, not `"3.0"`; match notes containing default portion must
    be identical). Test with default quantity `3` on a `per_serving` match and
    assert note `"candidate default portion '3 piece' ..."`.
  - Nutrients/servings amounts: old path did `json.loads` → Python float →
    `_to_decimal(str(float))`; replicate with `_to_decimal(str(float_value))`
    (e.g. `130.0` → `"130.0"`); non-finite/blank skipped as before. Values
    are binary64 identical on both engines (Part 1).
  - Filter to the four macro codes only; skip missing codes; keep servings
    with non-null unit/grams; skip non-finite amounts.

### 4.3 Fuzzy/trigram oracle tests

Add `tools/importers/tests/test_pg_oracle_parity.py` (or similar; allowlisted
for read-only SQL) and a hermetic unit test using frozen `pg_trgm_oracle.json`.

**Oracle guard:** connect only to `calco_validation` (default
`postgres://calco:calco@localhost:5432/calco_validation` or
`CALCO_VALIDATION_DB_URL`); parse URL and refuse any database name other than
`calco_validation` (especially `calco`); issue `SET
default_transaction_read_only=on;` on every psql session; no CREATE/DROP/
INSERT/UPDATE. Use `psql` with `ON_ERROR_STOP=1`, `-X`, `-A -t`, and wrap
`convert_from(...)` with `COLLATE "default"` (or safe literal escaping).

**Corpus (required; include all categories and pairs):**

- short: `""`, `"a"`, `"ab"`, `"abc"`, `"aa"`, `"aaa"`;
- punctuation/digits/whitespace: `"2% milk"`, `"2 milk"`, `"a_b"`, `"a-b"`,
  `"foo/bar"`, `"(raw)"`, `"C++"`, `"100% juice"`, leading/trailing/multiple
  spaces, newlines;
- case/unicode: `Apple`/`apple`/`APPLE`, `café`/`cafe`/`CAFÉ`, `naïve`,
  `résumé`, `ångström`/`Ångström`, `straße`/`STRASSE`/`ẞ`/`ß`,
  `İstanbul`/`istanbul`/`ı`, Greek `Σ`/`σ`/`ς` and `ΑΣ`/`ας`/`ασ`, Cyrillic
  `Привет`/`привет`, CJK `東京`/`日本語`, Devanagari/Tamil/Kannada/Arabic/Hebrew
  examples, emoji/non-BMP `😀`/`𝐀`, combining `e\u0301` vs `é`, fullwidth
  `ＡＢＣ`, enclosed `Ⓐ`/`ⓐ`, superscripts `²`/`½`, Kelvin `K`;
- all fixture description/product/brand strings from `tools/importers/tests/fixtures/**`;
- a sample of real `calco_validation` product names/brands (including all
  non-ASCII characters present) and all 22 current non-ASCII product names;
- pairs engineered/verified to sit immediately below, at, and above 0.18 and
  0.3 (e.g. ratio `9/50 = 0.18`, `3/10 = 0.3`; verify via oracle predicate,
  not assumption). At least ~1,500 distinct pairs.

For every pair compare against PG oracle:

```
encode(float4send(similarity(a,b)),'hex')
similarity(a,b) >= 0.18
similarity(a,b) >= 0.3
a % b                 -- pg_trgm % operator
```

Require helper's returned value to equal the decoded float32 exactly (not
just re-packed bits), and booleans equal. Also compare `pg_trgm(s)` helper
trigram sets against `show_trgm(s)` normalized (ASCII entries vs hashed
`0x%06x` → 3 bytes) for all single strings in the corpus; this pinpoints
lowercase/word-split/CRC bugs.

**Lowering/word-char oracle (`pg_lower`, `pg_isalnum`):**

- Compare `pg_lower` with `SELECT lower(ch)` and `pg_isalnum` word membership
  with `cardinality(show_trgm(ch)) == 2` over all characters in the corpus,
  fixtures, validation catalog names/brands, and all cased code points
  (plus sampled marks/enclosed/superscripts/newer-Unicode characters).
  Require zero mismatches for the corpus/catalog characters and for `pg_lower`
  over cased code points (ship the small override table if needed); document
  any intentionally unsupported Unicode-version-skew characters outside the
  corpus in the test/README rather than silently diverging.
- Commit frozen oracle JSON expected values so hermetic tests run without
  Postgres; the live test must compare the live oracle against both the
  helper and the frozen fixture (detect drift). Live test may skip only when
  `CALCO_SKIP_VALIDATION_ORACLE=1` is explicitly set; Phase 7 acceptance runs
  it unskipped. Add `just test-importers-oracle` recipe for it.

### 4.4 Repository parity test on `calco_validation`

Read-only fetch active/global products + macro nutrients + servings from
`calco_validation` into a temp SQLite baseline file (using `calco_db`
converters; never write PG), then compare `SqliteCatalogRepository` vs the
current PG query semantics (run read-only SQL against `calco_validation`,
with `COLLATE "default"`):

- Run `_search_terms` for fixture descriptions and a fixed list of common
  food terms (apple, milk, yogurt, dal, roti, paneer, biryani, etc.), plus
  raw unicode/punctuation/`%`/`_`/backslash terms; compare full
  `search_global_products` output: for each term, candidate rows grouped by
  `(sim float32 bits, pg_lower(name))` must match PG's ordered groups and
  membership; ids/order inside exact-tie groups are compared as sets/multisets
  (PG tie order is unspecified; validation catalog has duplicate names).
  Also assert SQLite output is deterministic across repeated calls and uses
  the specified tie-break.
- Run `generate_food_match_review.run` on a synthetic step-9 CSV against PG
  (read-only psql repository) and SQLite repo on the same catalog; for rows
  whose chosen product name is unique/non-tied, all match columns (including
  exact `match_notes`, `matched_food_id`) must be identical; for tied rows
  assert decision fields equal modulo tied id choice.
- Barcode lookup parity: compare returned candidate for known barcodes in
  validation (and missing barcode returns `None`, no exception); test
  nutrients/servings ordering + amounts.
- **Unit fixture tests for repository** (no PG): temp SQLite DB from baseline
  schema seeded with fixed UUIDs, unicode/punctuation names, brands, integer
  and tiny/huge amounts, macro-only filtering, multiple servings, duplicate
  names; check `run()` output CSV/JSONL and match notes exactly as expected;
  missing file/invalid URL/missing schema error messages.

---

## 5. ILIKE / LIKE case semantics parity

- Implement `pg_ilike(text, pattern)` using `pg_lower` on both; explicit
  pattern parser supporting `%` (any sequence, including empty/newline), `_`
  (exactly one Unicode character), `\` escape (including escaped `\`, `%`,
  `_`); reject dangling trailing escape. Match must be anchored to full
  string (patterns include `%...%` or prefix `query%` exactly as current
  SQL).
- Preserve current raw-pattern construction: `"%" + query + "%"` and
  `query + "%"` are passed to `pg_ilike` without escaping `%`/`_`/`\` in the
  query. Tests must assert this matches PG today, including `"2% milk"`,
  `"a_b"`, `"a\\b"`, trailing backslash cases with appended `%`.
- No SQLite SQL `LIKE`/`ILIKE`/`GLOB`/`lower()`/`upper()` may implement
  matching or case folding; do not rely on SQLite ASCII-only lower.
  `LIKE` (case-sensitive) is unused; do not introduce it.
- Oracle test in `test_pg_oracle_parity.py`: for a pattern/text matrix
  including ASCII, accented Latin, `İ`, Greek `Σ/σ/ς`, `ẞ/ß`, `K`, CJK,
  combining marks, newlines, `%`, `_`, `\`, empty patterns, prefix/contains
  forms, compare `pg_ilike` to `SELECT text ILIKE pattern` (with
  `COLLATE "default"`); also compare `pg_lower` equality (`lower(text)=
  lower(pattern)`) for rank 0/1. Expected results must match §2 examples.
- Test the rank/WHERE branch explicitly via a search-term parity case using
  `"2% milk"` and punctuation terms against PG validation query.

---

## 6. Harness, snapshots, and golden parity

### 6.1 Harness mechanics

- `harness.py` creates a per-run temp directory (system temp; `tempfile`);
  DB file path `<tmp>/calco.db`; create an empty file first; apply baseline
  with `sqlx migrate run --source backend/migrations/sqlite --database-url
  sqlite:///abs/path.db` (no query string, matching Phase 6 URL rules);
  cleanup deletes the whole temp dir including `-wal`/`-shm`. No `psql`, no
  maintenance DB, no `CALCO_TEST_PG_URL`, no Docker/Postgres dependency.
- `Backend` builds
  `cargo build --locked --manifest-path backend/Cargo.toml
  --no-default-features --features engine-sqlite` and starts the SQLite
  binary with `DATABASE_URL=sqlite:///abs/path.db`, `APP_HOST=127.0.0.1`,
  free `APP_PORT` (assert/avoid 3001), `SESSION_COOKIE_SECURE=false`.
  Ensure cargo feature selection actually builds SQLite (backend startup
  against SQLite URL would fail with PG binary). Read-only test queries use
  `sqlite3` with `uri=True` / `mode=ro` and bounded timeout.
- `just test-importers-e2e` must succeed with Postgres/Docker down and no
  `DATABASE_URL`: update recipe comment/commands; run e2e + hygiene tests.
  Keep `run_personal_import` CLI arguments unchanged (`--database-url
  backend.database_url`, `--no-barcode-hints`) so the SQLite URL flows
  through the real CLI.

### 6.2 Snapshot rewrite (byte-identical requirement)

Capture `tools/importers/tests/golden/pipeline_snapshot.txt` **before**
editing tooling using the existing PG harness and commit it. Then rewrite
`_SNAPSHOT_QUERIES`/`snapshot()` for SQLite while preserving exact bytes:

- Keep the exact same five logical sections and **the exact original PG SQL
  header comment strings** (`-- {query}` lines) as frozen constants matching
  the captured baseline — byte-identical means headers, row order, `|`
  separators, empty-string coalescing, digest, newline/EOF. Do not substitute
  new SQLite SQL into header comments.
- Rewrite each section with SQLite reads + Python formatting (suggested
  mappings):

| Section | SQLite/Python behavior |
|---|---|
| products | Query active products (`deleted_at IS NULL`), categories grouped from `product_categories` sorted by category; `','.join`; format `default_quantity` with `pg_float8_text` (NULL → `''`); order by `source, source_id` code-point order; join same fields/coalesce |
| product nutrients | join products/nutrients, no deleted filter (preserve current SQL); format `amount_per_100g` with `pg_float8_text`; order `source, source_id, code` |
| servings | join products; format `grams_per_unit` with `pg_float8_text`; order `source, source_id, unit` |
| food logs | preserve current fields/filters; order `log_date, meal_slot NULLS LAST, item_name, quantity numeric, unit, notes NULLS LAST`; `pg_float8_text(quantity)`; coalesce nullable fields with `''`; do not rely on SQLite default NULLS FIRST |
| log nutrients | join food_logs/nutrients; order `log_date, item_name, notes NULLS LAST, code`; `pg_float8_text(amount)` |

- `snapshot(path)` returns `<sha256 hex>\n<joined lines>` identical to PG
  baseline; tests assert `live == golden` exactly (including digest), and
  assert digest equals `sha256(joined.encode())`.
- The snapshot intentionally omits minted UUIDs/timestamps so it stays
  UUID-independent. Keep it that way to preserve byte identity. Human-readable
  formatting requirement: any id/timestamp surfaced in harness diagnostics,
  regression queries, or future snapshot fields must use
  `from_db_id`/`from_db_ts` (never raw bytes/ints/hex). Add a deterministic
  harness assertion formatting seeded nutrient row (`ENERGY_KCAL`):
  `from_db_id` → `a0495ff1-13dc-5f34-bf05-f542e23dd568`,
  `from_db_ts` → `2026-01-01T00:00:00.000000Z` (UTC RFC3339 with 6 dp/Z);
  assert snapshot/debug output contains no raw BLOB repr (`b'`, `\\x`) or raw
  microsecond integers.

### 6.3 Golden review decisions

From the same pre-change PG run, capture final step-10 review CSV +
`existing_food_matches.jsonl`, canonicalized by replacing every id column with
a deterministic reference (assert validity with `to_db_id`/`from_db_id` first)
while preserving all decision columns: description, matched_food_name,
match_confidence, match_basis, match_notes, reference_basis, created/final
food names, final_action, ready_for_log_import, and the JSONL fields. After
the port, run the same pipeline on SQLite and assert the canonical review
file/JSONL matches the committed golden byte-for-byte (after canonicalization).
This catches any pg_trgm/ILIKE/case/amount-conversion drift even if DB
snapshot fields happen to match.

### 6.4 E2E test assertions (`test_import_pipeline.py`)

- Two fresh SQLite databases produce identical snapshots and canonical review
  decisions; rerunning both importers on one database leaves both identical
  (idempotence).
- Snapshot text equals committed golden baseline byte-for-byte; canonical
  review equals golden.
- Rewrite the seven regression queries with SQLite queries + Python
  formatting (`pg_float8_text`/int formatting); expected values stay exactly
  `7`, `cup|150` + `serving|100`, `dairy`, barcode `11111111`, OFF
  `8900001` count `0`, `serving|200`, `1|120`; step-9 trailing-space review
  assertion unchanged.
- Include targeted tests: null `meal_slot`/`notes` rows sort with NULLS LAST
  (matching PG baseline), integer-valued floats (`150.0`) render `"150"`, and
  no SQLite `CAST(... AS TEXT)` amount strings leak (`130.0`, `1.0e-06`).

---

## 7. Archive/remove, docs, and justfile

- Delete `tools/verify_float8_migration.py` and
  `tools/tests/test_verify_float8_migration.py` (remove empty `tools/tests/`);
  remove `justfile` `test-verify-tools` recipe; remove references in docs.
- Update `justfile:305-307` comment (no Postgres; SQLite temp files; Rust
  build + uv; `nix develop -c just test-importers-e2e`); add
  `test-importers-oracle` if oracle test is separate.
- Update `docs/imports.md:292-310` E2E prerequisites/description (SQLite temp
  DB, no PostgreSQL/psql/sqlx maintenance URL/`CALCO_TEST_PG_URL`; still
  cargo/uv). Update `docs/personal-data-import.md` food-match step to mention
  SQLite `--database-url`/`DATABASE_URL` default. Keep
  `tools/sqlite_switch/**` and its README unchanged (Postgres-facing until
  cleanup).
- Update personal-data `pyproject.toml` only if removing now-unused
  `rapidfuzz` dependency; if touched, refresh `uv.lock` via normal uv workflow
  and ensure `check-personal-data-static` passes (optional, not required for
  parity).

---

## 8. Acceptance criteria (reviewer-verifiable)

Each item must pass on the final commit; commands run via `nix develop -c`.

1. **Baseline provenance:** `tools/importers/tests/golden/pipeline_snapshot.txt`
   and canonical review golden exist, are committed before porting changes,
   and match the current PG pipeline output format. `pipeline_snapshot.txt`
   starts with a 64-hex SHA-256 and includes the five original `-- ...` header
   lines.
2. **No Postgres in importer/e2e path:** `rg` / hygiene test finds no `psql`,
   `psycopg`, `postgres://`, `::text`, `::int`, `string_agg`, `json_agg`,
   `similarity(`, `ILIKE`, `ANY(ARRAY`, `CREATE/DROP DATABASE`,
   `information_schema` outside the allowlisted read-only oracle test and
   `calco_db.py`; `harness.py` contains no `CALCO_TEST_PG_URL`/maintenance DB
   code.
3. **Single shared helper:** only `tools/importers/personal-data/src/calco_db.py`
   performs UUID/timestamp/float8/PG-text conversions; all four required
   functions exist with the exact semantics and unit tests in §3; helper tests
   pass under `just check-personal-data`.
4. **Helper boundaries/invalid inputs:** all §3.6 tests pass including
   round-trips, min/max/epoch/negative µs, offsets/DST, naive rejection,
   sub-µs rejection, wrong-length UUIDs/non-bytes, invalid URL/missing SQLite
   file, STRICT schema rejection of text ids, seeded nutrient id/time
   formatting vectors.
5. **pg_trgm exact port validated:** hermetic frozen-oracle test +
   `nix develop -c just test-importers-oracle` (unskipped, read-only
   `calco_validation`) pass: 0 mismatches on all required corpus pairs for
   float32 bits and `>=0.18`/`>=0.3`/`%` predicates, 0 mismatches for
   `show_trgm` sets on corpus strings, and lower/word-char parity for corpus +
   catalog characters. Thresholds 0.18/0.3 remain in code and boundary tests.
6. **ILIKE parity:** oracle matrix (ASCII/unicode/wildcards/escapes/newlines/
   multi-byte `_`) matches PG, including raw-pattern construction `%`/`_`/`\`
   behavior; no SQLite LIKE/lower used for matching; static scan enforces it.
7. **Repository parity:** unit fixture tests on temp SQLite pass; read-only
   validation catalog search parity test passes (group-wise/tie-tolerant, full
   ordered candidate parity on unique-name subsets); barcode lookup parity and
   amount/Decimal/notes parity (default quantity `3` → `"3"`) pass; missing
   file/invalid URL errors verified.
8. **Harness on SQLite:** `nix develop -c just test-importers-e2e` is green
   with Postgres/Docker unavailable and no `DATABASE_URL`; uses temp SQLite
   files, `sqlx migrate --source backend/migrations/sqlite`, backend built
   `--no-default-features --features engine-sqlite`, port != 3001, temp dirs
   cleaned; no `data/calco.db` touched.
9. **Snapshot/golden parity:** live SQLite snapshot is byte-identical to
   `golden/pipeline_snapshot.txt` (including comments/digest/order/NULLS
   LAST/amount text); canonical step-10 review + JSONL identical to golden;
   idempotence and two-fresh-DB determinism pass; regressions still return
   the exact old strings; harness formats id/timestamp diagnostics via helpers.
10. **Postgres-era tooling removed:** `tools/verify_float8_migration.py`,
    `tools/tests/test_verify_float8_migration.py`, `just test-verify-tools`
    are gone; `tools/sqlite_switch/**` still present/unchanged; docs/justfile
    references updated; `rg 'verify_float8|test-verify-tools'` has no active
    code/recipe hits.
11. **Quality gates:** `nix develop -c just check-personal-data` (ruff, ty,
    personal-data unit tests) and
    `nix develop -c just check-personal-data-static` pass;
    `nix develop -c just test-importers-e2e` passes; oracle recipe passes.
    No unrelated backend/frontend/iOS changes.

---

## 9. Mutation tests reviewer must run

Apply each mutation temporarily, run the named check/test, confirm it fails,
then revert:

| Mutation | Expected failure |
|---|---|
| `from_db_id`: skip length check / accept `bytes` of wrong length; return uppercase/hex without hyphens | helper unit boundary tests fail |
| `to_db_id`: accept braces/URN/unhyphenated malformed or strip validation; return `uuid.hex` text/bytes | invalid-input tests fail; schema integration fails |
| `to_db_ts`: use `value.timestamp()` float or local naive timezone; ignore `tzinfo`/accept naive | offset/DST/naive/boundary tests fail |
| `to_db_ts`/`from_db_ts`: round/truncate sub-µs floats instead of rejecting; swap sign/floor for pre-epoch; allow bool int | sub-µs/pre-epoch/bool tests fail |
| `from_db_ts`: return local timezone or off-by-one µs | UTC/µs roundtrip tests fail |
| `pg_float8_text`: use Python `repr` unchanged (keep `.0`; 1e15 plain) or format `130.0` as `"130.0"` | float oracle vector and snapshot/e2e golden fail |
| `pg_lower`: call Python whole-string `.lower()` (İ/final sigma) or `.casefold()` (ß) | unicode lower/ILIKE/trigram oracle tests fail |
| `pg_isalnum`: use Python `ch.isalnum()` without calibrated overrides (e.g. superscript/combining/enclosed) | word-char/trigram oracle corpus tests fail |
| pg_trgm: omit padding spaces or use 2 leading/1 trailing only with fixed split; drop duplicate dedupe; use double Jaccard instead of float32; wrong CRC bytes endian/upper-3 (e.g. output `0x296759` for `afé` instead of `0xef5960`) | oracle bit equality tests fail (`show_trgm` and pair checks) |
| pg_trgm: change thresholds 0.18/0.3 or use `>` instead of `>=` at equality boundary | boundary predicate oracle tests fail; search parity fails |
| `pg_ilike`: implement literal substring (`in`) or escape query `%`/`_`/`\` before matching; use SQLite LIKE/lower | wildcard/escape matrix and `"2% milk"` oracle parity fail |
| Repository: use `str(float)` for `default_quantity` instead of `pg_float8_text` | match-notes/default-portion test fails (`3.0` vs `3`) |
| Repository: drop macro-code filter or servings ordering; include non-macro nutrients; error text still psql | unit/validation parity tests fail |
| Repository: remove inner `LIMIT 25`/outer sort/rank CASE, or remove deterministic tie-break | validation search parity test fails (multiset/group/order) |
| Snapshot: render amounts via SQLite `CAST(... AS TEXT)` / Python `str(float)`; use SQLite default NULLS FIRST; change a `-- {query}` header; compute category concat order differently | byte-identical golden snapshot test fails |
| Snapshot/golden: alter one snapshot row/header/digest or golden review field | e2e golden assertions fail; digest check fails |
| Harness: reintroduce `psql`/Postgres migration source or use default backend feature build; remove temp cleanup | hygiene test / e2e fails (SQLite URL/feature/cleanup assertions) |
| Add inline conversion (`uuid.UUID(raw)`, `.hex()`, `fromtimestamp`) in harness/repository outside `calco_db.py` | hygiene scanner test fails |
| Leave `tools/verify_float8_migration.py`/recipe or stale Postgres docs reference | removal/hygiene `rg` assertion fails |
| Change one fixture regression expected value or review decision after port | golden/review/e2e regression fails |

Also verify test-list hygiene: the hygiene test itself must fail if the
allowlist is expanded to hide a forbidden token or if a skipped oracle test is
run without explicit `CALCO_SKIP_VALIDATION_ORACLE=1`.
