---
title: Offline, sync & branches
description: How local SQLite (OPFS) offline storage works, conflict outcomes for pages and table cells, outbox errors, and 3-way page branches.
---

Draftet caches workspace data in local SQLite storage in the browser (OPFS) and queues edits in a local outbox whenever the network drops.

## Offline caching and HTTPS requirement

Recently visited pages are cached automatically. To guarantee a page or table is available before going offline, open its **…** menu and select **Keep offline** (stored per device). Pages not cached locally show **Not available offline** when disconnected.

:::caution
Local OPFS storage requires a secure context (`https://`, or `localhost`). If the bottom of the sidebar says **Offline storage off**, unsent changes are lost if you close the tab. See [Troubleshooting](/docs/troubleshooting/#the-sidebar-says-offline-storage-off).
:::

The indicator at the bottom of the sidebar shows **Up to date** when the outbox is empty, a pending count while waiting to sync, or **unsaved** if the server rejected a queued edit.

Search offline matches cached item titles locally; full-text search across page bodies, table rows, and channel messages requires a server connection.

## What happens when offline edits conflict

Concurrent text edits normally merge automatically via CRDTs on reconnect. When Draftet cannot merge safely without your input, it never silently drops your work:

| Situation | What Draftet does | How to resolve |
| --- | --- | --- |
| **Page structural or block conflict** | Saves your offline version onto a branch and sends an Inbox notification | Open the branch, click **Merge into original**, and resolve each conflict |
| **Table cell edited by two people** | Keeps the server value and marks the cell with **`!`** | Click **`!`** to compare both values and pick **Keep current** or **Use mine** |
| **Page deleted while you were offline** | Preserves your version in **Private** under a page prefixed with **Recovered:** | Move or copy your content from the recovered page |
| **Server rejects an edit (for example, access revoked)** | Moves the edit to **unsaved** at the bottom of the sidebar | Open **unsaved** to view the error, retry, copy your content, or discard |

## Signing out with pending edits

If unsent edits remain in the outbox when you sign out, Draftet asks how to handle them:

- **Cancel:** stay signed in and reconnect to sync first.
- **Keep and sign out:** keep pending edits in local storage on this device until you sign back in (do not use on shared computers).
- **Discard and sign out:** permanently delete unsent local changes.

## Page branches and 3-way merges

A branch is a hidden copy of a page edited independently from the live original. Branches do not clutter the sidebar; open and manage them from the branch icon in the original page's top bar. [AI agents](/docs/agents/#suggestion-branches-vs-direct-edits) also use branches when proposing reviewable edits.

![Page history modal showing the Updates timeline beside a read-only preview of the page](./images/page-history.webp)

### What a branch copies

- Text, headings, lists, checklists, code, callouts, images, files, embeds, and HTML blocks are copied into the branch.
- Nested **child pages and tables** are not duplicated; the branch references the originals, so moving or deleting them inside a branch does not carry over on merge.

### Merging and resolving conflicts

1. Open the branch and click **Merge into original** to preview every diff (`+` added, `−` removed, `~` modified with inline word diffs). Nothing changes on the live page until you confirm **Merge**.
2. If the original changed while you were editing the branch, click **Update from original** to pull those changes into your branch first.
3. If both sides modified the same block, resolve each conflict by choosing **Keep original**, **Keep branch**, keeping both, or editing the merged text directly.

## Page history and trash

- **Page history:** open the clock icon in the top bar to preview past snapshots and click **Restore this version**. Retention days are configured under **Settings → General**.
- **Trash:** deleted items stay in **Trash** for 30 days by default before permanent deletion (configurable under **Settings → General**).
