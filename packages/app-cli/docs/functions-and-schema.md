# Schema & Server Functions Guide

## Declaring tables (`schema.ts`)
```ts
import { defineSchema, defineTable, externalTable, f } from "@draftet/app/schema";

export default defineSchema({
  tasks: defineTable(
    {
      Status: f.select(["Todo", "In Progress", "Done"]),
      Priority: f.number(),
      Assignee: f.person(),
      Notes: f.text(),
      Due: f.datetime(),
      Archived: f.boolean(),
    },
    { name: "Tasks", pagesEnabled: true },
  ).index("by_status", ["Status"]),

  // External workspace table (must be shared with the app first — via the table's Share
  // menu or the app's Tables tab; schema stays owned by the table):
  // customers: externalTable("<table-uuid>"),
});
```

Available `f.*` field builders: `f.text()`, `f.number()`, `f.boolean()`, `f.datetime()`, `f.select([...])`, `f.status([...])`, `f.multiSelect([...])`, `f.person()`, `f.file({ cardinality?: "one" | "many" })`, `f.relation("otherTableAlias", { cardinality?: "one" | "many" })` (or `f.relation({ targetTableId })` for external tables). Always store uploaded/imported image asset IDs in an `f.file()` column (never a plain `f.text()` column) so references are validated and unreferenced files are garbage-collected automatically.

Set `pagesEnabled: false` for high-volume or non-document tables (logs, form responses, events).

## Writing server functions (`functions/*.ts`)
Every file in `functions/` is namespaced by its relative path without extension (e.g. `functions/tasks.ts` exporting `list` becomes `"tasks:list"` and `api.tasks.list`).
- Files and folders starting with `_` (e.g. `functions/_helpers.ts`) are skipped as function entrypoints and are ideal for shared helper modules.
- Function files can also import shared constants from `schema.ts` or any local module (`@draftet/app/schema` resolves in both schema and function bundles).

Globals injected automatically in V8 (and typed in `.draftet/dataModel.d.ts`):
- Visibility builders: `publicQuery`, `publicMutation`, `publicAction`, `appQuery`, `appMutation`, `appAction`, `internalQuery`, `internalMutation`, `internalAction`
- Argument validators (automatically inferred in TypeScript handlers): `v.string()`, `v.number()`, `v.boolean()`, `v.null()`, `v.any()`, `v.id<TableName>()`, `v.optional(...)`, `v.array(...)`, `v.object(...)`, `v.union(...)`, `v.literal(...)`
- Web primitives (available in V8; `fetch()` is restricted to actions): `fetch`, `Headers`, `Response`, `URL`, `URLSearchParams`, `TextEncoder`, `TextDecoder`, `atob`, `btoa`

```ts
export const list = appQuery({
  args: { status: v.optional(v.string()) },
  handler: async (ctx, args) => {
    if (args.status) {
      return ctx.db
        .query("tasks")
        .withIndex("by_status", (q) => q.eq("Status", args.status!))
        .collect();
    }
    return ctx.db.query("tasks").take(100);
  },
});

export const create = appMutation({
  args: { title: v.string(), status: v.optional(v.string()) },
  handler: async (ctx, args) => {
    // Only require `if (!ctx.auth) throw` on user-scoped endpoints;
    // server keys (`draftet-app call` / seeding) run with `ctx.auth === null`.
    const id = await ctx.db.insert("tasks", {
      Name: args.title,
      Status: args.status ?? "Todo",
      ...(ctx.auth ? { Assignee: [ctx.auth.id] } : {}),
    });
    return { id };
  },
});
```

## Context (`ctx`) & Query Semantics
- `ctx.auth`: `{ id, name, email, avatar, canEdit, canManage, groups: [{ id, name }] } | null` (`null` for server keys / `draftet-app call`).
- `ctx.db.get(id)`: returns `Promise<TableDocs[T] | null>` when passed a typed `Id<T>` (e.g. `row._id` or `v.id<"tasks">()`), or `Promise<Record<string, unknown> | null>` for a plain `string`.
- `ctx.db.query(table)` → `.withIndex(name, q => ...)`, `.order("asc" | "desc")`, `.take(n)`, `.first()`, `.collect()`, `.paginate({ numItems, cursor })`.
  - **No `.filter()` method:** filter via a declared `.index(...)` (compound indexes support chained `.eq("Week", w).eq("Day", d)` plus a trailing range `.gt`/`.gte`/`.lt`/`.lte`) or filter the collected array in JS.
  - **Ordering & limits:** queries without an index are ordered by creation time (`_creationTime`). Reads fetch in 200-row pages with per-call caps of 32,000 rows and 16 MiB.
  - **No unique constraint or upsert:** check for an existing row via an index (e.g. `by_name`) before inserting when writing idempotent mutations or seeds.
- `ctx.db.insert(table, values)` (returns `Promise<Id<Table>>`) / `ctx.db.patch(id, values)` / `ctx.db.delete(id)` (mutations only).
- `ctx.runQuery(ref, args)` / `ctx.runMutation(ref, args)` (can call `internal.*` functions).

## Server-side Actions (`publicAction`, `appAction`, `internalAction`)
Actions run **outside a database transaction** so they can call external HTTP APIs or download images without holding DB locks.
- `fetch(url, init?)`: standard `Response`-like result (`ok`, `status`, `headers`, `await res.text()`, `await res.json()`, `await res.arrayBuffer()`). Subject to the app's **Network & External Images** setting in **App → Manage → Access** (`off` by default, `allowlist`, or `unrestricted`). Private/loopback/local IPs are always blocked, redirects are re-checked (max 5 hops), timeout is capped at 15s, and response bodies at 5 MiB. An action can make 32 fetches.
  - Fetches started together (`await Promise.all([fetch(a), fetch(b)])`) run at the same time, up to 8 at once, and can reach their servers in any order. `await` one before starting the next when the order matters.
  - Queries and mutations can't fetch: a mutation may run again when the data it read changed, which would send the request again. Fetch in an action and save the result with `ctx.runMutation`.
- `ctx.runQuery(ref, args)` / `ctx.runMutation(ref, args)`: each call runs in its own atomic transaction (and can call `internalQuery` / `internalMutation`). Actions do not have `ctx.db`.
- `ctx.files.generateUploadUrl()` (mutations & actions): mints a single-use, 10-minute upload token `{ uploadToken, uploadUrl, expiresInSeconds }` scoped to the calling user. Pass it to `window.app.uploadFile(file, { uploadToken })` in the UI so your backend controls who may upload images.
- `ctx.files.store({ base64 | bytes, filename })`, `ctx.files.storeFromUrl(url, { filename? })`, and `ctx.files.delete(fileId)` (actions): store PNG/JPEG/GIF/WebP images directly into workspace file storage (`{ id, url, filename, contentType, byteSize }`) and delete unreferenced app-owned files. Store file IDs in an `f.file()` table column so live rows keep them alive and deleted/replaced files are swept automatically. Stored files can be displayed in app UIs via `useFileUrl(file.id)` even when external UI images are disabled.

```ts
import { internal } from "../.draftet/api";

export const importFromUrl = appAction({
  args: { url: v.string() },
  handler: async (ctx, args) => {
    const res = await fetch(args.url);
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const html = await res.text();
    // parse metadata, optionally download cover image into workspace storage:
    // const cover = await ctx.files.storeFromUrl(imageUrl);
    return ctx.runMutation(internal.items.createFromImport, { url: args.url, html });
  },
});
```
