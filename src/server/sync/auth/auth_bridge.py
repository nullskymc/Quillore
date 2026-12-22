#!/usr/bin/env python3
"""Lightweight Google Drive OAuth -> PostgREST JWT bridge for Quillore SyncServer.

Verifies an existing Google Drive OAuth access token (drive.file scope) against
Google's tokeninfo and Drive about endpoints, then mints a short-lived HS256 JWT
scoped to that immutable Google user (`sub: "google:<permissionId>"`).

Uses Python standard library only. Nothing is persisted and no tokens are logged.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import ipaddress
import json
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

AUTH_GOOGLE_PATH = "/auth/google"
HEALTH_PATH = "/health"
JWT_TTL_SECONDS = 3600
MAX_BODY = 8 * 1024
RATE_LIMIT = 30
RATE_WINDOW = 60.0
DRIVE_FILE_SCOPE = "https://www.googleapis.com/auth/drive.file"
PERMISSION_ID_RE = re.compile(r"^[A-Za-z0-9_-]{4,128}$")


def log(msg: str) -> None:
    print(time.strftime("%Y-%m-%dT%H:%M:%S%z"), msg, file=sys.stderr, flush=True)


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def sign_hs256_jwt(secret: str, payload: dict) -> str:
    header = b64url(json.dumps({"alg": "HS256", "typ": "JWT"}, separators=(",", ":")).encode("utf-8"))
    body = b64url(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    signing_input = f"{header}.{body}".encode("ascii")
    sig = b64url(hmac.new(secret.encode("utf-8"), signing_input, hashlib.sha256).digest())
    return f"{header}.{body}.{sig}"


class RateLimiter:
    def __init__(self, limit: int, window: float) -> None:
        self.limit = limit
        self.window = window
        self.hits: dict[str, list[float]] = {}
        self.lock = threading.Lock()

    def allow(self, key: str) -> bool:
        now = time.monotonic()
        with self.lock:
            recent = [t for t in self.hits.get(key, []) if now - t < self.window]
            if len(recent) >= self.limit:
                self.hits[key] = recent
                return False
            recent.append(now)
            self.hits[key] = recent
            if len(self.hits) > 10_000:
                self.hits = {k: v for k, v in self.hits.items() if v and now - v[-1] < self.window}
            return True


def fetch_json(url: str, headers: dict[str, str] | None = None, timeout: float = 10.0) -> tuple[int, dict]:
    req = urllib.request.Request(url, headers=headers or {}, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return resp.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as err:
        raw = err.read().decode("utf-8", errors="replace")
        try:
            body = json.loads(raw)
        except Exception:
            body = {"error": raw[:200]}
        return err.code, body


def parse_allowed_client_ids(raw: str) -> set[str]:
    return {c.strip() for c in raw.split(",") if c.strip()}


def verify_google_access_token(
    access_token: str,
    allowed_client_ids: set[str],
    tokeninfo_url: str,
    drive_about_url: str,
) -> tuple[dict | None, str | None]:
    if not allowed_client_ids:
        return None, "allowed_client_ids_not_configured"

    qs = urllib.parse.urlencode({"access_token": access_token})
    status, info = fetch_json(f"{tokeninfo_url}?{qs}")
    if status != 200:
        return None, "invalid_google_token"

    try:
        expires_in = int(info.get("expires_in", "0"))
    except (TypeError, ValueError):
        expires_in = 0
    if expires_in <= 0:
        return None, "expired_google_token"

    scopes = set(str(info.get("scope", "")).split())
    if DRIVE_FILE_SCOPE not in scopes:
        return None, "missing_drive_file_scope"

    aud = str(info.get("aud") or "").strip()
    azp = str(info.get("azp") or "").strip()
    primary_client_id = aud or azp
    if not primary_client_id or primary_client_id not in allowed_client_ids:
        return None, "client_id_not_allowed"
    if azp and azp not in allowed_client_ids:
        return None, "client_id_not_allowed"

    about_status, about = fetch_json(
        drive_about_url,
        headers={"Authorization": f"Bearer {access_token}"},
    )
    if about_status != 200:
        return None, "drive_about_failed"

    user = about.get("user") or {}
    perm_id = str(user.get("permissionId") or "").strip()
    if not PERMISSION_ID_RE.match(perm_id):
        return None, "missing_permission_id"

    return {
        "userId": f"google:{perm_id}",
        "email": str(user.get("emailAddress") or "").strip() or None,
        "displayName": str(user.get("displayName") or "").strip() or None,
    }, None


def make_handler(
    jwt_secret: str,
    allowed_client_ids: set[str],
    tokeninfo_url: str,
    drive_about_url: str,
    limiter: RateLimiter,
):
    class Handler(BaseHTTPRequestHandler):
        server_version = "quillore-auth-bridge"
        sys_version = ""

        def log_message(self, format: str, *args) -> None:  # noqa: A002
            return

        def send_json(self, status: int, body: dict) -> None:
            payload = json.dumps(body, separators=(",", ":")).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def client_ip(self) -> str:
            peer = self.client_address[0]
            forwarded = self.headers.get("X-Forwarded-For", "")
            try:
                if forwarded and (ipaddress.ip_address(peer).is_loopback or ipaddress.ip_address(peer).is_private):
                    return forwarded.split(",")[0].strip()
            except ValueError:
                pass
            return peer

        def do_GET(self) -> None:
            path = self.path.split("?", 1)[0]
            if path == HEALTH_PATH:
                self.send_json(200, {"ok": True})
            else:
                self.send_json(404, {"error": "not_found"})

        def do_POST(self) -> None:
            path = self.path.split("?", 1)[0]
            if path != AUTH_GOOGLE_PATH:
                self.send_json(404, {"error": "not_found"})
                return
            ip = self.client_ip()
            if not limiter.allow(ip):
                self.send_json(429, {"error": "rate_limited"})
                return
            content_type = self.headers.get("Content-Type", "").split(";", 1)[0].strip().lower()
            if content_type != "application/json":
                self.send_json(415, {"error": "unsupported_media_type"})
                return
            if self.headers.get("Transfer-Encoding"):
                self.send_json(411, {"error": "length_required"})
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                self.send_json(400, {"error": "invalid_content_length"})
                return
            if length < 0:
                self.send_json(400, {"error": "invalid_content_length"})
                return
            if length > MAX_BODY:
                self.send_json(413, {"error": "payload_too_large"})
                return
            if length > 0:
                self.rfile.read(length)
            auth_header = self.headers.get("Authorization", "")
            if not auth_header.lower().startswith("bearer "):
                self.send_json(401, {"error": "missing_bearer_token"})
                return
            access_token = auth_header[7:].strip()
            if len(access_token) < 20:
                self.send_json(401, {"error": "invalid_google_token"})
                return

            try:
                identity, err = verify_google_access_token(
                    access_token=access_token,
                    allowed_client_ids=allowed_client_ids,
                    tokeninfo_url=tokeninfo_url,
                    drive_about_url=drive_about_url,
                )
            except Exception as exc:
                log(f"auth/google upstream error: {type(exc).__name__}")
                self.send_json(502, {"error": "upstream_auth_error"})
                return

            if err or not identity:
                if err == "client_id_not_allowed":
                    status_code = 403
                elif err == "allowed_client_ids_not_configured":
                    status_code = 500
                else:
                    status_code = 401
                self.send_json(status_code, {"error": err or "unauthorized"})
                return

            now = int(time.time())
            claims = {
                "role": "quillore_api",
                "sub": identity["userId"],
                "iat": now,
                "exp": now + JWT_TTL_SECONDS,
            }
            if identity["email"]:
                claims["email"] = identity["email"]
            token = sign_hs256_jwt(jwt_secret, claims)
            log(f"auth/google ok user={identity['userId']}")
            self.send_json(
                200,
                {
                    "token": token,
                    "expiresIn": JWT_TTL_SECONDS,
                    "userId": identity["userId"],
                    "email": identity["email"],
                    "displayName": identity["displayName"],
                },
            )

    return Handler


def load_config(env: dict[str, str] | os._Environ[str] = os.environ) -> tuple[str, set[str], str, str, str, int]:
    jwt_secret = env.get("PGRST_JWT_SECRET", "").strip()
    if not jwt_secret:
        raise SystemExit("PGRST_JWT_SECRET is required")
    allowed_client_ids = parse_allowed_client_ids(env.get("ALLOWED_GOOGLE_CLIENT_IDS", ""))
    if not allowed_client_ids:
        raise SystemExit("ALLOWED_GOOGLE_CLIENT_IDS is required")
    tokeninfo_url = env.get("GOOGLE_TOKENINFO_URL", "https://www.googleapis.com/oauth2/v3/tokeninfo")
    drive_about_url = env.get(
        "GOOGLE_DRIVE_ABOUT_URL",
        "https://www.googleapis.com/drive/v3/about?fields=user(permissionId,emailAddress,displayName)",
    )
    host = env.get("AUTH_HOST", "0.0.0.0")
    port = int(env.get("AUTH_PORT", "3457"))
    return jwt_secret, allowed_client_ids, tokeninfo_url, drive_about_url, host, port


def main() -> None:
    jwt_secret, allowed_client_ids, tokeninfo_url, drive_about_url, host, port = load_config()

    server = ThreadingHTTPServer(
        (host, port),
        make_handler(jwt_secret, allowed_client_ids, tokeninfo_url, drive_about_url, RateLimiter(RATE_LIMIT, RATE_WINDOW)),
    )
    log(f"quillore-auth-bridge listening on {host}:{port}")
    server.serve_forever()


if __name__ == "__main__":
    main()
