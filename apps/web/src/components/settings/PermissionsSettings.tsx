import React from "react";
import { appIcons } from "../../icons";
import { firstGrapheme } from "../../pageIcon.mjs";
import {
  authConnectionService,
  permissionService,
  type MemberAuthOverview,
  type PermissionGroup,
  type PermissionMember,
  type PermissionRole,
  type PermissionSpace,
  type WorkspacePermissionSettings,
} from "../../services";
import { AppIcon } from "../AppIcon";
import {
  accountTypeDescription,
  accountTypeLabel,
  authMethodsLabel,
  describeUserAgent,
  formatSessionTime,
  membershipStatusDescription,
  message,
  sessionMethodLabel,
  SettingsPageHeader,
  SettingsSubpageHeader,
  statusLabel,
} from "./shared";

export type SettingsSectionProps = {
  workspaceId: string;
  settings: WorkspacePermissionSettings | null;
  error: string | null;
  reload: () => Promise<void>;
};

// -- Capability catalog for grouped Role editor ------------------------------

type CapabilityMeta = {
  label: string;
  description: string;
  group: "content" | "messages" | "spaces" | "workspace";
};

const CAPABILITY_META: Record<string, CapabilityMeta> = {
  view: { label: "View content", description: "Read pages, tables, and channels", group: "content" },
  comment: { label: "Comment", description: "Add comments on content", group: "content" },
  create_child: { label: "Create sub-pages", description: "Create nested child pages and items", group: "content" },
  edit_content: { label: "Edit content", description: "Edit page blocks, tables, and rows", group: "content" },
  delete_content: { label: "Delete content", description: "Move pages, tables, and rows to trash", group: "content" },
  recover_content: { label: "Recover from trash", description: "Restore deleted items from trash", group: "content" },
  create_resource: { label: "Create top-level items", description: "Create root pages, tables, and channels in a space", group: "content" },

  post: { label: "Post messages", description: "Send messages and replies in channels", group: "messages" },
  edit_own_message: { label: "Edit own messages", description: "Edit messages the user authored", group: "messages" },
  delete_own_message: { label: "Delete own messages", description: "Delete messages the user authored", group: "messages" },
  manage_messages: { label: "Moderate messages", description: "Delete any message in a channel", group: "messages" },

  share_resource: { label: "Share items", description: "Grant other users or groups access to items", group: "spaces" },
  manage_resource: { label: "Manage item settings", description: "Change settings on pages, tables, and apps", group: "spaces" },
  manage_resource_permissions: { label: "Manage item permissions", description: "Change access rules and restriction modes on items", group: "spaces" },
  manage_space: { label: "Manage spaces", description: "Create, rename, and delete shared spaces", group: "spaces" },
  manage_space_members: { label: "Manage space access", description: "Add or remove space-level access rules", group: "spaces" },
  manage_space_roles: { label: "Manage space roles", description: "Assign and adjust roles within spaces", group: "spaces" },

  browse_member_directory: { label: "Browse members", description: "View the workspace member directory", group: "workspace" },
  invite_members: { label: "Invite members", description: "Add and invite new members or guests", group: "workspace" },
  manage_groups: { label: "Manage groups", description: "Create, edit, and populate workspace groups", group: "workspace" },
  manage_roles: { label: "Manage roles", description: "Create custom roles and assign workspace roles", group: "workspace" },
  manage_apps: { label: "Manage apps", description: "Create, deploy, and configure workspace apps", group: "workspace" },
  manage_workspace: { label: "Manage workspace", description: "Full workspace settings, SSO, and administration", group: "workspace" },
};

const HIDDEN_CAPABILITIES = new Set([
  "comment",
  "edit_own_message",
  "manage_space_members",
]);

const WORKSPACE_ONLY_CAPABILITIES = new Set([
  "browse_member_directory",
  "invite_members",
  "manage_groups",
  "manage_roles",
  "manage_apps",
  "manage_workspace",
]);

function roleScopeBadge(role: PermissionRole): string {
  const hasWorkspaceAdmin = role.capabilities.some(
    (c) => WORKSPACE_ONLY_CAPABILITIES.has(c) && c !== "browse_member_directory",
  );
  const hasContent = role.capabilities.some((c) => !WORKSPACE_ONLY_CAPABILITIES.has(c));
  if (hasWorkspaceAdmin && hasContent) return "Content + Admin";
  if (hasWorkspaceAdmin) return "Workspace admin";
  return "Content";
}

function summarizeSpaceAccess(
  settings: WorkspacePermissionSettings,
  bindings: readonly { id: string; scopeId: string; roleId: string; principalType: string; principalId: string }[],
) {
  const bySpace = new Map<string, { spaceName: string; roles: string[]; sources: string[] }>();
  for (const b of bindings) {
    const spaceName = settings.spaces.find((s) => s.id === b.scopeId)?.name ?? "Space";
    const roleName = settings.roles.find((r) => r.id === b.roleId)?.name ?? "Role";
    const via =
      b.principalType === "user"
        ? "direct"
        : b.principalType === "workspace_members"
          ? "everyone in workspace"
          : settings.groups.find((g) => g.id === b.principalId)?.name ?? "group";
    const existing = bySpace.get(b.scopeId);
    if (existing) {
      if (!existing.roles.includes(roleName)) existing.roles.push(roleName);
      if (!existing.sources.includes(via)) existing.sources.push(via);
    } else {
      bySpace.set(b.scopeId, { spaceName, roles: [roleName], sources: [via] });
    }
  }
  return [...bySpace.entries()].map(([spaceId, entry]) => ({ spaceId, ...entry }));
}

const CAPABILITY_GROUPS: Array<{
  id: CapabilityMeta["group"];
  title: string;
  description: string;
}> = [
  { id: "content", title: "Content & pages", description: "Reading, editing, creating, and trashing pages and tables." },
  { id: "messages", title: "Messages & channels", description: "Posting, editing, and moderating channel conversations." },
  { id: "spaces", title: "Spaces & sharing", description: "Sharing resources and managing space structure and access." },
  { id: "workspace", title: "Workspace administration", description: "Only takes effect when assigned at Workspace scope (not Space or page)." },
];

function capabilityLabel(value: string): string {
  return (
    CAPABILITY_META[value]?.label ??
    value
      .split("_")
      .map((part) => part[0].toUpperCase() + part.slice(1))
      .join(" ")
  );
}

function agentAccessModeLabel(mode?: string | null): string {
  switch (mode) {
    case "owner_read":
      return "Personal · Read";
    case "owner_suggest":
      return "Personal · Suggest";
    case "owner_edit":
      return "Personal · Edit";
    default:
      return "Shared";
  }
}

function appNetworkModeLabel(mode?: string | null): string {
  switch (mode) {
    case "allowlist":
      return "Allowlist";
    case "unrestricted":
      return "Unrestricted";
    default:
      return "Off";
  }
}

function principalDisplayName(
  settings: WorkspacePermissionSettings | null,
  type: string,
  id: string,
): string {
  if (type === "workspace_members") return "Everyone in workspace";
  if (type === "group") return settings?.groups.find((group) => group.id === id)?.name || id;
  const member = settings?.members.find((candidate) => candidate.userId === id);
  if (!member) return id;
  const base = member.name || member.email || id;
  if (member.accountType === "agent") return `${base} (Agent)`;
  if (member.accountType === "app") return `${base} (App)`;
  return base;
}

function principalIcon(type: string, member?: PermissionMember | null) {
  if (type === "workspace_members") return appIcons.users;
  if (type === "group") return appIcons.users;
  if (member?.accountType === "agent") return appIcons.robot;
  if (member?.accountType === "app") return appIcons.window;
  return appIcons.user;
}

function principalKindLabel(type: string, member?: PermissionMember | null): string {
  if (type === "workspace_members") return "All active members";
  if (type === "group") return "Group";
  if (member?.accountType === "agent") return "Agent";
  if (member?.accountType === "app") return "App";
  return "Person";
}

type MembersTab = "people" | "agents" | "apps";

// -- Members -----------------------------------------------------------------

