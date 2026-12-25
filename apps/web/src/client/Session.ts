import { Context, Effect, Layer, Semaphore } from "effect";
import { AppState } from "./AppState";
import { LocalDb } from "./LocalDb";
import { Realtime } from "./Realtime";

/** Ends the session the server no longer accepts. */
export class Session extends Context.Service<Session, {
  /**
   * The server rejected `token` (401): if it's still the active session's, the account is removed
   * from this device and the app asks to sign in again (`authentication_session_expired`).
   */
  expire(token: string): Effect.Effect<void>;
}>()("web/client/Session") {
  static readonly layer = Layer.effect(
    Session,
    Effect.gen(function* () {
      const { app } = yield* AppState;
      const localDb = yield* LocalDb;
      const realtime = yield* Realtime;
      // Requests failing together end the session once.
      const once = yield* Semaphore.make(1);

      return Session.of({
        expire: (rejectedToken) =>
          once.withPermit(
            Effect.gen(function* () {
              const state = app.getState();
              if (state.auth.token !== rejectedToken) return;

              const rejectedUserId = state.auth.activeWorkspaceUserId;
              const rejectedWorkspace = state.auth.accounts.find((account) => account.id === rejectedUserId)?.workspace ?? null;
              yield* realtime.disconnect;
              // Signed in here again, the same user gets what wasn't sent yet back.
              if (rejectedUserId) yield* localDb.removeAccount(rejectedUserId, { keepUnsent: true }).pipe(Effect.ignore);

              app.getState().removeActiveAccount();
              window.dispatchEvent(new CustomEvent("authentication_session_expired", { detail: { workspace: rejectedWorkspace } }));
            }),
          ),
      });
    }),
  );
}
