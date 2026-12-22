// Pure helpers for table grid polish, deep links, keyboard navigation, clipboard TSV, and virtualization.

export const MIN_COLUMN_WIDTH = 80;
export const MAX_COLUMN_WIDTH = 800;
export const DEFAULT_COLUMN_WIDTH = 170;
export const DEFAULT_TITLE_COLUMN_WIDTH = 240;
export const ROW_GUTTER_WIDTH = 68;
export const SELECTION_COLUMN_WIDTH = ROW_GUTTER_WIDTH;
export const ADD_FIELD_COLUMN_WIDTH = 36;

/** Reads `?view=<id>` from a URL search string. */
export function viewIdFromSearch(search) {
  if (!search) return null;
  const value = new URLSearchParams(search).get("view")?.trim() ?? "";
  return value.length > 0 ? value : null;
}

/** Builds a direct deep link to a specific view tab on a table page. */
export function buildViewLink(origin, pageId, viewId) {
  const base = String(origin || "").replace(/\/+$/, "");
  const params = new URLSearchParams({ view: viewId });
  return `${base}/p/${encodeURIComponent(pageId)}?${params.toString()}`;
}

export function clampColumnWidth(value) {
  const n = Math.round(Number(value));
  if (!Number.isFinite(n)) return DEFAULT_COLUMN_WIDTH;
  return Math.max(MIN_COLUMN_WIDTH, Math.min(MAX_COLUMN_WIDTH, n));
}

export function normalizeColumnWidths(raw) {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return {};
  const out = {};
  for (const [key, val] of Object.entries(raw)) {
    if (typeof val === "number" && Number.isFinite(val)) {
      out[key] = clampColumnWidth(val);
    }
  }
  return out;
}

export function normalizeFrozenColumns(raw) {
  const n = Math.round(Number(raw ?? 0));
  if (!Number.isFinite(n) || n < 0) return 0;
  return Math.min(5, n);
}

/** Resolves width in px for a field given custom per-view widths. */
export function fieldWidthPx(field, columnWidths) {
  const custom = columnWidths?.[field.id];
  if (typeof custom === "number" && Number.isFinite(custom)) {
    return clampColumnWidth(custom);
  }
  if (field.type === "title") return DEFAULT_TITLE_COLUMN_WIDTH;
  if (field.type === "boolean") return 110;
  if (field.type === "unique_id") return 110;
  return DEFAULT_COLUMN_WIDTH;
}

/**
 * Computes column pixel widths and sticky left offsets for frozen columns.
 * When `frozenCount > 0` or custom widths are set, columns use explicit px widths so sticky
 * offsets stay pixel-exact while scrolling horizontally.
 */
export function computeGridColumnLayout(fields, columnWidths, frozenCount, { hasGutter = false, hasSelection = false, hasAddField = false } = {}) {
  const gutter = hasGutter || hasSelection;
  const frozen = Math.min(normalizeFrozenColumns(frozenCount), fields.length);
  const hasCustomWidths = fields.some((f) => typeof columnWidths?.[f.id] === "number");
  const useExplicitPx = frozen > 0 || hasCustomWidths || fields.length > 10;

  const widths = fields.map((f) => fieldWidthPx(f, columnWidths));
  const stickyLeft = new Array(fields.length).fill(null);

  let cursor = gutter ? ROW_GUTTER_WIDTH : 0;
  for (let i = 0; i < frozen; i += 1) {
    stickyLeft[i] = cursor;
    cursor += widths[i];
  }

  const parts = [];
  if (gutter) parts.push(`${ROW_GUTTER_WIDTH}px`);
  for (let i = 0; i < fields.length; i += 1) {
    if (useExplicitPx) {
      parts.push(`${widths[i]}px`);
    } else {
      parts.push(`minmax(${Math.min(widths[i], 140)}px, 1fr)`);
    }
  }
  if (hasAddField) parts.push(`${ADD_FIELD_COLUMN_WIDTH}px`);

  return {
    frozenCount: frozen,
    useExplicitPx,
    widths,
    stickyLeft,
    totalFrozenWidth: cursor,
    gridTemplateColumns: parts.join(" "),
  };
}

