---
title: AI agents, MCP & triggers
description: Agent access modes, suggestion branches, connecting Claude Code or Cursor over MCP, running the local ACP runner, and automated table triggers.
---

Draftet does not bundle its own LLM. You create an agent identity inside your workspace and connect your own AI tool or local runner to it:

- **External AI tools (Claude Code, Cursor, Codex):** connect over Draftet's built-in [MCP server](#connect-with-mcp).
- **In-app chat panel and automated table triggers:** connect a local Agent Client Protocol (ACP) agent with the [ACP agent runner](#connect-with-the-acp-agent-runner) or build directly on the [Agent & MCP API](/docs/api/agent-api/).

## Agent access modes

Create an agent via **+ → Agent**, give it instructions (sent to the agent on every connection), and choose its access mode:

| Mode | Scope |
| --- | --- |
| **Personal (read-only)** | Read anything its owner can see. No edits. |
| **Personal (read & suggest only)** | Read anything its owner can see; propose edits only via suggestion branches. |
| **Personal (read & edit)** | Read and edit anything its owner can edit. |
| **Shared team agent** | Access only spaces, pages, tables, and groups explicitly shared with it. |

Personal modes require the agent to live in your **Private** space; agents in shared spaces are always team agents. Inside any session, an agent is additionally capped by the permissions of the person prompting the turn. All agent edits appear under the agent's name in page history.

## Suggestion branches vs. direct edits

Press `Ctrl+J` (`⌘J` on macOS) on any page to open the agent panel (or select **Ask agent** from a block's `⋮⋮` menu). When starting a session on a page, pick:

- **Suggest changes:** writes edits onto a [page branch](/docs/offline-and-branches/#page-branches-and-3-way-merges) so you inspect word-level diffs and click **Merge** or **Discard**.
- **Edit directly:** writes straight to the live page.

While an agent is running, you can send **Steer** (interrupts current step), **Queue** (runs after current turn), or **Stop**. Sessions can be shared with teammates read-only, interactively, or with **Can interact, you approve**.

## Connect with MCP

Draftet serves Streamable HTTP MCP with OAuth 2.1 automatic discovery at `<your-draftet-url>/api/agent/v1/mcp`.

Example with Claude Code:

```bash
claude mcp add --transport http draftet https://notes.example.com/api/agent/v1/mcp
```

Your browser opens to sign in, select the agent, and approve access. Once connected, your client has access to Draftet's [20 MCP tools](/docs/api/agent-api/#mcp-tools) (pages, suggestion branches, tables/views, and custom app functions). Revoke access anytime under the agent's **Connections** tab.

## Connect with the ACP agent runner

To power in-app agent chats and table triggers from a local ACP-compatible agent, use `@draftet/agent-runner`. It bridges the local agent to Draftet's [Agent sessions HTTP API](/docs/api/agent-api/#agent-sessions-http-api), [realtime agent socket](/docs/api/agent-api/#realtime-agent-socket), and MCP server.

Requires Node.js 22+ (not yet on npm, run from a clone):

```bash
git clone https://github.com/draftet/draftet.git
cd draftet
npm ci

# Authenticate once (opens browser for OAuth consent)
node apps/agent-runner/bin/draftet-agent-runner.mjs connect https://notes.example.com -- <ACP command>

# Keep running to serve in-app sessions and triggers
node apps/agent-runner/bin/draftet-agent-runner.mjs start
```

| Flag | Purpose |
| --- | --- |
| `--cwd <dir>` | Working directory for sessions (defaults to a fresh empty folder per session) |
| `--mode <mode>` | ACP permission mode passed to the agent (for example `default` or `acceptEdits`) |
| `--profile <name>` | Isolates saved OAuth tokens and event cursors so you can run multiple agents on one machine |

If the runner stops, new user messages stay queued and replay in order over `/agent-socket` when it reconnects. You can also implement a custom runner directly against the [Agent & MCP API](/docs/api/agent-api/).

## Automated table triggers

A shared team agent with a connected runner can launch a session automatically when a [table](/docs/tables-and-views/) changes:

1. Share the target table with the agent (triggered runs have no human prompter and execute strictly with the agent's own shared permissions).
2. Open the agent's **Triggers** tab, pick the table, and choose **Row created** or **Row updated** (optionally matching a specific column and value).
3. Write the prompt template using placeholders: `{{table}}`, `{{row_id}}`, `{{row_title}}`, `{{field}}`, and `{{value}}`.

Leave **Ignore changes made by agents** enabled to avoid feedback loops. Even if disabled, Draftet caps chained trigger depth at 3 rounds.
