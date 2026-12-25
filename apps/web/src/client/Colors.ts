import { Context, Effect, Layer } from "effect";
import { Api } from "./Api";
import type { ClientError } from "./errors";
import { WorkspaceColors } from "./schema";

export type WorkspaceColorChange = { name?: string; color?: string; archived?: boolean };

/** The workspace's own colors (`Backend.Workspaces.Palette`); each change returns all of them. */
export class Colors extends Context.Service<Colors, {
  list(): Effect.Effect<WorkspaceColors, ClientError>;
  add(name: string, color: string): Effect.Effect<WorkspaceColors, ClientError>;
  update(id: string, change: WorkspaceColorChange): Effect.Effect<WorkspaceColors, ClientError>;
  reorder(ids: string[]): Effect.Effect<WorkspaceColors, ClientError>;
}>()("web/client/Colors") {
  static readonly layer = Layer.effect(
    Colors,
    Effect.gen(function* () {
      const api = yield* Api;
      return Colors.of({
        list: () => api.json("GET", "/api/colors", WorkspaceColors, { failure: "Failed to load the workspace's colors" }),
        add: (name, color) =>
          api.json("POST", "/api/colors", WorkspaceColors, { body: { name, color }, failure: "Failed to add the color" }),
        update: (id, change) =>
          api.json("PATCH", `/api/colors/${encodeURIComponent(id)}`, WorkspaceColors, {
            body: change,
            failure: "Failed to save the color",
          }),
        reorder: (ids) =>
          api.json("PUT", "/api/colors/order", WorkspaceColors, { body: { ids }, failure: "Failed to move the color" }),
      });
    }),
  );
}