export function MembersSettings({
  workspaceId,
  currentUserId,
  settings,
  error,
  reload,
  onNavigate,
}: SettingsSectionProps & { currentUserId: string; onNavigate?: (resourceId: string) => void }) {
  const [tab, setTab] = React.useState<MembersTab>("people");
  const [selectedUserId, setSelectedUserId] = React.useState<string | null>(null);
  const [creating, setCreating] = React.useState(false);
  const [search, setSearch] = React.useState("");
  const [name, setName] = React.useState("");
  const [email, setEmail] = React.useState("");
  const [password, setPassword] = React.useState("");
  const [notice, setNotice] = React.useState<string | null>(null);
  const [accountType, setAccountType] = React.useState<PermissionMember["accountType"]>("member");
  const [initialStatus, setInitialStatus] = React.useState<"active" | "invited">("active");
  const [addGroupId, setAddGroupId] = React.useState("");
  const [addRoleId, setAddRoleId] = React.useState("");
  const [pending, setPending] = React.useState(false);
  const [localError, setLocalError] = React.useState<string | null>(null);
  const [memberAuth, setMemberAuth] = React.useState<MemberAuthOverview | null>(null);
  const [loadingAuth, setLoadingAuth] = React.useState(false);
  const [authNotice, setAuthNotice] = React.useState<string | null>(null);

  const editing = React.useMemo(
    () => (selectedUserId ? settings?.members.find((m) => m.userId === selectedUserId) ?? null : null),
    [selectedUserId, settings?.members],
  );

  const loadMemberAuth = React.useCallback(async (userId: string) => {
    setLoadingAuth(true);
    try {
      setMemberAuth(await authConnectionService.memberAuth(workspaceId, userId));
    } catch (reason) {
      setLocalError(message(reason));
    } finally {
      setLoadingAuth(false);
    }
  }, [workspaceId]);

  React.useEffect(() => {
    if (editing) {
      setAccountType(editing.accountType);
      setPassword("");
      setNotice(null);
      setAuthNotice(null);
      setLocalError(null);
      const isHuman = editing.accountType !== "agent" && editing.accountType !== "app";
      if (isHuman && settings?.canManageMembers) {
        setMemberAuth(null);
        void loadMemberAuth(editing.userId);
      } else {
        setMemberAuth(null);
      }
    } else {
      setMemberAuth(null);
    }
  }, [editing?.userId, settings?.canManageMembers, loadMemberAuth]);

  const memberGroups = React.useMemo(
    () => (editing ? (settings?.groups ?? []).filter((g) => g.memberIds.includes(editing.userId)) : []),
    [editing, settings?.groups],
  );
  const availableGroups = React.useMemo(
    () => (editing ? (settings?.groups ?? []).filter((g) => !g.memberIds.includes(editing.userId)) : []),
    [editing, settings?.groups],
  );

  React.useEffect(() => {
    if (!availableGroups.some((g) => g.id === addGroupId)) {
      setAddGroupId(availableGroups[0]?.id ?? "");
    }
  }, [availableGroups, addGroupId]);

  React.useEffect(() => {
    if (!settings?.roles.some((r) => r.id === addRoleId)) {
      setAddRoleId(settings?.roles[0]?.id ?? "");
    }
  }, [settings?.roles, addRoleId]);

  async function run(action: () => Promise<void>) {
    setPending(true);
    setLocalError(null);
    try {
      await action();
    } catch (reason) {
      setLocalError(message(reason));
    } finally {
      setPending(false);
    }
  }

  function closeEditor() {
    setSelectedUserId(null);
    setCreating(false);
    setName("");
    setEmail("");
    setPassword("");
    setNotice(null);
    setAuthNotice(null);
    setMemberAuth(null);
    setInitialStatus("active");
    setLocalError(null);
  }

  function beginCreate() {
    setCreating(true);
    setSelectedUserId(null);
    setName("");
    setEmail("");
    setPassword("");
    setNotice(null);
    setAuthNotice(null);
    setAccountType("member");
    setInitialStatus("active");
    setLocalError(null);
  }

  const canSetPasswords = settings?.canManageMembers === true;
  const currentMember = settings?.members.find((member) => member.userId === currentUserId);
  const canSetPasswordOf = (member: PermissionMember) =>
    canSetPasswords &&
    (member.accountType !== "owner" || member.userId === currentUserId || currentMember?.accountType === "owner");

  const isCurrentUserOwner = currentMember?.accountType === "owner";
  const canModifyOwnerTarget = (member: PermissionMember) =>
    member.accountType !== "owner" || isCurrentUserOwner;

  async function addMember(event: React.FormEvent) {
    event.preventDefault();
    if (!email.trim() || accountType === "owner" || accountType === "agent" || accountType === "app") return;
    await run(async () => {
      await permissionService.addMember(workspaceId, {
        email: email.trim(),
        accountType,
        status: initialStatus,
        ...(name.trim() ? { name: name.trim() } : {}),
        ...(password && initialStatus === "active" ? { password } : {}),
      });
      closeEditor();
      await reload();
    });
  }

  async function saveAccountType(event: React.FormEvent) {
    event.preventDefault();
    if (!editing || accountType === "agent" || accountType === "app") return;
    await run(async () => {
      await permissionService.updateMember(workspaceId, editing.id, { accountType });
      setNotice("Account type updated.");
      await reload();
    });
  }

  async function setMemberPassword(event: React.FormEvent) {
    event.preventDefault();
    if (!editing || !password) return;
    await run(async () => {
      await permissionService.setMemberPassword(workspaceId, editing.id, password);
      setPassword("");
      setNotice(
        editing.userId === currentUserId
          ? "Your password was changed."
          : "Password updated. The user was signed out of all active sessions.",
      );
      await Promise.all([loadMemberAuth(editing.userId), reload()]);
    });
  }

  async function unlinkIdentity(identityId: string, type: "password" | "oidc") {
    if (!editing) return;
    await run(async () => {
      const revoked = await authConnectionService.unlinkMemberIdentity(workspaceId, editing.userId, identityId);
      setAuthNotice(
        type === "oidc"
          ? `SSO identity unlinked${revoked > 0 ? ` (${revoked} ${revoked === 1 ? "session" : "sessions"} signed out)` : ""}.`
          : `Password sign-in removed${revoked > 0 ? ` (${revoked} ${revoked === 1 ? "session" : "sessions"} signed out)` : ""}.`,
      );
      await Promise.all([loadMemberAuth(editing.userId), reload()]);
    });
  }

  async function revokeMemberSession(sessionId: string) {
    if (!editing) return;
    await run(async () => {
      await authConnectionService.revokeMemberSession(workspaceId, editing.userId, sessionId);
      setAuthNotice("Session signed out.");
      await loadMemberAuth(editing.userId);
    });
  }

  async function revokeAllMemberSessions() {
    if (!editing) return;
    const keepCurrent = editing.userId === currentUserId;
    await run(async () => {
      const count = await authConnectionService.revokeAllMemberSessions(workspaceId, editing.userId, keepCurrent);
      setAuthNotice(
        count === 0
          ? "No active sessions to sign out."
          : keepCurrent
            ? `Signed out ${count} other ${count === 1 ? "session" : "sessions"}.`
            : `Signed out ${count} ${count === 1 ? "session" : "sessions"}.`,
      );
      await loadMemberAuth(editing.userId);
    });
  }

  async function changeStatus(status: PermissionMember["status"]) {
    if (!editing) return;
    await run(async () => {
      await permissionService.updateMember(workspaceId, editing.id, { status });
      await reload();
    });
  }

  async function removeMember() {
    if (!editing) return;
    await run(async () => {
      await permissionService.deleteMember(workspaceId, editing.id);
      closeEditor();
      await reload();
    });
  }

  if (creating) {
    return (
      <div className="settings-page">
        <SettingsSubpageHeader
          backLabel="Members"
          title="Add user"
          subtitle={
            canSetPasswords
              ? "Add a member or guest with a password, or leave password blank for single sign-on."
              : "Add a member or guest who will sign in with single sign-on."
          }
          onBack={closeEditor}
        />
        {localError && <div className="settings-error">{localError}</div>}
        <form className="settings-detail-section settings-form-grid" onSubmit={(event) => void addMember(event)}>
          <label>
            <span>Name</span>
            <input autoFocus value={name} onChange={(event) => setName(event.currentTarget.value)} placeholder="Defaults to email" />
          </label>
          <label>
            <span>Email</span>
            <input required type="email" value={email} onChange={(event) => setEmail(event.currentTarget.value)} placeholder="name@company.com" />
          </label>
          <label>
            <span>Account type</span>
            <select value={accountType} onChange={(event) => setAccountType(event.currentTarget.value as PermissionMember["accountType"])}>
              <option value="member">Member — standard workspace access</option>
              <option value="guest">Guest — explicitly shared spaces/pages only</option>
            </select>
          </label>
          <label>
            <span>Initial status</span>
            <select value={initialStatus} onChange={(event) => setInitialStatus(event.currentTarget.value as typeof initialStatus)}>
              <option value="active">Active</option>
              <option value="invited">Invited</option>
            </select>
          </label>
          {canSetPasswords && initialStatus === "active" && (
            <label>
              <span>Password</span>
              <input
                type="password"
                autoComplete="new-password"
                minLength={12}
                value={password}
                onChange={(event) => setPassword(event.currentTarget.value)}
                placeholder="Optional · at least 12 characters"
              />
            </label>
          )}
          <div className="settings-footer-actions">
            <button type="button" onClick={closeEditor}>Cancel</button>
            <button className="primary" type="submit" disabled={pending || !email.trim()}>
              {pending ? "Adding…" : "Add user"}
            </button>
          </div>
        </form>
      </div>
    );
  }

  if (editing && settings) {
    const isAgent = editing.accountType === "agent";
    const isApp = editing.accountType === "app";
    const isHuman = !isAgent && !isApp;
    const isWorkspaceMember = editing.accountType === "owner" || editing.accountType === "member";
    const userWorkspaceBindings = settings.bindings.filter(
      (b) => b.scopeType === "workspace" && b.scopeId === workspaceId && b.principalType === "user" && b.principalId === editing.userId,
    );
    const userDirectSpaceBindings = settings.bindings.filter(
      (b) => b.scopeType === "space" && b.principalType === "user" && b.principalId === editing.userId,
    );
    const groupIds = new Set(memberGroups.map((g) => g.id));
    const inheritedSpaceBindings = settings.bindings.filter(
      (b) =>
        b.scopeType === "space" &&
        ((isWorkspaceMember && b.principalType === "workspace_members") ||
          (b.principalType === "group" && groupIds.has(b.principalId))),
    );

    return (
      <div className="settings-page">
        <SettingsSubpageHeader
          backLabel="Members"
          title={`${editing.name || editing.email || "User"}${editing.userId === currentUserId ? " (you)" : ""}`}
          subtitle={
            isAgent
              ? `Agent account · Access mode: ${agentAccessModeLabel(editing.agentAccessMode)}`
              : isApp
                ? `App account · Network access: ${appNetworkModeLabel(editing.appNetworkMode)}`
                : editing.email || undefined
          }
          badge={
            <span className="settings-pill">
              {isAgent
                ? editing.agentConnected
                  ? "Connected"
                  : "Offline"
                : isApp
                  ? "App"
                  : statusLabel(editing.status)}
            </span>
          }
          actions={
            (isAgent || isApp) && editing.blockId && onNavigate ? (
              <button
                type="button"
                className="primary"
                onClick={() => onNavigate(editing.blockId!)}
              >
                {isAgent ? "Open agent page" : "Open app dashboard"}
              </button>
            ) : undefined
          }
          onBack={closeEditor}
        />
        {localError && <div className="settings-error">{localError}</div>}
        {notice && <p className="settings-notice">{notice}</p>}

        {isHuman && (
          <form className="settings-detail-section" onSubmit={(event) => void saveAccountType(event)}>
            <h4>Account type</h4>
            <p>{accountTypeDescription(accountType)}</p>
            <div className="settings-inline-control">
              <select
                aria-label="Account type"
                value={accountType}
                disabled={pending || !canModifyOwnerTarget(editing)}
                onChange={(event) => setAccountType(event.currentTarget.value as PermissionMember["accountType"])}
              >
                {(isCurrentUserOwner || editing.accountType === "owner") && <option value="owner">Owner</option>}
                <option value="member">Member</option>
                <option value="guest">Guest</option>
              </select>
              {canModifyOwnerTarget(editing) && (
                <button className="primary" type="submit" disabled={pending || accountType === editing.accountType}>
                  Save
                </button>
              )}
            </div>
            {!canModifyOwnerTarget(editing) && (
              <small className="settings-muted-copy">Only a workspace owner can change another owner's account type.</small>
            )}
          </form>
        )}

        <section className="settings-detail-section">
          <h4>Groups</h4>
          <p>Group memberships automatically grant access to any space or workspace role assigned to those groups.</p>
          {memberGroups.length === 0 ? (
            <div className="settings-empty">Not a member of any group.</div>
          ) : (
            <div className="settings-chip-list">
              {memberGroups.map((group) => (
                <span key={group.id} className="settings-chip">
                  <AppIcon icon={appIcons.users} size={13} />
                  <span>{group.name}</span>
                  {settings.canManageGroups && (
                    <button
                      type="button"
                      aria-label={`Remove from ${group.name}`}
                      disabled={pending}
                      onClick={() =>
                        void run(async () => {
                          await permissionService.removeGroupMember(workspaceId, group.id, editing.userId);
                          await reload();
                        })
                      }
                    >
                      ×
                    </button>
                  )}
                </span>
              ))}
            </div>
          )}
          {settings.canManageGroups && availableGroups.length > 0 && (
            <form
              className="settings-inline-control"
              onSubmit={(event) => {
                event.preventDefault();
                if (!addGroupId) return;
                void run(async () => {
                  await permissionService.addGroupMember(workspaceId, addGroupId, editing.userId);
                  await reload();
                });
              }}
            >
              <select aria-label="Add to group" value={addGroupId} onChange={(event) => setAddGroupId(event.currentTarget.value)}>
                {availableGroups.map((group) => (
                  <option key={group.id} value={group.id}>
                    {group.name}
                  </option>
                ))}
              </select>
              <button type="submit" disabled={pending || !addGroupId}>Add to group</button>
            </form>
          )}
        </section>

        <section className="settings-detail-section">
          <h4>Workspace &amp; space access</h4>
          <p>Direct workspace-wide role grants plus space access inherited via workspace or group rules.</p>
          {userWorkspaceBindings.length > 0 && (
            <div className="settings-access-list">
              {userWorkspaceBindings.map((binding) => (
                <div key={binding.id} className="settings-access-row">
                  <div className="settings-access-copy">
                    <strong>Workspace-wide role</strong>
                    <small>Direct grant on this workspace</small>
                  </div>
                  {settings.canManageRoles ? (
                    <div className="settings-access-controls">
                      <select
                        value={binding.roleId}
                        disabled={pending}
                        onChange={(event) =>
                          void run(async () => {
                            await permissionService.updateBinding(workspaceId, binding.id, { roleId: event.currentTarget.value });
                            await reload();
                          })
                        }
                      >
                        {settings.roles.map((r) => (
                          <option key={r.id} value={r.id}>{r.name}</option>
                        ))}
                      </select>
                      <button
                        type="button"
                        disabled={pending}
                        onClick={() =>
                          void run(async () => {
                            await permissionService.deleteBinding(workspaceId, binding.id);
                            await reload();
                          })
                        }
                      >
                        Remove
                      </button>
                    </div>
                  ) : (
                    <span className="settings-pill">
                      {settings.roles.find((r) => r.id === binding.roleId)?.name ?? "Role"}
                    </span>
                  )}
                </div>
              ))}
            </div>
          )}
          {settings.canManageRoles && (
            <form
              className="settings-inline-control"
              onSubmit={(event) => {
                event.preventDefault();
                if (!addRoleId) return;
                void run(async () => {
                  await permissionService.addBinding(workspaceId, {
                    principalType: "user",
                    principalId: editing.userId,
                    roleId: addRoleId,
                    scopeType: "workspace",
                    scopeId: workspaceId,
                    appliesToChildren: true,
                  });
                  await reload();
                });
              }}
            >
              <select aria-label="Grant workspace role" value={addRoleId} onChange={(event) => setAddRoleId(event.currentTarget.value)}>
                {settings.roles.map((r) => (
                  <option key={r.id} value={r.id}>{r.name}</option>
                ))}
              </select>
              <button type="submit" disabled={pending || !addRoleId}>Grant workspace role</button>
            </form>
          )}
          {editing.accountType === "owner" ? (
            <div className="settings-empty">Owners automatically have full access to all shared spaces in this workspace.</div>
          ) : (
            (() => {
              const summarized = summarizeSpaceAccess(settings, [
                ...userDirectSpaceBindings,
                ...inheritedSpaceBindings,
              ]);
              if (summarized.length === 0) return null;
              return (
                <div className="settings-chip-list">
                  {summarized.map((entry) => (
                    <span key={entry.spaceId} className="settings-chip settings-chip-muted">
                      <AppIcon icon={appIcons.folder} size={12} />
                      <span>
                        {entry.spaceName}: {entry.roles.join(" + ")}
                      </span>
                      <small>(via {entry.sources.join(", ")})</small>
                    </span>
                  ))}
                </div>
              );
            })()
          )}
        </section>

        {isHuman && settings.canManageMembers && (
          <section className="settings-detail-section">
            <h4>Linked sign-in methods</h4>
            <p>Unlinking an SSO identity signs out its sessions; the user can re-link on their next SSO sign-in if their verified email matches.</p>
            {authNotice && <p className="settings-notice">{authNotice}</p>}
            {loadingAuth && !memberAuth ? (
              <div className="settings-empty">Loading…</div>
            ) : !memberAuth || memberAuth.identities.length === 0 ? (
              <div className="settings-empty">No linked sign-in methods yet.</div>
            ) : (
              <div className="identities-list">
                {memberAuth.identities.map((identity) => (
                  <div key={identity.id} className="identity-row">
                    <div className="identity-copy">
                      <strong>
                        {identity.type === "password" ? "Password" : identity.connectionName || "SSO connection"}
                        {identity.connectionStatus && identity.connectionStatus !== "active" && (
                          <small> ({identity.connectionStatus})</small>
                        )}
                      </strong>
                      <small title={identity.externalSubject}>
                        {identity.type === "password" ? identity.externalSubject : `Subject: ${identity.externalSubject}`}
                        {" · "}Linked {new Date(identity.createdAt).toLocaleDateString()}
                      </small>
                    </div>
                    {identity.canUnlink && (
                      <button
                        type="button"
                        className="danger"
                        disabled={pending}
                        onClick={() => void unlinkIdentity(identity.id, identity.type)}
                      >
                        {identity.type === "oidc" ? "Unlink" : "Remove"}
                      </button>
                    )}
                  </div>
                ))}
              </div>
            )}
          </section>
        )}

        {isHuman && settings.canManageMembers && (
          <section className="settings-detail-section">
            <div className="settings-section-head">
              <div>
                <h4>Active sessions</h4>
                <p>Browser and mobile sessions currently signed in as this user.</p>
              </div>
              {memberAuth?.canManage &&
                memberAuth.sessions.some((session) => editing.userId !== currentUserId || !session.current) && (
                  <button type="button" className="danger" disabled={pending} onClick={() => void revokeAllMemberSessions()}>
                    {editing.userId === currentUserId ? "Sign out other sessions" : "Sign out all sessions"}
                  </button>
                )}
            </div>
            {loadingAuth && !memberAuth ? (
              <div className="settings-empty">Loading…</div>
            ) : !memberAuth || memberAuth.sessions.length === 0 ? (
              <div className="settings-empty">No active sessions.</div>
            ) : (
              <div className="identities-list">
                {memberAuth.sessions.map((session) => (
                  <div key={session.id} className="identity-row">
                    <div className="identity-copy">
                      <strong>
                        {describeUserAgent(session.userAgent)}
                        {session.current && <span className="session-current-badge">Current</span>}
                      </strong>
                      <small title={new Date(session.lastSeenAt).toLocaleString()}>
                        {sessionMethodLabel(session)} · Active {formatSessionTime(session.lastSeenAt)}
                      </small>
                    </div>
                    {memberAuth.canManage && !session.current && (
                      <button type="button" className="danger" disabled={pending} onClick={() => void revokeMemberSession(session.id)}>
                        Revoke
                      </button>
                    )}
                  </div>
                ))}
              </div>
            )}
          </section>
        )}

        {isHuman && canSetPasswordOf(editing) && editing.status === "active" && (
          <form className="settings-detail-section" onSubmit={(event) => void setMemberPassword(event)}>
            <h4>Reset password</h4>
            <p>
              {editing.userId === currentUserId
                ? "Change your password."
                : "Set a new password. All existing sessions for this user will be signed out."}
            </p>
            <div className="settings-inline-control">
              <input
                type="password"
                autoComplete="new-password"
                minLength={12}
                value={password}
                onChange={(event) => setPassword(event.currentTarget.value)}
                placeholder="New password (min 12 chars)"
              />
              <button className="primary" type="submit" disabled={pending || password.length < 12}>
                Set password
              </button>
            </div>
          </form>
        )}

        {isHuman && canModifyOwnerTarget(editing) && (
          <section className="settings-detail-section">
            <h4>Membership status</h4>
            <p>{membershipStatusDescription(editing.status, editing.personalContent?.rootCount ?? 0)}</p>
            <div className="settings-footer-actions">
              <div>
                {editing.status === "active" && (
                  <button type="button" disabled={pending} onClick={() => void changeStatus("suspended")}>
                    Suspend user
                  </button>
                )}
                {editing.status === "invited" && (
                  <button className="primary" type="button" disabled={pending} onClick={() => void changeStatus("active")}>
                    Activate user
                  </button>
                )}
                {editing.status === "suspended" && (
                  <button className="primary" type="button" disabled={pending} onClick={() => void changeStatus("active")}>
                    Reactivate user
                  </button>
                )}
                {editing.status === "removed" && (
                  <button className="primary" type="button" disabled={pending} onClick={() => void changeStatus("active")}>
                    Restore membership
                  </button>
                )}
              </div>
              {editing.status !== "removed" && (
                <button className="danger" type="button" disabled={pending} onClick={() => void removeMember()}>
                  Remove user
                </button>
              )}
            </div>
          </section>
        )}
      </div>
    );
  }

  const showAuthColumn = settings?.canManageMembers === true;
  const people = (settings?.members ?? []).filter(
    (member) => member.accountType !== "agent" && member.accountType !== "app",
  );
  const agents = (settings?.members ?? []).filter((member) => member.accountType === "agent");
  const apps = (settings?.members ?? []).filter((member) => member.accountType === "app");
  const q = search.trim().toLowerCase();

  const activeList = tab === "people" ? people : tab === "agents" ? agents : apps;
  const visibleList = q
    ? activeList.filter(
        (m) =>
          (m.name ?? "").toLowerCase().includes(q) ||
          (m.email ?? "").toLowerCase().includes(q) ||
          accountTypeLabel(m.accountType).toLowerCase().includes(q),
      )
    : activeList;

  return (
    <div className="settings-page">
      <SettingsPageHeader
        title="Members"
        description="Manage people, guests, agents, and apps — including their group memberships and workspace access."
        actions={
          tab === "people" && settings?.canInviteMembers ? (
            <button className="primary" type="button" onClick={beginCreate}>
              Add user
            </button>
          ) : undefined
        }
      />

      <div className="tasks-toolbar settings-subtabs">
        <div className="tasks-filters" role="tablist" aria-label="Member categories">
          <button
            type="button"
            role="tab"
            aria-selected={tab === "people"}
            onClick={() => { setTab("people"); setSearch(""); }}
          >
            <span className="tasks-tab-label" data-label="People">People</span>
            <span className="settings-tab-count">{people.length}</span>
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={tab === "agents"}
            onClick={() => { setTab("agents"); setSearch(""); }}
          >
            <span className="tasks-tab-label" data-label="Agents">Agents</span>
            <span className="settings-tab-count">{agents.length}</span>
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={tab === "apps"}
            onClick={() => { setTab("apps"); setSearch(""); }}
          >
            <span className="tasks-tab-label" data-label="Apps">Apps</span>
            <span className="settings-tab-count">{apps.length}</span>
          </button>
        </div>
      </div>

      {(error || localError) && <div className="settings-error">{localError || error}</div>}
      {activeList.length > 5 && (
        <div className="settings-search-bar">
          <AppIcon icon={appIcons.search} size={14} />
          <input
            type="search"
            value={search}
            onChange={(event) => setSearch(event.currentTarget.value)}
            placeholder={`Filter ${tab}…`}
          />
        </div>
      )}
      {!settings && !error && <p className="settings-muted-copy">Loading members…</p>}
      {settings && tab === "people" && (
        <div className="settings-data-table-wrap">
          <div className={`settings-data-table members-table-v2${showAuthColumn ? " with-auth" : ""}`} role="table">
            <div className="settings-data-table-header" role="row">
              <span role="columnheader">User</span>
              <span role="columnheader">Type</span>
              <span role="columnheader">Groups</span>
              {showAuthColumn && <span role="columnheader">Sign-in</span>}
              <span role="columnheader">Status</span>
              <span role="columnheader" aria-hidden="true" />
            </div>
            <div role="rowgroup">
              {visibleList.map((member) => {
                const groupsForUser = settings.groups.filter((g) => g.memberIds.includes(member.userId));
                return (
                  <button
                    className="settings-data-table-row settings-clickable-row"
                    type="button"
                    role="row"
                    key={member.id}
                    disabled={!settings.canManageMembers}
                    aria-label={`Manage ${member.name || member.email || member.userId}`}
                    onClick={() => setSelectedUserId(member.userId)}
                  >
                    <span className="settings-data-table-name member-table-name" role="cell">
                      <span className="member-avatar" aria-hidden="true">
                        {firstGrapheme(member.name || member.email || "?").toUpperCase()}
                      </span>
                      <span className="member-copy">
                        <strong>
                          {member.name || member.email || member.userId}
                          {member.userId === currentUserId ? " (you)" : ""}
                        </strong>
                        <small>{member.email}</small>
                      </span>
                    </span>
                    <span role="cell">{accountTypeLabel(member.accountType)}</span>
                    <span role="cell" className="settings-summary-cell">
                      {groupsForUser.length === 0
                        ? "—"
                        : groupsForUser.length <= 2
                          ? groupsForUser.map((g) => g.name).join(", ")
                          : `${groupsForUser[0].name}, +${groupsForUser.length - 1}`}
                    </span>
                    {showAuthColumn && <span role="cell">{authMethodsLabel(member.authMethods)}</span>}
                    <span role="cell">{statusLabel(member.status)}</span>
                    <span role="cell" className="settings-row-chevron" aria-hidden="true">
                      {settings.canManageMembers && <AppIcon icon={appIcons.chevronRight} size={14} />}
                    </span>
                  </button>
                );
              })}
            </div>
          </div>
          {visibleList.length === 0 && (
            <div className="settings-empty">{q ? "No matching members" : "No members yet"}</div>
          )}
        </div>
      )}

      {settings && (tab === "agents" || tab === "apps") && (
        <div className="settings-data-table-wrap">
          <div className="settings-data-table agents-apps-table-v2" role="table">
            <div className="settings-data-table-header" role="row">
              <span role="columnheader">{tab === "agents" ? "Agent" : "App"}</span>
              <span role="columnheader">{tab === "agents" ? "Access mode" : "Network"}</span>
              <span role="columnheader">Groups</span>
              <span role="columnheader">Status</span>
              <span role="columnheader" aria-hidden="true" />
            </div>
            <div role="rowgroup">
              {visibleList.map((member) => {
                const groupsForUser = settings.groups.filter((g) => g.memberIds.includes(member.userId));
                return (
                  <button
                    className="settings-data-table-row settings-clickable-row"
                    type="button"
                    role="row"
                    key={member.id}
                    aria-label={`Manage ${member.name || member.userId}`}
                    onClick={() => setSelectedUserId(member.userId)}
                  >
                    <span className="settings-data-table-name" role="cell">
                      <AppIcon icon={tab === "agents" ? appIcons.robot : appIcons.window} size={15} />
                      <strong>{member.name || (tab === "agents" ? "Untitled agent" : "Untitled app")}</strong>
                    </span>
                    <span role="cell">
                      {tab === "agents"
                        ? agentAccessModeLabel(member.agentAccessMode)
                        : appNetworkModeLabel(member.appNetworkMode)}
                    </span>
                    <span role="cell" className="settings-summary-cell">
                      {groupsForUser.length === 0
                        ? "—"
                        : groupsForUser.length <= 2
                          ? groupsForUser.map((g) => g.name).join(", ")
                          : `${groupsForUser[0].name}, +${groupsForUser.length - 1}`}
                    </span>
                    <span role="cell">
                      {tab === "agents"
                        ? member.agentConnected
                          ? "Connected"
                          : "Offline"
                        : statusLabel(member.status)}
                    </span>
                    <span role="cell" className="settings-row-chevron" aria-hidden="true">
                      <AppIcon icon={appIcons.chevronRight} size={14} />
                    </span>
                  </button>
                );
              })}
            </div>
          </div>
          {visibleList.length === 0 && (
            <div className="settings-empty">
              {q
                ? `No matching ${tab}`
                : tab === "agents"
                  ? "No agents in this workspace yet. Create an agent from any space in the sidebar."
                  : "No apps in this workspace yet. Create an app from any space in the sidebar."}
            </div>
          )}
        </div>
      )}
    </div>
  );
}

