import React from "react";
import type { SidebarItem, SidebarLayout, SidebarSection, StoredBlock, StoredWorkspace } from "db-js";
import { Button as AriaButton, GridList, GridListItem, useDragAndDrop } from "react-aria-components";
import { moveKeys, orderedKeys, sectionKey, toggleHidden, visibleKeys, withOrder } from "../sidebarLayout.mjs";
import type { LocalAccount } from "../appStore";
import { useAppStore } from "../appStore";
import { hasCapability } from "../authorization";
import { appIcons } from "../icons";
import { AppIcon } from "./AppIcon";
import { PageIcon } from "./PageIcon";
import { UnsavedChangesButton } from "./UnsavedChangesModal";
import { firstGrapheme, parseIcon } from "../pageIcon.mjs";
import { ContextMenu, Menu, MenuGroup, MenuItem, MenuList, MenuSeparator, Popover, Submenu, TriggerButton } from "./overlays";
import { panelShortcut } from "../sidebarState";
import type { ChildType } from "../services";
import { PageLink } from "./PageLink";
import { agentNavigation, sortedSessions, useAgentStore } from "../agentStore";

export type SpaceTarget = { spaceId: string; personal: boolean; name: string };

type SidebarProps = {
  accounts: LocalAccount[];
  activePageId: string | null;
  activeWorkspaceUserId: string | null;
  activeWorkspaceId: string;
  activeInbox: boolean;
  activeTasks: boolean;
  /** The agents path shown (`/agents…`), if any. */
  activeAgentsPath: string | null;
  pending: boolean;
  pageBlocks: StoredBlock[];
  sections: SidebarSection[];
  layout: SidebarLayout | null;
  workspaces: StoredWorkspace[];
  workspaceName: string;
  onAddAccount: () => void;
  onChangeLayout: (layout: SidebarLayout) => void;
  onCreateChildPage: (parent: StoredBlock, type?: ChildType) => void;
  onCreateConversation: (target: SpaceTarget) => void;
  onCreateAgent: (target: SpaceTarget) => void;
  onCreateApp: (target: SpaceTarget) => void;
  onCreateTable: (target: SpaceTarget) => void;
  onCreateTask: () => void;
  onCreatePage: (target: SpaceTarget) => void;
  onLogout: () => void;
  onOpenSearch: () => void;
  onOpenSettings: () => void;
  onOpenSpaceSettings?: (spaceId: string) => void;
  onOpenTrash: () => void;
  onMoveSidebarItems: (itemIds: string[]) => void;
  onMoveSidebarPage: (
    page: StoredBlock,
    target: StoredBlock,
    position: "before" | "after" | "inside",
    sourceSidebarItemId: string | null,
    targetSidebarItemId: string | null,
    targetSidebarItemIds: string[],
  ) => void;
  onNavigatePage: (pageId: string) => void;
  onNavigateInbox: () => void;
  onNavigateTasks: () => void;
  onNavigateAgents: () => void;
  onRemoveSidebarItem: (itemId: string) => void;
  onDeletePage: (page: StoredBlock) => void;
  onToggleFavorite: (page: StoredBlock) => void;
  onSwitchAccount: (userId: string) => void;
  onSwitchWorkspace: (userId: string, workspaceId: string) => void;
  /** This device keeps the panel closed: it shows over the page while the pointer is on its button. */
  panelClosed: boolean;
  /** This device hides the workspace rail: the workspace menu lists the workspaces instead. */
  railHidden: boolean;
  /** Absent on a phone, where the sidebar is a screen of its own. */
  onTogglePanel?: () => void;
  onToggleRail?: () => void;
};

/** A section of the sidebar the layout arranges: the navigation entries and the page sections. */
type ArrangedSection = { key: string; title: string; icon: typeof appIcons.page; section: SidebarSection | null };

