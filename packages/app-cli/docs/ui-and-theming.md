---
title: Interface and theming
description: Build an app's screens with React or plain JavaScript, and make them match Draftet.
---

An app's screens go in `ui/`. Start with `ui/main.tsx`. Every other file directly in `ui/` is another screen people
can choose. Put shared components in a subfolder, such as `ui/components/`.

Screens run in a sandbox:

- They can't use the internet. Bundle what you need, and call other services from an
  [action](/docs/apps/functions-and-schema/#actions).
- `confirm()`, `alert()` and `prompt()` don't work. Build your own, such as a delete button that asks "Sure?"
  when you click it.

HTML blocks, HTML table views and the HTML that agents show work the same way.

## React

```tsx
import { createRoot } from "react-dom/client";
import { useQuery, useMutation, useAction, useUsers, useFileUrl, useUser, useTheme, useProps, openRow } from "@draftet/app/react";
import { api } from "../.draftet/api";

function App() {
  // Argument types and return type `items` are inferred automatically from functions/tasks.ts!
  const { data: items, loading, error } = useQuery(api.tasks.list, {});
  const { mutate: createTask, pending } = useMutation(api.tasks.create);
  const { run: importUrl, pending: importing } = useAction(api.importer.importFromUrl);
  const { data: people } = useUsers(); // workspace users visible on this app (id, name, avatar)
  const user = useUser();
  const theme = useTheme(); // "light" | "dark"
  const props = useProps<{ title?: string }>();
  const coverSrc = useFileUrl(items?.[0]?.CoverFileId); // resolves workspace file id -> blob: URL
  // ...
}

createRoot(document.getElementById("root")!).render(<App />);
```

`useQuery` updates by itself when the data changes. If you're still waiting for something it needs, pass `"skip"`
instead of the arguments.

`openRow(rowId)` opens a row's page next to the app.

## Offline mutations

Without a connection, a mutation fails. What the person entered isn't lost. It's under **Unsaved changes**, where
they can send it again.

If it's fine for a mutation to run later, pass `{ offline: true }`:

```tsx
const { mutate: addNote } = useMutation(api.notes.add, { offline: true });
const result = await addNote({ text });
if (result && typeof result === "object" && "queued" in result) showHint("Saved on this device");
```

You then get `{ queued: true }` instead of a result. Draftet sends the call when the device is back online, in
order and at most once.

- **Things may have changed by then.** Check in the mutation that the row still exists or the slot is still free, and
  throw an error if not. The person finds the call under **Unsaved changes**.
- **Queries don't show the change yet.** Tell people it's saved, as in the example.
- **This doesn't work for actions.** They're never sent later.

## Plain JavaScript

If you don't use React, `window.app` does the same things.

| Call | What you get |
| --- | --- |
| `query(name, args)` | A promise of the result |
| `mutation(name, args, { offline })` | A promise of the result. `offline` is optional. |
| `action(name, args)` | A promise of the result |
| `subscribe(name, args, onResult, onError)` | Calls `onResult` whenever the result changes. Returns a function that stops it. |
| `listUsers(query)` | A promise of people, each with `id`, `name`, `avatar` and `agent` |
| `resolveFile(fileId)` | A promise of an address for the image, or `null` |
| `uploadFile(file, { uploadToken })` | A promise of `{ id, url, filename, contentType, byteSize }`. [How uploads work](/docs/apps/functions-and-schema/#let-people-upload-an-image) |
| `openRow(rowId)` | Opens the row's page |
| `onThemeChange(cb)` | Calls `cb` when the theme changes. Returns a function that stops it. |

| Value | What it is |
| --- | --- |
| `user` | The person using the app, or `null`. It has the same fields as [`ctx.auth`](/docs/apps/functions-and-schema/#find-out-whos-calling). |
| `props` | The settings of this embed |
| `entry` | The name of this screen, such as `"main"` |
| `theme` | `"light"` or `"dark"` |

## `window.table` for HTML table views

[HTML views of a table](/docs/tables-and-views/#custom-html-views) get `window.table` instead:

| Call | What it does |
| --- | --- |
| `onChange(({ rows, fields, people, hasMore, canEdit }) => ...)` | Gives you the view's rows, now and whenever they change |
| `query({ filter, orderBy, limit, cursor })` | Reads other rows from the table |
| `subscribe(opts, onResult, onError)` | Does the same, and keeps the result up to date |
| `createRow(values)` | Adds a row |
| `updateRow(rowId, values)` | Changes a row |
| `deleteRow(rowId)` | Deletes a row |
| `openRow(rowId)` | Opens the row's page |
| `theme`, `onThemeChange(cb)` | Work as in `window.app` |

## Make it look like Draftet

Write normal HTML. Headings, buttons, inputs, tables and code already look right, and your own CSS always wins.

For a few more things, add an attribute:

| To get | Write |
| --- | --- |
| A button style | `<button data-variant="primary">`, or `secondary`, `ghost` or `danger` |
| A card | `<div data-card>...</div>` |
| Tabs | `<div data-tabs><button aria-selected="true">Tab 1</button><button>Tab 2</button></div>` |
| A badge | `<span data-badge data-tone="green">Label</span>` |

A submit button is always `primary`.

A badge's tone is `gray`, `brown`, `orange`, `yellow`, `green`, `blue`, `purple`, `pink` or `red`. In `window.table`, a
select option's `color` is always one of these, so you can use it as the tone. In table schemas and function results,
it can also be `#rrggbb` or `ws:<id>`.

### Colors and other CSS variables

Use these variables and your app fits every theme. If you write your own color codes, it breaks in dark mode.

| For | Variables |
| --- | --- |
| Background and text | `--background`, `--foreground`, `--card`, `--card-foreground`, `--muted`, `--muted-foreground`, `--hover`, `--active`, `--code-background` |
| Borders and shadows | `--border`, `--border-subtle`, `--border-faint`, `--shadow-sm`, `--shadow-md`, `--shadow-focus`, `--radius`, `--radius-sm`, `--radius-xs` |
| Main color | `--primary`, `--primary-foreground`, `--accent`, `--accent-surface` |
| Good, bad and careful | `--success`, `--success-surface`, `--destructive`, `--destructive-surface`, `--warning`, `--warning-surface`, `--info` |
| Charts | `--chart-1` to `--chart-6` |
| Tag colors | `--tone-<color>` and `--tone-<color>-bg` |
| Text | `--font-sans`, `--font-mono`, `--font-size`, `--line-height` |

### Size

The frame grows with your content. Two things can break that:

- Don't use `vh` heights, and don't give `html` or `body` a background or border.
- Give charts a height in pixels, such as `220px`. Draw them again when the theme changes.