// -- Groups ------------------------------------------------------------------

export function GroupsSettings({ workspaceId, settings, error, reload }: SettingsSectionProps) {
  const [editing, setEditing] = React.useState<PermissionGroup | null>(null);
  const [creating, setCreating] = React.useState(false);
  const [pending, setPending] = React.useState(false);
  const [localError, setLocalError] = React.useState<string | null>(null);
  const [memberId, setMemberId] = React.useState("");

  const availableMembers =
    settings?.members.filter((member) => member.status === "active" && !editing?.memberIds.includes(member.userId)) ?? [];

  React.useEffect(() => {
    if (!availableMembers.some((member) => member.userId === memberId)) {
      setMemberId(availableMembers[0]?.userId ?? "");
    }
  }, [availableMembers, memberId]);

  async function run(action: () => Promise<void>) {
    setPending(true);
    setLocalError(null);
    try {
      await action();
    } catch (reason) {
      setLocalError(message(reason));
    } finally {
      setPending(false);
    }
  }

  async function saveGroup(event: React.FormEvent) {
    event.preventDefault();
    if (!editing?.name.trim()) return;
    await run(async () => {
      const attrs = { name: editing.name.trim(), description: editing.description ?? "" };
      if (creating) await permissionService.createGroup(workspaceId, attrs);
      else await permissionService.updateGroup(workspaceId, editing.id, attrs);
      setEditing(null);
      setCreating(false);
      await reload();
    });
  }

  function closeEditor() {
    setEditing(null);
    setCreating(false);
    setLocalError(null);
  }

  if (editing && settings) {
    const groupBindings = creating
      ? []
      : settings.bindings.filter((b) => b.principalType === "group" && b.principalId === editing.id);

    return (
      <div className="settings-page">
        <SettingsSubpageHeader
          backLabel="Groups"
          title={creating ? "New group" : editing.name}
          subtitle={creating ? "Create a group to grant access to multiple people at once." : "Manage group details, members, and granted access."}
          onBack={closeEditor}
        />
        {localError && <div className="settings-error">{localError}</div>}

        <form className="settings-detail-section settings-form-grid" onSubmit={(event) => void saveGroup(event)}>
          <h4>Details</h4>
          <label>
            <span>Name</span>
            <input autoFocus={creating} value={editing.name} onChange={(event) => setEditing({ ...editing, name: event.currentTarget.value })} placeholder="Engineering" />
          </label>
          <label>
            <span>Description</span>
            <input value={editing.description ?? ""} onChange={(event) => setEditing({ ...editing, description: event.currentTarget.value })} placeholder="Optional description" />
          </label>
          <div className="settings-footer-actions">
            {!creating ? (
              <button
                className="danger"
                type="button"
                disabled={pending}
                onClick={() =>
                  void run(async () => {
                    await permissionService.deleteGroup(workspaceId, editing.id);
                    closeEditor();
                    await reload();
                  })
                }
              >
                Delete group
              </button>
            ) : (
              <span />
            )}
            <button className="primary" type="submit" disabled={pending || !editing.name.trim()}>
              {creating ? "Create group" : "Save changes"}
            </button>
          </div>
        </form>

        {!creating && (
          <>
            <section className="settings-detail-section">
              <h4>Members ({editing.memberIds.length})</h4>
              <div className="group-member-list">
                {editing.memberIds.length === 0 && <div className="settings-empty">No members in this group yet.</div>}
                {editing.memberIds.map((id) => {
                  const member = settings.members.find((candidate) => candidate.userId === id);
                  return (
                    <div className="group-member-row" key={id}>
                      <span>
                        <strong>{member?.name || member?.email || id}</strong>
                        <small>
                          {member?.accountType === "agent"
                            ? "Agent"
                            : member?.accountType === "app"
                              ? "App"
                              : member?.email}
                        </small>
                      </span>
                      <button
                        type="button"
                        disabled={pending}
                        onClick={() =>
                          void run(async () => {
                            await permissionService.removeGroupMember(workspaceId, editing.id, id);
                            setEditing({ ...editing, memberIds: editing.memberIds.filter((m) => m !== id) });
                            await reload();
                          })
                        }
                      >
                        Remove
                      </button>
                    </div>
                  );
                })}
              </div>
              {availableMembers.length > 0 && (
                <form
                  className="settings-inline-control"
                  onSubmit={(event) => {
                    event.preventDefault();
                    if (!memberId) return;
                    void run(async () => {
                      await permissionService.addGroupMember(workspaceId, editing.id, memberId);
                      setEditing({ ...editing, memberIds: [...editing.memberIds, memberId] });
                      await reload();
                    });
                  }}
                >
                  <select value={memberId} onChange={(event) => setMemberId(event.currentTarget.value)}>
                    {availableMembers.map((member) => (
                      <option key={member.userId} value={member.userId}>
                        {principalDisplayName(settings, "user", member.userId)}
                      </option>
                    ))}
                  </select>
                  <button className="primary" type="submit" disabled={pending || !memberId}>
                    Add member
                  </button>
                </form>
              )}
            </section>

            <section className="settings-detail-section">
              <h4>Access granted to this group</h4>
              <p>Spaces and workspace-level roles currently assigned to this group.</p>
              {groupBindings.length === 0 ? (
                <div className="settings-empty">Not assigned to any space or workspace role yet. Assign it in Spaces or Roles.</div>
              ) : (
                <div className="settings-access-list">
                  {groupBindings.map((b) => {
                    const roleName = settings.roles.find((r) => r.id === b.roleId)?.name ?? "Role";
                    const targetLabel =
                      b.scopeType === "workspace"
                        ? "Workspace-wide"
                        : settings.spaces.find((s) => s.id === b.scopeId)?.name ?? "Space";
                    return (
                      <div key={b.id} className="settings-access-row">
                        <div className="settings-access-copy">
                          <strong>{targetLabel}</strong>
                          <small>{roleName}</small>
                        </div>
                        <button
                          type="button"
                          disabled={pending}
                          onClick={() =>
                            void run(async () => {
                              await permissionService.deleteBinding(workspaceId, b.id);
                              await reload();
                            })
                          }
                        >
                          Remove
                        </button>
                      </div>
                    );
                  })}
                </div>
              )}
            </section>
          </>
        )}
      </div>
    );
  }

  return (
    <div className="settings-page">
      <SettingsPageHeader
        title="Groups"
        description="Organize members into teams so space and workspace roles can be managed once instead of per person."
        actions={
          settings?.canManageGroups ? (
            <button
              className="primary"
              type="button"
              onClick={() => {
                setCreating(true);
                setEditing({ id: "new", name: "", description: "", memberIds: [] });
              }}
            >
              New group
            </button>
          ) : undefined
        }
      />
      {(error || localError) && <div className="settings-error">{localError || error}</div>}
      {!settings && !error && <p className="settings-muted-copy">Loading groups…</p>}
      {settings && (
        <div className="settings-data-table-wrap">
          <div className="settings-data-table groups-table-v2" role="table">
            <div className="settings-data-table-header" role="row">
              <span role="columnheader">Group</span>
              <span role="columnheader">Members</span>
              <span role="columnheader">Access granted</span>
              <span role="columnheader" aria-hidden="true" />
            </div>
            <div role="rowgroup">
              {settings.groups.map((group) => {
                const grants = settings.bindings.filter((b) => b.principalType === "group" && b.principalId === group.id);
                const grantLabels = grants.map((b) => {
                  const target =
                    b.scopeType === "workspace"
                      ? "Workspace"
                      : settings.spaces.find((s) => s.id === b.scopeId)?.name ?? "Space";
                  const role = settings.roles.find((r) => r.id === b.roleId)?.name ?? "Role";
                  return `${target} · ${role}`;
                });
                return (
                  <button
                    className="settings-data-table-row settings-clickable-row"
                    type="button"
                    role="row"
                    key={group.id}
                    disabled={!settings.canManageGroups}
                    aria-label={`Edit ${group.name}`}
                    onClick={() => {
                      setCreating(false);
                      setEditing({ ...group, memberIds: [...group.memberIds] });
                    }}
                  >
                    <span className="settings-data-table-name settings-stack-cell" role="cell">
                      <strong>{group.name}</strong>
                      {group.description && <small>{group.description}</small>}
                    </span>
                    <span role="cell">
                      {group.memberIds.length} {group.memberIds.length === 1 ? "member" : "members"}
                    </span>
                    <span role="cell" className="settings-summary-cell">
                      {grantLabels.length === 0
                        ? "None"
                        : grantLabels.length <= 2
                          ? grantLabels.join(", ")
                          : `${grantLabels[0]}, +${grantLabels.length - 1}`}
                    </span>
                    <span role="cell" className="settings-row-chevron" aria-hidden="true">
                      {settings.canManageGroups && <AppIcon icon={appIcons.chevronRight} size={14} />}
                    </span>
                  </button>
                );
              })}
            </div>
          </div>
          {settings.groups.length === 0 && <div className="settings-empty">No groups yet</div>}
        </div>
      )}
    </div>
  );
}