/** Renders again only when what it shows changes: give it handlers that stay the same functions. */
export const Sidebar = React.memo(function Sidebar({
  accounts,
  activePageId,
  activeWorkspaceUserId,
  activeWorkspaceId,
  activeInbox,
  activeTasks,
  activeAgentsPath,
  pending,
  pageBlocks,
  sections,
  layout,
  workspaces,
  workspaceName,
  onAddAccount,
  onChangeLayout,
  onCreateChildPage,
  onCreateConversation,
  onCreateAgent,
  onCreateApp,
  onCreateTable,
  onCreateTask,
  onCreatePage,
  onLogout,
  onOpenSearch,
  onOpenSettings,
  onOpenSpaceSettings,
  onOpenTrash,
  onMoveSidebarItems,
  onMoveSidebarPage,
  onNavigatePage,
  onNavigateInbox,
  onNavigateTasks,
  onNavigateAgents,
  onRemoveSidebarItem,
  onDeletePage,
  onToggleFavorite,
  onSwitchAccount,
  onSwitchWorkspace,
  panelClosed,
  railHidden,
  onTogglePanel,
  onToggleRail,
}: SidebarProps) {
  const access = useAppStore((state) => state.authorization.access);
  const [spacesCollapsed, toggleSpaces] = useSectionCollapsed("spaces");
  const [editing, setEditing] = React.useState(false);
  const peek = usePanelPeek(panelClosed);
  const workspaceEntries = railEntries(accounts, activeWorkspaceUserId, activeWorkspaceId, workspaces);
  const switchWorkspace = (entry: RailEntry) => {
    if (entry.active) return;
    if (entry.account.id === activeWorkspaceUserId) onSwitchWorkspace(entry.account.id, entry.workspace.id);
    else onSwitchAccount(entry.account.id);
  };

  const unreadNotificationsCount = useAppStore((state) => state.attention.unreadNotificationsCount);
  const arranged = React.useMemo(() => {
    const byKey = new Map<string, ArrangedSection>([
      ["inbox", { key: "inbox", title: "Inbox", icon: appIcons.inbox, section: null }],
      ["tasks", { key: "tasks", title: "Tasks", icon: appIcons.checkboxList, section: null }],
      ["agents", { key: "agents", title: "Agents", icon: appIcons.robot, section: null }],
    ]);
    for (const section of sections) {
      const key = sectionKey(section);
      if (key) byKey.set(key, { key, title: section.title, icon: sectionIcon(section), section });
    }
    return byKey;
  }, [sections]);
  const keys = [...arranged.keys()];
  const shownKeys = visibleKeys(keys, layout);
  const favorites = sections.find((section) => section.kind === "favorites") ?? null;
  const pageActions = React.useMemo<PageActions>(() => ({
    favoritePageIds: new Set(favorites?.items.map((item) => item.pageBlockId) ?? []),
    onCreateChild: onCreateChildPage,
    onCreateInSpace: (target, type) => {
      if (type === "page") onCreatePage(target);
      else if (type === "table") onCreateTable(target);
      else if (type === "agent") onCreateAgent(target);
      else if (type === "app") onCreateApp(target);
      else onCreateConversation(target);
    },
    onDeletePage,
    onNavigatePage,
    onToggleFavorite,
  }), [favorites, onCreateChildPage, onCreatePage, onCreateTable, onCreateAgent, onCreateApp, onCreateConversation, onDeletePage, onNavigatePage, onToggleFavorite]);

  const renderSection = (section: SidebarSection) => (
    <SidebarSectionView
      activePageId={activePageId}
      pageBlocks={pageBlocks}
      section={section}
      access={access}
      key={section.id}
      onMoveSidebarItems={onMoveSidebarItems}
      onMoveSidebarPage={onMoveSidebarPage}
      onCreateChildPage={onCreateChildPage}
      onCreatePage={onCreatePage}
      onNavigatePage={onNavigatePage}
      onOpenSpaceSettings={onOpenSpaceSettings}
    />
  );

  // Neighbouring navigation entries share one list, neighbouring spaces one "Spaces" heading.
  const groups: { kind: "nav" | "spaces" | "section"; keys: string[] }[] = [];
  for (const key of shownKeys) {
    const kind = key === "inbox" || key === "tasks" || key === "agents" ? "nav" : key.startsWith("space:") ? "spaces" : "section";
    const last = groups[groups.length - 1];
    if (last && last.kind === kind && kind !== "section") last.keys.push(key);
    else groups.push({ kind, keys: [key] });
  }

  return (
    <PageActionsContext.Provider value={pageActions}>
    <aside className="sidebar" data-peek={peek.shown || undefined} data-peeked={peek.peeked || undefined} data-closing={peek.closing || undefined}>
      {!railHidden && <WorkspaceRail entries={workspaceEntries} onAddAccount={onAddAccount} onSwitch={switchWorkspace} />}
      {panelClosed && onTogglePanel && (
        <button
          className="sidebar-toggle sidebar-open-button"
          type="button"
          aria-label="Open sidebar"
          title={`Open sidebar (${panelShortcut})`}
          onPointerEnter={peek.show}
          onPointerLeave={peek.leaveButton}
          onClick={onTogglePanel}
        >
          <AppIcon icon={appIcons.hamburger} size={22} />
        </button>
      )}
      <div
        className="sidebar-panel"
        onPointerEnter={panelClosed ? peek.show : undefined}
        onPointerLeave={panelClosed ? peek.hide : undefined}
      >
        <div className="sidebar-top">
          <SidebarHeader
            editing={editing}
            workspaceName={workspaceName}
            panelClosed={panelClosed}
            workspaces={railHidden ? workspaceEntries : null}
            onAddAccount={onAddAccount}
            onSwitchWorkspace={switchWorkspace}
            onEdit={() => setEditing(true)}
            onDone={() => setEditing(false)}
            onLogout={onLogout}
            onOpenSettings={onOpenSettings}
            onTogglePanel={onTogglePanel}
            railHidden={railHidden}
            onToggleRail={onToggleRail}
          />
        </div>

        {editing ? (
          <SidebarEditor
            arranged={arranged}
            favorites={favorites}
            keys={keys}
            layout={layout}
            onChangeLayout={onChangeLayout}
            onMoveFavorites={onMoveSidebarItems}
            onRemoveFavorite={onRemoveSidebarItem}
          />
        ) : (
          <div className="sidebar-scroll">
            <div className="sidebar-search-row">
              <button type="button" className="sidebar-search-trigger" onClick={onOpenSearch}>
                <AppIcon icon={appIcons.search} size={15} />
                <span>Search</span>
                <kbd>{typeof navigator !== "undefined" && /Mac/i.test(navigator.platform) ? "⌘K" : "Ctrl K"}</kbd>
              </button>
            </div>
            <nav className="page-nav" aria-label="Pages">
              {groups.map((group) => {
                if (group.kind === "nav") {
                  return (
                    <div className="sidebar-primary-nav" key={group.keys.join()}>
                      {group.keys.map((key) =>
                        key === "inbox" ? (
                          <button type="button" key={key} data-active={activeInbox} onClick={onNavigateInbox}>
                            <AppIcon icon={appIcons.inbox} />
                            <span>Inbox</span>
                            {unreadNotificationsCount > 0 && (
                              <span className="sidebar-inbox-badge">
                                {unreadNotificationsCount > 99 ? "99+" : unreadNotificationsCount}
                              </span>
                            )}
                          </button>
                        ) : key === "tasks" ? (
                          <button type="button" key={key} data-active={activeTasks} onClick={onNavigateTasks}>
                            <AppIcon icon={appIcons.checkboxList} />
                            <span>Tasks</span>
                          </button>
                        ) : (
                          <SidebarAgents key={key} activePath={activeAgentsPath} onNavigate={onNavigateAgents} />
                        ),
                      )}
                    </div>
                  );
                }
                if (group.kind === "spaces") {
                  return (
                    <div className="sidebar-spaces-group" key={group.keys.join()}>
                      <SectionHeading title="Spaces" collapsed={spacesCollapsed} onToggle={toggleSpaces} />
                      {!spacesCollapsed && group.keys.map((key) => renderSection(arranged.get(key)!.section!))}
                    </div>
                  );
                }
                const section = arranged.get(group.keys[0])!.section!;
                // Favorites shows once it has pages; editing mode tells how to add them.
                if (section.kind === "favorites" && section.items.length === 0) return null;
                return renderSection(section);
              })}
            </nav>
          </div>
        )}

        <button type="button" className="sidebar-trash-button" onClick={onOpenTrash}>
          <AppIcon icon={appIcons.trash} size={15} />
          <span>Trash</span>
        </button>

        <div className="sidebar-footer">
          <SidebarStatus />
          <CreateMenu
            disabled={pending}
            sections={sections}
            access={access}
            onCreateConversation={onCreateConversation}
            onCreateAgent={onCreateAgent}
            onCreateApp={onCreateApp}
            onCreateTable={onCreateTable}
            onCreateTask={onCreateTask}
            onCreatePage={onCreatePage}
          />
        </div>
      </div>
    </aside>
    </PageActionsContext.Provider>
  );
});

type PageActions = {
  favoritePageIds: Set<string>;
  onCreateChild: (parent: StoredBlock, type?: ChildType) => void;
  onCreateInSpace: (target: SpaceTarget, type: ChildType) => void;
  onDeletePage: (page: StoredBlock) => void;
  onNavigatePage: (pageId: string) => void;
  onToggleFavorite: (page: StoredBlock) => void;
};

/** What a page's right-click menu and "+" menu do, for every page row of the sidebar. */
const PageActionsContext = React.createContext<PageActions | null>(null);

const CHILD_TYPES: { type: ChildType; label: string; icon: typeof appIcons.page }[] = [
  { type: "page", label: "Page", icon: appIcons.page },
  { type: "table", label: "Table", icon: appIcons.table },
  { type: "conversation", label: "Conversation", icon: appIcons.conversation },
  { type: "agent", label: "Agent", icon: appIcons.robot },
  { type: "app", label: "App", icon: appIcons.window },
];

function ChildTypeItems({ onSelect }: { onSelect: (type: ChildType) => void }) {
  const canManageApps = useAppStore((state) => hasCapability(state.authorization.access.workspace, "manage_apps"));
  return <>
    {CHILD_TYPES.filter(({ type }) => type !== "app" || canManageApps).map(({ type, label, icon }) => (
      <MenuItem key={type} textValue={label} onAction={() => onSelect(type)}>
        <AppIcon icon={icon} />
        {label}
      </MenuItem>
    ))}
  </>;
}

