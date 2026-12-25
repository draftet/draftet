import React from "react";
import { appIcons } from "../icons";
import { colorAttributes } from "../colors.mjs";
import { tokenizePlainTextUrls } from "../conversationHelpers.mjs";
import { formatDateCellDisplay } from "../datePicker.mjs";
import type { TableCellValue, TableField, TableGroupBucket, TableRow, TableSyncResponse } from "../services";
import {
  beforeRowIdForBoardDrop,
  groupRowsForBoard,
  pickBoardGroupField,
  reorderGroupKeys,
  type GalleryCardSize,
} from "../tableLayouts.mjs";
import { AppIcon } from "./AppIcon";
import { PageIcon } from "./PageIcon";

type TablePerson = TableSyncResponse["people"][number];
type TableActor = TableSyncResponse["actors"][number];

export type SharedLayoutProps = {
  table: TableSyncResponse;
  rows: readonly TableRow[];
  cellMap: ReadonlyMap<string, TableCellValue>;
  visibleFields: readonly TableField[];
  titleField: TableField | null | undefined;
  canEditTable: boolean;
  canEditRow: (rowId: string) => boolean;
  pending: boolean;
  onOpenRow: (rowId: string) => void;
  onCreateRow: (initialCells?: Array<{ fieldId: string; value: unknown }>, title?: string) => Promise<void>;
  onSetCell: (rowId: string, fieldId: string, value: unknown) => Promise<void>;
  hasMore: boolean;
  loadingMore: boolean;
  onLoadMore: () => void;
};

export function rowTitleText(
  row: TableRow,
  cellMap: ReadonlyMap<string, TableCellValue>,
  titleField: TableField | null | undefined,
): string {
  if (titleField) {
    const val = cellMap.get(`${row.id}:${titleField.id}`)?.value;
    if (typeof val === "string" && val.trim() !== "") return val;
  }
  return row.text || "";
}

function formatShortDate(raw: unknown): string {
  if (!raw) return "";
  if (typeof raw === "string") {
    const dt = new Date(raw);
    if (Number.isNaN(dt.getTime())) return raw;
    return dt.toLocaleDateString(undefined, { month: "short", day: "numeric" });
  }
  if (typeof raw === "object" && raw !== null && "start" in raw) {
    const obj = raw as { start?: unknown; end?: unknown };
    const fmt = (s: unknown) => {
      if (typeof s !== "string" || !s) return "";
      const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(s);
      if (!m) return s;
      const dt = new Date(Date.UTC(Number(m[1]), Number(m[2]) - 1, Number(m[3])));
      return dt.toLocaleDateString(undefined, { month: "short", day: "numeric", timeZone: "UTC" });
    };
    const start = fmt(obj.start);
    const end = fmt(obj.end);
    return start && end && end !== start ? `${start} → ${end}` : start;
  }
  return "";
}

function formatNumber(raw: unknown, config: Record<string, unknown>): string {
  const n = typeof raw === "number" ? raw : Number(raw);
  if (!Number.isFinite(n)) return String(raw ?? "");
  const format = typeof config.format === "string" ? config.format : "number";
  const precision = typeof config.precision === "number" ? config.precision : undefined;
  if (format === "percent") {
    return `${(n * 100).toFixed(precision ?? 0)}%`;
  }
  if (format === "currency") {
    const currency = typeof config.currency === "string" ? config.currency : "USD";
    try {
      return new Intl.NumberFormat(undefined, { style: "currency", currency, maximumFractionDigits: precision ?? 2 }).format(n);
    } catch {
      return `${currency} ${n}`;
    }
  }
  return precision !== undefined ? n.toFixed(precision) : String(n);
}