/** Normalizes an anchor/focus cell coordinate pair into an inclusive bounding rectangle. */
export function normalizeCellRange(anchor, focus) {
  if (!anchor && !focus) return null;
  const a = anchor ?? focus;
  const b = focus ?? anchor;
  return {
    minRow: Math.min(a.rowIndex, b.rowIndex),
    maxRow: Math.max(a.rowIndex, b.rowIndex),
    minCol: Math.min(a.colIndex, b.colIndex),
    maxCol: Math.max(a.colIndex, b.colIndex),
  };
}

export function isCellInRange(range, rowIndex, colIndex) {
  if (!range) return false;
  return (
    rowIndex >= range.minRow &&
    rowIndex <= range.maxRow &&
    colIndex >= range.minCol &&
    colIndex <= range.maxCol
  );
}

/** Computes the next grid cell coordinate for spreadsheet-style keyboard navigation. */
export function nextGridCell(pos, key, shiftKey, rowCount, colCount) {
  if (rowCount <= 0 || colCount <= 0) return null;
  const curRow = Math.max(0, Math.min(rowCount - 1, pos.rowIndex));
  const curCol = Math.max(0, Math.min(colCount - 1, pos.colIndex));

  switch (key) {
    case "ArrowUp":
      return { rowIndex: Math.max(0, curRow - 1), colIndex: curCol };
    case "ArrowDown":
      return { rowIndex: Math.min(rowCount - 1, curRow + 1), colIndex: curCol };
    case "ArrowLeft":
      return { rowIndex: curRow, colIndex: Math.max(0, curCol - 1) };
    case "ArrowRight":
      return { rowIndex: curRow, colIndex: Math.min(colCount - 1, curCol + 1) };
    case "Tab": {
      if (shiftKey) {
        if (curCol > 0) return { rowIndex: curRow, colIndex: curCol - 1 };
        if (curRow > 0) return { rowIndex: curRow - 1, colIndex: colCount - 1 };
        return { rowIndex: curRow, colIndex: curCol };
      }
      if (curCol < colCount - 1) return { rowIndex: curRow, colIndex: curCol + 1 };
      if (curRow < rowCount - 1) return { rowIndex: curRow + 1, colIndex: 0 };
      return { rowIndex: curRow, colIndex: curCol };
    }
    case "Home":
      return { rowIndex: curRow, colIndex: 0 };
    case "End":
      return { rowIndex: curRow, colIndex: colCount - 1 };
    default:
      return null;
  }
}

/** Formats a single cell's value into clean plain text suitable for TSV clipboard export. */
export function serializeCellForCopy(field, cell, { people = [], actors = [], relationTitles = {} } = {}) {
  const val = cell?.value;
  if (field.type === "boolean") return val === true ? "true" : "false";
  if (val === null || val === undefined || val === "") return "";

  if (field.type === "select" || field.type === "status") {
    const opt = (field.options ?? []).find((o) => o.id === val);
    return opt?.name ?? String(val);
  }
  if (field.type === "multi_select" && Array.isArray(val)) {
    const byId = new Map((field.options ?? []).map((o) => [o.id, o.name]));
    return val.map((id) => byId.get(id) ?? String(id)).join(", ");
  }
  if (field.type === "person" && Array.isArray(val)) {
    const byId = new Map([...actors, ...people].map((p) => [p.id, p.name]));
    return val.map((id) => byId.get(id) ?? String(id)).join(", ");
  }
  if (field.type === "created_by") {
    const actor = actors.find((a) => a.id === val) ?? people.find((p) => p.id === val);
    return actor?.name ?? String(val);
  }
  if (field.type === "relation" && Array.isArray(val)) {
    return val.map((id) => relationTitles[id] ?? String(id)).join(", ");
  }
  if (field.type === "datetime") {
    if (typeof val === "number" && Number.isFinite(val)) {
      return new Date(val).toISOString().slice(0, 10);
    }
    if (typeof val === "object" && val !== null && "start" in val) {
      return String(val.start ?? "");
    }
    return String(val);
  }
  if (field.type === "unique_id" && typeof val === "object" && val !== null) {
    return `${val.prefix ? `${val.prefix}-` : ""}${val.number ?? ""}`;
  }
  if (field.type === "rollup" && typeof val === "object" && val !== null) {
    const inner = val.value;
    if (inner === null || inner === undefined) return "";
    return Array.isArray(inner) ? inner.join(", ") : String(inner);
  }
  return String(val);
}

