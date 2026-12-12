# Personal API Access

CalCo personal API keys let a signed-in user give scripts and tools access to
their own CalCo data through the existing `/api` surface. A key replaces sharing
an account password or copying a browser session cookie.

Each key acts only as the user who owns it, with a limited scope. Keys never
grant administration, catalog imports, assistant access, or API-key
management. Most keys are created manually in Settings; an MCP client that
supports OAuth can instead obtain an ordinary key after a browser sign-in
(see [MCP Access](#mcp-access) below). The resulting key behaves exactly like
a manually created one.

## Product Promise And Limitations

Personal API keys provide:

- Multiple named keys per user. CalCo normally allows up to 10 active keys. The
  limit is best-effort; simultaneous creates can occasionally leave you over it.
  The overage lasts until a key expires or is revoked, so revoke an unused key
  to get back under.
- Two scopes: `read` (default) and `read_write`.
- Optional expiry. The web UI defaults to 90 days and allows `Never`.
- A secret shown once at creation and never retrievable again.
- Immediate revocation from the web app.
- Access only to the owner's user-owned data, through the existing authorization
  and owner checks.
- Optional idempotency keys on `POST /api/logs` for safe create retries.

Current limitations:

- No OIDC login, dynamic client registration, or per-endpoint scopes. OAuth
  is supported only for MCP sign-in, as described below, and it mints an
  ordinary personal API key; there are no refresh tokens.
- No admin keys, IP allowlists, or key rotation endpoint. To rotate a key,
  create a new one and revoke the old one.
- API keys are session-only for the AI assistant in v1. The assistant routes
  cannot be called with a key.
- API keys cannot create, list, or revoke API keys.
- Keys must not be embedded in browser apps or other distributed clients.

## Scopes

| Scope | Grants | Typical use |
| --- | --- | --- |
| `read` | Read-only access to the owner's logs, summaries, nutrition details, meals, goals, diary preferences, and catalog data. | Backups, exports, dashboards, and reporting scripts. |
| `read_write` | Everything `read` grants plus normal user-data create, update, and delete operations. | Logging food, editing goals, or automating diary updates. |

`read` is the default when a scope is not supplied.

`read_write` does not expand the resources a key can reach. It only permits
mutation of the owner's normal user data. Neither scope allows admin routes,
import routes, assistant routes, or key-management routes.

One read route has an existing write side effect:
`GET /api/foods/barcode/{barcode}` may persist a globally visible Open Food
Facts product when the barcode is not already cached. This is allowed for `read`
keys in v1.

## Create And Store A Key

Create keys from a signed-in normal-user browser session. Admin identities
cannot open Settings or API key management:

1. Open **Settings** from the bottom navigation or drawer, choose **API keys**,
   or navigate directly to `/settings/api-keys`, then choose **Create API key**.
2. Choose a name, scope, and expiry on `/settings/api-keys/new`. A blocking
   progress dialog covers the form while the key is being created; the app
   chrome behind it is inert and cannot be reached with Tab.
3. Copy the secret from the non-dismissible reveal dialog immediately. Choose
   **Done** to return to the key list. The app chrome behind the dialog is
   inert, so within the app only **Done** dismisses it; browser back, refresh,
   and closing the tab are not intercepted.
4. Store the secret in a password manager, secret manager, or environment
   variable on the machine that runs the script.

Key names are trimmed and must contain visible text. They reject control and
invisible formatting characters such as bidi controls, zero-width space,
line/paragraph separators, BOM, and soft hyphen. ZWNJ and ZWJ are allowed inside
normal text and emoji, but whitespace-only or invisible-only names are rejected.

> **Warning:** The full secret is shown exactly once. CalCo stores only a hash
> and a short display hint. If you lose the secret, revoke the key and create a
> new one. The old secret cannot be recovered.

Keys look like this:

```text
calco_pat_<random secret>
```

Treat the secret like a password. Do not put it in source control, URLs, logs,
screenshots, issue trackers, or analytics.

The 90-day default is a web-UI choice only. Choose `Never` in the UI to create a
key without an expiry. The management API does not apply that default: omitting
`expires_in_days` from `POST /api/auth/api-keys` creates a key with no expiry.
The accepted range is 1 to 3650 days.

## Authenticate Requests

Send the secret as a bearer token on every request:

```http
GET /api/logs?log_date=2026-10-26 HTTP/1.1
Host: calco.example.com
Authorization: Bearer calco_pat_<random secret>
Accept: application/json
```

`Authorization: Bearer` is the only supported API-key transport. Query-parameter
tokens and `X-API-Key` are not supported. Browser cookies authenticate the web
app, not API-key clients.

On user-data routes that accept API keys (`ReadUser` and `WriteUser` routes such
as logs, foods, meals, goals, diary preferences, and nutrition details), an
`Authorization` header takes precedence: CalCo authenticates with that bearer
token and does not fall back to a browser session cookie. A malformed, invalid,
expired, revoked, or security-stamp-invalidated key returns
`401 invalid_api_key`.

Key management, assistant, admin, and import routes are browser-session-only.
They ignore `Authorization`; a request with only a bearer token and no valid
session cookie returns `401 unauthorized` (or the relevant session rejection),
not `invalid_api_key`. API keys never authenticate these routes.

Set the base URL and key once in a shell:

```bash
export CALCO_BASE_URL="https://calco.example.com"
export CALCO_API_KEY="calco_pat_<random secret>"
```

## MCP Access

CalCo also exposes a Streamable HTTP MCP endpoint at `POST /api/mcp` for
trusted local tools and server-side clients. The transport is stateless with
JSON responses: it issues no session ID, `tools/list` and `tools/call` work
without `initialize`, and `GET`/`DELETE` requests return `405`.

Send the bearer key on **every** MCP request, including initialization and
tool discovery:

```http
POST /api/mcp HTTP/1.1
Host: calco.example.com
Authorization: Bearer calco_pat_<random secret>
Content-Type: application/json
Accept: application/json, text/event-stream
```

`Authorization: Bearer` is the only supported transport here. Browser session
cookies never authenticate this endpoint; a cookie without a valid bearer key
is rejected. Missing, malformed, invalid, expired, or revoked keys return
`401 invalid_api_key` with a `WWW-Authenticate: Bearer` challenge. Do not put
a key in browser JavaScript or a configuration file committed to source
control.

### Connecting an OAuth MCP client

If your MCP client supports OAuth (for example OpenCode), you do not need to
create a key or set an `Authorization` header for it. Configure only the
server URL:

```text
https://calco.example.com/api/mcp
```

The client first calls the endpoint without a key. CalCo answers `401` with
a `WWW-Authenticate: Bearer resource_metadata="..."` challenge pointing at
two discovery documents:

- `/.well-known/oauth-protected-resource/api/mcp` names the MCP resource
  and its authorization server.
- `/.well-known/oauth-authorization-server` names the authorize and token
  endpoints.

The client then opens your browser at the authorize endpoint:

1. If you are not signed in to CalCo, the browser goes to the normal CalCo
   login page and returns to the authorize page afterwards.
2. CalCo fetches and checks the client's metadata document, then shows a
   consent page naming the client (for example `OpenCode`), its full client
   ID (the metadata document URL), the full redirect URI the code will be
   sent to, and the access being granted.
3. Choose **Approve** only if you just started this connection from that
   application. **Deny** sends an `access_denied` result back instead and
   creates nothing.

On approval CalCo creates a personal API key named `OAuth: <client name>`
(for example `OAuth: OpenCode`) with no expiry. The client exchanges the
one-time authorization code for that key and uses it as its bearer token; you
never see or copy the key. The scope is `read_write` by default (including
a space-delimited scope list such as `read read_write` that contains
`read_write`), or `read` only if every token in the requested list is
`read`.

The key is ordinary in every other respect: find it in **Settings > API
keys**, and revoke it there at any time; revocation takes effect immediately.
Reconnecting the same client replaces its previous `OAuth: <client name>`
key with a new one. Keys you created manually, manual bearer setup, and every
existing scope rule are unchanged.

OAuth sign-in is available only when the server operator has enabled it (see
[deployment.md](deployment.md)). Otherwise the `401` challenge is a plain
`Bearer` challenge and manual keys are the only option.

Available tools:

| Tool | Arguments | Key scope | Result |
| --- | --- | --- | --- |
| `search_foods` | `query`, optional `scope` (`all`, `custom`, or `history`) | `read` or `read_write` | Search the shared food catalog using the same scope rules as `/api/foods/search`. |
| `get_food` | `food_id` | `read` or `read_write` | Read a food's details, nutrients per 100 g, servings, and allowed units. |
| `list_logs` | `log_date` (`YYYY-MM-DD`) | `read` or `read_write` | List the caller's food logs for one day, ordered like `GET /api/logs`. |
| `get_daily_summary` | `from_date`, `to_date` (`YYYY-MM-DD`) | `read` or `read_write` | Read the caller's daily calorie and macro totals. |
| `create_log` | `log_date`, optional `meal_slot`, optional `device_timezone`, `item`, `quantity`, optional `notes`, optional `idempotency_key` | `read_write` only | Create one food log and return the shared REST log shape. |
| `delete_log` | `log_id` | `read_write` only | Permanently delete one of the caller's food logs; returns `{"deleted": true}`. |

`create_log.item` is `{"type": "product", "id": "<uuid>"}` or
`{"type": "meal", "id": "<uuid>"}`. `create_log.quantity` is
`{"amount": 150, "unit": "g"}`. Ownership fields such as `user_id`,
`profile_id`, or `owner_id` are not part of any tool schema and are ignored
if sent; a created log always belongs to the key's owner.

A `read` key discovers only the four read tools in `tools/list`; a
`read_write` key discovers all six. A `read` key that calls `create_log` or
`delete_log` receives an MCP tool error with `isError: true` and the text
`read_write API key scope required`, not an HTTP `403`. Argument
deserialization happens first, so malformed arguments surface a deserialize
tool error instead of the scope text.

### MCP Idempotency

`create_log` follows the same `idempotency_key` semantics as
`POST /api/logs` (see Single-Log Idempotency (Legacy) below). It accepts an
optional key of 1 to 128 characters; empty or whitespace-only keys, and keys
containing control characters, are rejected.
The key is scoped to your profile and is never returned in responses.

- Repeating the same key with the same request returns the existing log.
- Reusing the same key with a different request is a tool error:
  `idempotency_key was already used with a different request`. Nothing is
  written.
- Omitting the key creates a new log on every call.

The MCP response has no `replayed` flag. REST signals a replay with `200 OK`
versus `201 Created`; MCP returns the same log shape either way, so a retry
is recognisable by the returned log `id`. Deleting the log frees its key: a
delayed retry of the original create after a delete creates the log again.
Use a new key for each intended write, and reuse the same key only when
retrying that write.

`delete_log` itself is not idempotent: a second delete returns a
`resource not found` tool error.

Tool failures are MCP tool errors (`isError: true`), not the REST error
envelope. Missing or foreign resources return safe `food not found` /
`resource not found` text, and unexpected internal failures return a generic
`internal service error`. POST JSON to the exact `/api/mcp` path (subpaths
return `404`) with `Content-Type: application/json` and an `Accept` header
that includes both `application/json` and `text/event-stream`. Request
bodies are limited to 64 KiB, `search_foods.query` to 256 characters, and
the summary range to the same limit as the REST endpoint. The `Host` header
is validated against `MCP_ALLOWED_HOSTS`; a browser `Origin` header is
validated against `CORS_ALLOWED_ORIGINS` (see
[deployment.md](deployment.md)). Requests without an `Origin` header, such
as server-side MCP clients, do not need a CORS entry.

For an MCP client without OAuth that accepts an HTTP URL and request
headers, configure the URL as `https://calco.example.com/api/mcp` and set its
`Authorization` header to a bearer key using the client's
environment-variable or secret
substitution mechanism. The key must reach every HTTP request the client
makes to that URL; some clients require explicit header configuration rather
than inheriting a shell variable. Only connect trusted clients, with the
minimum necessary scope.

Only the six tools above are exposed over MCP. Log updates, ad-hoc and
batch logging, meal and custom-food management, goal and diary-preference
editing, resources, and prompts are not available over MCP.

### MCP Write Example

Create a lunch log with a `read_write` key. Use a stable key per intended
write, and reuse it only for retries of that write:

```bash
curl -sS -X POST "$CALCO_BASE_URL/api/mcp" \
  -H "Authorization: Bearer $CALCO_API_KEY" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{
    "jsonrpc": "2.0",
    "id": 1,
    "method": "tools/call",
    "params": {
      "name": "create_log",
      "arguments": {
        "log_date": "2026-10-26",
        "meal_slot": "lunch",
        "item": { "type": "product", "id": "<product-id>" },
        "quantity": { "amount": 150, "unit": "g" },
        "idempotency_key": "diary-2026-10-26-lunch-1"
      }
    }
  }'
```

`delete_log` takes `{"log_id": "<log-id>"}` and returns
`{"deleted": true}`. It is destructive and cannot be undone; do not retry
deletes automatically.

## Read Examples

List the owner's logs for a date:

```bash
curl -sS "$CALCO_BASE_URL/api/logs?log_date=2026-10-26" \
  -H "Authorization: Bearer $CALCO_API_KEY"
```

Read the day's calorie and macro summary:

```bash
curl -sS \
  "$CALCO_BASE_URL/api/logs/summary?from_date=2026-10-26&to_date=2026-10-26" \
  -H "Authorization: Bearer $CALCO_API_KEY"
```

Search the shared catalog or list meals:

```bash
curl -sS -G "$CALCO_BASE_URL/api/foods/search" \
  --data-urlencode "q=paneer" \
  -H "Authorization: Bearer $CALCO_API_KEY"

curl -sS "$CALCO_BASE_URL/api/meals" \
  -H "Authorization: Bearer $CALCO_API_KEY"
```

Read endpoints include `GET /api/logs`, `GET /api/logs/summary`,
`GET /api/logs/recent-items`, `GET /api/logs/latest-slots`,
`GET /api/foods/search`, `GET /api/foods/categories`, `GET /api/foods/{id}`,
`GET /api/foods/custom`, `GET /api/nutrients`, `GET /api/units`,
`GET /api/nutrition/details`, `GET /api/meals`, `GET /api/goal`, and
`GET /api/diary-preferences`. `POST /api/logs/last-used` is also read-scoped
because it only returns prefill data.

## Write Examples

A `read_write` key can create a food log for the owner:

```bash
curl -sS -X POST "$CALCO_BASE_URL/api/logs" \
  -H "Authorization: Bearer $CALCO_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "log_date": "2026-10-26",
    "meal_slot": "lunch",
    "item": { "type": "product", "id": "<product-id>" },
    "quantity": { "amount": 150, "unit": "g" }
  }'
```

The same scope covers the normal write routes for logs, custom foods, meals,
goals, and diary preferences:

- `POST /api/logs`, `POST /api/logs/ad-hoc`, `POST /api/logs/batch`,
  `PUT /api/logs/{id}`, `DELETE /api/logs/{id}`
- `POST /api/foods/custom`, `PUT /api/foods/custom/{id}`,
  `DELETE /api/foods/custom/{id}`
- `POST /api/meals`, `PUT /api/meals/{id}`, `DELETE /api/meals/{id}`
- `PUT /api/goal`, `PUT /api/diary-preferences`

A `read` key calling one of these routes receives `403 insufficient_scope`; the
request is rejected before any user data is changed. Key metadata such as
`last_used_at` may still be updated during authentication.

### Single-Log Idempotency (Legacy)

CalCo does not provide automatic replay or duplicate-submission protection for
food-log creation. A retried create may produce a duplicate log, which can be
deleted manually; see the accepted no-replay-protection decision (2026-11-20).
The optional single-log `idempotency_key` support described below is pre-existing
behavior retained for compatibility, not a general replay-protection contract
for ad-hoc or batch creates. The abandoned version-2 operation-journal
migrations were removed after confirming they were not applied outside isolated
tests; only the pre-existing single-log idempotency behavior remains.

Scripts can make `POST /api/logs` retry-safe by supplying an optional
`idempotency_key`:

```bash
curl -sS -X POST "$CALCO_BASE_URL/api/logs" \
  -H "Authorization: Bearer $CALCO_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "log_date": "2026-10-26",
    "meal_slot": "lunch",
    "item": { "type": "product", "id": "<product-id>" },
    "quantity": { "amount": 150, "unit": "g" },
    "idempotency_key": "lunch-2026-10-26-product-id-1"
  }'
```

Keys are 1 to 128 characters, must not be blank, and reject control characters.
They are scoped to your profile, may be reused by another user, and are never
included in responses. The server stores a SHA-256 fingerprint of the validated
request on the log. The first create returns `201 Created`. Retrying the same
validated input with the same key returns `200 OK` and the existing log, even if
that log was edited later or its catalog item changed. Reusing the key with a
different input returns `409 conflict`.

Deleting the log also deletes its key. A delayed retry with the same key and
input after a successful delete creates a new log with `201 Created`, so do not
rely on a key to detect a delete that happened between retries.

`POST /api/logs/batch` does not accept idempotency keys. Supplying
`idempotency_key` in a batch item, including an explicit `null`, is a validation
error; it is not silently ignored.

## Revocation

Revoke a key from **Settings** > **API keys**. Revocation takes effect
immediately for subsequent requests. Revoke any key that may have leaked or is
no longer in use.

Do not try to edit or extend an existing key. Create a replacement and revoke
the old key.

## Expiry, Password Resets, And Account Status

- Keys expire at their configured `expires_at`. An expired key returns
  `401 invalid_api_key`.
- Keys do not auto-renew. Create a new key when the old one expires.
- An admin password reset or account disable invalidates every existing key
  through the identity security stamp. Re-enabling the account does not restore
  old keys, because the security stamp remains rotated.
- Self-service password change is planned, not implemented. Until then, an admin
  password reset is the only password-change path.
- Key metadata includes `created_at`, `last_used_at`, and `expires_at`.
  `last_used_at` is refreshed best-effort and application-throttled to roughly
  once per 60 seconds. A failed metadata write does not fail authentication, so
  the value can remain stale. Concurrent requests may both refresh the
  timestamp.

## Do Not Use Keys In Browser Apps

Never put a CalCo API key in browser JavaScript, a single-page app, a mobile app,
`localStorage`, or any other client distributed to other people. Anyone who can
load the app can read the key and act as the owner.

The backend allows the `Authorization` header through CORS so trusted tools can
call the API, but CORS does not make an embedded secret safe. Browser clients
should use the normal CalCo login and session cookie.

> **Warning:** `CORS_ALLOWED_ORIGINS` is a credential-minting trust boundary.
> When it is non-empty, the backend enables credentialed CORS for exactly those
> origins. Any listed origin can use a signed-in user's session cookie to call
> the key-management route and read the raw token from the create response. List
> only first-party origins you control; never add third-party or untrusted
> origins.

Use API keys from server-side scripts or local tools on a machine you control.

## Shared Catalog And Meal Visibility

Personal API keys do not change CalCo's visibility rules:

- Food logs, goals, and diary preferences are user-owned.
- Catalog products, including custom foods, are globally visible to
  authenticated users. Custom-food writes remain creator-only.
- Meals are globally visible to authenticated users; writes remain
  creator-owned.
- `GET /api/foods/custom` lists all custom foods, not only the caller's.

A key can read shared catalog and meal data that any signed-in user can read. It
cannot read another user's logs, goals, diary preferences, or other user-owned
data; existing owner checks still apply.

If you need strict private custom foods or meals, that requires a separate
product change. Do not rely on API-key scopes to provide that isolation.

## Common Errors

| Status | Code | Meaning |
| --- | --- | --- |
| `401` | `invalid_api_key` | The bearer token on a user-data route is malformed, invalid, expired, revoked, or invalidated by a security-stamp change. |
| `401` | `unauthorized` (or session error) | A bearer token was sent to a browser-session-only route (key management, assistant, admin, or import) without a valid session cookie. These routes ignore `Authorization`. |
| `403` | `insufficient_scope` | The key is valid but its scope does not permit the route. |
| `404` | `api_key_not_found` | A key-management route referenced a key that does not exist for this user. |
| `409` | `conflict` | A log `idempotency_key` was reused with a different request. |
| `409` | `api_key_limit_reached` | The account is at its soft limit of 10 active keys; revoke an unused key and retry. |
| `400` | `invalid_api_key_name` | The key name is empty, whitespace-only/invisible-only, too long, or contains a forbidden control/invisible formatting character. |
| `400` | `invalid_api_key_scope` | The scope is not `read` or `read_write`. |
| `400` | `invalid_api_key_expiry` | `expires_in_days` is outside 1 to 3650. |

API errors use the normal CalCo error envelope:

```json
{
  "error": {
    "code": "insufficient_scope",
    "message": "..."
  }
}
```

See [backend.md](backend.md) for route-level scope mappings and implementation
details.