/** The "+" beside a page: what to add inside it. */
function AddInsideButton({ page, title }: { page: StoredBlock; title: string }) {
  const actions = React.useContext(PageActionsContext)!;
  return (
    <Menu
      aria-label={`Add inside ${title}`}
      trigger={
        <TriggerButton className="page-child-add" aria-label={`Add inside ${title}`}>
          <AppIcon icon={appIcons.plus} size={16} />
        </TriggerButton>
      }
    >
      <ChildTypeItems onSelect={(type) => actions.onCreateChild(page, type)} />
    </Menu>
  );
}

/** The "+" beside a space: what to add at its top. */
function AddToSpaceButton({ target }: { target: SpaceTarget }) {
  const actions = React.useContext(PageActionsContext)!;
  return (
    <Menu
      aria-label={`Add to ${target.name}`}
      trigger={
        <TriggerButton className="page-child-add" aria-label={`Add to ${target.name}`}>
          <AppIcon icon={appIcons.plus} size={16} />
        </TriggerButton>
      }
    >
      <ChildTypeItems onSelect={(type) => actions.onCreateInSpace(target, type)} />
    </Menu>
  );
}

/** A page row's right-click menu. */
function PageContextMenu({ page, children }: { page: StoredBlock; children: React.ReactElement }) {
  const actions = React.useContext(PageActionsContext)!;
  const access = useAppStore((state) => state.authorization.access);
  const canManageApps = hasCapability(access.workspace, "manage_apps");
  const title = page.text || structuralBlockFallbackTitle(page);
  const canCreateChild =
    page.type !== "table" &&
    page.type !== "agent" &&
    page.type !== "app" &&
    hasCapability(access.resources[page.id], "create_child");
  const canDelete = (page.type !== "app" || canManageApps) && hasCapability(access.resources[page.id], "delete_content");
  const favorite = actions.favoritePageIds.has(page.id);

  return (
    <ContextMenu
      label={title}
      items={() => <>
        <MenuItem onAction={() => actions.onNavigatePage(page.id)}>
          <AppIcon icon={structuralBlockIcon(page)} />
          Open
        </MenuItem>
        {canCreateChild && (
          <Submenu label="Add inside" icon={<AppIcon icon={appIcons.plus} />}>
            <ChildTypeItems onSelect={(type) => actions.onCreateChild(page, type)} />
          </Submenu>
        )}
        <MenuItem onAction={() => actions.onToggleFavorite(page)}>
          <AppIcon icon={favorite ? appIcons.starFilled : appIcons.star} />
          {favorite ? "Remove from favorites" : "Add to favorites"}
        </MenuItem>
        <MenuItem onAction={() => void navigator.clipboard?.writeText(new URL(`/p/${encodeURIComponent(page.id)}`, window.location.href).href)}>
          <AppIcon icon={appIcons.link} />
          Copy link
        </MenuItem>
        <MenuSeparator />
        <MenuItem className="is-danger" isDisabled={!canDelete} onAction={() => actions.onDeletePage(page)}>
          <AppIcon icon={appIcons.trash} />
          Delete
        </MenuItem>
      </>}
    >
      {children}
    </ContextMenu>
  );
}

function sectionIcon(section: SidebarSection): typeof appIcons.page {
  switch (section.kind) {
    case "favorites": return appIcons.star;
    case "private": return appIcons.lock;
    case "space": return appIcons.folder;
    case "shared": return appIcons.userAdd;
    default: return appIcons.clock;
  }
}

/** Reads the sync state itself: it changes with every edit, the rest of the sidebar doesn't. */
function SidebarStatus() {
  const syncStatus = useAppStore((state) => state.sync.status);
  const storageStatus = useAppStore((state) => state.sync.storageStatus);
  const pendingOutboxCount = useAppStore((state) => state.sync.pendingOutboxCount);
  // Each edit is pending for a moment until the server has it; only edits that stay pending show.
  const [showPending, setShowPending] = React.useState(false);
  React.useEffect(() => {
    if (pendingOutboxCount === 0) {
      setShowPending(false);
      return;
    }
    const timer = window.setTimeout(() => setShowPending(true), 1_000);
    return () => window.clearTimeout(timer);
  }, [pendingOutboxCount === 0]);
  const shownPending = showPending ? pendingOutboxCount : 0;

  return (
    <div className="sidebar-status">
      <span
        className="sidebar-status-dot"
        data-state={syncStatus === "idle" && shownPending === 0 ? "idle" : "active"}
        aria-hidden="true"
      />
      <span>{syncStatus === "idle" ? "Up to date" : syncStatus}</span>
      {shownPending > 0 && <span className="sidebar-status-count">{shownPending} pending</span>}
      <span className="sr-only">Storage: {storageStatus}. Outbox: {pendingOutboxCount}.</span>
      <UnsavedChangesButton />
    </div>
  );
}

function CreateMenu({
  access,
  disabled,
  sections,
  onCreateTable,
  onCreateTask,
  onCreateConversation,
  onCreateAgent,
  onCreateApp,
  onCreatePage,
}: {
  access: import("db-js").AccessSnapshot;
  disabled: boolean;
  sections: SidebarSection[];
  onCreateConversation: (target: SpaceTarget) => void;
  onCreateAgent: (target: SpaceTarget) => void;
  onCreateApp: (target: SpaceTarget) => void;
  onCreateTable: (target: SpaceTarget) => void;
  onCreateTask: () => void;
  onCreatePage: (target: SpaceTarget) => void;
}) {
  const [open, setOpen] = React.useState(false);
  const targets = sections
    .filter(
      (section) =>
        (section.kind === "private" || section.kind === "space") &&
        section.spaceId &&
        hasCapability(access.spaces[section.spaceId], "create_resource"),
    )
    .map((section) => ({ spaceId: section.spaceId!, personal: section.kind === "private", name: section.title }));
  const [spaceId, setSpaceId] = React.useState("");
  const selected = targets.find((target) => target.spaceId === spaceId) ?? targets[0];

  return (
    <div className="create-menu">
      <Popover
        className="create-menu-dropdown"
        placement="top end"
        aria-label="New"
        isOpen={open}
        onOpenChange={setOpen}
        trigger={
          <TriggerButton
            className="button new-page-button"
            data-variant="ghost"
            isDisabled={disabled}
            aria-label="New"
          >
            <AppIcon icon={appIcons.plus} />
          </TriggerButton>
        }
      >
        {(close) => (
          <>
            {targets.length > 0 && (
              <label className="create-space-select">
                <span>Create in</span>
                <select value={selected?.spaceId ?? ""} onChange={(event) => setSpaceId(event.currentTarget.value)}>
                  {targets.map((target) => <option key={target.spaceId} value={target.spaceId}>{target.name}</option>)}
                </select>
              </label>
            )}
            <MenuList aria-label="Create">
              {targets.length > 0 && (
                <>
                  <MenuItem className="create-menu-item" onAction={() => { close(); if (selected) onCreatePage(selected); }}>
                    <AppIcon className="page-icon" icon={appIcons.page} />
                    <span>Page</span>
                  </MenuItem>
                  <MenuItem className="create-menu-item" onAction={() => { close(); if (selected) onCreateTable(selected); }}>
                    <AppIcon className="page-icon" icon={appIcons.table} />
                    <span>Table</span>
                  </MenuItem>
                  <MenuItem className="create-menu-item" onAction={() => { close(); if (selected) onCreateConversation(selected); }}>
                    <AppIcon className="page-icon" icon={appIcons.conversation} />
                    <span>Conversation</span>
                  </MenuItem>
                  <MenuItem className="create-menu-item" onAction={() => { close(); if (selected) onCreateAgent(selected); }}>
                    <AppIcon className="page-icon" icon={appIcons.robot} />
                    <span>Agent</span>
                  </MenuItem>
                  {hasCapability(access.workspace, "manage_apps") && (
                    <MenuItem className="create-menu-item" onAction={() => { close(); if (selected) onCreateApp(selected); }}>
                      <AppIcon className="page-icon" icon={appIcons.window} />
                      <span>App</span>
                    </MenuItem>
                  )}
                  <MenuSeparator />
                </>
              )}
              <MenuItem className="create-menu-item" onAction={() => { close(); onCreateTask(); }}>
                <AppIcon className="page-icon" icon={appIcons.checkboxList} />
                <span>Task</span>
              </MenuItem>
            </MenuList>
          </>
        )}
      </Popover>
    </div>
  );
}

