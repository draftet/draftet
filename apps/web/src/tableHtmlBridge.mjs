// Bridge and data helpers for HTML table views (`viewType: "html"`).
// Runs custom view HTML in the same zero-network sandboxed iframe as HTML blocks (`htmlFrame.mjs`),
// exposing `window.table` over `postMessage` so views can render live rows, run ad-hoc table
// queries/subscriptions, and edit rows directly as the current viewer without server functions.

import { frameDocument } from "./htmlFrame.mjs";

export const TABLE_BRIDGE_SOURCE = "draftet-table-view";

export const DEFAULT_HTML_TABLE_VIEW = `<div id="cards" style="display:grid;grid-template-columns:repeat(auto-fill,minmax(240px,1fr));gap:12px"></div>
<script>
  function escapeHtml(value) {
    return String(value ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function formatValue(value) {
    if (value === null || value === undefined || value === "") return "";
    if (typeof value === "boolean") return value ? "Yes" : "No";
    if (Array.isArray(value)) {
      return value.map((item) => (typeof item === "object" && item && "name" in item ? item.name : String(item))).join(", ");
    }
    if (typeof value === "object") {
      if ("start" in value) return value.end ? \`\${value.start} → \${value.end}\` : String(value.start);
      if ("name" in value) return String(value.name);
      return JSON.stringify(value);
    }
    return String(value);
  }

  window.table.onChange(({ rows, fields }) => {
    const el = document.getElementById("cards");
    if (!rows.length) {
      el.innerHTML = '<p style="color:var(--muted-foreground)">No matching rows.</p>';
      return;
    }
    const titleField = fields.find((f) => f.type === "title");
    const extraFields = fields.filter((f) => f.visible && f.type !== "title").slice(0, 4);

    el.innerHTML = rows.map((row) => {
      const title = (titleField ? row[titleField.name] : "") || "Untitled";
      const meta = extraFields
        .map((f) => {
          const text = formatValue(row[f.name]);
          if (!text) return "";
          if (f.type === "select" || f.type === "status") {
            return \`<span data-badge>\${escapeHtml(text)}</span>\`;
          }
          return \`<span style="color:var(--muted-foreground);font-size:12px">\${escapeHtml(f.name)}: \${escapeHtml(text)}</span>\`;
        })
        .filter(Boolean)
        .join(" ");

      return \`<article data-card data-row-id="\${escapeHtml(row._id)}" style="cursor:pointer;display:grid;gap:8px">
        <strong>\${escapeHtml(title)}</strong>
        \${meta ? \`<div style="display:flex;flex-wrap:wrap;gap:6px;align-items:center">\${meta}</div>\` : ""}
      </article>\`;
    }).join("");
  });

  document.getElementById("cards").addEventListener("click", (event) => {
    const card = event.target.closest("[data-row-id]");
    if (card) window.table.openRow(card.dataset.rowId);
  });
</script>
`;

function escapeScriptJson(value) {
  return JSON.stringify(value).replace(/</g, "\\u003c");
}

