import React from "react";
import { createPortal } from "react-dom";
import { appIcons } from "../icons";
import { AppIcon } from "./AppIcon";
import type { TableField } from "../services";
import {
  BOARD_GROUPABLE_TYPES,
  DATE_LAYOUT_TYPES,
  normalizeCardSize,
  pickBoardGroupField,
  pickDateField,
  type GalleryCardSize,
  type TableViewType,
} from "../tableLayouts.mjs";
import { buildViewLink, normalizeColumnWidths, normalizeFrozenColumns } from "../tableGrid.mjs";

const LAYOUT_OPTIONS: Array<{ type: TableViewType; label: string; icon: typeof appIcons.table }> = [
  { type: "grid", label: "Table", icon: appIcons.table },
  { type: "board", label: "Board", icon: appIcons.columns },
  { type: "list", label: "List", icon: appIcons.listBox },
  { type: "calendar", label: "Calendar", icon: appIcons.calendar },
  { type: "gallery", label: "Gallery", icon: appIcons.image },
  { type: "timeline", label: "Timeline", icon: appIcons.clock },
  { type: "html", label: "HTML", icon: appIcons.code },
];

type Props = {
  workspaceId: string;
  tableId: string;
  viewId: string;
  anchorRef: React.RefObject<HTMLElement | null>;
  onClose: () => void;
  name: string;
  viewType?: TableViewType;
  viewProperties?: Record<string, unknown>;
  onChangeViewType?: (viewType: TableViewType) => Promise<void>;
  onUpdateViewProperties?: (patch: Record<string, unknown>) => Promise<void>;
  /** Which of the table's fields the view shows as columns. */
  columns: Array<{ field: TableField; visible: boolean }>;
  onToggleColumn: (field: TableField, visible: boolean) => Promise<void>;
  /** Where the view's table shows it: renaming and deleting it there. */
  onRename?: (name: string) => void;
  onDelete?: () => void;
  onOpenIndexes?: () => void;
};

/**
 * Compact anchored popover for a view's presentation settings: rename, layout, layout-specific
 * options (group by, date by, card size), visible columns, index shortcut, and delete.
 */