const RAIL_COLORS = ["blue", "green", "purple", "orange", "pink", "red", "yellow", "brown"];

/** A color for a workspace that stays the same: from its id. */
function railColor(id: string): string {
  let hash = 0;
  for (const char of id) hash = (hash * 31 + char.charCodeAt(0)) | 0;
  return RAIL_COLORS[Math.abs(hash) % RAIL_COLORS.length];
}

type RailEntry = { account: LocalAccount; workspace: StoredWorkspace; active: boolean };

/** The workspace of every signed-in account: the active account's as it is now. */
function railEntries(
  accounts: LocalAccount[],
  activeWorkspaceUserId: string | null,
  activeWorkspaceId: string,
  workspaces: StoredWorkspace[],
): RailEntry[] {
  return accounts.flatMap((account) => {
    const workspace =
      account.id === activeWorkspaceUserId && workspaces[0]?.id === activeWorkspaceId ? workspaces[0] : account.workspace;
    return workspace ? [{ account, workspace, active: account.id === activeWorkspaceUserId && workspace.id === activeWorkspaceId }] : [];
  });
}

function railStyle(workspace: StoredWorkspace): React.CSSProperties {
  const color = railColor(workspace.id);
  return { "--rail-bg": `var(--color-${color}-bg)`, "--rail-fg": `var(--color-${color})` } as React.CSSProperties;
}

function railLetter(workspace: StoredWorkspace): string {
  return firstGrapheme(workspace.name.trim()).toUpperCase() || "W";
}

/** The workspaces of every signed-in account, as Discord shows its servers. */
function WorkspaceRail({ entries, onAddAccount, onSwitch }: { entries: RailEntry[]; onAddAccount: () => void; onSwitch: (entry: RailEntry) => void }) {
  return (
    <nav className="workspace-rail" aria-label="Workspaces">
      {entries.map((entry) => (
        <button
          className="workspace-rail-item"
          key={`${entry.account.id}:${entry.workspace.id}`}
          type="button"
          aria-current={entry.active ? "true" : undefined}
          aria-label={`${entry.workspace.name} (${entry.account.email})`}
          title={`${entry.workspace.name}\n${entry.account.email}`}
          style={railStyle(entry.workspace)}
          onClick={() => onSwitch(entry)}
        >
          {railLetter(entry.workspace)}
        </button>
      ))}
      <span className="workspace-rail-separator" aria-hidden="true" />
      <button className="workspace-rail-item workspace-rail-add" type="button" aria-label="Log in or register" title="Log in or register" onClick={onAddAccount}>
        <AppIcon icon={appIcons.plus} size={20} />
      </button>
    </nav>
  );
}

/**
 * The closed panel, shown over the page while the pointer is on its button or on it. It stays
 * while a menu it opened is open, and goes a moment after the pointer left. Right after closing it
 * slides out (`closing`, as long as the CSS transition) and doesn't show until the pointer has
 * left the button it was closed with.
 */
function usePanelPeek(panelClosed: boolean) {
  const [shown, setShown] = React.useState(false);
  // Shown since the panel was closed: from then on it fades out when hidden.
  const [peeked, setPeeked] = React.useState(false);
  const [closing, setClosing] = React.useState(false);
  const timer = React.useRef<number | undefined>(undefined);
  const suppressed = React.useRef(false);
  const wasClosed = React.useRef(panelClosed);
  React.useLayoutEffect(() => {
    window.clearTimeout(timer.current);
    setShown(false);
    setPeeked(false);
    if (panelClosed === wasClosed.current) return;
    wasClosed.current = panelClosed;
    suppressed.current = panelClosed;
    if (!panelClosed) return setClosing(false);
    setClosing(true);
    const done = window.setTimeout(() => setClosing(false), 200);
    return () => window.clearTimeout(done);
  }, [panelClosed]);
  React.useEffect(() => () => window.clearTimeout(timer.current), []);
  const show = React.useCallback(() => {
    if (suppressed.current) return;
    window.clearTimeout(timer.current);
    setShown(true);
    setPeeked(true);
  }, []);
  const hide = React.useCallback(() => {
    window.clearTimeout(timer.current);
    const check = () => {
      if (document.querySelector(".overlay-popover, .overlay-modal")) timer.current = window.setTimeout(check, 300);
      else setShown(false);
    };
    timer.current = window.setTimeout(check, 300);
  }, []);
  // The panel moving away from under the pointer counts as leaving it: only the button ends this.
  const leaveButton = React.useCallback(() => {
    suppressed.current = false;
    hide();
  }, [hide]);
  return { shown, peeked, closing, show, hide, leaveButton };
}

