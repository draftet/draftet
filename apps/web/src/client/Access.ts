import type { AccessSnapshot } from "db-js";
import { Context, Effect, Layer } from "effect";
import { hasCapability, type AccessScopeType, type Capability } from "../authorization";
import { Api } from "./Api";
import { AppState } from "./AppState";
import { Refused, type ClientError } from "./errors";
import { LocalDb } from "./LocalDb";
import { EffectiveAccess } from "./schema";

export type AccessRequirement = { scopeType: AccessScopeType; scopeId: string; capability: Capability };

/**
 * The user's capabilities as this device knows them (the access store in `appStore.ts`): from
 * the answers that bring them, the structure, and asking the server again.
 */
export class Access extends Context.Service<Access, {
  /** The access snapshot in an answer, if it has one; read for `generation` (dropped if the store moved on). */
  applyResponse(response: { access?: AccessSnapshot }, workspaceId: string, actorId: string, generation: number): Effect.Effect<void>;
  /** Structure pages' capabilities, as the structure has them. */
  applyStructure(workspaceId: string, actorId: string, resources: Record<string, string>, generation: number): Effect.Effect<void>;
  /** Fails with `Refused` unless the user has each capability. */
  require(requirements: AccessRequirement[]): Effect.Effect<void, Refused>;
  /** Pages', tables' and views' capabilities the page sync keeps on the device, for those this tab hasn't read yet. */
  load(workspaceId: string, ids: string[]): Effect.Effect<void>;
  /** Asks the server for the capabilities known here again, after permissions changed. */
  refresh(workspaceId: string): Effect.Effect<void, ClientError>;
  /** The access store's generation: answers read before it moved on are dropped. */
  readonly generation: Effect.Effect<number>;
}>()("web/client/Access") {
  static readonly layer = Layer.effect(
    Access,
    Effect.gen(function* () {
      const { app } = yield* AppState;
      const api = yield* Api;
      const localDb = yield* LocalDb;

      const applyStructure = (workspaceId: string, actorId: string, resources: Record<string, string>, generation: number) =>
        Effect.sync(() => {
          const current = app.getState().authorization.access;
          // Unchanged ones would only make everything that reads access render again.
          const changed = Object.fromEntries(Object.entries(resources).filter(([id, mask]) => current.resources[id] !== mask));
          if (Object.keys(changed).length === 0) return;
          const { workspace } = current;
          app.getState().applyAccess(workspaceId, actorId, { capabilitySchema: 1, workspace, spaces: {}, resources: changed }, generation);
        });

      const load = (workspaceId: string, ids: string[]) =>
        Effect.gen(function* () {
          const { auth, authorization } = app.getState();
          const missing = ids.filter((id) => authorization.access.resources[id] === undefined);
          if (missing.length === 0 || !auth.actorId || auth.workspaceId !== workspaceId) return;
          const generation = authorization.generation;
          const kept = yield* localDb.structureAccess(workspaceId, missing).pipe(Effect.orElseSucceed(() => ({})));
          yield* applyStructure(workspaceId, auth.actorId, kept, generation);
        });

      const refresh = (workspaceId: string) =>
        Effect.gen(function* () {
          const before = app.getState();
          const actorId = before.auth.actorId;
          if (!actorId || before.auth.workspaceId !== workspaceId) return;

          // Structure pages' capabilities come with the structure (`Backend.PageSync`): the
          // catch-up brings those that changed.
          const structure = yield* localDb.structureAccess(workspaceId);
          const scopes = [
            ...Object.keys(before.authorization.access.spaces).map((id) => ({ type: "space", id })),
            ...Object.keys(before.authorization.access.resources).filter((id) => !(id in structure)).map((id) => ({ type: "resource", id })),
          ];

          before.invalidateAuthorization(workspaceId);
          const generation = app.getState().authorization.generation;
          yield* applyStructure(workspaceId, actorId, structure, generation);

          const batches = scopes.length === 0
            ? [[]]
            : Array.from({ length: Math.ceil(scopes.length / 500) }, (_, index) => scopes.slice(index * 500, (index + 1) * 500));

          yield* Effect.forEach(
            batches,
            (batch) =>
              api.json("POST", `/api/authorization/${encodeURIComponent(workspaceId)}/effective`, EffectiveAccess, {
                body: { scopes: batch },
                failure: "Failed to load permissions",
              }).pipe(
                Effect.tap((body) => Effect.sync(() => app.getState().applyAccess(workspaceId, actorId, body.access, generation))),
                Effect.ignore,
              ),
            { concurrency: "unbounded", discard: true },
          );
        });

      return Access.of({
        applyResponse: (response, workspaceId, actorId, generation) =>
          Effect.sync(() => {
            if (response.access) app.getState().applyAccess(workspaceId, actorId, response.access, generation);
          }),
        applyStructure,
        load,
        require: (requirements) =>
          Effect.gen(function* () {
            const maskOf = (requirement: AccessRequirement) => {
              const { access } = app.getState().authorization;
              return requirement.scopeType === "workspace"
                ? access.workspace
                : requirement.scopeType === "space"
                  ? access.spaces[requirement.scopeId]
                  : access.resources[requirement.scopeId];
            };

            const missing = () => requirements.filter((requirement) => requirement.scopeType !== "workspace" && maskOf(requirement) === undefined);
            const { auth } = app.getState();
            // Structure pages and views this tab hasn't read yet: the page sync keeps them on the
            // device, offline too.
            const resources = missing().filter((requirement) => requirement.scopeType === "resource").map((requirement) => requirement.scopeId);
            if (resources.length > 0 && auth.workspaceId) yield* load(auth.workspaceId, resources);

            // What the device doesn't keep (Spaces, table rows) is asked for: not known isn't refused.
            const unknown = missing();
            if (unknown.length > 0 && auth.workspaceId && auth.actorId) {
              const { workspaceId, actorId } = auth;
              const generation = app.getState().authorization.generation;
              yield* api.json("POST", `/api/authorization/${encodeURIComponent(workspaceId)}/effective`, EffectiveAccess, {
                body: { scopes: unknown.map((requirement) => ({ type: requirement.scopeType, id: requirement.scopeId })) },
                failure: "Failed to load permissions",
              }).pipe(
                Effect.tap((body) => Effect.sync(() => app.getState().applyAccess(workspaceId, actorId, body.access, generation))),
                Effect.ignore,
              );
            }

            for (const requirement of requirements) {
              const mask = maskOf(requirement);
              if (!hasCapability(mask, requirement.capability)) {
                return yield* new Refused({ message: refusalMessage(requirement) });
              }
            }
          }),
        refresh,
        generation: Effect.sync(() => app.getState().authorization.generation),
      });
    }),
  );
}

