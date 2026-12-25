# UI & Theming Guide

All custom UIs in Draftet (App UIs, `html` table views, `html` blocks, and agent `show_html`) run inside a zero-network double-iframe cage with automatic theme syncing and auto-height measurement.

## React hooks (`@draftet/app/react`)
Prefer `ui/main.tsx` (top-level files in `ui/` become named entries; subfolders like `ui/components/` are ignored as entries so you can organize shared components cleanly). `esbuild` bundles `.tsx` in minified production mode (`NODE_ENV="production"`). Import hooks from `@draftet/app/react` and typed refs from `../.draftet/api`:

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

- Pass `"skip"` as the second argument to `useQuery(api.foo.bar, "skip")` to pause a subscription until inputs are ready.
- `openRow(rowId)` opens the row's page in Draftet's side peek.
- **Sandbox dialogs:** `window.confirm()`, `window.alert()`, and `window.prompt()` are blocked inside sandboxed iframes—use inline two-step confirm buttons or custom dialogs instead.

## Offline mutations
By default a mutation called without a connection fails. What the user entered isn't lost: Draftet lists the call under "Unsaved changes", where they can send it again or copy it.

Pass `{ offline: true }` when a mutation may also run later:

```tsx
const { mutate: addNote } = useMutation(api.notes.add, { offline: true });
const result = await addNote({ text });
if (result && typeof result === "object" && "queued" in result) showHint("Saved on this device");
```

- Without a connection it resolves with `{ queued: true }` instead of the result, and is sent in order once the device reconnects, at most once.
- It runs against the data as it is **then**: check what it relies on in the mutation (does the row still exist, is the slot still free) and throw if it can't be done. A refused call is listed under "Unsaved changes".
- Queries don't show a queued call's result until it ran.
- Actions are never sent later or again on their own.

## Vanilla JS bridge (`window.app`)
Available inside every App UI entry:
- `window.app.query(name, args)` → `Promise<result>`
- `window.app.mutation(name, args, { offline }?)` → `Promise<result>` (see [Offline mutations](#offline-mutations))
- `window.app.action(name, args)` → `Promise<result>`
- `window.app.subscribe(name, args, onResult, onError?)` → `unsubscribe()`
- `window.app.user` → `{ id, name, email, avatar, canEdit, canManage, groups } | null`
- `window.app.listUsers(query?)` → `Promise<Array<{ id, name, avatar, agent }>>`
- `window.app.resolveFile(fileId)` → `Promise<string | null>` (fetches workspace file asset via host auth and returns a frame-local `blob:` URL)
- `window.app.uploadFile(file, { uploadToken })` → `Promise<{ id, url, filename, contentType, byteSize }>` (uploads PNG/JPEG/GIF/WebP into workspace storage for this app using a single-use token minted by `ctx.files.generateUploadUrl()`)
- `window.app.props` → per-embed JSON props object
- `window.app.entry` → current entry name (e.g. `"main"`)
- `window.app.theme` → `"light" | "dark"`
- `window.app.onThemeChange(cb)` → `unsubscribe()`
- `window.app.openRow(rowId)`

## Custom HTML table view bridge (`window.table`)
Available inside `table_view` (`viewType: "html"`):
- `window.table.onChange(({ rows, fields, people, hasMore, canEdit }) => ...)`
- `window.table.query({ filter, orderBy, limit, cursor })`
- `window.table.subscribe(opts, onResult, onError?)`
- `window.table.createRow(values)` / `updateRow(rowId, values)` / `deleteRow(rowId)`
- `window.table.openRow(rowId)`
- `window.table.theme` / `window.table.onThemeChange(cb)`

## Native styling & CSS tokens
Plain semantic HTML (`h1`-`h3`, `p`, `hr`, `button`, `input`, `select`, `textarea`, `table`, `th`, `td`, `code`, `pre`) is pre-styled with zero-specificity `:where(...)` rules so it matches Draftet out of the box and any custom CSS overrides cleanly.

### Built-in `data-*` primitives
- Buttons: `button[data-variant="primary" | "secondary" | "ghost" | "danger"]` (`button[type="submit"]` is automatically primary).
- Cards: `<div data-card>...</div>`
- Tabs: `<div data-tabs><button aria-selected="true">Tab 1</button><button>Tab 2</button></div>`
- Badges: `<span data-badge data-tone="gray|brown|orange|yellow|green|blue|purple|pink|red">Label</span>`
- A select option's `color` in `window.table` fields is always one of these tones: a custom or workspace color comes as the closest one. Elsewhere (table schemas, function results) it can also be `#rrggbb` or `ws:<id>`.

### Semantic CSS variables (never hardcode colors)
- Surfaces & text: `--background`, `--foreground`, `--card`, `--card-foreground`, `--muted`, `--muted-foreground`, `--hover`, `--active`, `--code-background`
- Borders & elevation: `--border`, `--border-subtle`, `--border-faint`, `--shadow-sm`, `--shadow-md`, `--shadow-focus`, `--radius`, `--radius-sm`, `--radius-xs`
- Accents & status: `--primary`, `--primary-foreground`, `--accent`, `--accent-surface`, `--destructive`, `--destructive-surface`, `--success`, `--success-surface`, `--warning`, `--warning-surface`, `--info`
- Charts & tones: `--chart-1` through `--chart-6`, `--tone-<color>` and `--tone-<color>-bg`
- Typography: `--font-sans`, `--font-mono`, `--font-size`, `--line-height`

### Layout rules
- Leave `html` and `body` transparent with no outer border or `vh` heights—the frame grows automatically with your content.
- Give SVG/canvas charts explicit pixel heights (e.g. `220px`) and redraw them on `useTheme()` / `onThemeChange`.
