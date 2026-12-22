import React from "react";
import { appIcons } from "../../icons";
import { usageService, type WorkspaceUsageBreakdown } from "../../services";
import { AppIcon } from "../AppIcon";
import { message } from "./shared";

const MB = 1024 * 1024;

function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) return "0 B";
  const units = ["B", "KB", "MB", "GB", "TB"];
  let value = bytes;
  let idx = 0;
  while (value >= 1024 && idx < units.length - 1) {
    value /= 1024;
    idx += 1;
  }
  const decimals = idx === 0 ? 0 : value >= 100 ? 0 : value >= 10 ? 1 : 2;
  return `${value.toFixed(decimals)} ${units[idx]}`;
}

function formatPercent(part: number, total: number): string {
  if (total <= 0 || part <= 0) return "0%";
  const pct = (part / total) * 100;
  return pct < 1 ? "<1%" : `${Math.round(pct)}%`;
}

type StorageSegmentTone = "blue" | "green" | "purple" | "orange" | "yellow" | "pink" | "red" | "gray";

interface StorageSegment {
  key: string;
  label: string;
  bytes: number;
  tone: StorageSegmentTone;
  detail?: string;
}

function SegmentedStorageCard({
  title,
  used,
  limit,
  segments,
}: {
  title: string;
  used: number;
  limit: number | null;
  segments: StorageSegment[];
}) {
  const denom = limit && limit > 0 ? Math.max(limit, used) : used;
  const pctUsed = limit && limit > 0 ? Math.min(Math.round((used / limit) * 100), 999) : null;
  const visibleSegments = segments.filter((seg) => seg.bytes > 0);

  return (
    <div className="storage-card">
      <div className="storage-card-header">
        <h4>{title}</h4>
        <div className="storage-card-total">
          <strong>{formatBytes(used)}</strong>
          <span className="storage-muted">
            {limit != null ? ` / ${formatBytes(limit)} (${pctUsed}%)` : " · Unlimited"}
          </span>
        </div>
      </div>
      <div className="storage-stacked-track" role="img" aria-label={`${title}: ${formatBytes(used)}`}>
        {denom > 0 && visibleSegments.map((seg) => {
          const widthPct = (seg.bytes / denom) * 100;
          return (
            <div
              key={seg.key}
              className={`storage-seg storage-seg-${seg.tone}`}
              style={{ width: `${Math.max(widthPct, 1.2)}%` }}
              title={`${seg.label}: ${formatBytes(seg.bytes)} (${formatPercent(seg.bytes, used)})`}
            />
          );
        })}
      </div>
      {segments.length > 0 && (
        <div className="storage-legend">
          {segments.map((seg) => (
            <div className={`storage-legend-item ${seg.bytes === 0 ? "storage-legend-empty" : ""}`} key={seg.key}>
              <span className={`storage-dot storage-seg-${seg.tone}`} aria-hidden="true" />
              <span className="storage-legend-label">{seg.label}</span>
              <strong>{formatBytes(seg.bytes)}</strong>
              {used > 0 && seg.bytes > 0 && <span className="storage-muted">({formatPercent(seg.bytes, used)})</span>}
              {seg.detail && <span className="storage-legend-detail">{seg.detail}</span>}
            </div>
          ))}
        </div>
      )}
    </div>
  );
}

type StorageTab = "items" | "files" | "spaces";
type ItemFilter = "all" | "app" | "table" | "page" | "conversation";
type ItemSort = "total" | "db" | "files";

function resourceIcon(type: string) {
  switch (type) {
    case "table": return appIcons.table;
    case "app": return appIcons.window;
    case "conversation": return appIcons.conversation;
    default: return appIcons.page;
  }
}

