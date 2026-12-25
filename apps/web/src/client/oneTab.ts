import { Effect } from "effect";

/**
 * Runs `work` while no other tab of the browser runs work of the same name. It waits however long
 * the other takes, so the work must end on its own; the browser frees the name when a tab closes.
 */
export const onOneTab = <A, E, R>(name: string, work: Effect.Effect<A, E, R>): Effect.Effect<A, E, R> =>
  Effect.suspend(() => {
    // Without locks (no https) each tab has a database of its own (`localDb.worker.ts`).
    if (!("locks" in navigator)) return work;
    const waiting = new AbortController();
    let release = () => {};
    const held = Effect.callback<void>((resume) => {
      navigator.locks
        .request(name, { signal: waiting.signal }, () =>
          new Promise<void>((resolve) => {
            release = resolve;
            resume(Effect.void);
          }),
        )
        // The browser refuses locks altogether.
        .catch(() => resume(Effect.void));
    });
    return held.pipe(
      Effect.andThen(work),
      Effect.ensuring(
        Effect.sync(() => {
          waiting.abort();
          release();
        }),
      ),
    );
  });
