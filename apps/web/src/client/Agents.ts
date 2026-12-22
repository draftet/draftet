import { Context, Effect, Layer, Schema } from "effect";
import { Api } from "./Api";
import type { ClientError } from "./errors";
import {
  Agent,
  AgentAccessMode,
  AgentAccessSummary,
  AgentConnection,
  AgentSession,
  AgentSessionDetail,
  AgentSessionShares,
  AgentTrigger,
  AgentTriggerKind,
  OAuthClientInfo,
} from "./schema";

export type FollowUpMode = "queue" | "steer";

/** What the authorization page sends to let a program act as an agent (`BackendWeb.OAuthController`). */
export type OAuthAuthorization = {
  client_id: string;
  redirect_uri: string;
  code_challenge: string;
  code_challenge_method: string;
  state?: string;
  accessMode?: AgentAccessMode;
} & ({ agentId: string } | { agentName: string });

/**
 * Agents and their sessions (`BackendWeb.AgentController`). Agents come from programs connecting
 * as them through OAuth.
 */
export class Agents extends Context.Service<Agents, {
  list(): Effect.Effect<Agent[], ClientError>;
  /** The sessions the user can see, newest first; narrowed to an agent or a page. */
  sessions(filter: { agentId?: string; pageId?: string }): Effect.Effect<AgentSession[], ClientError>;
  /**
   * Starts a session with `prompt` as the first message; about a page with `pageId`, the blocks
   * pointed at and `mode` (suggest by default).
   */
  start(values: { agentId: string; prompt: string; pageId?: string; blockIds?: string[]; mode?: AgentSession["mode"]; visibility?: AgentSession["visibility"] }): Effect.Effect<AgentSession, ClientError>;
  update(agentId: string, values: { description?: string; instructions?: string; accessMode?: AgentAccessMode }): Effect.Effect<Agent, ClientError>;
  connections(agentId: string): Effect.Effect<AgentConnection[], ClientError>;
  access(agentId: string): Effect.Effect<AgentAccessSummary, ClientError>;
  grantAccess(
    agentId: string,
    values: { groupId?: string; scopeType?: "resource" | "space"; scopeId?: string; role?: "viewer" | "editor"; roleId?: string },
  ): Effect.Effect<AgentAccessSummary, ClientError>;
  revokeAccess(agentId: string, values: { groupId?: string; bindingId?: string }): Effect.Effect<AgentAccessSummary, ClientError>;
  triggers(agentId: string): Effect.Effect<AgentTrigger[], ClientError>;
  createTrigger(
    agentId: string,
    values: { kind: AgentTriggerKind; tableId: string; fieldId?: string | null; matchValue?: string | null; promptTemplate: string; enabled?: boolean; ignoreAgents?: boolean },
  ): Effect.Effect<AgentTrigger, ClientError>;
  updateTrigger(
    agentId: string,
    triggerId: string,
    values: { enabled?: boolean; ignoreAgents?: boolean; promptTemplate?: string; matchValue?: string | null; fieldId?: string | null },
  ): Effect.Effect<AgentTrigger, ClientError>;
  deleteTrigger(agentId: string, triggerId: string): Effect.Effect<void, ClientError>;
  /** Ends a program's access as the agent; its socket closes at once. */
  revokeConnection(agentId: string, connectionId: string): Effect.Effect<void, ClientError>;
  /** The program asking for authorization, when `redirectUri` is one of its own. */
  oauthClient(clientId: string, redirectUri: string): Effect.Effect<OAuthClientInfo, ClientError>;
  /** Lets the program act as the agent: answers where to send the browser back to. */
  authorize(values: OAuthAuthorization): Effect.Effect<string, ClientError>;
  get(sessionId: string): Effect.Effect<AgentSessionDetail, ClientError>;
  send(sessionId: string, text: string, mode: FollowUpMode): Effect.Effect<void, ClientError>;
  respond(sessionId: string, activityId: string, optionId: string): Effect.Effect<void, ClientError>;
  stop(sessionId: string): Effect.Effect<void, ClientError>;
  finish(sessionId: string): Effect.Effect<void, ClientError>;
  /** Removes a message the agent hasn't taken yet: the author's own, or any with full access. */
  removeMessage(sessionId: string, activityId: string): Effect.Effect<void, ClientError>;
  /** The owner lets a held message go to the agent, or cancels it. */
  review(sessionId: string, activityId: string, approve: boolean): Effect.Effect<void, ClientError>;
  shares(sessionId: string): Effect.Effect<AgentSessionShares, ClientError>;
  /** The HTML of a page the agent showed in the session. */
  html(sessionId: string, activityId: string): Effect.Effect<string, ClientError>;
  share(sessionId: string, values: { principalType: "user" | "group"; principalId: string; level: "view" | "interact" | "full" }): Effect.Effect<AgentSessionShares, ClientError>;
  unshare(sessionId: string, shareId: string): Effect.Effect<AgentSessionShares, ClientError>;
  /** The owner makes a session not on a page `team` or `private`. */
  setVisibility(sessionId: string, visibility: AgentSession["visibility"]): Effect.Effect<AgentSessionShares, ClientError>;
}>()("web/client/Agents") {
  static readonly layer = Layer.effect(
    Agents,
    Effect.gen(function* () {
      const api = yield* Api;
      const session = (id: string) => `/api/agent-sessions/${encodeURIComponent(id)}`;
      const agent = (id: string) => `/api/agents/${encodeURIComponent(id)}`;
      const agentAnswer = Schema.Struct({ agent: Agent });
      return Agents.of({
        list: () =>
          api.json("GET", "/api/agents", Schema.Struct({ agents: Schema.Array(Agent) }), { failure: "Failed to load agents" }).pipe(
            Effect.map((answer) => [...answer.agents]),
          ),
        sessions: (filter) =>
          api.json("GET", "/api/agent-sessions", Schema.Struct({ sessions: Schema.Array(AgentSession) }), {
            query: { agentId: filter.agentId, pageId: filter.pageId },
            failure: "Failed to load sessions",
          }).pipe(Effect.map((answer) => [...answer.sessions])),
        start: (values) =>
          api.json("POST", "/api/agent-sessions", Schema.Struct({ session: AgentSession }), { body: values, failure: "Failed to start the session" }).pipe(
            Effect.map((answer) => answer.session),
          ),
        update: (agentId, values) =>
          api.json("PATCH", agent(agentId), agentAnswer, { body: values, failure: "Failed to save the agent" }).pipe(
            Effect.map((answer) => answer.agent),
          ),
        connections: (agentId) =>
          api.json("GET", `${agent(agentId)}/connections`, Schema.Struct({ connections: Schema.Array(AgentConnection) }), {
            failure: "Failed to load the connections",
          }).pipe(Effect.map((answer) => [...answer.connections])),
        access: (agentId) =>
          api.json("GET", `${agent(agentId)}/access`, AgentAccessSummary, {
            failure: "Failed to load the access",
          }),
        grantAccess: (agentId, values) =>
          api.json("POST", `${agent(agentId)}/access`, AgentAccessSummary, {
            body: values,
            failure: "Failed to grant access",
          }),
        revokeAccess: (agentId, values) =>
          api.json("DELETE", `${agent(agentId)}/access`, AgentAccessSummary, {
            body: values,
            failure: "Failed to revoke access",
          }),
        triggers: (agentId) =>
          api.json("GET", `${agent(agentId)}/triggers`, Schema.Struct({ triggers: Schema.Array(AgentTrigger) }), {
            failure: "Failed to load triggers",
          }).pipe(Effect.map((answer) => [...answer.triggers])),
        createTrigger: (agentId, values) =>
          api.json("POST", `${agent(agentId)}/triggers`, Schema.Struct({ trigger: AgentTrigger }), {
            body: values,
            failure: "Failed to create trigger",
          }).pipe(Effect.map((answer) => answer.trigger)),
        updateTrigger: (agentId, triggerId, values) =>
          api.json("PATCH", `${agent(agentId)}/triggers/${encodeURIComponent(triggerId)}`, Schema.Struct({ trigger: AgentTrigger }), {
            body: values,
            failure: "Failed to update trigger",
          }).pipe(Effect.map((answer) => answer.trigger)),
        deleteTrigger: (agentId, triggerId) =>
          api.send("DELETE", `${agent(agentId)}/triggers/${encodeURIComponent(triggerId)}`, {
            failure: "Failed to delete trigger",
          }),
        revokeConnection: (agentId, connectionId) =>
          api.send("DELETE", `${agent(agentId)}/connections/${encodeURIComponent(connectionId)}`, { failure: "Failed to revoke" }),
        oauthClient: (clientId, redirectUri) =>
          api.json("GET", `/api/oauth/clients/${encodeURIComponent(clientId)}`, Schema.Struct({ client: OAuthClientInfo }), {
            query: { redirect_uri: redirectUri },
            failure: "This program isn't registered with n",
          }).pipe(Effect.map((answer) => answer.client)),
        authorize: (values) =>
          api.json("POST", "/api/oauth/authorize", Schema.Struct({ redirectTo: Schema.String }), { body: values, failure: "Failed to connect the agent" }).pipe(
            Effect.map((answer) => answer.redirectTo),
          ),
        get: (id) => api.json("GET", session(id), AgentSessionDetail, { failure: "Failed to load the session" }),
        send: (id, text, mode) => api.send("POST", `${session(id)}/messages`, { body: { text, mode }, failure: "Failed to send the message" }),
        respond: (id, activityId, optionId) =>
          api.send("POST", `${session(id)}/respond`, { body: { activityId, optionId }, failure: "Failed to answer" }),
        stop: (id) => api.send("POST", `${session(id)}/stop`, { failure: "Failed to stop the agent" }),
        finish: (id) => api.send("POST", `${session(id)}/finish`, { failure: "Failed to finish the session" }),
        removeMessage: (id, activityId) =>
          api.send("DELETE", `${session(id)}/messages/${encodeURIComponent(activityId)}`, { failure: "Failed to remove the message" }),
        review: (id, activityId, approve) =>
          api.send("POST", `${session(id)}/review`, { body: { activityId, approve }, failure: "Failed to answer" }),
        html: (id, activityId) =>
          api
            .json("GET", `${session(id)}/html/${encodeURIComponent(activityId)}`, Schema.Struct({ html: Schema.String }), { failure: "Failed to load the page" })
            .pipe(Effect.map((answer) => answer.html)),
        shares: (id) => api.json("GET", `${session(id)}/shares`, AgentSessionShares, { failure: "Failed to load the sharing" }),
        share: (id, values) => api.json("POST", `${session(id)}/shares`, AgentSessionShares, { body: values, failure: "Failed to share" }),
        unshare: (id, shareId) =>
          api.json("DELETE", `${session(id)}/shares/${encodeURIComponent(shareId)}`, AgentSessionShares, { failure: "Failed to remove" }),
        setVisibility: (id, visibility) =>
          api.json("POST", `${session(id)}/visibility`, AgentSessionShares, { body: { visibility }, failure: "Failed to change who sees it" }),
      });
    }),
  );
}
