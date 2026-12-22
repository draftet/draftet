import React from "react";
import type { StoredBlock } from "db-js";
import { Button as AriaButton, ComboBox, Input, Label, ListBox, ListBoxItem, Popover } from "react-aria-components";
import { useAppStore } from "../appStore";
import { hasCapability } from "../authorization";
import { appIcons } from "../icons";
import { parseIcon } from "../pageIcon.mjs";
import { usePageOpening } from "../pageOpening";
import {
  errorMessage,
  fileService,
  tableService,
  type AppDashboard,
  type AppDeployment,
  type AppKey,
  type AppNetworkMode,
  type AppOAuthClient,
  type AppOAuthGrant,
  type AppRunResult,
  type AppShareableTable,
  type AppSharedTable,
} from "../services";
import { AppFrame } from "./AppFrame";
import { AppIcon } from "./AppIcon";
import { DetailDialog } from "./DetailDialog";
import { IconPickerPopover } from "./IconPicker";
import { Modal, TriggerButton } from "./overlays";
import { PageIcon } from "./PageIcon";

type Tab = "tables" | "functions" | "views" | "deployments" | "settings";
type VisibilityFilter = "all" | "public" | "app" | "internal";
type BoundTable = AppDashboard["schema"]["tables"][number];

const VISIBILITY_HELP: Record<"public" | "app" | "internal", string> = {
  public: "Callable everywhere: external OAuth clients, workspace views, other functions, and server keys.",
  app: "Callable inside this workspace (app views & embeds), by other functions, and by server keys.",
  internal: "Callable only by other functions (ctx.runQuery / ctx.runMutation) and server keys.",
};

function slugifyAlias(name: string): string {
  const slug = name
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "_")
    .replace(/^_+|_+$/g, "");
  if (!slug) return "table";
  return /^[a-z_]/.test(slug) ? slug : `t_${slug}`;
}

function tableAccessLabel(table: { hasReadAccess?: boolean; hasWriteAccess?: boolean }): string {
  if (table.hasWriteAccess) return "Read & write";
  if (table.hasReadAccess) return "Read-only";
  return "No access";
}

function orderEntries(entries: readonly string[]): string[] {
  return [...entries].sort((a, b) => {
    if (a === "main") return -1;
    if (b === "main") return 1;
    return a.localeCompare(b);
  });
}

function formatEntryLabel(name: string): string {
  return name
    .replace(/[-_]+/g, " ")
    .replace(/\b\w/g, (c) => c.toUpperCase());
}

function formatRelativeTime(iso: string | null | undefined): string {
  if (!iso) return "—";
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "—";
  const diffMs = Date.now() - date.getTime();
  if (diffMs >= 0) {
    const mins = Math.floor(diffMs / 60_000);
    if (mins < 1) return "Just now";
    if (mins < 60) return `${mins}m ago`;
    const hours = Math.floor(mins / 60);
    if (hours < 24) return `${hours}h ago`;
    const days = Math.floor(hours / 24);
    if (days < 7) return `${days}d ago`;
  }
  const sameYear = date.getFullYear() === new Date().getFullYear();
  return date.toLocaleDateString(
    undefined,
    sameYear
      ? { month: "short", day: "numeric" }
      : { month: "short", day: "numeric", year: "numeric" },
  );
}

function formatExactTime(iso: string | null | undefined): string {
  if (!iso) return "—";
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "—";
  return date.toLocaleString();
}

function formatBytes(bytes?: number): string {
  if (!bytes || !Number.isFinite(bytes) || bytes <= 0) return "—";
  const units = ["B", "KB", "MB", "GB"];
  let value = bytes;
  let idx = 0;
  while (value >= 1024 && idx < units.length - 1) {
    value /= 1024;
    idx += 1;
  }
  const decimals = idx === 0 ? 0 : value >= 100 ? 0 : value >= 10 ? 1 : 2;
  return `${value.toFixed(decimals)} ${units[idx]}`;
}

function parseLines(text: string): string[] {
  return text
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean);
}

function deploymentStatusLabel(d: AppDeployment, isCurrentLive: boolean): string {
  const status = d.status ?? "active";
  if (isCurrentLive) return "Live";
  if (status === "pending" && d.pendingIndexCount) return `Building (${d.pendingIndexCount})`;
  return status[0].toUpperCase() + status.slice(1);
}

/**
 * An app's management page (`Backend.Apps`), using Draftet's native page, tab, table, and dialog
 * primitives. Views themselves are accessed where they're embedded via `/app`, with an on-demand
 * Preview modal here for testing.
 */
