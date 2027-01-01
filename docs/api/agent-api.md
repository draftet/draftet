---
title: Agent & MCP API
description: Reference for Draftet's MCP server, OAuth 2.1 discovery, agent sessions HTTP API, and realtime agent socket.
---

External AI tools and custom agent runners talk to Draftet through the Agent & MCP API. The [local ACP runner](/docs/agents/#connect-with-the-acp-agent-runner) is built on top of these exact endpoints.

## Authentication (OAuth 2.1)

Agent connections use OAuth 2.1 with PKCE and dynamic client registration. Standard MCP clients discover these endpoints automatically.

| Endpoint | Purpose |
| --- | --- |
| `GET /.well-known/oauth-authorization-server` | OAuth 2.1 server metadata |
| `GET /.well-known/oauth-protected-resource` | Protected resource metadata |
| `POST /api/oauth/register` | Dynamic client registration |
| `POST /api/oauth/token` | Authorization code exchange and refresh |
| `POST /api/oauth/revoke` | Revoke an access or refresh token |

Pass the resulting access token as `Authorization: Bearer <token>` on all `/api/agent/v1/*` requests.

Permissions follow the agent's configured [access mode](/docs/agents/#agent-access-modes). When acting inside a session, the agent is also capped by the permissions of the person who sent the current turn.

## MCP server

Draftet implements MCP over Streamable HTTP (JSON-RPC 2.0 responses, no server-sent event stream).

- **Endpoint:** `POST /api/agent/v1/mcp`
- **Methods:** `initialize`, `ping`, `tools/list`, `tools/call`
- **Session scoping header (optional):** `Draftet-Session-Id: <session_id>` binds tool calls to an active in-app session, records edits against that session, and enables session-only tools such as `show_html` and `request_page`.
- `GET` and `DELETE` on `/api/agent/v1/mcp` return `405 Method Not Allowed`.
- Rate-limited requests return `429 Too Many Requests` with a `Retry-After` header and JSON-RPC error code `-32029`.

### MCP tools

| Area | Tools |
| --- | --- |
| **Workspace & pages** | `list_workspace`, `search_pages`, `read_page`, `create_page`, `add_blocks`, `update_block`, `delete_block` |
| **Reviewable suggestions** | `suggest_page_changes` (creates a suggestion branch so humans review diffs before merging) |
| **Tables & views** | `get_table`, `create_table`, `create_table_view`, `update_table_view`, `query_table`, `create_table_row`, `update_table_row`, `delete_table_row` |
| **Custom apps** | `list_app_functions`, `call_app_function` |
| **In-session only** | `show_html` (render a sandboxed HTML card in the chat), `request_page` (ask the user to share a page with the session) |

On `initialize`, the server returns the agent's access mode and custom instructions in `result.instructions`.

## Agent sessions HTTP API

Programs that power in-app agent chats (such as [`@draftet/agent-runner`](/docs/agents/#connect-with-the-acp-agent-runner)) manage sessions and stream progress with these endpoints:

| Endpoint | Purpose |
| --- | --- |
| `GET /api/agent/v1/me` | Returns the authenticated agent record and its workspace |
| `GET /api/agent/v1/sessions` | Lists active sessions for this agent, including queued user messages |
| `POST /api/agent/v1/sessions` | Starts a new agent-initiated session |
| `GET /api/agent/v1/sessions/:id` | Returns session metadata and ordered activity timeline |
| `PATCH /api/agent/v1/sessions/:id` | Updates session state (`running`, `waiting`, `idle`, `failed`), title, or agent metadata |
| `PUT /api/agent/v1/sessions/:session_id/activities/:id` | Creates or updates an activity (`assistant_message`, `thought`, `tool_call`, `plan`, `approval`, `error`) |
| `POST /api/agent/v1/sessions/:session_id/activities/:id/stream` | Streams incremental text deltas to an in-progress activity |
| `POST /api/agent/v1/events/ack` | Acknowledges processed event sequence numbers (`{ "sequence": 42 }`) |

## Realtime agent socket

To receive incoming user messages, approval answers, stop signals, and [table trigger](/docs/agents/#automated-table-triggers) runs without polling, connect to the Phoenix WebSocket:

- **URL:** `wss://<your-host>/agent-socket` with query param `token=<access_token>`
- **Channel:** join `"agent"` with `{ after: <last_sequence> }` to replay any unacknowledged events in order
- **Incoming events:**
  - `"event"` delivers ordered session events containing `sequence`, `type`, and `sessionId`. After handling an event, push `"ack"` with `{ sequence }` (or call `POST /api/agent/v1/events/ack`).
  - `"replaced"` signals that another runner connected for the same agent and took over delivery.
- **Token refresh:** push `"token"` with `{ token: "<new_access_token>" }` on the open channel before the current token expires to keep the connection alive without reconnecting.

For a working reference implementation, see `apps/agent-runner/src/draftet.mjs` in the repository or read [AI agents, MCP & triggers](/docs/agents/).