function SidebarHeader({
  editing,
  workspaceName,
  panelClosed,
  railHidden,
  workspaces,
  onAddAccount,
  onSwitchWorkspace,
  onEdit,
  onDone,
  onLogout,
  onOpenSettings,
  onTogglePanel,
  onToggleRail,
}: {
  editing: boolean;
  workspaceName: string;
  panelClosed: boolean;
  railHidden: boolean;
  /** The workspaces to switch between here, while the rail is hidden. */
  workspaces: RailEntry[] | null;
  onAddAccount: () => void;
  onSwitchWorkspace: (entry: RailEntry) => void;
  onEdit: () => void;
  onDone: () => void;
  onLogout: () => void;
  onOpenSettings: () => void;
  onTogglePanel?: () => void;
  onToggleRail?: () => void;
}) {
  if (editing) {
    return (
      <div className="sidebar-header">
        <span className="sidebar-header-name">Edit sidebar</span>
        <button className="sidebar-done" type="button" onClick={onDone}>Done</button>
      </div>
    );
  }
  return (
    <div className="sidebar-header">
      {/* In the place of the open button (`sidebar-open-button`), at the same size. */}
      {onTogglePanel && !panelClosed && (
        <button className="sidebar-toggle" type="button" aria-label="Close sidebar" title={`Close sidebar (${panelShortcut})`} onClick={onTogglePanel}>
          <AppIcon icon={appIcons.chevronsLeft} size={22} />
        </button>
      )}
      <Menu
        aria-label="Workspace"
        trigger={
          <TriggerButton className="workspace-button">
            <span className="workspace-button-label">{workspaceName}</span>
            <AppIcon icon={appIcons.chevronDown} size={16} />
          </TriggerButton>
        }
      >
        {workspaces && <>
          <MenuGroup title="Workspaces" aria-label="Workspaces">
            {workspaces.map((entry) => (
              <MenuItem
                key={`${entry.account.id}:${entry.workspace.id}`}
                textValue={entry.workspace.name}
                className="workspace-menu-item"
                onAction={() => onSwitchWorkspace(entry)}
              >
                <span className="workspace-menu-badge" style={railStyle(entry.workspace)}>{railLetter(entry.workspace)}</span>
                <span className="workspace-menu-name">
                  <span>{entry.workspace.name}</span>
                  <small>{entry.account.email}</small>
                </span>
                {entry.active && <AppIcon icon={appIcons.check} />}
              </MenuItem>
            ))}
            <MenuItem onAction={onAddAccount}>
              <AppIcon icon={appIcons.plus} />
              Log in or register
            </MenuItem>
          </MenuGroup>
          <MenuSeparator />
        </>}
        <MenuItem onAction={onOpenSettings}>
          <AppIcon icon={appIcons.settings} />
          Settings
        </MenuItem>
        <MenuItem onAction={onEdit}>
          <AppIcon icon={appIcons.edit} />
          Edit sidebar
        </MenuItem>
        {onToggleRail && (
          <MenuItem onAction={onToggleRail}>
            <AppIcon icon={railHidden ? appIcons.eye : appIcons.eyeOff} />
            {railHidden ? "Show workspaces" : "Hide workspaces"}
          </MenuItem>
        )}
        <MenuSeparator />
        <MenuItem onAction={onLogout}>
          <AppIcon icon={appIcons.logout} />
          Log out
        </MenuItem>
      </Menu>
    </div>
  );
}

/**
 * Editing mode: the sections, dragged into order and shown or hidden, and Favorites, dragged into
 * order or removed. Changes apply at once; Done leaves.
 */
function SidebarEditor({
  arranged,
  favorites,
  keys,
  layout,
  onChangeLayout,
  onMoveFavorites,
  onRemoveFavorite,
}: {
  arranged: Map<string, ArrangedSection>;
  favorites: SidebarSection | null;
  keys: string[];
  layout: SidebarLayout | null;
  onChangeLayout: (layout: SidebarLayout) => void;
  onMoveFavorites: (itemIds: string[]) => void;
  onRemoveFavorite: (itemId: string) => void;
}) {
  const order = orderedKeys(keys, layout);
  const hidden = new Set(layout?.hidden ?? []);
  const sectionDrag = useDragAndDrop({
    getItems: (dragged) => [...dragged].map((key) => ({ "text/plain": String(key) })),
    onReorder: (event) =>
      onChangeLayout(withOrder(layout, moveKeys(order, [...event.keys].map(String), String(event.target.key), event.target.dropPosition === "after" ? "after" : "before"))),
  });
  const favoriteItems = favorites?.items.filter((item) => item.page) ?? [];
  const favoriteIds = favoriteItems.map((item) => item.id);
  const favoriteDrag = useDragAndDrop({
    getItems: (dragged) => [...dragged].map((key) => ({ "text/plain": String(key) })),
    onReorder: (event) =>
      onMoveFavorites(moveKeys(favoriteIds, [...event.keys].map(String), String(event.target.key), event.target.dropPosition === "after" ? "after" : "before")),
  });

  return (
    <div className="sidebar-scroll sidebar-editor">
      <div className="sidebar-section-title">Sections</div>
      <GridList className="sidebar-edit-list" aria-label="Sections" items={order.map((key) => arranged.get(key)!)} dragAndDropHooks={sectionDrag.dragAndDropHooks}>
        {(entry) => (
          <GridListItem id={entry.key} textValue={entry.title} className="sidebar-edit-row" data-hidden={hidden.has(entry.key) || undefined}>
            <AriaButton slot="drag" className="sidebar-edit-grip" aria-label={`Move ${entry.title}`}>
              <AppIcon icon={appIcons.grip} size={16} />
            </AriaButton>
            <AppIcon className="page-icon" icon={entry.icon} />
            <span className="sidebar-edit-name">{entry.title}</span>
            <AriaButton
              className="sidebar-edit-action"
              aria-label={hidden.has(entry.key) ? `Show ${entry.title}` : `Hide ${entry.title}`}
              onPress={() => onChangeLayout(toggleHidden(layout, entry.key, !hidden.has(entry.key)))}
            >
              <AppIcon icon={hidden.has(entry.key) ? appIcons.eyeOff : appIcons.eye} size={16} />
            </AriaButton>
          </GridListItem>
        )}
      </GridList>

      <div className="sidebar-section-title">Favorites</div>
      {favoriteItems.length === 0 ? (
        <p className="sidebar-edit-empty">Add pages with "Add to favorites" in their page menu.</p>
      ) : (
        <GridList className="sidebar-edit-list" aria-label="Favorites" items={favoriteItems} dragAndDropHooks={favoriteDrag.dragAndDropHooks}>
          {(item) => {
            const title = item.page!.text || structuralBlockFallbackTitle(item.page!);
            return (
              <GridListItem id={item.id} textValue={title} className="sidebar-edit-row">
                <AriaButton slot="drag" className="sidebar-edit-grip" aria-label={`Move ${title}`}>
                  <AppIcon icon={appIcons.grip} size={16} />
                </AriaButton>
                <BlockIcon block={item.page!} />
                <span className="sidebar-edit-name">{title}</span>
                <AriaButton className="sidebar-edit-action" aria-label={`Remove ${title} from favorites`} onPress={() => onRemoveFavorite(item.id)}>
                  <AppIcon icon={appIcons.close} size={15} />
                </AriaButton>
              </GridListItem>
            );
          }}
        </GridList>
      )}
    </div>
  );
}

/** A section's heading: closes and opens the section, remembered on this device. */
function SectionHeading({ title, collapsed, onToggle }: { title: string; collapsed: boolean; onToggle: () => void }) {
  return (
    <button className="sidebar-section-title" type="button" aria-expanded={!collapsed} onClick={onToggle}>
      <span>{title}</span>
      <AppIcon className="sidebar-section-chevron" icon={collapsed ? appIcons.chevronRight : appIcons.chevronDown} size={14} />
    </button>
  );
}