export function AppPage({
  block,
  workspaceId,
  canEdit,
  onRenameTitle,
  onUpdateIcon,
}: {
  block: StoredBlock;
  workspaceId: string;
  canEdit: boolean;
  onRenameTitle?: (title: string) => Promise<void>;
  onUpdateIcon?: (icon: string | null) => Promise<void>;
}) {
  const [dashboard, setDashboard] = React.useState<AppDashboard | null>(null);
  const [error, setError] = React.useState<string | null>(null);
  const [tab, setTab] = React.useState<Tab>("tables");
  const [editingTitle, setEditingTitle] = React.useState(false);
  const [titleDraft, setTitleDraft] = React.useState(block.text || "");
  const [copiedId, setCopiedId] = React.useState(false);
  const [showCli, setShowCli] = React.useState(false);
  const [copiedCli, setCopiedCli] = React.useState(false);
  const [previewEntry, setPreviewEntry] = React.useState<string | null>(null);

  const reloadKey = `${block.updatedAt ?? ""}:${JSON.stringify(block.properties)}`;

  const load = React.useCallback(async () => {
    try {
      const next = await tableService.appDashboard(block.id);
      setDashboard(next);
      setError(null);
    } catch (reason) {
      setError(errorMessage(reason));
    }
  }, [block.id]);

  React.useEffect(() => {
    void load();
  }, [load, reloadKey]);

  React.useEffect(() => {
    setTitleDraft(block.text || "");
  }, [block.text]);

  const canManageApps = useAppStore((state) => hasCapability(state.authorization.access.workspace, "manage_apps"));
  const canEditApp = dashboard ? dashboard.canEditApp : (canEdit && canManageApps);
  const canManageApp = dashboard ? dashboard.canManageApp : false;
  const canOpenManage = canEditApp || canManageApp;

  const entries = React.useMemo(() => orderEntries(dashboard?.entries ?? []), [dashboard?.entries]);
  const activeDeployment = dashboard?.deployments.find((d) => (d.status ?? "active") === "active") ?? null;
  const functionsCount = dashboard?.schema.functions.length ?? 0;
  const tablesCount = dashboard?.schema.tables.length ?? 0;
  const deploymentsCount = dashboard?.deployments.length ?? 0;

  const tabs = React.useMemo(() => {
    const list: Array<{ id: Tab; label: string }> = [
      { id: "tables", label: `Tables (${tablesCount})` },
      { id: "functions", label: `Functions (${functionsCount})` },
      { id: "views", label: `Views (${entries.length})` },
      ...(canEditApp ? [{ id: "deployments" as const, label: `Deployments (${deploymentsCount})` }] : []),
      ...(canManageApp ? [{ id: "settings" as const, label: "Settings" }] : []),
    ];
    return list;
  }, [canEditApp, canManageApp, deploymentsCount, entries.length, functionsCount, tablesCount]);

  const activeTab: Tab = tabs.some((item) => item.id === tab) ? tab : "tables";

  const cliSnippet = (
    deploymentsCount > 0
      ? [
          `# 1. Sign in once per workspace`,
          `npx @draftet/app login --url ${window.location.origin}`,
          ``,
          `# 2. Link your existing repo to this app (writes .env.local only)`,
          `npx @draftet/app link --app ${block.id} --url ${window.location.origin}`,
          ``,
          `# 3. Develop and deploy`,
          `npx @draftet/app dev      # watch, typecheck, and deploy`,
          `npx @draftet/app deploy   # production deploy`,
        ]
      : [
          `# 1. Sign in once per workspace`,
          `npx @draftet/app login --url ${window.location.origin}`,
          ``,
          `# 2. Scaffold starter files for this app`,
          `npx @draftet/app init --app ${block.id} --url ${window.location.origin} --template react`,
          ``,
          `# 3. Develop and deploy`,
          `npx @draftet/app dev      # watch, typecheck, and deploy`,
          `npx @draftet/app deploy   # production deploy`,
        ]
  ).join("\n");

  function copyAppId() {
    void navigator.clipboard?.writeText(block.id).then(() => {
      setCopiedId(true);
      window.setTimeout(() => setCopiedId(false), 1600);
    });
  }

  function copyCli() {
    void navigator.clipboard?.writeText(cliSnippet).then(() => {
      setCopiedCli(true);
      window.setTimeout(() => setCopiedCli(false), 1600);
    });
  }

  const appIcon = typeof block.properties.icon === "string" ? block.properties.icon : null;
  const hasAppIcon = Boolean(parseIcon(appIcon));
  const appIconContent = hasAppIcon
    ? <PageIcon value={appIcon} size={26} />
    : <AppIcon icon={appIcons.window} size={20} />;

  if (!dashboard && !error) {
    return <div className="agents-screen"><div className="agents-state">Loading…</div></div>;
  }

  if (dashboard && !canOpenManage) {
    return (
      <div className="agents-screen">
        <div className="agent-profile">
          <div className="app-icon-tile" aria-hidden="true">
            {appIconContent}
          </div>
          <div className="agent-profile-text">
            <h1>{block.text || "Untitled app"}</h1>
            <div className="agent-muted">You don&apos;t have permission to manage this app.</div>
          </div>
        </div>
      </div>
    );
  }

  const previewHtml = previewEntry && dashboard ? (dashboard.ui[previewEntry] ?? "") : "";

  return (
    <div className="agents-screen app-screen">
      <div className="agent-profile">
        {canEditApp && onUpdateIcon ? (
          <IconPickerPopover
            value={appIcon}
            label="App icon"
            onChange={(next) => void onUpdateIcon(next)}
            onUpload={async (file) => {
              const asset = await fileService.uploadImage(workspaceId, block.id, file);
              return `file:${asset.id}`;
            }}
            trigger={
              <TriggerButton
                className="app-icon-tile app-icon-tile-editable"
                aria-label={hasAppIcon ? "Change app icon" : "Add app icon"}
              >
                {appIconContent}
              </TriggerButton>
            }
          />
        ) : (
          <div className="app-icon-tile" aria-hidden="true">
            {appIconContent}
          </div>
        )}
        <div className="agent-profile-text">
          <div className="agent-profile-heading">
            {editingTitle && canEditApp && onRenameTitle ? (
              <form
                className="app-title-form"
                onSubmit={(e) => {
                  e.preventDefault();
                  setEditingTitle(false);
                  void onRenameTitle(titleDraft.trim() || "Untitled app");
                }}
              >
                <input
                  autoFocus
                  aria-label="App title"
                  value={titleDraft}
                  onChange={(e) => setTitleDraft(e.currentTarget.value)}
                  onBlur={() => {
                    setEditingTitle(false);
                    if ((titleDraft.trim() || "Untitled app") !== (block.text || "")) {
                      void onRenameTitle(titleDraft.trim() || "Untitled app");
                    }
                  }}
                />
              </form>
            ) : (
              <h1
                className={canEditApp && onRenameTitle ? "app-title-editable" : undefined}
                onClick={() => canEditApp && onRenameTitle && setEditingTitle(true)}
                title={canEditApp && onRenameTitle ? "Click to rename" : undefined}
              >
                {block.text || "Untitled app"}
              </h1>
            )}
            {activeDeployment && <span className="agent-mode-pill">v{activeDeployment.version}</span>}
          </div>
          <div className="agent-connection">
            <span>
              {tablesCount} {tablesCount === 1 ? "table" : "tables"} · {functionsCount}{" "}
              {functionsCount === 1 ? "function" : "functions"} · {entries.length}{" "}
              {entries.length === 1 ? "view" : "views"} ·{" "}
              <button
                type="button"
                className="agent-link-button"
                onClick={copyAppId}
                title={`Copy App ID: ${block.id}`}
              >
                {copiedId ? "Copied ID" : `ID ${block.id.slice(0, 8)}`}
              </button>
            </span>
          </div>
        </div>
        {canEditApp && (
          <div className="agent-profile-actions">
            <button type="button" className="agent-button" onClick={() => setShowCli(true)}>
              CLI
            </button>
          </div>
        )}
      </div>

      {error && <div className="settings-error" role="alert">{error}</div>}

      {dashboard && (
        <>
          <div className="tasks-toolbar app-tabs-bar">
            <div className="tasks-filters" role="tablist" aria-label="App sections">
              {tabs.map((item) => (
                <button
                  key={item.id}
                  type="button"
                  role="tab"
                  aria-selected={activeTab === item.id}
                  onClick={() => setTab(item.id)}
                >
                  {item.label}
                </button>
              ))}
            </div>
          </div>

          <div className="app-tab-body">
            {activeTab === "tables" && (
              <TablesTab appId={block.id} dashboard={dashboard} canEditApp={canEditApp} onReload={load} />
            )}
            {activeTab === "functions" && (
              <FunctionsTab appId={block.id} dashboard={dashboard} canEditApp={canEditApp} />
            )}
            {activeTab === "views" && (
              <ViewsTab entries={entries} onPreview={setPreviewEntry} />
            )}
            {activeTab === "deployments" && canEditApp && (
              <DeploymentsTab appId={block.id} dashboard={dashboard} onReload={load} />
            )}
            {activeTab === "settings" && canManageApp && (
              <SettingsTab appId={block.id} dashboard={dashboard} onReload={load} />
            )}
          </div>
        </>
      )}

      {showCli && (
        <DetailDialog
          title="CLI & Git deployment"
          copy="Sign in once with `draftet-app login` for local development, or use a deploy key from Settings for CI."
          onClose={() => setShowCli(false)}
        >
          <div className="settings-detail-section">
            <pre className="app-code-block">{cliSnippet}</pre>
            <div className="settings-editor-actions">
              <span />
              <span />
              <button type="button" onClick={() => setShowCli(false)}>Close</button>
              <button type="button" className="primary" onClick={copyCli}>
                {copiedCli ? "Copied" : "Copy commands"}
              </button>
            </div>
          </div>
        </DetailDialog>
      )}

      {previewEntry && dashboard && (
        <Modal
          backdropClassName="settings-detail-backdrop"
          className="settings-detail-modal app-preview-modal"
          aria-labelledby="app-preview-title"
          onClose={() => setPreviewEntry(null)}
        >
          <div className="settings-detail-header">
            <div>
              <h3 id="app-preview-title">{formatEntryLabel(previewEntry)}</h3>
              <p>Entry key: <code>{previewEntry}</code> — embed on any workspace page via <code>/app</code>.</p>
            </div>
            <button type="button" aria-label="Close" onClick={() => setPreviewEntry(null)}>
              <AppIcon icon={appIcons.close} size={17} />
            </button>
          </div>
          <div className="app-preview-modal-body">
            {previewHtml ? (
              <AppFrame
                key={`${block.id}:${previewEntry}:${previewHtml.length}:${dashboard.settings?.allowExternalImages ? 1 : 0}`}
                appId={block.id}
                html={previewHtml}
                entry={previewEntry}
                canEdit={dashboard.canEdit}
                canManage={dashboard.canManage}
                groups={dashboard.groups}
                allowExternalImages={dashboard.settings?.allowExternalImages === true}
                minHeight={460}
              />
            ) : (
              <div className="settings-empty">No UI bundle deployed for entry “{previewEntry}”.</div>
            )}
          </div>
        </Modal>
      )}
    </div>
  );
}

/* -------------------------------------------------------------------------- */
/* Tables (schema.ts read-only list + DetailDialog + Grant access)            */
/* -------------------------------------------------------------------------- */

