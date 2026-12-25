import type { CellDraft } from "db-js";
import { Context, Effect, Layer, Schema } from "effect";
import { useUnsentStore } from "../unsentStore";
import { Api } from "./Api";
import { AppState } from "./AppState";
import type { ClientError, LocalDbError } from "./errors";
import { LocalDb } from "./LocalDb";
import { CellConflict } from "./schema";

/** This tab, as the lock tells others that it's still open (`draft-tab:<id>`). */
const tabId = crypto.randomUUID();
const tabLock = (id: string) => `draft-tab:${id}`;

/**
 * What the person entered and the server doesn't have, for them to decide on (`unsentStore.ts`):
 * changes it refused, calls of apps' functions that failed, cells changed by someone else
 * meanwhile, and what was typed in a tab that closed before it was saved.
 */
export class Unsent extends Context.Service<Unsent, {
  /** Reads the list from the local database again. */
  readonly refresh: Effect.Effect<void>;
  /** Loads the user's cell conflicts from the server; offline, those loaded last stay. */
  readonly loadConflicts: Effect.Effect<void>;
  /** The cell's value stays, what was entered here goes. */
  dismissConflict(conflict: CellConflict): Effect.Effect<void, ClientError>;
  /** Sends a refused change again with the next flush; one that was only put off, with all others put off. */
  retry(clientTransactionId: string, putOff: boolean): Effect.Effect<void, LocalDbError>;
  discard(clientTransactionId: string): Effect.Effect<void, LocalDbError>;
  discardMerge(clientMergeId: string): Effect.Effect<void, LocalDbError>;
  discardCall(requestId: string): Effect.Effect<void, LocalDbError>;
  /** `left`: it couldn't be saved, so it's listed right away. */
  saveDraft(draft: Omit<CellDraft, "tabId" | "updatedAt">, options?: { left?: boolean }): Effect.Effect<void, LocalDbError>;
  /** `ofTab`: the tab it was typed in, this one if left out. */
  dropDraft(rowId: string, fieldId: string, ofTab?: string): Effect.Effect<void, LocalDbError>;
  /** How many changes of the user only this device has. */
  readonly count: Effect.Effect<number, LocalDbError>;
}>()("web/client/Unsent") {
  static readonly layer = Layer.effect(
    Unsent,
    Effect.gen(function* () {
      const { app } = yield* AppState;
      const api = yield* Api;
      const localDb = yield* LocalDb;
      const store = useUnsentStore;

      // Held until the tab closes, however it does.
      if (typeof navigator !== "undefined" && "locks" in navigator) {
        void navigator.locks.request(tabLock(tabId), () => new Promise(() => undefined)).catch(() => undefined);
      }

      const openTabs = Effect.tryPromise(async () => {
        if (!("locks" in navigator)) return null;
        const { held } = await navigator.locks.query();
        return new Set((held ?? []).map((lock) => lock.name));
      }).pipe(Effect.orElseSucceed(() => null));

      const refresh = Effect.gen(function* () {
        const { workspaceId, actorId } = app.getState().auth;
        if (!workspaceId || !actorId) return store.getState().set({ changes: null, conflicts: {} });
        const persistent = store.getState().persistent ?? (yield* localDb.isPersistent());
        const changes = yield* localDb.unsentChanges(workspaceId);
        const tabs = yield* openTabs;
        // Another account or workspace opened meanwhile.
        if (app.getState().auth.workspaceId !== workspaceId || app.getState().auth.actorId !== actorId) return;
        store.getState().set({
          persistent,
          changes: {
            ...changes,
            // Those of open tabs are still being typed.
            drafts: changes.drafts.filter((draft) => draft.tabId.startsWith("left:") || (tabs !== null && draft.tabId !== tabId && !tabs.has(tabLock(draft.tabId)))),
          },
        });
      }).pipe(Effect.catch((err) => Effect.logWarning("The unsaved changes couldn't be read", err)));

      const loadConflicts = Effect.gen(function* () {
        const { workspaceId, actorId } = app.getState().auth;
        if (!workspaceId || !actorId) return;
        const { conflicts } = yield* api.json(
          "GET",
          `/api/workspaces/${encodeURIComponent(workspaceId)}/cell-conflicts`,
          Schema.Struct({ conflicts: Schema.Array(CellConflict) }),
          { failure: "Failed to load conflicts" },
        );
        if (app.getState().auth.workspaceId !== workspaceId || app.getState().auth.actorId !== actorId) return;
        // One cell can have several, from the user's different devices; the newest is first.
        const byCell: Record<string, CellConflict[]> = {};
        for (const conflict of conflicts) (byCell[`${conflict.rowId}:${conflict.fieldId}`] ??= []).push(conflict);
        store.getState().set({ conflicts: byCell });
      }).pipe(Effect.ignore);

      return Unsent.of({
        refresh,
        loadConflicts,
        dismissConflict: (conflict) =>
          api.send("DELETE", `/api/cell-conflicts/${encodeURIComponent(conflict.id)}`, { failure: "Failed to resolve the conflict" }).pipe(
            Effect.andThen(loadConflicts),
          ),
        retry: (clientTransactionId, putOff) =>
          Effect.gen(function* () {
            const { workspaceId } = app.getState().auth;
            // Others may need what this one creates, or the other way round.
            if (putOff && workspaceId) yield* localDb.releaseKept(workspaceId);
            else yield* localDb.retryTransaction(clientTransactionId);
            yield* refresh;
          }),
        discard: (clientTransactionId) =>
          localDb.discardTransaction(clientTransactionId).pipe(
            Effect.tap((tableIds) =>
              Effect.sync(() => {
                for (const tableId of tableIds) window.dispatchEvent(new CustomEvent("local_table_changed", { detail: { tableId } }));
              }),
            ),
            Effect.andThen(refresh),
          ),
        discardMerge: (clientMergeId) => localDb.dropKeptMerge(clientMergeId).pipe(Effect.andThen(refresh)),
        discardCall: (requestId) => localDb.dropCall(requestId).pipe(Effect.andThen(refresh)),
        saveDraft: (draft, { left = false } = {}) =>
          localDb
            .saveDraft({ ...draft, tabId: left ? `left:${crypto.randomUUID()}` : tabId, updatedAt: new Date().toISOString() })
            .pipe(Effect.andThen(left ? refresh : Effect.void)),
        dropDraft: (rowId, fieldId, ofTab) =>
          localDb.dropDraft(rowId, fieldId, ofTab ?? tabId).pipe(Effect.andThen(ofTab ? refresh : Effect.void)),
        count: localDb.unsentCount(),
      });
    }),
  );
}
