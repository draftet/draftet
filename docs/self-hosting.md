---
title: Self-hosting
description: Deploy Draftet with Docker Compose, configure Caddy or nginx with WebSockets, run backups and restores, and enable optional storage, search, and push services.
---

Draftet runs as a Docker Compose stack: the Elixir/Phoenix app (`app`), PostgreSQL (`postgres`), and the isolated Rust/V8 function runner (`function-runner`).

Requirements: Git, Docker with the Compose plugin, and a domain with TLS for any non-localhost deployment.

## Install

1. Clone the repository and copy `.env.example`:

   ```bash
   git clone https://github.com/draftet/draftet.git
   cd draftet
   cp .env.example .env
   ```

2. Generate the two required secrets and set `SECRET_KEY_BASE` and `FUNCTION_RUNNER_TOKEN` in `.env`:

   ```bash
   openssl rand -base64 48   # SECRET_KEY_BASE
   openssl rand -hex 32      # FUNCTION_RUNNER_TOKEN
   ```

3. Set `PUBLIC_URL` in `.env` to the exact URL users open (for example `https://notes.example.com`, or `http://localhost:4000` for local evaluation). When `PUBLIC_URL` uses `https://`, Draftet enforces HTTPS redirects and `Secure` cookies automatically.

4. Start the stack:

   ```bash
   docker compose up -d
   ```

Open `PUBLIC_URL` and register to create your first workspace.

:::caution
Register immediately on public servers. With the default `WORKSPACE_REGISTRATION=first_only`, the first user to register creates the workspace and closes web registration.
:::

## Reverse proxy and HTTPS

Draftet listens on port `4000` (configurable via `APP_PORT`). Put a TLS reverse proxy in front of it and forward WebSocket upgrades so live editing and realtime sync work.

Do not serve Draftet on plain `http://` on a non-localhost host: browsers disable OPFS local SQLite storage and Web Push outside secure contexts (causing the sidebar to show **Offline storage off**).

### Caddy

Caddy handles TLS and WebSocket upgrades automatically:

```text
notes.example.com {
    reverse_proxy 127.0.0.1:4000
}
```

### nginx

```nginx
server {
    listen 443 ssl http2;
    server_name notes.example.com;

    # Allow uploads up to FILE_MAX_UPLOAD_BYTES (default 100 MB)
    client_max_body_size 110M;

    location / {
        proxy_pass http://127.0.0.1:4000;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s;
    }
}
```

## Workspace registration modes

Control who can create new workspaces via `WORKSPACE_REGISTRATION` in `.env`:

| Value | Behavior |
| --- | --- |
| `first_only` | Default. Open until the first workspace is created, then closed. |
| `open` | Multi-tenant mode. Anyone can register new workspaces. |
| `closed` | Web registration disabled completely. |

You can always create a workspace from the server CLI regardless of mode:

```bash
docker compose exec app /app/bin/backend rpc 'Backend.Release.create_workspace(%{workspace_name: "Acme", workspace_slug: "acme", name: "Alice", email: "alice@example.com", password: "change-me-now-1234"})'
```

## Optional services

### S3-compatible file storage

Uploaded files and app bundles default to local disk in the `app_storage` Docker volume (default max upload `FILE_MAX_UPLOAD_BYTES=104857600`, 100 MB). To store blobs in AWS S3, Cloudflare R2, or MinIO, set `FILE_STORAGE_BACKEND=s3` along with `S3_BUCKET`, `S3_REGION`, `S3_ENDPOINT`, `S3_ACCESS_KEY_ID`, and `S3_SECRET_ACCESS_KEY` in `.env`.

### Meilisearch

Full-text search uses PostgreSQL by default. To switch to Meilisearch, set `SEARCH_BACKEND=meilisearch` and `MEILISEARCH_API_KEY` in `.env`, then start the search profile:

```bash
docker compose --profile search up -d
```

### Push notifications

- **Browser Web Push:** works automatically over HTTPS using auto-generated VAPID keys (supply `WEB_PUSH_VAPID_*` in `.env` only if you want custom keys).
- **Mobile wakeup relay:** set `PUSH_RELAY_URL` and `PUSH_RELAY_AUTH_TOKEN`, or run your own relay with APNs/FCM credentials in `.env` using:

```bash
docker compose --profile push-relay up -d
```

## Backups and restore

Back up all three pieces off-server:

```bash
# 1. PostgreSQL database (adjust POSTGRES_USER / POSTGRES_DB if changed)
docker compose exec -T postgres pg_dump -U postgres -Fc draftet_prod > draftet.dump

# 2. Uploaded files and app bundles (skip if using S3)
docker compose exec -T app tar -C /data/storage -cf - . > draftet-files.tar

# 3. Configuration and secrets
cp .env draftet-env.backup
```

To restore onto a fresh instance, restore `.env`, start Postgres, restore the dump, extract storage, and start the full stack:

```bash
docker compose up -d postgres
docker compose exec -T postgres pg_restore -U postgres -d draftet_prod --clean --if-exists < draftet.dump
docker compose run --rm -T app tar -C /data/storage -xf - < draftet-files.tar
docker compose up -d
```

## Upgrading

Always back up first, then pull and rebuild:

```bash
git pull
docker compose up -d --build
```

Database migrations run automatically on startup unless `AUTO_MIGRATE=false`.

## Logs and environment reference

- Application logs write to stdout (`docker compose logs -f app`).
- [`.env.example`](https://github.com/draftet/draftet/blob/main/.env.example) documents every environment variable, including optional JSON logs (`LOG_FORMAT=json`), Prometheus metrics (`METRICS_TOKEN`), and OpenTelemetry traces (`OTEL_EXPORTER_OTLP_ENDPOINT`).
- See [Troubleshooting](/docs/troubleshooting/) for HTTPS, offline storage, push, and SSO diagnostics.