function TablesTab({
  appId,
  dashboard,
  canEditApp,
  onReload,
}: {
  appId: string;
  dashboard: AppDashboard;
  canEditApp: boolean;
  onReload: () => Promise<void>;
}) {
  const openPage = usePageOpening((state) => state.openPage);
  const [selectedAlias, setSelectedAlias] = React.useState<string | null>(null);
  const [selectedShared, setSelectedShared] = React.useState<AppSharedTable | null>(null);
  const [sharingOpen, setSharingOpen] = React.useState(false);
  const [shareable, setShareable] = React.useState<readonly AppShareableTable[]>([]);
  const [shareTableId, setShareTableId] = React.useState("");
  const [shareAccess, setShareAccess] = React.useState<"write" | "read">("write");
  const [copiedValue, setCopiedValue] = React.useState<string | null>(null);
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  const selectedTable: BoundTable | null = selectedAlias
    ? (dashboard.schema.tables.find((t) => t.alias === selectedAlias) ?? null)
    : null;
  const sharedTables = dashboard.sharedTables ?? [];

  React.useEffect(() => {
    if (!sharingOpen || !canEditApp) return;
    let active = true;
    tableService.appShareableTables(appId).then(
      (tables) => {
        if (!active) return;
        const candidates = tables.filter((t) => t.canGrantAccess && t.parentId !== appId);
        setShareable(candidates);
        setShareTableId((current) =>
          candidates.some((c) => c.tableId === current) ? current : "",
        );
      },
      (reason) => active && setError(errorMessage(reason)),
    );
    return () => { active = false; };
  }, [appId, canEditApp, sharingOpen]);

  const chosenShareable = shareable.find((t) => t.tableId === shareTableId) ?? null;

  React.useEffect(() => {
    if (chosenShareable?.ownedByOtherApp && shareAccess === "write") {
      setShareAccess("read");
    }
  }, [chosenShareable?.ownedByOtherApp, shareAccess]);

  async function grantAccess(tableId: string, access: "read" | "write" = "write") {
    setBusy(true);
    setError(null);
    try {
      await tableService.appGrantTableAccess(appId, tableId, access);
      await onReload();
    } catch (reason) {
      setError(errorMessage(reason));
    } finally {
      setBusy(false);
    }
  }

  function copy(value: string) {
    void navigator.clipboard?.writeText(value).then(() => {
      setCopiedValue(value);
      window.setTimeout(() => setCopiedValue((current) => (current === value ? null : current)), 1600);
    });
  }

  return (
    <div className="settings-page app-settings-page">
      {error && !selectedTable && !sharingOpen && (
        <div className="settings-error" role="alert">{error}</div>
      )}

      <section className="app-settings-group">
        <div className="settings-page-title">
          <div>
            <h3>Declared in schema.ts</h3>
            <p>Tables bound by this app&apos;s schema and queried via <code>ctx.db.query(alias)</code>.</p>
          </div>
          {canEditApp && (
            <button
              type="button"
              className="primary"
              onClick={() => { setError(null); setShareTableId(""); setShareAccess("write"); setSharingOpen(true); }}
            >
              Share table
            </button>
          )}
        </div>

        <div className="settings-data-table-wrap">
          <div className="settings-data-table app-tables-grid" role="table">
            <div className="settings-data-table-header" role="row">
              <span role="columnheader">Table</span>
              <span role="columnheader">Source</span>
              <span role="columnheader">Schema</span>
              <span role="columnheader">Access</span>
            </div>
            <div role="rowgroup">
              {dashboard.schema.tables.map((table) => {
                const accessText = tableAccessLabel(table);
                const noAccess = !table.hasReadAccess && !table.hasWriteAccess;
                return (
                  <button
                    key={table.alias}
                    type="button"
                    role="row"
                    className="settings-data-table-row"
                    onClick={() => { setError(null); setSelectedAlias(table.alias); }}
                  >
                    <span className="settings-data-table-name" role="cell">
                      <AppIcon icon={appIcons.table} size={15} />
                      <strong>{table.name}</strong>
                      {table.name !== table.alias && <code className="app-inline-mono">{table.alias}</code>}
                    </span>
                    <span role="cell">
                      {table.owned ? "Owned" : "Linked"}
                      {table.pagesEnabled === false ? " · No pages" : ""}
                    </span>
                    <span role="cell">
                      {table.fields.length} {table.fields.length === 1 ? "field" : "fields"} · {table.indexes.length}{" "}
                      {table.indexes.length === 1 ? "index" : "indexes"}
                    </span>
                    <span role="cell" className={noAccess ? "app-text-danger" : undefined}>
                      {accessText}
                    </span>
                  </button>
                );
              })}
            </div>
          </div>
          {dashboard.schema.tables.length === 0 && (
            <div className="settings-empty">
              No tables declared yet. Define tables in <code>schema.ts</code> and deploy with the CLI.
            </div>
          )}
        </div>
      </section>

      {sharedTables.length > 0 && (
        <section className="app-settings-group">
          <div className="settings-page-title">
            <div>
              <h3>Shared with this app</h3>
              <p>
                Workspace tables this app can access that aren&apos;t in <code>schema.ts</code> yet. Click a row to copy its <code>externalTable()</code> snippet.
              </p>
            </div>
          </div>

          <div className="settings-data-table-wrap">
            <div className="settings-data-table app-shared-tables-grid" role="table">
              <div className="settings-data-table-header" role="row">
                <span role="columnheader">Table</span>
                <span role="columnheader">Access</span>
                <span role="columnheader">schema.ts</span>
              </div>
              <div role="rowgroup">
                {sharedTables.map((table) => (
                  <button
                    key={table.tableId}
                    type="button"
                    role="row"
                    className="settings-data-table-row"
                    onClick={() => setSelectedShared(table)}
                  >
                    <span className="settings-data-table-name" role="cell">
                      <AppIcon icon={appIcons.table} size={15} />
                      <strong>{table.name}</strong>
                      {table.parentName && <span className="app-inline-mono">{table.parentName}</span>}
                    </span>
                    <span role="cell">{tableAccessLabel(table)}</span>
                    <span role="cell">
                      <code className="app-inline-mono">
                        {slugifyAlias(table.name)}: externalTable(&quot;{table.tableId.slice(0, 8)}…&quot;)
                      </code>
                    </span>
                  </button>
                ))}
              </div>
            </div>
          </div>
        </section>
      )}

      {selectedTable && (
        <DetailDialog
          title={selectedTable.name}
          copy={`${selectedTable.owned ? "App-owned table" : "Linked workspace table"} · alias: ${selectedTable.alias} · ${tableAccessLabel(selectedTable)}`}
          onClose={() => { setSelectedAlias(null); setError(null); }}
        >
          {error && <div className="settings-error" role="alert">{error}</div>}

          <div className="settings-detail-section">
            <div className="oidc-redirect-uri">
              <span>Table ID</span>
              <div>
                <input readOnly value={selectedTable.tableId} aria-label="Table ID" />
                <div className="auth-url-actions">
                  <button type="button" onClick={() => copy(selectedTable.tableId)}>
                    {copiedValue === selectedTable.tableId ? "Copied" : "Copy"}
                  </button>
                </div>
              </div>
            </div>
          </div>

          <div className="settings-detail-section">
            <h4>Fields ({selectedTable.fields.length})</h4>
            {selectedTable.fields.length === 0 ? (
              <p>No fields defined yet.</p>
            ) : (
              <div className="settings-list">
                {selectedTable.fields.map((field) => (
                  <div key={field.id} className="settings-role-row">
                    <span><code>{field.name}</code></span>
                    <span>{field.type}</span>
                  </div>
                ))}
              </div>
            )}
          </div>

          <div className="settings-detail-section">
            <h4>Indexes ({selectedTable.indexes.length})</h4>
            {selectedTable.indexes.length === 0 ? (
              <p>None declared yet. Add indexes in <code>schema.ts</code> or on the table page.</p>
            ) : (
              <div className="settings-list">
                {selectedTable.indexes.map((idx) => (
                  <div key={idx.id} className="settings-role-row">
                    <span><code>{idx.name}</code></span>
                    <span>
                      {idx.building
                        ? "Building…"
                        : idx.fields.length > 0
                          ? idx.fields.map((f) => `${f.fieldName ?? f.fieldId} ${f.direction}`).join(", ")
                          : "Ready"}
                    </span>
                  </div>
                ))}
              </div>
            )}
          </div>

          <div className="settings-detail-section">
            <div className="settings-editor-actions">
              <button
                type="button"
                onClick={() => {
                  const id = selectedTable.tableId;
                  setSelectedAlias(null);
                  openPage(id, "full");
                }}
              >
                Open table
              </button>
              <span />
              {!selectedTable.hasReadAccess && canEditApp ? (
                <>
                  <button type="button" onClick={() => setSelectedAlias(null)}>Close</button>
                  <button
                    type="button"
                    className="primary"
                    disabled={busy}
                    onClick={() => void grantAccess(selectedTable.tableId, "write")}
                  >
                    {busy ? "Granting…" : "Grant access"}
                  </button>
                </>
              ) : (
                <>
                  <span />
                  <button type="button" onClick={() => setSelectedAlias(null)}>Close</button>
                </>
              )}
            </div>
          </div>
        </DetailDialog>
      )}

      {selectedShared && (
        <DetailDialog
          title={selectedShared.name}
          copy={`Shared with this app (${tableAccessLabel(selectedShared)}) — not yet declared in schema.ts.`}
          onClose={() => setSelectedShared(null)}
        >
          <div className="settings-detail-section">
            <p>Add this line to <code>functions/schema.ts</code> and run <code>npx @draftet/app deploy</code>:</p>
            <div className="oidc-redirect-uri">
              <span>schema.ts</span>
              <div>
                <input
                  readOnly
                  aria-label="schema.ts snippet"
                  value={`${slugifyAlias(selectedShared.name)}: externalTable("${selectedShared.tableId}"),`}
                />
                <div className="auth-url-actions">
                  <button
                    type="button"
                    onClick={() =>
                      copy(`${slugifyAlias(selectedShared.name)}: externalTable("${selectedShared.tableId}"),`)
                    }
                  >
                    {copiedValue === `${slugifyAlias(selectedShared.name)}: externalTable("${selectedShared.tableId}"),`
                      ? "Copied"
                      : "Copy"}
                  </button>
                </div>
              </div>
            </div>
            <p>Manage or revoke this access anytime from the table&apos;s Share dialog.</p>
            <div className="settings-editor-actions">
              <button
                type="button"
                onClick={() => {
                  const id = selectedShared.tableId;
                  setSelectedShared(null);
                  openPage(id, "full");
                }}
              >
                Open table
              </button>
              <span />
              <span />
              <button type="button" onClick={() => setSelectedShared(null)}>Close</button>
            </div>
          </div>
        </DetailDialog>
      )}

      {sharingOpen && (
        <DetailDialog
          title="Share workspace table with app"
          copy="Grant this app read-only or read & write access to a workspace table before referencing it with externalTable() in schema.ts."
          onClose={() => { setSharingOpen(false); setError(null); }}
        >
          {error && <div className="settings-error" role="alert">{error}</div>}
          <form
            className="settings-detail-section"
            onSubmit={(e) => {
              e.preventDefault();
              if (!shareTableId) return;
              void grantAccess(shareTableId, shareAccess).then(() => setSharingOpen(false));
            }}
          >
            <ComboBox
              className="app-combobox"
              menuTrigger="focus"
              isDisabled={busy || shareable.length === 0}
              selectedKey={shareTableId || null}
              onSelectionChange={(key) => setShareTableId(key == null ? "" : String(key))}
              defaultItems={shareable}
            >
              <Label>Table</Label>
              <div className="app-combobox-control">
                <Input
                  autoFocus
                  placeholder={shareable.length === 0 ? "No shareable tables available" : "Search tables…"}
                />
                <AriaButton aria-label="Show tables">
                  <AppIcon icon={appIcons.chevronDown} size={14} />
                </AriaButton>
              </div>
              <Popover className="overlay-menu app-combobox-popover" placement="bottom start" offset={4}>
                <ListBox<AppShareableTable>
                  className="overlay-menu-list"
                  renderEmptyState={() => <div className="block-menu-empty">No matching tables</div>}
                >
                  {(t) => (
                    <ListBoxItem
                      key={t.tableId}
                      id={t.tableId}
                      textValue={`${t.parentName ? `${t.parentName} / ` : ""}${t.name}`}
                      className="overlay-menu-item app-combobox-item"
                    >
                      <AppIcon icon={appIcons.table} size={14} />
                      <span className="app-share-picker-copy">
                        <strong>{t.name}</strong>
                        {t.parentName && <small>{t.parentName}</small>}
                      </span>
                      <span className="app-share-picker-meta">
                        {t.hasAppAccess ? "Read & write" : t.hasReadAccess ? "Read-only" : t.ownedByOtherApp ? "App-owned" : ""}
                      </span>
                    </ListBoxItem>
                  )}
                </ListBox>
              </Popover>
            </ComboBox>
            <label>
              <span>Access</span>
              <select
                aria-label="Access level"
                value={chosenShareable?.ownedByOtherApp ? "read" : shareAccess}
                disabled={busy || chosenShareable?.ownedByOtherApp}
                onChange={(e) => setShareAccess(e.currentTarget.value as "read" | "write")}
              >
                {!chosenShareable?.ownedByOtherApp && <option value="write">Read &amp; write (Editor)</option>}
                <option value="read">Read-only (Viewer)</option>
              </select>
            </label>
            {chosenShareable?.ownedByOtherApp && (
              <p>Tables owned by another app can only be shared read-only.</p>
            )}
            <div className="settings-editor-actions">
              <span />
              <span />
              <button type="button" onClick={() => { setSharingOpen(false); setError(null); }}>Cancel</button>
              <button type="submit" className="primary" disabled={busy || !shareTableId}>
                {busy ? "Sharing…" : "Share table"}
              </button>
            </div>
          </form>
        </DetailDialog>
      )}
    </div>
  );
}

