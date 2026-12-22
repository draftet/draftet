import type { LocalSnapshot } from "db-js";
import { Context, Effect, Layer } from "effect";
import { patchPage } from "../pagePatch.mjs";
import { AppState } from "./AppState";
import type { LocalDbError } from "./errors";
import { LocalDb } from "./LocalDb";

/**
 * The pages shown lately, as loaded: each write to the store's blocks patches in the blocks it
 * touched (`patch`), or drops them all when it can't say which (`forget`). Showing a page again
 * then needs no load, and an edit loads only what it changed.
 */
export class ShownPages extends Context.Service<ShownPages, {
  /** The page as shown last, else loaded from the store. */
  get(pageId: string): Effect.Effect<LocalSnapshot | null, LocalDbError>;
  /** Loads the page from the store and remembers it. */
  load(pageId: string): Effect.Effect<LocalSnapshot | null, LocalDbError>;
  /**
   * `serverRows`: the write stored rows from the server, over which the transactions not sent
   * yet are applied again, touching blocks of their own.
   */
  patch(ids: string[], options?: { serverRows?: boolean }): Effect.Effect<void, LocalDbError>;
  readonly forget: Effect.Effect<void>;
}>()("web/client/ShownPages") {
  static readonly layer = Layer.effect(
    ShownPages,
    Effect.gen(function* () {
      const { app } = yield* AppState;
      const localDb = yield* LocalDb;
      const shown = new Map<string, LocalSnapshot>();

      const remember = (snapshot: LocalSnapshot) => {
        shown.delete(snapshot.root.id);
        shown.set(snapshot.root.id, snapshot);
        if (shown.size > 5) shown.delete(shown.keys().next().value!);
      };

      const load = (pageId: string) =>
        localDb.loadPage(pageId).pipe(
          Effect.tap((snapshot) => Effect.sync(() => {
            if (snapshot?.root.id === pageId) remember(snapshot);
          })),
        );

      const forget = Effect.sync(() => shown.clear());

      return ShownPages.of({
        get: (pageId) => Effect.suspend(() => {
          const snapshot = shown.get(pageId);
          return snapshot ? Effect.succeed(snapshot) : load(pageId);
        }),
        load,
        patch: (ids, { serverRows = true } = {}) =>
          Effect.gen(function* () {
            if (ids.length === 0) return;
            if (serverRows && app.getState().sync.pendingOutboxCount > 0) return yield* forget;
            for (const [pageId, snapshot] of [...shown]) {
              const patched = patchPage(snapshot, yield* localDb.pageChanges(pageId, ids));
              if (shown.get(pageId) === snapshot) shown.set(pageId, patched);
            }
          }),
        forget,
      });
    }),
  );
}
