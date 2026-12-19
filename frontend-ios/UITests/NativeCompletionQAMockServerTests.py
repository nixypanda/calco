#!/usr/bin/env python3
"""Focused contract tests for NativeCompletionQAMockServer.

Run directly:
  python3 frontend-ios/UITests/NativeCompletionQAMockServerTests.py
"""

from __future__ import annotations

import json
import threading
import time
import unittest
import unittest.mock
import urllib.error
import urllib.request
import uuid
from http.server import ThreadingHTTPServer

import NativeCompletionQAMockServer as mock


class MockContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), mock.Handler)
        cls.server.state = mock.FixtureState()  # type: ignore[attr-defined]
        cls.server.verbose = False  # type: ignore[attr-defined]
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.base = f"http://127.0.0.1:{cls.server.server_port}"
        cls.cookie = ""

    @classmethod
    def tearDownClass(cls) -> None:
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join(timeout=2)

    def setUp(self) -> None:
        response = self.request("POST", "/__qa/reset", {"today": "2026-11-19"})
        self.assertEqual(response[0], 200)
        login = self.request(
            "POST",
            "/api/auth/login",
            {"username": mock.FIXTURE_USERNAME, "password": mock.FIXTURE_PASSWORD},
        )
        self.assertEqual(login[0], 200)
        self.cookie = login[2].headers["Set-Cookie"].split(";", 1)[0]

    def request(
        self,
        method: str,
        path: str,
        body: dict | None = None,
        headers: dict[str, str] | None = None,
        timeout: float = 5.0,
    ) -> tuple[int, dict, object]:
        data = None if body is None else json.dumps(body).encode()
        return self.request_raw(
            method,
            path,
            data,
            "application/json" if data is not None else None,
            headers,
            timeout,
        )

    def request_raw(
        self,
        method: str,
        path: str,
        data: bytes | None,
        content_type: str | None,
        headers: dict[str, str] | None = None,
        timeout: float = 5.0,
    ) -> tuple[int, dict, object]:
        request = urllib.request.Request(self.base + path, data=data, method=method)
        request.add_header("Accept", "application/json")
        if content_type is not None:
            request.add_header("Content-Type", content_type)
        for name, value in (headers or {}).items():
            request.add_header(name, value)
        if self.cookie:
            request.add_header("Cookie", self.cookie)
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                raw = response.read()
                return (
                    response.status,
                    json.loads(raw) if raw else {},
                    response,
                )
        except urllib.error.HTTPError as error:
            raw = error.read()
            result = (error.code, json.loads(raw) if raw else {}, error)
            error.close()
            return result

    def multipart_draft(
        self,
        purpose: str,
        text: str = "draft this food",
        photos: list[tuple[str, str, bytes]] | None = None,
    ) -> tuple[int, dict, object]:
        boundary = "contract-boundary-" + uuid.uuid4().hex
        conversation = json.dumps(
            {
                "purpose": purpose,
                "turns": [{"role": "user", "text": text}],
            }
        )
        chunks = [
            (
                f"--{boundary}\r\n"
                'Content-Disposition: form-data; name="conversation"\r\n'
                "Content-Type: application/json\r\n\r\n"
                f"{conversation}\r\n"
            ).encode()
        ]
        for filename, content_type, data in photos or []:
            chunks.append(
                (
                    f"--{boundary}\r\n"
                    f'Content-Disposition: form-data; name="photos"; filename="{filename}"\r\n'
                    f"Content-Type: {content_type}\r\n\r\n"
                ).encode()
            )
            chunks.append(data)
            chunks.append(b"\r\n")
        chunks.append(f"--{boundary}--\r\n".encode())
        return self.request_raw(
            "POST",
            "/api/ai/custom-food/draft",
            b"".join(chunks),
            f"multipart/form-data; boundary={boundary}",
        )

    def multipart_raw(self, parts: list[tuple[str, bytes]]) -> tuple[int, dict, object]:
        boundary = "contract-boundary-" + uuid.uuid4().hex
        conversation = json.dumps(
            {
                "purpose": "custom_food",
                "turns": [{"role": "user", "text": "draft this food"}],
            }
        )
        chunks = [
            (
                f"--{boundary}\r\n"
                'Content-Disposition: form-data; name="conversation"\r\n'
                "Content-Type: application/json\r\n\r\n"
                f"{conversation}\r\n"
            ).encode()
        ]
        for headers, data in parts:
            chunks.append(f"--{boundary}\r\n{headers}\r\n\r\n".encode())
            chunks.append(data)
            chunks.append(b"\r\n")
        chunks.append(f"--{boundary}--\r\n".encode())
        return self.request_raw(
            "POST",
            "/api/ai/custom-food/draft",
            b"".join(chunks),
            f"multipart/form-data; boundary={boundary}",
        )

    def login(self) -> None:
        login = self.request(
            "POST",
            "/api/auth/login",
            {"username": mock.FIXTURE_USERNAME, "password": mock.FIXTURE_PASSWORD},
        )
        self.assertEqual(login[0], 200)
        self.cookie = login[2].headers["Set-Cookie"].split(";", 1)[0]

    def state(self) -> dict:
        return self.request("GET", "/__qa/state")[1]

    @staticmethod
    def batch_body() -> dict:
        base = {
            "log_date": "2026-11-19",
            "meal_slot": "breakfast",
            "item": {"type": "product", "id": "qa-apple"},
            "quantity": {"amount": "100", "unit": "g"},
        }
        return {
            "items": [
                base,
                {
                    **base,
                    "meal_slot": "lunch",
                    "item": {"type": "product", "id": "qa-pear"},
                },
            ]
        }

    def wait_for_in_flight(self, expected: int, timeout: float = 5.0) -> dict:
        deadline = time.monotonic() + timeout
        while True:
            snapshot = self.state()
            if snapshot["log_batch_post_in_flight"] == expected:
                return snapshot
            if time.monotonic() >= deadline:
                self.fail(f"Batch in-flight never reached {expected}: {snapshot}")
            time.sleep(0.01)

    def reset_and_login(self, body: dict | None = None) -> None:
        payload = {"today": "2026-11-19"} if body is None else body
        reset = self.request("POST", "/__qa/reset", payload)
        self.assertEqual(reset[0], 200)
        self.login()

    @staticmethod
    def keyed_log_body(
        key: str,
        *,
        log_date: str = "2026-11-19",
        meal_slot: str | None = "breakfast",
        item_type: str = "product",
        item_id: str = "qa-apple",
        amount: str = "100",
        unit: str = "g",
        notes: str | None = None,
        **extra,
    ) -> dict:
        body = {
            "log_date": log_date,
            "meal_slot": meal_slot,
            "item": {"type": item_type, "id": item_id},
            "quantity": {"amount": amount, "unit": unit},
            "notes": notes,
            "idempotency_key": key,
        }
        body.update(extra)
        return body

    def test_session_identity_and_profile_are_distinct_valid_uuids(self) -> None:
        status, payload, _ = self.request("GET", "/api/auth/session")
        self.assertEqual(status, 200)
        identity = payload["identity"]["id"]
        profile = payload["profile"]["id"]
        self.assertNotEqual(identity, profile)
        uuid.UUID(identity)
        uuid.UUID(profile)
        self.assertEqual(profile, mock.FIXTURE_PROFILE_ID)

    def test_protected_route_requires_session_cookie(self) -> None:
        saved = self.cookie
        self.cookie = ""
        try:
            status, payload, _ = self.request("GET", "/api/goal")
        finally:
            self.cookie = saved
        self.assertEqual(status, 401)
        self.assertEqual(payload["error"]["code"], "unauthorized")
        status, _, _ = self.request("GET", "/api/goal")
        self.assertEqual(status, 200)

    def test_goal_save_is_effective_only_from_its_local_date(self) -> None:
        historical = "2026-11-18"  # reset(today=2026-11-19) sets historical -1 day
        status, baseline, _ = self.request("GET", f"/api/goal?date={historical}")
        self.assertEqual(status, 200)
        self.assertEqual(baseline["calorie_target"], 2000)
        self.assertIsNone(baseline["effective_from"])

        status, saved, _ = self.request(
            "PUT",
            "/api/goal",
            {"local_date": "2026-11-19", "calorie_target": 2230},
        )
        self.assertEqual(status, 200)
        self.assertEqual(saved["effective_from"], "2026-11-19")

        status, before, _ = self.request("GET", f"/api/goal?date={historical}")
        self.assertEqual(status, 200)
        self.assertEqual(
            before["calorie_target"],
            2000,
            "A save effective today must not rewrite an earlier day's goal.",
        )
        status, today, _ = self.request("GET", "/api/goal?date=2026-11-19")
        self.assertEqual(today["calorie_target"], 2230)
        self.assertEqual(today["effective_from"], "2026-11-19")

    def test_capabilities_endpoint_is_absent(self) -> None:
        status, payload, _ = self.request("GET", "/api/capabilities")
        self.assertEqual(status, 404)
        self.assertEqual(payload["error"]["code"], "not_found")

    def test_legacy_account_binding_header_is_rejected(self) -> None:
        status, payload, _ = self.request(
            "GET",
            "/api/goal",
            headers={mock.LEGACY_ACCOUNT_HEADER: mock.FIXTURE_PROFILE_ID},
        )
        self.assertEqual(status, 400)
        self.assertEqual(payload["error"]["code"], "unexpected_account_header")

    def test_nutrient_catalog_has_all_four_required_definitions(self) -> None:
        status, payload, _ = self.request("GET", "/api/nutrients")
        self.assertEqual(status, 200)
        rows = {row["code"]: row for row in payload["items"]}
        expected = {
            "ENERGY_KCAL": "kcal",
            "PROTEIN_G": "g",
            "CARBS_G": "g",
            "FAT_G": "g",
        }
        for code, unit in expected.items():
            self.assertIn(code, rows)
            self.assertEqual(rows[code]["unit"], unit)

    def test_known_barcode_returns_decodable_qa_apple_with_lookup_note(self) -> None:
        status, payload, _ = self.request(
            "GET", f"/api/foods/barcode/{mock.QA_APPLE_BARCODE}"
        )
        self.assertEqual(status, 200)
        self.assertEqual(
            payload["lookup"],
            {
                "origin": "open_food_facts",
                "note": "Imported from Open Food Facts",
            },
        )

        detail_status, detail, _ = self.request("GET", "/api/foods/qa-apple")
        self.assertEqual(detail_status, 200)
        product = {key: value for key, value in payload.items() if key != "lookup"}
        self.assertEqual(product, detail)
        self.assertEqual(
            set(product),
            {
                "id",
                "source",
                "source_id",
                "visibility",
                "barcode",
                "name",
                "brand",
                "categories",
                "default_quantity",
                "default_unit",
                "nutrition_summary",
                "nutrients",
                "servings",
                "allowed_units",
            },
        )
        self.assertEqual(product["id"], "qa-apple")
        self.assertEqual(product["barcode"], mock.QA_APPLE_BARCODE)
        self.assertEqual(
            product["nutrition_summary"]["per_100g"]["energy_kcal"], "100"
        )
        self.assertTrue(product["nutrients"])
        self.assertTrue(product["servings"])
        self.assertTrue(product["allowed_units"])

    def test_unknown_valid_barcode_remains_not_found(self) -> None:
        status, payload, _ = self.request("GET", "/api/foods/barcode/0012345")
        self.assertEqual(status, 404)
        self.assertEqual(
            payload,
            {"error": {"code": "not_found", "message": "Fixture barcode not found."}},
        )

    def test_custom_food_create_detail_and_delete_keep_nutrients(self) -> None:
        body = {
            "name": "Contract Custom Food",
            "brand": "Contract",
            "categories": ["fixture"],
            "default_quantity": 100,
            "default_unit": "g",
            "nutrients": [
                {"code": "ENERGY_KCAL", "amount_per_100g": 100},
                {"code": "PROTEIN_G", "amount_per_100g": 10},
                {"code": "CARBS_G", "amount_per_100g": 20},
                {"code": "FAT_G", "amount_per_100g": 5},
            ],
            "servings": [{"unit": "pack", "grams_per_unit": 80}],
        }
        status, payload, _ = self.request(
            "POST",
            "/api/foods/custom",
            body,
        )
        self.assertEqual(status, 201)
        food_id = payload["id"]
        status, detail, _ = self.request(
            "GET",
            f"/api/foods/{food_id}",
        )
        self.assertEqual(status, 200)
        self.assertEqual(detail["name"], "Contract Custom Food")
        amounts = {
            row["code"]: (row["amount_per_100g"], row["unit"])
            for row in detail["nutrients"]
        }
        self.assertEqual(amounts["ENERGY_KCAL"], ("100", "kcal"))
        self.assertEqual(amounts["PROTEIN_G"], ("10", "g"))
        self.assertEqual(amounts["CARBS_G"], ("20", "g"))
        self.assertEqual(amounts["FAT_G"], ("5", "g"))
        self.assertEqual(
            detail["servings"],
            [{"unit": "pack", "grams_per_unit": "80"}],
        )
        status, _, _ = self.request(
            "DELETE",
            f"/api/foods/custom/{food_id}",
        )
        self.assertEqual(status, 204)
        state = self.request("GET", "/__qa/state")[1]
        self.assertEqual(state["custom_food_create_count"], 1)
        self.assertEqual(state["custom_food_delete_count"], 1)
        self.assertEqual(state["custom_food_delete_attempts"], 1)
        self.assertEqual(state["custom_food_count"], 0)
        goal = self.request("GET", "/api/goal")[1]
        self.assertEqual(state["goal"], goal)
        self.assertEqual(
            state["preferences"], self.request("GET", "/api/diary-preferences")[1]
        )

    def create_custom_food(self, name: str = "Attempt Counter Food") -> str:
        status, payload, _ = self.request(
            "POST",
            "/api/foods/custom",
            {
                "name": name,
                "nutrients": [
                    {"code": "ENERGY_KCAL", "amount_per_100g": 100},
                    {"code": "PROTEIN_G", "amount_per_100g": 10},
                    {"code": "CARBS_G", "amount_per_100g": 20},
                    {"code": "FAT_G", "amount_per_100g": 5},
                ],
            },
        )
        self.assertEqual(status, 201)
        return payload["id"]

    def test_custom_food_delete_attempts_count_success_missing_and_reset(self) -> None:
        food_id = self.create_custom_food("Attempts Custom Food")
        state = self.state()
        self.assertEqual(state["custom_food_delete_attempts"], 0)
        self.assertEqual(state["custom_food_delete_count"], 0)

        status, _, _ = self.request("DELETE", f"/api/foods/custom/{food_id}")
        self.assertEqual(status, 204)
        state = self.state()
        self.assertEqual(state["custom_food_delete_attempts"], 1)
        self.assertEqual(state["custom_food_delete_count"], 1)
        self.assertEqual(state["custom_food_count"], 0)

        status, _, _ = self.request("DELETE", f"/api/foods/custom/{food_id}")
        self.assertEqual(status, 404)
        state = self.state()
        self.assertEqual(state["custom_food_delete_attempts"], 2)
        self.assertEqual(state["custom_food_delete_count"], 1)
        self.assertEqual(state["custom_food_count"], 0)

        status, _, _ = self.request(
            "DELETE", "/api/foods/custom/missing-custom-food"
        )
        self.assertEqual(status, 404)
        state = self.state()
        self.assertEqual(state["custom_food_delete_attempts"], 3)
        self.assertEqual(state["custom_food_delete_count"], 1)
        self.assertEqual(state["meal_delete_attempts"], 0)

        reset = self.request("POST", "/__qa/reset", {"today": "2026-11-19"})
        self.assertEqual(reset[0], 200)
        state = self.state()
        self.assertEqual(state["custom_food_delete_attempts"], 0)
        self.assertEqual(state["custom_food_delete_count"], 0)
        self.assertEqual(state["custom_food_count"], 0)
        self.assertEqual(state["meal_delete_attempts"], 0)
        self.assertEqual(state["meal_delete_count"], 0)

    def test_assistant_status_and_multipart_drafts_are_purpose_exact(self) -> None:
        status, payload, _ = self.request(
            "GET",
            "/api/ai/food-assistant/status",
        )
        self.assertEqual(status, 200)
        self.assertFalse(payload["enabled"])

        reset = self.request(
            "POST",
            "/__qa/reset",
            {"today": "2026-11-19", "assistant_enabled": True},
        )
        self.assertEqual(reset[0], 200)
        self.login()
        status, payload, _ = self.request(
            "GET",
            "/api/ai/food-assistant/status",
        )
        self.assertEqual(status, 200)
        self.assertTrue(payload["enabled"])

        status, draft, _ = self.multipart_draft("custom_food")
        self.assertEqual(status, 200)
        self.assertEqual(draft["status"], "draft_ready")
        self.assertIsNone(draft["suggested_log"])
        amounts = {
            row["code"]: row["amount_per_100g"]
            for row in draft["draft"]["nutrients"]
        }
        self.assertEqual(
            amounts,
            {
                "ENERGY_KCAL": "380",
                "PROTEIN_G": "13.5",
                "CARBS_G": "60.25",
                "FAT_G": "7.5",
            },
        )
        self.assertEqual(
            draft["draft"]["servings"],
            [{"unit": "bowl", "grams_per_unit": "40"}],
        )
        self.assertFalse(draft["warnings"] == [])

        status, ad_hoc, _ = self.multipart_draft("ad_hoc_log")
        self.assertEqual(status, 200)
        self.assertEqual(
            ad_hoc["suggested_log"],
            {"amount": "1", "unit": "bowl", "total_weight_grams": "40"},
        )
        state = self.request("GET", "/__qa/state")[1]
        self.assertEqual(state["assistant_draft_request_count"], 2)
        self.assertEqual(state["assistant_last_purpose"], "ad_hoc_log")
        self.assertEqual(state["custom_food_create_count"], 0)
        self.assertEqual(state["log_post_attempts"], 0)

    def test_assistant_supports_images_follows_reset_flag(self) -> None:
        self.reset_and_login({"today": "2026-11-19", "assistant_enabled": True})
        status, payload, _ = self.request("GET", "/api/ai/food-assistant/status")
        self.assertEqual(status, 200)
        self.assertIs(payload["enabled"], True)
        self.assertIs(payload["supports_images"], False)
        state = self.state()
        self.assertIs(state["assistant_supports_images"], False)
        self.assertEqual(state["assistant_photo_parts"], 0)

        reset = self.request(
            "POST",
            "/__qa/reset",
            {
                "today": "2026-11-19",
                "assistant_enabled": True,
                "assistant_supports_images": True,
            },
        )
        self.assertEqual(reset[0], 200)
        self.login()
        status, payload, _ = self.request("GET", "/api/ai/food-assistant/status")
        self.assertEqual(status, 200)
        self.assertIs(payload["enabled"], True)
        self.assertIs(payload["supports_images"], True)
        self.assertIs(self.state()["assistant_supports_images"], True)

        self.reset_and_login({"today": "2026-11-19", "assistant_enabled": True})
        status, payload, _ = self.request("GET", "/api/ai/food-assistant/status")
        self.assertEqual(status, 200)
        self.assertIs(payload["supports_images"], False)

    def test_assistant_draft_accepts_and_records_photo_parts(self) -> None:
        self.reset_and_login({
            "today": "2026-11-19",
            "assistant_enabled": True,
            "assistant_supports_images": True,
        })
        status, draft, _ = self.multipart_draft(
            "custom_food",
            photos=[
                ("photo-1.jpg", "image/jpeg", b"\xff\xd8\xff\xe0jpeg-one"),
                ("photo-2.jpg", "image/jpeg", b"\xff\xd8\xff\xe0jpeg-two"),
            ],
        )
        self.assertEqual(status, 200)
        self.assertEqual(draft["status"], "draft_ready")
        self.assertEqual(draft["draft"]["name"], "Native QA AI Oats")
        amounts = {
            row["code"]: row["amount_per_100g"]
            for row in draft["draft"]["nutrients"]
        }
        self.assertEqual(
            amounts,
            {
                "ENERGY_KCAL": "380",
                "PROTEIN_G": "13.5",
                "CARBS_G": "60.25",
                "FAT_G": "7.5",
            },
        )
        self.assertEqual(
            draft["draft"]["servings"],
            [{"unit": "bowl", "grams_per_unit": "40"}],
        )
        self.assertEqual(
            draft["assistant_message"],
            "Fixture draft ready for explicit Library review.",
        )
        state = self.state()
        self.assertEqual(state["assistant_draft_request_count"], 1)
        self.assertEqual(state["assistant_last_purpose"], "custom_food")
        self.assertEqual(state["assistant_photo_parts"], 2)
        self.assertEqual(state["custom_food_create_count"], 0)
        self.assertEqual(state["log_post_attempts"], 0)

        status, text_only, _ = self.multipart_draft("custom_food")
        self.assertEqual(status, 200)
        self.assertEqual(text_only["status"], "draft_ready")
        state = self.state()
        self.assertEqual(state["assistant_draft_request_count"], 2)
        self.assertEqual(state["assistant_photo_parts"], 0)
        self.assertEqual(state["assistant_photo_bytes"], [])
        self.assertEqual(state["assistant_last_purpose"], "custom_food")

        status, four, _ = self.multipart_draft(
            "custom_food",
            photos=[
                (
                    f"photo-{index}.jpg",
                    "image/jpeg",
                    b"\xff\xd8\xff\xe0four-" + bytes([index]),
                )
                for index in range(1, 5)
            ],
        )
        self.assertEqual(status, 200)
        self.assertEqual(four["status"], "draft_ready")
        self.assertEqual(self.state()["assistant_photo_parts"], 4)

        status, mixed, _ = self.multipart_draft(
            "custom_food",
            photos=[
                ("photo-1.png", "image/png", b"\x89PNG\r\n\x1a\npng"),
                ("photo-2.webp", "image/webp", b"RIFF\x00\x00\x00\x00WEBP"),
            ],
        )
        self.assertEqual(status, 200)
        self.assertEqual(mixed["status"], "draft_ready")
        self.assertEqual(self.state()["assistant_photo_parts"], 2)

        crlf_photos = [
            b"\xff\xd8\xff\xe0trailing-crlf\r\n",
            b"\xff\xd8\xff\xe0embedded\r\nmiddle\n",
        ]
        status, binary, _ = self.multipart_draft(
            "custom_food",
            photos=[
                ("photo-1.jpg", "image/jpeg", crlf_photos[0]),
                ("photo-2.jpg", "image/jpeg", crlf_photos[1]),
            ],
        )
        self.assertEqual(status, 200)
        self.assertEqual(binary["status"], "draft_ready")
        state = self.state()
        self.assertEqual(state["assistant_photo_parts"], 2)
        self.assertEqual(
            state["assistant_photo_bytes"],
            [data.hex() for data in crlf_photos],
        )

    def test_assistant_draft_rejects_bad_photo_parts_without_counting_request(self) -> None:
        self.reset_and_login({
            "today": "2026-11-19",
            "assistant_enabled": True,
            "assistant_supports_images": True,
        })
        valid_headers = (
            'Content-Disposition: form-data; name="photos"; filename="photo-1.jpg"\r\n'
            "Content-Type: image/jpeg"
        )
        five_photos = [
            (
                'Content-Disposition: form-data; name="photos"; '
                f'filename="photo-{index}.jpg"\r\nContent-Type: image/jpeg',
                b"\xff\xd8\xff\xe0photo",
            )
            for index in range(1, 6)
        ]
        cases = [
            (five_photos, "too_many_photos"),
            ([(valid_headers.replace("image/jpeg", "image/heic"), b"\xff\xd8\xff\xe0photo")],
             "photo_unsupported_type"),
            ([(valid_headers.replace("image/jpeg", "text/plain"), b"\xff\xd8\xff\xe0photo")],
             "photo_unsupported_type"),
            ([(
                'Content-Disposition: form-data; name="photos"; filename="photo-1.jpg"',
                b"\xff\xd8\xff\xe0photo",
            )], "photo_type_required"),
            ([(
                'Content-Disposition: form-data; name="photos"\r\nContent-Type: image/jpeg',
                b"\xff\xd8\xff\xe0photo",
            )], "photo_file_required"),
            ([(valid_headers, b"")], "photo_empty"),
        ]
        for parts, code in cases:
            with self.subTest(code=code):
                status, payload, _ = self.multipart_raw(parts)
                self.assertEqual(status, 400)
                self.assertEqual(payload["error"]["code"], code)
                state = self.state()
                self.assertEqual(state["assistant_draft_request_count"], 0)
                self.assertEqual(state["assistant_photo_parts"], 0)
                self.assertEqual(state["custom_food_create_count"], 0)

        status, _, _ = self.multipart_draft(
            "custom_food",
            photos=[("photo-1.jpg", "image/jpeg", b"\xff\xd8\xff\xe0valid")],
        )
        self.assertEqual(status, 200)
        state = self.state()
        self.assertEqual(state["assistant_draft_request_count"], 1)
        self.assertEqual(state["assistant_photo_parts"], 1)

        # A rejected request must leave the last accepted request's counters
        # untouched (gap3-tests.md §0.7); use a different purpose so a leak
        # would be visible in assistant_last_purpose too.
        status, payload, _ = self.multipart_draft(
            "ad_hoc_log",
            photos=[("photo-bad.heic", "image/heic", b"\xff\xd8\xff\xe0bad")],
        )
        self.assertEqual(status, 400)
        self.assertEqual(payload["error"]["code"], "photo_unsupported_type")
        state = self.state()
        self.assertEqual(state["assistant_draft_request_count"], 1)
        self.assertEqual(state["assistant_photo_parts"], 1)
        self.assertEqual(state["assistant_last_purpose"], "custom_food")
        self.assertEqual(
            state["assistant_photo_bytes"],
            [b"\xff\xd8\xff\xe0valid".hex()],
        )

        self.reset_and_login({"today": "2026-11-19", "assistant_enabled": True})
        status, payload, _ = self.multipart_draft(
            "custom_food",
            photos=[("photo-1.jpg", "image/jpeg", b"\xff\xd8\xff\xe0valid")],
        )
        self.assertEqual(status, 400)
        self.assertEqual(payload["error"]["code"], "photos_not_supported")
        state = self.state()
        self.assertEqual(state["assistant_draft_request_count"], 0)
        self.assertEqual(state["assistant_photo_parts"], 0)

        boundary = "contract-boundary-extra-field"
        conversation = json.dumps({
            "purpose": "custom_food",
            "turns": [{"role": "user", "text": "draft this food"}],
        })
        body = (
            f"--{boundary}\r\n"
            'Content-Disposition: form-data; name="conversation"\r\n'
            "Content-Type: application/json\r\n\r\n"
            f"{conversation}\r\n"
            f"--{boundary}\r\n"
            'Content-Disposition: form-data; name="unknown"\r\n\r\n'
            "ignored\r\n"
            f"--{boundary}--\r\n"
        ).encode()
        status, payload, _ = self.request_raw(
            "POST",
            "/api/ai/custom-food/draft",
            body,
            f"multipart/form-data; boundary={boundary}",
        )
        self.assertEqual(status, 200)
        self.assertEqual(payload["status"], "draft_ready")

    def test_assistant_draft_does_not_enforce_photo_size_limits(self) -> None:
        # The mock has no 15 MiB per-photo / 40 MiB total enforcement, so no QA
        # journey can exercise the photo_too_large / photos_too_large mapping.
        self.reset_and_login({
            "today": "2026-11-19",
            "assistant_enabled": True,
            "assistant_supports_images": True,
        })
        oversized = b"\xff\xd8\xff\xe0" + b"\x00" * (15 * 1024 * 1024)
        status, draft, _ = self.multipart_draft(
            "custom_food",
            photos=[("photo-1.jpg", "image/jpeg", oversized)],
        )
        self.assertEqual(status, 200)
        self.assertEqual(draft["status"], "draft_ready")
        state = self.state()
        self.assertEqual(state["assistant_photo_parts"], 1)
        self.assertEqual(len(state["assistant_photo_bytes"][0]), len(oversized) * 2)

    def test_meal_crud_is_faithful(self) -> None:
        def assert_saved_meal(expected: dict) -> None:
            saved = self.request("GET", "/__qa/state")[1]["meals"]
            saved_meal = next(row for row in saved if row["id"] == meal_id)
            self.assertEqual(
                {key: saved_meal[key] for key in ("name", "notes", "total_quantity")},
                {key: expected[key] for key in ("name", "notes", "total_quantity")},
            )
            self.assertEqual(
                [
                    {key: component[key] for key in ("item", "quantity")}
                    for component in saved_meal["components"]
                ],
                expected["components"],
            )

        body = {
            "name": "Contract Meal",
            "notes": "contract notes",
            "total_quantity": {"amount": "150", "unit": "g"},
            "components": [
                {
                    "item": {"type": "product", "id": "qa-apple"},
                    "quantity": {"amount": "100", "unit": "g"},
                }
            ],
        }
        status, meal, _ = self.request(
            "POST",
            "/api/meals",
            body,
        )
        self.assertEqual(status, 201)
        meal_id = meal["id"]
        self.assertEqual(meal["name"], "Contract Meal")
        self.assertNotIn("has_missing_components", meal)
        status, detail, _ = self.request(
            "GET",
            f"/api/meals/{meal_id}",
        )
        self.assertEqual(status, 200)
        self.assertEqual(detail["notes"], "contract notes")
        assert_saved_meal(body)
        status, preview, _ = self.request(
            "GET",
            f"/api/meals/{meal_id}/nutrients?amount=100&unit=g",
        )
        self.assertEqual(status, 200)
        self.assertEqual(preview["meal_id"], meal_id)

        repaired = dict(body)
        repaired["notes"] = "updated contract notes"
        status, updated, _ = self.request(
            "PUT",
            f"/api/meals/{meal_id}",
            repaired,
        )
        self.assertEqual(status, 200)
        self.assertEqual(updated["notes"], "updated contract notes")
        assert_saved_meal(repaired)
        status, preview, _ = self.request(
            "GET",
            f"/api/meals/{meal_id}/nutrients?amount=100&unit=g",
        )
        self.assertEqual(status, 200)
        status, _, _ = self.request(
            "DELETE",
            f"/api/meals/{meal_id}",
        )
        self.assertEqual(status, 204)
        state = self.request("GET", "/__qa/state")[1]
        self.assertEqual(state["meal_create_count"], 1)
        self.assertEqual(state["meal_update_count"], 1)
        self.assertEqual(state["meal_delete_count"], 1)
        self.assertEqual(state["meal_delete_attempts"], 1)
        self.assertEqual(state["meal_count"], 1)
        self.assertNotIn(meal_id, [row["id"] for row in state["meals"]])

    def test_meal_delete_attempts_count_success_missing_and_reset(self) -> None:
        state = self.state()
        self.assertEqual(state["meal_delete_attempts"], 0)
        self.assertEqual(state["meal_delete_count"], 0)

        status, _, _ = self.request("DELETE", "/api/meals/qa-meal-1")
        self.assertEqual(status, 204)
        state = self.state()
        self.assertEqual(state["meal_delete_attempts"], 1)
        self.assertEqual(state["meal_delete_count"], 1)
        self.assertEqual(state["meal_count"], 0)

        status, _, _ = self.request("DELETE", "/api/meals/qa-meal-1")
        self.assertEqual(status, 404)
        state = self.state()
        self.assertEqual(state["meal_delete_attempts"], 2)
        self.assertEqual(state["meal_delete_count"], 1)

        status, _, _ = self.request("DELETE", "/api/meals/missing-meal")
        self.assertEqual(status, 404)
        state = self.state()
        self.assertEqual(state["meal_delete_attempts"], 3)
        self.assertEqual(state["meal_delete_count"], 1)
        self.assertEqual(state["custom_food_delete_attempts"], 0)

        reset = self.request("POST", "/__qa/reset", {"today": "2026-11-19"})
        self.assertEqual(reset[0], 200)
        state = self.state()
        self.assertEqual(state["meal_delete_attempts"], 0)
        self.assertEqual(state["meal_delete_count"], 0)
        self.assertEqual([row["id"] for row in state["meals"]], ["qa-meal-1"])
        self.assertEqual(state["custom_food_delete_attempts"], 0)

    def test_unauthorized_delete_keeps_domain_and_authenticated_attempt_counters_unchanged(
        self,
    ) -> None:
        food_id = self.create_custom_food("Unauthorized Attempts Food")
        self.cookie = ""

        status, _, _ = self.request("DELETE", f"/api/foods/custom/{food_id}")
        self.assertEqual(status, 401)
        status, _, _ = self.request("DELETE", "/api/meals/qa-meal-1")
        self.assertEqual(status, 401)
        state = self.state()
        self.assertEqual(state["custom_food_delete_attempts"], 0)
        self.assertEqual(state["meal_delete_attempts"], 0)
        self.assertEqual(state["custom_food_delete_count"], 0)
        self.assertEqual(state["meal_delete_count"], 0)
        self.assertEqual(state["custom_food_count"], 1)
        self.assertEqual(state["meal_count"], 1)

        self.login()
        status, _, _ = self.request("DELETE", f"/api/foods/custom/{food_id}")
        self.assertEqual(status, 204)
        status, _, _ = self.request("DELETE", "/api/meals/qa-meal-1")
        self.assertEqual(status, 204)
        state = self.state()
        self.assertEqual(state["custom_food_delete_attempts"], 1)
        self.assertEqual(state["meal_delete_attempts"], 1)
        self.assertEqual(state["custom_food_delete_count"], 1)
        self.assertEqual(state["meal_delete_count"], 1)

        status, _, _ = self.request("DELETE", "/api/auth/api-keys/qa-api-key-1")
        self.assertEqual(status, 204)
        status, _, _ = self.request("DELETE", "/api/logs/hist-log-001")
        self.assertEqual(status, 204)
        state = self.state()
        self.assertEqual(state["custom_food_delete_attempts"], 1)
        self.assertEqual(state["meal_delete_attempts"], 1)

    def test_normal_log_create_batch_and_ad_hoc_are_unkeyed(self) -> None:
        log_body = {
            "log_date": "2026-11-19",
            "meal_slot": "breakfast",
            "item": {"type": "product", "id": "qa-apple"},
            "quantity": {"amount": "100", "unit": "g"},
        }
        status, created, _ = self.request("POST", "/api/logs", log_body)
        self.assertEqual(status, 201)
        self.assertEqual(created["item"]["id"], "qa-apple")
        status, batch, _ = self.request(
            "POST",
            "/api/logs/batch",
            {
                "items": [
                    log_body,
                    {
                        **log_body,
                        "meal_slot": "lunch",
                        "item": {"type": "product", "id": "qa-pear"},
                    },
                ]
            },
        )
        self.assertEqual(status, 201)
        self.assertEqual(len(batch["items"]), 2)
        status, ad_hoc, _ = self.request(
            "POST",
            "/api/logs/ad-hoc",
            {
                "log_date": "2026-11-19",
                "meal_slot": "snack",
                "name": "Contract ad hoc",
                "quantity": {"amount": "1", "unit": "serving"},
                "nutrients": [
                    {"code": "ENERGY_KCAL", "amount": "50", "unit": "kcal"}
                ],
            },
        )
        self.assertEqual(status, 201)
        self.assertEqual(ad_hoc["item"]["type"], "ad_hoc")
        state = self.request("GET", "/__qa/state")[1]
        self.assertEqual(state["log_post_attempts"], 3)
        self.assertEqual(state["log_create_post_attempts"], 1)
        self.assertEqual(state["ad_hoc_log_post_attempts"], 1)
        self.assertEqual(state["log_count"], 12)
        self.assertNotIn("idempotency_keys", state)

    def test_custom_food_create_captures_last_request_and_reset_clears_it(self) -> None:
        body = {
            "name": "Contract Serving Food",
            "brand": "Contract",
            "categories": ["Breakfast", "Grain"],
            "default_quantity": 100,
            "default_unit": "g",
            "nutrients": [
                {"code": "ENERGY_KCAL", "amount_per_100g": 100},
                {"code": "PROTEIN_G", "amount_per_100g": 10},
                {"code": "CARBS_G", "amount_per_100g": 20},
                {"code": "FAT_G", "amount_per_100g": 5},
            ],
            "servings": [{"unit": "slice", "grams_per_unit": 25}],
        }
        status, payload, _ = self.request("POST", "/api/foods/custom", body)
        self.assertEqual(status, 201)
        self.assertTrue(payload["id"].startswith("qa-custom-"))
        state = self.request("GET", "/__qa/state")[1]
        self.assertEqual(state["last_custom_food_create"], body)
        self.assertEqual(state["custom_food_create_count"], 1)

        reset = self.request("POST", "/__qa/reset", {"today": "2026-11-19"})
        self.assertEqual(reset[0], 200)
        state = self.request("GET", "/__qa/state")[1]
        self.assertIsNone(state["last_custom_food_create"])
        self.assertEqual(state["log_create_post_attempts"], 0)
        self.assertEqual(state["ad_hoc_log_post_attempts"], 0)

    def test_fail_once_returns_ordinary_503_then_accepts_resubmission(self) -> None:
        reset = self.request(
            "POST",
            "/__qa/reset",
            {"today": "2026-11-19", "log_post": "fail_once"},
        )
        self.assertEqual(reset[0], 200)
        self.login()
        log_body = {
            "log_date": "2026-11-19",
            "meal_slot": "breakfast",
            "item": {"type": "product", "id": "qa-apple"},
            "quantity": {"amount": "100", "unit": "g"},
        }
        status, payload, _ = self.request("POST", "/api/logs", log_body)
        self.assertEqual(status, 503)
        self.assertEqual(payload["error"]["code"], "temporarily_unavailable")
        after_failure = self.request("GET", "/__qa/state")[1]
        self.assertEqual(after_failure["log_post_attempts"], 1)
        self.assertEqual(after_failure["log_count"], 8)

        status, created, _ = self.request("POST", "/api/logs", log_body)
        self.assertEqual(status, 201)
        self.assertTrue(created["id"].startswith("new-log-"))
        final = self.request("GET", "/__qa/state")[1]
        self.assertEqual(final["log_post_attempts"], 2)
        self.assertEqual(final["log_count"], 9)

    def test_login_session_logout_use_cookie_session(self) -> None:
        status, payload, _ = self.request(
            "GET",
            "/api/auth/session",
        )
        self.assertEqual(status, 200)
        self.assertEqual(payload["identity"]["username"], mock.FIXTURE_USERNAME)
        status, _, _ = self.request("POST", "/api/auth/logout")
        self.assertEqual(status, 204)
        status, payload, _ = self.request("GET", "/api/auth/session")
        self.assertEqual(status, 401)
        self.assertEqual(payload["error"]["code"], "not_found")


    def test_fail_batch_once_fails_once_then_explicit_retry_commits(self) -> None:
        reset = self.request(
            "POST",
            "/__qa/reset",
            {"today": "2026-11-19", "fail_batch_once": True},
        )
        self.assertEqual(reset[0], 200)
        self.login()

        status, payload, _ = self.request(
            "POST", "/api/logs/batch", self.batch_body()
        )
        self.assertEqual(status, 503)
        self.assertEqual(payload["error"]["code"], "temporarily_unavailable")
        self.assertEqual(
            payload["error"]["message"], mock.TRANSIENT_FAILURE_MESSAGE
        )
        failed = self.state()
        self.assertEqual(failed["log_post_attempts"], 1)
        self.assertEqual(failed["log_batch_post_commits"], 0)
        self.assertEqual(failed["log_batch_post_in_flight"], 0)
        self.assertEqual(failed["log_count"], 8)
        self.assertFalse(failed["batch_fail_once_armed"])

        status, batch, _ = self.request("POST", "/api/logs/batch", self.batch_body())
        self.assertEqual(status, 201)
        self.assertEqual([row["id"] for row in batch["items"]],
                         ["batch-log-9", "batch-log-10"])
        final = self.state()
        self.assertEqual(final["log_post_attempts"], 2)
        self.assertEqual(final["log_batch_post_commits"], 1)
        self.assertEqual(final["log_count"], 10)

    def test_log_delete_attempts_count_success_and_missing_row_and_reset(self) -> None:
        baseline = self.state()
        self.assertEqual(baseline["log_delete_attempts"], 0)
        self.assertFalse(baseline["fail_log_delete_once"])
        self.assertFalse(baseline["log_delete_fail_once_armed"])

        status, _, _ = self.request("DELETE", "/api/logs/hist-log-001")
        self.assertEqual(status, 204)
        after_delete = self.state()
        self.assertEqual(after_delete["log_delete_attempts"], 1)
        self.assertEqual(after_delete["log_count"], 7)
        self.assertNotIn("hist-log-001", after_delete["log_ids"])

        status, payload, _ = self.request("DELETE", "/api/logs/hist-log-001")
        self.assertEqual(status, 404)
        self.assertEqual(payload["error"]["code"], "not_found")
        after_missing = self.state()
        self.assertEqual(after_missing["log_delete_attempts"], 2)
        self.assertEqual(after_missing["log_count"], 7)

        reset = self.request("POST", "/__qa/reset", {"today": "2026-11-19"})
        self.assertEqual(reset[0], 200)
        self.login()
        after_reset = self.state()
        self.assertEqual(after_reset["log_delete_attempts"], 0)
        self.assertIn("hist-log-001", after_reset["log_ids"])

    def test_fail_log_delete_once_keeps_row_then_allows_retry(self) -> None:
        reset = self.request(
            "POST",
            "/__qa/reset",
            {"today": "2026-11-19", "fail_log_delete_once": True},
        )
        self.assertEqual(reset[0], 200)
        self.login()
        armed = self.state()
        self.assertTrue(armed["fail_log_delete_once"])
        self.assertTrue(armed["log_delete_fail_once_armed"])

        status, payload, _ = self.request("DELETE", "/api/logs/hist-log-001")
        self.assertEqual(status, 503)
        self.assertEqual(
            payload,
            {
                "error": {
                    "code": "temporarily_unavailable",
                    "message": mock.TRANSIENT_FAILURE_MESSAGE,
                }
            },
        )
        failed = self.state()
        self.assertEqual(failed["log_delete_attempts"], 1)
        self.assertEqual(failed["log_count"], 8)
        self.assertIn("hist-log-001", failed["log_ids"])
        self.assertFalse(failed["log_delete_fail_once_armed"])

        status, _, _ = self.request("DELETE", "/api/logs/hist-log-001")
        self.assertEqual(status, 204)
        succeeded = self.state()
        self.assertEqual(succeeded["log_delete_attempts"], 2)
        self.assertEqual(succeeded["log_count"], 7)
        self.assertNotIn("hist-log-001", succeeded["log_ids"])

    def test_health_advertises_log_delete_fail_once_capability(self) -> None:
        status, payload, _ = self.request("GET", "/__qa/health")
        self.assertEqual(status, 200)
        self.assertTrue(payload["capabilities"]["fail_log_delete_once"])

    def test_log_post_hold_parks_batch_until_release_then_commits(self) -> None:
        reset = self.request(
            "POST",
            "/__qa/reset",
            {"today": "2026-11-19", "log_post_hold": True},
        )
        self.assertEqual(reset[0], 200)
        self.login()

        outcome: dict[str, tuple[int, dict, object]] = {}

        def worker() -> None:
            outcome["response"] = self.request(
                "POST", "/api/logs/batch", self.batch_body(), timeout=25
            )

        thread = threading.Thread(target=worker, daemon=True)
        thread.start()
        parked = self.wait_for_in_flight(1)
        self.assertEqual(parked["log_post_attempts"], 1)
        self.assertEqual(parked["log_batch_post_commits"], 0)
        self.assertEqual(parked["log_count"], 8)
        self.assertTrue(parked["log_post_hold"])
        self.assertTrue(thread.is_alive())

        status, release, _ = self.request("POST", "/__qa/log-post/release")
        self.assertEqual(status, 200)
        self.assertEqual(release["released"], 1)
        thread.join(timeout=10)
        self.assertFalse(thread.is_alive(), "The parked batch POST did not resume.")

        status, batch, _ = outcome["response"]
        self.assertEqual(status, 201)
        self.assertEqual(len(batch["items"]), 2)
        final = self.state()
        self.assertEqual(final["log_post_attempts"], 1)
        self.assertEqual(final["log_batch_post_commits"], 1)
        self.assertEqual(final["log_batch_post_in_flight"], 0)
        self.assertEqual(final["log_count"], 10)

    LATEST_DIAGNOSTIC_KEYS = (
        "latest_slots_read_attempts",
        "latest_slots_401_armed",
        "latest_slots_401_consumed",
    )

    @classmethod
    def domain_state(cls, state: dict) -> dict:
        return {key: value for key, value in state.items()
                if key not in cls.LATEST_DIAGNOSTIC_KEYS}

    def test_latest_slots_read_401_one_shot_error_then_exact_breakfast(self) -> None:
        reset = self.request(
            "POST", "/__qa/reset", {"today": "2026-11-19", "latest_slots_401_once": True}
        )
        self.assertEqual(reset[0], 200)
        self.login()
        baseline = self.state()
        self.assertTrue(baseline["latest_slots_401_armed"])
        self.assertEqual(baseline["latest_slots_read_attempts"], 0)
        self.assertEqual(baseline["latest_slots_401_consumed"], 0)
        domain_before = self.domain_state(baseline)
        self.assertEqual(domain_before["log_count"], 8)

        status, payload, _ = self.request("GET", "/api/logs/latest-slots")
        self.assertEqual(status, 401)
        self.assertEqual(payload["error"]["code"], "unauthorized")
        self.assertEqual(payload["error"]["message"], "Sign in required.")

        after_fault = self.state()
        self.assertFalse(after_fault["latest_slots_401_armed"])
        self.assertEqual(after_fault["latest_slots_401_consumed"], 1)
        self.assertEqual(after_fault["latest_slots_read_attempts"], 1)
        self.assertEqual(self.domain_state(after_fault), domain_before,
                         "The 401 fault mutated the logged fixture baseline.")
        direct = type(self).server.state  # type: ignore[attr-defined]
        self.assertEqual(direct.enabled_slots, [
            "breakfast", "lunch", "dinner", "snack", "late_night_snack",
        ], "The 401 fault changed the slot preferences.")
        self.assertEqual(direct.goal["calorie_target"], 2000)
        self.assertEqual(direct.goal["protein_target_g"], 150)
        self.assertEqual(direct.goal["carbs_target_g"], 250)
        self.assertEqual(direct.goal["fat_target_g"], 70)
        self.assertEqual([row["id"] for row in direct.logs],
                         [f"hist-log-{index:03d}" for index in range(1, 9)])

        session_status, session, _ = self.request("GET", "/api/auth/session")
        self.assertEqual(session_status, 200)
        self.assertEqual(session["identity"]["username"], mock.FIXTURE_USERNAME)

        status, payload, _ = self.request("GET", "/api/logs/latest-slots")
        self.assertEqual(status, 200)
        slots = payload["slots"]
        self.assertEqual(len(slots), 1)
        self.assertEqual(slots[0]["source_date"], "2026-11-18")
        self.assertEqual(slots[0]["meal_slot"], "breakfast")
        items = slots[0]["items"]
        self.assertEqual([row["id"] for row in items], ["hist-log-001", "hist-log-002"])
        self.assertEqual([row["meal_slot"] for row in items], ["breakfast", "breakfast"])
        self.assertEqual([row["quantity"]["amount"] for row in items], ["100", "100"])
        self.assertEqual([row["quantity"]["unit"] for row in items], ["g", "g"])

        after_success = self.state()
        self.assertEqual(after_success["latest_slots_401_consumed"], 1)
        self.assertEqual(after_success["latest_slots_read_attempts"], 2)
        self.assertEqual(self.domain_state(after_success), domain_before,
                         "The successful read mutated the logged fixture baseline.")
        direct_after = type(self).server.state  # type: ignore[attr-defined]
        self.assertEqual(direct_after.enabled_slots, [
            "breakfast", "lunch", "dinner", "snack", "late_night_snack",
        ], "The successful read changed the slot preferences.")
        self.assertEqual(direct_after.goal, direct.goal,
                         "The successful read changed the effective goal.")
        self.assertEqual([row["id"] for row in direct_after.logs],
                         [f"hist-log-{index:03d}" for index in range(1, 9)])

    NUTRITION_DIAGNOSTIC_KEY = "nutrition_details_requested_dates"

    def test_nutrition_request_dates_absent_by_default_even_after_read(self) -> None:
        self.assertNotIn(self.NUTRITION_DIAGNOSTIC_KEY, self.state())
        status, payload, _ = self.request("GET", "/api/nutrition/details?date=2026-11-18")
        self.assertEqual(status, 200)
        self.assertEqual(payload["date"], "2026-11-18")
        self.assertEqual(payload["logged_items"], 8)
        self.assertEqual(
            [(row["code"], row["known_amount"]) for row in payload["nutrients"]],
            [
                ("ENERGY_KCAL", "800"),
                ("PROTEIN_G", "8"),
                ("FIBER_G", "28"),
                ("CARBS_G", "100"),
                ("FAT_G", "30"),
                ("ADDED_SUGAR_G", "25"),
                ("SODIUM_MG", "3000"),
            ],
            "The static report payload must stay unchanged by the opt-in.",
        )
        self.assertNotIn(
            self.NUTRITION_DIAGNOSTIC_KEY, self.state(),
            "A default reset must never expose nutrition read diagnostics.",
        )

    def test_nutrition_request_dates_opt_in_records_actual_query_date(self) -> None:
        reset = self.request(
            "POST", "/__qa/reset",
            {"today": "2026-11-19", "track_nutrition_reads": True},
        )
        self.assertEqual(reset[0], 200)
        self.login()
        self.assertEqual(self.state()[self.NUTRITION_DIAGNOSTIC_KEY], [])
        status, _, _ = self.request("GET", "/api/nutrition/details?date=2026-11-18")
        self.assertEqual(status, 200)
        self.assertEqual(self.state()[self.NUTRITION_DIAGNOSTIC_KEY], ["2026-11-18"])
        status, _, _ = self.request("GET", "/api/nutrition/details?date=2026-11-14")
        self.assertEqual(status, 200)
        self.assertEqual(
            self.state()[self.NUTRITION_DIAGNOSTIC_KEY],
            ["2026-11-18", "2026-11-14"],
            "Each read must record the actual parsed date, not a fixed value.",
        )
        status, fallback, _ = self.request("GET", "/api/nutrition/details")
        self.assertEqual(status, 200)
        self.assertEqual(fallback["date"], "2026-11-18")
        self.assertEqual(
            self.state()[self.NUTRITION_DIAGNOSTIC_KEY],
            ["2026-11-18", "2026-11-14", "2026-11-18"],
        )

    def test_nutrition_request_dates_reset_clears_then_default_hides_again(self) -> None:
        reset = self.request(
            "POST", "/__qa/reset",
            {"today": "2026-11-19", "track_nutrition_reads": True},
        )
        self.assertEqual(reset[0], 200)
        self.login()
        self.assertEqual(
            self.request("GET", "/api/nutrition/details?date=2026-11-18")[0], 200
        )
        self.assertEqual(self.state()[self.NUTRITION_DIAGNOSTIC_KEY], ["2026-11-18"])

        again = self.request(
            "POST", "/__qa/reset",
            {"today": "2026-11-19", "track_nutrition_reads": True},
        )
        self.assertEqual(again[0], 200)
        self.login()
        self.assertEqual(
            self.state()[self.NUTRITION_DIAGNOSTIC_KEY], [],
            "A fresh opt-in reset must clear previously recorded dates.",
        )
        self.assertEqual(
            self.request("GET", "/api/nutrition/details?date=2026-11-17")[0], 200
        )
        self.assertEqual(self.state()[self.NUTRITION_DIAGNOSTIC_KEY], ["2026-11-17"])

        default_reset = self.request("POST", "/__qa/reset", {"today": "2026-11-19"})
        self.assertEqual(default_reset[0], 200)
        self.login()
        self.assertNotIn(self.NUTRITION_DIAGNOSTIC_KEY, self.state())


    LOGS_GET_STATE_KEYS = (
        "logs_get_attempts",
        "logs_get_in_flight",
        "logs_get_hold_armed",
        "logs_get_commits",
    )

    def logs_get_counts(self) -> dict:
        state = self.state()
        for key in self.LOGS_GET_STATE_KEYS:
            self.assertIn(key, state, f"Additive state key {key} is missing.")
        return state

    def wait_for_logs_get_in_flight(self, expected: int, timeout: float = 5.0) -> None:
        deadline = time.monotonic() + timeout
        while True:
            counts = self.logs_get_counts()
            if counts["logs_get_in_flight"] == expected:
                return
            if time.monotonic() >= deadline:
                self.fail(f"logs_get_in_flight never reached {expected}: {counts}")
            time.sleep(0.01)

    def start_logs_get(
        self, date: str, result: dict, timeout: float = 25.0
    ) -> threading.Thread:
        def worker() -> None:
            result["response"] = self.request(
                "GET", f"/api/logs?log_date={date}", timeout=timeout
            )

        thread = threading.Thread(target=worker, daemon=True)
        thread.start()
        return thread

    def test_logs_get_hold_capability_and_finite_timeout_are_advertised(self) -> None:
        status, payload, _ = self.request("GET", "/__qa/health")
        self.assertEqual(status, 200)
        self.assertEqual(payload["fixture"], "native-completion-qa")
        self.assertTrue(payload["capabilities"]["logs_get_hold"])
        self.assertTrue(payload["capabilities"]["log_post_hold"])
        self.assertLess(
            mock.LOGS_GET_HOLD_TIMEOUT_SECONDS,
            30.0,
            "The hold timeout must fit inside the client's 30s request timeout.",
        )

    def test_initial_logs_get_is_unheld_nonblocking_and_counted(self) -> None:
        baseline = self.logs_get_counts()
        self.assertEqual(baseline["logs_get_attempts"], 0)
        self.assertEqual(baseline["logs_get_commits"], 0)
        self.assertEqual(baseline["logs_get_in_flight"], 0)
        self.assertFalse(baseline["logs_get_hold_armed"])

        started = time.monotonic()
        status, payload, _ = self.request("GET", "/api/logs?log_date=2026-11-19")
        elapsed = time.monotonic() - started
        self.assertEqual(status, 200)
        self.assertEqual(payload["log_date"], "2026-11-19")
        self.assertEqual(payload["items"], [], "TODAY has no seeded logs.")
        self.assertLess(elapsed, 2.0, "An unarmed logs GET must not block.")

        counts = self.logs_get_counts()
        self.assertEqual(counts["logs_get_attempts"], 1)
        self.assertEqual(counts["logs_get_commits"], 1)
        self.assertEqual(counts["logs_get_in_flight"], 0)
        self.assertFalse(counts["logs_get_hold_armed"])

    def test_arm_holds_only_the_next_matching_logs_get(self) -> None:
        arm = self.request("POST", "/__qa/logs-get/arm", {"log_date": "2026-11-19"})
        self.assertEqual(arm[0], 200)
        self.assertEqual(arm[1], {"armed": True, "log_date": "2026-11-19", "changed_row": False})
        self.assertTrue(self.logs_get_counts()["logs_get_hold_armed"])

        status, historical, _ = self.request("GET", "/api/logs?log_date=2026-11-18")
        self.assertEqual(status, 200)
        self.assertEqual(len(historical["items"]), 8)
        self.assertTrue(self.logs_get_counts()["logs_get_hold_armed"])

        outcome: dict = {}
        thread = self.start_logs_get("2026-11-19", outcome)
        self.wait_for_logs_get_in_flight(1)
        parked = self.logs_get_counts()
        self.assertEqual(parked["logs_get_attempts"], 2)
        self.assertEqual(parked["logs_get_commits"], 1)
        self.assertFalse(parked["logs_get_hold_armed"], "The arm must be one-shot.")
        self.assertTrue(thread.is_alive())

        status, release, _ = self.request("POST", "/__qa/logs-get/release")
        self.assertEqual(status, 200)
        self.assertEqual(release["released"], 1)
        thread.join(timeout=10)
        self.assertFalse(thread.is_alive(), "The parked logs GET did not resume.")

        status, payload, _ = outcome["response"]
        self.assertEqual(status, 200)
        self.assertEqual(payload["log_date"], "2026-11-19")
        self.assertEqual(payload["items"], [])
        after = self.logs_get_counts()
        self.assertEqual(after["logs_get_attempts"], 2)
        self.assertEqual(after["logs_get_commits"], 2)
        self.assertEqual(after["logs_get_in_flight"], 0)
        self.assertFalse(after["logs_get_hold_armed"])

        status, _, _ = self.request("GET", "/api/logs?log_date=2026-11-19")
        self.assertEqual(status, 200)
        self.assertEqual(self.logs_get_counts()["logs_get_attempts"], 3)
        self.assertEqual(self.logs_get_counts()["logs_get_in_flight"], 0)

    def test_logs_get_in_flight_attempts_and_release_exact_one(self) -> None:
        arm = self.request("POST", "/__qa/logs-get/arm", {"log_date": "2026-11-19"})
        self.assertEqual(arm[0], 200)
        outcome: dict = {}
        thread = self.start_logs_get("2026-11-19", outcome)
        self.wait_for_logs_get_in_flight(1)
        parked = self.logs_get_counts()
        self.assertEqual(parked["logs_get_attempts"], 1)
        self.assertEqual(parked["logs_get_in_flight"], 1)
        self.assertEqual(parked["logs_get_commits"], 0)
        self.assertTrue(thread.is_alive())

        status, release, _ = self.request("POST", "/__qa/logs-get/release")
        self.assertEqual(status, 200)
        self.assertEqual(release["released"], 1)
        thread.join(timeout=10)
        self.assertFalse(thread.is_alive())

        status, payload, _ = outcome["response"]
        self.assertEqual(status, 200)
        self.assertEqual(payload["log_date"], "2026-11-19")
        after = self.logs_get_counts()
        self.assertEqual(after["logs_get_attempts"], 1, "Release is not a new attempt.")
        self.assertEqual(after["logs_get_commits"], 1, "Exactly one completion.")
        self.assertEqual(after["logs_get_in_flight"], 0)
        self.assertFalse(after["logs_get_hold_armed"])

    def test_reset_unblocks_parked_logs_get_without_ghost_state(self) -> None:
        arm = self.request("POST", "/__qa/logs-get/arm", {"log_date": "2026-11-19"})
        self.assertEqual(arm[0], 200)
        outcome: dict = {}
        thread = self.start_logs_get("2026-11-19", outcome)
        self.wait_for_logs_get_in_flight(1)
        epoch_before = self.logs_get_counts()["fixture_epoch"]

        reset = self.request("POST", "/__qa/reset", {"today": "2026-11-19"})
        self.assertEqual(reset[0], 200)
        thread.join(timeout=10)
        self.assertFalse(thread.is_alive(), "Reset must release the parked GET.")

        status, payload, _ = outcome["response"]
        self.assertEqual(status, 503)
        self.assertEqual(payload["error"]["code"], "temporarily_unavailable")
        self.assertEqual(payload["error"]["message"], mock.TRANSIENT_FAILURE_MESSAGE)

        self.login()  # reset rotates the session token
        after = self.logs_get_counts()
        self.assertEqual(after["fixture_epoch"], epoch_before + 1)
        self.assertEqual(after["logs_get_attempts"], 0, "No stale attempt count.")
        self.assertEqual(after["logs_get_in_flight"], 0, "No ghost parked request.")
        self.assertEqual(after["logs_get_commits"], 0)
        self.assertFalse(after["logs_get_hold_armed"])

        status, _, _ = self.request("GET", "/api/logs?log_date=2026-11-19")
        self.assertEqual(status, 200)
        self.assertEqual(self.logs_get_counts()["logs_get_attempts"], 1)

    def test_logs_get_hold_timeout_is_finite(self) -> None:
        original = mock.LOGS_GET_HOLD_TIMEOUT_SECONDS
        self.assertLess(original, 30.0, "The hold must fit the client request timeout.")
        with unittest.mock.patch.object(mock, "LOGS_GET_HOLD_TIMEOUT_SECONDS", 1.0):
            arm = self.request("POST", "/__qa/logs-get/arm", {"log_date": "2026-11-19"})
            self.assertEqual(arm[0], 200)
            outcome: dict = {}
            started = time.monotonic()
            thread = self.start_logs_get("2026-11-19", outcome)
            self.wait_for_logs_get_in_flight(1)
            thread.join(timeout=6)
            elapsed = time.monotonic() - started
            self.assertFalse(thread.is_alive(), "An unreleased hold must time out.")
            self.assertLess(elapsed, 5.0, "The hold did not resolve finitely.")

            status, payload, _ = outcome["response"]
            self.assertEqual(status, 503)
            self.assertEqual(payload["error"]["code"], "temporarily_unavailable")
            counts = self.logs_get_counts()
            self.assertEqual(counts["logs_get_attempts"], 1)
            self.assertEqual(counts["logs_get_commits"], 0)
            self.assertEqual(counts["logs_get_in_flight"], 0)
            self.assertFalse(counts["logs_get_hold_armed"])

    def test_batch_ids_are_independent_of_collection_length(self) -> None:
        status, _, _ = self.request("DELETE", "/api/logs/hist-log-001")
        self.assertEqual(status, 204)
        status, batch, _ = self.request("POST", "/api/logs/batch", self.batch_body())
        self.assertEqual(status, 201)
        self.assertEqual(
            [row["id"] for row in batch["items"]],
            ["batch-log-9", "batch-log-10"],
        )
        status, second, _ = self.request("POST", "/api/logs/batch", self.batch_body())
        self.assertEqual(status, 201)
        self.assertEqual(
            [row["id"] for row in second["items"]],
            ["batch-log-11", "batch-log-12"],
        )

    def test_meal_preview_matches_saved_log_nutrition(self) -> None:
        amount = "150"
        status, preview, _ = self.request(
            "GET", f"/api/meals/qa-meal-1/nutrients?amount={amount}&unit=g"
        )
        self.assertEqual(status, 200)
        full_codes = {"ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G", "FIBER_G"}
        preview_codes = {row["code"] for row in preview["nutrients"]}
        self.assertEqual(preview_codes, full_codes)
        preview_by_code = {row["code"]: row for row in preview["nutrients"]}
        preview_summary = preview["nutrition_summary"]
        self.assertEqual(str(preview_summary["energy_kcal"]), preview_by_code["ENERGY_KCAL"]["amount"])
        self.assertEqual(str(preview_summary["protein_g"]), preview_by_code["PROTEIN_G"]["amount"])
        self.assertEqual(str(preview_summary["carbs_g"]), preview_by_code["CARBS_G"]["amount"])
        self.assertEqual(str(preview_summary["fat_g"]), preview_by_code["FAT_G"]["amount"])
        self.assertEqual(str(preview_summary["fiber_g"]), preview_by_code["FIBER_G"]["amount"])
        self.assertEqual(preview_by_code["FIBER_G"]["amount"], "3")

        status, created, _ = self.request(
            "POST",
            "/api/logs",
            {
                "log_date": "2026-11-19",
                "meal_slot": "breakfast",
                "item": {"type": "meal", "id": "qa-meal-1"},
                "quantity": {"amount": amount, "unit": "g"},
            },
        )
        self.assertEqual(status, 201)
        saved_by_code = {row["code"]: row for row in created["nutrients"]}
        saved_codes = set(saved_by_code)
        self.assertTrue(full_codes.issubset(saved_codes))
        for code in full_codes:
            self.assertEqual(
                saved_by_code[code]["amount"],
                preview_by_code[code]["amount"],
                f"{code} differs between preview and saved log",
            )
            self.assertEqual(saved_by_code[code]["unit"], preview_by_code[code]["unit"])

        get_status, fetched, _ = self.request("GET", f"/api/logs/{created['id']}")
        self.assertEqual(get_status, 200)
        fetched_by_code = {row["code"]: row for row in fetched["nutrients"]}
        for code in full_codes:
            self.assertEqual(
                fetched_by_code[code]["amount"],
                preview_by_code[code]["amount"],
                f"{code} differs between preview and authoritative saved row",
            )


    def test_meal_preview_supports_mass_units_and_rejects_servings(self) -> None:
        for amount, unit, expected_energy in [
            ("0.1", "kg", "100"),
            ("100000", "mg", "100"),
            ("100000000", "ug", "100"),
        ]:
            status, preview, _ = self.request(
                "GET", f"/api/meals/qa-meal-1/nutrients?amount={amount}&unit={unit}"
            )
            if expected_energy is None:
                self.assertEqual(status, 400)
            else:
                self.assertEqual(status, 200)
                self.assertEqual(preview["nutrition_summary"]["energy_kcal"], expected_energy)
        status, _, _ = self.request(
            "GET", "/api/meals/qa-meal-1/nutrients?amount=1&unit=serving"
        )
        self.assertEqual(status, 400)

    def test_product_serving_conversion_and_custom_macros(self) -> None:
        status, created, _ = self.request(
            "POST",
            "/api/logs",
            {
                "log_date": "2026-11-19",
                "meal_slot": "breakfast",
                "item": {"type": "product", "id": "qa-apple"},
                "quantity": {"amount": "1", "unit": "serving"},
            },
        )
        self.assertEqual(status, 201)
        energy = next(row["amount"] for row in created["nutrients"] if row["code"] == "ENERGY_KCAL")
        self.assertEqual(str(energy), "100")

        status, product, _ = self.request(
            "POST",
            "/api/foods/custom",
            {
                "name": "Custom Macro Food",
                "nutrients": [
                    {"code": "ENERGY_KCAL", "amount_per_100g": "175"},
                    {"code": "PROTEIN_G", "amount_per_100g": "10"},
                    {"code": "CARBS_G", "amount_per_100g": "20"},
                    {"code": "FAT_G", "amount_per_100g": "5"},
                    {"code": "FIBER_G", "amount_per_100g": "7"},
                ],
            },
        )
        self.assertEqual(status, 201)
        product_id = product["id"] if "id" in product else None
        # create returns {"id": ...}
        product_id = product["id"]
        status, detail, _ = self.request("GET", f"/api/foods/{product_id}")
        self.assertEqual(status, 200)
        self.assertEqual(detail["nutrition_summary"]["per_100g"]["energy_kcal"], "175")
        self.assertEqual(detail["nutrition_summary"]["per_100g"]["fiber_g"], "7")

        status, logged, _ = self.request(
            "POST",
            "/api/logs",
            {
                "log_date": "2026-11-19",
                "meal_slot": "lunch",
                "item": {"type": "product", "id": product_id},
                "quantity": {"amount": "100", "unit": "g"},
            },
        )
        self.assertEqual(status, 201)
        logged_energy = next(row["amount"] for row in logged["nutrients"] if row["code"] == "ENERGY_KCAL")
        logged_fiber = next(row["amount"] for row in logged["nutrients"] if row["code"] == "FIBER_G")
        self.assertEqual(str(logged_energy), "175")
        self.assertEqual(str(logged_fiber), "7")

    def test_put_meal_log_recomputes_and_preserves_invalid_state(self) -> None:
        status, created, _ = self.request(
            "POST",
            "/api/logs",
            {
                "log_date": "2026-11-19",
                "meal_slot": "breakfast",
                "item": {"type": "meal", "id": "qa-meal-1"},
                "quantity": {"amount": "100", "unit": "g"},
            },
        )
        self.assertEqual(status, 201)
        log_id = created["id"]
        original_nutrients = created["nutrients"]

        status, updated, _ = self.request(
            "PUT",
            f"/api/logs/{log_id}",
            {"quantity": {"amount": "150", "unit": "g"}},
        )
        self.assertEqual(status, 200)
        updated_energy = next(row["amount"] for row in updated["nutrients"] if row["code"] == "ENERGY_KCAL")
        self.assertEqual(str(updated_energy), "150")
        self.assertEqual(self.state()["log_put_attempts"], 1)

        status, _, _ = self.request(
            "PUT",
            f"/api/logs/{log_id}",
            {"quantity": {"amount": "1", "unit": "serving"}},
        )
        self.assertEqual(status, 400)
        self.assertEqual(self.state()["log_put_attempts"], 2)
        status, fetched, _ = self.request("GET", f"/api/logs/{log_id}")
        self.assertEqual(status, 200)
        self.assertEqual(fetched["quantity"], {"amount": "150", "unit": "g"})
        fetched_energy = next(row["amount"] for row in fetched["nutrients"] if row["code"] == "ENERGY_KCAL")
        self.assertEqual(str(fetched_energy), "150")

    def test_batch_rejects_malformed_second_quantity_without_partial_or_id_reuse(self) -> None:
        bad_body = {
            "items": [
                {
                    "log_date": "2026-11-19",
                    "meal_slot": "breakfast",
                    "item": {"type": "product", "id": "qa-apple"},
                    "quantity": {"amount": "100", "unit": "g"},
                },
                {
                    "log_date": "2026-11-19",
                    "meal_slot": "lunch",
                    "item": {"type": "product", "id": "qa-pear"},
                    "quantity": {"amount": "bad", "unit": "g"},
                },
            ]
        }
        baseline_count = self.state()["log_count"]
        status, _, _ = self.request("POST", "/api/logs/batch", bad_body)
        self.assertEqual(status, 400)
        self.assertEqual(self.state()["log_count"], baseline_count)

        status, batch, _ = self.request("POST", "/api/logs/batch", self.batch_body())
        self.assertEqual(status, 201)
        self.assertEqual(
            [row["id"] for row in batch["items"]],
            ["batch-log-9", "batch-log-10"],
        )

    def test_meal_preview_disappeared_meal_returns_404(self) -> None:
        status, _, _ = self.request("DELETE", "/api/meals/qa-meal-1")
        self.assertEqual(status, 204)
        status, _, _ = self.request(
            "GET", "/api/meals/qa-meal-1/nutrients?amount=100&unit=g"
        )
        self.assertEqual(status, 404)

    def test_batch_validates_meal_before_append(self) -> None:
        bad_body = {
            "items": [
                {
                    "log_date": "2026-11-19",
                    "meal_slot": "breakfast",
                    "item": {"type": "meal", "id": "qa-missing-meal"},
                    "quantity": {"amount": "100", "unit": "g"},
                }
            ]
        }
        baseline_count = self.state()["log_count"]
        status, _, _ = self.request("POST", "/api/logs/batch", bad_body)
        self.assertEqual(status, 404)
        self.assertEqual(self.state()["log_count"], baseline_count)


    def test_qa_pear_uses_pear_nutrition_source(self) -> None:
        status, detail, _ = self.request("GET", "/api/foods/qa-pear")
        self.assertEqual(status, 200)
        pear_nutrients = {row["code"]: row["amount_per_100g"] for row in detail["nutrients"]}
        self.assertEqual(pear_nutrients["ENERGY_KCAL"], "80")
        self.assertEqual(pear_nutrients["PROTEIN_G"], "0.5")
        self.assertEqual(pear_nutrients["CARBS_G"], "18")
        self.assertEqual(pear_nutrients["FAT_G"], "0.2")
        self.assertEqual(pear_nutrients["FIBER_G"], "3")
        self.assertEqual(detail["nutrition_summary"]["per_100g"]["energy_kcal"], "80")
        self.assertEqual(detail["nutrition_summary"]["per_100g"]["fiber_g"], "3")

        status, created, _ = self.request(
            "POST",
            "/api/logs",
            {
                "log_date": "2026-11-19",
                "meal_slot": "breakfast",
                "item": {"type": "product", "id": "qa-pear"},
                "quantity": {"amount": "100", "unit": "g"},
            },
        )
        self.assertEqual(status, 201)
        created_energy = next(row["amount"] for row in created["nutrients"] if row["code"] == "ENERGY_KCAL")
        created_fiber = next(row["amount"] for row in created["nutrients"] if row["code"] == "FIBER_G")
        self.assertEqual(str(created_energy), "80")
        self.assertEqual(str(created_fiber), "3")

        status, batch, _ = self.request(
            "POST",
            "/api/logs/batch",
            {
                "items": [
                    {
                        "log_date": "2026-11-19",
                        "meal_slot": "breakfast",
                        "item": {"type": "product", "id": "qa-pear"},
                        "quantity": {"amount": "50", "unit": "g"},
                    }
                ]
            },
        )
        self.assertEqual(status, 201)
        batch_energy = next(row["amount"] for row in batch["items"][0]["nutrients"] if row["code"] == "ENERGY_KCAL")
        self.assertEqual(str(batch_energy), "40")

        log_id = created["id"]
        status, updated, _ = self.request(
            "PUT",
            f"/api/logs/{log_id}",
            {"quantity": {"amount": "200", "unit": "g"}},
        )
        self.assertEqual(status, 200)
        updated_energy = next(row["amount"] for row in updated["nutrients"] if row["code"] == "ENERGY_KCAL")
        self.assertEqual(str(updated_energy), "160")


    @staticmethod
    def qa_apple_search_dto() -> dict:
        return {
            "id": "qa-apple",
            "source": "local",
            "source_id": "qa-apple",
            "barcode": mock.QA_APPLE_BARCODE,
            "name": "Native QA Apple",
            "brand": "Native QA",
            "categories": ["Fruit"],
            "nutrition_summary": {
                "per_100g": {
                    "energy_kcal": "100",
                    "protein_g": "1",
                    "carbs_g": "20",
                    "fat_g": "0.5",
                    "fiber_g": "2",
                }
            },
            "created_at": "2026-11-01T10:00:00Z",
            "updated_at": "2026-11-01T10:00:00Z",
        }

    @staticmethod
    def qa_meal_search_dto() -> dict:
        return {
            "id": "qa-meal-1",
            "name": "Native QA Meal",
            "component_count": 1,
            "total_quantity": {"amount": "1", "unit": "serving"},
            "nutrition_summary": {
                "energy_kcal": "200",
                "protein_g": "2",
                "carbs_g": "40",
                "fat_g": "1",
            },
        }

    def test_log_items_search_empty_query_all_and_history_return_empty_page(self) -> None:
        for path in (
            "/api/log-items/search?q=&scope=all",
            "/api/log-items/search?scope=all",
            "/api/log-items/search?q=&scope=history",
        ):
            status, payload, _ = self.request("GET", path)
            self.assertEqual(status, 200, path)
            self.assertEqual(payload, {"items": [], "next_offset": None}, path)

    def test_log_items_search_all_matches_products_and_meals_case_insensitively(self) -> None:
        status, payload, _ = self.request("GET", "/api/log-items/search?q=APPLE&scope=all")
        self.assertEqual(status, 200)
        self.assertEqual(
            payload,
            {
                "items": [
                    {
                        "type": "product",
                        "product": self.qa_apple_search_dto(),
                        "last_used": None,
                    }
                ],
                "next_offset": None,
            },
        )

        status, payload, _ = self.request("GET", "/api/log-items/search?q=MeAl&scope=all")
        self.assertEqual(status, 200)
        self.assertEqual(
            payload,
            {
                "items": [
                    {
                        "type": "meal",
                        "meal": self.qa_meal_search_dto(),
                        "last_used": None,
                    }
                ],
                "next_offset": None,
            },
        )

        status, payload, _ = self.request("GET", "/api/log-items/search?q=native%20qa&scope=all")
        self.assertEqual(status, 200)
        self.assertEqual(
            [
                (item["type"], item.get("meal", item.get("product"))["id"])
                for item in payload["items"]
            ],
            [("meal", "qa-meal-1"), ("product", "qa-apple"), ("product", "qa-pear")],
        )
        self.assertIsNone(payload["next_offset"])

        status, payload, _ = self.request("GET", "/api/log-items/search?q=banana&scope=all")
        self.assertEqual(status, 200)
        self.assertEqual(payload, {"items": [], "next_offset": None})

    def test_log_items_search_more_q_my_foods_and_my_meals_browse_az_and_paging(self) -> None:
        for path in (
            "/api/log-items/search?q=&scope=my_meals",
            "/api/log-items/search?q=meal&scope=my_meals",
        ):
            status, payload, _ = self.request("GET", path)
            self.assertEqual(status, 200, path)
            self.assertEqual(
                [item["meal"]["id"] for item in payload["items"]],
                ["qa-meal-1"],
                path,
            )
            self.assertIsNone(payload["next_offset"], path)

        status, payload, _ = self.request("GET", "/api/log-items/search?q=apple&scope=my_meals")
        self.assertEqual(status, 200)
        self.assertEqual(payload, {"items": [], "next_offset": None})

        status, payload, _ = self.request("GET", "/api/log-items/search?q=&scope=my_foods")
        self.assertEqual(status, 200)
        self.assertEqual(payload, {"items": [], "next_offset": None})

        for name in ("Zebra Food", "Alpha Food"):
            status, _, _ = self.request(
                "POST",
                "/api/foods/custom",
                {
                    "name": name,
                    "nutrients": [
                        {"code": "ENERGY_KCAL", "amount_per_100g": "50"},
                        {"code": "PROTEIN_G", "amount_per_100g": "2"},
                        {"code": "CARBS_G", "amount_per_100g": "3"},
                        {"code": "FAT_G", "amount_per_100g": "1"},
                    ],
                },
            )
            self.assertEqual(status, 201, name)

        status, payload, _ = self.request("GET", "/api/log-items/search?q=&scope=my_foods")
        self.assertEqual(status, 200)
        self.assertEqual(
            [item["product"]["name"] for item in payload["items"]],
            ["Alpha Food", "Zebra Food"],
        )
        self.assertTrue(all(item["product"]["source"] == "custom" for item in payload["items"]))
        self.assertTrue(all(item["last_used"] is None for item in payload["items"]))

        status, payload, _ = self.request("GET", "/api/log-items/search?q=zebra&scope=my_foods")
        self.assertEqual(status, 200)
        self.assertEqual([item["product"]["name"] for item in payload["items"]], ["Zebra Food"])

        status, payload, _ = self.request("GET", "/api/log-items/search?q=alpha&scope=all")
        self.assertEqual(status, 200)
        self.assertEqual(
            [(item["type"], item["product"]["name"]) for item in payload["items"]],
            [("product", "Alpha Food")],
        )

        status, payload, _ = self.request(
            "GET", "/api/log-items/search?q=&scope=my_foods&limit=1&offset=0"
        )
        self.assertEqual(status, 200)
        self.assertEqual([item["product"]["name"] for item in payload["items"]], ["Alpha Food"])
        self.assertEqual(payload["next_offset"], 1)

        status, payload, _ = self.request(
            "GET", "/api/log-items/search?q=&scope=my_foods&limit=1&offset=1"
        )
        self.assertEqual(status, 200)
        self.assertEqual([item["product"]["name"] for item in payload["items"]], ["Zebra Food"])
        self.assertIsNone(payload["next_offset"])

        status, payload, _ = self.request(
            "GET", "/api/log-items/search?q=&scope=my_foods&limit=1&offset=2"
        )
        self.assertEqual(status, 200)
        self.assertEqual(payload, {"items": [], "next_offset": None})

    def test_log_items_search_history_populates_last_used_for_products_and_logged_meals(self) -> None:
        status, payload, _ = self.request("GET", "/api/log-items/search?q=apple&scope=history")
        self.assertEqual(status, 200)
        self.assertEqual(
            payload,
            {
                "items": [
                    {
                        "type": "product",
                        "product": self.qa_apple_search_dto(),
                        "last_used": {
                            "log_date": "2026-11-18",
                            "quantity": {"amount": "100", "unit": "g"},
                        },
                    }
                ],
                "next_offset": None,
            },
        )

        status, payload, _ = self.request("GET", "/api/log-items/search?q=meal&scope=history")
        self.assertEqual(status, 200)
        self.assertEqual(payload, {"items": [], "next_offset": None})

        status, _, _ = self.request(
            "POST",
            "/api/logs",
            {
                "log_date": "2026-11-19",
                "meal_slot": "breakfast",
                "item": {"type": "meal", "id": "qa-meal-1"},
                "quantity": {"amount": "100", "unit": "g"},
            },
        )
        self.assertEqual(status, 201)

        status, payload, _ = self.request("GET", "/api/log-items/search?q=meal&scope=history")
        self.assertEqual(status, 200)
        self.assertEqual(
            [
                {
                    "type": item["type"],
                    "id": item["meal"]["id"],
                    "last_used": item["last_used"],
                }
                for item in payload["items"]
            ],
            [
                {
                    "type": "meal",
                    "id": "qa-meal-1",
                    "last_used": {
                        "log_date": "2026-11-19",
                        "quantity": {"amount": "100", "unit": "g"},
                    },
                }
            ],
        )

        status, payload, _ = self.request("GET", "/api/log-items/search?q=meal&scope=all")
        self.assertEqual(status, 200)
        self.assertIsNone(payload["items"][0]["last_used"])

    def test_log_items_search_rejects_bad_scope_limit_offset_and_requires_auth(self) -> None:
        for path in (
            "/api/log-items/search?scope=wrong",
            "/api/log-items/search?limit=abc",
            "/api/log-items/search?limit=1.5",
            "/api/log-items/search?offset=-1",
            "/api/log-items/search?offset=abc",
        ):
            status, payload, _ = self.request("GET", path)
            self.assertEqual(status, 400, path)
            self.assertEqual(payload["error"]["code"], "validation", path)

        saved = self.cookie
        self.cookie = ""
        try:
            status, payload, _ = self.request("GET", "/api/log-items/search?q=apple")
        finally:
            self.cookie = saved
        self.assertEqual(status, 401)
        self.assertEqual(payload["error"]["code"], "unauthorized")

    def test_log_items_search_caps_next_offset_at_200(self) -> None:
        with self.server.state.lock:
            for index in range(205):
                self.server.state.custom_foods.append(
                    {
                        "id": f"qa-cap-{index:03d}",
                        "source": "custom",
                        "source_id": f"qa-cap-{index:03d}",
                        "barcode": None,
                        "name": f"Cap Food {index:03d}",
                        "brand": None,
                        "categories": [],
                        "nutrition_summary": {"per_100g": {}},
                    }
                )
        status, payload, _ = self.request(
            "GET", "/api/log-items/search?q=&scope=my_foods&limit=50&offset=199"
        )
        self.assertEqual(status, 200)
        self.assertEqual([item["product"]["id"] for item in payload["items"]], ["qa-cap-199"])
        self.assertIsNone(payload["next_offset"])


    def test_logs_get_changed_row_only_on_captured_date(self) -> None:
        arm = self.request(
            "POST",
            "/__qa/logs-get/arm",
            {"log_date": "2026-11-19", "changed_row": True},
        )
        self.assertEqual(arm[0], 200)
        self.assertTrue(arm[1]["changed_row"])

        outcome: dict = {}
        thread = self.start_logs_get("2026-11-19", outcome)
        self.wait_for_logs_get_in_flight(1)
        status, release, _ = self.request("POST", "/__qa/logs-get/release")
        self.assertEqual(status, 200)
        thread.join(timeout=10)
        self.assertFalse(thread.is_alive())
        status, payload, _ = outcome["response"]
        self.assertEqual(status, 200)
        ids = [row["id"] for row in payload["items"]]
        self.assertIn("refresh-log-1", ids)
        changed = [row for row in payload["items"] if row["id"] == "refresh-log-1"][0]
        self.assertEqual(changed["item"]["name"], "Native QA Refresh Row")
        self.assertEqual(changed["quantity"], {"amount": "100", "unit": "g"})

        # Subsequent GET for same date does not include changed row.
        status, followup, _ = self.request("GET", "/api/logs?log_date=2026-11-19")
        self.assertEqual(status, 200)
        self.assertNotIn("refresh-log-1", [row["id"] for row in followup["items"]])

        # Other date is never mutated by the changed arm.
        status, other, _ = self.request("GET", "/api/logs?log_date=2026-11-18")
        self.assertEqual(status, 200)
        self.assertNotIn("refresh-log-1", [row["id"] for row in other["items"]])

    def test_logs_get_changed_row_reset_and_expiry_isolation(self) -> None:
        arm = self.request(
            "POST",
            "/__qa/logs-get/arm",
            {"log_date": "2026-11-19", "changed_row": True},
        )
        self.assertEqual(arm[0], 200)

        # Reset before release: no changed row leaks.
        outcome: dict = {}
        thread = self.start_logs_get("2026-11-19", outcome)
        self.wait_for_logs_get_in_flight(1)
        reset = self.request("POST", "/__qa/reset", {"today": "2026-11-19"})
        self.assertEqual(reset[0], 200)
        self.login()
        thread.join(timeout=10)
        self.assertFalse(thread.is_alive())
        status, payload, _ = outcome["response"]
        self.assertEqual(status, 503)
        status, after, _ = self.request("GET", "/api/logs?log_date=2026-11-19")
        self.assertEqual(status, 200)
        self.assertNotIn("refresh-log-1", [row["id"] for row in after["items"]])

        # Expiry path with patched timeout also does not leak changed row.
        arm = self.request(
            "POST",
            "/__qa/logs-get/arm",
            {"log_date": "2026-11-19", "changed_row": True},
        )
        self.assertEqual(arm[0], 200)
        outcome = {}
        with unittest.mock.patch.object(mock, "LOGS_GET_HOLD_TIMEOUT_SECONDS", 0.1):
            thread = self.start_logs_get("2026-11-19", outcome)
            self.wait_for_logs_get_in_flight(1)
            thread.join(timeout=5)
            self.assertFalse(thread.is_alive())
            status, payload, _ = outcome["response"]
            self.assertEqual(status, 503)
        status, after, _ = self.request("GET", "/api/logs?log_date=2026-11-19")
        self.assertEqual(status, 200)
        self.assertNotIn("refresh-log-1", [row["id"] for row in after["items"]])

    def test_log_put_attempts_count_success_missing_and_reset(self) -> None:
        baseline = self.state()
        self.assertEqual(baseline["log_put_attempts"], 0)
        self.assertFalse(baseline["fail_log_put_once"])
        self.assertFalse(baseline["log_put_fail_once_armed"])

        status, updated, _ = self.request(
            "PUT",
            "/api/logs/hist-log-001",
            {"meal_slot": "lunch"},
        )
        self.assertEqual(status, 200)
        self.assertEqual(updated["id"], "hist-log-001")
        self.assertEqual(updated["meal_slot"], "lunch")
        after_valid = self.state()
        self.assertEqual(after_valid["log_put_attempts"], 1)
        self.assertEqual(after_valid["log_count"], 8)

        status, fetched, _ = self.request("GET", "/api/logs/hist-log-001")
        self.assertEqual(status, 200)
        self.assertEqual(fetched["id"], "hist-log-001")
        self.assertEqual(fetched["log_date"], "2026-11-18")
        self.assertEqual(fetched["quantity"], {"amount": "100", "unit": "g"})
        self.assertEqual(fetched["notes"], "Native QA historical breakfast")
        self.assertEqual(fetched["meal_slot"], "lunch")

        status, payload, _ = self.request(
            "PUT",
            "/api/logs/hist-log-missing",
            {"meal_slot": "dinner"},
        )
        self.assertEqual(status, 404)
        self.assertEqual(payload["error"]["code"], "not_found")
        after_missing = self.state()
        self.assertEqual(after_missing["log_put_attempts"], 2)
        self.assertEqual(after_missing["logs"], after_valid["logs"])
        self.assertEqual(after_missing["log_count"], 8)

        self.reset_and_login()
        after_reset = self.state()
        self.assertEqual(after_reset["log_put_attempts"], 0)
        self.assertEqual(after_reset["log_post_attempts"], 0)
        self.assertEqual(after_reset["log_delete_attempts"], 0)
        self.assertEqual(after_reset["log_count"], 8)
        original = next(
            row for row in after_reset["logs"] if row["id"] == "hist-log-001"
        )
        self.assertEqual(original["meal_slot"], "breakfast")

    def test_fail_log_put_once_preserves_row_and_consumes_only_once(self) -> None:
        self.reset_and_login(
            {"today": "2026-11-19", "fail_log_put_once": True}
        )
        armed = self.state()
        self.assertEqual(armed["log_put_attempts"], 0)
        self.assertTrue(armed["fail_log_put_once"])
        self.assertTrue(armed["log_put_fail_once_armed"])
        before = armed["logs"]

        status, payload, _ = self.request(
            "PUT",
            "/api/logs/hist-log-001",
            {"meal_slot": "lunch"},
        )
        self.assertEqual(status, 503)
        self.assertEqual(
            payload,
            {
                "error": {
                    "code": "temporarily_unavailable",
                    "message": mock.TRANSIENT_FAILURE_MESSAGE,
                }
            },
        )
        failed = self.state()
        self.assertEqual(failed["log_put_attempts"], 1)
        self.assertFalse(failed["log_put_fail_once_armed"])
        self.assertTrue(failed["fail_log_put_once"])
        self.assertEqual(failed["logs"], before)
        self.assertEqual(failed["log_count"], 8)

        status, updated, _ = self.request(
            "PUT",
            "/api/logs/hist-log-001",
            {"meal_slot": "lunch"},
        )
        self.assertEqual(status, 200)
        self.assertEqual(updated["meal_slot"], "lunch")
        succeeded = self.state()
        self.assertEqual(succeeded["log_put_attempts"], 2)
        self.assertEqual(succeeded["log_count"], 8)

        self.reset_and_login()
        cleared = self.state()
        self.assertEqual(cleared["log_put_attempts"], 0)
        self.assertFalse(cleared["fail_log_put_once"])
        self.assertFalse(cleared["log_put_fail_once_armed"])

    def test_health_advertises_log_put_fail_once_capability(self) -> None:
        status, payload, _ = self.request("GET", "/__qa/health")
        self.assertEqual(status, 200)
        self.assertTrue(payload["capabilities"]["fail_log_put_once"])

        self.reset_and_login(
            {"today": "2026-11-19", "fail_log_put_once": True}
        )
        status, payload, _ = self.request("GET", "/__qa/health")
        self.assertEqual(status, 200)
        self.assertTrue(payload["capabilities"]["fail_log_put_once"])
        self.assertTrue(self.state()["fail_log_put_once"])

    def test_keyed_product_post_replay_returns_existing_log_once(self) -> None:
        key = "contract-key-product"
        body = self.keyed_log_body(key)
        status, created, _ = self.request("POST", "/api/logs", body)
        self.assertEqual(status, 201)
        log_id = created["id"]
        self.assertEqual(created["quantity"], {"amount": "100", "unit": "g"})
        after_create = self.state()
        self.assertEqual(after_create["log_post_attempts"], 1)
        self.assertEqual(after_create["log_count"], 9)

        status, replayed, _ = self.request("POST", "/api/logs", body)
        self.assertEqual(status, 200)
        self.assertEqual(replayed["id"], log_id)
        self.assertEqual(replayed, created)
        after_replay = self.state()
        self.assertEqual(after_replay["log_post_attempts"], 2)
        self.assertEqual(after_replay["log_count"], 9)

        status, updated, _ = self.request(
            "PUT",
            f"/api/logs/{log_id}",
            {
                "quantity": {"amount": "150", "unit": "g"},
                "meal_slot": "dinner",
                "notes": "edited after create",
            },
        )
        self.assertEqual(status, 200)
        self.assertEqual(updated["quantity"], {"amount": "150", "unit": "g"})
        self.assertEqual(updated["meal_slot"], "dinner")
        self.assertEqual(updated["notes"], "edited after create")

        status, after_put, _ = self.request("POST", "/api/logs", body)
        self.assertEqual(status, 200)
        self.assertEqual(after_put["id"], log_id)
        self.assertEqual(after_put["quantity"], {"amount": "150", "unit": "g"})
        self.assertEqual(after_put["meal_slot"], "dinner")
        self.assertEqual(after_put["notes"], "edited after create")
        after_edited_replay = self.state()
        self.assertEqual(after_edited_replay["log_post_attempts"], 3)
        self.assertEqual(after_edited_replay["log_put_attempts"], 1)
        self.assertEqual(after_edited_replay["log_count"], 9)

        with self.subTest("numeric and timezone padding normalize"):
            self.reset_and_login()
            key = "contract-key-normalized"
            body = self.keyed_log_body(key, device_timezone="Europe/London")
            status, created, _ = self.request("POST", "/api/logs", body)
            self.assertEqual(status, 201)
            log_id = created["id"]

            for amount, timezone in [
                ("100.0", "  Europe/London  "),
                ("1E+2", "Europe/London"),
            ]:
                replay = self.keyed_log_body(
                    key,
                    amount=amount,
                    device_timezone=timezone,
                )
                status, replayed, _ = self.request("POST", "/api/logs", replay)
                self.assertEqual(status, 200)
                self.assertEqual(replayed["id"], log_id)
            state = self.state()
            self.assertEqual(state["log_post_attempts"], 3)
            self.assertEqual(state["log_count"], 9)

        with self.subTest("blank omitted and null timezone normalize to none"):
            self.reset_and_login()
            key = "contract-key-timezone-none"
            status, created, _ = self.request(
                "POST",
                "/api/logs",
                self.keyed_log_body(key, device_timezone="   "),
            )
            self.assertEqual(status, 201)
            log_id = created["id"]

            omitted = self.keyed_log_body(key)
            omitted.pop("device_timezone", None)
            status, replayed, _ = self.request("POST", "/api/logs", omitted)
            self.assertEqual(status, 200)
            self.assertEqual(replayed["id"], log_id)

            status, replayed, _ = self.request(
                "POST",
                "/api/logs",
                self.keyed_log_body(key, device_timezone=None),
            )
            self.assertEqual(status, 200)
            self.assertEqual(replayed["id"], log_id)
            state = self.state()
            self.assertEqual(state["log_post_attempts"], 3)
            self.assertEqual(state["log_count"], 9)

        with self.subTest("notes whitespace and unit remain significant"):
            self.reset_and_login()
            key = "contract-key-significant"
            body = self.keyed_log_body(key, notes="exact notes")
            status, created, _ = self.request("POST", "/api/logs", body)
            self.assertEqual(status, 201)
            log_id = created["id"]

            status, payload, _ = self.request(
                "POST",
                "/api/logs",
                self.keyed_log_body(key, notes="exact notes "),
            )
            self.assertEqual(status, 409)
            self.assertEqual(payload["error"]["code"], "conflict")

            status, payload, _ = self.request(
                "POST",
                "/api/logs",
                self.keyed_log_body(key, notes="exact notes", unit="kg"),
            )
            self.assertEqual(status, 409)
            self.assertEqual(payload["error"]["code"], "conflict")

            state = self.state()
            self.assertEqual(state["log_post_attempts"], 3)
            self.assertEqual(state["log_count"], 9)
            status, fetched, _ = self.request("GET", f"/api/logs/{log_id}")
            self.assertEqual(status, 200)
            self.assertEqual(fetched, created)

        with self.subTest("fail once is not consumed by replay or conflict"):
            self.reset_and_login()
            key = "contract-key-fail-once"
            body = self.keyed_log_body(key)
            status, created, _ = self.request("POST", "/api/logs", body)
            self.assertEqual(status, 201)
            log_id = created["id"]

            # Arm directly so the replay map is not cleared by a reset.
            direct = type(self).server.state  # type: ignore[attr-defined]
            with direct.lock:
                direct.log_post_mode = "fail_once"
                direct.log_fail_once_armed = True

            status, replayed, _ = self.request("POST", "/api/logs", body)
            self.assertEqual(status, 200)
            self.assertEqual(replayed["id"], log_id)
            with direct.lock:
                self.assertTrue(direct.log_fail_once_armed)

            status, payload, _ = self.request(
                "POST",
                "/api/logs",
                self.keyed_log_body(key, amount="125"),
            )
            self.assertEqual(status, 409)
            self.assertEqual(payload["error"]["code"], "conflict")
            with direct.lock:
                self.assertTrue(direct.log_fail_once_armed)

            unknown = self.keyed_log_body("contract-key-fail-once-unknown")
            status, payload, _ = self.request("POST", "/api/logs", unknown)
            self.assertEqual(status, 503)
            self.assertEqual(payload["error"]["code"], "temporarily_unavailable")
            with direct.lock:
                self.assertFalse(direct.log_fail_once_armed)
            failed = self.state()
            self.assertEqual(failed["log_post_attempts"], 4)
            self.assertEqual(failed["log_count"], 9)

            status, retried, _ = self.request("POST", "/api/logs", unknown)
            self.assertEqual(status, 201)
            self.assertNotEqual(retried["id"], log_id)
            final = self.state()
            self.assertEqual(final["log_post_attempts"], 5)
            self.assertEqual(final["log_count"], 10)

    def test_keyed_post_conflicting_fingerprint_fields_return_409(self) -> None:
        cases = [
            ("date", {}, {"log_date": "2026-11-20"}),
            ("slot", {}, {"meal_slot": "lunch"}),
            (
                "item type",
                {},
                {"item_type": "meal", "item_id": "qa-meal-1"},
            ),
            # A known key is compared before the item is resolved, so a
            # type-only change (same id) must already conflict.
            ("item type only", {}, {"item_type": "meal"}),
            ("item id", {}, {"item_id": "qa-pear"}),
            ("amount", {}, {"amount": "125"}),
            ("unit", {}, {"unit": "kg"}),
            (
                "timezone",
                {"device_timezone": "Europe/London"},
                {"device_timezone": "Europe/Paris"},
            ),
            ("notes", {"notes": "note"}, {"notes": "note "}),
        ]
        for label, create_overrides, conflict_overrides in cases:
            with self.subTest(label):
                self.reset_and_login()
                key = "contract-conflict-" + label.replace(" ", "-")
                body = self.keyed_log_body(key, **create_overrides)
                status, created, _ = self.request("POST", "/api/logs", body)
                self.assertEqual(status, 201)

                status, payload, _ = self.request(
                    "POST",
                    "/api/logs",
                    self.keyed_log_body(key, **conflict_overrides),
                )
                self.assertEqual(status, 409)
                self.assertEqual(payload["error"]["code"], "conflict")
                state = self.state()
                self.assertEqual(state["log_post_attempts"], 2)
                self.assertEqual(state["log_count"], 9)

                status, fetched, _ = self.request(
                    "GET", f"/api/logs/{created['id']}"
                )
                self.assertEqual(status, 200)
                self.assertEqual(fetched, created)

    def test_failed_keyed_post_does_not_reserve_key(self) -> None:
        self.reset_and_login(
            {"today": "2026-11-19", "log_post": "fail_once"}
        )
        key = "contract-key-failed-create"
        body = self.keyed_log_body(key)
        before = self.state()

        status, payload, _ = self.request("POST", "/api/logs", body)
        self.assertEqual(status, 503)
        self.assertEqual(payload["error"]["code"], "temporarily_unavailable")
        failed = self.state()
        self.assertEqual(failed["log_post_attempts"], 1)
        self.assertEqual(failed["log_count"], 8)
        self.assertEqual(failed["logs"], before["logs"])

        status, created, _ = self.request("POST", "/api/logs", body)
        self.assertEqual(status, 201)
        after_create = self.state()
        self.assertEqual(after_create["log_post_attempts"], 2)
        self.assertEqual(after_create["log_count"], 9)

        status, replayed, _ = self.request("POST", "/api/logs", body)
        self.assertEqual(status, 200)
        self.assertEqual(replayed["id"], created["id"])
        final = self.state()
        self.assertEqual(final["log_post_attempts"], 3)
        self.assertEqual(final["log_count"], 9)

    def test_deleting_keyed_log_releases_key_for_new_create(self) -> None:
        key = "contract-key-delete-release"
        body = self.keyed_log_body(key)
        status, created, _ = self.request("POST", "/api/logs", body)
        self.assertEqual(status, 201)
        old_id = created["id"]

        status, _, _ = self.request("DELETE", f"/api/logs/{old_id}")
        self.assertEqual(status, 204)
        after_delete = self.state()
        self.assertEqual(after_delete["log_delete_attempts"], 1)
        self.assertEqual(after_delete["log_count"], 8)

        status, replacement, _ = self.request("POST", "/api/logs", body)
        self.assertEqual(status, 201)
        new_id = replacement["id"]
        self.assertNotEqual(new_id, old_id)
        after_recreate = self.state()
        self.assertEqual(after_recreate["log_post_attempts"], 2)
        self.assertEqual(after_recreate["log_count"], 9)

        status, _, _ = self.request("GET", f"/api/logs/{old_id}")
        self.assertEqual(status, 404)

        status, payload, _ = self.request("DELETE", f"/api/logs/{old_id}")
        self.assertEqual(status, 404)
        self.assertEqual(payload["error"]["code"], "not_found")
        after_repeat = self.state()
        self.assertEqual(after_repeat["log_delete_attempts"], 2)
        self.assertEqual(after_repeat["log_count"], 9)
        status, fetched, _ = self.request("GET", f"/api/logs/{new_id}")
        self.assertEqual(status, 200)
        self.assertEqual(fetched["id"], new_id)

        status, replayed, _ = self.request("POST", "/api/logs", body)
        self.assertEqual(status, 200)
        self.assertEqual(replayed["id"], new_id)
        final = self.state()
        self.assertEqual(final["log_post_attempts"], 3)
        self.assertEqual(final["log_count"], 9)

    def test_reset_clears_replay_map_counters_and_failure_flags(self) -> None:
        self.reset_and_login(
            {"today": "2026-11-19", "fail_log_put_once": True}
        )
        key = "contract-key-reset"
        body = self.keyed_log_body(key)
        status, created, _ = self.request("POST", "/api/logs", body)
        self.assertEqual(status, 201)
        old_id = created["id"]

        status, _, _ = self.request(
            "PUT",
            "/api/logs/hist-log-001",
            {"meal_slot": "lunch"},
        )
        self.assertEqual(status, 503)
        before_reset = self.state()
        self.assertEqual(before_reset["log_put_attempts"], 1)
        self.assertEqual(before_reset["log_post_attempts"], 1)
        self.assertTrue(before_reset["fail_log_put_once"])
        self.assertFalse(before_reset["log_put_fail_once_armed"])
        epoch_before = before_reset["fixture_epoch"]

        self.reset_and_login()
        after_reset = self.state()
        self.assertEqual(after_reset["fixture_epoch"], epoch_before + 1)
        self.assertEqual(after_reset["log_put_attempts"], 0)
        self.assertEqual(after_reset["log_post_attempts"], 0)
        self.assertEqual(after_reset["log_delete_attempts"], 0)
        self.assertFalse(after_reset["fail_log_put_once"])
        self.assertFalse(after_reset["log_put_fail_once_armed"])
        self.assertEqual(after_reset["log_count"], 8)
        self.assertEqual(
            [row["id"] for row in after_reset["logs"]],
            [f"hist-log-{index:03d}" for index in range(1, 9)],
        )
        original = next(
            row for row in after_reset["logs"] if row["id"] == "hist-log-001"
        )
        self.assertEqual(original["meal_slot"], "breakfast")

        status, _, _ = self.request("GET", f"/api/logs/{old_id}")
        self.assertEqual(status, 404)
        status, recreated, _ = self.request("POST", "/api/logs", body)
        self.assertEqual(status, 201)
        self.assertNotEqual(recreated["id"], old_id)
        final = self.state()
        self.assertEqual(final["log_post_attempts"], 1)
        self.assertEqual(final["log_count"], 9)

    def test_keyed_meal_post_and_replay_use_meal_nutrients(self) -> None:
        key = "contract-key-meal"
        body = self.keyed_log_body(
            key,
            item_type="meal",
            item_id="qa-meal-1",
        )
        status, preview, _ = self.request(
            "GET",
            "/api/meals/qa-meal-1/nutrients?amount=100&unit=g",
        )
        self.assertEqual(status, 200)

        status, created, _ = self.request("POST", "/api/logs", body)
        self.assertEqual(status, 201)
        self.assertEqual(created["item"]["type"], "meal")
        self.assertEqual(created["item"]["id"], "qa-meal-1")
        self.assertEqual(created["nutrients"], preview["nutrients"])

        status, replayed, _ = self.request("POST", "/api/logs", body)
        self.assertEqual(status, 200)
        self.assertEqual(replayed["id"], created["id"])
        self.assertEqual(replayed["nutrients"], preview["nutrients"])
        final = self.state()
        self.assertEqual(final["log_post_attempts"], 2)
        self.assertEqual(final["log_count"], 9)

    def test_unkeyed_and_unslotted_posts_preserve_optional_contract(self) -> None:
        def assert_slot_none(log_id: str) -> None:
            status, fetched, _ = self.request("GET", f"/api/logs/{log_id}")
            self.assertEqual(status, 200)
            self.assertIsNone(fetched["meal_slot"])
            row = next(
                log for log in self.state()["logs"] if log["id"] == log_id
            )
            self.assertIsNone(row["meal_slot"])

        with self.subTest("unkeyed identical posts create twice"):
            self.reset_and_login()
            body = self.keyed_log_body("unused-key")
            body.pop("idempotency_key")
            status, first, _ = self.request("POST", "/api/logs", body)
            self.assertEqual(status, 201)
            status, second, _ = self.request("POST", "/api/logs", body)
            self.assertEqual(status, 201)
            self.assertNotEqual(first["id"], second["id"])
            state = self.state()
            self.assertEqual(state["log_post_attempts"], 2)
            self.assertEqual(state["log_count"], 10)

        for label, item_type, item_id in [
            ("product", "product", "qa-apple"),
            ("meal", "meal", "qa-meal-1"),
        ]:
            with self.subTest(f"{label} absent then null slot"):
                self.reset_and_login()
                key = f"contract-unslotted-{label}-absent"
                body = self.keyed_log_body(
                    key,
                    meal_slot=None,
                    item_type=item_type,
                    item_id=item_id,
                )
                body.pop("meal_slot")
                status, created, _ = self.request("POST", "/api/logs", body)
                self.assertEqual(status, 201)
                self.assertIsNone(created["meal_slot"])
                self.assertIsNone(created["notes"])

                status, replayed, _ = self.request(
                    "POST",
                    "/api/logs",
                    self.keyed_log_body(
                        key,
                        meal_slot=None,
                        item_type=item_type,
                        item_id=item_id,
                    ),
                )
                self.assertEqual(status, 200)
                self.assertEqual(replayed["id"], created["id"])
                self.assertIsNone(replayed["meal_slot"])
                self.assertIsNone(replayed["notes"])
                assert_slot_none(created["id"])
                self.assertEqual(self.state()["log_post_attempts"], 2)
                self.assertEqual(self.state()["log_count"], 9)

            with self.subTest(f"{label} null then omitted slot"):
                self.reset_and_login()
                key = f"contract-unslotted-{label}-null"
                status, created, _ = self.request(
                    "POST",
                    "/api/logs",
                    self.keyed_log_body(
                        key,
                        meal_slot=None,
                        item_type=item_type,
                        item_id=item_id,
                    ),
                )
                self.assertEqual(status, 201)
                self.assertIsNone(created["meal_slot"])

                omitted = self.keyed_log_body(
                    key,
                    meal_slot=None,
                    item_type=item_type,
                    item_id=item_id,
                )
                omitted.pop("meal_slot")
                status, replayed, _ = self.request(
                    "POST", "/api/logs", omitted
                )
                self.assertEqual(status, 200)
                self.assertEqual(replayed["id"], created["id"])
                self.assertIsNone(replayed["meal_slot"])
                assert_slot_none(created["id"])
                self.assertEqual(self.state()["log_post_attempts"], 2)
                self.assertEqual(self.state()["log_count"], 9)

        with self.subTest("keyed and unkeyed posts stay independent"):
            self.reset_and_login()
            keyed_body = self.keyed_log_body("contract-key-vs-unkeyed")
            status, keyed, _ = self.request("POST", "/api/logs", keyed_body)
            self.assertEqual(status, 201)
            unkeyed_body = dict(keyed_body)
            unkeyed_body.pop("idempotency_key")
            status, unkeyed, _ = self.request(
                "POST", "/api/logs", unkeyed_body
            )
            self.assertEqual(status, 201)
            self.assertNotEqual(keyed["id"], unkeyed["id"])
            status, replayed, _ = self.request(
                "POST", "/api/logs", keyed_body
            )
            self.assertEqual(status, 200)
            self.assertEqual(replayed["id"], keyed["id"])
            state = self.state()
            self.assertEqual(state["log_post_attempts"], 3)
            self.assertEqual(state["log_count"], 10)


if __name__ == "__main__":
    unittest.main(verbosity=2)
