# Quillore SyncServer (PostgreSQL + PostgREST)

Self-hosted metadata sync backend for Quillore (macOS / iOS / Windows). Large binary blobs (PDFs, figure crops) remain on S3 / Cloudflare R2 / Google Drive addressed by SHA-256.

## Architecture

```
Clients (HTTPS + Bearer JWT)
  -> Cloudflare Proxy (quillore-sync.nullskymc.site)
  -> OpenResty web-gateway (port 80, allows ONLY /rpc/sync_{status,pull,push})
  -> PostgREST v12.2.3 (127.0.0.1:3456)
  -> PostgreSQL 16 Alpine (internal Docker network only, no exposed port)
```

## Server Setup (`/opt/quillore-sync`)

1. Copy `docker-compose.yml`, `init/00_roles.sh`, `init/01_schema.sql`, and `backup.sh` to `/opt/quillore-sync/`.
2. Create `/opt/quillore-sync/.env` (`chmod 600`):
   ```sh
   POSTGRES_PASSWORD=<32-byte-random-hex>
   PGRST_JWT_SECRET=<32-byte-random-hex>
   ALLOWED_GOOGLE_CLIENT_IDS=<comma-separated-google-oauth-client-ids>
   ```
3. Ensure `init/00_roles.sh` and `backup.sh` are executable (`chmod +x`).
4. Start the stack:
   ```sh
   docker compose up -d
   ```
5. Install `nginx/quillore.conf` into `/opt/web-proxy/conf.d/quillore-sync.conf`, then validate and reload OpenResty:
   ```sh
   docker exec web-gateway nginx -t && docker exec web-gateway nginx -s reload
   ```
6. Install daily backup cron (`0 4 * * * /opt/quillore-sync/backup.sh`).

## Client JWT

Sign an HS256 JWT with `PGRST_JWT_SECRET` and payload:

```json
{"role": "quillore_api", "sub": "quillore-owner", "iat": 1700000000}
```

## RPC Endpoints

All requests require `Authorization: Bearer <jwt>` and `Content-Type: application/json`.

- `POST /rpc/sync_status` — returns `{ schemaVersion, latestSeq, serverTimeMs }`
- `POST /rpc/sync_pull` — body `{ "p_since_seq": 0, "p_limit": 500 }`
- `POST /rpc/sync_push` — body `{ "p_device_id": "mac-mini", "p_mutations": [...] }`
