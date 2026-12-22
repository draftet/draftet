import { Context, Effect, Layer, Schema } from "effect";
import { Access } from "./Access";
import { Api } from "./Api";
import type { ClientError } from "./errors";
import {
  AccessExplanation,
  ResourceAccess,
  ResourceActions,
  ResourceShare,
  ViewSettings,
  WorkspacePermissionSettings,
  type PermissionMember,
} from "./schema";

type Write = Effect.Effect<void, ClientError>;

/** Spaces, roles, groups, members and who can see what (`Backend.Permissions`); each change reloads the user's capabilities. */
export class Permissions extends Context.Service<Permissions, {
  viewSettings(workspaceId: string, viewId: string): Effect.Effect<ViewSettings, ClientError>;
  workspaceSettings(workspaceId: string): Effect.Effect<WorkspacePermissionSettings, ClientError>;
  createSpace(workspaceId: string, attrs: { name: string }): Write;
  updateSpace(workspaceId: string, spaceId: string, attrs: { name: string }): Write;
  deleteSpace(workspaceId: string, spaceId: string): Write;
  createRole(workspaceId: string, attrs: { name: string; description: string; capabilities: string[] }): Write;
  updateRole(workspaceId: string, roleId: string, attrs: { name: string; description: string; capabilities: string[] }): Write;
  deleteRole(workspaceId: string, roleId: string): Write;
  createGroup(workspaceId: string, attrs: { name: string; description: string }): Write;
  updateGroup(workspaceId: string, groupId: string, attrs: { name: string; description: string }): Write;
  deleteGroup(workspaceId: string, groupId: string): Write;
  addGroupMember(workspaceId: string, groupId: string, userId: string): Write;
  removeGroupMember(workspaceId: string, groupId: string, userId: string): Write;
  /** With a `password` (active members only) the user can sign in with it right away. */
  addMember(
    workspaceId: string,
    attrs: { name?: string; email: string; password?: string; accountType: "member" | "guest"; status?: "active" | "invited" },
  ): Write;
  /** Replaces the member's password; they are signed out everywhere unless it is your own. */
  setMemberPassword(workspaceId: string, membershipId: string, password: string): Write;
  updateMember(workspaceId: string, membershipId: string, attrs: { accountType?: "owner" | "member" | "guest"; status?: PermissionMember["status"] }): Write;
  deleteMember(workspaceId: string, membershipId: string): Write;
  resourceActions(workspaceId: string, resourceId: string): Effect.Effect<ResourceActions, ClientError>;
  resourceShare(workspaceId: string, resourceId: string): Effect.Effect<ResourceShare, ClientError>;
  resourceAccess(workspaceId: string, resourceId: string): Effect.Effect<ResourceAccess, ClientError>;
  explain(workspaceId: string, resourceId: string, userId: string): Effect.Effect<AccessExplanation, ClientError>;
  addBinding(workspaceId: string, attrs: Record<string, unknown>): Write;
  deleteBinding(workspaceId: string, bindingId: string): Write;
  updateBinding(workspaceId: string, bindingId: string, attrs: { roleId?: string; appliesToChildren?: boolean }): Write;
  updateResource(workspaceId: string, resourceId: string, attrs: { spaceId?: string; permissionMode?: "inherit" | "restricted" }): Write;
}>()("web/client/Permissions") {
  static readonly layer = Layer.effect(
    Permissions,
    Effect.gen(function* () {
      const access = yield* Access;
      const api = yield* Api;

      const base = (workspaceId: string) => `/api/permissions/${encodeURIComponent(workspaceId)}`;
      const id = encodeURIComponent;

      const read = <S extends Schema.Decoder<unknown>>(workspaceId: string, path: string, schema: S, failure: string, query?: Record<string, string>) =>
        api.json("GET", `${base(workspaceId)}${path}`, schema, { query, failure });

      const mutate = (workspaceId: string, path: string, method: "POST" | "PUT" | "PATCH" | "DELETE", body: unknown, failure: string) =>
        api.send(method, `${base(workspaceId)}${path}`, { body, failure }).pipe(Effect.andThen(access.refresh(workspaceId)));

      return Permissions.of({
        viewSettings: (workspaceId, viewId) =>
          read(workspaceId, `/views/${id(viewId)}`, ViewSettings, "Failed to load view settings"),
        workspaceSettings: (workspaceId) => read(workspaceId, "/settings", WorkspacePermissionSettings, "Failed to load workspace settings"),
        createSpace: (workspaceId, attrs) => mutate(workspaceId, "/spaces", "POST", attrs, "Failed to create space"),
        updateSpace: (workspaceId, spaceId, attrs) => mutate(workspaceId, `/spaces/${id(spaceId)}`, "PATCH", attrs, "Failed to update space"),
        deleteSpace: (workspaceId, spaceId) => mutate(workspaceId, `/spaces/${id(spaceId)}`, "DELETE", undefined, "Failed to delete space"),
        createRole: (workspaceId, attrs) => mutate(workspaceId, "/roles", "POST", attrs, "Failed to create role"),
        updateRole: (workspaceId, roleId, attrs) => mutate(workspaceId, `/roles/${id(roleId)}`, "PATCH", attrs, "Failed to update role"),
        deleteRole: (workspaceId, roleId) => mutate(workspaceId, `/roles/${id(roleId)}`, "DELETE", undefined, "Failed to delete role"),
        createGroup: (workspaceId, attrs) => mutate(workspaceId, "/groups", "POST", attrs, "Failed to create group"),
        updateGroup: (workspaceId, groupId, attrs) => mutate(workspaceId, `/groups/${id(groupId)}`, "PATCH", attrs, "Failed to update group"),
        deleteGroup: (workspaceId, groupId) => mutate(workspaceId, `/groups/${id(groupId)}`, "DELETE", undefined, "Failed to delete group"),
        addGroupMember: (workspaceId, groupId, userId) =>
          mutate(workspaceId, `/groups/${id(groupId)}/members`, "POST", { userId }, "Failed to add group member"),
        removeGroupMember: (workspaceId, groupId, userId) =>
          mutate(workspaceId, `/groups/${id(groupId)}/members/${id(userId)}`, "DELETE", undefined, "Failed to remove group member"),
        addMember: (workspaceId, attrs) => mutate(workspaceId, "/members", "POST", attrs, "Failed to add user"),
        setMemberPassword: (workspaceId, membershipId, password) =>
          mutate(workspaceId, `/members/${id(membershipId)}/password`, "POST", { password }, "Failed to set password"),
        updateMember: (workspaceId, membershipId, attrs) => mutate(workspaceId, `/members/${id(membershipId)}`, "PATCH", attrs, "Failed to update user"),
        deleteMember: (workspaceId, membershipId) => mutate(workspaceId, `/members/${id(membershipId)}`, "DELETE", undefined, "Failed to remove user"),
        resourceActions: (workspaceId, resourceId) =>
          read(workspaceId, `/resources/${id(resourceId)}/actions`, ResourceActions, "Failed to load resource actions"),
        resourceShare: (workspaceId, resourceId) =>
          read(workspaceId, `/resources/${id(resourceId)}/share`, ResourceShare, "Failed to load sharing settings"),
        resourceAccess: (workspaceId, resourceId) =>
          read(workspaceId, `/resources/${id(resourceId)}/access`, ResourceAccess, "Failed to load sharing settings"),
        explain: (workspaceId, resourceId, userId) =>
          read(workspaceId, `/resources/${id(resourceId)}/explain`, AccessExplanation, "Failed to explain access", { userId }),
        addBinding: (workspaceId, attrs) => mutate(workspaceId, "/bindings", "POST", attrs, "Failed to share resource"),
        deleteBinding: (workspaceId, bindingId) => mutate(workspaceId, `/bindings/${id(bindingId)}`, "DELETE", undefined, "Failed to remove access"),
        updateBinding: (workspaceId, bindingId, attrs) =>
          mutate(workspaceId, `/bindings/${id(bindingId)}`, "PATCH", attrs, "Failed to update page access"),
        updateResource: (workspaceId, resourceId, attrs) =>
          mutate(workspaceId, `/resources/${id(resourceId)}`, "PATCH", attrs, "Failed to update resource permissions"),
      });
    }),
  );
}
