import {
  LocalSnapshot,
  offlineMerges,
  pageIdOf,
  shouldFlushOutboxTransaction,
  splitPageOperations,
  writesContent,
  type BlockContent,
  type ChangeLabels,
  type PageSyncResponse,
  type StoredBlock,
} from "db-js";
import { Context, Effect, Layer, PubSub, Schema, Stream } from "effect";
import { blockPointer, nowMs, type Operation } from "protocol-js";
import {
  applyTextUpdate,
  endLiveChange,
  hasUnsentLiveChanges,
  importIntoLiveText,
  liveText,
  mergeIntoLiveText,
  mergeServerText,
  openLiveText,
  openLiveTextIds,
  replaceLiveText,
  takeLiveEdit,
  textCrdt,
  type LiveText,
  type TextResult,
} from "../blockText";
import { cellKey, ownEdits } from "../ownEdits";
import { recordUndo } from "../pageUndo";
import { Access, type AccessRequirement } from "./Access";
import { Api } from "./Api";
import { AppCalls } from "./AppCalls";
import { onOneTab } from "./oneTab";
import { AppState } from "./AppState";
import { Auth } from "./Auth";
import {
  errorMessage,
  isConnectionError,
  isStaleRouteError,
  missingTextDependencies,
  rejectedByServer,
  ServerError,
  TextError,
  type ClientError,
  type LocalDbError,
} from "./errors";
import { KeptPages } from "./KeptPages";
import { LocalDb } from "./LocalDb";
import { Realtime } from "./Realtime";
import { OfflineMergeResult, PageLoadResponse, type RemoteTextUpdate } from "./schema";
import { ServerWork } from "./ServerWork";
import { ShownPages } from "./ShownPages";
import { Sidebar } from "./Sidebar";
import { TableSync } from "./TableSync";
import { Stuck } from "./stuck";
import { Unsent } from "./Unsent";

export type TransactionOptions = {
  flush?: boolean;
  required?: AccessRequirement[];
  textResults?: TextResult[];
  /** What the operations' ids are called, to name the change if it can't be saved. */
  labels?: ChangeLabels;
};

export type LocalTransactionResult = {
  clientTransactionId: string;
  snapshot: LocalSnapshot | null;
};

/** The blocks a local edit changed. */
export type LocalChange = { workspaceId: string; blockIds: string[] };

/**
 * Keeps pages on this device in step with the server: local transactions go into the outbox and
 * are sent in order, pages load from the server when opened or changed, and edits made offline
 * are merged into their pages once the server is reachable again.
 */
