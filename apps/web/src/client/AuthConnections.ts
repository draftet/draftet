import { Context, Effect, Layer, Schema } from "effect";
import { Api } from "./Api";
import { ServerError, type ClientError } from "./errors";
import {
  AuthenticationSettingsResponse,
  MemberAuthOverview,
  OidcConnection,
  OidcGroupMapping,
  OidcGroupMappingPreview,
  ScimTokenCreated,
  WorkspaceAuthenticationPolicy,
  type OidcConnectionInput,
} from "./schema";

const ConnectionAnswer = Schema.Struct({ connection: OidcConnection });

/** The workspace's single sign-on connections and whether it requires them. */
export class AuthConnections extends Context.Service<AuthConnections, {
  list(workspaceId: string): Effect.Effect<AuthenticationSettingsResponse, ClientError>;
  updatePolicy(workspaceId: string, authenticationPolicy: WorkspaceAuthenticationPolicy): Effect.Effect<WorkspaceAuthenticationPolicy, ClientError>;
  create(workspaceId: string, attrs: { name: string }): Effect.Effect<OidcConnection, ClientError>;
  update(workspaceId: string, id: string, attrs: OidcConnectionInput): Effect.Effect<OidcConnection, ClientError>;
  delete(workspaceId: string, id: string): Effect.Effect<void, ClientError>;
  activate(workspaceId: string, id: string): Effect.Effect<OidcConnection, ClientError>;
  disable(workspaceId: string, id: string): Effect.Effect<OidcConnection, ClientError>;
  /** Starts a sign-in through the connection to test it; its URL. */
  test(workspaceId: string, id: string): Effect.Effect<string, ClientError>;
  createGroupMapping(
    workspaceId: string,
    connectionId: string,
    attrs: { externalGroup: string; groupId: string },
  ): Effect.Effect<OidcGroupMapping, ClientError>;
  deleteGroupMapping(workspaceId: string, connectionId: string, mappingId: string): Effect.Effect<void, ClientError>;
  previewGroupMappings(workspaceId: string, connectionId: string, groups: string[]): Effect.Effect<OidcGroupMappingPreview, ClientError>;
  createScimToken(workspaceId: string, name: string): Effect.Effect<ScimTokenCreated, ClientError>;
  revokeScimToken(workspaceId: string, tokenId: string): Effect.Effect<void, ClientError>;
  memberAuth(workspaceId: string, userId: string): Effect.Effect<MemberAuthOverview, ClientError>;
  unlinkMemberIdentity(workspaceId: string, userId: string, identityId: string): Effect.Effect<number, ClientError>;
  revokeMemberSession(workspaceId: string, userId: string, sessionId: string): Effect.Effect<void, ClientError>;
  revokeAllMemberSessions(workspaceId: string, userId: string, keepCurrent?: boolean): Effect.Effect<number, ClientError>;
}>()("web/client/AuthConnections") {
  static readonly layer = Layer.effect(
    AuthConnections,
    Effect.gen(function* () {
      const api = yield* Api;
      const base = (workspaceId: string) => `/api/workspaces/${encodeURIComponent(workspaceId)}`;
      const connection = (workspaceId: string, id: string) => `${base(workspaceId)}/auth-connections/${encodeURIComponent(id)}`;

      const action = (workspaceId: string, id: string, name: string) =>
        api.json("POST", `${connection(workspaceId, id)}/${name}`, ConnectionAnswer, { failure: "Authentication connection action failed" }).pipe(
          Effect.map((answer) => answer.connection),
          Effect.mapError(explain),
        );

      return AuthConnections.of({
        list: (workspaceId) =>
          api.json("GET", `${base(workspaceId)}/auth-connections`, AuthenticationSettingsResponse, {
            failure: "Failed to load authentication settings",
          }),
        updatePolicy: (workspaceId, authenticationPolicy) =>
          api.json("PATCH", `${base(workspaceId)}/auth-policy`, Schema.Struct({ authenticationPolicy: WorkspaceAuthenticationPolicy }), {
            body: { authenticationPolicy },
            failure: "Failed to update authentication settings",
          }).pipe(Effect.map((answer) => answer.authenticationPolicy), Effect.mapError(explain)),
        create: (workspaceId, attrs) =>
          api.json("POST", `${base(workspaceId)}/auth-connections`, ConnectionAnswer, { body: attrs, failure: "Failed to save authentication connection" }).pipe(
            Effect.map((answer) => answer.connection),
            Effect.mapError(explain),
          ),
        update: (workspaceId, id, attrs) =>
          api.json("PATCH", connection(workspaceId, id), ConnectionAnswer, { body: attrs, failure: "Failed to save authentication connection" }).pipe(
            Effect.map((answer) => answer.connection),
            Effect.mapError(explain),
          ),
        delete: (workspaceId, id) =>
          api.send("DELETE", connection(workspaceId, id), { failure: "Failed to update authentication settings" }).pipe(Effect.mapError(explain)),
        activate: (workspaceId, id) => action(workspaceId, id, "activate"),
        disable: (workspaceId, id) => action(workspaceId, id, "disable"),
        test: (workspaceId, id) =>
          api.json("POST", `${connection(workspaceId, id)}/test`, Schema.Struct({ testUrl: Schema.String }), {
            failure: "Could not start connection test",
          }).pipe(Effect.map((answer) => answer.testUrl), Effect.mapError(explain)),
        createGroupMapping: (workspaceId, connectionId, attrs) =>
          api
            .json("POST", `${connection(workspaceId, connectionId)}/group-mappings`, Schema.Struct({ mapping: OidcGroupMapping }), {
              body: attrs,
              failure: "Failed to add group mapping",
            })
            .pipe(Effect.map((answer) => answer.mapping), Effect.mapError(explain)),
        deleteGroupMapping: (workspaceId, connectionId, mappingId) =>
          api
            .send("DELETE", `${connection(workspaceId, connectionId)}/group-mappings/${encodeURIComponent(mappingId)}`, {
              failure: "Failed to remove group mapping",
            })
            .pipe(Effect.mapError(explain)),
        previewGroupMappings: (workspaceId, connectionId, groups) =>
          api
            .json("POST", `${connection(workspaceId, connectionId)}/group-mappings/preview`, OidcGroupMappingPreview, {
              body: { groups },
              failure: "Failed to preview group mapping",
            })
            .pipe(Effect.mapError(explain)),
        createScimToken: (workspaceId, name) =>
          api
            .json("POST", `${base(workspaceId)}/scim-tokens`, ScimTokenCreated, {
              body: { name },
              failure: "Failed to generate SCIM token",
            })
            .pipe(Effect.mapError(explain)),
        revokeScimToken: (workspaceId, tokenId) =>
          api
            .send("DELETE", `${base(workspaceId)}/scim-tokens/${encodeURIComponent(tokenId)}`, {
              failure: "Failed to revoke SCIM token",
            })
            .pipe(Effect.mapError(explain)),
        memberAuth: (workspaceId, userId) =>
          api
            .json("GET", `${base(workspaceId)}/members/${encodeURIComponent(userId)}/auth`, MemberAuthOverview, {
              failure: "Failed to load member sign-in details",
            })
            .pipe(Effect.mapError(explain)),
        unlinkMemberIdentity: (workspaceId, userId, identityId) =>
          api
            .json(
              "DELETE",
              `${base(workspaceId)}/members/${encodeURIComponent(userId)}/identities/${encodeURIComponent(identityId)}`,
              Schema.Struct({ revokedSessions: Schema.Number }),
              { failure: "Failed to unlink sign-in method" },
            )
            .pipe(Effect.map((answer) => answer.revokedSessions), Effect.mapError(explain)),
        revokeMemberSession: (workspaceId, userId, sessionId) =>
          api
            .send("DELETE", `${base(workspaceId)}/members/${encodeURIComponent(userId)}/sessions/${encodeURIComponent(sessionId)}`, {
              failure: "Failed to revoke session",
            })
            .pipe(Effect.mapError(explain)),
        revokeAllMemberSessions: (workspaceId, userId, keepCurrent = false) =>
          api
            .json(
              "POST",
              `${base(workspaceId)}/members/${encodeURIComponent(userId)}/sessions/revoke-all`,
              Schema.Struct({ revokedCount: Schema.Number }),
              { body: { keepCurrent }, failure: "Failed to revoke sessions" },
            )
            .pipe(Effect.map((answer) => answer.revokedCount), Effect.mapError(explain)),
      });
    }),
  );
}

/** The server's error codes, said for people; field errors as the server sent them. */
function explain<E extends ClientError>(err: E): E | ServerError {
  if (!(err instanceof ServerError)) return err;
  const body = (err.body ?? {}) as { error?: unknown; errors?: unknown };
  const message = typeof body.error === "string" ? formatAuthenticationError(body.error) : body.errors ? JSON.stringify(body.errors) : err.message;
  return new ServerError({ status: err.status, message, code: err.code, body: err.body });
}

function formatAuthenticationError(error: string): string {
  if (error === "active_sso_connection_required") return "Activate at least one SSO connection before requiring SSO.";
  if (error === "last_required_sso_connection") return "You cannot disable or delete the last SSO connection while SSO is required.";
  if (error === "invalid_authentication_policy") return "Choose a valid authentication policy.";
  if (error === "connection_test_required") return "Test this connection successfully before activating it.";
  if (error === "owner_password_required") return "Workspace owners keep password sign-in for emergency recovery.";
  if (error === "last_sign_in_method") return "Cannot remove the user's password until they have an active SSO sign-in linked.";
  if (error === "group_not_found") return "Choose a valid workspace group.";
  if (error === "rate_limited") return "Too many attempts. Wait and try again.";
  return error;
}