function useSectionCollapsed(key: string): [boolean, () => void] {
  const storageKey = `draftet.sidebar.collapsed.${key}`;
  const [collapsed, setCollapsed] = React.useState(() => {
    try {
      return localStorage.getItem(storageKey) === "1";
    } catch {
      return false;
    }
  });
  const toggle = React.useCallback(() => {
    setCollapsed((value) => {
      try {
        if (value) localStorage.removeItem(storageKey);
        else localStorage.setItem(storageKey, "1");
      } catch {
        // Not remembered.
      }
      return !value;
    });
  }, [storageKey]);
  return [collapsed, toggle];
}

function SidebarSectionView({
  access,
  activePageId,
  section,
  onNavigatePage,
  onMoveSidebarItems,
  onMoveSidebarPage,
  onCreateChildPage,
  onCreatePage,
  onOpenSpaceSettings,
  pageBlocks,
}: {
  access: import("db-js").AccessSnapshot;
  activePageId: string | null;
  pageBlocks: StoredBlock[];
  section: SidebarSection;
  onNavigatePage: (pageId: string) => void;
  onMoveSidebarItems: (itemIds: string[]) => void;
  onMoveSidebarPage: (
    page: StoredBlock,
    target: StoredBlock,
    position: "before" | "after" | "inside",
    sourceSidebarItemId: string | null,
    targetSidebarItemId: string | null,
    targetSidebarItemIds: string[],
  ) => void;
  onCreateChildPage: (parent: StoredBlock, type?: ChildType) => void;
  onCreatePage: (target: SpaceTarget) => void;
  onOpenSpaceSettings?: (spaceId: string) => void;
}) {
  const [collapsedPageIds, setCollapsedPageIds] = React.useState<Record<string, true>>({});
  const [spaceCollapsed, setSpaceCollapsed] = React.useState(section.kind === "space" && section.collapsed);
  const [sectionCollapsed, toggleSection] = useSectionCollapsed(section.kind);
  const [draggedPage, setDraggedPage] = React.useState<{ blockId: string; sidebarItemId: string | null } | null>(null);
  const [dropTarget, setDropTarget] = React.useState<{ blockId: string; position: "before" | "after" | "inside" } | null>(null);
  const canCreateInSpace = Boolean(
    section.spaceId && hasCapability(access.spaces[section.spaceId], "create_resource"),
  );
  const canManageThisSpace = Boolean(
    section.kind === "space" &&
      section.spaceId &&
      onOpenSpaceSettings &&
      (hasCapability(access.workspace, "manage_space") ||
        hasCapability(access.spaces[section.spaceId], "manage_space") ||
        hasCapability(access.spaces[section.spaceId], "manage_space_roles")),
  );

  const pageItems = React.useMemo(() => section.items.filter((item) => item.page), [section.items]);
  const sidebarPageBlocks = React.useMemo(
    () => pageItems.flatMap((item) => (item.page ? [item.page] : [])),
    [pageItems],
  );
  const availablePageBlocks = React.useMemo(
    // The structure on this device is newer than the sections' copies of their pages.
    () => mergeBlocksById([...sidebarPageBlocks, ...pageBlocks]),
    [pageBlocks, sidebarPageBlocks],
  );
  const childPagesByParent = React.useMemo(() => groupChildPagesByParent(availablePageBlocks), [availablePageBlocks]);
  const blocksById = React.useMemo(() => new Map(availablePageBlocks.map((block) => [block.id, block])), [availablePageBlocks]);
  // The items' pages as the structure on this device has them now.
  const shownItems = React.useMemo(
    () =>
      pageItems.map((item) => {
        const page = blocksById.get(item.pageBlockId);
        return page && page !== item.page ? { ...item, page } : item;
      }),
    [pageItems, blocksById],
  );
  const topLevelItemByPageId = React.useMemo(
    () => new Map(pageItems.map((item) => [item.pageBlockId, item.id])),
    [pageItems],
  );
  const topLevelItemIds = pageItems.map((item) => item.id);

  function movePage(target: StoredBlock, position: "before" | "after" | "inside") {
    if (!draggedPage || draggedPage.blockId === target.id || section.kind === "recent" || section.kind === "favorites") return;
    const page = blocksById.get(draggedPage.blockId);
    if (
      !page ||
      // Tables, apps and agents do not accept arbitrary pages inside them.
      (position === "inside" && (target.type === "table" || target.type === "app" || target.type === "agent")) ||
      !hasCapability(access.resources[page.id], "edit_content") ||
      (position === "inside" && !hasCapability(access.resources[target.id], "create_child")) ||
      (position !== "inside" && target.parentId &&
        !hasCapability(access.resources[target.parentId], "edit_content")) ||
      isSidebarDescendant(target.id, page.id, blocksById)
    ) return;

    // Only Private keeps the order of its top-level pages as the user's sidebar items; a space's
    // items are its pages, listed by the server.
    const targetItemId = section.kind === "private" ? topLevelItemByPageId.get(target.id) : undefined;
    const orderedItemIds =
      section.kind !== "private"
        ? []
        : draggedPage.sidebarItemId && targetItemId
          ? reorderIds(topLevelItemIds, draggedPage.sidebarItemId, targetItemId, position === "after" ? "after" : "before")
          : topLevelItemIds;

    onMoveSidebarPage(page, target, position, draggedPage.sidebarItemId, targetItemId ?? null, orderedItemIds);
  }

  return (
    <div className="sidebar-section">
      {section.kind === "space" ? (
        <div className="sidebar-space-row">
          <button
            className="page-link sidebar-space-toggle"
            type="button"
            aria-expanded={!spaceCollapsed}
            onClick={() => setSpaceCollapsed((value) => !value)}
          >
            <span className="page-leading" data-has-toggle="true">
              <AppIcon className="page-icon" icon={appIcons.folder} />
              <AppIcon
                className="page-toggle-indicator"
                icon={spaceCollapsed ? appIcons.chevronRight : appIcons.chevronDown}
                size={15}
              />
            </span>
            <span className="page-link-label">{section.title}</span>
            <span aria-hidden="true" />
          </button>
          <div className="sidebar-space-actions">
            {canManageThisSpace && section.spaceId && onOpenSpaceSettings && (
              <button
                type="button"
                className="page-child-add sidebar-space-settings-btn"
                aria-label={`Space settings for ${section.title}`}
                title="Space settings & access"
                onClick={() => onOpenSpaceSettings(section.spaceId!)}
              >
                <AppIcon icon={appIcons.settings} size={14} />
              </button>
            )}
            {canCreateInSpace && section.spaceId && <AddToSpaceButton target={{ spaceId: section.spaceId, personal: false, name: section.title }} />}
          </div>
        </div>
      ) : (
        <SectionHeading title={section.title} collapsed={sectionCollapsed} onToggle={toggleSection} />
      )}
      {(section.kind === "space" ? spaceCollapsed : sectionCollapsed) ? null : section.items.length === 0 ? (
        <div className={section.kind === "space" ? "sidebar-empty sidebar-space-empty" : "sidebar-empty"}>
          <span aria-hidden="true" />
          <span>No pages</span>
        </div>
      ) : section.kind === "recent" || section.kind === "favorites" ? (
        <div className="sidebar-section-items">
          {shownItems.map((item) =>
            item.page ? (
              <PageContextMenu page={item.page} key={item.id}>
                <PageLink
                  className="page-link"
                  data-active={activePageId === item.page.id}
                  pageId={item.page.id}
                  onNavigate={onNavigatePage}
                >
                  <span className="page-leading">
                    <BlockIcon block={item.page} />
                  </span>
                  <span>{item.page.text || structuralBlockFallbackTitle(item.page)}</span>
                </PageLink>
              </PageContextMenu>
            ) : null,
          )}
        </div>
      ) : (
        <div
          className="sidebar-section-items"
          onDragOver={(event) => {
            if (section.kind === "recent" || !draggedPage) return;
            const target = nearestSidebarDropTarget(event, blocksById);
            if (!target || target.block.id === draggedPage.blockId) return;

            event.preventDefault();
            setDropTarget({ blockId: target.block.id, position: target.position });
          }}
          onDragLeave={(event) => {
            if (event.currentTarget.contains(event.relatedTarget as Node | null)) return;
            setDropTarget(null);
          }}
          onDrop={(event) => {
            event.preventDefault();
            const target = dropTarget
              ? { block: blocksById.get(dropTarget.blockId), position: dropTarget.position }
              : nearestSidebarDropTarget(event, blocksById);
            if (target?.block) movePage(target.block, target.position);
            setDropTarget(null);
            setDraggedPage(null);
          }}
        >
          {shownItems.map((item) =>
            item.page ? (
              <SidebarPageTreeRow
                activePageId={activePageId}
                block={item.page}
                access={access}
                childPagesByParent={childPagesByParent}
                collapsedPageIds={collapsedPageIds}
                depth={section.kind === "space" ? 1 : 0}
                dropTarget={dropTarget}
                key={item.id}
                sidebarItemId={section.kind === "private" ? item.id : null}
                onDragEnd={() => {
                  setDropTarget(null);
                  setDraggedPage(null);
                }}
                onDragStart={(blockId, sidebarItemId, event) => {
                  setDraggedPage({ blockId, sidebarItemId });
                  event.dataTransfer.effectAllowed = "move";
                  event.dataTransfer.setData("text/plain", blockId);
                }}
                onCreateChildPage={onCreateChildPage}
                onNavigatePage={onNavigatePage}
                onToggleCollapsed={(pageId) =>
                  setCollapsedPageIds((state) => {
                    const next = { ...state };
                    if (next[pageId]) delete next[pageId];
                    else next[pageId] = true;
                    return next;
                  })
                }
              />
            ) : null,
          )}
        </div>
      )}
    </div>
  );
}