// -- Spaces ------------------------------------------------------------------

export function SpacesSettings({
  workspaceId,
  settings,
  error,
  reload,
  initialSpaceId,
}: SettingsSectionProps & { initialSpaceId?: string }) {
  const [name, setName] = React.useState("");
  const [editing, setEditing] = React.useState<PermissionSpace | null>(null);
  const [creating, setCreating] = React.useState(false);
  const [pending, setPending] = React.useState(false);
  const [localError, setLocalError] = React.useState<string | null>(null);
  const [principalType, setPrincipalType] = React.useState<"workspace_members" | "group" | "user">("workspace_members");
  const [principalId, setPrincipalId] = React.useState(workspaceId);
  const [roleId, setRoleId] = React.useState("");
  const appliedInitialSpaceRef = React.useRef<string | undefined>(undefined);

  const spaces = settings?.spaces ?? [];
  const canCreateSpaces = settings?.canCreateSpaces ?? settings?.canManageSpaces ?? false;

  React.useEffect(() => {
    if (!initialSpaceId || !settings || appliedInitialSpaceRef.current === initialSpaceId) return;
    const match = settings.spaces.find((s) => s.id === initialSpaceId);
    if (match) {
      appliedInitialSpaceRef.current = initialSpaceId;
      setEditing({ ...match });
    }
  }, [initialSpaceId, settings]);
  const principals =
    principalType === "workspace_members"
      ? [{ id: workspaceId, label: "Everyone in workspace" }]
      : principalType === "group"
        ? (settings?.groups ?? []).map((group) => ({ id: group.id, label: group.name || group.id }))
        : (settings?.members.filter((member) => member.status === "active") ?? []).map((member) => ({
            id: member.userId,
            label: principalDisplayName(settings, "user", member.userId),
          }));

  React.useEffect(() => {
    if (!principals.some((principal) => principal.id === principalId)) {
      setPrincipalId(principals[0]?.id ?? "");
    }
  }, [principalId, principals]);

  React.useEffect(() => {
    if (!settings?.roles.some((role) => role.id === roleId)) {
      setRoleId(settings?.roles[0]?.id ?? "");
    }
  }, [roleId, settings?.roles]);

  async function run(action: () => Promise<void>) {
    setPending(true);
    setLocalError(null);
    try {
      await action();
    } catch (reason) {
      setLocalError(message(reason));
    } finally {
      setPending(false);
    }
  }

  function closeEditor() {
    setEditing(null);
    setCreating(false);
    setName("");
    setLocalError(null);
  }

  if (creating) {
    return (
      <div className="settings-page">
        <SettingsSubpageHeader
          backLabel="Spaces"
          title="New space"
          subtitle="Spaces organize shared pages, tables, and channels with shared inherited access rules."
          onBack={closeEditor}
        />
        {localError && <div className="settings-error">{localError}</div>}
        <form
          className="settings-detail-section settings-form-grid"
          onSubmit={(event) => {
            event.preventDefault();
            if (!name.trim()) return;
            void run(async () => {
              await permissionService.createSpace(workspaceId, { name: name.trim() });
              closeEditor();
              await reload();
            });
          }}
        >
          <label>
            <span>Space name</span>
            <input autoFocus value={name} onChange={(event) => setName(event.currentTarget.value)} placeholder="Engineering" />
          </label>
          <div className="settings-footer-actions">
            <button type="button" onClick={closeEditor}>Cancel</button>
            <button className="primary" type="submit" disabled={pending || !name.trim()}>
              {pending ? "Creating…" : "Create space"}
            </button>
          </div>
        </form>
      </div>
    );
  }

  if (editing && settings) {
    const spaceBindings = settings.bindings.filter((b) => b.scopeType === "space" && b.scopeId === editing.id);
    const spacePerms = settings.spacePermissions?.[editing.id];
    const canRenameOrDelete = spacePerms ? spacePerms.canManageSpace : canCreateSpaces;
    const canManageSpaceRoles = spacePerms ? spacePerms.canManageRoles : true;
    const delegableRoleIds = new Set(
      spacePerms ? spacePerms.delegableRoleIds : settings.roles.map((r) => r.id),
    );
    const assignableRoles = settings.roles.filter((r) => delegableRoleIds.has(r.id));
    const effectiveAddRoleId = assignableRoles.some((r) => r.id === roleId)
      ? roleId
      : assignableRoles[0]?.id ?? "";

    return (
      <div className="settings-page">
        <SettingsSubpageHeader
          backLabel="Spaces"
          title={editing.name}
          subtitle="Every page, table, and channel inside this space inherits the access rules below unless restricted individually."
          badge={<span className="settings-pill">{editing.kind === "personal" ? "Personal" : "Shared"}</span>}
          onBack={closeEditor}
        />
        {localError && <div className="settings-error">{localError}</div>}

        {canRenameOrDelete && (
          <form
            className="settings-detail-section settings-form-grid"
            onSubmit={(event) => {
              event.preventDefault();
              if (!editing.name.trim()) return;
              void run(async () => {
                await permissionService.updateSpace(workspaceId, editing.id, { name: editing.name.trim() });
                await reload();
              });
            }}
          >
            <h4>General</h4>
            <label>
              <span>Name</span>
              <input value={editing.name} onChange={(event) => setEditing({ ...editing, name: event.currentTarget.value })} />
            </label>
            <div className="settings-footer-actions">
              <button
                className="danger"
                type="button"
                disabled={pending}
                onClick={() =>
                  void run(async () => {
                    await permissionService.deleteSpace(workspaceId, editing.id);
                    closeEditor();
                    await reload();
                  })
                }
              >
                Delete space
              </button>
              <button className="primary" type="submit" disabled={pending || !editing.name.trim()}>
                Save name
              </button>
            </div>
          </form>
        )}

        <section className="settings-detail-section">
          <h4>Inherited access ({spaceBindings.length})</h4>
          <p>Grant roles to everyone in the workspace, specific groups, or individual people.</p>
          {spaceBindings.length === 0 ? (
            <div className="settings-empty">No access rules yet. Only workspace owners can access this space until a rule is added.</div>
          ) : (
            <div className="settings-access-list">
              {spaceBindings.map((binding) => {
                const member =
                  binding.principalType === "user"
                    ? settings.members.find((candidate) => candidate.userId === binding.principalId)
                    : null;
                const canModifyBinding = canManageSpaceRoles && delegableRoleIds.has(binding.roleId);
                return (
                  <div className="settings-access-row" key={binding.id}>
                    <div className="settings-access-copy">
                      <span className="settings-access-principal">
                        <AppIcon icon={principalIcon(binding.principalType, member)} size={14} />
                        <strong>{principalDisplayName(settings, binding.principalType, binding.principalId)}</strong>
                      </span>
                      <small>{principalKindLabel(binding.principalType, member)}</small>
                    </div>
                    {canModifyBinding ? (
                      <div className="settings-access-controls">
                        <select
                          aria-label="Role"
                          value={binding.roleId}
                          disabled={pending}
                          onChange={(event) =>
                            void run(async () => {
                              await permissionService.updateBinding(workspaceId, binding.id, { roleId: event.currentTarget.value });
                              await reload();
                            })
                          }
                        >
                          {settings.roles.map((role) => (
                            <option
                              key={role.id}
                              value={role.id}
                              disabled={!delegableRoleIds.has(role.id) && role.id !== binding.roleId}
                            >
                              {role.name}
                            </option>
                          ))}
                        </select>
                        <button
                          type="button"
                          disabled={pending}
                          onClick={() =>
                            void run(async () => {
                              await permissionService.deleteBinding(workspaceId, binding.id);
                              await reload();
                            })
                          }
                        >
                          Remove
                        </button>
                      </div>
                    ) : (
                      <span className="settings-pill">
                        {settings.roles.find((role) => role.id === binding.roleId)?.name ?? "Role"}
                      </span>
                    )}
                  </div>
                );
              })}
            </div>
          )}

          {canManageSpaceRoles && assignableRoles.length > 0 && (
            <form
              className="team-permission-add"
              onSubmit={(event) => {
                event.preventDefault();
                if (!effectiveAddRoleId) return;
                void run(async () => {
                  await permissionService.addBinding(workspaceId, {
                    principalType,
                    principalId,
                    roleId: effectiveAddRoleId,
                    scopeType: "space",
                    scopeId: editing.id,
                    appliesToChildren: true,
                  });
                  await reload();
                });
              }}
            >
              <select value={principalType} onChange={(event) => setPrincipalType(event.currentTarget.value as typeof principalType)}>
                <option value="workspace_members">Workspace</option>
                <option value="group">Group</option>
                <option value="user">User / Agent / App</option>
              </select>
              <select value={principalId} onChange={(event) => setPrincipalId(event.currentTarget.value)}>
                {principals.map((principal) => (
                  <option key={principal.id} value={principal.id}>{principal.label}</option>
                ))}
              </select>
              <select value={effectiveAddRoleId} onChange={(event) => setRoleId(event.currentTarget.value)}>
                {assignableRoles.map((role) => (
                  <option key={role.id} value={role.id}>{role.name}</option>
                ))}
              </select>
              <button className="primary" type="submit" disabled={pending || !principalId || !effectiveAddRoleId}>
                Add rule
              </button>
            </form>
          )}
        </section>
      </div>
    );
  }

  return (
    <div className="settings-page">
      <SettingsPageHeader
        title="Spaces"
        description="Spaces are shared content trees. Pages, tables, and channels inside a space inherit its access rules."
        actions={
          canCreateSpaces ? (
            <button className="primary" type="button" onClick={() => setCreating(true)}>
              New space
            </button>
          ) : undefined
        }
      />
      {(error || localError) && <div className="settings-error">{localError || error}</div>}
      {!settings && !error && <p className="settings-muted-copy">Loading spaces…</p>}
      {settings && (
        <div className="settings-data-table-wrap">
          <div className="settings-data-table spaces-table-v2" role="table">
            <div className="settings-data-table-header" role="row">
              <span role="columnheader">Space</span>
              <span role="columnheader">Type</span>
              <span role="columnheader">Who has access</span>
              <span role="columnheader" aria-hidden="true" />
            </div>
            <div role="rowgroup">
              {spaces.map((space) => {
                const spaceBindings = settings.bindings.filter((b) => b.scopeType === "space" && b.scopeId === space.id);
                const summaryChips = spaceBindings.slice(0, 2).map((b) => {
                  const who = principalDisplayName(settings, b.principalType, b.principalId);
                  const role = settings.roles.find((r) => r.id === b.roleId)?.name ?? "Role";
                  return `${who} · ${role}`;
                });
                const extraCount = Math.max(0, spaceBindings.length - summaryChips.length);
                return (
                  <button
                    className="settings-data-table-row settings-clickable-row"
                    type="button"
                    role="row"
                    key={space.id}
                    disabled={!settings.canManageSpaces}
                    aria-label={`Open settings for ${space.name}`}
                    onClick={() => setEditing({ ...space })}
                  >
                    <span role="cell" className="settings-data-table-name">
                      <AppIcon icon={appIcons.folder} size={15} />
                      <strong>{space.name}</strong>
                    </span>
                    <span role="cell">{space.kind === "personal" ? "Personal" : "Shared"}</span>
                    <span role="cell" className="settings-summary-cell">
                      {summaryChips.length === 0 ? (
                        <span className="settings-muted-copy">Owners only</span>
                      ) : (
                        <>
                          {summaryChips.join(", ")}
                          {extraCount > 0 ? ` +${extraCount}` : ""}
                        </>
                      )}
                    </span>
                    <span role="cell" className="settings-row-chevron" aria-hidden="true">
                      {settings.canManageSpaces && <AppIcon icon={appIcons.chevronRight} size={14} />}
                    </span>
                  </button>
                );
              })}
            </div>
          </div>
          {spaces.length === 0 && <div className="settings-empty">No spaces yet</div>}
        </div>
      )}
    </div>
  );
}