export class Sync extends Context.Service<Sync, {
  /** Signs in to the server with the active session and opens the page in the URL, else the workspace's root; offline, the page last shown. */
  openInitialPage(workspaceId?: string): Effect.Effect<LocalSnapshot | null, ClientError>;
  /** Opens a page: as this device has it, brought up to date when the server is reachable. */
  openPage(pageId: string): Effect.Effect<LocalSnapshot | null, ClientError>;
  /** Opens a page beside the one shown (a peek); `null` when it isn't available. */
  openPageInBackground(pageId: string): Effect.Effect<LocalSnapshot | null, ClientError>;
  /**
   * Applies a remote change to a page: pushed text updates directly, anything else (or text that
   * can't be applied locally) by syncing the page.
   */
  applyRemoteChange(pageId: string, change: { textUpdates?: RemoteTextUpdate[] | null; textOnly?: boolean }): Effect.Effect<void, ClientError>;
  /**
   * Loads the page's content from the server; with `onlyIfChanged`, only when the stored content
   * is older than the page's version (`Backend.PageSync`). Runs in turn with outbox flushes, so a
   * response never predates changes already sent.
   */
  syncPage(pageId: string, options?: { onlyIfChanged?: boolean }): Effect.Effect<void, ClientError>;
  /**
   * Applies a transaction to the local store and queues it for the server. Transactions run one
   * at a time (`ServerWork.local`).
   */
  submitLocalTransaction(
    workspaceId: string,
    actorId: string,
    pageId: string,
    operations: Operation[],
    options?: TransactionOptions,
  ): Effect.Effect<LocalTransactionResult, ClientError>;
  recordPageOpened(workspaceId: string, actorId: string, pageId: string): Effect.Effect<void, LocalDbError>;
  flushOutbox(workspaceId: string, actorId: string): Effect.Effect<void, ClientError>;
  /** The connection to the server was lost: page edits are held from now on. */
  goOffline(workspaceId: string, actorId: string): Effect.Effect<void, LocalDbError>;
  /** The server can be reached again: merges what was edited offline, then sends the rest. */
  goOnline(workspaceId: string, actorId: string): Effect.Effect<void>;
  /**
   * The block's live text document for its open editor. A block that has text but no stored state
   * (never synced here) gets it from a full page sync first: editing an empty document instead
   * would add the text a second time.
   */
  openLiveText(block: StoredBlock, pageId: string): Effect.Effect<LiveText, TextError>;
  /** Saves the edits made in a block's live document since the last save; `null` when there were none. */
  saveLiveText(data: LocalSnapshot, blockId: string): Effect.Effect<LocalSnapshot | null, ClientError>;
  /** The blocks each local edit changed, as they're made. */
  readonly localChanges: Stream.Stream<LocalChange>;
}>()("web/client/Sync") {
  static readonly layer = Layer.effect(
    Sync,
    Effect.gen(function* () {
      const { app } = yield* AppState;
      const access = yield* Access;
      const api = yield* Api;
      const appCalls = yield* AppCalls;
      const auth = yield* Auth;
      const keptPages = yield* KeptPages;
      const localDb = yield* LocalDb;
      const realtime = yield* Realtime;
      const serverWork = yield* ServerWork;
      const shownPages = yield* ShownPages;
      const sidebar = yield* Sidebar;
      const tableSync = yield* TableSync;
      const unsentChanges = yield* Unsent;
      const stuck = new Stuck();
      const localChanges = yield* PubSub.unbounded<LocalChange>();

      const crdt = (what: string) => <A>(run: () => Promise<A>) =>
        Effect.tryPromise({ try: run, catch: (err) => new TextError({ message: `${what}: ${errorMessage(err)}` }) });

      const updatePendingOutboxCount = localDb.unsentOutbox().pipe(
        Effect.map((unsent) => app.getState().setPendingOutboxCount(unsent.length)),
      );

      const submit = (workspaceId: string, actorId: string, deviceId: string, transaction: { clientTransactionId: string; clientCreatedAt: string; clientCommitTimeMs: number; operations: Operation[] }) =>
        realtime.request("transactions:submit", {
          requestId: crypto.randomUUID(),
          workspaceId,
          actorId,
          deviceId,
          transactions: [transaction],
        }, SubmitAnswer);

      /** Applies pushed text updates to stored blocks; `false` when one can't be applied locally. */
      const applyRemoteText = (updates: RemoteTextUpdate[]) =>
        Effect.gen(function* () {
          const results: TextResult[] = [];
          for (const { blockId, update } of updates) {
            const live = liveText(blockId);
            const state = live ? null : yield* localDb.textState(blockId);
            const result = live
              ? yield* crdt("Applying a text change")(() => importIntoLiveText(live, blockId, update))
              : state && (yield* crdt("Applying a text change")(() => applyTextUpdate(blockId, state, update)));
            if (!result) return false;
            results.push(result);
          }
          yield* localDb.saveText(results);
          yield* shownPages.patch(results.map((result) => result.blockId), { serverRows: false });
          return true;
        });

      /**
       * Blocks with an open editor import the server state into their live document; blocks whose
       * local text changes the server hasn't accepted yet merge it into the stored state. When they
       * can't (the server trimmed the history the local text builds on), local text with unsent
       * changes is kept as it is and `unmerged` is set; other local text is replaced by the server's.
       */
      const keepUnsentText = <Response extends PageSyncResponse>(payload: Response, replaceText: Set<string>) =>
        Effect.gen(function* () {
          const unsent = new Set(
            (yield* localDb.unsentOutbox())
              .flatMap((transaction) => transaction.operations as Operation[])
              .filter((operation) => operation.command === "textUpdate")
              .map((operation) => operation.pointer.id),
          );
          const text = yield* crdt("Loading the text editor")(() => textCrdt());

          let unmerged = false;
          const blocks = yield* Effect.forEach(payload.blocks, (block) =>
            Effect.gen(function* () {
              const serverState = block.textState;
              if (!serverState) return block;
              const live = liveText(block.id);
              if (replaceText.has(block.id)) {
                if (live) yield* crdt("Replacing text")(() => replaceLiveText(live, text.fromBase64(serverState)));
                return block;
              }
              if (!live && !unsent.has(block.id)) return block;
              const merged = live
                ? crdt("Merging text")(() => mergeIntoLiveText(live, serverState))
                : localDb.textState(block.id).pipe(Effect.flatMap((state) => crdt("Merging text")(() => mergeServerText(state, serverState))));
              return yield* merged.pipe(
                Effect.map((rendered) => ({ ...block, ...rendered })),
                Effect.catchTag("TextError", () =>
                  Effect.gen(function* () {
                    if (unsent.has(block.id) || (live !== undefined && hasUnsentLiveChanges(live))) {
                      unmerged = true;
                      const state = yield* localDb.textState(block.id);
                      if (!state) return block;
                      const { text: plain, spans } = text.render(text.openText(state));
                      return { ...block, textState: text.toBase64(state), text: plain, textSpans: spans };
                    }
                    if (live) yield* crdt("Replacing text")(() => replaceLiveText(live, text.fromBase64(serverState)));
                    return block;
                  }),
                ),
              );
            }),
          );
          return { payload: { ...payload, blocks }, unmerged };
        });

      // The first page of a session loads before the workspace channel is joined.
      const loadPageOverHttp = (pageId: string, since: number | undefined) =>
        api.json("GET", `/api/pages/${encodeURIComponent(pageId)}/content`, PageLoadResponse, {
          query: { since: since === undefined ? undefined : String(since) },
          failure: "Failed to load page",
        });

      /** `replaceText`: blocks whose local text the server's replaces, as after an offline merge. */
      const syncPageNow = (pageId: string, onlyIfChanged: boolean, replaceText = new Set<string>(), full = false): Effect.Effect<void, ClientError> =>
        Effect.gen(function* () {
          const { version, contentVersion } = yield* localDb.pageVersion(pageId);
          if (onlyIfChanged && contentVersion !== null && contentVersion >= version) return;

          const generation = yield* access.generation;
          // With content on this device, only what changed since; all of it to replace local text
          // with the server's (after an offline merge, whose result may have gone to a branch instead).
          const since = contentVersion !== null && replaceText.size === 0 && !full ? contentVersion : undefined;
          const payload = (yield* realtime.workspaceStarted)
            ? yield* realtime.request("page:load", since === undefined ? { pageId } : { pageId, since }, PageLoadResponse)
            : yield* loadPageOverHttp(pageId, since);
          yield* access.applyResponse(payload, payload.workspace.id, payload.actor.id, generation);
          const { payload: kept, unmerged } = yield* keepUnsentText(payload, replaceText);
          yield* localDb.savePageSync(kept);
          // A table that came with the content is kept from now on.
          if (kept.blocks.some((block) => block.type === "table")) yield* keptPages.send(payload.workspace.id);
          if (kept.since === undefined) yield* shownPages.forget;
          else yield* shownPages.patch([...kept.blocks.map((block) => block.id), ...(kept.removed ?? [])]);
          if (unmerged) {
            // Local text the server's can't merge with anymore goes through the offline merge.
            yield* localDb.holdUnsent(payload.workspace.id);
            yield* mergeOfflineEdits(payload.workspace.id);
          }
        });

      const syncPage = (pageId: string, { onlyIfChanged = false } = {}) => serverWork.server(syncPageNow(pageId, onlyIfChanged));

      const sendMerge = (merge: { clientMergeId: string; pageId: string; name: string; base: Record<string, BlockContent>; result: Record<string, BlockContent> }) =>
        realtime.request("page:offline_merge", merge, OfflineMergeResult);

      const goneOnServer = (err: unknown): boolean => err instanceof ServerError && err.status === 410;

      const recoveredNotice = (reason: string | undefined, title: string | undefined): string => {
        const target = title ? `“${title}” in Private` : "a recovery page in Private";
        if (reason === "row_deleted") return `A row you edited offline was deleted. Your edits were saved to ${target}.`;
        if (reason === "row_pages_disabled") return `A row you edited offline was moved to a table without pages. Your edits were saved to ${target}.`;
        return `A page you edited offline was deleted. Your edits were saved to ${target}.`;
      };

      /** Sends again what the server refused before but was kept: it may take it now (access given back). */
      const retryKept = (workspaceId: string) =>
        Effect.gen(function* () {
          yield* localDb.releaseKept(workspaceId);
          for (const kept of yield* localDb.keptMerges(workspaceId)) {
            const outcome = yield* sendMerge(kept).pipe(
              Effect.catchIf(goneOnServer, () => Effect.succeed({ status: "gone" as const })),
              Effect.catchIf(rejectedByServer, () => Effect.succeed(null)),
            );
            if (!outcome) continue;
            // Listed with the unsaved changes: the text is still here to be copied.
            if (outcome.status === "gone") continue;
            yield* localDb.dropKeptMerge(kept.clientMergeId);
            if (outcome.status === "recovered") {
              if (outcome.pageId) yield* syncPageNow(outcome.pageId, false).pipe(Effect.ignore);
              app.getState().showNotice(recoveredNotice(outcome.reason, outcome.title));
              continue;
            }
            yield* syncPageNow(kept.pageId, false, new Set(Object.keys(kept.result)));
          }
        });

      /**
       * Undoes what refused changes did on this device: their pages are loaded from the server
       * again, and their tables; the sidebar follows the notice (`main.tsx`).
       */
      const reloadUndone = (workspaceId: string, operations: Operation[]) =>
        Effect.gen(function* () {
          const blockIds = new Set<string>();
          const tableIds = new Set<string>();
          for (const operation of operations) {
            const args = (operation.args ?? {}) as Record<string, unknown>;
            if (operation.pointer.table === "block") blockIds.add(operation.pointer.id);
            for (const key of ["id", "parentId", "parent_id"]) if (typeof args[key] === "string") blockIds.add(args[key] as string);
            if (Array.isArray(args.ids)) for (const id of args.ids) if (typeof id === "string") blockIds.add(id);
            for (const key of ["tableId", "sourceTableId", "targetTableId"]) if (typeof args[key] === "string") tableIds.add(args[key] as string);
          }
          const blocks = yield* localDb.blocksWithAncestors(workspaceId, [...blockIds]);
          const pageIds = new Set([...blockIds].flatMap((id) => pageIdOf(blocks, id) ?? []));
          for (const pageId of pageIds) yield* syncPageNow(pageId, false, new Set(), true).pipe(Effect.ignore);
          if (blockIds.size > 0) yield* PubSub.publish(localChanges, { workspaceId, blockIds: [...blockIds, ...pageIds] });
          for (const tableId of tableIds) yield* Effect.forkDetach(tableSync.sync(workspaceId, tableId));
        });

      /**
       * Merges the page edits held while offline into their pages: one offline merge per page,
       * parent pages first, with the blocks as the server last had them (base) and as they are
       * here (result). A page with conflicts keeps its blocks and gets an offline branch with this
       * device's version. The pages can't be edited meanwhile; afterwards they're synced, their
       * texts replaced by the server's, which hold the merged text.
       */
      const mergeOfflineEdits = (workspaceId: string): Effect.Effect<void, ClientError> =>
        Effect.gen(function* () {
          const store = app.getState();
          if ((yield* localDb.heldTransactions(workspaceId)).length === 0) return;

          // The blocks changed offline and those above them, which tell their pages.
          const plan = Effect.gen(function* () {
            const bases = yield* localDb.offlineBases(workspaceId);
            return offlineMerges(yield* localDb.blocksWithAncestors(workspaceId, [...bases.keys()]), bases);
          });
          store.setMergingPageIds((yield* plan).map((merge) => merge.pageId));

          yield* Effect.gen(function* () {
            yield* saveOpenTexts(workspaceId);
            const held = yield* localDb.heldTransactions(workspaceId);
            const merges = yield* plan;
            store.setMergingPageIds(merges.map((merge) => merge.pageId));
            const heldIds = held.map((transaction) => transaction.clientTransactionId);

            const kept: string[] = [];
            const recovered: Array<{ pageId?: string; reason?: string; title?: string }> = [];
            const goneErrors: string[] = [];
            const syncedMerges: typeof merges = [];
            for (const merge of merges) {
              // The same edits give the same id, so a retry after a lost answer gets that answer.
              const clientMergeId = yield* Effect.promise(() => uuidFrom(`${merge.pageId}:${heldIds.join(",")}`));
              const name = `Offline changes, ${new Date().toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" })}`;
              // A conflict leaves an offline branch, listed with the page's branches. A merge to a
              // deleted row/page recovers into a private page. A merge refused for access stays
              // queued and is retried when the device reconnects.
              const outcome = yield* sendMerge({ clientMergeId, pageId: merge.pageId, name, base: merge.base, result: merge.result }).pipe(
                Effect.catchIf(rejectedByServer, (err) =>
                  localDb
                    .keepMerge({ clientMergeId, workspaceId, pageId: merge.pageId, name, base: merge.base, result: merge.result, lastError: errorMessage(err) })
                    .pipe(
                      Effect.andThen(
                        Effect.sync(() => {
                          if (goneOnServer(err)) goneErrors.push(errorMessage(err));
                          else kept.push(merge.pageId);
                          return { status: "kept" as const };
                        }),
                      ),
                    ),
                ),
              );
              if (outcome.status === "recovered") {
                recovered.push({ pageId: outcome.pageId, reason: outcome.reason, title: outcome.title });
              } else if (outcome.status === "merged" || outcome.status === "branched") {
                syncedMerges.push(merge);
              }
            }

            const titles = kept.length === 0 ? [] : (yield* localDb.blocksWithAncestors(workspaceId, kept))
              .filter((block) => kept.includes(block.id))
              .map((block) => `“${block.text || "Untitled"}”`);
            yield* localDb.finishOfflineMerges(workspaceId, heldIds);
            for (const merge of syncedMerges) yield* syncPageNow(merge.pageId, false, new Set(Object.keys(merge.result)));
            for (const item of recovered) {
              if (item.pageId) yield* syncPageNow(item.pageId, false).pipe(Effect.ignore);
              app.getState().showNotice(recoveredNotice(item.reason, item.title));
            }
            if (goneErrors.length > 0) {
              app.getState().showNotice(`${goneErrors[0]}. Your offline edits are kept in unsaved changes.`, { unsaved: true });
            }
            if (titles.length > 0) {
              store.showNotice(`Changes to ${titles.join(", ")} couldn't be saved. They're kept on this device and sent again when you reconnect.`, { unsaved: true });
            }
            if (goneErrors.length > 0 || titles.length > 0) yield* unsentChanges.refresh;
          }).pipe(Effect.ensuring(Effect.sync(() => store.setMergingPageIds([]))));
        });

      /** Saves what's typed in open editors, so it's part of the merge. */
      const saveOpenTexts = (workspaceId: string) =>
        Effect.gen(function* () {
          const blocks = yield* localDb.blocksWithAncestors(workspaceId, openLiveTextIds());
          for (const blockId of openLiveTextIds()) {
            const pageId = pageIdOf(blocks, blockId);
            const page = pageId ? yield* localDb.loadPage(pageId) : null;
            // A page that can't be edited here has no edits to save.
            if (page) yield* saveLiveText(page, blockId).pipe(Effect.ignore);
          }
          yield* serverWork.localDone;
        });

      /** After a change was accepted: shows the cells the server kept another value in, and those just resolved. */
      const settleConflicts = (workspaceId: string, operations: Operation[], conflicts: boolean) =>
        Effect.gen(function* () {
          const resolves = operations.some((operation) => operation.command === "setTableCell" && operation.args.conflictId);
          if (!conflicts && !resolves) return;
          yield* Effect.forkDetach(unsentChanges.loadConflicts);
          if (!conflicts) return;
          // The copy has what was entered here: its next sync brings the server's value back.
          const tableIds = new Set(operations.flatMap((operation) => (operation.command === "setTableCell" ? [operation.args.tableId] : [])));
          for (const tableId of tableIds) yield* Effect.forkDetach(tableSync.sync(workspaceId, tableId));
          app.getState().showNotice("Someone else changed a cell you edited. Their value stays in the table; yours is kept with the cell.", { unsaved: true });
        });

      /**
       * Sends the outbox in order; when the server can't be reached the flush stops, so later
       * transactions never arrive before earlier ones. A transaction the server refuses doesn't stop
       * it: what it writes on pages goes through the offline merge; other content stays on this
       * device, listed with the unsaved changes (`Unsent`), and is sent again when the device
       * reconnects if the server may take it then (access, storage, a locked table). Anything else
       * (a move, the sidebar) is dropped.
       *
       * `undone`: the refused changes, undone in what's shown once the rest is sent.
       */
      const flushOutboxNow = (
        workspaceId: string,
        actorId: string,
        undone: Array<{ operations: Operation[]; saved: boolean }> = [],
      ): Effect.Effect<void, ClientError> =>
        Effect.gen(function* () {
          const queued = yield* localDb.pendingOutbox();
          app.getState().setPendingOutboxCount(queued.length);

          for (const { clientTransactionId } of queued) {
            // Read it again: an offline merge while sending an earlier one may have taken it.
            const transaction = (yield* localDb.pendingOutbox()).find((pending) => pending.clientTransactionId === clientTransactionId);
            if (!transaction || !shouldFlushOutboxTransaction(transaction, workspaceId, actorId)) continue;

            // A cell of a row that couldn't be created yet waits with it.
            if (yield* localDb.needKeptRow(transaction.operations as Operation[])) {
              yield* localDb.markOutboxRefused(clientTransactionId, "kept", "Its row couldn't be created yet");
              undone.push({ operations: transaction.operations as Operation[], saved: true });
              continue;
            }

            // As the device it was made on: the server knows it by that if only its answer was lost.
            const sent = yield* submit(workspaceId, actorId, transaction.deviceId, {
              clientTransactionId,
              clientCreatedAt: transaction.clientCreatedAt,
              clientCommitTimeMs: Date.parse(transaction.clientCreatedAt),
              operations: transaction.operations as Operation[],
            }).pipe(
              Effect.tap(() => realtime.rememberAcceptedClientTransactionId(clientTransactionId)),
              Effect.tap(() => localDb.markOutboxAccepted(clientTransactionId)),
              Effect.tap((answer) => Effect.sync(() => settleOwnEdits(transaction.operations as Operation[], answer))),
              Effect.tap((answer) => settleConflicts(workspaceId, transaction.operations as Operation[], answer.cellConflicts === true)),
              Effect.as("sent" as const),
              Effect.catch((err) =>
                Effect.gen(function* () {
                  if (missingTextDependencies(err)) {
                    // The server trimmed the history this text update builds on, so it can't take
                    // it. The unsent page edits go through the offline merge instead, then the rest
                    // is sent.
                    yield* localDb.holdUnsent(workspaceId);
                    yield* mergeOfflineEdits(workspaceId);
                    return "merged" as const;
                  }
                  const operations = transaction.operations as Operation[];
                  const writesPages = writesContent(splitPageOperations(operations).page);
                  // The server is there but never manages this one: it's put off, for the rest to go on.
                  const putOff =
                    !rejectedByServer(err) &&
                    !writesPages &&
                    err._tag !== "LocalDbError" &&
                    !(err instanceof ServerError && err.status === 401) &&
                    app.getState().sync.connection !== "offline" &&
                    stuck.failed(clientTransactionId);
                  if (!rejectedByServer(err) && !putOff) {
                    yield* updatePendingOutboxCount;
                    return yield* Effect.fail(err);
                  }
                  if (writesPages) {
                    // What it writes on pages goes into them through the offline merge, which
                    // leaves a branch where it can't; the rest is sent again on its own.
                    yield* localDb.holdUnsent(workspaceId);
                    yield* mergeOfflineEdits(workspaceId);
                    return "merged" as const;
                  }
                  const status = err instanceof ServerError ? err.status : 0;
                  // One cell the server can't take (its row was deleted, its option too) refuses
                  // everything pasted with it: each goes on its own, so the others are saved.
                  if (status !== 413 && status !== 423 && operations.length > 1 && operations.every(standsAlone)) {
                    if (yield* localDb.splitTransaction(clientTransactionId)) return "split" as const;
                  }
                  const content = writesContent(operations);
                  // Taken later, perhaps: access given back, storage freed, a table unlocked.
                  const later = putOff || (content && (status === 403 || status === 413 || status === 423));
                  ownEdits.settled(operations, () => false);
                  yield* localDb.markOutboxRefused(clientTransactionId, later ? "kept" : "rejected", errorMessage(err));
                  undone.push({ operations, saved: content });
                  return "refused" as const;
                }),
              ),
            );
            if (sent === "merged" || sent === "split") return yield* flushOutboxNow(workspaceId, actorId, undone);
          }

          if (undone.length > 0) {
            yield* reloadUndone(workspaceId, undone.flatMap((change) => change.operations));
            const saved = undone.filter((change) => change.saved).length;
            if (saved > 0) {
              yield* unsentChanges.refresh;
              app.getState().showNotice(
                saved === 1 ? "A change couldn't be saved. What you entered is kept in unsaved changes." : `${saved} changes couldn't be saved. What you entered is kept in unsaved changes.`,
                { unsaved: true },
              );
            } else {
              app.getState().showNotice(undone.length === 1 ? "A change couldn't be saved and was undone." : `${undone.length} changes couldn't be saved and were undone.`);
            }
          }
          yield* updatePendingOutboxCount;
        });

      const queueOutboxFlush = ({ actorId, pageId, workspaceId, reconnected = false }: { actorId: string; pageId?: string; workspaceId: string; reconnected?: boolean }) =>
        serverWork.server(
          Effect.gen(function* () {
            // Offline, edits wait until the connection is back (`goOnline`).
            if (app.getState().sync.connection === "offline") return;
            // The tabs share the outbox: two sending it at once would send later changes first.
            yield* onOneTab(
              `outbox:${actorId}`,
              Effect.gen(function* () {
                if (reconnected) yield* retryKept(workspaceId);
                yield* mergeOfflineEdits(workspaceId);
                yield* flushOutboxNow(workspaceId, actorId);
              }),
            );
            if (pageId) yield* syncPageNow(pageId, true);
            if (reconnected) {
              yield* unsentChanges.refresh;
              yield* Effect.forkDetach(appCalls.sendQueued(workspaceId).pipe(Effect.ignore));
              yield* Effect.forkDetach(unsentChanges.loadConflicts);
            }
            app.getState().setSyncStatus("idle");
          }).pipe(
            Effect.tapError((err) =>
              Effect.gen(function* () {
                // Offline only once the socket says so (`onDisconnected`); this makes it check now.
                if (isConnectionError(err)) yield* realtime.checkConnection();
                yield* updatePendingOutboxCount.pipe(Effect.ignore);
                app.getState().setSyncStatus("offline", `Saved locally. Sync pending: ${errorMessage(err)}`);
              }),
            ),
          ),
        );

      const applyLocalTransaction = (workspaceId: string, actorId: string, pageId: string, operations: Operation[], options: TransactionOptions) =>
        Effect.gen(function* () {
          const state = app.getState();
          const clientTransactionId = crypto.randomUUID();
          const changedIds = yield* localDb.applyLocalTransaction({
            id: crypto.randomUUID(),
            workspaceId,
            actorId,
            deviceId: state.auth.deviceId,
            clientTransactionId,
            clientCreatedAt: new Date().toISOString(),
            operations,
            labels: options.labels ?? null,
          }, options.textResults, state.sync.connection === "offline");
          yield* PubSub.publish(localChanges, { workspaceId, blockIds: changedIds });
          yield* shownPages.patch(changedIds, { serverRows: false });
          yield* realtime.rememberAcceptedClientTransactionId(clientTransactionId);
          yield* updatePendingOutboxCount;
          const snapshot = yield* shownPages.get(pageId);

          if (options.flush !== false) {
            yield* queueOutboxFlush({ actorId, pageId, workspaceId }).pipe(Effect.ignore, Effect.forkDetach);
          }
          return { clientTransactionId, snapshot };
        });

      const submitLocalTransaction = (workspaceId: string, actorId: string, pageId: string, operations: Operation[], options: TransactionOptions = {}) =>
        access.require(options.required ?? [{ scopeType: "resource", scopeId: pageId, capability: "edit_content" }]).pipe(
          Effect.andThen(serverWork.local(applyLocalTransaction(workspaceId, actorId, pageId, operations, options))),
        );

      const saveLiveText = (data: LocalSnapshot, blockId: string) =>
        Effect.gen(function* () {
          const change = endLiveChange(blockId);
          if (change) {
            recordUndo(data.root.id, {
              steps: [{ kind: "text", blockId: change.blockId }],
              focusUndo: { blockId: change.blockId, offset: change.caretBefore },
              focusRedo: { blockId: change.blockId, offset: change.caretAfter },
            });
          }
          const edit = yield* crdt("Saving text")(() => takeLiveEdit(blockId));
          if (!edit) return null;

          const { snapshot } = yield* submitLocalTransaction(
            data.workspace.id,
            data.actor.id,
            data.root.id,
            [{ command: "textUpdate", pointer: blockPointer(blockId, data.workspace.id), path: [], args: { update: edit.update } }],
            { textResults: [edit.result] },
          );
          return snapshot;
        });

      const recordPageOpened = (workspaceId: string, actorId: string, pageId: string) =>
        Effect.gen(function* () {
          const state = app.getState();
          const clientTransactionId = crypto.randomUUID();
          const clientCreatedAt = new Date().toISOString();
          const operations: Operation[] = [{
            command: "pageOpened",
            pointer: blockPointer(pageId, workspaceId),
            path: [],
            args: { openedAt: clientCreatedAt, deviceId: state.auth.deviceId },
          }];

          yield* localDb.applyLocalTransaction({
            id: crypto.randomUUID(),
            workspaceId,
            actorId,
            deviceId: state.auth.deviceId,
            clientTransactionId,
            clientCreatedAt,
            operations,
          });
          yield* updatePendingOutboxCount;

          yield* submit(workspaceId, actorId, state.auth.deviceId, { clientTransactionId, clientCreatedAt, clientCommitTimeMs: nowMs(), operations }).pipe(
            Effect.andThen(realtime.rememberAcceptedClientTransactionId(clientTransactionId)),
            Effect.andThen(localDb.markOutboxAccepted(clientTransactionId)),
            Effect.andThen(updatePendingOutboxCount),
            Effect.catch((err) =>
              rejectedByServer(err)
                // Only a record of the page being opened: nothing to keep.
                ? localDb.markOutboxRefused(clientTransactionId, "rejected", errorMessage(err)).pipe(Effect.andThen(updatePendingOutboxCount))
                : updatePendingOutboxCount.pipe(
                    Effect.andThen(Effect.sync(() => state.setSyncStatus("offline", `Page open saved locally. Sync pending: ${errorMessage(err)}`))),
                  ),
            ),
          );
        });

      const flushOutbox = (workspaceId: string, actorId: string) => queueOutboxFlush({ actorId, workspaceId });

      /** Offline: shows the page as this device has it and says why. */
      const shownOffline = (err: ClientError) =>
        Effect.gen(function* () {
          app.getState().setStorageStatus("SQLite cache");
          app.getState().setSyncStatus("offline", isConnectionError(err) ? null : `Offline cache loaded: ${errorMessage(err)}`);
          if (isConnectionError(err)) yield* realtime.checkConnection();
        });

      const markOpened = (pageId: string, workspaceId: string) => localDb.markPageOpened(pageId, workspaceId, new Date().toISOString());

      const openInitialPage = (workspaceId?: string): Effect.Effect<LocalSnapshot | null, ClientError> =>
        Effect.gen(function* () {
          const store = app.getState();
          store.setStorageStatus("SQLite ready");
          store.setSyncStatus("syncing");
          const clientInfo = yield* auth.refreshClientInfo;
          const generation = yield* access.generation;
          const bootstrap = yield* api.json("GET", "/api/bootstrap", LocalSnapshot, {
            query: { workspaceId },
            failure: "Failed to load bootstrap data",
          });
          yield* realtime.setWorkspaceEventBoundary(bootstrap.workspace.id, bootstrap.eventCursor ?? 0);
          yield* access.applyResponse(bootstrap, bootstrap.workspace.id, bootstrap.actor.id, generation);
          yield* localDb.saveSnapshot(bootstrap);
          yield* shownPages.forget;
          store.setAuthenticated(clientInfo.activeWorkspaceUserId, bootstrap.workspace.id);
          const requestedPageId = workspaceId ? null : pageIdFromPath();
          const requestedRecord = requestedPageId ? yield* localDb.pageRecord(requestedPageId) : null;
          const pageId = !requestedPageId || (requestedRecord && requestedRecord.workspaceId !== bootstrap.workspace.id)
            ? bootstrap.root.id
            : requestedPageId;
          if (pageId !== requestedPageId && onPagePath()) replacePagePath(pageId);
          store.setActivePage(pageId);

          yield* markOpened(pageId, bootstrap.workspace.id);
          yield* flushOutbox(bootstrap.workspace.id, bootstrap.actor.id);
          const shownPageId = yield* syncPage(pageId).pipe(
            Effect.as(pageId),
            Effect.catchIf(
              (err) => isStaleRouteError(err) && pageId !== bootstrap.root.id,
              () =>
                Effect.gen(function* () {
                  const rootId = bootstrap.root.id;
                  if (onPagePath()) replacePagePath(rootId);
                  store.setActivePage(rootId);
                  yield* markOpened(rootId, bootstrap.workspace.id);
                  yield* syncPage(rootId);
                  return rootId;
                }),
            ),
          );
          yield* recordPageOpened(bootstrap.workspace.id, bootstrap.actor.id, shownPageId);
          yield* sidebar.sync(bootstrap.workspace.id, bootstrap.actor.id);

          store.setStorageStatus("SQLite synced");
          store.setSyncStatus("idle");
          return yield* shownPages.load(shownPageId);
        }).pipe(
          Effect.catch((err) =>
            Effect.gen(function* () {
              const cached = yield* localDb.loadSnapshot();
              if (!cached) return yield* Effect.fail(err);
              app.getState().setAuthenticated(cached.actor.id, cached.workspace.id);
              app.getState().setActivePage(cached.root.id);
              yield* shownOffline(err);
              return cached;
            }),
          ),
        );

      return Sync.of({
        openInitialPage,
        openPage: (pageId) =>
          Effect.gen(function* () {
            const store = app.getState();
            const cached = yield* localDb.loadSnapshot();
            if (!cached) return yield* openInitialPage();

            yield* Effect.gen(function* () {
              store.setActivePage(pageId);
              store.setSyncStatus("syncing");
              yield* markOpened(pageId, cached.workspace.id);
              yield* flushOutbox(cached.workspace.id, cached.actor.id);
              yield* syncPage(pageId, { onlyIfChanged: true });
              yield* keptPages.send(cached.workspace.id);
              yield* recordPageOpened(cached.workspace.id, cached.actor.id, pageId);
              store.setStorageStatus("SQLite synced");
              store.setSyncStatus("idle");
            }).pipe(Effect.catch(shownOffline));

            return yield* shownPages.load(pageId);
          }),
        openPageInBackground: (pageId) =>
          Effect.gen(function* () {
            const cached = yield* localDb.loadSnapshot();
            if (!cached) return null;

            yield* Effect.gen(function* () {
              yield* flushOutbox(cached.workspace.id, cached.actor.id);
              yield* syncPage(pageId, { onlyIfChanged: true });
              yield* markOpened(pageId, cached.workspace.id);
              yield* recordPageOpened(cached.workspace.id, cached.actor.id, pageId);
              app.getState().setStorageStatus("SQLite synced");
            }).pipe(
              Effect.catch((err) =>
                Effect.gen(function* () {
                  const localPage = yield* shownPages.load(pageId);
                  if (!localPage || localPage.root.id !== pageId) return yield* Effect.fail(err);
                  yield* shownOffline(err);
                }),
              ),
            );

            const page = yield* shownPages.load(pageId);
            return page?.root.id === pageId ? page : null;
          }),
        applyRemoteChange: (pageId, change) =>
          Effect.gen(function* () {
            if (change.textUpdates && (yield* applyRemoteText(change.textUpdates)) && change.textOnly) return;
            yield* syncPage(pageId);
          }),
        syncPage,
        submitLocalTransaction,
        recordPageOpened,
        flushOutbox,
        goOffline: (workspaceId) =>
          serverWork.server(
            Effect.gen(function* () {
              app.getState().setConnection("offline");
              yield* localDb.holdUnsent(workspaceId);
              yield* updatePendingOutboxCount;
            }),
          ),
        goOnline: (workspaceId, actorId) =>
          Effect.suspend(() => {
            app.getState().setConnection("online");
            return queueOutboxFlush({ actorId, workspaceId, reconnected: true }).pipe(Effect.ignore);
          }),
        openLiveText: (block, pageId) =>
          crdt("Opening the text")(() =>
            openLiveText(block.id, () =>
              Effect.runPromise(
                Effect.gen(function* () {
                  const state = yield* localDb.textState(block.id);
                  if (state || block.textSpans.length === 0) return state;

                  yield* syncPage(pageId);
                  const synced = yield* localDb.textState(block.id);
                  if (!synced) return yield* new TextError({ message: "Block text is not available offline" });
                  return synced;
                }),
              ),
            ),
          ),
        saveLiveText,
        localChanges: Stream.fromPubSub(localChanges),
      });
    }),
  );
}