/* -------------------------------------------------------------------------- */
/* Functions (module explorer + JSON runner)                                  */
/* -------------------------------------------------------------------------- */

function FunctionsTab({
  appId,
  dashboard,
  canEditApp,
}: {
  appId: string;
  dashboard: AppDashboard;
  canEditApp: boolean;
}) {
  const allFns = React.useMemo(
    () => (canEditApp ? dashboard.schema.functions : dashboard.schema.functions.filter((f) => f.visibility !== "internal")),
    [canEditApp, dashboard.schema.functions],
  );
  const [filter, setFilter] = React.useState<VisibilityFilter>("all");
  const [query, setQuery] = React.useState("");
  const fns = React.useMemo(() => {
    const byVis = filter === "all" ? allFns : allFns.filter((f) => f.visibility === filter);
    const trimmed = query.trim().toLowerCase();
    if (!trimmed) return byVis;
    return byVis.filter((f) => f.name.toLowerCase().includes(trimmed));
  }, [allFns, filter, query]);

  const grouped = React.useMemo(() => {
    const map = new Map<string, typeof fns>();
    for (const fn of fns) {
      const colon = fn.name.indexOf(":");
      const mod = colon > 0 ? fn.name.slice(0, colon) : "default";
      const list = map.get(mod) ?? [];
      list.push(fn);
      map.set(mod, list);
    }
    return [...map.entries()];
  }, [fns]);

  const [selected, setSelected] = React.useState(allFns[0]?.name ?? "");
  const [argsText, setArgsText] = React.useState("{}");
  const [running, setRunning] = React.useState(false);
  const [output, setOutput] = React.useState<AppRunResult | null>(null);
  const [parseError, setParseError] = React.useState<string | null>(null);
  const [copiedOutput, setCopiedOutput] = React.useState(false);

  React.useEffect(() => {
    if (fns.length > 0 && !fns.some((f) => f.name === selected)) {
      setSelected(fns[0].name);
      setOutput(null);
      setParseError(null);
    }
  }, [fns, selected]);

  const currentFn = fns.find((f) => f.name === selected);

  async function executeFn() {
    if (!currentFn || running) return;
    let parsed: unknown;
    try {
      parsed = JSON.parse(argsText || "{}");
      setParseError(null);
    } catch (reason) {
      setParseError(errorMessage(reason));
      return;
    }
    setRunning(true);
    try {
      const res = await tableService.appRunFunction(appId, { name: currentFn.name, kind: currentFn.kind, args: parsed });
      setOutput(res);
    } catch (reason) {
      setOutput({ status: "error", error: errorMessage(reason), durationMs: 0 });
    } finally {
      setRunning(false);
    }
  }

  function copyResult() {
    if (!output) return;
    const text = output.status === "ok" ? JSON.stringify(output.result, null, 2) : (output.error ?? "");
    void navigator.clipboard?.writeText(text).then(() => {
      setCopiedOutput(true);
      window.setTimeout(() => setCopiedOutput(false), 1400);
    });
  }

  if (allFns.length === 0) {
    return (
      <div className="settings-data-table-wrap">
        <div className="settings-empty">
          No functions deployed yet. Deploy with <code>npx @draftet/app deploy</code> to test them here.
        </div>
      </div>
    );
  }

  const filterOptions: VisibilityFilter[] = canEditApp ? ["all", "public", "app", "internal"] : ["all", "public", "app"];

  return (
    <div className="app-tab-stack">
      <div className="app-fn-bar">
        <div className="tasks-filters" role="tablist" aria-label="Filter by visibility">
          {filterOptions.map((vis) => {
            const count = vis === "all" ? allFns.length : allFns.filter((f) => f.visibility === vis).length;
            const label = vis === "all" ? "All" : vis[0].toUpperCase() + vis.slice(1);
            return (
              <button
                key={vis}
                type="button"
                role="tab"
                aria-selected={filter === vis}
                onClick={() => setFilter(vis)}
              >
                {label} ({count})
              </button>
            );
          })}
        </div>
        {allFns.length > 4 && (
          <label className="tasks-search">
            <AppIcon icon={appIcons.search} />
            <input
              type="search"
              aria-label="Filter functions"
              placeholder="Search"
              value={query}
              onChange={(e) => setQuery(e.currentTarget.value)}
            />
          </label>
        )}
      </div>

      <div className="settings-data-table-wrap app-fn-split">
        <div className="app-fn-sidebar">
          {fns.length === 0 ? (
            <div className="settings-empty">No matching functions.</div>
          ) : (
            grouped.map(([mod, list]) => (
              <div key={mod} className="app-fn-group">
                <div className="app-fn-group-name">{mod}</div>
                {list.map((fn) => {
                  const shortName = fn.name.includes(":") ? fn.name.slice(fn.name.indexOf(":") + 1) : fn.name;
                  return (
                    <button
                      key={fn.name}
                      type="button"
                      data-active={fn.name === selected ? "true" : undefined}
                      onClick={() => { setSelected(fn.name); setOutput(null); setParseError(null); }}
                      title={fn.name}
                    >
                      <span className="app-fn-kind">{fn.kind[0].toUpperCase()}</span>
                      <code className="app-fn-short">{shortName}</code>
                      {fn.visibility && <span className="app-fn-vis">{fn.visibility}</span>}
                    </button>
                  );
                })}
              </div>
            ))
          )}
        </div>

        <div className="app-fn-pane">
          {currentFn ? (
            <form
              className="app-fn-runner-form"
              onSubmit={(e) => {
                e.preventDefault();
                void executeFn();
              }}
            >
              <div className="app-fn-runner-header">
                <strong><code>{currentFn.name}</code></strong>
                <span className="agent-mode-pill">
                  {currentFn.kind}{currentFn.visibility ? ` · ${currentFn.visibility}` : ""}
                </span>
              </div>
              {currentFn.visibility && (
                <p className="app-tab-copy">{VISIBILITY_HELP[currentFn.visibility]}</p>
              )}

              <label className="app-fn-field">
                <span>Arguments (JSON)</span>
                <textarea
                  aria-label="Function arguments"
                  className="app-code-input"
                  rows={5}
                  spellCheck={false}
                  value={argsText}
                  onChange={(e) => setArgsText(e.currentTarget.value)}
                  onKeyDown={(e) => {
                    if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
                      e.preventDefault();
                      void executeFn();
                    }
                  }}
                />
              </label>

              {parseError && <div className="settings-error" role="alert">{parseError}</div>}

              <div className="app-fn-actions">
                <button type="submit" className="agent-button agent-button-primary" disabled={running}>
                  {running ? "Running…" : `Run ${currentFn.kind}`}
                </button>
                <span className="agent-muted">⌘↵ to run</span>
              </div>

              {output && (
                <div className="app-fn-result" data-status={output.status}>
                  <div className="app-fn-result-head">
                    <span>
                      <strong>{output.status === "ok" ? "Result" : "Error"}</strong> · {output.durationMs} ms
                    </span>
                    <button type="button" className="agent-link-button" onClick={copyResult}>
                      {copiedOutput ? "Copied" : "Copy"}
                    </button>
                  </div>
                  <pre>{output.status === "ok" ? JSON.stringify(output.result, null, 2) : output.error}</pre>
                </div>
              )}
            </form>
          ) : (
            <div className="settings-empty">Select a function to run it.</div>
          )}
        </div>
      </div>
    </div>
  );
}

