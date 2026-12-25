/// <reference lib="webworker" />
import sqlite3InitModule, { type Database } from "@sqlite.org/sqlite-wasm";
import { Effect, Schedule } from "effect";
import { createLocalStore, type LocalStore, type SqlDatabase, type SqlValue } from "./localStore";
import { registerTableQueryFunctions } from "./tableQuery.mjs";

/**
 * Runs the local store (`localStore.ts`) for its tab. The database lives in OPFS (the
 * "opfs-sahpool" VFS), which only one worker of the origin can open at a time: the worker
 * holding the `local-db` lock owns it and answers the other tabs' calls, which reach it over a
 * BroadcastChannel. When the owner's tab closes, the next worker gets the lock, opens the
 * database and asks for the calls still waiting again.
 *
 * Without OPFS or Web Locks (an insecure context) each tab gets a database in memory, so the app
 * works online but keeps nothing.
 */

// Each call is for the account signed in on the calling tab: it reads and writes that user's rows.
type Call = { id: number; user: string; method: string; args: unknown[] };
type Reply = { id: number; result?: unknown; error?: string };
type ChannelMessage =
  | { type: "call"; key: string; user: string; method: string; args: unknown[] }
  | { type: "reply"; key: string; result?: unknown; error?: string }
  | { type: "owner" };
type Sqlite3 = Awaited<ReturnType<typeof sqlite3InitModule>>;

const worker = self as unknown as DedicatedWorkerGlobalScope;
const channel = new BroadcastChannel("local-db");
const workerId = crypto.getRandomValues(new Uint32Array(2)).join("-");

let store: LocalStore | null = null;
let nextKey = 0;
// The database couldn't be opened, and no other tab has it.
let broken: string | null = null;
// Calls sent to the owner and not answered yet, by key.
const forwarded = new Map<string, Call>();

worker.onmessage = (event: MessageEvent<Call>) => {
  const call = event.data;
  if (store) {
    answer(store, call);
    return;
  }
  if (broken !== null) {
    worker.postMessage({ id: call.id, error: broken } satisfies Reply);
    return;
  }
  const key = `${workerId}:${nextKey++}`;
  forwarded.set(key, call);
  channel.postMessage({ type: "call", key, user: call.user, method: call.method, args: call.args } satisfies ChannelMessage);
};

channel.onmessage = (event: MessageEvent<ChannelMessage>) => {
  const message = event.data;
  if (message.type === "call") {
    if (!store) return;
    void Effect.runPromise(run(store, message.user, message.method, message.args)).then((reply) =>
      channel.postMessage({ type: "reply", key: message.key, ...reply } satisfies ChannelMessage),
    );
  } else if (message.type === "reply") {
    const call = forwarded.get(message.key);
    if (!call) return;
    forwarded.delete(message.key);
    worker.postMessage({ id: call.id, result: message.result, error: message.error } satisfies Reply);
  } else if (message.type === "owner" && !store) {
    broken = null;
    // A new owner: the calls the last one didn't answer go to it.
    for (const [key, call] of forwarded) {
      channel.postMessage({ type: "call", key, user: call.user, method: call.method, args: call.args } satisfies ChannelMessage);
    }
  }
};

const run = (opened: LocalStore, user: string, method: string, args: unknown[]): Effect.Effect<Omit<Reply, "id">> =>
  Effect.tryPromise({
    try: () => {
      const target = opened.forUser(user);
      const fn = (target as unknown as Record<string, (...values: unknown[]) => Promise<unknown>>)[method];
      if (typeof fn !== "function") throw new Error(`Unknown local store method ${method}`);
      return fn.apply(target, args);
    },
    catch: (err) => (err instanceof Error ? err.message : String(err)),
  }).pipe(
    Effect.map((result) => ({ result })),
    Effect.catch((error) => Effect.succeed({ error })),
  );

function answer(opened: LocalStore, call: Call): void {
  void Effect.runPromise(run(opened, call.user, call.method, call.args)).then((reply) => worker.postMessage({ id: call.id, ...reply } satisfies Reply));
}