function refusalMessage(requirement: AccessRequirement): string {
  switch (requirement.capability) {
    case "view":
      return requirement.scopeType === "workspace"
        ? "You don't have access to this workspace."
        : requirement.scopeType === "space"
          ? "You don't have access to this space."
          : "You don't have permission to view this item.";
    case "edit_content":
      return "You have view-only access and can't edit this item.";
    case "delete_content":
      return "You don't have permission to delete this item.";
    case "create_child":
      return "You don't have permission to add sub-pages here.";
    case "create_resource":
      return "You don't have permission to create items in this space.";
    case "post":
      return "You don't have permission to post messages here.";
    case "delete_own_message":
      return "You don't have permission to delete this message.";
    case "manage_messages":
      return "You don't have permission to moderate messages in this channel.";
    case "share_resource":
      return "You don't have permission to share this item.";
    case "manage_resource":
      return "You don't have permission to change settings for this item.";
    case "manage_resource_permissions":
      return "You don't have permission to manage access rules on this item.";
    case "manage_space":
    case "manage_space_roles":
    case "manage_space_members":
      return "You don't have permission to manage this space.";
    case "manage_apps":
      return "Only workspace admins with app permissions can manage apps.";
    case "manage_roles":
      return "You don't have permission to manage workspace roles.";
    case "manage_groups":
      return "You don't have permission to manage workspace groups.";
    case "invite_members":
      return "You don't have permission to add or invite members.";
    case "manage_workspace":
      return "Only workspace administrators can perform this action.";
    case "recover_content":
      return "You don't have permission to restore this item from trash.";
    default:
      return "You don't have permission for this action.";
  }
}
