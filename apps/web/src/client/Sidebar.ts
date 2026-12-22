import { SidebarResponse } from "db-js";
import { Context, Effect, Layer } from "effect";
import { Access } from "./Access";
import { AppState } from "./AppState";
import { errorMessage, isConnectionError, type LocalDbError } from "./errors";
import { Api } from "./Api";
import { LocalDb } from "./LocalDb";
import { ServerWork } from "./ServerWork";
import { ShownPages } from "./ShownPages";

export class Sidebar extends Context.Service<Sidebar, {
  /**
   * The sidebar's sections from the server, stored here; offline, as stored. Runs in turn with
   * outbox flushes and page syncs (`ServerWork`): its page rows are server state too.
   */
  sync(workspaceId: string, actorId: string): Effect.Effect<SidebarResponse, LocalDbError>;
}>()("web/client/Sidebar") {
  static readonly layer = Layer.effect(
    Sidebar,
    Effect.gen(function* () {
      const { app } = yield* AppState;
      const access = yield* Access;
      const api = yield* Api;
      const localDb = yield* LocalDb;
      const serverWork = yield* ServerWork;
      const shownPages = yield* ShownPages;

      return Sidebar.of({
        sync: (workspaceId, actorId) =>
          Effect.gen(function* () {
            const generation = yield* access.generation;
            return yield* serverWork.server(
              Effect.gen(function* () {
                const sidebar = yield* api.json("GET", "/api/sidebar", SidebarResponse, { query: { workspaceId }, failure: "Failed to sync sidebar" });
                yield* access.applyResponse(sidebar, workspaceId, actorId, generation);
                yield* localDb.saveSidebar(sidebar);
                yield* shownPages.patch(sidebar.sections.flatMap((section) => section.items.map((item) => item.pageBlockId)));
                return sidebar;
              }),
            );
          }).pipe(
            Effect.catch((err) => {
              app.getState().setSyncStatus("offline", isConnectionError(err) ? null : `Offline cache loaded: ${errorMessage(err)}`);
              return localDb.loadSidebar(workspaceId, actorId);
            }),
          ),
      });
    }),
  );
}
