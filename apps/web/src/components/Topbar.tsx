import React from "react";
import type { LocalSnapshot } from "db-js";
import { appIcons } from "../icons";
import {
  peopleService,
  permissionService,
  type AccessExplanation,
  type InheritedAccess,
  type PermissionBinding,
  type PermissionRole,
  type PermissionSpace,
} from "../services";
import { useAppStore } from "../appStore";
import { AppIcon } from "./AppIcon";
import { PageIcon } from "./PageIcon";
import { HomeButton } from "./HomeButton";
import { BranchBanner, BranchMenu, useBranches } from "./Branches";
import { AgentPanelButton } from "./PageAgentPanel";
import { OfflineMergeBanner } from "./OfflineMergeBanner";
import { PageHistory } from "./PageHistory";
import { Menu, MenuItem, Modal, TriggerButton } from "./overlays";

type TopbarProps = {
  canDeletePage: boolean;
  canEditPage: boolean;
  canManagePage: boolean;
  canManagePagePermissions: boolean;
  canSharePage: boolean;
  data: LocalSnapshot;
  isConversation: boolean;
  /** Whether the page's content is kept current on this device while it isn't open. */
  keptOffline: boolean;
  /** The page is in the user's Favorites. */
  favorite: boolean;
  onToggleFavorite: () => void;
  /** The page expands past the default 720px reading column on desktop. */
  fullWidth?: boolean;
  onToggleFullWidth?: () => void;
  pageTitle: string;
  workspaceName: string;
  onDeletePage: () => Promise<void>;
  onNavigatePage: (pageId: string) => void;
  onRenameTitle: (value: string) => Promise<void>;
  /** After a version from the page history was restored. */
  onRestored: () => void;
  onToggleKeptOffline: () => void;
  onWorkspaceClick: () => void;
  /** On a phone: opens the sidebar's screen; the bar then shows only the title and the menu. */
  onOpenHome?: () => void;
};