/* -------------------------------------------------------------------------- */
/* Views (list + Preview modal)                                               */
/* -------------------------------------------------------------------------- */

function ViewsTab({
  entries,
  onPreview,
}: {
  entries: readonly string[];
  onPreview: (entry: string) => void;
}) {
  return (
    <div className="app-tab-stack">
      <p className="app-tab-copy">
        Views deployed under <code>ui/</code>. Embed any view on a workspace page via <code>/app</code>, or click a row to preview it.
      </p>

      <div className="settings-data-table-wrap">
        <div className="settings-data-table app-views-grid" role="table">
          <div className="settings-data-table-header" role="row">
            <span role="columnheader">View</span>
            <span role="columnheader">Entry key</span>
            <span role="columnheader">Embed</span>
          </div>
          <div role="rowgroup">
            {entries.map((name) => (
              <button
                key={name}
                type="button"
                role="row"
                className="settings-data-table-row"
                onClick={() => onPreview(name)}
              >
                <span className="settings-data-table-name" role="cell">
                  <AppIcon icon={appIcons.window} size={15} />
                  <strong>{formatEntryLabel(name)}</strong>
                </span>
                <span role="cell"><code className="app-inline-mono">{name}</code></span>
                <span role="cell">Preview · /app → {formatEntryLabel(name)}</span>
              </button>
            ))}
          </div>
        </div>
        {entries.length === 0 && (
          <div className="settings-empty">
            No views deployed yet. Add entries in <code>ui/</code> or run this app headless via functions and OAuth.
          </div>
        )}
      </div>
    </div>
  );
}

/* -------------------------------------------------------------------------- */
/* Deployments (history list + DetailDialog for rollback/delete)              */
/* -------------------------------------------------------------------------- */