export function ViewSettings({
  tableId,
  viewId,
  anchorRef,
  onClose,
  name,
  viewType = "grid",
  viewProperties = {},
  onChangeViewType,
  onUpdateViewProperties,
  columns,
  onToggleColumn,
  onRename,
  onDelete,
  onOpenIndexes,
}: Props) {
  const [busy, setBusy] = React.useState(false);
  const [copiedLink, setCopiedLink] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [draftName, setDraftName] = React.useState(name);
  const popoverRef = React.useRef<HTMLDivElement>(null);
  const onCloseRef = React.useRef(onClose);
  onCloseRef.current = onClose;

  React.useEffect(() => setDraftName(name), [name]);

  const [style, setStyle] = React.useState<React.CSSProperties | undefined>(() =>
    typeof window !== "undefined" && window.matchMedia("(max-width: 760px)").matches
      ? undefined
      : { position: "fixed", visibility: "hidden" },
  );

  React.useLayoutEffect(() => {
    const update = () => {
      if (window.matchMedia("(max-width: 760px)").matches) {
        setStyle(undefined);
        return;
      }
      const anchor = anchorRef.current;
      const popover = popoverRef.current;
      if (!anchor || !popover) return;
      const rect = anchor.getBoundingClientRect();
      const popRect = popover.getBoundingClientRect();
      const margin = 8;
      let left = rect.left;
      left = Math.max(margin, Math.min(left, window.innerWidth - popRect.width - margin));
      let top = rect.bottom + 6;
      if (top + popRect.height > window.innerHeight - margin && rect.top - popRect.height - 6 >= margin) {
        top = rect.top - popRect.height - 6;
      }
      setStyle({ position: "fixed", top, left, right: "auto", visibility: "visible" });
    };
    update();
    window.addEventListener("resize", update);
    window.addEventListener("scroll", update, true);
    return () => {
      window.removeEventListener("resize", update);
      window.removeEventListener("scroll", update, true);
    };
  }, [anchorRef, viewType]);

  React.useEffect(() => {
    const onPointerDown = (event: PointerEvent) => {
      const target = event.target as Node;
      if (anchorRef.current?.contains(target) || popoverRef.current?.contains(target)) return;
      onCloseRef.current();
    };
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") onCloseRef.current();
    };
    window.addEventListener("pointerdown", onPointerDown);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("pointerdown", onPointerDown);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [anchorRef]);

  async function run(action: () => Promise<void>) {
    setBusy(true);
    setError(null);
    try {
      await action();
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Saving the view failed");
    } finally {
      setBusy(false);
    }
  }

  const allFields = React.useMemo(() => columns.map((c) => c.field), [columns]);
  const groupableFields = React.useMemo(() => allFields.filter((f) => BOARD_GROUPABLE_TYPES.has(f.type)), [allFields]);
  const dateFields = React.useMemo(() => allFields.filter((f) => DATE_LAYOUT_TYPES.has(f.type)), [allFields]);

  const activeGroupField = pickBoardGroupField(
    allFields,
    typeof viewProperties.groupByFieldId === "string" ? viewProperties.groupByFieldId : null,
  );
  const explicitGroupFieldId =
    typeof viewProperties.groupByFieldId === "string" &&
    groupableFields.some((f) => f.id === viewProperties.groupByFieldId)
      ? viewProperties.groupByFieldId
      : "";
  const hideEmptyGroups = viewProperties.hideEmptyGroups === true;
  const wrapCells = viewProperties.wrapCells === true;
  const frozenColumns = normalizeFrozenColumns(viewProperties.frozenColumns);
  const customColumnWidths = normalizeColumnWidths(viewProperties.columnWidths);
  const hasCustomWidths = Object.keys(customColumnWidths).length > 0;
  const activeDateField = pickDateField(
    allFields,
    typeof viewProperties.dateFieldId === "string" ? viewProperties.dateFieldId : null,
  );
  const endDateOptions = React.useMemo(
    () => allFields.filter((f) => f.type === "datetime" && f.id !== activeDateField?.id),
    [allFields, activeDateField?.id],
  );
  const activeEndDateFieldId =
    typeof viewProperties.endDateFieldId === "string" &&
    endDateOptions.some((f) => f.id === viewProperties.endDateFieldId)
      ? viewProperties.endDateFieldId
      : "";
  const cardSize: GalleryCardSize = normalizeCardSize(viewProperties.cardSize);

  return createPortal(
    <div ref={popoverRef} className="view-settings-popover" role="dialog" aria-label="View settings" style={style}>
      {onRename && (
        <div className="view-settings-section">
          <input
            className="view-settings-name"
            value={draftName}
            disabled={busy}
            aria-label="View name"
            placeholder="View name"
            onChange={(event) => setDraftName(event.currentTarget.value)}
            onBlur={() => { if (draftName.trim() && draftName.trim() !== name) onRename(draftName.trim()); }}
            onKeyDown={(event) => { if (event.key === "Enter") event.currentTarget.blur(); }}
          />
        </div>
      )}

      {error && <p className="view-settings-error" role="alert">{error}</p>}

      {onChangeViewType && (
        <div className="view-settings-section">
          <span className="view-settings-label">Layout</span>
          <div className="view-settings-layout" role="radiogroup" aria-label="View layout">
            {LAYOUT_OPTIONS.map((option) => (
              <button
                key={option.type}
                type="button"
                role="radio"
                aria-checked={viewType === option.type}
                className={viewType === option.type ? "is-active" : undefined}
                disabled={busy}
                onClick={() => {
                  if (viewType === option.type) return;
                  void run(() => onChangeViewType(option.type));
                }}
              >
                <AppIcon icon={option.icon} size={14} />
                <span>{option.label}</span>
              </button>
            ))}
          </div>
        </div>
      )}

      {onUpdateViewProperties && (viewType === "board" || viewType === "grid" || viewType === "list") && groupableFields.length > 0 && (
        <div className="view-settings-section">
          <span className="view-settings-label">Group by</span>
          <select
            className="view-settings-select"
            aria-label="Group rows by"
            value={viewType === "board" ? (activeGroupField?.id ?? "") : explicitGroupFieldId}
            disabled={busy}
            onChange={(event) =>
              void run(() =>
                onUpdateViewProperties({ groupByFieldId: event.currentTarget.value || null, groupOrder: [] }),
              )
            }
          >
            {viewType !== "board" && <option value="">None</option>}
            {groupableFields.map((field) => (
              <option key={field.id} value={field.id}>{field.name}</option>
            ))}
          </select>
          {(viewType === "board" || explicitGroupFieldId !== "") && (
            <label className="view-settings-column-item">
              <input
                type="checkbox"
                checked={hideEmptyGroups}
                disabled={busy}
                onChange={(event) => void run(() => onUpdateViewProperties({ hideEmptyGroups: event.currentTarget.checked }))}
              />
              <span>Hide empty groups</span>
            </label>
          )}
        </div>
      )}

      {onUpdateViewProperties && viewType === "grid" && (
        <div className="view-settings-section">
          <span className="view-settings-label">Grid display</span>
          <label className="view-settings-column-item">
            <input
              type="checkbox"
              checked={wrapCells}
              disabled={busy}
              onChange={(event) => void run(() => onUpdateViewProperties({ wrapCells: event.currentTarget.checked }))}
            />
            <span>Wrap cell text</span>
          </label>
          <span className="view-settings-label">Freeze columns</span>
          <select
            className="view-settings-select"
            aria-label="Freeze columns"
            value={String(frozenColumns)}
            disabled={busy}
            onChange={(event) =>
              void run(() => onUpdateViewProperties({ frozenColumns: Number(event.currentTarget.value) || 0 }))
            }
          >
            <option value="0">None</option>
            <option value="1">1 column</option>
            <option value="2">2 columns</option>
            <option value="3">3 columns</option>
            <option value="4">4 columns</option>
            <option value="5">5 columns</option>
          </select>
          {hasCustomWidths && (
            <button
              type="button"
              className="view-settings-action"
              disabled={busy}
              onClick={() => void run(() => onUpdateViewProperties({ columnWidths: {} }))}
            >
              <span>Reset column widths</span>
            </button>
          )}
        </div>
      )}

      {onUpdateViewProperties && (viewType === "calendar" || viewType === "timeline") && dateFields.length > 0 && (
        <div className="view-settings-section">
          <span className="view-settings-label">Date by</span>
          <select
            className="view-settings-select"
            aria-label="Date field"
            value={activeDateField?.id ?? ""}
            disabled={busy}
            onChange={(event) => {
              const nextDateId = event.currentTarget.value || null;
              const patch: Record<string, unknown> = { dateFieldId: nextDateId };
              if (nextDateId && nextDateId === activeEndDateFieldId) {
                patch.endDateFieldId = null;
              }
              void run(() => onUpdateViewProperties(patch));
            }}
          >
            {dateFields.map((field) => (
              <option key={field.id} value={field.id}>{field.name}</option>
            ))}
          </select>
          {endDateOptions.length > 0 && (
            <>
              <span className="view-settings-label">End date</span>
              <select
                className="view-settings-select"
                aria-label="End date field"
                value={activeEndDateFieldId}
                disabled={busy}
                onChange={(event) =>
                  void run(() => onUpdateViewProperties({ endDateFieldId: event.currentTarget.value || null }))
                }
              >
                <option value="">None</option>
                {endDateOptions.map((field) => (
                  <option key={field.id} value={field.id}>{field.name}</option>
                ))}
              </select>
            </>
          )}
        </div>
      )}

      {onUpdateViewProperties && viewType === "gallery" && (
        <div className="view-settings-section">
          <span className="view-settings-label">Card size</span>
          <div className="view-settings-size-row" role="radiogroup" aria-label="Gallery card size">
            {(["small", "medium", "large"] as const).map((size) => (
              <button
                key={size}
                type="button"
                role="radio"
                aria-checked={cardSize === size}
                className={cardSize === size ? "is-active" : undefined}
                disabled={busy}
                onClick={() => void run(() => onUpdateViewProperties({ cardSize: size }))}
              >
                {size === "small" ? "Small" : size === "medium" ? "Medium" : "Large"}
              </button>
            ))}
          </div>
        </div>
      )}

      <div className="view-settings-section">
        <span className="view-settings-label">Columns</span>
        <div className="view-settings-columns">
          {columns.map(({ field: column, visible }) => (
            <label key={column.id} className="view-settings-column-item">
              <input type="checkbox" checked={visible} disabled={busy} onChange={(event) => void run(() => onToggleColumn(column, event.currentTarget.checked))} />
              <span>{column.name}</span>
            </label>
          ))}
        </div>
      </div>

      <div className="view-settings-actions">
        <button
          type="button"
          className="view-settings-action"
          onClick={() => {
            const url = buildViewLink(window.location.origin, tableId, viewId);
            void navigator.clipboard?.writeText(url).catch(() => undefined);
            setCopiedLink(true);
            window.setTimeout(() => setCopiedLink(false), 1600);
          }}
        >
          <AppIcon icon={copiedLink ? appIcons.check : appIcons.link} size={14} />
          <span>{copiedLink ? "Link copied" : "Copy link to view"}</span>
        </button>
        {onOpenIndexes && (
          <button type="button" className="view-settings-action" onClick={() => { onClose(); onOpenIndexes(); }}>
            <AppIcon icon={appIcons.analytics} size={14} />
            <span>Inspect indexes</span>
          </button>
        )}
        {onDelete && (
          <button type="button" className="view-settings-action is-danger" disabled={busy} onClick={onDelete}>
            <AppIcon icon={appIcons.trash} size={14} />
            <span>Delete view</span>
          </button>
        )}
      </div>
    </div>,
    document.body,
  );
}
