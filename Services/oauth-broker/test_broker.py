import io
import json
import os
import threading
import unittest
import urllib.error
import urllib.parse
import urllib.request
from contextlib import redirect_stderr
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import broker

CLIENT_ID = "test-client.apps.googleusercontent.com"
SECRET = "configured-secret-value"
VERIFIER = "v" * 43


class FakeGoogle:
    def __init__(self):
        self.requests = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                return

            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"])).decode()
                outer.requests.append(dict(urllib.parse.parse_qsl(body)))
                payload = json.dumps({"access_token": "at", "expires_in": 3599}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_port}/token"

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class BrokerTests(unittest.TestCase):
    def setUp(self):
        self.google = FakeGoogle()
        self.start_broker(self.google.url)

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.google.close()

    def start_broker(self, token_url):
        env = {
            "GOOGLE_CLIENT_ID": CLIENT_ID,
            "GOOGLE_CLIENT_SECRET": SECRET,
            "GOOGLE_TOKEN_URL": token_url,
            "BROKER_PORT": "0",
        }
        previous = {key: os.environ.get(key) for key in env}
        os.environ.update(env)
        try:
            self.server = broker.make_server(broker.Config())
        finally:
            for key, value in previous.items():
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.server.server_port}"

    def post(self, fields, path=broker.TOKEN_PATH, content_type="application/x-www-form-urlencoded", data=None):
        body = data if data is not None else urllib.parse.urlencode(fields).encode()
        request = urllib.request.Request(self.base + path, data=body, method="POST", headers={"Content-Type": content_type})
        try:
            with urllib.request.urlopen(request, timeout=5) as response:
                return response.status, json.loads(response.read()), response.headers
        except urllib.error.HTTPError as failure:
            return failure.code, json.loads(failure.read() or b"{}"), failure.headers

    def code_fields(self, **overrides):
        fields = {
            "grant_type": "authorization_code",
            "code": "4/abc",
            "code_verifier": VERIFIER,
            "redirect_uri": "http://127.0.0.1:53682/callback",
        }
        fields.update(overrides)
        return fields

    def test_code_exchange_adds_configured_secret_and_drops_client_secret(self):
        status, body, headers = self.post(self.code_fields(client_secret="from-client", client_id=CLIENT_ID, extra="x"))
        self.assertEqual(status, 200)
        self.assertEqual(body["access_token"], "at")
        self.assertEqual(headers["Cache-Control"], "no-store")
        upstream = self.google.requests[-1]
        self.assertEqual(upstream["client_secret"], SECRET)
        self.assertEqual(upstream["client_id"], CLIENT_ID)
        self.assertNotIn("extra", upstream)

    def test_refresh_is_forwarded(self):
        status, _, _ = self.post({"grant_type": "refresh_token", "refresh_token": "1//r"})
        self.assertEqual(status, 200)
        self.assertEqual(self.google.requests[-1]["refresh_token"], "1//r")
        self.assertEqual(self.google.requests[-1]["client_secret"], SECRET)

    def test_rejects_non_loopback_redirect(self):
        for uri in ("https://evil.example/cb", "http://127.0.0.1/cb", "http://example.com:8080/cb", "http://127.0.0.1:80/cb?x=1"):
            status, body, _ = self.post(self.code_fields(redirect_uri=uri))
            self.assertEqual(status, 400, uri)
            self.assertEqual(body["error"], "invalid_request")
        self.assertEqual(self.google.requests, [])

    def test_accepts_all_loopback_forms(self):
        for uri in ("http://localhost:5000/cb", "http://[::1]:5000/", "http://127.0.0.1:5000"):
            status, _, _ = self.post(self.code_fields(redirect_uri=uri))
            self.assertEqual(status, 200, uri)

    def test_unsupported_grant_and_mismatched_client(self):
        self.assertEqual(self.post({"grant_type": "password"})[1]["error"], "unsupported_grant_type")
        status, body, _ = self.post(self.code_fields(client_id="someone-else"))
        self.assertEqual((status, body["error"]), (400, "invalid_client"))

    def test_body_limit_content_type_and_paths(self):
        self.assertEqual(self.post({}, data=b"a=" + b"x" * (broker.MAX_BODY + 1))[0], 413)
        self.assertEqual(self.post({}, content_type="application/json", data=b"{}")[0], 415)
        self.assertEqual(self.post(self.code_fields(), path="/other")[0], 404)
        with self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(self.base + broker.TOKEN_PATH, timeout=5)
        self.assertEqual(caught.exception.code, 405)

    def test_rate_limit(self):
        statuses = [self.post({"grant_type": "password"})[0] for _ in range(broker.RATE_LIMIT + 1)]
        self.assertEqual(statuses[-1], 429)
        self.assertTrue(all(status == 400 for status in statuses[:-1]))

    def test_upstream_unavailable(self):
        self.server.shutdown()
        self.server.server_close()
        self.start_broker("http://127.0.0.1:9/token")
        status, body, _ = self.post(self.code_fields())
        self.assertEqual((status, body["error"]), (502, "upstream_unavailable"))

    def test_logs_contain_no_secrets(self):
        captured = io.StringIO()
        with redirect_stderr(captured):
            self.post(self.code_fields())
            self.post({"grant_type": "refresh_token", "refresh_token": "1//sensitive-refresh"})
            self.post(self.code_fields(redirect_uri="https://evil.example/cb"))
        log = captured.getvalue()
        self.assertIn("grant=authorization_code", log)
        for value in (VERIFIER, "4/abc", "1//sensitive-refresh", SECRET, "access_token"):
            self.assertNotIn(value, log)


if __name__ == "__main__":
    unittest.main()
