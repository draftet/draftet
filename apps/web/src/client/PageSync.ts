import { Context, Effect, Layer, Queue, Schedule, Scope } from "effect";
import type { ClientError, LocalDbError } from "./errors";
import { KeptPages } from "./KeptPages";
import { LocalDb } from "./LocalDb";
import { Realtime } from "./Realtime";
import { CatchUpPart, type PageChanges } from "./schema";
import { ServerWork } from "./ServerWork";
import { ShownPages } from "./ShownPages";
import { Sync } from "./Sync";
import { TableSync } from "./TableSync";

const CATCH_UP_INTERVAL = "10 minutes";

type Running = {
  workspaceId: string;
  onChanged: (pageIds: string[]) => void;
  /** Asks for a catch-up; asked while one runs, once more after it. */
  catchUps: Queue.Queue<void>;
};

/**
 * Keeps the workspace's structure on this device current (every page's row), the content of
 * pages kept offline (`Backend.PageSync`) and the tables on kept pages (`TableSync`). Each time
 * the workspace channel connects (`resume`), and every few minutes, it catches up from the stored
 * cursor; in between the channel sends changed pages (`pagesChanged`) and tables
 * (`tablesChanged`). Content of other pages loads when they're opened and are out of date.
 */
export class PageSync extends Context.Service<PageSync, {
  /** Keeps the workspace current until the scope closes; `onChanged` gets the pages that changed. */
  run(workspaceId: string, onChanged: (pageIds: string[]) => void): Effect.Effect<void, never, Scope.Scope>;
  /** Catches up from the stored cursor. */
  readonly resume: Effect.Effect<void>;
  /** Changed pages the workspace channel sent: stored right away, without waiting for requests in flight. */
  pagesChanged(changes: PageChanges): Effect.Effect<void>;
  /** Tables this device keeps changed (`tables.changed`): their copies catch up. */
  tablesChanged(tableIds: string[]): Effect.Effect<void>;
  sendKeptPages(workspaceId: string): Effect.Effect<void, LocalDbError>;
  isKeptOffline(pageId: string): Effect.Effect<boolean, LocalDbError>;
  /** Keeps the page's content current on this device even while it isn't opened, or stops. */
  setKeptOffline(workspaceId: string, pageId: string, kept: boolean): Effect.Effect<void, ClientError>;
}>()("web/client/PageSync") {
  static readonly layer = Layer.effect(
    PageSync,
    Effect.gen(function* () {
      const keptPages = yield* KeptPages;
      const localDb = yield* LocalDb;
      const realtime = yield* Realtime;
      const serverWork = yield* ServerWork;
      const shownPages = yield* ShownPages;
      const sync = yield* Sync;
      const tableSync = yield* TableSync;
      let running: Running | null = null;

      /**
       * Catches up on the pages changed since the stored cursor, part by part, in turn with outbox
       * flushes and page loads. Returns the ids of the pages that changed or went.
       */
      const catchUp = (workspaceId: string) =>
        Effect.gen(function* () {
          let cursor = yield* localDb.pageCursor(workspaceId);
          const keptPageIds = yield* localDb.keptPageIds(workspaceId);
          let keepOnly: Set<string> | null = null;
          const changed: string[] = [];

          for (;;) {
            const part = yield* serverWork.server(
              Effect.gen(function* () {
                const part = yield* realtime.request("pages:catch_up", { cursor, keptPageIds, limit: 1000 }, CatchUpPart);
                // Starting over: once all parts are in, the pages they didn't send go.
                if (part.reset) keepOnly ??= new Set();
                for (const page of part.pages) keepOnly?.add(page.id);
                yield* localDb.applyPageChanges(workspaceId, part, {
                  cursor: keepOnly && part.hasMore ? undefined : part.cursor,
                  keepOnly: keepOnly && !part.hasMore ? keepOnly : undefined,
                });
                if (keepOnly) yield* shownPages.forget;
                else yield* shownPages.patch([...part.pages.map((page) => page.id), ...part.removed]);
                return part;
              }),
            );
            changed.push(...part.pages.map((page) => page.id), ...part.removed);
            cursor = part.cursor;
            if (!part.hasMore) return { changed, reset: keepOnly !== null };
          }
        });

      /** Loads the content of pages kept offline that is older than their version, one at a time. */
      const loadOutdatedOfflinePages = (workspaceId: string) =>
        Effect.gen(function* () {
          for (const pageId of yield* localDb.outdatedOfflinePages(workspaceId)) {
            yield* sync.syncPage(pageId, { onlyIfChanged: true });
          }
        });

      const afterChanges = (current: Running, pageIds: string[]) =>
        Effect.gen(function* () {
          if (pageIds.length === 0 || running !== current) return;
          current.onChanged(pageIds);
          yield* loadOutdatedOfflinePages(current.workspaceId);
        });

      const catchUpOnce = (current: Running) =>
        Effect.gen(function* () {
          yield* keptPages.send(current.workspaceId);
          const { changed, reset } = yield* catchUp(current.workspaceId);
          yield* afterChanges(current, changed);
          if (reset) yield* tableSync.syncKept(current.workspaceId).pipe(Effect.ignore, Effect.forkDetach);
        }).pipe(
          // Offline it waits for the next connect.
          Effect.catch((err) => (err._tag === "NotConnected" ? Effect.void : Effect.logWarning("Page catch-up failed", err))),
        );

      const resume = Effect.suspend(() => (running ? Queue.offer(running.catchUps, undefined) : Effect.void)).pipe(Effect.asVoid);

      return PageSync.of({
        run: (workspaceId, onChanged) =>
          Effect.gen(function* () {
            const current: Running = { workspaceId, onChanged, catchUps: yield* Queue.sliding<void>(1) };
            running = current;
            yield* Effect.addFinalizer(() => Effect.sync(() => {
              if (running === current) running = null;
            }));
            yield* Queue.take(current.catchUps).pipe(
              Effect.andThen(catchUpOnce(current)),
              Effect.forever,
              Effect.forkScoped,
            );
            yield* Queue.offer(current.catchUps, undefined).pipe(
              Effect.repeat(Schedule.spaced(CATCH_UP_INTERVAL)),
              Effect.forkScoped,
            );
          }),
        resume,
        pagesChanged: (changes) =>
          Effect.suspend(() => {
            const current = running;
            if (!current) return Effect.void;
            return localDb.applyPageChanges(current.workspaceId, changes).pipe(
              Effect.andThen(shownPages.patch([...changes.pages.map((page) => page.id), ...changes.removed])),
              Effect.andThen(afterChanges(current, [...changes.pages.map((page) => page.id), ...changes.removed])),
              Effect.catch((err) => Effect.logWarning("Applying changed pages failed", err)),
            );
          }),
        tablesChanged: (tableIds) =>
          Effect.suspend(() => {
            const current = running;
            if (!current) return Effect.void;
            return Effect.forEach(tableIds, (tableId) => tableSync.sync(current.workspaceId, tableId).pipe(Effect.forkDetach), { discard: true });
          }),
        sendKeptPages: keptPages.send,
        isKeptOffline: (pageId) => localDb.pageRecord(pageId).pipe(Effect.map((record) => record?.offlineEnabled ?? false)),
        setKeptOffline: (workspaceId, pageId, kept) =>
          Effect.gen(function* () {
            yield* localDb.setPageOffline(pageId, workspaceId, kept);
            yield* keptPages.send(workspaceId);
            if (kept) yield* sync.syncPage(pageId, { onlyIfChanged: true });
          }),
      });
    }),
  );
}
