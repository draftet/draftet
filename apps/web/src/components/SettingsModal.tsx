import type { LocalSnapshot } from "db-js";
import React from "react";
import { useAppStore } from "../appStore";
import { hasCapability } from "../authorization";
import { appIcons } from "../icons";
import { permissionService, type WorkspacePermissionSettings } from "../services";
import { AppIcon } from "./AppIcon";
import { Modal } from "./overlays";
import {
  AppearanceSettings,
  NotificationsSettings,
  SecuritySessionsSettings,
} from "./settings/AccountSettings";
import { ColorSettings } from "./settings/ColorSettings";
import { AuthenticationSettings } from "./settings/AuthenticationSettings";
import {
  GroupsSettings,
  MembersSettings,
  RolesSettings,
  SpacesSettings,
} from "./settings/PermissionsSettings";
import { StorageSettings } from "./settings/StorageSettings";
import { EmojiSettings, GeneralSettings } from "./settings/WorkspaceSettings";

export type SettingsPage =
  | "appearance"
  | "notifications"
  | "sessions"
  | "workspace"
  | "storage"
  | "colors"
  | "emoji"
  | "members"
  | "spaces"
  | "groups"
  | "roles"
  | "authentication";

export function SettingsModal({
  data,
  initialPage,
  initialSpaceId,
  onClose,
  onNavigate,
  onOpenTrash,
}: {
  data: LocalSnapshot;
  initialPage?: SettingsPage;
  initialSpaceId?: string;
  onClose: () => void;
  onNavigate?: (resourceId: string) => void;
  onOpenTrash?: () => void;
}) {
  const access = useAppStore((state) => state.authorization.access);
  const workspaceAccess = access.workspace;
  const canManageWorkspace = hasCapability(workspaceAccess, "manage_workspace");
  const canCreateSpaces = hasCapability(workspaceAccess, "manage_space");
  const canManageAnySpace =
    canCreateSpaces ||
    Object.values(access.spaces).some(
      (mask) => hasCapability(mask, "manage_space") || hasCapability(mask, "manage_space_roles"),
    );
  const canManageGroups = hasCapability(workspaceAccess, "manage_groups");
  const canManageRoles = hasCapability(workspaceAccess, "manage_roles");
  const canManageMembers = canManageWorkspace || hasCapability(workspaceAccess, "invite_members");
  const hasPeopleAccess = canManageMembers || canManageAnySpace || canManageGroups || canManageRoles;
  const hasAdministrativeSettings = canManageWorkspace || hasPeopleAccess;

  const [page, setPage] = React.useState<SettingsPage>(
    initialPage ?? (canManageWorkspace ? "workspace" : canManageAnySpace ? "spaces" : "appearance"),
  );
  const [settings, setSettings] = React.useState<WorkspacePermissionSettings | null>(null);
  const [error, setError] = React.useState<string | null>(null);

  const reload = React.useCallback(async () => {
    if (!hasAdministrativeSettings) return;
    setError(null);
    try {
      setSettings(await permissionService.workspaceSettings(data.workspace.id));
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Workspace settings are unavailable");
    }
  }, [data.workspace.id, hasAdministrativeSettings]);

  React.useEffect(() => {
    void reload();
  }, [reload]);

  return (
    <Modal backdropClassName="settings-backdrop" className="settings-modal" aria-labelledby="settings-title" onClose={onClose}>
      <aside className="settings-nav">
        <strong id="settings-title">Settings</strong>

        <span className="settings-nav-group">Account</span>
        <button type="button" data-active={page === "appearance"} onClick={() => setPage("appearance")}>
          <AppIcon icon={appIcons.colorSwatch} size={15} /> Appearance
        </button>
        <button type="button" data-active={page === "notifications"} onClick={() => setPage("notifications")}>
          <AppIcon icon={appIcons.bell} size={15} /> Notifications
        </button>
        <button type="button" data-active={page === "sessions"} onClick={() => setPage("sessions")}>
          <AppIcon icon={appIcons.key} size={15} /> Security &amp; sessions
        </button>

        <span className="settings-nav-group">Workspace</span>
        {canManageWorkspace && (
          <button type="button" data-active={page === "workspace"} onClick={() => setPage("workspace")}>
            <AppIcon icon={appIcons.settings} size={15} /> General
          </button>
        )}
        <button type="button" data-active={page === "storage"} onClick={() => setPage("storage")}>
          <AppIcon icon={appIcons.database} size={15} /> Storage
        </button>
        {canManageWorkspace && (
          <button type="button" data-active={page === "colors"} onClick={() => setPage("colors")}>
            <AppIcon icon={appIcons.colorSwatch} size={15} /> Colors
          </button>
        )}
        <button type="button" data-active={page === "emoji"} onClick={() => setPage("emoji")}>
          <AppIcon icon={appIcons.emojiHappy} size={15} /> Emoji
        </button>

        {hasPeopleAccess && (
          <>
            <span className="settings-nav-group">People &amp; access</span>
            {canManageMembers && (
              <button type="button" data-active={page === "members"} onClick={() => setPage("members")}>
                <AppIcon icon={appIcons.user} size={15} /> Members
              </button>
            )}
            {canManageGroups && (
              <button type="button" data-active={page === "groups"} onClick={() => setPage("groups")}>
                <AppIcon icon={appIcons.users} size={15} /> Groups
              </button>
            )}
            {canManageAnySpace && (
              <button type="button" data-active={page === "spaces"} onClick={() => setPage("spaces")}>
                <AppIcon icon={appIcons.folder} size={15} /> Spaces
              </button>
            )}
            {canManageRoles && (
              <button type="button" data-active={page === "roles"} onClick={() => setPage("roles")}>
                <AppIcon icon={appIcons.shieldCheck} size={15} /> Roles
              </button>
            )}
          </>
        )}

        {canManageWorkspace && (
          <>
            <span className="settings-nav-group">Security</span>
            <button type="button" data-active={page === "authentication"} onClick={() => setPage("authentication")}>
              <AppIcon icon={appIcons.lock} size={15} /> Authentication
            </button>
          </>
        )}
      </aside>

      <div className="settings-content">
        <button className="settings-close" type="button" aria-label="Close settings" onClick={onClose}>
          <AppIcon icon={appIcons.close} size={18} />
        </button>
        {page === "appearance" && <AppearanceSettings workspaceId={data.workspace.id} />}
        {page === "notifications" && <NotificationsSettings workspaceId={data.workspace.id} />}
        {page === "sessions" && <SecuritySessionsSettings workspaceId={data.workspace.id} />}
        {page === "workspace" && <GeneralSettings workspaceId={data.workspace.id} name={data.workspace.name} />}
        {page === "storage" && (
          <StorageSettings workspaceId={data.workspace.id} onNavigate={onNavigate} onOpenTrash={onOpenTrash} />
        )}
        {page === "colors" && <ColorSettings workspaceId={data.workspace.id} />}
        {page === "emoji" && (
          <EmojiSettings actorId={data.actor.id} canManageWorkspace={canManageWorkspace} workspaceId={data.workspace.id} />
        )}
        {page === "members" && (
          <MembersSettings
            workspaceId={data.workspace.id}
            currentUserId={data.actor.id}
            settings={settings}
            error={error}
            reload={reload}
            onNavigate={onNavigate}
          />
        )}
        {page === "groups" && (
          <GroupsSettings workspaceId={data.workspace.id} settings={settings} error={error} reload={reload} />
        )}
        {page === "spaces" && (
          <SpacesSettings
            workspaceId={data.workspace.id}
            settings={settings}
            error={error}
            reload={reload}
            initialSpaceId={initialSpaceId}
          />
        )}
        {page === "roles" && (
          <RolesSettings workspaceId={data.workspace.id} settings={settings} error={error} reload={reload} />
        )}
        {page === "authentication" && (
          <AuthenticationSettings workspaceId={data.workspace.id} groups={settings?.groups ?? []} />
        )}
      </div>
    </Modal>
  );
}