function buildTableBridgeScript(context) {
  return `(() => {
  const source = ${JSON.stringify(TABLE_BRIDGE_SOURCE)};
  const context = ${escapeScriptJson(context)};
  const pending = new Map();
  const subscriptions = new Map();
  const listeners = new Set();
  let latestState = { rows: [], fields: [], people: [], hasMore: false, loading: true, canEdit: Boolean(context.canEdit) };
  let hasState = false;
  let next = 0;

  const send = (message) => parent.postMessage({ source, ...message }, "*");

  const handle = (data) => {
    if (data.state !== undefined) {
      latestState = data.state;
      hasState = true;
      for (const listener of listeners) {
        try {
          listener(latestState);
        } catch (error) {
          report("error", error instanceof Error ? error.stack || error.message : String(error));
        }
      }
      return;
    }
    if (data.subscription !== undefined) {
      const subscription = subscriptions.get(data.subscription);
      if (!subscription) return;
      if (data.error) subscription.onError?.(new Error(data.error));
      else subscription.onResult(data.result);
      return;
    }
    const call = pending.get(data.id);
    if (!call) return;
    pending.delete(data.id);
    if (data.error) call.reject(new Error(data.error));
    else call.resolve(data.result);
  };

  addEventListener("message", (event) => {
    const data = event.data;
    if (event.source !== parent || !data || data.source !== source || !Array.isArray(data.batch)) return;
    for (const message of data.batch) {
      try {
        handle(message);
      } catch (error) {
        setTimeout(() => { throw error; });
      }
    }
  });

  const call = (method, args) => new Promise((resolve, reject) => {
    const id = ++next;
    pending.set(id, { resolve, reject });
    send({ id, method, args });
  });

  const watch = (method, args, onResult, onError) => {
    const id = ++next;
    subscriptions.set(id, { onResult, onError });
    send({ id, method, args });
    return () => {
      subscriptions.delete(id);
      send({ id, method: "unsubscribe", args: {} });
    };
  };

  const report = (level, message) => {
    try {
      send({ method: "log", args: { level, message: String(message) } });
    } catch {}
  };

  window.table = Object.freeze({
    tableId: context.tableId,
    viewId: context.viewId,
    viewName: context.viewName,
    get canEdit() {
      return Boolean(latestState.canEdit);
    },
    get theme() {
      return window.draftetTheme || "light";
    },
    onThemeChange: (cb) => (typeof window.onThemeChange === "function" ? window.onThemeChange(cb) : () => {}),
    user: context.user ? Object.freeze({ ...context.user }) : null,
    getState: () => latestState,
    onChange: (listener) => {
      if (typeof listener !== "function") throw new TypeError("onChange takes a callback function");
      listeners.add(listener);
      if (hasState) {
        queueMicrotask(() => {
          if (listeners.has(listener)) {
            try {
              listener(latestState);
            } catch (error) {
              report("error", error instanceof Error ? error.stack || error.message : String(error));
            }
          }
        });
      }
      return () => { listeners.delete(listener); };
    },
    query: (options = {}) => call("table:query", options ?? {}),
    subscribe: (options, onResult, onError) => {
      if (typeof options === "function") {
        onError = onResult;
        onResult = options;
        options = {};
      }
      return watch("table:subscribe", options ?? {}, onResult, onError);
    },
    loadMore: () => call("table:loadMore", {}),
    createRow: (values = {}) => call("table:createRow", { values: values ?? {} }),
    updateRow: (rowId, values = {}) => call("table:updateRow", { rowId, values: values ?? {} }),
    deleteRow: (rowId) => call("table:deleteRow", { rowId }),
    openRow: (rowId) => send({ method: "openRow", args: { rowId } }),
  });

  addEventListener("error", (event) => {
    report("error", event.error?.stack || event.message || "Script error");
  });
  addEventListener("unhandledrejection", (event) => {
    const reason = event.reason;
    report("error", reason instanceof Error ? reason.stack || reason.message : String(reason));
  });

  send({ method: "ready", args: {} });
})();`;
}

/**
 * Wraps an HTML table view's markup inside the sandboxed theme frame with `window.table`.
 */
export function tableViewDocument(html, themeCss, context = {}) {
  const bridge = buildTableBridgeScript({
    tableId: context.tableId ?? null,
    viewId: context.viewId ?? null,
    viewName: context.viewName ?? "",
    canEdit: Boolean(context.canEdit),
    user: context.user ?? null,
  });
  return frameDocument(html, { theme: themeCss, head: `<script>${bridge}</script>` });
}

function optionMaps(field) {
  const byId = new Map();
  const byName = new Map();
  for (const option of field.options ?? []) {
    byId.set(option.id, option);
    byName.set(String(option.name).toLowerCase(), option);
  }
  return { byId, byName };
}

function peopleMaps(people) {
  const byId = new Map();
  const byEmailOrName = new Map();
  for (const person of people ?? []) {
    const summary = { id: person.id, name: person.name || person.email || person.id, email: person.email ?? undefined };
    byId.set(person.id, summary);
    if (person.email) byEmailOrName.set(String(person.email).toLowerCase(), summary);
    if (person.name) byEmailOrName.set(String(person.name).toLowerCase(), summary);
  }
  return { byId, byEmailOrName };
}

/**
 * Formats table fields for the HTML view bridge. An option's `color` is always a built-in one, for
 * `data-tone`: `toneOf` gives the closest to a custom or workspace color.
 */
export function formatTableFields(fields, visibilityMap = {}, toneOf = (color) => color) {
  return (fields ?? []).map((field) => ({
    id: field.id,
    name: field.name,
    type: field.type,
    visible: field.id in visibilityMap ? Boolean(visibilityMap[field.id]) : field.type !== "created_time" && field.type !== "last_edited_time" && field.type !== "created_by",
    options: (field.options ?? []).map((opt) => ({
      id: opt.id,
      name: opt.name,
      color: toneOf(opt.color),
      ...(opt.group ? { group: opt.group } : {}),
    })),
  }));
}

/**
 * Converts wire table rows + cells into human-friendly row objects keyed by field name
 * (with `_id`, `_createdAt`, `_updatedAt`, and `_raw` keyed by `fieldId`).
 */