export function Topbar({
  canDeletePage,
  canEditPage,
  canManagePage,
  canManagePagePermissions,
  canSharePage,
  data,
  isConversation,
  keptOffline,
  favorite,
  onToggleFavorite,
  fullWidth,
  onToggleFullWidth,
  pageTitle,
  workspaceName,
  onDeletePage,
  onNavigatePage,
  onRenameTitle,
  onRestored,
  onToggleKeptOffline,
  onWorkspaceClick,
  onOpenHome,
}: TopbarProps) {
  const [historyOpen, setHistoryOpen] = React.useState(false);
  const [renaming, setRenaming] = React.useState(false);
  const [accessModalOpen, setAccessModalOpen] = React.useState(false);
  const [draft, setDraft] = React.useState(pageTitle);
  const offline = useAppStore((state) => state.sync.connection === "offline");
  const branching = data.root.type === "page";
  const { branches, branch } = useBranches(data.root.id, branching);
  React.useEffect(() => {
    setDraft(pageTitle);
  }, [pageTitle]);

  React.useEffect(() => {
    setAccessModalOpen(false);
  }, [data.root.id, data.root.type, data.workspace.id]);

  async function submitRename() {
    await onRenameTitle(draft.trim() || "Untitled conversation");
    setRenaming(false);
  }

  return <>
    {historyOpen && (
      <PageHistory pageId={data.root.id} pageTitle={data.root.text} actorId={data.actor.id} canRestore={canEditPage} onClose={() => setHistoryOpen(false)} onRestored={onRestored} />
    )}
    <header className="content-topbar">
      <div className="breadcrumb">
        {onOpenHome ? (
          <HomeButton onClick={onOpenHome} />
        ) : (
          <>
            <button type="button" onClick={onWorkspaceClick}>
              {workspaceName}
            </button>
            <span>/</span>
          </>
        )}
        <span className="breadcrumb-page"><PageIcon value={data.root.properties.icon} size={16} />{pageTitle || "Untitled"}</span>
      </div>
      <div className="topbar-actions">
        {(canSharePage || canManagePagePermissions) && !onOpenHome && (
          <button className="share-button" type="button" onClick={() => setAccessModalOpen(true)}>Share</button>
        )}
        {branching && !branch && (
          <BranchMenu branches={branches} canCreate={canEditPage} pageId={data.root.id} onNavigatePage={onNavigatePage} />
        )}
        <AgentPanelButton pageId={data.root.id} />
        {!isConversation && !onOpenHome && (
          <button className="page-actions-button" type="button" aria-label="Page history" title="Updates and page history" onClick={() => setHistoryOpen(true)}>
            <AppIcon icon={appIcons.clock} size={18} />
          </button>
        )}
        {offline && (
          <span className="offline-indicator" role="status" aria-label="Offline" title="Offline">
            <AppIcon icon={appIcons.cloudOff} size={18} />
          </span>
        )}
        <Menu
          aria-label="Page actions"
          placement="bottom end"
          trigger={
            <TriggerButton className="page-actions-button" aria-label="Page actions">
              <AppIcon icon={appIcons.menu} size={18} />
            </TriggerButton>
          }
        >
          {onOpenHome && (canSharePage || canManagePagePermissions) && (
            <MenuItem onAction={() => setAccessModalOpen(true)}>
              <AppIcon icon={appIcons.userAdd} />
              Share &amp; access
            </MenuItem>
          )}
          {onOpenHome && !isConversation && (
            <MenuItem onAction={() => setHistoryOpen(true)}>
              <AppIcon icon={appIcons.clock} />
              Updates and page history
            </MenuItem>
          )}
          {isConversation && canEditPage && (
            <MenuItem onAction={() => { setDraft(pageTitle); setRenaming(true); }}>
              <AppIcon icon={appIcons.edit} />
              Rename
            </MenuItem>
          )}
          {data.root.type === "page" && canEditPage && onToggleFullWidth && !onOpenHome && (
            <MenuItem onAction={onToggleFullWidth}>
              <AppIcon icon={appIcons.expand} />
              {fullWidth ? "Standard width" : "Full width"}
            </MenuItem>
          )}
          <MenuItem onAction={onToggleFavorite}>
            <AppIcon icon={favorite ? appIcons.starFilled : appIcons.star} />
            {favorite ? "Remove from favorites" : "Add to favorites"}
          </MenuItem>
          {data.root.type !== "app" && (
            <MenuItem onAction={onToggleKeptOffline}>
              <AppIcon icon={appIcons.cloudOff} />
              {keptOffline ? "Stop keeping offline" : "Keep offline"}
            </MenuItem>
          )}
          {!onOpenHome && canManagePagePermissions && (
            <MenuItem onAction={() => setAccessModalOpen(true)}>
              <AppIcon icon={appIcons.settings} />
              Permissions
            </MenuItem>
          )}
          <MenuItem className="is-danger" isDisabled={!canDeletePage} onAction={() => void onDeletePage()}>
            <AppIcon icon={appIcons.trash} />
            Delete page
          </MenuItem>
        </Menu>
      </div>
    </header>
    {branch && <BranchBanner branch={branch} canEdit={canEditPage} onChanged={onRestored} onNavigatePage={onNavigatePage} />}
    <OfflineMergeBanner pageId={data.root.id} />
    {renaming && (
      <Modal backdropClassName="table-task-modal-backdrop" className="table-task-modal" aria-label="Rename" onClose={() => setRenaming(false)}>
        <form
          className="page-rename-form"
          onSubmit={(event) => {
            event.preventDefault();
            void submitRename();
          }}
        >
          <input autoFocus aria-label="Name" value={draft} onChange={(event) => setDraft(event.currentTarget.value)} />
          <div className="page-rename-actions">
            <button type="submit">Save</button>
            <button type="button" onClick={() => setRenaming(false)}>Cancel</button>
          </div>
        </form>
      </Modal>
    )}
    {accessModalOpen && (
      <PageAccessModal
        data={data}
        canManagePermissions={canManagePagePermissions}
        onClose={() => setAccessModalOpen(false)}
      />
    )}
  </>;
}

type UnifiedPrincipalOption = {
  id: string;
  label: string;
  kind: "workspace_members" | "group" | "user";
  subtitle?: string;
};

type UnifiedAccessState = {
  canManage: boolean;
  permissionMode: "inherit" | "restricted";
  spaceId: string;
  spaces: readonly PermissionSpace[];
  roles: readonly PermissionRole[];
  groups: ReadonlyArray<{ id: string; name: string | null }>;
  members: ReadonlyArray<{ id: string; name: string | null; accountType?: string }>;
  bindings: readonly PermissionBinding[];
  inheritedAccess?: InheritedAccess;
};

