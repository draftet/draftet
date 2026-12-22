import { Context, Effect, Layer, Schema } from "effect";
import { Api } from "./Api";
import type { ClientError } from "./errors";
import {
  TrashListResponse,
  TrashRestoreResponse,
  TrashSettings,
} from "./schema";

export type TrashListOptions = {
  q?: string;
  kind?: "all" | "pages" | "rows";
  limit?: number;
};

const id = encodeURIComponent;

/** Workspace trash listing, restore, permanent delete, and retention policy (`Backend.Trash`). */
export class Trash extends Context.Service<Trash, {
  list(workspaceId: string, options?: TrashListOptions): Effect.Effect<TrashListResponse, ClientError>;
  settings(workspaceId: string): Effect.Effect<TrashSettings, ClientError>;
  updateSettings(workspaceId: string, retentionDays: number | null): Effect.Effect<TrashSettings, ClientError>;
  restore(workspaceId: string, kind: "block" | "row", itemId: string): Effect.Effect<TrashRestoreResponse, ClientError>;
  permanentlyDelete(workspaceId: string, kind: "block" | "row", itemId: string): Effect.Effect<void, ClientError>;
}>()("web/client/Trash") {
  static readonly layer = Layer.effect(
    Trash,
    Effect.gen(function* () {
      const api = yield* Api;
      const base = (workspaceId: string) => `/api/workspaces/${id(workspaceId)}/trash`;
      const settingsPath = (workspaceId: string) => `/api/workspaces/${id(workspaceId)}/trash-settings`;

      return Trash.of({
        list: (workspaceId, options) =>
          api.json("GET", base(workspaceId), TrashListResponse, {
            query: {
              q: options?.q?.trim() || undefined,
              kind: options?.kind,
              limit: options?.limit !== undefined ? String(options.limit) : undefined,
            },
            failure: "Failed to load trash",
          }),
        settings: (workspaceId) =>
          api.json("GET", settingsPath(workspaceId), TrashSettings, {
            failure: "Failed to load trash retention setting",
          }),
        updateSettings: (workspaceId, retentionDays) =>
          api.json("PATCH", settingsPath(workspaceId), TrashSettings, {
            body: { retentionDays },
            failure: "Failed to save trash retention setting",
          }),
        restore: (workspaceId, kind, itemId) =>
          api.json("POST", `${base(workspaceId)}/${id(kind)}/${id(itemId)}/restore`, TrashRestoreResponse, {
            failure: "Failed to restore item",
          }),
        permanentlyDelete: (workspaceId, kind, itemId) =>
          api
            .json("DELETE", `${base(workspaceId)}/${id(kind)}/${id(itemId)}`, Schema.Struct({ status: Schema.String }), {
              failure: "Failed to permanently delete item",
            })
            .pipe(Effect.asVoid),
      });
    }),
  );
}