function SidebarPageTreeRow({
  access,
  activePageId,
  block,
  childPagesByParent,
  collapsedPageIds,
  depth,
  dropTarget,
  sidebarItemId,
  onDragEnd,
  onDragStart,
  onCreateChildPage,
  onNavigatePage,
  onToggleCollapsed,
}: {
  access: import("db-js").AccessSnapshot;
  activePageId: string | null;
  block: StoredBlock;
  childPagesByParent: Map<string, StoredBlock[]>;
  collapsedPageIds: Record<string, true>;
  depth: number;
  dropTarget: { blockId: string; position: "before" | "after" | "inside" } | null;
  sidebarItemId: string | null;
  onDragEnd: () => void;
  onDragStart: (blockId: string, sidebarItemId: string | null, event: React.DragEvent<HTMLElement>) => void;
  onCreateChildPage: (parent: StoredBlock, type?: ChildType) => void;
  onNavigatePage: (pageId: string) => void;
  onToggleCollapsed: (pageId: string) => void;
}) {
  const children = childPagesByParent.get(block.id) ?? [];
  const collapsed = collapsedPageIds[block.id] === true;
  const canEdit = hasCapability(access.resources[block.id], "edit_content");
  // A table's children are its rows and views; an app's are its owned tables; an agent has none.
  const canCreateChild =
    block.type !== "table" &&
    block.type !== "app" &&
    block.type !== "agent" &&
    hasCapability(access.resources[block.id], "create_child");
  const unreadCount = useAppStore((state) => state.attention.unreadByConversation[block.id] ?? 0);

  const title = block.text || structuralBlockFallbackTitle(block);

  return (
    <>
      <PageContextMenu page={block}>
      <div
        className="page-link"
        data-sidebar-page-id={block.id}
        data-active={activePageId === block.id}
        data-drop-position={dropTarget?.blockId === block.id ? dropTarget.position : undefined}
        draggable={canEdit}
        style={{ "--sidebar-page-depth": depth } as React.CSSProperties}
        onDragEnd={onDragEnd}
        onDragStart={(event) => onDragStart(block.id, sidebarItemId, event)}
      >
        <span className="page-leading" data-has-toggle={children.length > 0}>
          <BlockIcon block={block} />
          {children.length > 0 && (
            <span
              className="page-toggle"
              role="button"
              tabIndex={0}
              onClick={(event) => {
                event.stopPropagation();
                onToggleCollapsed(block.id);
              }}
              onKeyDown={(event) => {
                if (event.key === "Enter" || event.key === " ") {
                  event.preventDefault();
                  event.stopPropagation();
                  onToggleCollapsed(block.id);
                }
              }}
            >
              <AppIcon icon={collapsed ? appIcons.chevronRight : appIcons.chevronDown} size={15} />
            </span>
          )}
        </span>
        <PageLink className="page-link-label" draggable={false} pageId={block.id} onNavigate={onNavigatePage}>
          {block.text || structuralBlockFallbackTitle(block)}
        </PageLink>
        {block.type === "conversation" && unreadCount > 0 && (
          <span className="page-unread-count" aria-label={`${unreadCount} unread messages`}>
            {unreadCount > 99 ? "99+" : unreadCount}
          </span>
        )}
        {canCreateChild && <AddInsideButton page={block} title={title} />}
      </div>
      </PageContextMenu>
      {!collapsed &&
        children.map((child) => (
          <SidebarPageTreeRow
            activePageId={activePageId}
            block={child}
            access={access}
            childPagesByParent={childPagesByParent}
            collapsedPageIds={collapsedPageIds}
            depth={depth + 1}
            dropTarget={dropTarget}
            key={child.id}
            sidebarItemId={null}
            onDragEnd={onDragEnd}
            onDragStart={onDragStart}
            onCreateChildPage={onCreateChildPage}
            onNavigatePage={onNavigatePage}
            onToggleCollapsed={onToggleCollapsed}
          />
        ))}
    </>
  );
}