export function RowPropertyValue({
  field,
  value,
  peopleById,
  actorsById,
  compact = false,
}: {
  field: TableField;
  value: unknown;
  peopleById: ReadonlyMap<string, TablePerson>;
  actorsById: ReadonlyMap<string, TableActor>;
  compact?: boolean;
}) {
  if (field.type === "boolean") {
    const checked = value === true;
    return (
      <span className="table-layout-bool" data-checked={checked ? "true" : undefined}>
        <span className="table-layout-bool-box">{checked ? "✓" : ""}</span>
        <span>{field.name}</span>
      </span>
    );
  }

  if (value === null || value === undefined || value === "") return null;

  if (field.type === "select" || field.type === "status") {
    const opt = (field.options ?? []).find((o) => o.id === value);
    if (!opt) return null;
    return (
      <span className="table-option-pill" {...colorAttributes(opt.color || "gray")}>
        {opt.name}
      </span>
    );
  }

  if (field.type === "multi_select" && Array.isArray(value)) {
    const opts = value
      .map((id) => (field.options ?? []).find((o) => o.id === id))
      .filter((o): o is NonNullable<typeof o> => Boolean(o));
    if (opts.length === 0) return null;
    return (
      <span className="table-layout-pills">
        {opts.map((opt) => (
          <span key={opt.id} className="table-option-pill" {...colorAttributes(opt.color || "gray")}>
            {opt.name}
          </span>
        ))}
      </span>
    );
  }

  if (field.type === "person" && Array.isArray(value)) {
    const names = value
      .map((id) => {
        if (typeof id !== "string") return null;
        const p = peopleById.get(id);
        const a = actorsById.get(id);
        return p?.name || a?.name || null;
      })
      .filter((n): n is string => Boolean(n));
    if (names.length === 0) return null;
    return <span className="table-layout-muted">{names.join(", ")}</span>;
  }

  if (field.type === "file" && Array.isArray(value)) {
    const ids = value.filter((id): id is string => typeof id === "string" && id.length > 0);
    if (ids.length === 0) return null;
    return <span className="table-layout-muted">{ids.length === 1 ? "1 file" : `${ids.length} files`}</span>;
  }

  if (field.type === "created_by" && typeof value === "string") {
    const p = peopleById.get(value);
    const a = actorsById.get(value);
    const label = p?.name || a?.name;
    return label ? <span className="table-layout-muted">{label}</span> : null;
  }

  if (field.type === "datetime") {
    const text =
      typeof value === "number"
        ? formatDateCellDisplay(value, field.config ?? {})
        : formatShortDate(value);
    return text ? <span className="table-layout-muted">{text}</span> : null;
  }

  if (field.type === "created_time" || field.type === "last_edited_time") {
    const text = formatShortDate(value);
    return text ? <span className="table-layout-muted">{text}</span> : null;
  }

  if (field.type === "number") {
    const text = formatNumber(value, field.config ?? {});
    return (
      <span className="table-layout-muted">
        {compact ? text : `${field.name}: ${text}`}
      </span>
    );
  }

  if (field.type === "unique_id") {
    const prefix = typeof field.config?.prefix === "string" && field.config.prefix ? `${field.config.prefix}-` : "";
    return <span className="table-layout-mono">{`${prefix}${String(value)}`}</span>;
  }

  if (field.type === "relation" && Array.isArray(value)) {
    if (value.length === 0) return null;
    return <span className="table-layout-muted">{`${value.length} linked`}</span>;
  }

  if (field.type === "rollup") {
    const display = Array.isArray(value)
      ? value.map((item) => String(item ?? "")).filter(Boolean).join(", ")
      : typeof value === "object" && value !== null
        ? JSON.stringify(value)
        : String(value);
    return display ? <span className="table-layout-muted">{display}</span> : null;
  }

  const text = String(value);
  const parts = tokenizePlainTextUrls(text);
  const hasLinks = parts.some((p) => p.kind === "link");
  if (!hasLinks) return <span className="table-layout-text">{text}</span>;
  return (
    <span className="table-layout-text">
      {parts.map((part, idx) =>
        part.kind === "link" ? (
          <a
            key={idx}
            href={part.href}
            className="table-cell-link"
            target="_blank"
            rel="noopener noreferrer"
            onClick={(event) => event.stopPropagation()}
          >
            {part.label}
          </a>
        ) : (
          <React.Fragment key={idx}>{part.value}</React.Fragment>
        ),
      )}
    </span>
  );
}

export function rowAccentColor(
  row: TableRow,
  cellMap: ReadonlyMap<string, TableCellValue>,
  fields: readonly TableField[],
): string | null {
  const colorField = fields.find((f) => f.type === "status") ?? fields.find((f) => f.type === "select");
  if (!colorField) return null;
  const val = cellMap.get(`${row.id}:${colorField.id}`)?.value;
  if (typeof val !== "string") return null;
  const opt = (colorField.options ?? []).find((o) => o.id === val);
  return opt?.color || null;
}