function escapeTsvCell(text) {
  const s = String(text ?? "");
  if (s.includes("\t") || s.includes("\n") || s.includes("\r") || s.includes('"')) {
    return `"${s.replace(/"/g, '""')}"`;
  }
  return s;
}

/** Serializes a rectangular selection of cells into Excel/Sheets-compatible TSV. */
export function serializeRangeToTsv(rows, fields, range, cellMap, context = {}) {
  if (!range) return "";
  const lines = [];
  for (let r = range.minRow; r <= range.maxRow; r += 1) {
    const row = rows[r];
    if (!row) continue;
    const cols = [];
    for (let c = range.minCol; c <= range.maxCol; c += 1) {
      const field = fields[c];
      if (!field) continue;
      const cell = cellMap.get(`${row.id}:${field.id}`);
      cols.push(escapeTsvCell(serializeCellForCopy(field, cell, context)));
    }
    lines.push(cols.join("\t"));
  }
  return lines.join("\n");
}

/** Parses TSV (including quoted multiline cells) into a 2D string matrix. */
export function parseTsvClipboard(raw) {
  if (typeof raw !== "string" || raw.length === 0) return [];
  const text = raw.replace(/\r\n/g, "\n").replace(/\r/g, "\n");
  const rows = [];
  let row = [];
  let cell = "";
  let inQuotes = false;

  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i];
    if (inQuotes) {
      if (ch === '"') {
        if (text[i + 1] === '"') {
          cell += '"';
          i += 1;
        } else {
          inQuotes = false;
        }
      } else {
        cell += ch;
      }
    } else if (ch === '"' && cell.length === 0) {
      inQuotes = true;
    } else if (ch === "\t") {
      row.push(cell);
      cell = "";
    } else if (ch === "\n") {
      row.push(cell);
      rows.push(row);
      row = [];
      cell = "";
    } else {
      cell += ch;
    }
  }
  if (cell.length > 0 || row.length > 0) {
    row.push(cell);
    rows.push(row);
  }
  // Drop trailing empty line commonly appended by spreadsheets
  if (rows.length > 1 && rows[rows.length - 1].length === 1 && rows[rows.length - 1][0] === "") {
    rows.pop();
  }
  return rows;
}

const READONLY_PASTE_TYPES = new Set([
  "created_time",
  "created_by",
  "last_edited_time",
  "unique_id",
  "rollup",
  "file",
  "relation",
]);

/**
 * Coerces a pasted plain-text string into a wire cell value for `field`.
 * Returns `{ ok: true, value }` or `{ ok: false }` if the field is read-only or value cannot be coerced.
 */