function groupChildPagesByParent(blocks: StoredBlock[]): Map<string, StoredBlock[]> {
  const blocksById = new Map(blocks.map((block) => [block.id, block]));
  const result = new Map<string, StoredBlock[]>();

  for (const block of blocks) {
    if (!isStructuralSidebarBlock(block) || !block.parentId || !block.alive) continue;

    const parent = blocksById.get(block.parentId);
    if (!parent) continue;
    // A database lists its tables (its views are on its page); a table's rows are in its views.
    if (parent.type === "table") continue;
    // Branch pages sit below their original without being listed in it.
    if (!parent.children.includes(block.id)) continue;

    const pages = result.get(block.parentId) ?? [];
    pages.push(block);
    result.set(block.parentId, pages);
  }

  for (const [parentId, pages] of result) {
    const parent = blocksById.get(parentId);
    if (!parent) continue;

    const order = new Map(parent.children.map((id, index) => [id, index]));
    result.set(
      parentId,
      pages.sort((a, b) => (order.get(a.id) ?? Number.MAX_SAFE_INTEGER) - (order.get(b.id) ?? Number.MAX_SAFE_INTEGER)),
    );
  }

  return result;
}

function isStructuralSidebarBlock(block: StoredBlock): boolean {
  return block.type === "page" || block.type === "table" || block.type === "conversation" || block.type === "agent" || block.type === "app";
}

/** The page's own icon, else its type's. */
function BlockIcon({ block }: { block: StoredBlock }) {
  return parseIcon(block.properties.icon)
    ? <PageIcon className="page-icon" value={block.properties.icon} size={18} />
    : <AppIcon className="page-icon" icon={structuralBlockIcon(block)} />;
}

function structuralBlockIcon(block: StoredBlock): typeof appIcons.page {
  switch (block.type) {
    case "table":
      return appIcons.table;
    case "conversation":
      return appIcons.conversation;
    case "agent":
      return appIcons.robot;
    case "app":
      return appIcons.window;
    default:
      return appIcons.page;
  }
}

function structuralBlockFallbackTitle(block: StoredBlock): string {
  switch (block.type) {
    case "table":
      return "Untitled table";
    case "conversation":
      return "Untitled conversation";
    case "agent":
      return "Untitled agent";
    case "app":
      return "Untitled app";
    default:
      return "Untitled";
  }
}

function mergeBlocksById(blocks: StoredBlock[]): StoredBlock[] {
  return Array.from(new Map(blocks.map((block) => [block.id, block])).values());
}

function reorderIds(
  ids: string[],
  draggedId: string,
  targetId: string,
  position: "before" | "after",
): string[] {
  const withoutDragged = ids.filter((id) => id !== draggedId);
  const targetIndex = withoutDragged.indexOf(targetId);
  if (targetIndex === -1) return ids;

  const insertIndex = position === "before" ? targetIndex : targetIndex + 1;
  return [...withoutDragged.slice(0, insertIndex), draggedId, ...withoutDragged.slice(insertIndex)];
}

function nearestSidebarDropTarget(
  event: React.DragEvent<HTMLElement>,
  blocksById: Map<string, StoredBlock>,
): { block: StoredBlock; position: "before" | "after" | "inside" } | null {
  let nearest: { block: StoredBlock; position: "before" | "after" | "inside"; distance: number } | null = null;

  for (const element of event.currentTarget.querySelectorAll<HTMLElement>("[data-sidebar-page-id]")) {
    const blockId = element.dataset.sidebarPageId;
    const block = blockId ? blocksById.get(blockId) : null;
    if (!block) continue;
    if (!element) continue;

    const rect = element.getBoundingClientRect();
    const topZone = rect.top + rect.height * 0.3;
    const bottomZone = rect.top + rect.height * 0.7;
    const position = event.clientY < topZone ? "before" : event.clientY > bottomZone ? "after" : "inside";
    const anchor = position === "before" ? rect.top : position === "after" ? rect.bottom : rect.top + rect.height / 2;
    const distance = Math.abs(event.clientY - anchor);

    if (!nearest || distance < nearest.distance) nearest = { block, position, distance };
  }

  return nearest;
}

function isSidebarDescendant(blockId: string, possibleAncestorId: string, blocksById: Map<string, StoredBlock>): boolean {
  let current = blocksById.get(blockId);

  while (current?.parentId) {
    if (current.parentId === possibleAncestorId) return true;
    current = blocksById.get(current.parentId);
  }

  return false;
}

/**
 * The Agents entry plus recent active conversations right below it. Clicking a conversation opens
 * it in the persistent right-hand Agent Sidebar without navigating away from the current page.
 */
function SidebarAgents({ activePath, onNavigate }: { activePath: string | null; onNavigate: () => void }) {
  const sessions = useAgentStore((state) => state.sessions);
  const openSessionId = useAgentStore((state) => state.panel?.sessionId ?? null);
  const [collapsed, toggleCollapsed] = useSectionCollapsed("agent_sessions");
  const recent = React.useMemo(
    () => sortedSessions(sessions).filter((session) => !session.finishedAt).slice(0, 5),
    [sessions],
  );
  const waiting = recent.filter((session) => session.state === "waiting").length;

  function openConversation(session: (typeof recent)[number]) {
    if (activePath?.startsWith("/agents")) {
      const targetPage = session.branch?.status === "open" && session.suggested ? session.branch.branchPageId : session.pageId;
      if (targetPage) {
        useAgentStore.getState().openSessionPanel(session.id);
        agentNavigation.openPage(targetPage);
        return;
      }
      agentNavigation.openSession(session.id);
      return;
    }
    useAgentStore.getState().openSessionPanel(session.id);
  }

  return (
    <div className="sidebar-agents-group">
      <div className="sidebar-agents-row" data-active={activePath === "/agents" || undefined}>
        <button type="button" className="sidebar-agents-main" data-active={activePath === "/agents"} onClick={() => onNavigate()}>
          <svg className="app-icon" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" aria-hidden="true">
            <rect x="4" y="7" width="16" height="12" rx="3" />
            <path d="M12 3v4M9 12h.01M15 12h.01M9 16h6" />
          </svg>
          <span>Agents</span>
          {waiting > 0 && <span className="sidebar-agent-badge" title="Sessions waiting for an answer">{waiting}</span>}
        </button>
        {recent.length > 0 && (
          <button
            type="button"
            className="sidebar-agents-toggle"
            aria-expanded={!collapsed}
            aria-label={collapsed ? "Show agent conversations" : "Hide agent conversations"}
            title={collapsed ? "Show conversations" : "Hide conversations"}
            onClick={toggleCollapsed}
          >
            <AppIcon icon={collapsed ? appIcons.chevronRight : appIcons.chevronDown} size={14} />
          </button>
        )}
      </div>
      {!collapsed && recent.length > 0 && (
        <div className="sidebar-agent-sessions" aria-label="Recent agent conversations">
          {recent.map((session) => (
            <button
              key={session.id}
              type="button"
              className="sidebar-agent-session"
              data-active={openSessionId === session.id || activePath === `/agents/s/${encodeURIComponent(session.id)}`}
              title={`${session.agentName ?? "Agent"}: ${session.title || "Untitled session"}`}
              onClick={() => openConversation(session)}
            >
              <span className="sidebar-agent-session-dot" data-state={session.state} aria-hidden="true" />
              <span className="sidebar-agent-session-title">{session.title || "Untitled session"}</span>
            </button>
          ))}
        </div>
      )}
    </div>
  );
}
