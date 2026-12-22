// The runner's connection to Draftet: its tokens, the agent socket that
// brings its events and takes its writes, the REST API, and a local MCP proxy that ACP agents
// reach Draftet's tools through with the runner's current token.
import { createServer } from "node:http";
import { randomBytes } from "node:crypto";
import { Socket } from "phoenix";
import { refresh } from "./oauth.mjs";
import { writeConfig } from "./config.mjs";

const REFRESH_BEFORE_MS = 5 * 60 * 1000;
const RETRY_MAX_MS = 30_000;

/** Draftet answered the write with an error (`code`): sending it again changes nothing. */
export class Rejected extends Error {
  constructor(event, code, retried) {
    super(`${event}: ${code}`);
    this.code = code;
    this.retried = retried;
  }
}

export class DraftetClient {
  constructor(profile, config, log) {
    this.profile = profile;
    this.config = config;
    this.log = log;
    this.origin = new URL(config.issuer).origin;
    this.refreshing = null;
    this.channel = null;
    this.refreshTimer = null;
  }

  save() {
    writeConfig(this.profile, this.config);
  }

  async token() {
    if (Date.now() < this.config.expiresAt - REFRESH_BEFORE_MS) return this.config.accessToken;
    this.refreshing ??= refresh(this.config)
      .then((tokens) => {
        Object.assign(this.config, tokens);
        this.save();
        // The open socket keeps working with the new token.
        if (this.channel) void this.push("token", { token: tokens.accessToken }).catch(() => {});
      })
      .finally(() => {
        this.refreshing = null;
      });
    await this.refreshing;
    return this.config.accessToken;
  }

  async request(method, path, body) {
    const response = await fetch(`${this.origin}/api/agent/v1${path}`, {
      method,
      headers: { authorization: `Bearer ${await this.token()}`, "content-type": "application/json" },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    const text = await response.text();
    const answer = text ? JSON.parse(text) : {};
    if (!response.ok) throw new Error(`${method} ${path}: ${response.status} ${answer.error ?? ""}`);
    return answer;
  }

  /**
   * Opens the agent socket and joins with the last event handled; `onEvent` handles each event
   * in order, and the runner acknowledges it once it did. `onJoined` runs on each join, before
   * the events that follow it. `onReplaced` when another program took over the agent.
   */
  async connect({ onEvent, onJoined, onReplaced }) {
    await this.token();
    const url = `${this.origin.replace(/^http/, "ws")}/agent-socket`;
    const socket = new Socket(url, { params: () => ({ token: this.config.accessToken }) });
    socket.onError(() => {
      // Expired while away: the next attempt carries a new token.
      if (Date.now() >= this.config.expiresAt - REFRESH_BEFORE_MS) void this.token().catch((error) => this.log(`Can't refresh the token: ${error.message}`));
    });
    socket.connect();

    const channel = socket.channel("agent", () => ({ after: this.config.lastSequence ?? 0 }));
    this.channel = channel;
    let queue = Promise.resolve();

    channel.on("event", (event) => {
      queue = queue.then(async () => {
        if (event.sequence <= (this.config.lastSequence ?? 0)) return;
        try {
          await onEvent(event);
        } catch (error) {
          this.log(`Event ${event.type} for session ${event.sessionId}: ${error.stack ?? error}`);
        }
        this.config.lastSequence = event.sequence;
        this.save();
        await this.push("ack", { sequence: event.sequence }).catch(() => {});
      });
    });
    channel.on("replaced", () => {
      if (this.refreshTimer) clearInterval(this.refreshTimer);
      this.refreshTimer = null;
      onReplaced();
    });

    // Also on each join again after the socket reconnected.
    const joined = () => {
      queue = queue.then(onJoined).catch((error) => this.log(`After joining: ${error.stack ?? error}`));
    };

    await new Promise((resolve, reject) => {
      channel
        .join()
        .receive("ok", () => {
          joined();
          resolve();
        })
        .receive("error", (reason) => reject(new Error(`Draftet refused the agent socket: ${JSON.stringify(reason)}`)))
        .receive("timeout", () => reject(new Error("Draftet didn't answer")));
    });

    // Keeps a valid token for when the socket connects again, and pushes refreshed tokens before expiry.
    if (this.refreshTimer) clearInterval(this.refreshTimer);
    this.refreshTimer = setInterval(
      () => void this.token().catch((error) => this.log(`Can't refresh the token: ${error.message}`)),
      60_000,
    );
    this.refreshTimer.unref();
    return channel;
  }

  /** A write over the socket (`activity`, `stream`, `session`), answered by Draftet. */
  push(event, payload, retried = false) {
    return new Promise((resolve, reject) => {
      if (!this.channel) return reject(new Error("Not connected"));
      this.channel
        .push(event, payload, 30_000)
        .receive("ok", (answer) => resolve(answer))
        .receive("error", (answer) => reject(new Rejected(event, answer?.error ?? JSON.stringify(answer), retried)))
        .receive("timeout", () => reject(new Error(`${event}: Draftet didn't answer`)));
    });
  }

  /**
   * A write that must reach Draftet: sent again until Draftet answers, as writes are idempotent. A
   * `Rejected` says whether it was sent before (`retried`): Draftet may have taken the first.
   */
  async pushReliably(event, payload) {
    for (let attempt = 0; ; attempt++) {
      try {
        return await this.push(event, payload, attempt > 0);
      } catch (error) {
        if (error instanceof Rejected) throw error;
        await new Promise((resolve) => setTimeout(resolve, Math.min(1000 * 2 ** attempt, RETRY_MAX_MS)));
      }
    }
  }

  /**
   * A local MCP endpoint per session that forwards to Draftet's (`/api/agent/v1/mcp`) with the
   * runner's current token: the ACP agent never holds a token. Each session's address has its own
   * secret, so an agent can only act in its session, where Draftet limits it to what the session's
   * person may do. Answers its URL.
   */
  async startMcpProxy() {
    const sessions = new Map();
    const secrets = new Map();
    const server = createServer(async (request, response) => {
      const match = new URL(request.url, "http://127.0.0.1").pathname.match(/^\/([^/]+)$/);
      const sessionId = match && sessions.get(match[1]);
      if (!sessionId) {
        response.writeHead(404).end();
        return;
      }
      if (request.method !== "POST") {
        response.writeHead(405).end();
        return;
      }
      const chunks = [];
      for await (const chunk of request) chunks.push(chunk);
      try {
        const answer = await fetch(`${this.origin}/api/agent/v1/mcp`, {
          method: "POST",
          headers: {
            authorization: `Bearer ${await this.token()}`,
            "content-type": "application/json",
            accept: "application/json",
            "draftet-session-id": sessionId,
          },
          body: Buffer.concat(chunks),
        });
        response.writeHead(answer.status, { "content-type": answer.headers.get("content-type") ?? "application/json" });
        response.end(Buffer.from(await answer.arrayBuffer()));
      } catch (error) {
        response.writeHead(502, { "content-type": "application/json" }).end(JSON.stringify({ error: String(error) }));
      }
    });
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    server.unref();
    const { port } = server.address();
    this.mcpUrl = (sessionId) => {
      if (!secrets.has(sessionId)) {
        const secret = randomBytes(18).toString("base64url");
        secrets.set(sessionId, secret);
        sessions.set(secret, sessionId);
      }
      return `http://127.0.0.1:${port}/${secrets.get(sessionId)}`;
    };
    this.dropMcpSession = (sessionId) => {
      const secret = secrets.get(sessionId);
      if (secret) {
        secrets.delete(sessionId);
        sessions.delete(secret);
      }
    };
  }
}
