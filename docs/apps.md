---
title: Build & deploy an app
description: Scaffold, develop, deploy, manage permissions, configure outbound network policies, and embed custom Draftet Apps.
---

A Draftet App bundles TypeScript table schemas, sandboxed V8 server functions (`query`, `mutation`, `action`), and zero-network React or HTML screens. Apps run as full pages, embedded blocks inside notes (`/app`), or interactive cards inside channel messages (up to 4 cards per message).

Not sure whether you need a full app or a single-table HTML view? See [HTML blocks vs. HTML views vs. Apps](/docs/choosing-html-or-apps/).

## 1. Set up the CLI

Requires Node.js 22+. `@draftet/app` is not published on npm yet, so run the CLI from a local clone:

```bash
git clone https://github.com/draftet/draftet.git
cd draftet
npm ci
alias draftet="node $PWD/packages/app-cli/bin/draftet.mjs"
```

Add the alias to your shell profile to persist it across terminals.

## 2. Authenticate and scaffold

```bash
draftet login --url https://notes.example.com
draftet create "Roast batch log" --dir ./roast-batch-log
cd roast-batch-log
npm install
```

Generated project layout:

```text
schema.ts     Owned tables and external workspace table bindings
functions/    TypeScript queries, mutations, and actions
ui/           Zero-network React or HTML entrypoints (ui/main.tsx, etc.)
.env.local    Target app ID and deploy key (keep out of Git)
```

Active CLI tokens can be revoked anytime under **Settings → Security & sessions**.

## 3. Develop, check, and deploy

| Command | Purpose |
| --- | --- |
| `draftet dev` | Watch files, typecheck, and redeploy on every save |
| `draftet deploy` | Run a single production deployment |
| `draftet preview` | Preview UI screens locally in light and dark mode |
| `draftet check` | Validate schema, types, and bundles without deploying |
| `draftet call <fn> [json]` | Invoke a deployed function directly from the terminal |

If a schema change would drop columns or destroy data, Draftet rejects the deploy unless you pass `--allow-destructive`.

## 4. Manage deployments, permissions, and network access

Users with **Manage apps** (granted via [Workspace-wide role grants](/docs/permissions-and-sso/#workspace-wide-grants-vs-space-roles)) manage an app from its page tabs:

- **Tables:** inspect owned tables and grant the app access to existing workspace tables (external tables are schema-read-only from the app).
- **Deployments:** view deployment history, click **Rollback** to restore any earlier version immediately, and configure **Auto-prune** (keep latest 5, 10, 20, or 50 deployments).
- **Settings → Network & images:**
  - **Screens never have network access.** Bundle scripts and fonts locally; optionally toggle external image loading if your UI renders remote image URLs.
  - **Server actions (`fetch()`) default to `Off`.** Switch to **Allowlist** (one origin per line, supporting wildcard subdomains like `https://*.example.com`) or **Unrestricted** (public addresses only; private/loopback IPs are always blocked).
- **Settings → API keys:** create **Deploy keys** (`dk_deploy_...`) for CI and **Server keys** (`dk_server_...`) for calling app functions from external servers over the [External App API](/docs/api/app-api/).
- **Settings → OAuth clients:** register external websites so users can sign in with Draftet and call `public` functions via OAuth 2.1.

## Next

- [Schema and server functions](/docs/apps/functions-and-schema/)
- [UI, theming, offline mutations, and `window.table`](/docs/apps/ui-and-theming/)
- [External App API](/docs/api/app-api/)
