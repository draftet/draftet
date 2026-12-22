import React from "react";
import { appIcons } from "../icons";
import { parseIcon } from "../pageIcon.mjs";
import { errorMessage, trashService, type TrashItem, type TrashSettings } from "../services";
import { AppIcon } from "./AppIcon";
import { PageIcon } from "./PageIcon";
import { Modal } from "./overlays";

type TrashFilter = "all" | "pages" | "rows";

type TrashModalProps = {
  workspaceId: string;
  onClose: () => void;
  onRestored?: (restored: { kind: "block" | "row"; id: string; tableId?: string }) => void;
  onNavigate?: (pageId: string) => void;
};

function itemIcon(item: TrashItem) {
  if (item.icon && parseIcon(item.icon)) {
    return <PageIcon value={item.icon} size={16} />;
  }
  switch (item.blockType) {
    case "table":
      return <AppIcon icon={appIcons.table} size={15} />;
    case "conversation":
      return <AppIcon icon={appIcons.conversation} size={15} />;
    case "agent":
      return <AppIcon icon={appIcons.robot} size={15} />;
    case "app":
      return <AppIcon icon={appIcons.window} size={15} />;
    case "table_row":
      return <AppIcon icon={appIcons.listBox} size={15} />;
    default:
      return <AppIcon icon={appIcons.page} size={15} />;
  }
}

function formatRelativeTime(iso: string | null): string {
  if (!iso) return "";
  const ms = Date.parse(iso);
  if (Number.isNaN(ms)) return "";
  const diffSec = Math.max(0, Math.round((Date.now() - ms) / 1000));
  if (diffSec < 60) return "just now";
  const diffMin = Math.round(diffSec / 60);
  if (diffMin < 60) return `${diffMin}m ago`;
  const diffHr = Math.round(diffMin / 60);
  if (diffHr < 24) return `${diffHr}h ago`;
  const diffDay = Math.round(diffHr / 24);
  if (diffDay < 30) return `${diffDay}d ago`;
  return new Date(ms).toLocaleDateString();
}

function formatExpiry(expiresAt: string | null): string | null {
  if (!expiresAt) return null;
  const ms = Date.parse(expiresAt);
  if (Number.isNaN(ms)) return null;
  const remainingMs = ms - Date.now();
  if (remainingMs <= 0) return "Scheduled for removal";
  const days = Math.ceil(remainingMs / (24 * 60 * 60 * 1000));
  return days === 1 ? "Deletes in 1 day" : `Deletes in ${days} days`;
}

