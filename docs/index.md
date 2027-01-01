---
title: Draftet documentation
description: Architecture, self-hosting, permissions, offline sync, tables, custom apps, AI agents, and APIs.
---

Draftet is an open-source, offline-first workspace combining pages, structured tables, custom TypeScript apps, AI agents, and team channels.

These docs skip obvious UI walkthroughs and focus on what you actually need to deploy, configure, automate, and build on Draftet.

## How Draftet is structured

- **Spaces** are the top-level permission boundaries. Every page, table, channel, app, and agent lives inside either a member's **Private** space or a shared space, inheriting permissions unless restricted.
- **Local-first sync:** the web client caches workspace data in local SQLite (OPFS) and merges concurrent text edits via CRDTs, falling back to reviewable branches or cell conflict markers when manual resolution is required.
- **Programmable workspace:** extend tables with sandboxed [custom HTML views](/docs/tables-and-views/#custom-html-views), build full [Draftet Apps](/docs/apps/) with TypeScript schemas and V8 server functions, or connect external tools via [MCP and HTTP APIs](/docs/api/).

## Jump to a guide

| What you need | Guide |
| --- | --- |
| Deploy Draftet with Docker, HTTPS, S3, or Meilisearch | [Self-hosting](/docs/self-hosting/) |
| Understand roles, space inheritance, OIDC SSO, and SCIM | [Permissions, SSO & SCIM](/docs/permissions-and-sso/) |
| Understand offline caching, sync conflicts, and page branches | [Offline, sync & branches](/docs/offline-and-branches/) |
| Set up relations, rollups, indexes, Tasks, and custom HTML views | [Tables, indexes & HTML views](/docs/tables-and-views/) |
| Decide between an HTML block, an HTML view, or a Draftet App | [HTML blocks vs. HTML views vs. Apps](/docs/choosing-html-or-apps/) |
| Build and deploy a TypeScript app with the `draftet` CLI | [Build & deploy an app](/docs/apps/) |
| Connect Claude Code, Cursor, local ACP agents, or table triggers | [AI agents, MCP & triggers](/docs/agents/) |
| Integrate external backends, scripts, agents, or IdPs | [APIs overview](/docs/api/) |
| Diagnose sync errors, `Offline storage off`, SSO, or push issues | [Troubleshooting](/docs/troubleshooting/) |

:::note
Draftet is in beta, so schemas and APIs may still change between releases. Back up PostgreSQL, uploaded files, and `.env` before upgrading a self-hosted instance.
:::
