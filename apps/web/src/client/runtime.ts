import { Cause, Effect, Exit, Fiber, Layer, ManagedRuntime, Scope, type Context } from "effect";
import { Access } from "./Access";
import { Agents } from "./Agents";
import { AppCalls } from "./AppCalls";
import { Api } from "./Api";
import { AppState } from "./AppState";
import { Auth } from "./Auth";
import { AuthConnections } from "./AuthConnections";
import { Colors } from "./Colors";
import { Emojis, Files, People } from "./Files";
import { Branches, History } from "./History";
import { Themes } from "./Themes";
import { Usage } from "./Usage";
import { KeptPages } from "./KeptPages";
import { LocalDb } from "./LocalDb";
import { Pages } from "./Pages";
import { PageSync } from "./PageSync";
import { Permissions } from "./Permissions";
import { Realtime } from "./Realtime";
import { Search } from "./Search";
import { ServerWork } from "./ServerWork";
import { Session } from "./Session";
import { ShownPages } from "./ShownPages";
import { Sidebar } from "./Sidebar";
import { Sync } from "./Sync";
import { Tables } from "./Tables";
import { TableSync } from "./TableSync";
import { Tasks } from "./Tasks";
import { Trash } from "./Trash";
import { Notifications } from "./Notifications";
import { Unsent } from "./Unsent";

const Connection = Session.layer.pipe(
  Layer.provideMerge(Realtime.layer),
  Layer.provideMerge(Layer.mergeAll(LocalDb.layer, ServerWork.layer).pipe(Layer.provideMerge(AppState.layer))),
);
const Storage = Layer.mergeAll(Access.layer, ShownPages.layer, TableSync.layer).pipe(
  Layer.provideMerge(Api.layer),
  Layer.provideMerge(Connection),
);
const Core = Sync.layer.pipe(
  Layer.provideMerge(Layer.mergeAll(KeptPages.layer, Auth.layer, Sidebar.layer, AppCalls.layer.pipe(Layer.provideMerge(Unsent.layer)))),
  Layer.provideMerge(Storage),
);
const ClientLayer = Layer.mergeAll(Agents.layer, Tasks.layer, Permissions.layer, AuthConnections.layer, History.layer, Branches.layer, Files.layer, People.layer, Emojis.layer, Themes.layer, Colors.layer, Usage.layer, Search.layer, Trash.layer, Notifications.layer).pipe(
  Layer.provideMerge(Layer.mergeAll(PageSync.layer, Pages.layer, Tables.layer)),
  Layer.provideMerge(Core),
);

export type ClientServices = Layer.Success<typeof ClientLayer>;

/** The client's services, for the UI to run them (`services.ts`). */
export const runtime = ManagedRuntime.make(ClientLayer);

/** Runs `effect`; the promise rejects with its error, as the UI catches them. */
export function run<A, E>(effect: Effect.Effect<A, E, ClientServices>, signal?: AbortSignal): Promise<A> {
  return runtime.runPromiseExit(effect, { signal }).then((exit) => {
    if (Exit.isSuccess(exit)) return exit.value;
    throw Cause.squash(exit.cause);
  });
}

/** Runs `effect` in the background until the returned function stops it, closing its scope. */
export function runScoped<E>(effect: Effect.Effect<unknown, E, ClientServices | Scope.Scope>, onError?: (err: unknown) => void): () => void {
  const fiber = runtime.runFork(
    Effect.scoped(Effect.andThen(effect, Effect.never)).pipe(
      Effect.catchCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : Effect.sync(() => onError?.(Cause.squash(cause))))),
    ),
  );
  return () => void runtime.runFork(Fiber.interrupt(fiber));
}

type Promised<Shape> = {
  readonly [Key in keyof Shape]: Shape[Key] extends (...args: infer Args) => Effect.Effect<infer A, infer _E, infer _R>
    ? (...args: Args) => Promise<A>
    : Shape[Key] extends Effect.Effect<infer A, infer _E, infer _R>
      ? () => Promise<A>
      : never;
};

/** A service for the UI: each method runs its effect and resolves with the result. */
export function promised<Identifier extends ClientServices, Shape>(service: Context.Service<Identifier, Shape>): Promised<Shape> {
  return new Proxy({} as Promised<Shape>, {
    get: (_target, key) =>
      typeof key !== "string"
        ? undefined
        : (...args: unknown[]) =>
            run(
              service.use((instance) => {
                const member = (instance as Record<string, unknown>)[key];
                return Effect.isEffect(member)
                  ? (member as Effect.Effect<unknown, unknown>)
                  : (member as (...values: unknown[]) => Effect.Effect<unknown, unknown>)(...args);
              }),
            ),
  });
}