function LoadMoreFooter({ hasMore, loadingMore, onLoadMore }: { hasMore: boolean; loadingMore: boolean; onLoadMore: () => void }) {
  if (!hasMore) return null;
  return (
    <div className="table-layout-load-more">
      <button type="button" disabled={loadingMore} onClick={onLoadMore}>
        {loadingMore ? "Loading…" : "Load more rows"}
      </button>
    </div>
  );
}

/** Board (Kanban) view: columns grouped by Status, Select, Checkbox, or Person with drag-and-drop. */
export function BoardTableView({
  table,
  rows,
  cellMap,
  visibleFields,
  titleField,
  canEditTable,
  canEditRow,
  pending,
  onOpenRow,
  onCreateRow,
  onSetCell,
  hasMore,
  loadingMore,
  onLoadMore,
  groupByFieldId,
  hideEmptyGroups,
  groupOrder = [],
  canReorderRows = false,
  onMoveCard,
  onReorderGroups,
}: SharedLayoutProps & {
  groupByFieldId: string | null;
  hideEmptyGroups: boolean;
  groupOrder?: readonly string[];
  canReorderRows?: boolean;
  onMoveCard?: (
    rowId: string,
    groupFieldId: string,
    nextGroupValue: unknown,
    groupChanged: boolean,
    beforeRowId: string | null | undefined,
  ) => Promise<void>;
  onReorderGroups?: (nextOrder: string[]) => Promise<void>;
}) {
  const groupField = React.useMemo(
    () => pickBoardGroupField(table.fields, groupByFieldId),
    [table.fields, groupByFieldId],
  );
  const peopleById = React.useMemo(() => new Map((table.people ?? []).map((p) => [p.id, p])), [table.people]);
  const actorsById = React.useMemo(() => new Map((table.actors ?? []).map((a) => [a.id, a])), [table.actors]);
  const allGroups = React.useMemo(
    () => groupRowsForBoard(rows, cellMap, groupField, table.people ?? [], false, groupOrder),
    [rows, cellMap, groupField, table.people, groupOrder],
  );
  const groups = React.useMemo(
    () => (hideEmptyGroups ? allGroups.filter((g) => g.rows.length > 0) : allGroups),
    [allGroups, hideEmptyGroups],
  );
  const allRowIds = React.useMemo(() => rows.map((r) => r.id), [rows]);
  const cardFields = React.useMemo(
    () => visibleFields.filter((f) => f.type !== "title" && f.id !== groupField?.id),
    [visibleFields, groupField?.id],
  );

  const [draggedCard, setDraggedCard] = React.useState<{ rowId: string; fromGroupKey: string } | null>(null);
  const [cardDropTarget, setCardDropTarget] = React.useState<{
    groupKey: string;
    rowId: string | null;
    position: "before" | "after";
  } | null>(null);
  const [draggedGroupKey, setDraggedGroupKey] = React.useState<string | null>(null);
  const [groupDropTarget, setGroupDropTarget] = React.useState<{
    groupKey: string;
    position: "before" | "after";
  } | null>(null);
  const [addingGroupKey, setAddingGroupKey] = React.useState<string | null>(null);
  const [draftTitle, setDraftTitle] = React.useState("");
  const [creating, setCreating] = React.useState(false);

  const canReorderColumns = canEditTable && Boolean(onReorderGroups) && !pending;

  if (!groupField) {
    return (
      <div className="table-layout-empty">
        Add a <strong>Status</strong>, <strong>Select</strong>, <strong>Checkbox</strong>, or <strong>Person</strong> column to group this board.
      </div>
    );
  }

  function clearDragState() {
    setDraggedCard(null);
    setCardDropTarget(null);
    setDraggedGroupKey(null);
    setGroupDropTarget(null);
  }

  function commitCardDrop(
    targetGroup: (typeof groups)[number],
    targetRowId: string | null,
    position: "before" | "after",
  ) {
    if (!draggedCard || !groupField) return;
    const { rowId, fromGroupKey } = draggedCard;
    clearDragState();
    if (!canEditRow(rowId) || pending) return;
    const groupChanged = fromGroupKey !== targetGroup.key;
    const beforeRowId = canReorderRows
      ? beforeRowIdForBoardDrop(
          allRowIds,
          targetGroup.rows.map((r) => r.id),
          rowId,
          targetRowId,
          position,
        )
      : undefined;
    if (!groupChanged && beforeRowId === undefined) return;
    if (onMoveCard) {
      void onMoveCard(rowId, groupField.id, targetGroup.cellValue, groupChanged, beforeRowId);
    } else if (groupChanged) {
      void onSetCell(rowId, groupField.id, targetGroup.cellValue);
    }
  }

  function commitColumnDrop(targetGroupKey: string, position: "before" | "after") {
    if (!draggedGroupKey || !onReorderGroups || !canEditTable || pending) {
      clearDragState();
      return;
    }
    const nextOrder = reorderGroupKeys(
      allGroups.map((g) => g.key),
      draggedGroupKey,
      targetGroupKey,
      position,
    );
    clearDragState();
    if (nextOrder) void onReorderGroups(nextOrder);
  }

  async function submitNewCard(groupCellValue: unknown) {
    const title = draftTitle.trim();
    if (!title || creating || !groupField) return;
    setCreating(true);
    try {
      const cells = groupCellValue !== null && groupCellValue !== undefined
        ? [{ fieldId: groupField.id, value: groupCellValue }]
        : [];
      await onCreateRow(cells, title);
      setDraftTitle("");
      setAddingGroupKey(null);
    } finally {
      setCreating(false);
    }
  }

  return (
    <div className="board-view">
      <div className="board-view-columns">
        {groups.map((group) => {
          const isColumnDropActive =
            Boolean(draggedCard) &&
            cardDropTarget?.groupKey === group.key &&
            cardDropTarget.rowId === null;
          const columnDropSide =
            draggedGroupKey && groupDropTarget?.groupKey === group.key ? groupDropTarget.position : undefined;

          return (
            <section
              key={group.key}
              className="board-column"
              data-drop-active={isColumnDropActive ? "true" : undefined}
              data-column-dragging={draggedGroupKey === group.key ? "true" : undefined}
              data-column-drop={columnDropSide}
              onDragOver={(event) => {
                if (draggedGroupKey) {
                  if (draggedGroupKey === group.key || !canReorderColumns) return;
                  event.preventDefault();
                  event.dataTransfer.dropEffect = "move";
                  const rect = event.currentTarget.getBoundingClientRect();
                  const position: "before" | "after" =
                    event.clientX < rect.left + rect.width / 2 ? "before" : "after";
                  if (groupDropTarget?.groupKey !== group.key || groupDropTarget.position !== position) {
                    setGroupDropTarget({ groupKey: group.key, position });
                  }
                  return;
                }
                if (!draggedCard || !canEditRow(draggedCard.rowId) || pending) return;
                event.preventDefault();
                event.dataTransfer.dropEffect = "move";
                if (cardDropTarget?.groupKey !== group.key || cardDropTarget.rowId !== null) {
                  setCardDropTarget({ groupKey: group.key, rowId: null, position: "after" });
                }
              }}
              onDragLeave={(event) => {
                if (!event.currentTarget.contains(event.relatedTarget as Node | null)) {
                  setCardDropTarget((cur) => (cur?.groupKey === group.key ? null : cur));
                  setGroupDropTarget((cur) => (cur?.groupKey === group.key ? null : cur));
                }
              }}
              onDrop={(event) => {
                event.preventDefault();
                if (draggedGroupKey) {
                  const pos =
                    groupDropTarget?.groupKey === group.key ? groupDropTarget.position : "after";
                  commitColumnDrop(group.key, pos);
                  return;
                }
                if (draggedCard) {
                  commitCardDrop(group, null, "after");
                }
              }}
            >
              <header
                className="board-column-header"
                draggable={canReorderColumns}
                data-draggable={canReorderColumns ? "true" : undefined}
                onDragStart={(event) => {
                  if (!canReorderColumns) return;
                  event.stopPropagation();
                  setDraggedCard(null);
                  setCardDropTarget(null);
                  setDraggedGroupKey(group.key);
                  event.dataTransfer.effectAllowed = "move";
                  event.dataTransfer.setData("application/x-draftet-board-column", group.key);
                }}
                onDragEnd={clearDragState}
              >
                {canReorderColumns && (
                  <span className="board-column-drag-handle" aria-hidden="true">
                    <AppIcon icon={appIcons.grip} size={13} />
                  </span>
                )}
                <span className="table-option-pill" {...colorAttributes(group.color)}>
                  {group.label}
                </span>
                <span className="board-column-count">{group.rows.length}</span>
              </header>

              <div className="board-column-cards">
                {group.rows.map((row) => {
                  const title = rowTitleText(row, cellMap, titleField);
                  const editable = canEditRow(row.id) && !pending;
                  const cardDropPos =
                    draggedCard &&
                    cardDropTarget?.groupKey === group.key &&
                    cardDropTarget.rowId === row.id
                      ? cardDropTarget.position
                      : undefined;
                  return (
                    <article
                      key={row.id}
                      className="board-card"
                      draggable={editable}
                      data-dragging={draggedCard?.rowId === row.id ? "true" : undefined}
                      data-drop-position={cardDropPos}
                      onDragStart={(event) => {
                        if (!editable) return;
                        event.stopPropagation();
                        setDraggedGroupKey(null);
                        setGroupDropTarget(null);
                        setDraggedCard({ rowId: row.id, fromGroupKey: group.key });
                        event.dataTransfer.effectAllowed = "move";
                        event.dataTransfer.setData("application/x-draftet-board-card", row.id);
                      }}
                      onDragOver={(event) => {
                        if (!draggedCard || draggedCard.rowId === row.id || !canEditRow(draggedCard.rowId) || pending) {
                          return;
                        }
                        event.preventDefault();
                        event.stopPropagation();
                        event.dataTransfer.dropEffect = "move";
                        if (!canReorderRows) {
                          if (cardDropTarget?.groupKey !== group.key || cardDropTarget.rowId !== null) {
                            setCardDropTarget({ groupKey: group.key, rowId: null, position: "after" });
                          }
                          return;
                        }
                        const rect = event.currentTarget.getBoundingClientRect();
                        const position: "before" | "after" =
                          event.clientY < rect.top + rect.height / 2 ? "before" : "after";
                        if (
                          cardDropTarget?.groupKey !== group.key ||
                          cardDropTarget.rowId !== row.id ||
                          cardDropTarget.position !== position
                        ) {
                          setCardDropTarget({ groupKey: group.key, rowId: row.id, position });
                        }
                      }}
                      onDrop={(event) => {
                        if (!draggedCard) return;
                        event.preventDefault();
                        event.stopPropagation();
                        if (!canReorderRows) {
                          commitCardDrop(group, null, "after");
                          return;
                        }
                        const rect = event.currentTarget.getBoundingClientRect();
                        const position: "before" | "after" =
                          event.clientY < rect.top + rect.height / 2 ? "before" : "after";
                        commitCardDrop(group, row.id, position);
                      }}
                      onDragEnd={clearDragState}
                      onClick={() => onOpenRow(row.id)}
                    >
                      <div className="board-card-title">
                        <PageIcon value={row.properties.icon} size={14} />
                        <span className={title ? undefined : "table-layout-untitled"}>{title || "Untitled"}</span>
                      </div>
                      {cardFields.length > 0 && (
                        <div className="board-card-props">
                          {cardFields.map((field) => {
                            const cell = cellMap.get(`${row.id}:${field.id}`);
                            if (field.type !== "boolean" && (!cell || cell.value === null || cell.value === undefined || cell.value === "")) return null;
                            return (
                              <div key={field.id} className="board-card-prop">
                                <RowPropertyValue
                                  field={field}
                                  value={cell?.value ?? false}
                                  peopleById={peopleById}
                                  actorsById={actorsById}
                                />
                              </div>
                            );
                          })}
                        </div>
                      )}
                    </article>
                  );
                })}

                {canEditTable && (
                  addingGroupKey === group.key ? (
                    <form
                      className="board-card-new-form"
                      onSubmit={(event) => {
                        event.preventDefault();
                        void submitNewCard(group.cellValue);
                      }}
                    >
                      <input
                        autoFocus
                        placeholder="New card title…"
                        aria-label={`New card in ${group.label}`}
                        value={draftTitle}
                        disabled={creating || pending}
                        onChange={(event) => setDraftTitle(event.currentTarget.value)}
                        onKeyDown={(event) => {
                          if (event.key === "Escape") {
                            setAddingGroupKey(null);
                            setDraftTitle("");
                          }
                        }}
                      />
                      <div className="board-card-new-actions">
                        <button type="submit" disabled={creating || pending || !draftTitle.trim()}>
                          Add
                        </button>
                        <button
                          type="button"
                          disabled={creating}
                          onClick={() => {
                            setAddingGroupKey(null);
                            setDraftTitle("");
                          }}
                        >
                          Cancel
                        </button>
                      </div>
                    </form>
                  ) : (
                    <button
                      type="button"
                      className="board-column-add"
                      disabled={pending}
                      onClick={() => {
                        setAddingGroupKey(group.key);
                        setDraftTitle("");
                      }}
                    >
                      <AppIcon icon={appIcons.plus} size={14} />
                      <span>New</span>
                    </button>
                  )
                )}
              </div>
            </section>
          );
        })}
      </div>
      <LoadMoreFooter hasMore={hasMore} loadingMore={loadingMore} onLoadMore={onLoadMore} />
    </div>
  );
}