function DeploymentsTab({
  appId,
  dashboard,
  onReload,
}: {
  appId: string;
  dashboard: AppDashboard;
  onReload: () => Promise<void>;
}) {
  const [selectedId, setSelectedId] = React.useState<string | null>(null);
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  const latestActiveId = dashboard.deployments.find((d) => (d.status ?? "active") === "active")?.id ?? null;
  const retention = dashboard.settings?.deploymentRetentionCount ?? null;
  const selectedDeployment = selectedId
    ? (dashboard.deployments.find((d) => d.id === selectedId) ?? null)
    : null;

  async function run(action: () => Promise<unknown>) {
    setBusy(true);
    setError(null);
    try {
      await action();
      await onReload();
    } catch (reason) {
      setError(errorMessage(reason));
    } finally {
      setBusy(false);
    }
  }

  function changeRetention(raw: string) {
    const next = raw === "" ? null : Number(raw);
    void run(() => tableService.appUpdateSettings(appId, { deploymentRetentionCount: next }));
  }

  const selectedIsLive = selectedDeployment ? selectedDeployment.id === latestActiveId : false;
  const selectedStatus = selectedDeployment?.status ?? "active";
  const selectedCanRollback = selectedDeployment ? !selectedIsLive && selectedStatus === "active" : false;
  const selectedCanDelete = selectedDeployment ? !selectedIsLive && selectedStatus !== "pending" : false;

  return (
    <div className="app-tab-stack">
      <div className="app-tab-header">
        <p className="app-tab-copy">Release history for this app. Click a deployment to inspect, roll back, or delete it.</p>
        {dashboard.canManageApp && (
          <label className="app-retention-select">
            <span>Auto-prune</span>
            <select
              value={retention == null ? "" : String(retention)}
              disabled={busy}
              onChange={(event) => changeRetention(event.currentTarget.value)}
            >
              <option value="">Keep all</option>
              <option value="5">Keep last 5</option>
              <option value="10">Keep last 10</option>
              <option value="20">Keep last 20</option>
              <option value="50">Keep last 50</option>
              {retention != null && ![5, 10, 20, 50].includes(retention) && (
                <option value={String(retention)}>Keep last {retention}</option>
              )}
            </select>
          </label>
        )}
      </div>

      {error && !selectedDeployment && <div className="settings-error" role="alert">{error}</div>}

      <div className="settings-data-table-wrap">
        <div className="settings-data-table app-deployments-grid" role="table">
          <div className="settings-data-table-header" role="row">
            <span role="columnheader">Version</span>
            <span role="columnheader">Note</span>
            <span role="columnheader">Bundle</span>
            <span role="columnheader">Size</span>
            <span role="columnheader">Deployed</span>
          </div>
          <div role="rowgroup">
            {dashboard.deployments.map((d) => {
              const isCurrentLive = d.id === latestActiveId;
              const statusLabel = deploymentStatusLabel(d, isCurrentLive);
              const uiCount = d.uiEntries.length;
              return (
                <button
                  key={d.id}
                  type="button"
                  role="row"
                  className="settings-data-table-row"
                  onClick={() => { setError(null); setSelectedId(d.id); }}
                >
                  <span className="settings-data-table-name" role="cell">
                    <strong>v{d.version}</strong>
                    <span className={isCurrentLive ? "app-status-live" : d.status === "failed" ? "app-text-danger" : undefined}>
                      {statusLabel}
                    </span>
                  </span>
                  <span role="cell" className={d.error ? "app-text-danger" : undefined}>
                    {d.error || d.note || "—"}
                  </span>
                  <span role="cell">
                    {d.functionCount} {d.functionCount === 1 ? "fn" : "fns"}
                    {uiCount > 0 ? ` · ${uiCount} ${uiCount === 1 ? "view" : "views"}` : ""}
                  </span>
                  <span role="cell">{formatBytes(d.byteSize)}</span>
                  <span role="cell">
                    {formatRelativeTime(d.insertedAt)} · {d.source}
                  </span>
                </button>
              );
            })}
          </div>
        </div>
        {dashboard.deployments.length === 0 && (
          <div className="settings-empty">No deployments recorded yet.</div>
        )}
      </div>

      {selectedDeployment && (
        <DetailDialog
          title={`Deployment v${selectedDeployment.version}`}
          copy={`${deploymentStatusLabel(selectedDeployment, selectedIsLive)} · ${formatExactTime(selectedDeployment.insertedAt)}`}
          onClose={() => { setSelectedId(null); setError(null); }}
        >
          {error && <div className="settings-error" role="alert">{error}</div>}
          <div className="settings-detail-section">
            <div className="settings-list">
              <div className="settings-role-row">
                <span>Status</span>
                <span>{deploymentStatusLabel(selectedDeployment, selectedIsLive)}</span>
              </div>
              <div className="settings-role-row">
                <span>Source</span>
                <span>{selectedDeployment.source}</span>
              </div>
              {selectedDeployment.deployedBy?.name && (
                <div className="settings-role-row">
                  <span>Deployed by</span>
                  <span>{selectedDeployment.deployedBy.name}</span>
                </div>
              )}
              <div className="settings-role-row">
                <span>Functions</span>
                <span>{selectedDeployment.functionCount}</span>
              </div>
              <div className="settings-role-row">
                <span>Views</span>
                <span>{selectedDeployment.uiEntries.length > 0 ? selectedDeployment.uiEntries.join(", ") : "None"}</span>
              </div>
              <div className="settings-role-row">
                <span>Bundle size</span>
                <span>{formatBytes(selectedDeployment.byteSize)}</span>
              </div>
              <div className="settings-role-row">
                <span>Note</span>
                <span>{selectedDeployment.note || "—"}</span>
              </div>
            </div>
            {selectedDeployment.error && (
              <div className="settings-error">{selectedDeployment.error}</div>
            )}
            <div className="settings-editor-actions">
              {selectedCanDelete ? (
                <button
                  type="button"
                  className="danger"
                  disabled={busy}
                  onClick={() =>
                    void run(async () => {
                      await tableService.appDeleteDeployment(appId, selectedDeployment.id);
                      setSelectedId(null);
                    })
                  }
                >
                  Delete
                </button>
              ) : (
                <span />
              )}
              <span />
              <button type="button" onClick={() => setSelectedId(null)}>Close</button>
              {selectedCanRollback ? (
                <button
                  type="button"
                  className="primary"
                  disabled={busy}
                  onClick={() =>
                    void run(async () => {
                      await tableService.appRollback(appId, selectedDeployment.id);
                      setSelectedId(null);
                    })
                  }
                >
                  Rollback to v{selectedDeployment.version}
                </button>
              ) : (
                <span />
              )}
            </div>
          </div>
        </DetailDialog>
      )}
    </div>
  );
}

/* -------------------------------------------------------------------------- */
/* Settings (Keys, OAuth, Network — matches SettingsModal 1:1)                */
/* -------------------------------------------------------------------------- */

