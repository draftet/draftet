import { Context, Effect, Layer } from "effect";
import type { LocalDbError } from "./errors";
import { LocalDb } from "./LocalDb";
import { Realtime } from "./Realtime";
import { TableSync } from "./TableSync";

/** The pages and tables this device keeps besides the structure, as the workspace channel hears. */
export class KeptPages extends Context.Service<KeptPages, {
  /**
   * Tells the workspace channel which pages this device keeps besides the structure, and the
   * tables on them, for their changes (`tables.changed`); their copies load in the background.
   */
  send(workspaceId: string): Effect.Effect<void, LocalDbError>;
}>()("web/client/KeptPages") {
  static readonly layer = Layer.effect(
    KeptPages,
    Effect.gen(function* () {
      const localDb = yield* LocalDb;
      const realtime = yield* Realtime;
      const tableSync = yield* TableSync;

      return KeptPages.of({
        send: (workspaceId) =>
          Effect.gen(function* () {
            const pageIds = yield* localDb.keptPageIds(workspaceId);
            const tableIds = yield* localDb.keptTableIds(workspaceId);
            yield* realtime.keepPages([...pageIds, ...tableIds]);
            yield* tableSync.syncKept(workspaceId).pipe(Effect.ignore, Effect.forkDetach);
          }),
      });
    }),
  );
}
