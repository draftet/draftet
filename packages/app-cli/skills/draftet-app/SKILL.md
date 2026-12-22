---
name: draftet-app
description: Build, preview, test, and deploy Draftet Apps (tables, V8 server functions, and zero-network React/HTML UIs) as well as custom HTML table views and page widgets.
---

# Building Draftet Apps & Custom UIs

A **Draftet App** combines Convex-style schema & V8 server functions with zero-network UI bundles that run full-screen on an App page or inline on any workspace page (`app_embed`).

## Reference docs bundled in this package
- `docs/functions-and-schema.md` — `defineSchema`, `defineTable`, `externalTable`, `f.*` fields, `v.*` validators, visibility helpers, `ctx.db`, and indexes.
- `docs/ui-and-theming.md` — `@draftet/app/react` hooks, `window.app` / `window.table` bridges, CSS design tokens, and built-in semantic primitives.

## Hard limits & guardrails (easy to miss)
- **Zero-network UI sandbox (by default):** App UIs (`ui/`), custom HTML table views (`viewType: "html"`), and `html` blocks run inside a `default-src 'none'` double-iframe cage. Never reference CDN scripts, Google Fonts, external CSS, or browser `fetch()` from UI code. For external HTTP APIs or scraping (e.g. importing recipes from a URL), use server-side **actions** (`publicAction` / `appAction` / `internalAction`) instead. `window.confirm`, `window.alert`, and `window.prompt` are blocked in sandboxed iframes—use inline confirmation buttons/dialogs instead. Bundle every dependency locally (`esbuild` produces minified production bundles for `.tsx` / `.ts` / npm packages automatically). For images, store them in workspace storage (`ctx.files.storeFromUrl` / `window.app.uploadFile`), save their IDs in an `f.file()` table column (for reference validation and automatic orphan garbage collection), and render via `useFileUrl(fileId)` / `window.app.resolveFile(fileId)` — or inline as `data:` URLs, or enable **Allow external HTTPS images** in **App → Manage → Access**.
- **Size & query limits:** Up to 20 named UI entries per app (2 MB each), 1 MB bundled `functions/`, 50 bound tables, 200 KB per `html` block, 2 MB per `html` table view. Server queries read in 200-row pages with per-call caps of 32,000 rows and 16 MiB.
- **Explicit function visibility:** Every exported server function MUST use one of the 9 visibility helpers:
  - `publicQuery` / `publicMutation` / `publicAction` — external OAuth clients, in-workspace UIs, other functions, server keys.
  - `appQuery` / `appMutation` / `appAction` — in-workspace UIs/embeds, other functions, server keys (blocked from external OAuth).
  - `internalQuery` / `internalMutation` / `internalAction` — only `ctx.runQuery` / `ctx.runMutation` (for queries/mutations) and server keys.
- **Server-side Actions & outbound network policy:** Actions run outside a DB transaction and may call `fetch()`, `ctx.files.store(...)`, `ctx.files.storeFromUrl(url)`, `ctx.runQuery(...)`, and `ctx.runMutation(...)` (no direct `ctx.db`). Outbound `fetch()` is **off by default** per app—an app manager configures `Off` / `Allowlist` / `Unrestricted` in **App → Manage → Access**. Private, loopback, and local network IPs are always blocked (SSRF protection).
- **Permissions & `ctx.auth`:** Server functions run as the app's service user with `ctx.auth` set to the viewer (`{ id, name, email, avatar, canEdit, canManage, groups }`) for signed-in users, or `null` when invoked with a server key (`DRAFTET_SERVER_KEY` / `draftet-app call`). Only require `if (!ctx.auth) throw` on user-scoped endpoints; leave seed/admin/read-only endpoints accessible when `ctx.auth === null` (or make seed endpoints `internalMutation`).
- **Two key types:** `DRAFTET_DEPLOY_KEY` (`dk_deploy_...`) is for `deploy` and `codegen`; `DRAFTET_SERVER_KEY` (`dk_server_...`) is for `draftet-app call` and live RPC in `draftet-app preview`.
- **Destructive schema changes:** Dropping owned tables/columns, changing column types, or setting `pagesEnabled: false` when row pages have content is rejected unless deployed with `--allow-destructive`.
- **External tables are read-only for schema:** Declare linked workspace tables with `externalTable(tableId)` (never add `fields` or `indexes` to an external table). Same-schema relations use `f.relation("otherTableAlias")`.

## Project layout (zero-config)
```text
.env.local          # DRAFTET_URL, DRAFTET_APP_ID, DRAFTET_DEPLOY_KEY (optional DRAFTET_WEB_URL, DRAFTET_SERVER_KEY)
schema.ts           # export default defineSchema({ ... })
functions/          # *.ts files namespaced as "file:export"; files/dirs starting with `_` are skipped (use for shared helpers)
ui/                 # Top-level *.tsx / *.ts / *.html become named entries; subfolders like ui/components/ are ignored as entries
.draftet/                 # Auto-generated dataModel.d.ts, api.d.ts, api.js, schema.d.ts, react.d.ts (gitignored)
```

## Agent CLI workflow (all commands accept `--dir <path>` and `--json`)
1. **Scaffold a React/TSX app** (preserves an existing `.env.local` unless `--force` is passed):
   ```bash
   npx @draftet/app init --app <appId> --url <serverUrl> --template react --json
   ```
2. **Pull latest schemas & generate types:**
   ```bash
   npx @draftet/app codegen --json
   ```
3. **Validate locally before deploying (strict typecheck across `schema.ts`, `functions/`, and `ui/`, plus bundling):**
   ```bash
   npx @draftet/app check --json
   ```
4. **Preview UI locally in Draftet's exact theme sandbox (light/dark, width, entry, and embed props controls):**
   ```bash
   npx @draftet/app preview --entry main --props '{"tab":"plan"}' --port 4321
   ```
   Open the shell root URL (`http://127.0.0.1:4321/?entry=main&mode=dark&props=...`) rather than `/frame` directly so the outer shell relays RPC calls.
5. **Deploy & wait for index builds:**
   ```bash
   npx @draftet/app deploy --note "initial version" --json
   ```
6. **Smoke-test a deployed function (uses `DRAFTET_SERVER_KEY`):**
   ```bash
   npx @draftet/app call tasks:list '{}' --kind query --json
   npx @draftet/app call importer:importUrl '{"url":"https://..."}' --kind action --json
   ```
7. **Embed on a page via MCP:** Once deployed, use `add_blocks` with `{ type: "app_embed", app_id, entry: "main" }` so the user gets a working interactive block immediately.

## Choosing the right surface in Draftet
- **Need a custom visualization of one existing table (no backend logic)?** Use MCP `create_table_view` with `view_type: "html"` and `window.table`—zero deploy step, runs directly under the viewer's own table permissions.
- **Need a lightweight static/interactive widget on a page (no live data)?** Use MCP `add_blocks` with `type: "html"`.
- **Need custom business logic, multi-table queries, controlled permissions, forms, or external OAuth/API access?** Build a **Draftet App** (`schema.ts` + `functions/` + `ui/*.tsx`) and embed it with `app_embed` or open the App page directly.
