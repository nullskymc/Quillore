# Quillore SyncServer (PostgreSQL + PostgREST + Google Auth Bridge)

Self-hosted metadata sync backend for Quillore (macOS / iOS / Windows). Large binary blobs (PDFs, figure crops) remain on S3 / Cloudflare R2 / Google Drive addressed by SHA-256.

## Architecture

```
Clients (HTTPS)
  -> Cloudflare Proxy (quillore-sync.nullskymc.site)
  -> OpenResty web-gateway (port 80)
       |- POST /auth/google                -> Google Auth Bridge (127.0.0.1:3457)
       |- POST /rpc/sync_{status,pull,push}-> PostgREST v12.2.3  (127.0.0.1:3456)
  -> PostgreSQL 16 Alpine (internal Docker network only, no exposed port)
```

## Google Authentication Service (`auth`)

Desktop clients (macOS and Windows) authenticate with SyncServer by exchanging their Google Drive OAuth access token (`drive.file` scope) at `POST /auth/google` for a short-lived HS256 PostgREST JWT scoped to `sub: "google:<permissionId>"`.

- `auth/auth_bridge.py` verifies every token against Google's `tokeninfo` and Drive `about` endpoints and enforces an allowlist of permitted Google OAuth client IDs (`ALLOWED_GOOGLE_CLIENT_IDS`).
- The service fails closed at startup if `PGRST_JWT_SECRET` or `ALLOWED_GOOGLE_CLIENT_IDS` is missing or empty.
- Requests to `POST /auth/google` require `Authorization: Bearer <google-access-token>` and `Content-Type: application/json`, and are bounded to 8 KiB.
- Tokens issued to non-allowlisted OAuth clients are rejected with HTTP `403` (`{"error":"client_id_not_allowed"}`).
- A local health endpoint is exposed at `GET http://127.0.0.1:3457/health` (returning `200 {"ok":true}`) and monitored by the `auth` container's Docker healthcheck.

## Server Setup (`/opt/quillore-sync`)

1. Copy `docker-compose.yml`, `.env.example`, `auth/auth_bridge.py`, `init/00_roles.sh`, `init/01_schema.sql`, and `backup.sh` to `/opt/quillore-sync/` (preserving the `auth/` and `init/` subdirectories).
2. Create `/opt/quillore-sync/.env` from `.env.example` and lock down permissions (`chmod 600`):
   ```sh
   cp /opt/quillore-sync/.env.example /opt/quillore-sync/.env
   chmod 600 /opt/quillore-sync/.env
   ```
   Fill in the required secrets and optional client allowlist override:
   ```sh
   # Required: PostgreSQL password for quillore_admin and quillore_authenticator
   POSTGRES_PASSWORD=<32-byte-random-hex>

   # Required: HS256 JWT secret shared between PostgREST and the auth bridge
   PGRST_JWT_SECRET=<32-byte-random-hex>

   # Optional override (defaults in docker-compose.yml to Quillore's built-in desktop client ID):
   ALLOWED_GOOGLE_CLIENT_IDS=337142059975-ci82cnocq9vj7b4knk4lebjnv4368l9v.apps.googleusercontent.com
   ```
   - **Upgrading an existing deployment:** If your `.env` omits `ALLOWED_GOOGLE_CLIENT_IDS`, `docker-compose.yml` automatically defaults it to Quillore's built-in desktop OAuth client ID (`337142059975-ci82cnocq9vj7b4knk4lebjnv4368l9v.apps.googleusercontent.com`) so existing devices continue syncing without interruption while third-party OAuth clients are blocked.
   - **Custom Google OAuth clients:** If any macOS or Windows device uses custom Google OAuth credentials, set `ALLOWED_GOOGLE_CLIENT_IDS` to a comma-separated list including your custom client ID(s). Keep the built-in client ID in the list if other devices use Quillore's built-in Google sign-in:
     ```sh
     ALLOWED_GOOGLE_CLIENT_IDS=337142059975-ci82cnocq9vj7b4knk4lebjnv4368l9v.apps.googleusercontent.com,your-custom-client.apps.googleusercontent.com
     ```
3. Ensure `init/00_roles.sh` and `backup.sh` are executable (`chmod +x`).
4. Start the stack and confirm both `quillore-postgres` and `quillore-auth` report healthy:
   ```sh
   docker compose up -d
   docker compose ps
   ```
5. Install `nginx/quillore.conf` into `/opt/web-proxy/conf.d/quillore-sync.conf`, then validate and reload OpenResty:
   ```sh
   docker exec web-gateway nginx -t && docker exec web-gateway nginx -s reload
   ```
6. Install daily backup cron (`0 4 * * * /opt/quillore-sync/backup.sh`).

## Client JWT (Static Token / iOS)

For devices that use a static sync token (such as iOS or custom-OAuth setups without a self-hosted allowlist), sign an HS256 JWT with `PGRST_JWT_SECRET` and payload:

```json
{"role": "quillore_api", "sub": "quillore-owner", "iat": 1700000000}
```

## Endpoints

### Auth Bridge (`127.0.0.1:3457`)

- `POST /auth/google` — requires `Authorization: Bearer <google-access-token>` and `Content-Type: application/json`; returns `{ token, expiresIn, userId, email, displayName }`
- `GET /health` — local health check (not proxied publicly); returns `{ "ok": true }`

### PostgREST RPC (`127.0.0.1:3456`)

All RPC requests require `Authorization: Bearer <jwt>` and `Content-Type: application/json`.

- `POST /rpc/sync_status` — returns `{ schemaVersion, latestSeq, serverTimeMs }`
- `POST /rpc/sync_pull` — body `{ "p_since_seq": 0, "p_limit": 500 }`
- `POST /rpc/sync_push` — body `{ "p_device_id": "mac-mini", "p_mutations": [...] }`
