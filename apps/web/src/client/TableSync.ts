import { Context, Deferred, Effect, Layer, Semaphore } from "effect";
import { serverUrl } from "./server";
import { AppState } from "./AppState";
import { isConnectionError, ServerError, type LocalDbError } from "./errors";
import { LocalDb } from "./LocalDb";
import { Session } from "./Session";

/**
 * Keeps a copy of the tables on pages this device keeps (`Backend.TableSync`): a table loads in
 * parts, continuing where it stopped, then catches up from its cursor whenever it changed. One
 * table at a time, in the background.
 */
export class TableSync extends Context.Service<TableSync, {
  /** Brings the kept tables up to date and drops the copies of those no longer kept. */
  syncKept(workspaceId: string): Effect.Effect<void, LocalDbError>;
  /** Brings the table's copy up to date, after the syncs already waiting; failures are only logged. */
  sync(workspaceId: string, tableId: string): Effect.Effect<void>;
  /** The table's copy doesn't fit on this device: views ask the server, until the app starts again. */
  notKept(tableId: string): Effect.Effect<void, LocalDbError>;
}>()("web/client/TableSync") {
  static readonly layer = Layer.effect(
    TableSync,
    Effect.gen(function* () {
      const { app } = yield* AppState;
      const localDb = yield* LocalDb;
      const session = yield* Session;
      const queue = yield* Semaphore.make(1);
      // Tables whose copy didn't fit on this device (`syncNow`).
      const tablesNotKept = new Set<string>();
      // Tables the server no longer has: a device that kept one may not have heard it was
      // deleted, and would ask for it on every sync otherwise. Asked again when the app starts.
      const tablesGone = new Set<string>();
      const waiting = new Map<string, Deferred.Deferred<void>>();

      // The local store's worker loads and stores the parts (`syncTableStep`); the page's thread
      // only hears how it went.
      const syncNow = (workspaceId: string, tableId: string) =>
        Effect.gen(function* () {
          const tableUrl = `${serverUrl() || window.location.origin}/api/tables/${encodeURIComponent(tableId)}`;
          for (;;) {
            const token = app.getState().auth.token;
            const step = yield* localDb.syncTableStep(workspaceId, tableId, tableUrl, token);
            // Views on the copy show it (`TableViewBlock`).
            if (step.changed) window.dispatchEvent(new CustomEvent("local_table_changed", { detail: { tableId } }));
            if (step.again) continue;

            // Too large for this device's storage: views ask the server, until the app starts again.
            if (step.status === 507) {
              tablesNotKept.add(tableId);
              return;
            }
            // Not visible (anymore): no copy.
            if (step.status === 403 || step.status === 404) {
              if (step.status === 404) tablesGone.add(tableId);
              return yield* localDb.forgetTable(tableId);
            }
            if (step.status === 401 && token) yield* session.expire(token);
            // Unreachable: the next push or catch-up tries again.
            if (step.status === 0 || step.status === 401) return;
            if (step.status >= 300) {
              return yield* new ServerError({ status: step.status, message: "Failed to sync table", body: null });
            }
            return;
          }
        });

      const sync = (workspaceId: string, tableId: string): Effect.Effect<void> =>
        Effect.suspend(() => {
          if (tablesNotKept.has(tableId) || tablesGone.has(tableId)) return Effect.void;
          const already = waiting.get(tableId);
          if (already) return Deferred.await(already);

          const done = Deferred.makeUnsafe<void>();
          waiting.set(tableId, done);
          return queue
            .withPermit(Effect.suspend(() => {
              waiting.delete(tableId);
              return syncNow(workspaceId, tableId);
            }))
            .pipe(
              Effect.catch((err) => (isConnectionError(err) ? Effect.void : Effect.logWarning("Table sync failed", err))),
              Effect.onExit(() => Deferred.succeed(done, undefined)),
            );
        });

      return TableSync.of({
        syncKept: (workspaceId) =>
          Effect.gen(function* () {
            // Re-try previously 404'd tables on catch-up/reconnect in case a table was restored.
            tablesGone.clear();
            const kept = yield* localDb.keptTableIds(workspaceId);
            for (const tableId of yield* localDb.syncedTableIds(workspaceId)) {
              if (kept.includes(tableId)) continue;
              yield* localDb.forgetTable(tableId);
            }
            yield* Effect.forEach(kept, (tableId) => sync(workspaceId, tableId), { concurrency: "unbounded", discard: true });
          }),
        sync,
        notKept: (tableId) =>
          Effect.suspend(() => {
            tablesNotKept.add(tableId);
            return localDb.forgetTable(tableId);
          }),
      });
    }),
  );
}
