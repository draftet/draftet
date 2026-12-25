import type { UnsentCall } from "db-js";
import { Context, Effect, Layer, Schedule, Schema, Semaphore } from "effect";
import { AppState } from "./AppState";
import { errorMessage, isConnectionError, ServerError, type ClientError } from "./errors";
import { LocalDb } from "./LocalDb";
import { onOneTab } from "./oneTab";
import { Realtime } from "./Realtime";
import { Stuck } from "./stuck";
import { Unsent } from "./Unsent";

const FunctionResult = Schema.Struct({ result: Schema.Unknown });

/** What a mutation sent later resolves with: its result isn't known yet. */
export type QueuedResult = { queued: true };

/**
 * Calls of apps' mutations and actions. What was entered into one is stored on this device until
 * the server has answered: a call that fails is listed with the unsaved changes (`Unsent`).
 */
export class AppCalls extends Context.Service<AppCalls, {
  /**
   * Runs a mutation. Sent again while the connection is down, with the same id: one that
   * committed before its answer was lost answers what it returned, instead of running again.
   * With `offline`, one that can't be sent now is sent when the device reconnects.
   */
  mutate(appId: string, name: string, args: unknown, embedBlockId?: string, options?: { offline?: boolean }): Effect.Effect<unknown, ClientError>;
  /** Runs an action, once: it may do things outside the workspace, so it's never sent again on its own. */
  action(appId: string, name: string, args: unknown, embedBlockId?: string): Effect.Effect<unknown, ClientError>;
  /** Sends the calls waiting for the connection, each app's in order. */
  sendQueued(workspaceId: string): Effect.Effect<void, ClientError>;
  /** Sends a mutation that failed again, as the same call. */
  retry(call: UnsentCall): Effect.Effect<void, ClientError>;
}>()("web/client/AppCalls") {
  static readonly layer = Layer.effect(
    AppCalls,
    Effect.gen(function* () {
      const { app } = yield* AppState;
      const localDb = yield* LocalDb;
      const realtime = yield* Realtime;
      const unsent = yield* Unsent;
      const queues = new Map<string, Semaphore.Semaphore>();
      const stuck = new Stuck();

      const send = (call: UnsentCall) =>
        realtime.request(
          call.kind === "mutation" ? "fn:mutation" : "fn:action",
          {
            appId: call.appId,
            name: call.name,
            args: call.args,
            ...(call.embedBlockId ? { embedBlockId: call.embedBlockId } : {}),
            ...(call.kind === "mutation" ? { requestId: call.requestId } : {}),
          },
          FunctionResult,
          { timeoutMs: 60_000, joinTimeoutMs: 30_000 },
        );

      const newCall = (kind: UnsentCall["kind"], appId: string, name: string, args: unknown, embedBlockId?: string): UnsentCall => ({
        requestId: crypto.randomUUID(),
        workspaceId: app.getState().auth.workspaceId ?? "",
        appId,
        embedBlockId: embedBlockId ?? null,
        kind,
        name,
        args: args ?? {},
        status: "sending",
        lastError: null,
        createdAt: new Date().toISOString(),
      });

      /** Shows what was written; not waited for where others wait: the answer can take until the device reconnects. */
      const showWritten = Effect.forkDetach(realtime.syncLiveQueries);

      /** Sends the call with it stored; it stays, listed, when that fails. */
      const sendStored = (call: UnsentCall, sending: Effect.Effect<{ readonly result: unknown }, ClientError>) =>
        Effect.gen(function* () {
          // Without room to store it, it's still sent.
          yield* localDb.saveCall(call).pipe(Effect.ignore);
          const reply = yield* sending.pipe(
            Effect.tapError((err) => localDb.updateCall(call.requestId, "failed", errorMessage(err)).pipe(Effect.andThen(unsent.refresh), Effect.ignore)),
          );
          yield* localDb.dropCall(call.requestId).pipe(Effect.ignore);
          return reply;
        });

      /** An app's calls go one after another; those of others don't wait for them. */
      const sendQueuedOf = (workspaceId: string, appId: string) =>
        Effect.gen(function* () {
          const waiting = localDb.queuedCalls(workspaceId).pipe(Effect.map((calls) => calls.filter((call) => call.appId === appId)));
          if ((yield* waiting).length === 0) return;
          let queue = queues.get(appId);
          if (!queue) queues.set(appId, (queue = yield* Semaphore.make(1)));
          yield* queue.withPermit(
            onOneTab(
              `calls:${app.getState().auth.actorId}:${appId}`,
              Effect.gen(function* () {
                for (const call of yield* waiting) {
                  const failed = yield* send(call).pipe(
                    Effect.as(null),
                    // Out of reach, signed out or too many at once: it waits, and those after it.
                    Effect.catchIf((err) => !isTemporary(err) || givesUpOn(call, err), (err) => Effect.succeed(errorMessage(err))),
                  );
                  if (failed === null) yield* localDb.dropCall(call.requestId);
                  else {
                    yield* localDb.updateCall(call.requestId, "failed", failed);
                    app.getState().showNotice("Something you entered in an app offline couldn't be saved.", { unsaved: true });
                  }
                }
              }).pipe(Effect.ensuring(unsent.refresh)),
            ),
          );
          yield* showWritten;
        });

      const givesUpOn = (call: UnsentCall, err: ClientError) =>
        app.getState().sync.connection !== "offline" && !(err instanceof ServerError && err.status === 401) && stuck.failed(call.requestId);

      return AppCalls.of({
        mutate: (appId, name, args, embedBlockId, { offline = false } = {}) =>
          Effect.gen(function* () {
            const call = newCall("mutation", appId, name, args, embedBlockId);
            const queueIt = localDb.saveCall({ ...call, status: "queued" }).pipe(
              Effect.andThen(unsent.refresh),
              Effect.as({ queued: true } satisfies QueuedResult),
            );
            if (offline && app.getState().sync.connection === "offline") return yield* queueIt;
            // Those entered before it go first.
            const sent = sendQueuedOf(call.workspaceId, appId).pipe(
              Effect.catchTag("LocalDbError", () => Effect.void),
              Effect.andThen(send(call)),
              Effect.retry({ times: offline ? 1 : 5, schedule: Schedule.spaced("2 seconds"), while: isConnectionError }),
            );
            // Resolves once the live queries show what it wrote.
            const shown = (reply: { readonly result: unknown }) => realtime.syncLiveQueries.pipe(Effect.as(reply.result));
            if (!offline) return yield* (hasInput(args) ? sendStored(call, sent) : sent).pipe(Effect.flatMap(shown));
            return yield* localDb.saveCall(call).pipe(
              Effect.ignore,
              Effect.andThen(sent),
              Effect.tap(() => localDb.dropCall(call.requestId).pipe(Effect.ignore)),
              Effect.matchEffect({
                onSuccess: shown,
                onFailure: (err): Effect.Effect<unknown, ClientError> =>
                  isTemporary(err)
                    ? queueIt
                    : localDb
                        .updateCall(call.requestId, "failed", errorMessage(err))
                        .pipe(Effect.andThen(unsent.refresh), Effect.ignore, Effect.andThen(Effect.fail(err))),
              }),
            );
          }),
        action: (appId, name, args, embedBlockId) => {
          const call = newCall("action", appId, name, args, embedBlockId);
          return (hasInput(args) ? sendStored(call, send(call)) : send(call)).pipe(
            Effect.flatMap((reply) => realtime.syncLiveQueries.pipe(Effect.as(reply.result))),
          );
        },
        sendQueued: (workspaceId) =>
          localDb.queuedCalls(workspaceId).pipe(
            Effect.flatMap((calls) =>
              Effect.forEach([...new Set(calls.map((call) => call.appId))], (appId) => sendQueuedOf(workspaceId, appId).pipe(Effect.ignore), {
                concurrency: 4,
                discard: true,
              }),
            ),
          ),
        retry: (call) =>
          sendStored({ ...call, status: "sending", lastError: null }, send(call)).pipe(Effect.andThen(unsent.refresh), Effect.andThen(showWritten), Effect.asVoid),
      });
    }),
  );
}

/** The call may go through later as it is. */
function isTemporary(err: unknown): boolean {
  return isConnectionError(err) || (err instanceof ServerError && [401, 408, 429].includes(err.status));
}

/** Whether a call has anything in it that could be lost. */
function hasInput(args: unknown): boolean {
  return typeof args === "object" && args !== null && Object.keys(args).length > 0;
}