export function formatTableRows(fields, rows, values, people = []) {
  const fieldById = new Map((fields ?? []).map((f) => [f.id, f]));
  const optionLookup = new Map((fields ?? []).map((f) => [f.id, optionMaps(f).byId]));
  const { byId: personById } = peopleMaps(people);

  const cellsByRow = new Map();
  for (const cell of values ?? []) {
    let map = cellsByRow.get(cell.rowId);
    if (!map) {
      map = new Map();
      cellsByRow.set(cell.rowId, map);
    }
    map.set(cell.fieldId, cell.value);
  }

  return (rows ?? []).map((row) => {
    const rowCells = cellsByRow.get(row.id) ?? new Map();
    const raw = {};
    const doc = {
      _id: row.id,
      _createdAt: row.insertedAt ?? row.createdAt ?? null,
      _updatedAt: row.updatedAt ?? null,
      _raw: raw,
    };

    for (const field of fields ?? []) {
      const value = rowCells.has(field.id) ? rowCells.get(field.id) : null;
      raw[field.id] = value;

      if (value === null || value === undefined) {
        doc[field.name] = field.type === "boolean" ? false : field.type === "multi_select" || field.type === "person" || field.type === "file" || field.type === "relation" ? [] : null;
        continue;
      }

      switch (field.type) {
        case "number": {
          const parsed = Number(value);
          doc[field.name] = Number.isFinite(parsed) ? parsed : value;
          break;
        }
        case "boolean":
          doc[field.name] = Boolean(value);
          break;
        case "select":
        case "status": {
          const opt = optionLookup.get(field.id)?.get(value);
          doc[field.name] = opt ? opt.name : value;
          break;
        }
        case "multi_select": {
          const opts = optionLookup.get(field.id);
          doc[field.name] = Array.isArray(value)
            ? value.map((id) => opts?.get(id)?.name ?? id)
            : [];
          break;
        }
        case "person":
          doc[field.name] = Array.isArray(value)
            ? value.map((id) => personById.get(id) ?? { id, name: id })
            : [];
          break;
        case "file":
          doc[field.name] = Array.isArray(value) ? value.map(String) : [];
          break;
        case "created_by":
          doc[field.name] = typeof value === "string" ? (personById.get(value) ?? { id: value, name: value }) : null;
          break;
        case "unique_id":
          doc[field.name] =
            typeof value === "object" && value !== null
              ? `${value.prefix ? `${value.prefix}-` : ""}${value.number ?? ""}`
              : value;
          break;
        case "rollup":
          doc[field.name] = typeof value === "object" && value !== null && "value" in value ? value.value : value;
          break;
        default:
          doc[field.name] = value;
          break;
      }
    }

    // Preserve title fallback from row.text if title cell wasn't in `values`
    const titleField = (fields ?? []).find((f) => f.type === "title");
    if (titleField && (doc[titleField.name] === null || doc[titleField.name] === undefined) && typeof row.text === "string" && row.text !== "") {
      doc[titleField.name] = row.text;
    }

    // Guard against clobbering reserved metadata if a field is literally named `_id`
    doc._id = row.id;
    doc._raw = raw;
    return doc;
  });
}

function findField(fields, nameOrId) {
  if (!nameOrId || typeof nameOrId !== "string") return null;
  return (
    (fields ?? []).find((f) => f.id === nameOrId) ??
    (fields ?? []).find((f) => f.name === nameOrId) ??
    (fields ?? []).find((f) => f.name.toLowerCase() === nameOrId.toLowerCase()) ??
    null
  );
}

function resolveOptionId(field, rawValue) {
  if (rawValue === null || rawValue === undefined || rawValue === "") return null;
  const { byId, byName } = optionMaps(field);
  const str = String(rawValue);
  if (byId.has(str)) return str;
  const match = byName.get(str.toLowerCase());
  if (match) return match.id;
  throw new Error(`Unknown option "${str}" for field "${field.name}"`);
}

function resolvePersonId(rawValue, people) {
  const { byId, byEmailOrName } = peopleMaps(people);
  const key = typeof rawValue === "object" && rawValue !== null && "id" in rawValue ? String(rawValue.id) : String(rawValue);
  if (byId.has(key)) return key;
  const match = byEmailOrName.get(key.toLowerCase());
  return match ? match.id : key;
}

/**
 * Translates an ergonomic filter (allowing `{ field: "Status", operator: "equals", value: "Done" }`
 * or standard `{ fieldId, operator, value }`) into the backend `TableFilter` format.
 */
