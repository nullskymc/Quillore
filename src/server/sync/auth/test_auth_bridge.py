import base64
import hashlib
import hmac
import json
import pathlib
import threading
import unittest
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import patch

import auth_bridge

BUILT_IN_CLIENT_ID = "337142059975-ci82cnocq9vj7b4knk4lebjnv4368l9v.apps.googleusercontent.com"
CUSTOM_CLIENT_ID = "custom-client.apps.googleusercontent.com"
FOREIGN_CLIENT_ID = "foreign-app.apps.googleusercontent.com"
JWT_SECRET = "test-jwt-secret-for-offline-ci"


def decode_hs256_jwt(token: str, secret: str) -> dict:
    parts = token.split(".")
    if len(parts) != 3:
        raise AssertionError(f"Expected 3 JWT parts, got {len(parts)}")
    signing_input = f"{parts[0]}.{parts[1]}".encode("ascii")
    expected_sig = base64.urlsafe_b64encode(
        hmac.new(secret.encode("utf-8"), signing_input, hashlib.sha256).digest()
    ).rstrip(b"=").decode("ascii")
    if not hmac.compare_digest(parts[2], expected_sig):
        raise AssertionError("JWT signature mismatch")
    padded = parts[1] + "=" * (-len(parts[1]) % 4)
    return json.loads(base64.urlsafe_b64decode(padded).decode("utf-8"))


class FakeGoogleUpstream:
    def __init__(self) -> None:
        self.tokeninfo_responses: dict[str, tuple[int, dict]] = {}
        self.drive_about_responses: dict[str, tuple[int, dict]] = {}
        self.drive_about_calls: list[str] = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args) -> None:
                return

            def send_json(self, status: int, body: dict) -> None:
                payload = json.dumps(body).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def do_GET(self) -> None:
                parsed = urllib.parse.urlsplit(self.path)
                if parsed.path == "/tokeninfo":
                    token = urllib.parse.parse_qs(parsed.query).get("access_token", [""])[0]
                    status, body = outer.tokeninfo_responses.get(token, (400, {"error": "invalid_token"}))
                    self.send_json(status, body)
                    return
                if parsed.path == "/drive/about":
                    auth = self.headers.get("Authorization", "")
                    token = auth[7:] if auth.lower().startswith("bearer ") else ""
                    outer.drive_about_calls.append(token)
                    status, body = outer.drive_about_responses.get(
                        token,
                        (
                            200,
                            {
                                "user": {
                                    "permissionId": "perm_12345678",
                                    "emailAddress": "alice@example.com",
                                    "displayName": "Alice",
                                }
                            },
                        ),
                    )
                    self.send_json(status, body)
                    return
                self.send_json(404, {"error": "not_found"})

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.tokeninfo_url = f"http://127.0.0.1:{self.server.server_port}/tokeninfo"
        self.drive_about_url = f"http://127.0.0.1:{self.server.server_port}/drive/about"

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()