function SettingsTab({
  appId,
  dashboard,
  onReload,
}: {
  appId: string;
  dashboard: AppDashboard;
  onReload: () => Promise<void>;
}) {
  const [dialog, setDialog] = React.useState<
    | { kind: "new-key" }
    | { kind: "key"; key: AppKey }
    | { kind: "new-oauth" }
    | { kind: "oauth"; client: AppOAuthClient }
    | { kind: "grant"; grant: AppOAuthGrant }
    | null
  >(null);

  const [keyName, setKeyName] = React.useState("");
  const [keyKind, setKeyKind] = React.useState<"deploy" | "server">("deploy");
  const [createdToken, setCreatedToken] = React.useState<string | null>(null);
  const [copiedValue, setCopiedValue] = React.useState<string | null>(null);

  const [oauthName, setOAuthName] = React.useState("");
  const [oauthRedirects, setOAuthRedirects] = React.useState("");

  const [networkMode, setNetworkMode] = React.useState<AppNetworkMode>(dashboard.settings?.networkMode ?? "off");
  const [allowedOriginsText, setAllowedOriginsText] = React.useState((dashboard.settings?.allowedOrigins ?? []).join("\n"));
  const [allowExternalImages, setAllowExternalImages] = React.useState(Boolean(dashboard.settings?.allowExternalImages));
  const [networkSaved, setNetworkSaved] = React.useState(false);

  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  React.useEffect(() => {
    setNetworkMode(dashboard.settings?.networkMode ?? "off");
    setAllowedOriginsText((dashboard.settings?.allowedOrigins ?? []).join("\n"));
    setAllowExternalImages(Boolean(dashboard.settings?.allowExternalImages));
  }, [dashboard.settings?.networkMode, dashboard.settings?.allowedOrigins, dashboard.settings?.allowExternalImages]);

  const authorizeUrl = `${window.location.origin}/oauth/app/authorize`;
  const clients = dashboard.oauthClients ?? [];
  const grants = dashboard.oauthGrants ?? [];

  async function run(action: () => Promise<unknown>) {
    setBusy(true);
    setError(null);
    setNetworkSaved(false);
    try {
      await action();
      await onReload();
    } catch (reason) {
      setError(errorMessage(reason));
    } finally {
      setBusy(false);
    }
  }

  function closeDialog() {
    setDialog(null);
    setKeyName("");
    setKeyKind("deploy");
    setOAuthName("");
    setOAuthRedirects("");
    setError(null);
  }

  function copy(value: string) {
    void navigator.clipboard?.writeText(value).then(() => {
      setCopiedValue(value);
      window.setTimeout(() => setCopiedValue((current) => (current === value ? null : current)), 1600);
    });
  }

  return (
    <div className="settings-page app-settings-page">
      {error && !dialog && <div className="settings-error" role="alert">{error}</div>}

      {createdToken && (
        <div className="settings-notice app-token-notice">
          <div>Copy this key now — it won&apos;t be shown again.</div>
          <div className="oidc-redirect-uri">
            <span>Secret key</span>
            <div>
              <input readOnly value={createdToken} aria-label="Created API key" />
              <div className="auth-url-actions">
                <button type="button" onClick={() => copy(createdToken)}>
                  {copiedValue === createdToken ? "Copied" : "Copy"}
                </button>
                <button type="button" onClick={() => setCreatedToken(null)}>Dismiss</button>
              </div>
            </div>
          </div>
        </div>
      )}

      {/* API Keys */}
      <section className="app-settings-group">
        <div className="settings-page-title">
          <div>
            <h3>API keys</h3>
            <p>Deploy keys (<code>dk_deploy_</code>) authenticate the CLI; server keys (<code>dk_server_</code>) grant backend access to all functions.</p>
          </div>
          <button type="button" className="primary" onClick={() => { setError(null); setDialog({ kind: "new-key" }); }}>
            New key
          </button>
        </div>

        <div className="settings-data-table-wrap">
          <div className="settings-data-table app-keys-grid" role="table">
            <div className="settings-data-table-header" role="row">
              <span role="columnheader">Name</span>
              <span role="columnheader">Type</span>
              <span role="columnheader">Prefix</span>
              <span role="columnheader">Last used</span>
            </div>
            <div role="rowgroup">
              {dashboard.keys.map((k) => (
                <button
                  key={k.id}
                  type="button"
                  role="row"
                  className="settings-data-table-row"
                  onClick={() => { setError(null); setDialog({ kind: "key", key: k }); }}
                >
                  <span className="settings-data-table-name" role="cell">
                    <AppIcon icon={appIcons.lock} size={15} />
                    <strong>{k.name}</strong>
                  </span>
                  <span role="cell">{k.kind[0].toUpperCase() + k.kind.slice(1)}</span>
                  <span role="cell"><code className="app-inline-mono">{k.tokenPrefix}…</code></span>
                  <span role="cell">{k.lastUsedAt ? formatRelativeTime(k.lastUsedAt) : "Never"}</span>
                </button>
              ))}
            </div>
          </div>
          {dashboard.keys.length === 0 && <div className="settings-empty">No API keys yet</div>}
        </div>
      </section>

      {/* OAuth Clients */}
      <section className="app-settings-group">
        <div className="settings-page-title">
          <div>
            <h3>OAuth clients</h3>
            <p>External frontends sign users in with OAuth 2.1 + PKCE and call <code>public</code> functions.</p>
          </div>
          <button type="button" className="primary" onClick={() => { setError(null); setDialog({ kind: "new-oauth" }); }}>
            New client
          </button>
        </div>

        <div className="oidc-redirect-uri">
          <span>Authorize URL</span>
          <div>
            <input readOnly value={authorizeUrl} aria-label="Authorize URL" />
            <div className="auth-url-actions">
              <button type="button" onClick={() => copy(authorizeUrl)}>
                {copiedValue === authorizeUrl ? "Copied" : "Copy"}
              </button>
            </div>
          </div>
        </div>

        <div className="settings-data-table-wrap">
          <div className="settings-data-table authentication-table" role="table">
            <div className="settings-data-table-header" role="row">
              <span role="columnheader">Name</span>
              <span role="columnheader">Client ID</span>
              <span role="columnheader">Redirects</span>
            </div>
            <div role="rowgroup">
              {clients.map((client) => (
                <button
                  key={client.id}
                  type="button"
                  role="row"
                  className="settings-data-table-row"
                  onClick={() => {
                    setError(null);
                    setOAuthName(client.name);
                    setOAuthRedirects(client.redirectUris.join("\n"));
                    setDialog({ kind: "oauth", client });
                  }}
                >
                  <span className="settings-data-table-name" role="cell">
                    <AppIcon icon={appIcons.login} size={15} />
                    <strong>{client.name}</strong>
                  </span>
                  <span role="cell"><code className="app-inline-mono">{client.id}</code></span>
                  <span role="cell">{client.redirectUris.length}</span>
                </button>
              ))}
            </div>
          </div>
          {clients.length === 0 && <div className="settings-empty">No OAuth clients configured</div>}
        </div>

        {grants.length > 0 && (
          <div className="settings-data-table-wrap">
            <div className="settings-data-table authentication-table" role="table">
              <div className="settings-data-table-header" role="row">
                <span role="columnheader">Connected client</span>
                <span role="columnheader">User</span>
                <span role="columnheader">Last used</span>
              </div>
              <div role="rowgroup">
                {grants.map((grant) => (
                  <button
                    key={grant.id}
                    type="button"
                    role="row"
                    className="settings-data-table-row"
                    onClick={() => { setError(null); setDialog({ kind: "grant", grant }); }}
                  >
                    <span className="settings-data-table-name" role="cell">
                      <strong>{grant.clientName || grant.clientId}</strong>
                    </span>
                    <span role="cell">{grant.user ? `${grant.user.name} (${grant.user.email})` : "—"}</span>
                    <span role="cell">{grant.lastUsedAt ? formatRelativeTime(grant.lastUsedAt) : "—"}</span>
                  </button>
                ))}
              </div>
            </div>
          </div>
        )}
      </section>

      {/* Network & External Images */}
      <section className="app-settings-group">
        <div className="settings-page-title">
          <div>
            <h3>Network &amp; images</h3>
            <p>Control outbound <code>fetch()</code> calls from server actions and external HTTPS images in views. Private and local addresses are always blocked.</p>
          </div>
        </div>

        <form
          className="settings-data-table-wrap settings-detail-section"
          onSubmit={(e) => {
            e.preventDefault();
            void run(async () => {
              await tableService.appUpdateSettings(appId, {
                networkMode,
                allowedOrigins: parseLines(allowedOriginsText),
                allowExternalImages,
              });
              setNetworkSaved(true);
            });
          }}
        >
          <label>
            <span>Outbound fetch</span>
            <select
              aria-label="Outbound action network access"
              value={networkMode}
              disabled={busy}
              onChange={(e) => { setNetworkMode(e.currentTarget.value as AppNetworkMode); setNetworkSaved(false); }}
            >
              <option value="off">Off — actions cannot make outbound HTTP requests</option>
              <option value="allowlist">Allowlist — only listed origins</option>
              <option value="unrestricted">Unrestricted — any public internet URL</option>
            </select>
          </label>

          {networkMode === "allowlist" && (
            <label className="app-detail-textarea-row">
              <span>Allowed origins</span>
              <textarea
                aria-label="Allowed outbound origins"
                className="app-code-input"
                rows={3}
                placeholder={"https://api.example.com\nhttps://*.example.com"}
                value={allowedOriginsText}
                disabled={busy}
                onChange={(e) => { setAllowedOriginsText(e.currentTarget.value); setNetworkSaved(false); }}
              />
            </label>
          )}

          <label className="settings-check">
            <input
              type="checkbox"
              checked={allowExternalImages}
              disabled={busy}
              onChange={(e) => { setAllowExternalImages(e.currentTarget.checked); setNetworkSaved(false); }}
            />
            <span>Allow external HTTPS images in views (scripts and fetch stay blocked)</span>
          </label>

          <div className="settings-editor-actions">
            {networkSaved ? <span className="app-status-live">Saved</span> : <span />}
            <span />
            <span />
            <button type="submit" className="primary" disabled={busy}>
              {busy ? "Saving…" : "Save"}
            </button>
          </div>
        </form>
      </section>

      {/* Dialogs */}
      {dialog?.kind === "new-key" && (
        <DetailDialog
          title="New API key"
          copy="Create a deploy key for the CLI or a server key for backend-to-backend calls."
          onClose={closeDialog}
        >
          {error && <div className="settings-error">{error}</div>}
          <form
            className="settings-detail-section"
            onSubmit={(e) => {
              e.preventDefault();
              void run(async () => {
                const created = await tableService.appCreateKey(appId, {
                  name: keyName.trim() || `${keyKind} key`,
                  kind: keyKind,
                });
                setCreatedToken(created.token);
                closeDialog();
              });
            }}
          >
            <label>
              <span>Label</span>
              <input
                autoFocus
                placeholder="e.g. Local Dev, CI"
                value={keyName}
                disabled={busy}
                onChange={(e) => setKeyName(e.currentTarget.value)}
              />
            </label>
            <label>
              <span>Key type</span>
              <select
                aria-label="Key type"
                value={keyKind}
                disabled={busy}
                onChange={(e) => setKeyKind(e.currentTarget.value as "deploy" | "server")}
              >
                <option value="deploy">Deploy key (CLI)</option>
                <option value="server">Server key (Backend)</option>
              </select>
            </label>
            <div className="settings-editor-actions">
              <span />
              <span />
              <button type="button" onClick={closeDialog}>Cancel</button>
              <button type="submit" className="primary" disabled={busy}>Create key</button>
            </div>
          </form>
        </DetailDialog>
      )}

      {dialog?.kind === "key" && (
        <DetailDialog
          title={dialog.key.name}
          copy={`${dialog.key.kind[0].toUpperCase() + dialog.key.kind.slice(1)} key · ${dialog.key.tokenPrefix}…`}
          onClose={closeDialog}
        >
          {error && <div className="settings-error">{error}</div>}
          <div className="settings-detail-section">
            <div className="settings-list">
              <div className="settings-role-row">
                <span>Type</span>
                <span>{dialog.key.kind}</span>
              </div>
              <div className="settings-role-row">
                <span>Prefix</span>
                <span><code>{dialog.key.tokenPrefix}…</code></span>
              </div>
              <div className="settings-role-row">
                <span>Created</span>
                <span>{formatExactTime(dialog.key.insertedAt)}</span>
              </div>
              <div className="settings-role-row">
                <span>Last used</span>
                <span>{dialog.key.lastUsedAt ? formatExactTime(dialog.key.lastUsedAt) : "Never"}</span>
              </div>
            </div>
            <div className="settings-editor-actions">
              <button
                type="button"
                className="danger"
                disabled={busy}
                onClick={() =>
                  void run(async () => {
                    await tableService.appRevokeKey(appId, dialog.key.id);
                    closeDialog();
                  })
                }
              >
                Revoke key
              </button>
              <span />
              <span />
              <button type="button" onClick={closeDialog}>Close</button>
            </div>
          </div>
        </DetailDialog>
      )}

      {dialog?.kind === "new-oauth" && (
        <DetailDialog
          title="New OAuth client"
          copy="Register an external app to authenticate users via OAuth 2.1 with PKCE."
          onClose={closeDialog}
        >
          {error && <div className="settings-error">{error}</div>}
          <form
            className="settings-detail-section"
            onSubmit={(e) => {
              e.preventDefault();
              const redirectUris = parseLines(oauthRedirects);
              if (!oauthName.trim() || redirectUris.length === 0) return;
              void run(async () => {
                await tableService.appCreateOAuthClient(appId, { name: oauthName.trim(), redirectUris });
                closeDialog();
              });
            }}
          >
            <label>
              <span>Name</span>
              <input
                autoFocus
                placeholder="e.g. Web App"
                value={oauthName}
                disabled={busy}
                required
                onChange={(e) => setOAuthName(e.currentTarget.value)}
              />
            </label>
            <label className="app-detail-textarea-row">
              <span>Redirect URIs</span>
              <textarea
                aria-label="Allowed redirect URIs"
                className="app-code-input"
                rows={3}
                placeholder={"https://example.com/api/auth/callback\nhttp://localhost:3000/api/auth/callback"}
                value={oauthRedirects}
                disabled={busy}
                required
                onChange={(e) => setOAuthRedirects(e.currentTarget.value)}
              />
            </label>
            <div className="settings-editor-actions">
              <span />
              <span />
              <button type="button" onClick={closeDialog}>Cancel</button>
              <button
                type="submit"
                className="primary"
                disabled={busy || !oauthName.trim() || parseLines(oauthRedirects).length === 0}
              >
                Create client
              </button>
            </div>
          </form>
        </DetailDialog>
      )}

      {dialog?.kind === "oauth" && (
        <DetailDialog
          title={dialog.client.name}
          copy="Update allowed callback redirect URIs (one per line)."
          onClose={closeDialog}
        >
          {error && <div className="settings-error">{error}</div>}
          <form
            className="settings-detail-section"
            onSubmit={(e) => {
              e.preventDefault();
              const redirectUris = parseLines(oauthRedirects);
              if (redirectUris.length === 0) return;
              const clientId = dialog.client.id;
              void run(async () => {
                await tableService.appUpdateOAuthClient(appId, clientId, { redirectUris });
                closeDialog();
              });
            }}
          >
            <div className="oidc-redirect-uri">
              <span>Client ID</span>
              <div>
                <input readOnly value={dialog.client.id} aria-label="Client ID" />
                <div className="auth-url-actions">
                  <button type="button" onClick={() => copy(dialog.client.id)}>
                    {copiedValue === dialog.client.id ? "Copied" : "Copy"}
                  </button>
                </div>
              </div>
            </div>
            <label className="app-detail-textarea-row">
              <span>Redirect URIs</span>
              <textarea
                aria-label="Allowed redirect URIs"
                className="app-code-input"
                rows={4}
                value={oauthRedirects}
                disabled={busy}
                required
                onChange={(e) => setOAuthRedirects(e.currentTarget.value)}
              />
            </label>
            <div className="settings-editor-actions">
              <button
                type="button"
                className="danger"
                disabled={busy}
                onClick={() => {
                  if (!window.confirm(`Delete OAuth client "${dialog.client.name}" and revoke all its tokens?`)) return;
                  void run(async () => {
                    await tableService.appDeleteOAuthClient(appId, dialog.client.id);
                    closeDialog();
                  });
                }}
              >
                Delete
              </button>
              <span />
              <button type="button" onClick={closeDialog}>Cancel</button>
              <button
                type="submit"
                className="primary"
                disabled={busy || parseLines(oauthRedirects).length === 0}
              >
                Save
              </button>
            </div>
          </form>
        </DetailDialog>
      )}

      {dialog?.kind === "grant" && (
        <DetailDialog
          title={dialog.grant.clientName || dialog.grant.clientId}
          copy={dialog.grant.user ? `${dialog.grant.user.name} (${dialog.grant.user.email})` : undefined}
          onClose={closeDialog}
        >
          {error && <div className="settings-error">{error}</div>}
          <div className="settings-detail-section">
            <p>Revoking this connection signs the user out of the external OAuth client.</p>
            <div className="settings-editor-actions">
              <button
                type="button"
                className="danger"
                disabled={busy}
                onClick={() =>
                  void run(async () => {
                    await tableService.appRevokeOAuthGrant(appId, dialog.grant.id);
                    closeDialog();
                  })
                }
              >
                Revoke access
              </button>
              <span />
              <span />
              <button type="button" onClick={closeDialog}>Close</button>
            </div>
          </div>
        </DetailDialog>
      )}
    </div>
  );
}