/** List view: compact single-line rows with optional backend-grouped collapsible sections. */
export function ListTableView({
  table,
  rows,
  cellMap,
  visibleFields,
  titleField,
  canEditTable,
  pending,
  onOpenRow,
  onCreateRow,
  hasMore,
  loadingMore,
  onLoadMore,
  groupByFieldId = null,
  groups = null,
  loadingGroupKey = null,
  onLoadMoreGroup,
}: SharedLayoutProps & {
  groupByFieldId?: string | null;
  groups?: readonly TableGroupBucket[] | null;
  loadingGroupKey?: string | null;
  onLoadMoreGroup?: (groupKey: string) => void;
}) {
  const peopleById = React.useMemo(() => new Map((table.people ?? []).map((p) => [p.id, p])), [table.people]);
  const actorsById = React.useMemo(() => new Map((table.actors ?? []).map((a) => [a.id, a])), [table.actors]);
  const extraFields = React.useMemo(
    () => visibleFields.filter((f) => f.type !== "title" && f.id !== groupByFieldId),
    [visibleFields, groupByFieldId],
  );
  const [addingKey, setAddingKey] = React.useState<string | null>(null);
  const [draftTitle, setDraftTitle] = React.useState("");
  const [creating, setCreating] = React.useState(false);
  const [collapsed, setCollapsed] = React.useState<Record<string, boolean>>({});

  async function submitNewRow(initialCells: Array<{ fieldId: string; value: unknown }> = []) {
    const title = draftTitle.trim();
    if (!title || creating) return;
    setCreating(true);
    try {
      await onCreateRow(initialCells, title);
      setDraftTitle("");
      setAddingKey(null);
    } finally {
      setCreating(false);
    }
  }

  function renderRow(row: TableRow) {
    const title = rowTitleText(row, cellMap, titleField);
    return (
      <button
        key={row.id}
        type="button"
        className="list-view-row"
        role="listitem"
        onClick={() => onOpenRow(row.id)}
      >
        <span className="list-view-title">
          <PageIcon value={row.properties.icon} size={15} />
          <span className={title ? undefined : "table-layout-untitled"}>{title || "Untitled"}</span>
        </span>
        {extraFields.length > 0 && (
          <span className="list-view-props">
            {extraFields.map((field) => {
              const cell = cellMap.get(`${row.id}:${field.id}`);
              if (field.type !== "boolean" && (!cell || cell.value === null || cell.value === undefined || cell.value === "")) return null;
              return (
                <RowPropertyValue
                  key={field.id}
                  field={field}
                  value={cell?.value ?? false}
                  peopleById={peopleById}
                  actorsById={actorsById}
                  compact
                />
              );
            })}
          </span>
        )}
      </button>
    );
  }

  if (groups && groupByFieldId) {
    return (
      <div className="list-view list-view-grouped">
        {groups.length === 0 ? (
          <div className="table-layout-empty">No matching groups.</div>
        ) : (
          groups.map((group) => {
            const isCollapsed = Boolean(collapsed[group.key]);
            const initialCells =
              group.cellValue !== null && group.cellValue !== undefined
                ? [{ fieldId: groupByFieldId, value: group.cellValue }]
                : [];
            return (
              <section key={group.key} className="table-group-section">
                <header className="table-group-header">
                  <button
                    type="button"
                    className="table-group-toggle"
                    aria-expanded={!isCollapsed}
                    onClick={() => setCollapsed((cur) => ({ ...cur, [group.key]: !cur[group.key] }))}
                  >
                    <AppIcon icon={isCollapsed ? appIcons.chevronRight : appIcons.chevronDown} size={14} />
                    <span className="table-option-pill" {...colorAttributes(group.color || "gray")}>
                      {group.label}
                    </span>
                    <span className="table-group-count">{group.totalCount}</span>
                  </button>
                </header>
                {!isCollapsed && (
                  <div className="list-view-rows" role="list">
                    {group.rows.map((row) => renderRow(row))}
                    {group.page.hasMore && onLoadMoreGroup && (
                      <button
                        type="button"
                        className="table-group-load-more"
                        disabled={loadingGroupKey === group.key}
                        onClick={() => onLoadMoreGroup(group.key)}
                      >
                        {loadingGroupKey === group.key
                          ? "Loading…"
                          : `Load more (${Math.max(0, group.totalCount - group.rows.length)} remaining)`}
                      </button>
                    )}
                    {canEditTable && (
                      addingKey === group.key ? (
                        <form
                          className="list-view-new-form"
                          onSubmit={(event) => {
                            event.preventDefault();
                            void submitNewRow(initialCells);
                          }}
                        >
                          <input
                            autoFocus
                            placeholder={`New in ${group.label}…`}
                            aria-label={`New row in ${group.label}`}
                            value={draftTitle}
                            disabled={creating || pending}
                            onChange={(event) => setDraftTitle(event.currentTarget.value)}
                            onKeyDown={(event) => {
                              if (event.key === "Escape") {
                                setAddingKey(null);
                                setDraftTitle("");
                              }
                            }}
                          />
                          <button type="submit" disabled={creating || pending || !draftTitle.trim()}>Add</button>
                          <button type="button" disabled={creating} onClick={() => { setAddingKey(null); setDraftTitle(""); }}>Cancel</button>
                        </form>
                      ) : (
                        <button
                          type="button"
                          className="list-view-add"
                          disabled={pending}
                          onClick={() => { setAddingKey(group.key); setDraftTitle(""); }}
                        >
                          <AppIcon icon={appIcons.plus} size={14} />
                          <span>New</span>
                        </button>
                      )
                    )}
                  </div>
                )}
              </section>
            );
          })
        )}
      </div>
    );
  }

  return (
    <div className="list-view">
      {rows.length === 0 && addingKey !== "__root__" ? (
        <div className="table-layout-empty">No matching rows.</div>
      ) : (
        <div className="list-view-rows" role="list">
          {rows.map((row) => renderRow(row))}
        </div>
      )}

      {canEditTable && (
        addingKey === "__root__" ? (
          <form
            className="list-view-new-form"
            onSubmit={(event) => {
              event.preventDefault();
              void submitNewRow();
            }}
          >
            <input
              autoFocus
              placeholder="New row title…"
              aria-label="New row title"
              value={draftTitle}
              disabled={creating || pending}
              onChange={(event) => setDraftTitle(event.currentTarget.value)}
              onKeyDown={(event) => {
                if (event.key === "Escape") {
                  setAddingKey(null);
                  setDraftTitle("");
                }
              }}
            />
            <button type="submit" disabled={creating || pending || !draftTitle.trim()}>
              Add
            </button>
            <button
              type="button"
              disabled={creating}
              onClick={() => {
                setAddingKey(null);
                setDraftTitle("");
              }}
            >
              Cancel
            </button>
          </form>
        ) : (
          <button
            type="button"
            className="list-view-add"
            disabled={pending}
            onClick={() => {
              setAddingKey("__root__");
              setDraftTitle("");
            }}
          >
            <AppIcon icon={appIcons.plus} size={14} />
            <span>New</span>
          </button>
        )
      )}

      <LoadMoreFooter hasMore={hasMore} loadingMore={loadingMore} onLoadMore={onLoadMore} />
    </div>
  );
}