class AuthBridgeClientIdTests(unittest.TestCase):
    def test_load_config_requires_allowed_google_client_ids(self) -> None:
        with self.assertRaises(SystemExit) as ctx:
            auth_bridge.load_config({"PGRST_JWT_SECRET": "secret"})
        self.assertIn("ALLOWED_GOOGLE_CLIENT_IDS", str(ctx.exception))

        with self.assertRaises(SystemExit) as ctx:
            auth_bridge.load_config({
                "PGRST_JWT_SECRET": "secret",
                "ALLOWED_GOOGLE_CLIENT_IDS": " ,  , ",
            })
        self.assertIn("ALLOWED_GOOGLE_CLIENT_IDS", str(ctx.exception))

    def test_load_config_parses_comma_separated_client_ids(self) -> None:
        secret, allowed, *_ = auth_bridge.load_config({
            "PGRST_JWT_SECRET": "secret",
            "ALLOWED_GOOGLE_CLIENT_IDS": "client-a.apps.googleusercontent.com, client-b.apps.googleusercontent.com ",
        })
        self.assertEqual(secret, "secret")
        self.assertEqual(
            allowed,
            {
                "client-a.apps.googleusercontent.com",
                "client-b.apps.googleusercontent.com",
            },
        )

    def test_verify_rejects_empty_allowed_client_ids_without_calling_upstream(self) -> None:
        with patch.object(auth_bridge, "fetch_json") as mock_fetch:
            identity, err = auth_bridge.verify_google_access_token(
                access_token="x" * 32,
                allowed_client_ids=set(),
                tokeninfo_url="https://tokeninfo.example",
                drive_about_url="https://drive.example",
            )
        self.assertIsNone(identity)
        self.assertEqual(err, "allowed_client_ids_not_configured")
        mock_fetch.assert_not_called()

    def test_verify_rejects_foreign_client_id(self) -> None:
        with patch.object(
            auth_bridge,
            "fetch_json",
            return_value=(
                200,
                {
                    "expires_in": "3500",
                    "scope": auth_bridge.DRIVE_FILE_SCOPE,
                    "aud": "foreign-app.apps.googleusercontent.com",
                },
            ),
        ) as mock_fetch:
            identity, err = auth_bridge.verify_google_access_token(
                access_token="x" * 32,
                allowed_client_ids={"quillore.apps.googleusercontent.com"},
                tokeninfo_url="https://tokeninfo.example",
                drive_about_url="https://drive.example",
            )
        self.assertIsNone(identity)
        self.assertEqual(err, "client_id_not_allowed")
        self.assertEqual(mock_fetch.call_count, 1)

    def test_verify_rejects_mismatched_azp_even_when_aud_matches(self) -> None:
        with patch.object(
            auth_bridge,
            "fetch_json",
            return_value=(
                200,
                {
                    "expires_in": "3500",
                    "scope": auth_bridge.DRIVE_FILE_SCOPE,
                    "aud": "quillore.apps.googleusercontent.com",
                    "azp": "foreign-app.apps.googleusercontent.com",
                },
            ),
        ):
            identity, err = auth_bridge.verify_google_access_token(
                access_token="x" * 32,
                allowed_client_ids={"quillore.apps.googleusercontent.com"},
                tokeninfo_url="https://tokeninfo.example",
                drive_about_url="https://drive.example",
            )
        self.assertIsNone(identity)
        self.assertEqual(err, "client_id_not_allowed")

    def test_verify_accepts_allowed_client_id(self) -> None:
        responses = [
            (
                200,
                {
                    "expires_in": "3500",
                    "scope": f"openid {auth_bridge.DRIVE_FILE_SCOPE}",
                    "aud": "quillore.apps.googleusercontent.com",
                    "azp": "quillore.apps.googleusercontent.com",
                },
            ),
            (
                200,
                {
                    "user": {
                        "permissionId": "perm_12345678",
                        "emailAddress": "alice@example.com",
                        "displayName": "Alice",
                    }
                },
            ),
        ]
        with patch.object(auth_bridge, "fetch_json", side_effect=responses):
            identity, err = auth_bridge.verify_google_access_token(
                access_token="x" * 32,
                allowed_client_ids={"quillore.apps.googleusercontent.com"},
                tokeninfo_url="https://tokeninfo.example",
                drive_about_url="https://drive.example",
            )
        self.assertIsNone(err)
        self.assertEqual(
            identity,
            {
                "userId": "google:perm_12345678",
                "email": "alice@example.com",
                "displayName": "Alice",
            },
        )