/** Answers the calls that came in before this worker owned the database itself. */
const serve = (db: Database, sqlite3: Sqlite3, persistent: boolean) =>
  Effect.sync(() => {
    registerTableQueryFunctions(sqlite3, db);
    const opened = createLocalStore(adapter(db), { persistent });
    store = opened;
    const waiting = [...forwarded.values()];
    forwarded.clear();
    for (const call of waiting) answer(opened, call);
  });

// The last owner's handles can take a moment to be released after its tab closed.
const installPool = (sqlite3: Sqlite3) =>
  Effect.suspend(() => {
    let attempt = 0;
    return Effect.tryPromise(() =>
      sqlite3.installOpfsSAHPoolVfs({
        name: "local-db",
        preserveOnInitFailure: true,
        ...(attempt++ > 0 ? { forceReinitIfPreviouslyFailed: true } : {}),
      } as Parameters<typeof sqlite3.installOpfsSAHPoolVfs>[0]),
    ).pipe(Effect.retry({ times: 20, schedule: Schedule.spaced("500 millis") }));
  });

/** Holds the `local-db` lock for as long as this worker lives: the browser releases it when the tab closes. */
const holdLock = <A, E>(owned: Effect.Effect<A, E>) =>
  Effect.callback<never, E>((resume) => {
    void navigator.locks.request("local-db", () =>
      Effect.runPromise(Effect.exit(owned)).then((exit) => {
        // Another tab may manage to open it.
        if (exit._tag === "Failure") return resume(Effect.failCause(exit.cause));
        return new Promise(() => undefined);
      }),
    );
  });

const own = Effect.gen(function* () {
  const sqlite3 = yield* Effect.promise(() => sqlite3InitModule());
  const opfs = typeof navigator.storage?.getDirectory === "function" && "locks" in navigator;
  if (!opfs) return yield* serve(new sqlite3.oo1.DB(":memory:", "c"), sqlite3, false);

  return yield* holdLock(
    Effect.gen(function* () {
      const pool = yield* installPool(sqlite3);
      const db = new pool.OpfsSAHPoolDb("/local.sqlite3");
      // Each sync of an OPFS file is slow: commits keep their journal file and sync once instead
      // of at every step. A crash of the tab loses nothing; one of the system, at most the last
      // commits.
      // A larger page cache too: a table's copy writes to its indexes all over. Temporary data
      // (sorting a large table's rows into an index) stays in memory: the pool has no files for it.
      db.exec("PRAGMA journal_mode = TRUNCATE; PRAGMA synchronous = NORMAL; PRAGMA cache_size = -32768; PRAGMA temp_store = MEMORY;");
      yield* serve(db, sqlite3, true);
      channel.postMessage({ type: "owner" } satisfies ChannelMessage);
    }),
  );
});

function adapter(db: Database): SqlDatabase {
  const bind = (params?: SqlValue[]) => (params && params.length > 0 ? (params as never) : undefined);
  return {
    run(sql, params) {
      db.exec({ sql, bind: bind(params) });
    },
    exec(sql, params) {
      const resultRows: SqlValue[][] = [];
      const columnNames: string[] = [];
      db.exec({ sql, bind: bind(params), rowMode: "array", resultRows: resultRows as never, columnNames });
      return columnNames.length > 0 ? [{ columns: columnNames, values: resultRows }] : [];
    },
  };
}

Effect.runFork(
  own.pipe(
    Effect.tapCause((cause) => Effect.logError("The local database could not be opened", cause)),
    // Whoever saves something must hear that it isn't: calls fail instead of waiting forever.
    Effect.catchCause(() =>
      Effect.sync(() => {
        broken = "This device's storage couldn't be opened";
        for (const call of forwarded.values()) worker.postMessage({ id: call.id, error: broken } satisfies Reply);
        forwarded.clear();
      }),
    ),
  ),
);