const SubmitAnswer = Schema.Struct({
  cellConflicts: Schema.optional(Schema.Boolean),
  /** The cells that keep another value than the one sent. */
  conflictCells: Schema.optional(Schema.Array(Schema.Struct({ rowId: Schema.String, fieldId: Schema.String }))),
});

function settleOwnEdits(operations: Operation[], answer: typeof SubmitAnswer.Type): void {
  const conflicts = new Set(answer.conflictCells?.map((cell) => cellKey(cell.rowId, cell.fieldId)));
  ownEdits.settled(operations, (cell) => !conflicts.has(cell));
}

/** Whether the operation can be saved without those submitted with it. */
function standsAlone(operation: Operation): boolean {
  return ["setTableCell", "addTableRelation", "removeTableRelation", "duplicateTableRow", "deleteTableRow"].includes(operation.command);
}

/** A UUID derived from `text`, the same each time. */
async function uuidFrom(text: string): Promise<string> {
  const bytes = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text))).slice(0, 16);
  bytes[6] = (bytes[6] & 0x0f) | 0x50;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = [...bytes].map((byte) => byte.toString(16).padStart(2, "0")).join("");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

function pageIdFromPath(): string | null {
  const match = window.location.pathname.match(/^\/p\/([^/]+)$/);
  return match ? decodeURIComponent(match[1]) : null;
}

/** The app shows a page here, not a screen of its own (`/tasks`, `/agents`, `/oauth/authorize`). */
function onPagePath(): boolean {
  return window.location.pathname === "/" || window.location.pathname.startsWith("/p/");
}

function replacePagePath(pageId: string): void {
  window.history.replaceState(null, "", `/p/${encodeURIComponent(pageId)}`);
}