/** Gallery view: responsive card grid with Small / Medium / Large card sizes and property previews. */
export function GalleryTableView({
  table,
  rows,
  cellMap,
  visibleFields,
  titleField,
  canEditTable,
  pending,
  onOpenRow,
  onCreateRow,
  hasMore,
  loadingMore,
  onLoadMore,
  cardSize,
}: SharedLayoutProps & { cardSize: GalleryCardSize }) {
  const peopleById = React.useMemo(() => new Map((table.people ?? []).map((p) => [p.id, p])), [table.people]);
  const actorsById = React.useMemo(() => new Map((table.actors ?? []).map((a) => [a.id, a])), [table.actors]);
  const cardFields = React.useMemo(() => visibleFields.filter((f) => f.type !== "title"), [visibleFields]);
  const [adding, setAdding] = React.useState(false);
  const [draftTitle, setDraftTitle] = React.useState("");
  const [creating, setCreating] = React.useState(false);

  async function submitNewCard() {
    const title = draftTitle.trim();
    if (!title || creating) return;
    setCreating(true);
    try {
      await onCreateRow([], title);
      setDraftTitle("");
      setAdding(false);
    } finally {
      setCreating(false);
    }
  }

  return (
    <div className="gallery-view">
      <div className="gallery-grid" data-size={cardSize}>
        {rows.map((row) => {
          const title = rowTitleText(row, cellMap, titleField);
          const accent = rowAccentColor(row, cellMap, table.fields);
          const previewTextField = table.fields.find((f) => f.type === "text");
          const previewText = previewTextField ? cellMap.get(`${row.id}:${previewTextField.id}`)?.value : null;
          return (
            <article
              key={row.id}
              className="gallery-card"
              role="button"
              tabIndex={0}
              onClick={() => onOpenRow(row.id)}
              onKeyDown={(event) => {
                if (event.key === "Enter" || event.key === " ") {
                  event.preventDefault();
                  onOpenRow(row.id);
                }
              }}
            >
              <div className="gallery-card-preview" {...colorAttributes(accent)}>
                {typeof previewText === "string" && previewText.trim() ? (
                  <p className="gallery-card-snippet">{previewText}</p>
                ) : (
                  <span className="gallery-card-preview-icon">
                    <PageIcon value={row.properties.icon} size={26} />
                  </span>
                )}
              </div>
              <div className="gallery-card-body">
                <div className="gallery-card-title">
                  <PageIcon value={row.properties.icon} size={14} />
                  <span className={title ? undefined : "table-layout-untitled"}>{title || "Untitled"}</span>
                </div>
                {cardFields.length > 0 && (
                  <div className="gallery-card-props">
                    {cardFields.map((field) => {
                      const cell = cellMap.get(`${row.id}:${field.id}`);
                      if (field.type !== "boolean" && (!cell || cell.value === null || cell.value === undefined || cell.value === "")) return null;
                      return (
                        <div key={field.id} className="gallery-card-prop">
                          <RowPropertyValue
                            field={field}
                            value={cell?.value ?? false}
                            peopleById={peopleById}
                            actorsById={actorsById}
                          />
                        </div>
                      );
                    })}
                  </div>
                )}
              </div>
            </article>
          );
        })}

        {canEditTable && (
          adding ? (
            <form
              className="gallery-card gallery-card-new-form"
              onSubmit={(event) => {
                event.preventDefault();
                void submitNewCard();
              }}
            >
              <input
                autoFocus
                placeholder="New item title…"
                aria-label="New gallery item title"
                value={draftTitle}
                disabled={creating || pending}
                onChange={(event) => setDraftTitle(event.currentTarget.value)}
                onKeyDown={(event) => {
                  if (event.key === "Escape") {
                    setAdding(false);
                    setDraftTitle("");
                  }
                }}
              />
              <div className="board-card-new-actions">
                <button type="submit" disabled={creating || pending || !draftTitle.trim()}>
                  Add
                </button>
                <button
                  type="button"
                  disabled={creating}
                  onClick={() => {
                    setAdding(false);
                    setDraftTitle("");
                  }}
                >
                  Cancel
                </button>
              </div>
            </form>
          ) : (
            <button
              type="button"
              className="gallery-card gallery-card-add"
              disabled={pending}
              onClick={() => {
                setAdding(true);
                setDraftTitle("");
              }}
            >
              <AppIcon icon={appIcons.plus} size={18} />
              <span>New</span>
            </button>
          )
        )}
      </div>

      <LoadMoreFooter hasMore={hasMore} loadingMore={loadingMore} onLoadMore={onLoadMore} />
    </div>
  );
}