export function TrashModal({
  workspaceId,
  onClose,
  onRestored,
  onNavigate,
}: TrashModalProps) {
  const [query, setQuery] = React.useState("");
  const [kind, setKind] = React.useState<TrashFilter>("all");
  const [items, setItems] = React.useState<readonly TrashItem[]>([]);
  const [settings, setSettings] = React.useState<TrashSettings | null>(null);
  const [loading, setLoading] = React.useState(true);
  const [error, setError] = React.useState<string | null>(null);
  const [busyKey, setBusyKey] = React.useState<string | null>(null);
  const [confirmDeleteKey, setConfirmDeleteKey] = React.useState<string | null>(null);
  const [restoredNotice, setRestoredNotice] = React.useState<{
    title: string;
    targetId: string;
    kind: "block" | "row";
  } | null>(null);

  const load = React.useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const response = await trashService.list(workspaceId, { q: query, kind });
      setItems(response.items);
      setSettings(response.settings);
    } catch (reason) {
      setError(errorMessage(reason));
    } finally {
      setLoading(false);
    }
  }, [workspaceId, query, kind]);

  React.useEffect(() => {
    const timer = window.setTimeout(() => {
      void load();
    }, query ? 150 : 0);
    return () => window.clearTimeout(timer);
  }, [load, query]);

  async function handleRestore(item: TrashItem) {
    const key = `${item.kind}:${item.id}`;
    setBusyKey(key);
    setError(null);
    setConfirmDeleteKey(null);
    try {
      const res = await trashService.restore(workspaceId, item.kind, item.id);
      setItems((prev) => prev.filter((candidate) => !(candidate.kind === item.kind && candidate.id === item.id)));
      const targetId = item.kind === "row" ? (res.restored.tableId ?? item.tableId ?? item.id) : res.restored.id;
      setRestoredNotice({ title: item.title, targetId, kind: item.kind });
      onRestored?.({ kind: item.kind, id: res.restored.id, tableId: res.restored.tableId ?? item.tableId ?? undefined });
    } catch (reason) {
      setError(errorMessage(reason));
    } finally {
      setBusyKey(null);
    }
  }

  async function handlePermanentDelete(item: TrashItem) {
    const key = `${item.kind}:${item.id}`;
    if (confirmDeleteKey !== key) {
      setConfirmDeleteKey(key);
      return;
    }
    setBusyKey(key);
    setError(null);
    try {
      await trashService.permanentlyDelete(workspaceId, item.kind, item.id);
      setItems((prev) => prev.filter((candidate) => !(candidate.kind === item.kind && candidate.id === item.id)));
      setConfirmDeleteKey(null);
    } catch (reason) {
      setError(errorMessage(reason));
    } finally {
      setBusyKey(null);
    }
  }

  const retentionLabel = settings
    ? settings.retentionDays === null
      ? "Automatic trash cleanup is turned off."
      : `Items in trash are permanently deleted after ${settings.retentionDays} ${settings.retentionDays === 1 ? "day" : "days"}.`
    : null;

  return (
    <Modal
      backdropClassName="trash-backdrop"
      className="trash-modal"
      aria-label="Trash"
      onClose={onClose}
    >
      <div className="trash-modal-header">
        <div className="trash-modal-title">
          <AppIcon icon={appIcons.trash} size={18} />
          <h2>Trash</h2>
        </div>
        <button type="button" className="trash-modal-close" aria-label="Close" onClick={onClose}>
          <AppIcon icon={appIcons.close} size={16} />
        </button>
      </div>

      {retentionLabel && (
        <div className="trash-retention-banner">
          <span>{retentionLabel}</span>
        </div>
      )}

      <div className="trash-toolbar">
        <label className="trash-search">
          <AppIcon icon={appIcons.search} size={15} />
          <input
            type="search"
            value={query}
            onChange={(event) => setQuery(event.currentTarget.value)}
            placeholder="Search deleted pages and rows…"
            autoFocus
          />
        </label>
        <div className="trash-toolbar-right">
          <div className="trash-filter-tabs" role="tablist" aria-label="Filter trash">
            {(
              [
                { id: "all", label: "All" },
                { id: "pages", label: "Pages" },
                { id: "rows", label: "Rows" },
              ] as const
            ).map((tab) => (
              <button
                key={tab.id}
                type="button"
                role="tab"
                aria-selected={kind === tab.id}
                data-active={kind === tab.id}
                onClick={() => {
                  setKind(tab.id);
                  setConfirmDeleteKey(null);
                }}
              >
                {tab.label}
              </button>
            ))}
          </div>
        </div>
      </div>

      {error && (
        <div className="trash-error" role="alert">
          {error}
        </div>
      )}

      {restoredNotice && (
        <div className="trash-restored-banner" role="status">
          <span>Restored “{restoredNotice.title}”.</span>
          {onNavigate && (
            <button
              type="button"
              className="trash-banner-link"
              onClick={() => {
                onClose();
                onNavigate(restoredNotice.targetId);
              }}
            >
              {restoredNotice.kind === "row" ? "Open table" : "Open"}
            </button>
          )}
        </div>
      )}

      <div className="trash-list">
        {loading && items.length === 0 ? (
          <div className="trash-empty-state">Loading trash…</div>
        ) : items.length === 0 ? (
          <div className="trash-empty-state">
            {query.trim() ? "No matching items in trash." : "Trash is empty."}
          </div>
        ) : (
          items.map((item) => {
            const key = `${item.kind}:${item.id}`;
            const busy = busyKey === key;
            const confirming = confirmDeleteKey === key;
            const location =
              item.kind === "row"
                ? `Row in ${item.tableTitle || "Table"}`
                : item.parentTitle
                  ? `in ${item.parentTitle}`
                  : item.isPersonal
                    ? "Private"
                    : item.spaceName || "Workspace";
            const deletedMeta = [
              item.deletedBy ? `Deleted by ${item.deletedBy.name}` : "Deleted",
              formatRelativeTime(item.deletedAt),
            ]
              .filter(Boolean)
              .join(" ");
            const expiry = formatExpiry(item.expiresAt);

            return (
              <div key={key} className="trash-row">
                <span className="trash-row-icon" aria-hidden="true">
                  {itemIcon(item)}
                </span>
                <div className="trash-row-body">
                  <div className="trash-row-title-line">
                    <span className="trash-row-title">{item.title}</span>
                    <span className="trash-row-location">{location}</span>
                  </div>
                  <div className="trash-row-meta">
                    <span>{deletedMeta}</span>
                    {expiry && <span>· {expiry}</span>}
                  </div>
                </div>
                <div className="trash-row-actions">
                  {item.canRestore && !confirming && (
                    <button
                      type="button"
                      className="trash-action-btn"
                      disabled={busy}
                      onClick={() => void handleRestore(item)}
                      title="Restore"
                    >
                      <AppIcon icon={appIcons.undo} size={14} />
                      <span>Restore</span>
                    </button>
                  )}
                  {item.canDelete && (
                    <>
                      {confirming && (
                        <button
                          type="button"
                          className="trash-action-btn"
                          disabled={busy}
                          onClick={() => setConfirmDeleteKey(null)}
                        >
                          Cancel
                        </button>
                      )}
                      <button
                        type="button"
                        className={confirming ? "trash-action-btn is-danger-solid" : "trash-action-btn is-danger"}
                        disabled={busy}
                        onClick={() => void handlePermanentDelete(item)}
                        title="Delete permanently"
                      >
                        <AppIcon icon={appIcons.trash} size={14} />
                        <span>{busy ? "Deleting…" : confirming ? "Delete forever" : "Delete"}</span>
                      </button>
                    </>
                  )}
                </div>
              </div>
            );
          })
        )}
      </div>
    </Modal>
  );
}
