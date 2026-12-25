import { Browser } from "@capacitor/browser";
import type { ClientInfo } from "db-js";
import { Context, Effect, Layer, Schema } from "effect";
import type { Wire } from "protocol-js";
import { Api } from "./Api";
import { AppState } from "./AppState";
import { Refused, type ClientError } from "./errors";
import { LocalDb } from "./LocalDb";
import { ActiveSession, AuthConfigResponse, AuthMethodsResponse, AuthResponse, type AuthMethod } from "./schema";
import { isApp, serverUrl } from "./server";
import { ShownPages } from "./ShownPages";

/** Signing in and out; sessions are workspace-bound, several can be kept on this device. */
export class Auth extends Context.Service<Auth, {
  readonly config: Effect.Effect<AuthConfigResponse, ClientError>;
  methods(workspace: string): Effect.Effect<AuthMethodsResponse, ClientError>;
  startSso(workspace: string, method: AuthMethod): Effect.Effect<void>;
  exchangeSso(code: string): Effect.Effect<void, ClientError>;
  login(workspace: string, email: string, password: string): Effect.Effect<void, ClientError>;
  register(workspaceName: string, workspaceSlug: string, name: string, email: string, password: string): Effect.Effect<void, ClientError>;
  /** The active session's user and workspace, from the server. */
  readonly refreshClientInfo: Effect.Effect<ClientInfo, ClientError>;
  switchAccount(userId: string): Effect.Effect<void, ClientError>;
  /**
   * Signs in with the accounts saved in the local database when the browser's storage has none: a
   * WebView killed right after a change can lose its storage, the database keeps it.
   */
  readonly restoreSaved: Effect.Effect<void>;
  /** Signs out. With `discardUnsent`, what the server doesn't have yet goes too; otherwise it waits here for the same user. */
  logout(options?: { discardUnsent?: boolean }): Effect.Effect<void, ClientError>;
  readonly listSessions: Effect.Effect<readonly ActiveSession[], ClientError>;
  revokeSession(id: string): Effect.Effect<void, ClientError>;
  readonly revokeOtherSessions: Effect.Effect<number, ClientError>;
}>()("web/client/Auth") {
  static readonly layer = Layer.effect(
    Auth,
    Effect.gen(function* () {
      const { app } = yield* AppState;
      const api = yield* Api;
      const localDb = yield* LocalDb;
      const shownPages = yield* ShownPages;

      const save = (body: Wire<typeof AuthResponse>, token: string) =>
        Effect.gen(function* () {
          const info: ClientInfo = { activeWorkspaceUserId: body.workspaceUser.id, workspaceUser: body.workspaceUser, workspace: body.workspace };
          yield* localDb.saveClientInfo(info, token);
          app.getState().setClientInfo(info, token);
          return info;
        });

      const signIn = (path: string, body: object, failure: string) =>
        Effect.gen(function* () {
          const response = yield* api.json("POST", path, Schema.Struct({ ...AuthResponse.fields, token: Schema.String }), {
            body,
            failure,
            authenticated: false,
          });
          yield* save(response, response.token);
        });

      return Auth.of({
        config: api.json("GET", "/api/auth/config", AuthConfigResponse, {
          failure: "Failed to load server configuration",
          authenticated: false,
        }),
        methods: (workspace) =>
          api.json("GET", `/api/auth/${encodeURIComponent(workspace)}/methods`, AuthMethodsResponse, {
            failure: "Failed to load sign-in methods",
            authenticated: false,
          }),
        startSso: (workspace, method) =>
          Effect.sync(() => {
            const url = `${serverUrl()}/auth/oidc/${encodeURIComponent(workspace)}/${encodeURIComponent(method.id)}`;
            // The app signs in in the system's browser, which hands the code back through the app's
            // URL scheme (main.tsx).
            if (isApp) {
              void Browser.open({ url: `${url}?client=mobile` });
            } else {
              const returnTo = `${window.location.pathname}${window.location.search}`;
              const withReturn =
                returnTo && returnTo !== "/" && returnTo.startsWith("/") && !returnTo.startsWith("//")
                  ? `${url}?return_to=${encodeURIComponent(returnTo)}`
                  : url;
              window.location.assign(withReturn);
            }
          }),
        exchangeSso: (code) => signIn("/api/auth/sso/exchange", { code }, "Single sign-on failed"),
        login: (workspace, email, password) => signIn("/api/auth/login", { workspace, email, password }, "Login failed"),
        register: (workspaceName, workspaceSlug, name, email, password) =>
          signIn("/api/auth/register", { workspaceName, workspaceSlug, name, email, password }, "Registration failed"),
        refreshClientInfo: Effect.gen(function* () {
          const token = app.getState().auth.token;
          if (!token) return yield* new Refused({ message: "No active account" });
          const body = yield* api.json("GET", "/api/auth/me", AuthResponse, { failure: "Failed to load account" });
          return yield* save(body, token);
        }),
        restoreSaved: Effect.gen(function* () {
          if (app.getState().auth.token) return;
          const saved = yield* localDb.loadAccounts();
          if (saved.length === 0) return;
          const accounts = saved.map(({ active: _active, ...account }) => account);
          app.getState().restoreAccounts(accounts, saved.find((account) => account.active)?.id ?? null);
        }).pipe(Effect.ignore),
        switchAccount: (userId) =>
          Effect.gen(function* () {
            yield* shownPages.forget;
            yield* localDb.setActiveAccount(userId);
            app.getState().setActiveAccount(userId);
          }),
        logout: ({ discardUnsent = false } = {}) => Effect.gen(function* () {
          yield* shownPages.forget;
          const activeWorkspaceUserId = app.getState().auth.activeWorkspaceUserId;
          const answer = yield* api
            .json(
              "POST",
              "/api/auth/logout",
              Schema.Struct({ logoutUrl: Schema.optional(Schema.NullOr(Schema.String)) }),
              { failure: "Failed to sign out" },
            )
            .pipe(Effect.catch(() => Effect.succeed({ logoutUrl: null as string | null })));
          if (activeWorkspaceUserId) yield* localDb.removeAccount(activeWorkspaceUserId, { keepUnsent: !discardUnsent });
          app.getState().removeActiveAccount();
          const nextActiveUserId = app.getState().auth.activeWorkspaceUserId;
          if (nextActiveUserId) yield* localDb.setActiveAccount(nextActiveUserId);
          const logoutUrl = answer.logoutUrl;
          if (logoutUrl && isSafeLogoutUrl(logoutUrl)) {
            if (isApp) {
              void Browser.open({ url: logoutUrl });
            } else {
              window.location.assign(logoutUrl);
            }
          }
        }),
        listSessions: api
          .json("GET", "/api/auth/sessions", Schema.Struct({ sessions: Schema.Array(ActiveSession) }), {
            failure: "Failed to load active sessions",
          })
          .pipe(Effect.map((answer) => answer.sessions)),
        revokeSession: (id) =>
          api.send("DELETE", `/api/auth/sessions/${encodeURIComponent(id)}`, {
            failure: "Failed to revoke session",
          }),
        revokeOtherSessions: api
          .json("POST", "/api/auth/sessions/revoke-others", Schema.Struct({ revokedCount: Schema.Number }), {
            failure: "Failed to revoke other sessions",
          })
          .pipe(Effect.map((answer) => answer.revokedCount)),
      });
    }),
  );
}

function isSafeLogoutUrl(url: string): boolean {
  try {
    const parsed = new URL(url);
    if (parsed.protocol === "https:") return true;
    return parsed.protocol === "http:" && (parsed.hostname === "localhost" || parsed.hostname === "127.0.0.1");
  } catch {
    return false;
  }
}
