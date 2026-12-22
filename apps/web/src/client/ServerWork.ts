import { Context, Effect, Layer, Semaphore } from "effect";

/**
 * What runs one at a time, in order:
 *
 * - `server`: outbox flushes, page syncs and the sidebar. A sync answered before a flush it
 *   overlapped would otherwise overwrite what that flush sent, e.g. drop a new block from its
 *   page; changes made during a sync stay in the outbox and are reapplied on top of it.
 * - `local`: local transactions, so their page snapshots resolve in order and the last one shown
 *   is the newest: an autosave finishing after a split must not show the page from before the
 *   split.
 */
export class ServerWork extends Context.Service<ServerWork, {
  server<A, E, R>(work: Effect.Effect<A, E, R>): Effect.Effect<A, E, R>;
  local<A, E, R>(work: Effect.Effect<A, E, R>): Effect.Effect<A, E, R>;
  /** Waits for the local transactions started so far. */
  readonly localDone: Effect.Effect<void>;
}>()("web/client/ServerWork") {
  static readonly layer = Layer.effect(
    ServerWork,
    Effect.gen(function* () {
      const server = yield* Semaphore.make(1);
      const local = yield* Semaphore.make(1);
      return ServerWork.of({
        server: (work) => server.withPermit(work),
        local: (work) => local.withPermit(work),
        localDone: local.withPermit(Effect.void),
      });
    }),
  );
}