function resourceBreakdown(item: WorkspaceUsageBreakdown["topSharedResources"][number]): string {
  const dbBytes = item.dbBytes ?? item.bytes;
  const fileBytes = item.fileBytes ?? 0;
  const codeBytes = item.codeBytes ?? 0;
  const parts: string[] = [];

  if (item.type === "app") {
    const tablesBytes = Math.max(dbBytes - codeBytes, 0);
    if (codeBytes > 0) parts.push(`Code ${formatBytes(codeBytes)}`);
    if (tablesBytes > 0) {
      const tableLabel = item.itemCount && item.itemCount > 0
        ? `${item.itemCount} ${item.itemCount === 1 ? "table" : "tables"}`
        : "Tables";
      parts.push(`${tableLabel} ${formatBytes(tablesBytes)}`);
    }
    if (fileBytes > 0) parts.push(`Files ${formatBytes(fileBytes)}`);
    return parts.join(" · ") || `DB ${formatBytes(dbBytes)}`;
  }

  if (item.type === "table" && typeof item.itemCount === "number") {
    parts.push(`${item.itemCount.toLocaleString()} ${item.itemCount === 1 ? "row" : "rows"}`);
  } else if (item.type === "conversation" && typeof item.itemCount === "number") {
    parts.push(`${item.itemCount.toLocaleString()} ${item.itemCount === 1 ? "message" : "messages"}`);
  }

  if (typeof item.deletedCount === "number" && item.deletedCount > 0) {
    parts.push(`${item.deletedCount.toLocaleString()} deleted`);
  }

  if (fileBytes > 0) {
    parts.push(`DB ${formatBytes(dbBytes)}`);
    parts.push(`Files ${formatBytes(fileBytes)}`);
  } else if (parts.length === 0) {
    parts.push(`DB ${formatBytes(dbBytes)}`);
  }

  return parts.join(" · ");
}

function formatHumanUpdatedAt(iso: string | null): string | null {
  if (!iso) return null;
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return null;
  const diffMs = Date.now() - date.getTime();
  const diffMin = Math.floor(diffMs / 60_000);
  if (diffMs >= 0 && diffMin < 1) return "Updated just now";
  if (diffMs >= 0 && diffMin < 60) return `Updated ${diffMin}m ago`;
  const diffHr = Math.floor(diffMin / 60);
  if (diffMs >= 0 && diffHr < 24) return `Updated ${diffHr}h ago`;
  const sameYear = date.getFullYear() === new Date().getFullYear();
  const formatted = date.toLocaleDateString(undefined, sameYear
    ? { month: "short", day: "numeric" }
    : { month: "short", day: "numeric", year: "numeric" });
  return `Updated ${formatted}`;
}