class AuthBridgeHttpTests(unittest.TestCase):
    def setUp(self) -> None:
        self.upstream = FakeGoogleUpstream()
        self.server = ThreadingHTTPServer(
            ("127.0.0.1", 0),
            auth_bridge.make_handler(
                jwt_secret=JWT_SECRET,
                allowed_client_ids={BUILT_IN_CLIENT_ID, CUSTOM_CLIENT_ID},
                tokeninfo_url=self.upstream.tokeninfo_url,
                drive_about_url=self.upstream.drive_about_url,
                limiter=auth_bridge.RateLimiter(100, 60.0),
            ),
        )
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.server.server_port}"

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.upstream.close()

    def request(
        self,
        method: str,
        path: str,
        headers: dict[str, str] | None = None,
        data: bytes | None = None,
    ) -> tuple[int, dict]:
        req = urllib.request.Request(self.base + path, data=data, headers=headers or {}, method=method)
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                return resp.status, json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as err:
            return err.code, json.loads(err.read().decode("utf-8"))

    def test_health_endpoint_returns_ok(self) -> None:
        status, body = self.request("GET", auth_bridge.HEALTH_PATH)
        self.assertEqual(status, 200)
        self.assertEqual(body, {"ok": True})

    def test_rejects_missing_or_non_json_content_type(self) -> None:
        for ct in ("", "text/plain", "application/x-www-form-urlencoded"):
            headers = {"Authorization": "Bearer " + "a" * 32}
            if ct:
                headers["Content-Type"] = ct
            status, body = self.request("POST", auth_bridge.AUTH_GOOGLE_PATH, headers=headers, data=b"{}")
            self.assertEqual(status, 415)
            self.assertEqual(body["error"], "unsupported_media_type")

    def test_rejects_oversized_request_body(self) -> None:
        oversized = b" " * (auth_bridge.MAX_BODY + 1)
        status, body = self.request(
            "POST",
            auth_bridge.AUTH_GOOGLE_PATH,
            headers={
                "Authorization": "Bearer " + "a" * 32,
                "Content-Type": "application/json",
            },
            data=oversized,
        )
        self.assertEqual(status, 413)
        self.assertEqual(body["error"], "payload_too_large")

    def test_rejects_invalid_and_expired_and_unscoped_tokens(self) -> None:
        expired_token = "expired-" + "x" * 24
        unscoped_token = "unscoped-" + "x" * 24
        self.upstream.tokeninfo_responses[expired_token] = (
            200,
            {"expires_in": "0", "scope": auth_bridge.DRIVE_FILE_SCOPE, "aud": BUILT_IN_CLIENT_ID},
        )
        self.upstream.tokeninfo_responses[unscoped_token] = (
            200,
            {"expires_in": "3500", "scope": "openid email", "aud": BUILT_IN_CLIENT_ID},
        )

        cases = [
            ("unknown-" + "x" * 24, "invalid_google_token"),
            (expired_token, "expired_google_token"),
            (unscoped_token, "missing_drive_file_scope"),
        ]
        for token, expected_err in cases:
            status, body = self.request(
                "POST",
                auth_bridge.AUTH_GOOGLE_PATH,
                headers={
                    "Authorization": f"Bearer {token}",
                    "Content-Type": "application/json; charset=utf-8",
                },
                data=b"{}",
            )
            self.assertEqual(status, 401, expected_err)
            self.assertEqual(body, {"error": expected_err})
            self.assertNotIn("token", body)

    def test_rejects_non_allowlisted_client_with_403_and_no_jwt(self) -> None:
        foreign_token = "foreign-" + "x" * 24
        self.upstream.tokeninfo_responses[foreign_token] = (
            200,
            {
                "expires_in": "3500",
                "scope": auth_bridge.DRIVE_FILE_SCOPE,
                "aud": FOREIGN_CLIENT_ID,
                "azp": FOREIGN_CLIENT_ID,
            },
        )
        status, body = self.request(
            "POST",
            auth_bridge.AUTH_GOOGLE_PATH,
            headers={
                "Authorization": f"Bearer {foreign_token}",
                "Content-Type": "application/json",
            },
            data=b"{}",
        )
        self.assertEqual(status, 403)
        self.assertEqual(body, {"error": "client_id_not_allowed"})
        self.assertNotIn("token", body)
        self.assertEqual(self.upstream.drive_about_calls, [])

    def test_accepts_built_in_and_allowlisted_custom_clients_for_same_identity(self) -> None:
        for idx, client_id in enumerate((BUILT_IN_CLIENT_ID, CUSTOM_CLIENT_ID)):
            token = f"valid-{idx}-" + "x" * 24
            self.upstream.tokeninfo_responses[token] = (
                200,
                {
                    "expires_in": "3500",
                    "scope": f"openid {auth_bridge.DRIVE_FILE_SCOPE}",
                    "aud": client_id,
                    "azp": client_id,
                },
            )
            status, body = self.request(
                "POST",
                auth_bridge.AUTH_GOOGLE_PATH,
                headers={
                    "Authorization": f"Bearer {token}",
                    "Content-Type": "application/json; charset=utf-8",
                },
                data=b"{}",
            )
            self.assertEqual(status, 200, client_id)
            self.assertEqual(body["userId"], "google:perm_12345678")
            self.assertEqual(body["email"], "alice@example.com")
            self.assertEqual(body["displayName"], "Alice")
            claims = decode_hs256_jwt(body["token"], JWT_SECRET)
            self.assertEqual(claims["role"], "quillore_api")
            self.assertEqual(claims["sub"], "google:perm_12345678")
            self.assertEqual(claims["email"], "alice@example.com")

    def test_docker_compose_defaults_built_in_client_and_defines_auth_healthcheck(self) -> None:
        compose_path = pathlib.Path(__file__).resolve().parent.parent / "docker-compose.yml"
        text = compose_path.read_text(encoding="utf-8")
        self.assertIn(f"${{ALLOWED_GOOGLE_CLIENT_IDS:-{BUILT_IN_CLIENT_ID}}}", text)
        self.assertIn("http://127.0.0.1:3457/health", text)


if __name__ == "__main__":
    unittest.main()
