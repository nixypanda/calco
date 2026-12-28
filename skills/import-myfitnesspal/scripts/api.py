"""Small CalCo API client. The key comes only from the environment and is never printed or stored."""

from __future__ import annotations

import json
import os
import re
import urllib.error
import urllib.request
from http.client import HTTPException
from typing import Any
from urllib.parse import urlencode, urlsplit

from common import Stop, digest

TIMEOUT_SECONDS = 60


class ApiError(Stop):
    def __init__(self, status: int, message: str) -> None:
        super().__init__(message)
        self.status = status


class Uncertain(Stop):
    """The request may or may not have taken effect."""


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    # Following a redirect would send the key to whatever host it names.
    def redirect_request(self, *_args: Any, **_kwargs: Any) -> None:
        return None


class Api:
    def __init__(self, url: str, key: str) -> None:
        if not re.fullmatch(r"[!-~]+", key):
            raise Stop("CALCO_API_KEY contains spaces, line breaks or unusual characters. Copy the key again.")
        try:
            parts = urlsplit(url.strip())
            _ = parts.port
        except ValueError:
            raise Stop("CALCO_API_URL is not a valid address.") from None
        local = parts.hostname in ("localhost", "127.0.0.1", "::1")
        if parts.scheme != "https" and not (parts.scheme == "http" and local):
            raise Stop("CALCO_API_URL must start with https:// (http:// is allowed only for localhost).")
        if not parts.hostname or parts.username or parts.password or parts.query or parts.fragment:
            raise Stop("CALCO_API_URL must be a plain address such as https://calco.example.com")
        path = parts.path.rstrip("/").removesuffix("/api")
        self.server = f"{parts.scheme}://{parts.netloc.lower()}{path}"
        self.key_hash = digest(["calco-key", key])
        self._key = key
        self._opener = urllib.request.build_opener(_NoRedirect)

    @classmethod
    def from_env(cls) -> Api:
        url, key = os.environ.get("CALCO_API_URL", ""), os.environ.get("CALCO_API_KEY", "").strip()
        if not url.strip():
            raise Stop("Set CALCO_API_URL to your CalCo address. There is no default.")
        if not key:
            raise Stop("Set CALCO_API_KEY in your shell. Do not paste the key into the chat.")
        return cls(url, key)

    def call(self, method: str, path: str, body: Any = None, *, query: dict[str, str] | None = None) -> Any:
        url = f"{self.server}/api{path}" + (f"?{urlencode(query)}" if query else "")
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(url, data=data, method=method)
        request.add_header("Authorization", f"Bearer {self._key}")
        request.add_header("Accept", "application/json")
        request.add_header("User-Agent", "calco-mfp-import/1")
        if data is not None:
            request.add_header("Content-Type", "application/json")
        what = f"{method} {path}"
        try:
            with self._opener.open(request, timeout=TIMEOUT_SECONDS) as response:
                text = response.read().decode()
            return json.loads(text) if text else None
        except urllib.error.HTTPError as error:
            detail = error.read().decode(errors="replace")[:300].replace(self._key, "[key]")
            if error.code == 401:
                raise ApiError(401, "CalCo rejected the API key. Check that it is current and belongs to this server.") from None
            if error.code == 403:
                raise ApiError(403, "This API key may not do that. Create one with read_write access.") from None
            if error.code >= 500:
                raise Uncertain(f"{what} failed on the server ({error.code}): {detail}") from None
            raise ApiError(error.code, f"{what} was refused ({error.code}): {detail}") from None
        except (urllib.error.URLError, OSError, HTTPException, ValueError) as error:
            reason = str(getattr(error, "reason", error)).replace(self._key, "[key]")
            raise Uncertain(f"{what} got no usable answer: {reason}") from None

    def find(self, path: str) -> Any | None:
        """GET one object, or None when it does not exist."""
        try:
            return self.call("GET", path)
        except ApiError as error:
            if error.status == 404:
                return None
            raise


def per_100g(food: dict[str, Any]) -> dict[str, float]:
    return {n["code"]: float(n["amount_per_100g"]) for n in food.get("nutrients", [])}