export function resolveTableFilter(filter, fields, people = []) {
  if (!filter || typeof filter !== "object" || Object.keys(filter).length === 0) return {};

  if (Array.isArray(filter.conditions)) {
    return {
      operator: filter.operator === "or" ? "or" : "and",
      conditions: filter.conditions.map((child) => resolveTableFilter(child, fields, people)),
    };
  }

  const ref = typeof filter.fieldId === "string" ? filter.fieldId : filter.field;
  const field = findField(fields, ref);
  if (!field) {
    throw new Error(`Unknown table field "${String(ref ?? "")}" in filter`);
  }

  let value = filter.value;
  if (value !== undefined && value !== null) {
    if (field.type === "select" || field.type === "status") {
      value = Array.isArray(value)
        ? value.map((v) => resolveOptionId(field, v))
        : resolveOptionId(field, value);
    } else if (field.type === "multi_select") {
      value = Array.isArray(value)
        ? value.map((v) => resolveOptionId(field, v))
        : resolveOptionId(field, value);
    } else if (field.type === "person" || field.type === "created_by") {
      value = Array.isArray(value)
        ? value.map((v) => resolvePersonId(v, people))
        : resolvePersonId(value, people);
    } else if (field.type === "number" && typeof value === "number") {
      value = String(value);
    }
  }

  const out = { fieldId: field.id, operator: String(filter.operator || "equals") };
  if (value !== undefined) out.value = value;
  return out;
}

/**
 * Translates an ergonomic `orderBy` array (allowing `{ field: "Points", direction: "desc" }`)
 * into the backend `TableOrder[]` format.
 */
export function resolveTableOrderBy(orderBy, fields) {
  if (!Array.isArray(orderBy) || orderBy.length === 0) return undefined;
  return orderBy.map((entry) => {
    const ref = typeof entry?.fieldId === "string" ? entry.fieldId : entry?.field;
    const field = findField(fields, ref);
    if (!field) {
      throw new Error(`Unknown table field "${String(ref ?? "")}" in orderBy`);
    }
    return {
      fieldId: field.id,
      direction: entry.direction === "desc" ? "desc" : "asc",
      nulls: entry.nulls === "first" ? "first" : "last",
    };
  });
}

/**
 * Converts a `{ [fieldNameOrId]: value }` object into typed `{ field, value }` writes ready for
 * `tableService.setCell` / `tableService.setRelation`.
 */
export function resolveRowValues(doc, fields, people = []) {
  if (!doc || typeof doc !== "object" || Array.isArray(doc)) return [];
  const writes = [];

  for (const [key, rawValue] of Object.entries(doc)) {
    const field = findField(fields, key);
    if (!field) {
      throw new Error(`Unknown table field "${key}"`);
    }
    if (field.type === "created_time" || field.type === "last_edited_time" || field.type === "created_by" || field.type === "unique_id" || field.type === "rollup") {
      throw new Error(`Field "${field.name}" is read-only`);
    }

    let value;
    if (rawValue === null || rawValue === undefined) {
      value = field.type === "boolean" ? false : field.type === "multi_select" || field.type === "person" || field.type === "file" || field.type === "relation" ? [] : null;
    } else {
      switch (field.type) {
        case "title":
        case "text":
          value = String(rawValue) || null;
          break;
        case "number":
          value = rawValue === "" ? null : String(rawValue);
          break;
        case "boolean":
          value = Boolean(rawValue);
          break;
        case "select":
        case "status":
          value = resolveOptionId(field, rawValue);
          break;
        case "multi_select":
          if (!Array.isArray(rawValue)) throw new Error(`Field "${field.name}" expects an array of option names or ids`);
          value = rawValue.map((v) => resolveOptionId(field, v)).filter(Boolean);
          break;
        case "person":
          if (!Array.isArray(rawValue)) throw new Error(`Field "${field.name}" expects an array of user ids`);
          value = rawValue.map((v) => resolvePersonId(v, people)).filter(Boolean);
          break;
        case "file":
          if (!Array.isArray(rawValue)) throw new Error(`Field "${field.name}" expects an array of file ids`);
          value = rawValue.map(String).filter(Boolean);
          break;
        case "relation":
          if (!Array.isArray(rawValue)) throw new Error(`Field "${field.name}" expects an array of row ids`);
          value = rawValue.map(String).filter(Boolean);
          break;
        case "datetime":
          if (typeof rawValue === "number" && Number.isFinite(rawValue)) {
            value = Math.trunc(rawValue);
          } else if (typeof rawValue === "string") {
            const parsed = /^\d{4}-\d{2}-\d{2}$/.test(rawValue)
              ? Date.parse(`${rawValue}T00:00:00Z`)
              : Date.parse(rawValue);
            if (Number.isNaN(parsed)) throw new Error(`Field "${field.name}" expects a Unix epoch ms number or ISO date string`);
            value = parsed;
          } else {
            throw new Error(`Field "${field.name}" expects a Unix epoch ms number or ISO date string`);
          }
          break;
        default:
          value = rawValue;
          break;
      }
    }

    writes.push({ field, value });
  }

  return writes;
}
