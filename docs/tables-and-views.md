---
title: Tables, indexes & HTML views
description: Relations, live rollups, query indexes, task tables, and writing custom interactive HTML views with window.table.
---

Draftet tables back structured records with 7 view layouts (`Table`, `Board`, `List`, `Calendar`, `Gallery`, `Timeline`, and `HTML`). Every row can optionally serve as a full sub-page below its fields.

![Board view of a table grouping cards by status](./images/table-board.webp)

## Field types and constraints

:::caution
**Delete property** permanently deletes the column and all its values across every view for everyone. Use **Hide in view** to hide it only in the current layout.
:::

| Field type | Key details |
| --- | --- |
| `status` | Options grouped into **To do**, **In progress**, and **Complete**. Required if you want to turn the table into a [Task list](#turning-a-table-into-a-task-list). |
| `datetime` | Supports due-date reminders (**Remind** at the bottom of the date picker, from exact time up to 1 week before). |
| `relation` | Links rows to another table. Can cap links to **one page** and optionally create an **inverse** relation column on the target table. |
| `rollup` | Computes live aggregations over a `relation` (`count`, `sum`, `avg`, `median`, `min`, `max`, `range`, `earliest`, `latest`, `date_range`). Cannot target another rollup. Because rollups compute live on read, views cannot filter or sort by them. |
| `created_time`, `created_by`, `last_edited_time`, `unique_id` | System-managed read-only fields (for example `TASK-42`). At most one live field of each system type per table. |

### Disabling row pages

For high-volume data or log tables that do not need per-row page bodies, open the table's **…** menu and select **Disable row pages…**.

:::danger
Disabling row pages permanently deletes the page body content and any per-row permission overrides on every row in the table. Column cell values stay intact.
:::

## Filters, locked views, and grid limits

- **Dynamic person filter:** pick **Me (whoever is looking)** on a `person` column to build one shared view that personalizes per viewer.
- **Personal vs. saved vs. locked:** filter and sort tweaks are local to you until an editor clicks **Save to view**. Clicking the **padlock** locks a filter or sort for readers.
- **Locked filters are not security:** anyone with read access to the table can still query other rows. Restrict sensitive data with [permissions](/docs/permissions-and-sso/).
- **Grid features:** multi-cell copy/paste to and from spreadsheets, up to **5 frozen columns** (via the view tab's **…** menu), and up to **3 sort columns**. Manual row drag-reordering is disabled while a view has an active sort.
- **Embedding:** type `/table view` in any page to embed a live view (not a copy).

## Turning a table into a task list

**Tasks** in the sidebar aggregates rows from every opted-in task table you can view, with personal List and Board tabs that do not affect teammates.

1. Open a table's **…** menu and select **Use as task list…**.
2. Map the **status** and **assignee** columns (Draftet can create missing columns automatically), plus optional **due date** and **sub-tasks** columns.
3. Sub-tasks can nest up to 8 levels deep and track completion progress (`2/3`).

Tables owned by a [Draftet App](/docs/apps/) cannot be opted in as task tables. Selecting **Turn back into table** opts out without deleting rows.

## Query indexes

Large tables need indexes to keep filtered and sorted views fast. Editors see a status badge above the table:

- **Index** (green): query is fully indexed.
- **Partial index** (amber): partially indexed.
- **No index** (red): full table scan.

Click the badge to accept Draftet's suggested index, or open **Indexes** to create one manually:

- Place equality/filter columns before sort/range columns.
- Maximum **6 columns** per index, with at most **2 text columns**.
- Give an index a name if you plan to query it with `.withIndex()` inside a [Draftet App](/docs/apps/functions-and-schema/#read-data).

## Custom HTML views

When standard layouts are not enough, add an **HTML view** (**+ View → HTML view**) directly on a table. HTML views run inside a zero-network sandbox with live access to their parent table via `window.table`, using the viewing user's permissions, with no CLI or deployment step.

Need multiple tables, server functions, or external HTTP requests instead? Read [HTML blocks vs. HTML views vs. Apps](/docs/choosing-html-or-apps/).

### Example: live progress dashboard

Paste this into an HTML view on any table that has `Name`, `Status` (`To do`, `In progress`, `Done`), and `Area` columns:

```html
<style>
  .dash { display: grid; gap: 14px; }
  .kpis { display: grid; grid-template-columns: repeat(3, 1fr); gap: 10px; }
  .kpi { padding: 14px; }
  .kpi-v { font-size: 24px; font-weight: 650; margin-top: 4px; }
  .rows { display: grid; gap: 6px; }
  .row {
    display: flex; justify-content: space-between; align-items: center;
    padding: 8px 12px; border: 1px solid var(--border-subtle); border-radius: var(--radius-sm);
  }
</style>
<div id="app" class="dash"></div>
<script>
  const NEXT = { "To do": "In progress", "In progress": "Done", "Done": "To do" };
  const TONE = { "To do": "gray", "In progress": "blue", "Done": "green" };

  window.table.onChange(({ rows, canEdit }) => {
    const done = rows.filter((r) => r.Status === "Done").length;
    const pct = rows.length ? Math.round((done / rows.length) * 100) : 0;

    const el = document.getElementById("app");
    el.innerHTML = `
      <div class="kpis">
        <div data-card class="kpi"><div>Completion</div><div class="kpi-v">${pct}%</div></div>
        <div data-card class="kpi"><div>Done</div><div class="kpi-v">${done} / ${rows.length}</div></div>
        <div data-card class="kpi"><div>Remaining</div><div class="kpi-v">${rows.length - done}</div></div>
      </div>
      <div class="rows">
        ${rows.map((r) => `
          <div class="row">
            <button data-variant="ghost" data-open="${r.id}">${r.Name}</button>
            <button data-variant="ghost" data-cycle="${r.id}" data-status="${r.Status || "To do"}" ${canEdit ? "" : "disabled"}>
              <span data-badge data-tone="${TONE[r.Status] || "gray"}">${r.Status || "To do"}</span>
            </button>
          </div>
        `).join("")}
      </div>
    `;

    el.querySelectorAll("[data-open]").forEach((b) =>
      b.addEventListener("click", () => window.table.openRow(b.dataset.open))
    );
    el.querySelectorAll("[data-cycle]").forEach((b) =>
      b.addEventListener("click", () =>
        window.table.updateRow(b.dataset.cycle, { Status: NEXT[b.dataset.status] || "To do" })
      )
    );
  });
</script>
```

Use Draftet's CSS variables (`--border-subtle`, `--foreground`, `--primary`, `--tone-*`) and semantic attributes (`data-card`, `data-badge`, `data-tabs`, `button[data-variant]`) so the view adapts automatically to light and dark themes. See the full [`window.table` and theming reference](/docs/apps/ui-and-theming/#windowtable-for-html-table-views).