export function StorageSettings({
  workspaceId,
  onNavigate,
  onOpenTrash,
}: {
  workspaceId: string;
  onNavigate?: (resourceId: string) => void;
  onOpenTrash?: () => void;
}) {
  const [usage, setUsage] = React.useState<WorkspaceUsageBreakdown | null>(null);
  const [loading, setLoading] = React.useState(true);
  const [savingCaps, setSavingCaps] = React.useState(false);
  const [tab, setTab] = React.useState<StorageTab>("items");
  const [itemFilter, setItemFilter] = React.useState<ItemFilter>("all");
  const [itemSort, setItemSort] = React.useState<ItemSort>("total");
  const [dbCapMb, setDbCapMb] = React.useState("");
  const [fileCapMb, setFileCapMb] = React.useState("");
  const [error, setError] = React.useState<string | null>(null);
  const [savedNote, setSavedNote] = React.useState<string | null>(null);

  const applyUsage = React.useCallback((loaded: WorkspaceUsageBreakdown) => {
    setUsage(loaded);
    setDbCapMb(loaded.limits.maxPersonalSpaceDbBytes != null ? String(Math.round(loaded.limits.maxPersonalSpaceDbBytes / MB)) : "");
    setFileCapMb(loaded.limits.maxPersonalSpaceFileBytes != null ? String(Math.round(loaded.limits.maxPersonalSpaceFileBytes / MB)) : "");
  }, []);

  React.useEffect(() => {
    setLoading(true);
    setError(null);
    usageService.get(workspaceId)
      .then(applyUsage, (reason) => setError(message(reason)))
      .finally(() => setLoading(false));
  }, [workspaceId, applyUsage]);

  async function saveCaps(event: React.FormEvent) {
    event.preventDefault();
    setSavingCaps(true);
    setError(null);
    setSavedNote(null);
    try {
      const parseCap = (raw: string): number | null => {
        const trimmed = raw.trim();
        if (!trimmed) return null;
        const parsed = Number(trimmed);
        if (!Number.isFinite(parsed) || parsed < 0) {
          throw new Error("Caps must be a non-negative number in MB, or left blank for unlimited.");
        }
        return Math.round(parsed * MB);
      };
      const updated = await usageService.updatePersonalSpaceLimits(workspaceId, {
        maxPersonalSpaceDbBytes: parseCap(dbCapMb),
        maxPersonalSpaceFileBytes: parseCap(fileCapMb),
      });
      applyUsage(updated);
      setSavedNote("Personal space limits updated.");
    } catch (reason) {
      setError(message(reason));
    } finally {
      setSavingCaps(false);
    }
  }

  const deletedDetail = React.useMemo(() => {
    const del = usage?.deletedSummary;
    if (!del) return undefined;
    const parts: string[] = [];
    if (del.blocksCount > 0) parts.push(`${del.blocksCount.toLocaleString()} ${del.blocksCount === 1 ? "block" : "blocks"}`);
    if (del.rowsCount > 0) parts.push(`${del.rowsCount.toLocaleString()} ${del.rowsCount === 1 ? "row" : "rows"}`);
    if (del.messagesCount > 0) parts.push(`${del.messagesCount.toLocaleString()} ${del.messagesCount === 1 ? "message" : "messages"}`);
    return parts.length > 0 ? parts.join(" · ") : undefined;
  }, [usage?.deletedSummary]);

  const dbSegments: StorageSegment[] = usage?.categories
    ? [
        { key: "tables", label: "Tables", bytes: usage.categories.tablesBytes, tone: "blue" },
        { key: "pages", label: "Pages", bytes: usage.categories.pagesBytes, tone: "green" },
        { key: "apps", label: "Apps", bytes: usage.categories.appsBytes, tone: "purple" },
        { key: "messages", label: "Messages", bytes: usage.categories.messagesBytes, tone: "orange" },
        { key: "history", label: "History", bytes: usage.categories.historyBytes, tone: "yellow" },
        { key: "agents", label: "Agents", bytes: usage.categories.agentsBytes, tone: "pink" },
        { key: "deleted", label: "Deleted", bytes: usage.categories.deletedBytes, tone: "red", detail: deletedDetail },
      ]
    : [];

  const fileSegments: StorageSegment[] = usage?.fileBreakdown
    ? [
        { key: "shared", label: "Shared spaces", bytes: usage.fileBreakdown.sharedBytes, tone: "blue" },
        { key: "apps", label: "App uploads", bytes: usage.fileBreakdown.appsBytes, tone: "purple" },
        { key: "private", label: "Private spaces", bytes: usage.fileBreakdown.privateBytes, tone: "gray" },
        {
          key: "unreferenced",
          label: "Unreferenced",
          bytes: usage.fileBreakdown.unreferencedBytes,
          tone: "orange",
          detail: usage.fileBreakdown.unreferencedCount > 0
            ? `${usage.fileBreakdown.unreferencedCount.toLocaleString()} ${usage.fileBreakdown.unreferencedCount === 1 ? "file" : "files"}`
            : undefined,
        },
      ]
    : [];

  const allItems = usage?.topSharedResources ?? [];
  const itemMetric = (item: WorkspaceUsageBreakdown["topSharedResources"][number]) => {
    if (itemSort === "db") return item.dbBytes ?? item.bytes;
    if (itemSort === "files") return item.fileBytes ?? 0;
    return item.bytes;
  };
  const filteredItems = (itemFilter === "all" ? allItems : allItems.filter((item) => item.type === itemFilter))
    .filter((item) => itemSort !== "files" || (item.fileBytes ?? 0) > 0)
    .slice()
    .sort((a, b) => itemMetric(b) - itemMetric(a));
  const maxItemBytes = Math.max(...filteredItems.map(itemMetric), 1);
  const maxFileBytes = Math.max(...(usage?.topSharedFiles ?? []).map((file) => file.byteSize), 1);
  const maxSharedSpaceBytes = Math.max(...(usage?.sharedSpaces ?? []).map((space) => space.totalBytes), 1);
  const maxPersonalSpaceBytes = Math.max(...(usage?.personalSpaces ?? []).map((space) => space.totalBytes), 1);

  const filterOptions: { key: ItemFilter; label: string; count: number }[] = [
    { key: "all", label: "All", count: allItems.length },
    { key: "app", label: "Apps", count: allItems.filter((i) => i.type === "app").length },
    { key: "table", label: "Tables", count: allItems.filter((i) => i.type === "table").length },
    { key: "page", label: "Pages", count: allItems.filter((i) => i.type === "page").length },
    { key: "conversation", label: "Conversations", count: allItems.filter((i) => i.type === "conversation").length },
  ];

  const updatedLabel = formatHumanUpdatedAt(usage?.reconciledAt ?? null);

  return (
    <div className="settings-page">
      <div className="storage-header">
        <div className="storage-title-group">
          <h2>Storage &amp; limits</h2>
          {usage && usage.state !== "active" && (
            <span className={`storage-state-badge storage-state-${usage.state}`}>
              {usage.state === "read_only" ? "Read-only" : "Suspended"}
            </span>
          )}
        </div>
        {updatedLabel && (
          <span className="storage-updated" title={usage?.reconciledAt ? new Date(usage.reconciledAt).toLocaleString() : undefined}>
            {updatedLabel}
          </span>
        )}
      </div>
      {error && <div className="settings-error">{error}</div>}
      {loading && !usage && <section className="settings-detail-section"><p>Loading storage usage…</p></section>}
      {usage && (
        <>
          <section className="settings-detail-section storage-overview-section">
            <SegmentedStorageCard
              title="Database"
              used={usage.dbBytes}
              limit={usage.limits.maxDbBytes}
              segments={usage.canManage ? dbSegments : [{ key: "db", label: "Used", bytes: usage.dbBytes, tone: "blue" }]}
            />
            <SegmentedStorageCard
              title="Files"
              used={usage.fileBytes}
              limit={usage.limits.maxFileBytes}
              segments={usage.canManage ? fileSegments : [{ key: "files", label: "Used", bytes: usage.fileBytes, tone: "blue" }]}
            />
            {onOpenTrash && usage.deletedSummary && (usage.deletedSummary.blocksCount > 0 || usage.deletedSummary.rowsCount > 0 || usage.deletedSummary.messagesCount > 0) && (
              <div className="storage-trash-callout">
                <span>
                  <strong>{formatBytes(usage.deletedSummary.bytes)}</strong> in trash
                  {deletedDetail ? ` (${deletedDetail})` : ""}
                </span>
                <button type="button" className="trash-settings-open" onClick={onOpenTrash}>
                  <AppIcon icon={appIcons.trash} size={14} />
                  <span>Open trash</span>
                </button>
              </div>
            )}
          </section>

          {usage.canManage ? (
            <>
              <div className="storage-tabs" role="tablist" aria-label="Storage breakdown">
                <button type="button" role="tab" aria-selected={tab === "items"} data-active={tab === "items"} onClick={() => setTab("items")}>
                  Largest items ({allItems.length})
                </button>
                <button type="button" role="tab" aria-selected={tab === "files"} data-active={tab === "files"} onClick={() => setTab("files")}>
                  Largest files ({usage.topSharedFiles.length})
                </button>
                <button type="button" role="tab" aria-selected={tab === "spaces"} data-active={tab === "spaces"} onClick={() => setTab("spaces")}>
                  Spaces &amp; members
                </button>
              </div>

              {tab === "items" && (
                <section className="settings-detail-section">
                  <div className="storage-controls-row">
                    <div className="storage-filter-row">
                      {filterOptions.map((opt) => (opt.key === "all" || opt.count > 0) && (
                        <button
                          key={opt.key}
                          type="button"
                          className="storage-filter-pill"
                          data-active={itemFilter === opt.key}
                          onClick={() => setItemFilter(opt.key)}
                        >
                          {opt.label} <span>{opt.count}</span>
                        </button>
                      ))}
                    </div>
                    <div className="storage-sort-group" role="group" aria-label="Sort items by">
                      {(["total", "db", "files"] as ItemSort[]).map((mode) => (
                        <button
                          key={mode}
                          type="button"
                          data-active={itemSort === mode}
                          onClick={() => setItemSort(mode)}
                        >
                          {mode === "total" ? "Total" : mode === "db" ? "Database" : "Files"}
                        </button>
                      ))}
                    </div>
                  </div>
                  {filteredItems.length === 0 ? (
                    <p className="storage-muted">
                      {itemSort === "files" ? "No shared items with files in this filter." : "No shared items in this category yet."}
                    </p>
                  ) : (
                    <div className="storage-item-list">
                      {filteredItems.map((item) => {
                        const metric = itemMetric(item);
                        const dbBytes = item.dbBytes ?? item.bytes;
                        const fileBytes = item.fileBytes ?? 0;
                        const dbPct = itemSort === "files" ? 0 : Math.max((dbBytes / maxItemBytes) * 100, dbBytes > 0 ? 1.5 : 0);
                        const filePct = itemSort === "db" ? 0 : Math.max((fileBytes / maxItemBytes) * 100, fileBytes > 0 ? 1.5 : 0);
                        const clickable = Boolean(onNavigate);
                        return (
                          <button
                            key={item.id}
                            type="button"
                            className="storage-item-row"
                            disabled={!clickable}
                            onClick={() => onNavigate?.(item.id)}
                          >
                            <span className="storage-item-icon" aria-hidden="true">
                              <AppIcon icon={resourceIcon(item.type)} size={15} />
                            </span>
                            <span className="storage-item-main">
                              <span className="storage-item-title">
                                <span className="storage-name">{item.name}</span>
                                <span className="storage-space-tag">{item.spaceName}</span>
                              </span>
                              <span className="storage-item-sub">
                                <span className="storage-muted">{resourceBreakdown(item)}</span>
                                <span className="storage-inline-bar" aria-hidden="true">
                                  {dbPct > 0 && <span className="storage-seg-blue" style={{ width: `${dbPct}%` }} />}
                                  {filePct > 0 && <span className="storage-seg-purple" style={{ width: `${filePct}%` }} />}
                                </span>
                              </span>
                            </span>
                            <strong className="storage-item-size">{formatBytes(metric)}</strong>
                            {clickable && (
                              <span className="storage-item-chevron" aria-hidden="true">
                                <AppIcon icon={appIcons.chevronRight} size={14} />
                              </span>
                            )}
                          </button>
                        );
                      })}
                    </div>
                  )}
                </section>
              )}

              {tab === "files" && (
                <section className="settings-detail-section">
                  {usage.topSharedFiles.length === 0 ? (
                    <p className="storage-muted">No files in shared spaces yet.</p>
                  ) : (
                    <div className="storage-item-list">
                      {usage.topSharedFiles.map((file) => {
                        const ratio = Math.max((file.byteSize / maxFileBytes) * 100, 2);
                        const targetId = file.usedIn?.id ?? null;
                        const canOpenTarget = Boolean(targetId && onNavigate);
                        const usageLabel = file.usedIn
                          ? file.usedIn.type === "emoji"
                            ? `Emoji ${file.usedIn.name}`
                            : file.usedIn.type === "avatar"
                              ? `Avatar · ${file.usedIn.name}`
                              : file.usedIn.type === "history"
                                ? "Referenced in page history"
                                : `Used in ${file.usedIn.type}: ${file.usedIn.name}`
                          : "Unreferenced";

                        return (
                          <div key={file.id} className="storage-file-row">
                            <span className="storage-item-icon" aria-hidden="true">
                              <AppIcon icon={appIcons.image} size={15} />
                            </span>
                            <div className="storage-item-main">
                              <div className="storage-item-title">
                                <span className="storage-name">{file.filename}</span>
                                {file.spaceName && <span className="storage-space-tag">{file.spaceName}</span>}
                                {file.status === "unreferenced" && <span className="storage-unreferenced-badge">Unreferenced</span>}
                              </div>
                              <div className="storage-item-sub">
                                {canOpenTarget ? (
                                  <button
                                    type="button"
                                    className="storage-link-button"
                                    onClick={() => targetId && onNavigate?.(targetId)}
                                  >
                                    {usageLabel}
                                  </button>
                                ) : (
                                  <span className="storage-muted">{usageLabel}</span>
                                )}
                                <span className="storage-inline-bar" aria-hidden="true">
                                  <span className="storage-seg-purple" style={{ width: `${ratio}%` }} />
                                </span>
                              </div>
                            </div>
                            <strong className="storage-item-size">{formatBytes(file.byteSize)}</strong>
                          </div>
                        );
                      })}
                    </div>
                  )}
                  {usage.fileBreakdown && usage.fileBreakdown.privateBytes > 0 && (
                    <small className="storage-footnote">
                      {formatBytes(usage.fileBreakdown.privateBytes)} in private spaces — see Spaces &amp; members.
                    </small>
                  )}
                </section>
              )}

              {tab === "spaces" && (
                <>
                  {usage.sharedSpaces.length > 0 && (
                    <section className="settings-detail-section">
                      <h4>Shared spaces</h4>
                      <div className="storage-space-list">
                        {usage.sharedSpaces.map((space) => {
                          const ratio = Math.max((space.totalBytes / maxSharedSpaceBytes) * 100, space.totalBytes > 0 ? 2 : 0);
                          return (
                            <div className="storage-space-row" key={space.spaceId}>
                              <div className="storage-space-top">
                                <span className="storage-name">{space.name}</span>
                                <strong>{formatBytes(space.totalBytes)}</strong>
                              </div>
                              <div className="storage-space-meta">
                                <span>DB {formatBytes(space.dbBytes)} · Files {formatBytes(space.fileBytes)}</span>
                              </div>
                              <div className="storage-meter-track" aria-hidden="true">
                                <div className="storage-meter-fill storage-seg-blue" style={{ width: `${ratio}%` }} />
                              </div>
                            </div>
                          );
                        })}
                      </div>
                    </section>
                  )}

                  {usage.personalSpaces.length > 0 && (
                    <section className="settings-detail-section">
                      <h4>Private spaces</h4>
                      <p>Aggregate totals per member. Private titles and files are never shown.</p>
                      <div className="storage-space-list">
                        {usage.personalSpaces.map((space) => {
                          const ratio = Math.max((space.totalBytes / maxPersonalSpaceBytes) * 100, space.totalBytes > 0 ? 2 : 0);
                          return (
                            <div className="storage-space-row" key={space.spaceId}>
                              <div className="storage-space-top">
                                <span className="storage-name">
                                  {space.ownerName}
                                  {space.ownerEmail && <small className="storage-muted"> ({space.ownerEmail})</small>}
                                </span>
                                <strong>{formatBytes(space.totalBytes)}</strong>
                              </div>
                              <div className="storage-space-meta">
                                <span>DB {formatBytes(space.dbBytes)} · Files {formatBytes(space.fileBytes)}</span>
                              </div>
                              <div className="storage-meter-track" aria-hidden="true">
                                <div className="storage-meter-fill storage-seg-gray" style={{ width: `${ratio}%` }} />
                              </div>
                            </div>
                          );
                        })}
                      </div>
                    </section>
                  )}

                  <form className="settings-detail-section" onSubmit={(event) => void saveCaps(event)}>
                    <h4>Personal space caps</h4>
                    <p>Limit how much database or file storage any member's private space can use. Leave blank for unlimited.</p>
                    <div className="settings-field-stack">
                      <div className="settings-field-row">
                        <div className="settings-field-copy">
                          <label htmlFor="storage-cap-db">Database cap <span className="settings-unit">(MB)</span></label>
                          <p>Maximum database storage per personal space.</p>
                        </div>
                        <input
                          id="storage-cap-db"
                          className="settings-compact-input"
                          type="number"
                          min={0}
                          step="any"
                          placeholder="Unlimited"
                          value={dbCapMb}
                          onChange={(event) => setDbCapMb(event.currentTarget.value)}
                        />
                      </div>
                      <div className="settings-field-row">
                        <div className="settings-field-copy">
                          <label htmlFor="storage-cap-files">Files cap <span className="settings-unit">(MB)</span></label>
                          <p>Maximum uploaded files storage per personal space.</p>
                        </div>
                        <input
                          id="storage-cap-files"
                          className="settings-compact-input"
                          type="number"
                          min={0}
                          step="any"
                          placeholder="Unlimited"
                          value={fileCapMb}
                          onChange={(event) => setFileCapMb(event.currentTarget.value)}
                        />
                      </div>
                    </div>
                    {savedNote && <p className="settings-notice">{savedNote}</p>}
                    <div className="settings-footer-actions">
                      <button type="button" disabled={savingCaps} onClick={() => { setDbCapMb(""); setFileCapMb(""); }}>
                        Clear
                      </button>
                      <button className="primary" type="submit" disabled={savingCaps}>
                        {savingCaps ? "Saving…" : "Save caps"}
                      </button>
                    </div>
                  </form>
                </>
              )}
            </>
          ) : (
            usage.personalSpaces.length > 0 && (
              <section className="settings-detail-section">
                <h4>Your private space</h4>
                <div className="storage-space-list">
                  {usage.personalSpaces.map((space) => (
                    <div className="storage-space-row" key={space.spaceId}>
                      <div className="storage-space-top">
                        <span className="storage-name">{space.ownerName}</span>
                        <strong>{formatBytes(space.totalBytes)}</strong>
                      </div>
                      <div className="storage-space-meta">
                        <span>
                          DB {formatBytes(space.dbBytes)}
                          {usage.limits.maxPersonalSpaceDbBytes != null ? ` / ${formatBytes(usage.limits.maxPersonalSpaceDbBytes)}` : ""}
                          {" · "}Files {formatBytes(space.fileBytes)}
                          {usage.limits.maxPersonalSpaceFileBytes != null ? ` / ${formatBytes(usage.limits.maxPersonalSpaceFileBytes)}` : ""}
                        </span>
                      </div>
                    </div>
                  ))}
                </div>
              </section>
            )
          )}
        </>
      )}
    </div>
  );
}