function explainAccessSummary(explanation: AccessExplanation): string {
  const caps = new Set(explanation.effectiveCapabilities);
  if (caps.has("manage_resource_permissions")) return "Full access (can manage permissions & edit)";
  if (caps.has("edit_content")) return "Can edit";
  if (caps.has("post")) return "Can view & post";
  if (caps.has("view")) return "Can view only";
  return "No access";
}

function PageAccessModal({
  data,
  canManagePermissions,
  onClose,
}: {
  data: LocalSnapshot;
  canManagePermissions: boolean;
  onClose: () => void;
}) {
  const [state, setState] = React.useState<UnifiedAccessState | null>(null);
  const [error, setError] = React.useState<string | null>(null);
  const [pending, setPending] = React.useState(false);
  const [pendingSpaceId, setPendingSpaceId] = React.useState<string | null>(null);
  const [query, setQuery] = React.useState("");
  const [searchedMembers, setSearchedMembers] = React.useState<
    ReadonlyArray<{ id: string; name: string | null; accountType?: string }> | null
  >(null);
  const [selectedPrincipal, setSelectedPrincipal] = React.useState<{
    type: "workspace_members" | "group" | "user";
    id: string;
  } | null>(null);
  const [roleId, setRoleId] = React.useState("");
  const [appliesToChildren, setAppliesToChildren] = React.useState(true);
  const [showAdvancedAdd, setShowAdvancedAdd] = React.useState(false);
  const [explainOpen, setExplainOpen] = React.useState(false);
  const [explainQuery, setExplainQuery] = React.useState("");
  const [explainMembers, setExplainMembers] = React.useState<
    ReadonlyArray<{ id: string; name: string | null; accountType?: string }> | null
  >(null);
  const [explainUserId, setExplainUserId] = React.useState("");
  const [explanation, setExplanation] = React.useState<AccessExplanation | null>(null);
  const [explaining, setExplaining] = React.useState(false);

  const load = React.useCallback(async () => {
    setError(null);
    try {
      if (canManagePermissions) {
        const next = await permissionService.resourceAccess(data.workspace.id, data.root.id);
        const delegable = next.roles.filter((r) => r.delegable !== false);
        setState({
          canManage: true,
          permissionMode: next.resource.permissionMode ?? "inherit",
          spaceId: next.resource.spaceId,
          spaces: next.spaces,
          roles: next.roles,
          groups: next.groups,
          members: next.members.map((m) => ({ id: m.userId, name: m.name, accountType: m.accountType })),
          bindings: next.bindings,
          inheritedAccess: next.inheritedAccess,
        });
        setRoleId((current) =>
          delegable.some((r) => r.id === current) ? current : delegable[0]?.id || "",
        );
      } else {
        const next = await permissionService.resourceShare(data.workspace.id, data.root.id);
        setState({
          canManage: Boolean(next.canManagePermissions),
          permissionMode: next.resource.permissionMode ?? "inherit",
          spaceId: next.resource.spaceId,
          spaces: [],
          roles: next.roles,
          groups: next.groups,
          members: next.members.map((m) => ({
            id: m.id,
            name: m.name,
            accountType: m.agent ? "agent" : m.app ? "app" : "member",
          })),
          bindings: next.bindings,
          inheritedAccess: next.inheritedAccess,
        });
        setRoleId((current) => current || next.roles[0]?.id || "");
      }
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Failed to load access settings");
    }
  }, [canManagePermissions, data.root.id, data.workspace.id]);

  React.useEffect(() => {
    void load();
  }, [load]);

  // Server-side search for share targets so workspaces with >50 members find everyone.
  React.useEffect(() => {
    const trimmed = query.trim();
    if (!trimmed) {
      setSearchedMembers(null);
      return;
    }
    const controller = new AbortController();
    const timer = window.setTimeout(() => {
      void peopleService
        .searchShareTargets(data.workspace.id, data.root.id, trimmed, controller.signal)
        .then((people) => {
          setSearchedMembers(
            people.map((p) => ({
              id: p.id,
              name: p.name,
              accountType: p.agent ? "agent" : p.app ? "app" : "member",
            })),
          );
        })
        .catch(() => undefined);
    }, 150);
    return () => {
      window.clearTimeout(timer);
      controller.abort();
    };
  }, [query, data.workspace.id, data.root.id]);

  // Server-side search for "Check a person's access" so >50 members can be checked.
  React.useEffect(() => {
    if (!explainOpen) return;
    const trimmed = explainQuery.trim();
    if (!trimmed) {
      setExplainMembers(null);
      return;
    }
    const controller = new AbortController();
    const timer = window.setTimeout(() => {
      void peopleService
        .searchShareTargets(data.workspace.id, data.root.id, trimmed, controller.signal)
        .then((people) => {
          setExplainMembers(
            people.map((p) => ({
              id: p.id,
              name: p.name,
              accountType: p.agent ? "agent" : p.app ? "app" : "member",
            })),
          );
        })
        .catch(() => undefined);
    }, 150);
    return () => {
      window.clearTimeout(timer);
      controller.abort();
    };
  }, [explainOpen, explainQuery, data.workspace.id, data.root.id]);

  const assignableRoles = React.useMemo(
    () => (state?.roles ?? []).filter((r) => r.delegable !== false),
    [state?.roles],
  );

  const filteredPrincipals = React.useMemo<UnifiedPrincipalOption[]>(() => {
    if (!state) return [];
    const q = query.trim().toLowerCase();
    const items: UnifiedPrincipalOption[] = [];

    const memberSource = q && searchedMembers !== null ? searchedMembers : state.members;
    for (const member of memberSource) {
      const label = member.name || member.id;
      const subtitle = member.accountType === "agent" ? "Agent" : member.accountType === "app" ? "App" : "Person";
      if (!q || searchedMembers !== null || label.toLowerCase().includes(q) || subtitle.toLowerCase().includes(q)) {
        items.push({ id: member.id, label, kind: "user", subtitle });
      }
    }

    for (const group of state.groups) {
      const label = group.name || group.id;
      if (!q || label.toLowerCase().includes(q) || "group".includes(q)) {
        items.push({ id: group.id, label, kind: "group", subtitle: "Group" });
      }
    }

    if (state.canManage) {
      const label = "Everyone in workspace";
      if (!q || label.toLowerCase().includes(q) || "all active members".includes(q)) {
        items.push({
          id: data.workspace.id,
          label,
          kind: "workspace_members",
          subtitle: "All active members",
        });
      }
    }

    return items;
  }, [state, query, searchedMembers, data.workspace.id]);

  // Clear selection whenever it is no longer in the filtered results (never keep stale selection!).
  React.useEffect(() => {
    if (!selectedPrincipal) return;
    if (!filteredPrincipals.some((p) => p.kind === selectedPrincipal.type && p.id === selectedPrincipal.id)) {
      setSelectedPrincipal(null);
    }
  }, [filteredPrincipals, selectedPrincipal]);

  const visibleExplainMembers = React.useMemo(() => {
    if (!state) return [];
    const q = explainQuery.trim().toLowerCase();
    if (!q) return state.members;
    if (explainMembers !== null) return explainMembers;
    return state.members.filter((m) => (m.name || m.id).toLowerCase().includes(q));
  }, [state, explainQuery, explainMembers]);

  React.useEffect(() => {
    if (!explainOpen || !explainUserId) return;
    if (!visibleExplainMembers.some((m) => m.id === explainUserId)) {
      setExplainUserId("");
      setExplanation(null);
    }
  }, [explainOpen, explainUserId, visibleExplainMembers]);

  React.useEffect(() => {
    if (!state || !explainOpen || !explainUserId) {
      setExplanation(null);
      return;
    }
    let cancelled = false;
    setExplaining(true);
    void permissionService
      .explain(data.workspace.id, data.root.id, explainUserId)
      .then((res) => {
        if (!cancelled) setExplanation(res);
      })
      .catch(() => {
        if (!cancelled) setExplanation(null);
      })
      .finally(() => {
        if (!cancelled) setExplaining(false);
      });
    return () => {
      cancelled = true;
    };
  }, [explainOpen, explainUserId, state, data.workspace.id, data.root.id]);

  async function run(action: () => Promise<void>) {
    setPending(true);
    setError(null);
    try {
      await action();
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Permission change failed");
    } finally {
      setPending(false);
    }
  }

  async function updatePolicy(attrs: { spaceId?: string; permissionMode?: "inherit" | "restricted" }) {
    await run(async () => {
      await permissionService.updateResource(data.workspace.id, data.root.id, attrs);
      await load();
    });
  }

  async function addAccess(event: React.FormEvent) {
    event.preventDefault();
    if (!selectedPrincipal || !roleId) return;
    await run(async () => {
      await permissionService.addBinding(data.workspace.id, {
        principalType: selectedPrincipal.type,
        principalId: selectedPrincipal.id,
        roleId,
        scopeType: "resource",
        scopeId: data.root.id,
        appliesToChildren,
      });
      setQuery("");
      setSelectedPrincipal(null);
      await load();
    });
  }

  function principalName(type: string, id: string) {
    if (type === "workspace_members") return "Everyone in workspace";
    if (type === "group") return state?.groups.find((group) => group.id === id)?.name || id;
    const member = state?.members.find((candidate) => candidate.id === id);
    return member?.name || id;
  }

  const inherited = state?.inheritedAccess;
  const inheritedBindings = inherited?.bindings ?? [];
  const isPersonal = inherited?.space.kind === "personal";

  return (
    <Modal
      backdropClassName="sharing-modal-backdrop"
      className="sharing-panel permissions-panel"
      aria-labelledby="sharing-title"
      onClose={onClose}
    >
      <div className="sharing-header">
        <div>
          <strong id="sharing-title">Share &amp; access — "{data.root.text || "Untitled"}"</strong>
          <span>See who inherits access and share directly with people or groups.</span>
        </div>
        <button type="button" aria-label="Close" onClick={onClose}>
          <AppIcon icon={appIcons.close} size={18} />
        </button>
      </div>
      {error && <div className="sharing-error">{error}</div>}
      {!state && !error && <div className="sharing-state">Loading access settings…</div>}
      {state && (
        <>
          <section className="sharing-section">
            <h3>Inherited access</h3>
            {state.canManage && state.spaces.length > 0 && (
              <>
                <label className="permission-field">
                  <span>Space</span>
                  <select
                    value={pendingSpaceId ?? state.spaceId}
                    disabled={pending}
                    onChange={(event) => {
                      const nextId = event.currentTarget.value;
                      setPendingSpaceId(nextId === state.spaceId ? null : nextId);
                    }}
                  >
                    {state.spaces.map((space) => (
                      <option key={space.id} value={space.id}>
                        {space.name}
                        {space.kind === "personal" ? " (Personal)" : ""}
                      </option>
                    ))}
                  </select>
                </label>
                {pendingSpaceId && (
                  <div className="sharing-move-confirm">
                    <span>
                      Move this page and its sub-pages to{" "}
                      <strong>{state.spaces.find((s) => s.id === pendingSpaceId)?.name ?? "the selected space"}</strong>?
                      It will detach from its current parent and inherit that space's rules.
                    </span>
                    <div className="sharing-move-confirm-actions">
                      <button type="button" disabled={pending} onClick={() => setPendingSpaceId(null)}>
                        Cancel
                      </button>
                      <button
                        type="button"
                        className="primary"
                        disabled={pending}
                        onClick={() => {
                          const targetId = pendingSpaceId;
                          setPendingSpaceId(null);
                          void updatePolicy({ spaceId: targetId });
                        }}
                      >
                        Move space
                      </button>
                    </div>
                  </div>
                )}
              </>
            )}

            {inherited?.restrictedBy && !inherited.restrictedBy.isSelf && (
              <p className="sharing-impact">
                Access is restricted by parent page <strong>"{inherited.restrictedBy.title}"</strong> — broader space rules do not apply here.
              </p>
            )}

            {state.canManage ? (
              <div className="access-mode-options">
                <label className="permissions-option">
                  <input
                    type="radio"
                    name="permission-mode"
                    disabled={pending}
                    checked={state.permissionMode === "inherit"}
                    onChange={() => void updatePolicy({ permissionMode: "inherit" })}
                  />
                  <span>
                    <strong>
                      {inherited?.restrictedBy && !inherited.restrictedBy.isSelf
                        ? `Inherit from "${inherited.restrictedBy.title}"`
                        : `Inherit from ${inherited?.space.name || "space"} & parent pages`}
                    </strong>
                    <small>
                      {inherited?.restrictedBy && !inherited.restrictedBy.isSelf
                        ? "Inherits grants from the restricted parent subtree above this page."
                        : "Anyone with access to the space or a parent page automatically gets access here."}
                    </small>
                  </span>
                </label>
                <label className="permissions-option">
                  <input
                    type="radio"
                    name="permission-mode"
                    disabled={pending}
                    checked={state.permissionMode === "restricted"}
                    onChange={() => void updatePolicy({ permissionMode: "restricted" })}
                  />
                  <span>
                    <strong>Restricted — only people listed below</strong>
                    <small>Stops inheriting access from the space and parent pages. Workspace owners still retain recovery access in shared spaces.</small>
                  </span>
                </label>
              </div>
            ) : (
              <p className="sharing-impact">
                {state.permissionMode === "restricted"
                  ? "This page is restricted — only people granted access below can view it."
                  : inherited?.restrictedBy && !inherited.restrictedBy.isSelf
                    ? null
                    : `In ${inherited?.space.name || "this space"}${isPersonal ? " (personal space)" : ""}.`}
              </p>
            )}

            {inherited?.appBoundary && (
              <p className="sharing-impact">
                Inside app <strong>{inherited.appBoundary.title}</strong>: only people who can edit the app inherit access here.
              </p>
            )}

            <div className="inherited-access-list">
              {isPersonal && inherited?.personalOwner && (
                <div className="inherited-access-row">
                  <span>
                    <strong>{inherited.personalOwner.name}</strong>
                    <small>Personal space owner</small>
                  </span>
                  <span className="settings-pill">Full access</span>
                </div>
              )}
              {inheritedBindings.map((item) => (
                <div className="inherited-access-row" key={`${item.sourceType}:${item.id}`}>
                  <span>
                    <strong>{item.principalName}</strong>
                    <small>
                      via {item.sourceType === "space" ? `${item.sourceName} space` : `"${item.sourceName}"`}
                    </small>
                  </span>
                  <span className="settings-pill">{item.roleName || "Role"}</span>
                </div>
              ))}
              {!isPersonal && inheritedBindings.length === 0 && (
                <p className="sharing-impact">
                  {state.permissionMode === "restricted"
                    ? "No inherited access — restricted to direct grants below (plus workspace owners)."
                    : inherited?.restrictedBy && !inherited.restrictedBy.isSelf
                      ? `No grants on "${inherited.restrictedBy.title}" — only direct grants below and workspace owners have access.`
                      : "Only workspace owners currently have access to this space."}
                </p>
              )}
            </div>
          </section>

          <section className="sharing-section">
            <h3>Shared directly on this page</h3>
            {state.bindings.length === 0 ? (
              <p>No direct grants on this page yet.</p>
            ) : (
              <div className="direct-bindings-list">
                {state.bindings.map((binding) => {
                  const canEditRole = state.canManage && binding.canRemove !== false;
                  return (
                    <div className="page-permission-row" key={binding.id}>
                      <div className="page-permission-principal">
                        <strong>{principalName(binding.principalType, binding.principalId)}</strong>
                        <small>
                          {binding.appliesToChildren ? "Includes sub-pages" : "This page only"}
                        </small>
                      </div>
                      {canEditRole ? (
                        <select
                          aria-label="Role"
                          value={binding.roleId}
                          disabled={pending}
                          onChange={(event) =>
                            void run(async () => {
                              await permissionService.updateBinding(data.workspace.id, binding.id, {
                                roleId: event.currentTarget.value,
                              });
                              await load();
                            })
                          }
                        >
                          {state.roles.map((role) => (
                            <option
                              key={role.id}
                              value={role.id}
                              disabled={role.delegable === false && role.id !== binding.roleId}
                            >
                              {role.name}
                            </option>
                          ))}
                        </select>
                      ) : (
                        <span className="settings-pill">{binding.roleName || "Role"}</span>
                      )}
                      {canEditRole && (
                        <label className="page-permission-children-toggle" title="Apply this grant to nested sub-pages">
                          <input
                            type="checkbox"
                            checked={binding.appliesToChildren}
                            disabled={pending}
                            onChange={(event) =>
                              void run(async () => {
                                await permissionService.updateBinding(data.workspace.id, binding.id, {
                                  appliesToChildren: event.currentTarget.checked,
                                });
                                await load();
                              })
                            }
                          />
                          Sub-pages
                        </label>
                      )}
                      {binding.canRemove !== false && (
                        <button
                          type="button"
                          disabled={pending}
                          onClick={() =>
                            void run(async () => {
                              await permissionService.deleteBinding(data.workspace.id, binding.id);
                              await load();
                            })
                          }
                        >
                          Remove
                        </button>
                      )}
                    </div>
                  );
                })}
              </div>
            )}

            <form className="sharing-add-v2" onSubmit={(event) => void addAccess(event)}>
              <input
                type="search"
                className="sharing-filter-input"
                value={query}
                onChange={(event) => setQuery(event.currentTarget.value)}
                placeholder="Filter people or groups…"
                aria-label="Filter people or groups"
              />
              <div className="sharing-add-controls">
                <select
                  aria-label="Person or group"
                  value={selectedPrincipal ? `${selectedPrincipal.type}:${selectedPrincipal.id}` : ""}
                  onChange={(event) => {
                    const value = event.currentTarget.value;
                    if (!value) {
                      setSelectedPrincipal(null);
                      return;
                    }
                    const [type, ...rest] = value.split(":");
                    setSelectedPrincipal({
                      type: type as "workspace_members" | "group" | "user",
                      id: rest.join(":"),
                    });
                  }}
                >
                  <option value="">
                    {filteredPrincipals.length === 0 ? "No matches" : "Select a person or group…"}
                  </option>
                  {filteredPrincipals.map((p) => (
                    <option key={`${p.kind}:${p.id}`} value={`${p.kind}:${p.id}`}>
                      {p.label}
                      {p.subtitle ? ` · ${p.subtitle}` : ""}
                    </option>
                  ))}
                </select>
                <select
                  aria-label="Access role"
                  value={roleId}
                  onChange={(event) => setRoleId(event.currentTarget.value)}
                >
                  {assignableRoles.map((role) => (
                    <option key={role.id} value={role.id}>
                      {role.name}
                    </option>
                  ))}
                </select>
                <button
                  className="primary"
                  type="submit"
                  disabled={pending || !selectedPrincipal || !roleId}
                >
                  Share
                </button>
              </div>
              <div className="sharing-add-options">
                <button
                  type="button"
                  className="sharing-link-btn"
                  onClick={() => setShowAdvancedAdd((v) => !v)}
                >
                  {showAdvancedAdd ? "Hide options" : appliesToChildren ? "Applies to sub-pages · change" : "This page only · change"}
                </button>
                {showAdvancedAdd && (
                  <label className="sharing-subpages-checkbox">
                    <input
                      type="checkbox"
                      checked={appliesToChildren}
                      onChange={(event) => setAppliesToChildren(event.currentTarget.checked)}
                    />
                    Include nested sub-pages
                  </label>
                )}
              </div>
            </form>
          </section>

          {state.canManage && state.members.length > 0 && (
            <section className="sharing-section">
              <div className="sharing-explain-header">
                <h3>Check a person's access</h3>
                <button
                  type="button"
                  className="sharing-link-btn"
                  onClick={() => setExplainOpen((v) => !v)}
                >
                  {explainOpen ? "Hide" : "Check"}
                </button>
              </div>
              {explainOpen && (
                <div className="sharing-explain-body">
                  <input
                    type="search"
                    className="sharing-filter-input"
                    value={explainQuery}
                    onChange={(event) => setExplainQuery(event.currentTarget.value)}
                    placeholder="Search people…"
                    aria-label="Search people to check access"
                  />
                  <select
                    aria-label="Check access for person"
                    className="sharing-person-select"
                    value={explainUserId}
                    onChange={(event) => setExplainUserId(event.currentTarget.value)}
                  >
                    <option value="">
                      {visibleExplainMembers.length === 0 ? "No matching people" : "Select a person…"}
                    </option>
                    {visibleExplainMembers.map((member) => (
                      <option key={member.id} value={member.id}>
                        {member.name || member.id}
                      </option>
                    ))}
                  </select>
                  {explaining && <p>Checking…</p>}
                  {!explaining && explanation && (
                    <div className="sharing-explain-result">
                      <strong>{explainAccessSummary(explanation)}</strong>
                      {explanation.bindings.length > 0 ? (
                        <ul>
                          {explanation.bindings.map((b) => (
                            <li key={b.id}>
                              <strong>{b.roleName || "Role"}</strong> via{" "}
                              {b.principalType === "workspace_members"
                                ? "Everyone in workspace"
                                : b.principalType === "group"
                                  ? `group "${principalName("group", b.principalId)}"`
                                  : "direct grant"}{" "}
                              ({b.scopeType})
                            </li>
                          ))}
                        </ul>
                      ) : (
                        <small>
                          {explanation.allowed
                            ? "Granted via workspace ownership or personal space ownership."
                            : "No matching space, parent, or direct rules apply."}
                        </small>
                      )}
                    </div>
                  )}
                </div>
              )}
            </section>
          )}
        </>
      )}
    </Modal>
  );
}

