import { Context, Effect, Layer } from "effect";
import type { BrowserSqlitePageStore } from "../localStore";
import { AppState } from "./AppState";
import { LocalDbError } from "./errors";

type Store = {
  readonly [Method in keyof BrowserSqlitePageStore]: BrowserSqlitePageStore[Method] extends (...args: infer Args) => Promise<infer Result>
    ? (...args: Args) => Effect.Effect<Result, LocalDbError>
    : never;
};

type Reply = { id: number; result?: unknown; error?: string };

/**
 * The local store (`localStore.ts`), run by a worker (`localDb.worker.ts`): each method posts a
 * call and succeeds with its answer. Calls are for the account signed in (none: `""`), whose rows
 * alone they read and write.
 */
export class LocalDb extends Context.Service<LocalDb, Store>()("web/client/LocalDb") {
  static readonly layer = Layer.effect(
    LocalDb,
    Effect.gen(function* () {
      const { app } = yield* AppState;
      const worker = yield* Effect.acquireRelease(
        Effect.sync(() => new Worker(new URL("../localDb.worker.ts", import.meta.url), { type: "module" })),
        (worker) => Effect.sync(() => worker.terminate()),
      );
      const pending = new Map<number, (reply: Reply) => void>();
      let nextId = 0;

      worker.onmessage = (event: MessageEvent<Reply>) => {
        const answer = pending.get(event.data.id);
        pending.delete(event.data.id);
        answer?.(event.data);
      };

      const call = (method: string, args: unknown[]) =>
        Effect.callback<unknown, LocalDbError>((resume) => {
          const id = nextId++;
          pending.set(id, ({ result, error }) =>
            resume(error === undefined ? Effect.succeed(result) : Effect.fail(new LocalDbError({ message: error }))),
          );
          worker.postMessage({ id, user: app.getState().auth.actorId ?? "", method, args });
          // An interrupted call still runs in the worker; only its answer is dropped.
          return Effect.sync(() => pending.delete(id));
        });

      return new Proxy({} as Store, {
        get: (_target, method) => (typeof method === "string" ? (...args: unknown[]) => call(method, args) : undefined),
      });
    }),
  );
}
