---
title: External App API
description: Call your Draftet App's queries, mutations, and actions from external backends, scripts, and web apps.
---

Every [Draftet App](/docs/apps/) exposes an HTTP API for its deployed server functions. This is the primary way to read and write Draftet table data from external backends, cron jobs, CI pipelines, or separate web applications.

Because all access passes through functions you define in `functions/`, you control the exact inputs, queries, validation rules, and table permissions exposed outside your workspace.

## Endpoints

All requests use `POST` with `Content-Type: application/json` and an `Authorization: Bearer <token>` header.

| Endpoint | Calls | Visibility allowed |
| --- | --- | --- |
| `POST /api/app/v1/:app_id/query` | Read-only queries | `publicQuery` (OAuth); all query types (Server key) |
| `POST /api/app/v1/:app_id/mutation` | Database writes | `publicMutation` (OAuth); all mutation types (Server key) |
| `POST /api/app/v1/:app_id/action` | Outbound HTTP actions | `publicAction` (OAuth); all action types (Server key) |

See [Pick the right kind](/docs/apps/functions-and-schema/#pick-the-right-kind) for how `public`, `app`, and `internal` function visibility works.

## Authentication

### 1. Server key (backend services and scripts)

Create a **Server key** on the app's page under **Settings → API keys** (see [Build & deploy an app](/docs/apps/#4-manage-deployments-permissions-and-network-access)). Server keys start with `dk_server_`.

- Can call `public`, `app`, and `internal` functions on that app.
- `ctx.auth` is `null` inside the function handler because there is no end user.
- Keep server keys strictly on trusted backend servers. Never embed them in browser code or mobile apps.

### 2. App OAuth 2.1 (external user-facing websites)

Register an OAuth client on the app's page under **Settings → OAuth clients**. Users sign in with their Draftet account using Authorization Code flow with PKCE (`S256`).

- Can call `public` functions only (`publicQuery`, `publicMutation`, `publicAction`).
- `ctx.auth` contains the consenting user's identity (`id`, `name`, `email`, groups, and app permissions).
- OAuth endpoints:
  - Client metadata: `GET /api/app/oauth/clients/:client_id`
  - Token exchange and refresh: `POST /api/app/oauth/token`
  - Token revocation: `POST /api/app/oauth/revoke`

### 3. CLI login token

Tokens issued by `draftet login` (`dk_cli_...`) also work on these endpoints and are used by `draftet call`.

## Request and response format

Send the function name (`module:exportName`) and optional `args` object. For mutations, you can include an optional `requestId` string to make retries idempotent.

```bash
curl -X POST "https://notes.example.com/api/app/v1/<app_id>/query" \
  -H "Authorization: Bearer dk_server_..." \
  -H "Content-Type: application/json" \
  -d '{
    "name": "tasks:list",
    "args": { "status": "In progress" }
  }'
```

Mutation example with `requestId`:

```bash
curl -X POST "https://notes.example.com/api/app/v1/<app_id>/mutation" \
  -H "Authorization: Bearer dk_server_..." \
  -H "Content-Type: application/json" \
  -d '{
    "name": "tasks:create",
    "args": { "title": "Review Q2 budget" },
    "requestId": "req-2026-001"
  }'
```

Success response (`200 OK`):

```json
{
  "status": "ok",
  "result": { "id": "..." }
}
```

Error responses:

| Status | Meaning |
| --- | --- |
| `401 Unauthorized` | Missing, expired, or invalid token, or server key belongs to a different app |
| `403 Forbidden` | Caller does not have permission for this function's visibility or app access |
| `422 Unprocessable Entity` | Argument validation failed or the function threw an error (`{ "status": "error", "error": "..." }`) |
| `429 Too Many Requests` | Rate limit exceeded |

## TypeScript and JavaScript SDK

`@draftet/app/client` provides typed clients and PKCE OAuth helpers for calling the External App API.

### Server-side client

```ts
import { createServerClient } from "@draftet/app/client";

const client = createServerClient({
  url: "https://notes.example.com",
  appId: process.env.DRAFTET_APP_ID!,
  key: process.env.DRAFTET_SERVER_KEY!,
});

const openTasks = await client.query("tasks:list", { status: "In progress" });
await client.mutation("tasks:create", { title: "Ship release" }, { requestId: "job-42" });
```

### Browser or user-delegated OAuth client

```ts
import {
  createClient,
  createPkceChallenge,
  buildAppAuthorizeUrl,
  exchangeAppCode,
  refreshAppToken,
} from "@draftet/app/client";

const client = createClient({
  url: "https://notes.example.com",
  appId: "<app_id>",
  accessToken: () => getLatestAccessToken(),
});

const items = await client.query("tasks:list", {});
```

## Deploy API

CI pipelines can deploy apps using a **Deploy key** (`dk_deploy_...`) on `/api/app/v1/:app_id/schema`, `/deploy`, and `/deployments`. In practice, run [`draftet deploy`](/docs/apps/#3-develop-check-and-deploy) rather than calling the deploy endpoints manually.
