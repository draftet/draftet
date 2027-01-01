---
title: APIs overview
description: Choose the right Draftet API for external backends, scripts, AI agents, and identity provisioning.
---

Draftet exposes focused HTTP and WebSocket APIs rather than an untyped raw block CRUD endpoint. All external reads and writes go through typed App functions, scoped MCP tools, or SCIM 2.0 so permissions, schema validation, and audit history stay enforced.

| Goal | API | Auth |
| --- | --- | --- |
| Read or write workspace tables from an external backend, script, or web app | [External App API](/docs/api/app-api/) | Server key (`dk_server_...`) or App OAuth 2.1 |
| Connect AI coding tools via MCP or build a custom agent runner | [Agent & MCP API](/docs/api/agent-api/) | Agent OAuth 2.1 |
| Provision and deactivate workspace users and groups from an IdP | [SCIM 2.0 API](/docs/api/scim/) | Workspace SCIM bearer token |

For code running **inside** Draftet's browser sandbox rather than calling from outside, use [`window.table`](/docs/apps/ui-and-theming/#windowtable-for-html-table-views) (HTML table views) or [`@draftet/app/react` / `window.app`](/docs/apps/ui-and-theming/) (Draftet Apps). See [HTML blocks vs. HTML views vs. Apps](/docs/choosing-html-or-apps/).