// -- Roles & Permissions -----------------------------------------------------

export function RolesSettings({ workspaceId, settings, error, reload }: SettingsSectionProps) {
  const [editing, setEditing] = React.useState<PermissionRole | null>(null);
  const [creating, setCreating] = React.useState(false);
  const [pending, setPending] = React.useState(false);
  const [localError, setLocalError] = React.useState<string | null>(null);
  const [principalType, setPrincipalType] = React.useState<"workspace_members" | "group" | "user">("user");
  const [principalId, setPrincipalId] = React.useState("");
  const [roleId, setRoleId] = React.useState("");

  const principals =
    principalType === "workspace_members"
      ? [{ id: workspaceId, label: "Everyone in workspace" }]
      : principalType === "group"
        ? (settings?.groups ?? []).map((group) => ({ id: group.id, label: group.name || group.id }))
        : (settings?.members.filter((member) => member.status === "active") ?? []).map((member) => ({
            id: member.userId,
            label: principalDisplayName(settings, "user", member.userId),
          }));

  React.useEffect(() => {
    if (!principals.some((principal) => principal.id === principalId)) {
      setPrincipalId(principals[0]?.id ?? "");
    }
  }, [principalId, principals]);

  React.useEffect(() => {
    if (!settings?.roles.some((role) => role.id === roleId)) {
      setRoleId(settings?.roles[0]?.id ?? "");
    }
  }, [roleId, settings?.roles]);

  async function run(action: () => Promise<void>) {
    setPending(true);
    setLocalError(null);
    try {
      await action();
    } catch (reason) {
      setLocalError(message(reason));
    } finally {
      setPending(false);
    }
  }

  function closeEditor() {
    setEditing(null);
    setCreating(false);
    setLocalError(null);
  }

  async function saveRole(event: React.FormEvent) {
    event.preventDefault();
    if (!editing?.name.trim()) return;
    await run(async () => {
      const attrs = {
        name: editing.name.trim(),
        description: editing.description ?? "",
        capabilities: editing.capabilities,
      };
      if (creating) await permissionService.createRole(workspaceId, attrs);
      else await permissionService.updateRole(workspaceId, editing.id, attrs);
      closeEditor();
      await reload();
    });
  }

  if (editing && settings) {
    const usageCount = creating ? 0 : settings.bindings.filter((b) => b.roleId === editing.id).length;
    const knownCaps = new Set(Object.keys(CAPABILITY_META));
    const visibleCaps = settings.capabilities.filter(
      (c) => !HIDDEN_CAPABILITIES.has(c) || editing.capabilities.includes(c),
    );
    const unknownCaps = visibleCaps.filter((c) => !knownCaps.has(c));

    function toggleCapability(cap: string, checked: boolean) {
      setEditing((cur) =>
        cur
          ? {
              ...cur,
              capabilities: checked
                ? [...new Set([...cur.capabilities, cap])]
                : cur.capabilities.filter((item) => item !== cap),
            }
          : cur,
      );
    }

    return (
      <div className="settings-page">
        <SettingsSubpageHeader
          backLabel="Roles"
          title={creating ? "New role" : editing.name}
          subtitle={
            creating
              ? "Bundle capabilities into a reusable role for spaces, pages, or workspace administration."
              : usageCount > 0
                ? `Currently used in ${usageCount} access ${usageCount === 1 ? "rule" : "rules"}. Changes take effect immediately.`
                : "Not assigned to any access rule yet."
          }
          badge={
            !creating ? (
              <span className="settings-pill">{editing.seedKey ? "Built-in" : "Custom"}</span>
            ) : undefined
          }
          onBack={closeEditor}
        />
        {localError && <div className="settings-error">{localError}</div>}

        <form className="settings-role-form" onSubmit={(event) => void saveRole(event)}>
          <section className="settings-detail-section settings-form-grid">
            <h4>Role details</h4>
            <label>
              <span>Name</span>
              <input
                autoFocus={creating}
                value={editing.name}
                onChange={(event) => setEditing({ ...editing, name: event.currentTarget.value })}
                placeholder="Content Reviewer"
              />
            </label>
            <label>
              <span>Description</span>
              <input
                value={editing.description ?? ""}
                onChange={(event) => setEditing({ ...editing, description: event.currentTarget.value })}
                placeholder="What people with this role can do"
              />
            </label>
          </section>

          <section className="settings-detail-section">
            <h4>Capabilities ({editing.capabilities.length})</h4>
            <p>Select which actions this role allows. Workspace administration capabilities only apply to workspace-wide grants.</p>
            <div className="capability-groups">
              {CAPABILITY_GROUPS.map((group) => {
                const caps = visibleCaps.filter((cap) => CAPABILITY_META[cap]?.group === group.id);
                if (caps.length === 0) return null;
                return (
                  <div key={group.id} className="capability-group-card">
                    <div className="capability-group-head">
                      <strong>{group.title}</strong>
                      <small>{group.description}</small>
                    </div>
                    <div className="capability-group-list">
                      {caps.map((cap) => {
                        const meta = CAPABILITY_META[cap];
                        const checked = editing.capabilities.includes(cap);
                        return (
                          <label key={cap} className="capability-option">
                            <input
                              type="checkbox"
                              checked={checked}
                              onChange={(event) => toggleCapability(cap, event.currentTarget.checked)}
                            />
                            <span>
                              <strong>{meta?.label ?? capabilityLabel(cap)}</strong>
                              {meta?.description && <small>{meta.description}</small>}
                            </span>
                          </label>
                        );
                      })}
                    </div>
                  </div>
                );
              })}
              {unknownCaps.length > 0 && (
                <div className="capability-group-card">
                  <div className="capability-group-head">
                    <strong>Other</strong>
                  </div>
                  <div className="capability-group-list">
                    {unknownCaps.map((cap) => (
                      <label key={cap} className="capability-option">
                        <input
                          type="checkbox"
                          checked={editing.capabilities.includes(cap)}
                          onChange={(event) => toggleCapability(cap, event.currentTarget.checked)}
                        />
                        <span><strong>{capabilityLabel(cap)}</strong></span>
                      </label>
                    ))}
                  </div>
                </div>
              )}
            </div>
          </section>

          <div className="settings-footer-actions settings-role-footer">
            {!creating ? (
              <button
                className="danger"
                type="button"
                disabled={pending}
                onClick={() =>
                  void run(async () => {
                    await permissionService.deleteRole(workspaceId, editing.id);
                    closeEditor();
                    await reload();
                  })
                }
              >
                Delete role
              </button>
            ) : (
              <span />
            )}
            <div className="settings-header-actions">
              <button type="button" onClick={closeEditor}>Cancel</button>
              <button className="primary" type="submit" disabled={pending || !editing.name.trim()}>
                {creating ? "Create role" : "Save role"}
              </button>
            </div>
          </div>
        </form>
      </div>
    );
  }

  const workspaceBindings =
    settings?.bindings.filter((binding) => binding.scopeType === "workspace" && binding.scopeId === workspaceId) ?? [];

  return (
    <div className="settings-page">
      <SettingsPageHeader
        title="Roles & permissions"
        description="Define reusable capability bundles for Spaces and pages, or grant workspace-wide admin roles."
        actions={
          settings?.canManageRoles ? (
            <button
              className="primary"
              type="button"
              onClick={() => {
                setCreating(true);
                setEditing({ id: "new", name: "", description: "", capabilities: ["view"], seedKey: null });
              }}
            >
              New role
            </button>
          ) : undefined
        }
      />

      <div className="settings-explainer">
        <strong>How permissions work:</strong>{" "}
        <span>
          <strong>Account type</strong> (in Members) sets whether someone is an Owner, Member, or Guest.{" "}
          <strong>Space access</strong> (in Spaces) controls who sees and edits each space.{" "}
          <strong>Workspace-wide grants</strong> below delegate admin capabilities like managing groups, roles, or apps.
        </span>
      </div>

      {(error || localError) && <div className="settings-error">{localError || error}</div>}
      {!settings && !error && <p className="settings-muted-copy">Loading roles…</p>}
      {settings && (
        <>
          <section className="settings-detail-section">
            <h4>Role definitions</h4>
            <div className="settings-data-table-wrap">
              <div className="settings-data-table roles-table-v2" role="table">
                <div className="settings-data-table-header" role="row">
                  <span role="columnheader">Role</span>
                  <span role="columnheader">Capabilities</span>
                  <span role="columnheader">Used in</span>
                  <span role="columnheader" aria-hidden="true" />
                </div>
                <div role="rowgroup">
                  {settings.roles.map((role) => {
                    const ruleCount = settings.bindings.filter((b) => b.roleId === role.id).length;
                    return (
                      <button
                        className="settings-data-table-row settings-clickable-row"
                        type="button"
                        role="row"
                        key={role.id}
                        disabled={!settings.canManageRoles}
                        aria-label={`Edit ${role.name}`}
                        onClick={() => {
                          setCreating(false);
                          setEditing({ ...role, capabilities: [...role.capabilities] });
                        }}
                      >
                        <span className="settings-data-table-name settings-stack-cell" role="cell">
                          <span className="settings-title-with-badge">
                            <strong>{role.name}</strong>
                            <span className="settings-pill">{role.seedKey ? "Built-in" : "Custom"}</span>
                            <span className="settings-pill">{roleScopeBadge(role)}</span>
                          </span>
                          <small>{role.description || "No description"}</small>
                        </span>
                        <span role="cell">
                          {role.capabilities.length} {role.capabilities.length === 1 ? "capability" : "capabilities"}
                        </span>
                        <span role="cell">
                          {ruleCount === 0 ? "Unused" : `${ruleCount} ${ruleCount === 1 ? "rule" : "rules"}`}
                        </span>
                        <span role="cell" className="settings-row-chevron" aria-hidden="true">
                          {settings.canManageRoles && <AppIcon icon={appIcons.chevronRight} size={14} />}
                        </span>
                      </button>
                    );
                  })}
                </div>
              </div>
            </div>
          </section>

          {settings.canManageRoles && (
            <section className="settings-detail-section">
              <h4>Workspace-wide role grants</h4>
              <p>
                Apply workspace-only capabilities (such as browsing the member directory, inviting members,
                or managing groups, roles, and apps) without making someone an Owner.
                A default <strong>Everyone in workspace · Viewer</strong> grant lets members browse the directory.
              </p>
              {workspaceBindings.length === 0 ? (
                <div className="settings-empty">No workspace-wide role grants yet. Owners have full administrative access by default.</div>
              ) : (
                <div className="settings-access-list">
                  {workspaceBindings.map((binding) => {
                    const member =
                      binding.principalType === "user"
                        ? settings.members.find((candidate) => candidate.userId === binding.principalId)
                        : null;
                    return (
                      <div className="settings-access-row" key={binding.id}>
                        <div className="settings-access-copy">
                          <span className="settings-access-principal">
                            <AppIcon icon={principalIcon(binding.principalType, member)} size={14} />
                            <strong>{principalDisplayName(settings, binding.principalType, binding.principalId)}</strong>
                          </span>
                          <small>{principalKindLabel(binding.principalType, member)}</small>
                        </div>
                        <div className="settings-access-controls">
                          <select
                            value={binding.roleId}
                            disabled={pending}
                            onChange={(event) =>
                              void run(async () => {
                                await permissionService.updateBinding(workspaceId, binding.id, { roleId: event.currentTarget.value });
                                await reload();
                              })
                            }
                          >
                            {settings.roles.map((role) => (
                              <option key={role.id} value={role.id}>{role.name}</option>
                            ))}
                          </select>
                          <button
                            type="button"
                            disabled={pending}
                            onClick={() =>
                              void run(async () => {
                                await permissionService.deleteBinding(workspaceId, binding.id);
                                await reload();
                              })
                            }
                          >
                            Remove
                          </button>
                        </div>
                      </div>
                    );
                  })}
                </div>
              )}
              <form
                className="team-permission-add"
                onSubmit={(event) => {
                  event.preventDefault();
                  void run(async () => {
                    await permissionService.addBinding(workspaceId, {
                      principalType,
                      principalId,
                      roleId,
                      scopeType: "workspace",
                      scopeId: workspaceId,
                      appliesToChildren: true,
                    });
                    await reload();
                  });
                }}
              >
                <select value={principalType} onChange={(event) => setPrincipalType(event.currentTarget.value as typeof principalType)}>
                  <option value="user">User / Agent / App</option>
                  <option value="group">Group</option>
                  <option value="workspace_members">Workspace</option>
                </select>
                <select value={principalId} onChange={(event) => setPrincipalId(event.currentTarget.value)}>
                  {principals.map((principal) => (
                    <option key={principal.id} value={principal.id}>{principal.label}</option>
                  ))}
                </select>
                <select value={roleId} onChange={(event) => setRoleId(event.currentTarget.value)}>
                  {settings.roles.map((role) => (
                    <option key={role.id} value={role.id}>{role.name}</option>
                  ))}
                </select>
                <button className="primary" type="submit" disabled={pending || !principalId || !roleId}>
                  Grant
                </button>
              </form>
            </section>
          )}
        </>
      )}
    </div>
  );
}