export function coercePastedCellValue(field, rawText, people = []) {
  if (!field || READONLY_PASTE_TYPES.has(field.type)) return { ok: false };
  const trimmed = String(rawText ?? "").trim();

  if (field.type === "title" || field.type === "text") {
    return { ok: true, value: trimmed === "" ? null : rawText };
  }
  if (field.type === "number") {
    if (trimmed === "") return { ok: true, value: null };
    const cleaned = trimmed.replace(/[$,%\s]/g, "");
    if (!/^-?\d+(\.\d+)?$/.test(cleaned)) return { ok: false };
    return { ok: true, value: cleaned };
  }
  if (field.type === "boolean") {
    const lower = trimmed.toLowerCase();
    if (["true", "yes", "1", "✓", "x", "checked"].includes(lower)) return { ok: true, value: true };
    if (["false", "no", "0", "", "unchecked"].includes(lower)) return { ok: true, value: false };
    return { ok: false };
  }
  if (field.type === "select" || field.type === "status") {
    if (trimmed === "") return { ok: true, value: null };
    const lower = trimmed.toLowerCase();
    const match = (field.options ?? []).find(
      (o) => o.id === trimmed || o.name.toLowerCase() === lower,
    );
    return match ? { ok: true, value: match.id } : { ok: false };
  }
  if (field.type === "multi_select") {
    if (trimmed === "") return { ok: true, value: [] };
    const tokens = trimmed.split(",").map((t) => t.trim().toLowerCase()).filter(Boolean);
    const ids = [];
    for (const token of tokens) {
      const match = (field.options ?? []).find(
        (o) => o.id.toLowerCase() === token || o.name.toLowerCase() === token,
      );
      if (match && !ids.includes(match.id)) ids.push(match.id);
    }
    return ids.length > 0 ? { ok: true, value: ids } : { ok: false };
  }
  if (field.type === "person") {
    if (trimmed === "") return { ok: true, value: [] };
    const tokens = trimmed.split(",").map((t) => t.trim().toLowerCase()).filter(Boolean);
    const ids = [];
    for (const token of tokens) {
      const match = (people ?? []).find(
        (p) => p.id.toLowerCase() === token || (p.name && p.name.toLowerCase() === token),
      );
      if (match && !ids.includes(match.id)) ids.push(match.id);
    }
    return ids.length > 0 ? { ok: true, value: ids } : { ok: false };
  }
  if (field.type === "datetime") {
    if (trimmed === "") return { ok: true, value: null };
    const iso = /^(\d{4})-(\d{2})-(\d{2})$/.exec(trimmed);
    if (iso) {
      return { ok: true, value: Date.UTC(Number(iso[1]), Number(iso[2]) - 1, Number(iso[3])) };
    }
    const parsed = Date.parse(trimmed);
    return Number.isFinite(parsed) ? { ok: true, value: parsed } : { ok: false };
  }
  return { ok: false };
}

/**
 * Generic variable-size 1D virtualizer used for non-local row virtualization and horizontal
 * column virtualization. Returns inclusive-exclusive `[start, end)` plus leading/trailing spacer sizes.
 */
export function computeVirtualWindow(scrollPos, viewportSize, itemSizes, overscan = 3) {
  const count = itemSizes.length;
  if (count === 0) {
    return { start: 0, end: 0, padStart: 0, padEnd: 0, totalSize: 0 };
  }

  let totalSize = 0;
  const offsets = new Array(count);
  for (let i = 0; i < count; i += 1) {
    offsets[i] = totalSize;
    totalSize += itemSizes[i];
  }

  if (viewportSize <= 0) {
    return { start: 0, end: count, padStart: 0, padEnd: 0, totalSize };
  }

  const minPos = Math.max(0, scrollPos);
  const maxPos = minPos + viewportSize;

  let start = 0;
  while (start < count && offsets[start] + itemSizes[start] <= minPos) {
    start += 1;
  }
  let end = start;
  while (end < count && offsets[end] < maxPos) {
    end += 1;
  }

  start = Math.max(0, start - overscan);
  end = Math.min(count, Math.max(start + 1, end + overscan));

  const padStart = offsets[start] ?? 0;
  const renderedEndOffset = end < count ? offsets[end] : totalSize;
  const padEnd = Math.max(0, totalSize - renderedEndOffset);

  return { start, end, padStart, padEnd, totalSize };
}
