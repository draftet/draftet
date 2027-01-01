---
title: Schema and server functions
description: Declare an app's tables and write the functions that read and change them.
---

An app's tables go in `schema.ts`. The code that reads and changes them goes in `functions/`.

## Declare a table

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

  // A table that already exists in the workspace. Share it with the app first.
  // customers: externalTable("<table-uuid>"),
});
```

`pagesEnabled` decides whether each row is also a page. Set it to `false` for logs, form responses and other
tables with many rows.

To use an existing table, share it with the app from the table's **Share** menu or the app's **Tables** tab. You
can't change its columns from the app.

### Field types

| Field | Notes |
| --- | --- |
| `f.text()` | |
| `f.number()` | |
| `f.boolean()` | |
| `f.datetime()` | |
| `f.person()` | |
| `f.select([...])` | One choice |
| `f.multiSelect([...])` | Several choices |
| `f.status([...])` | |
| `f.file({ cardinality })` | `cardinality` is `"one"` or `"many"` |
| `f.relation("otherTable", { cardinality })` | For a table outside the app, use `f.relation({ targetTableId })` |

:::caution
Keep the IDs of uploaded images in an `f.file()` field, never in `f.text()`. Draftet deletes files that no
`f.file()` field refers to.
:::

## Write a function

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
    // ctx.auth is null when a server key or `draftet call` runs this.
    const id = await ctx.db.insert("tasks", {
      Name: args.title,
      Status: args.status ?? "Todo",
      ...(ctx.auth ? { Assignee: [ctx.auth.id] } : {}),
    });
    return { id };
  },
});
```

If this is in `functions/tasks.ts`, you call it as `api.tasks.list` or `"tasks:list"`.

You don't have to import `appQuery`, `v` and the other builders. They're always there.

### Pick the right kind

The name of a builder has two parts: who may call it, and what it does.

| Starts with | Who may call it |
| --- | --- |
| `app` | The app's own screens |
| `public` | Those, and other websites that people sign in to |
| `internal` | Only the app's other functions |

| Ends with | What it does |
| --- | --- |
| `Query` | Reads data |
| `Mutation` | Changes data |
| `Action` | Calls other services on the internet |

So `internalMutation` changes data and can only be called by your other functions.

### Check the arguments

`args` says what a function accepts. Your handler gets the right TypeScript types from it.

- Values: `v.string()`, `v.number()`, `v.boolean()`, `v.null()`, `v.id<TableName>()`, `v.literal(...)`,
  `v.any()`
- Combinations: `v.optional(...)`, `v.array(...)`, `v.object(...)`, `v.union(...)`

### Share code between functions

Put it in a file or folder that starts with `_`, such as `functions/_helpers.ts`. Draftet doesn't treat those
as functions. You can import from `schema.ts` and other local files too.

## Read data

`ctx.db.get(id)` gets one row, or `null`. For more than one, start with `ctx.db.query("tasks")`:

| Add | To |
| --- | --- |
| `.withIndex(name, q => ...)` | Find rows with an index |
| `.order("asc")` or `.order("desc")` | Set the order |
| `.first()` | Get one row |
| `.take(n)` | Get up to `n` rows |
| `.collect()` | Get all of them |
| `.paginate({ numItems, cursor })` | Get them page by page |

**There's no `.filter()`.** Declare an `.index(...)` in the schema, or filter the result in JavaScript. An index on
several fields works like this: `.eq("Week", w).eq("Day", d)`. The last one can be a range, with `.gt`, `.gte`,
`.lt` or `.lte`.

Without an index, rows come in the order they were created.

One call can read up to 32,000 rows or 16 MiB.

## Change data

Only mutations can do this:

- `ctx.db.insert(table, values)` returns the new row's ID.
- `ctx.db.patch(id, values)` changes a row.
- `ctx.db.delete(id)` deletes it.

**Nothing stops you from adding the same row twice.** If that would be a problem, look for the row with an index
before you insert it.

## Find out who's calling

`ctx.auth` has the person's `id`, `name`, `email`, `avatar` and `groups`, and whether they can edit or manage the
app (`canEdit`, `canManage`).

It's `null` for server keys and `draftet call`. Only throw an error for that if the function really needs a
person.

## Actions

Use an action to call another service or download an image. Actions run outside a database transaction and have no
`ctx.db`; call a query or mutation with `ctx.runQuery` or `ctx.runMutation` instead:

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

Each `ctx.runQuery` or `ctx.runMutation` either works completely or changes nothing. If the second one fails, the
first one still counts.

### Limits of `fetch()`

- It's off until an app manager allows it, on the app's page under **Settings → Network & images**.
- Queries and mutations can't call `fetch()`: a mutation may retry if the data it read changed, which would send the request twice. Fetch in an action and persist the result with `ctx.runMutation`.
- Each request stops after 15 seconds, 5 redirects, or 5 MiB, and private or local addresses are always blocked.
- An action can make up to 32 fetches. Fetches started together (`await Promise.all([fetch(a), fetch(b)])`) run concurrently, up to 8 at once, and can reach their servers in any order (`await` sequentially when order matters).

Other web standards, such as `URL`, `Headers`, `TextEncoder` and `atob`, work in every function.

## Files

An action can put a PNG, JPEG, GIF or WebP image in the workspace's storage:

- `ctx.files.store({ base64, filename })` saves an image you have. You can pass `bytes` instead of `base64`.
- `ctx.files.storeFromUrl(url, { filename })` downloads one.
- `ctx.files.delete(fileId)` deletes one that belongs to the app and isn't used anymore.

The first two return `{ id, url, filename, contentType, byteSize }`. Put the `id` in an `f.file()` field and show
the image with [`useFileUrl(id)`](/docs/apps/ui-and-theming/#react).

### Let people upload an image

1. In a mutation or action, call `ctx.files.generateUploadUrl()`. This is where you check whether the person may
   upload. It returns `{ uploadToken, uploadUrl, expiresInSeconds }`.
2. In the screen, call `window.app.uploadFile(file, { uploadToken })`.

A token works once, for 10 minutes, and only for the person who asked for it.
