# Draftet

Self-hostable, offline-first workspace for pages, structured tables, team chat, custom apps, and AI agents.

> **Status: Beta** — Draftet is under active development. Features, APIs, and database schemas may change between releases; back up your data before upgrading.

## Features

- **Pages & rich editing** — Block-based documents with CRDT text collaboration, page history, branches/suggestions, and offline mode.
- **Tables & tasks** — Structured tables with grid, board, list, calendar, gallery, timeline, and custom HTML views, relations, rollups, and task views.
- **Messaging & notifications** — Channels, threads, reactions, mentions, file attachments, inbox, and Web/mobile push notifications.
- **Apps platform** — Build custom workspace apps with TypeScript schemas, sandboxed V8 server functions (`function-runner`), and zero-network React/HTML UIs using `@draftet/app`.
- **Agents & MCP** — Built-in MCP server, OAuth 2.1, automated table triggers, and a local ACP runner (`@draftet/agent-runner`).
- **Enterprise-ready auth** — Fine-grained spaces/roles/groups, OIDC SSO, and SCIM 2.0 provisioning.

## Quick Start (Docker)

```bash
cp .env.example .env
# Set SECRET_KEY_BASE (`openssl rand -base64 48`) and FUNCTION_RUNNER_TOKEN (`openssl rand -hex 32`) in .env
docker compose up -d
```

Open `http://localhost:4000` to create your first workspace.

Optional Compose profiles:

```bash
docker compose --profile search up -d      # Meilisearch full-text search (set SEARCH_BACKEND=meilisearch)
docker compose --profile push-relay up -d  # Mobile wakeup push relay
```

## Monitoring

The server logs to stdout (`docker compose logs app`). Unexpected errors show people a request ID; search the logs for it. Metrics and traces are off until configured in `.env`:

- `LOG_FORMAT=json` writes logs as JSON.
- `METRICS_TOKEN` turns on Prometheus metrics at `/internal/metrics`, with the token as bearer token. They include how much Draftet is used: totals of active people, workspaces and features, never who, and 0 for groups under 5. With several servers, take the highest `draftet_product_*` value, not the sum.
- `OTEL_EXPORTER_OTLP_ENDPOINT` sends traces to an OpenTelemetry collector (OTLP over HTTP).

None of them include page, table or message content, or what an app's own code throws, except that the log of an unexpected crash has its error message, which may quote a value. Nothing is sent to Draftet's developers.

## Repository Structure

| Path | Description |
| --- | --- |
| `backend/` | Elixir/Phoenix API, realtime sync, permissions, search, and Rust CRDT NIF |
| `function-runner/` | Standalone Rust/V8 daemon executing Draftet App functions |
| `apps/web/` | React/TypeScript web client with local SQLite (OPFS) offline store |
| `apps/mobile/` | Capacitor iOS & Android app ([README](apps/mobile/README.md)) |
| `apps/agent-runner/` | Local ACP runner (`@draftet/agent-runner`) for in-app agent sessions |
| `apps/push-relay/` | Zero-knowledge APNs/FCM wakeup push relay (`@draftet/push-relay`, [README](apps/push-relay/README.md)) |
| `packages/app-cli/` | `@draftet/app` CLI and SDK for building Draftet Apps (`MIT`) |
| `packages/db-js/` | Local store, sync engine, and SQLite schema |
| `packages/protocol-js/` | Shared operation and transaction protocol types |
| `packages/text-crdt-js/` | Loro-based rich-text CRDT bindings |

## Contributing

Contributions are welcome. Contributors must agree to the [Contributor License Agreement](CLA.md) before pull requests can be merged.

## License

- **Core repository** (`backend/`, `function-runner/`, `apps/`, and internal packages): [GNU AGPL-3.0](LICENSE)
- **App CLI & SDK** (`packages/app-cli/`): [MIT](packages/app-cli/LICENSE)

