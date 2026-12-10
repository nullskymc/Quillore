#!/usr/bin/env python3
"""Stateless Google OAuth token relay for Quillore.

The desktop app performs the PKCE authorization flow itself and posts the
token request here; the relay adds the client secret and forwards it to
Google. Nothing is stored and no token material is logged.
"""

from __future__ import annotations

import ipaddress
import json
import os
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN_PATH = "/oauth/google/token"
MAX_BODY = 8 * 1024
RATE_LIMIT = 30
RATE_WINDOW = 60.0
FORWARDED_FIELDS = ("grant_type", "code", "code_verifier", "redirect_uri", "refresh_token")
LOOPBACK_HOSTS = {"127.0.0.1", "::1", "localhost"}


def log(message: str) -> None:
    print(time.strftime("%Y-%m-%dT%H:%M:%S%z"), message, file=sys.stderr, flush=True)


def is_loopback_redirect(value: str) -> bool:
    try:
        parsed = urllib.parse.urlsplit(value)
    except ValueError:
        return False
    if parsed.scheme != "http" or parsed.hostname is None or parsed.port is None:
        return False
    if parsed.username or parsed.password or parsed.query or parsed.fragment:
        return False
    return parsed.hostname in LOOPBACK_HOSTS


class RateLimiter:
    def __init__(self, limit: int, window: float) -> None:
        self.limit = limit
        self.window = window
        self.hits: dict[str, list[float]] = {}
        self.lock = threading.Lock()

    def allow(self, key: str) -> bool:
        now = time.monotonic()
        with self.lock:
            recent = [stamp for stamp in self.hits.get(key, []) if now - stamp < self.window]
            if len(recent) >= self.limit:
                self.hits[key] = recent
                return False
            recent.append(now)
            self.hits[key] = recent
            if len(self.hits) > 10_000:
                self.hits = {k: v for k, v in self.hits.items() if v and now - v[-1] < self.window}
            return True


class Config:
    def __init__(self) -> None:
        self.client_id = os.environ.get("GOOGLE_CLIENT_ID", "").strip()
        self.client_secret = os.environ.get("GOOGLE_CLIENT_SECRET", "").strip()
        self.token_url = os.environ.get("GOOGLE_TOKEN_URL", "https://oauth2.googleapis.com/token")
        self.host = os.environ.get("BROKER_HOST", "127.0.0.1")
        self.port = int(os.environ.get("BROKER_PORT", "8787"))
        if not self.client_id or not self.client_secret:
            raise SystemExit("GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET are required")


def make_handler(config: Config, limiter: RateLimiter):
    class Handler(BaseHTTPRequestHandler):
        server_version = "quillore-oauth-broker"
        sys_version = ""

        def log_message(self, format: str, *args) -> None:  # noqa: A002
            return

        def send_json(self, status: int, body: bytes | dict) -> None:
            payload = body if isinstance(body, bytes) else json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def client_ip(self) -> str:
            peer = self.client_address[0]
            forwarded = self.headers.get("X-Forwarded-For", "")
            if forwarded and ipaddress.ip_address(peer).is_loopback:
                return forwarded.split(",")[0].strip()
            return peer

        def do_GET(self) -> None:
            self.send_json(405 if self.path.split("?")[0] == TOKEN_PATH else 404, {"error": "not_found"})

        def do_POST(self) -> None:
            started = time.monotonic()
            if self.path.split("?")[0] != TOKEN_PATH:
                self.send_json(404, {"error": "not_found"})
                return
            if not limiter.allow(self.client_ip()):
                self.send_json(429, {"error": "rate_limited"})
                return
            content_type = self.headers.get("Content-Type", "").split(";")[0].strip().lower()
            if content_type != "application/x-www-form-urlencoded":
                self.send_json(415, {"error": "invalid_request", "error_description": "form encoding required"})
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                length = -1
            if length < 0 or length > MAX_BODY:
                self.send_json(413, {"error": "invalid_request", "error_description": "body too large"})
                return
            fields = urllib.parse.parse_qs(self.rfile.read(length).decode("utf-8", "replace"), keep_blank_values=True)
            form = {key: values[0] for key, values in fields.items() if values}

            error = self.validate(form)
            grant = form.get("grant_type", "-")
            if error:
                log(f"grant={grant[:32]} rejected={error['error']}")
                self.send_json(400, error)
                return

            upstream = {key: form[key] for key in FORWARDED_FIELDS if key in form}
            upstream["client_id"] = config.client_id
            upstream["client_secret"] = config.client_secret
            request = urllib.request.Request(
                config.token_url,
                data=urllib.parse.urlencode(upstream).encode(),
                headers={"Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"},
                method="POST",
            )
            try:
                with urllib.request.urlopen(request, timeout=15) as response:
                    status, body = response.status, response.read()
            except urllib.error.HTTPError as failure:
                status, body = failure.code, failure.read()
            except (urllib.error.URLError, TimeoutError, OSError):
                log(f"grant={grant} upstream=unavailable ms={int((time.monotonic() - started) * 1000)}")
                self.send_json(502, {"error": "upstream_unavailable"})
                return
            log(f"grant={grant} upstream={status} ms={int((time.monotonic() - started) * 1000)}")
            self.send_json(status, body)

        def validate(self, form: dict[str, str]) -> dict | None:
            supplied_client = form.get("client_id")
            if supplied_client and supplied_client != config.client_id:
                return {"error": "invalid_client"}
            grant = form.get("grant_type")
            if grant == "authorization_code":
                if not all(form.get(key) for key in ("code", "code_verifier", "redirect_uri")):
                    return {"error": "invalid_request", "error_description": "code, code_verifier and redirect_uri are required"}
                if not is_loopback_redirect(form["redirect_uri"]):
                    return {"error": "invalid_request", "error_description": "redirect_uri must be a loopback address"}
                return None
            if grant == "refresh_token":
                if not form.get("refresh_token"):
                    return {"error": "invalid_request", "error_description": "refresh_token is required"}
                return None
            return {"error": "unsupported_grant_type"}

    return Handler


def make_server(config: Config) -> ThreadingHTTPServer:
    server = ThreadingHTTPServer((config.host, config.port), make_handler(config, RateLimiter(RATE_LIMIT, RATE_WINDOW)))
    server.daemon_threads = True
    return server


def main() -> None:
    config = Config()
    server = make_server(config)
    log(f"listening on {config.host}:{config.port}")
    server.serve_forever()


if __name__ == "__main__":
    main()
