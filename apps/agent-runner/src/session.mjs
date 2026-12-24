// One Draftet session run by an ACP agent: starts the agent's command in the runner's working folder
// (or a per-session scratch folder), talks JSON-RPC to it over stdio, and writes what it reports
// (`session/update`) to Draftet as activities. Draftet's events drive it: a message to take, a stop, an
// approval answered.
//
// Messages wait in a queue while a turn runs; `steer` cancels the turn and goes first. A message
// is sent to the agent once Draftet says it was taken. The queue is Draftet's: a message Draftet sent again, or
// the runner learns of when it joins (`runner.mjs`), is queued once. An
// approval the agent asks for (`session/request_permission`) is an `approval` activity until
// someone answers it in Draftet. Idle for a while, the agent process stops; the next message starts it
// again and loads its ACP session if it can (`session/load`), else starts a new one with the
// earlier messages in the prompt.
import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, statSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { Rejected } from "./draftet.mjs";

const IDLE_MS = 15 * 60 * 1000;
const STREAM_MS = 80;
const TEXT_LIMIT = 20_000;
// Reading through Draftet's own tools is limited by Draftet already, and asking for a page asks the person
// in Draftet; only changes ask here.
const READ_ONLY_TOOLS = new Set([
  "mcp__draftet__read_page",
  "mcp__draftet__search_pages",
  "mcp__draftet__request_page",
  "mcp__draftet__get_table",
  "mcp__draftet__query_table",
  "mcp__draftet__list_app_functions",
]);
const BRIDGE = fileURLToPath(new URL("./mcp-bridge.mjs", import.meta.url));

const limit = (text) => (text.length > TEXT_LIMIT ? `${text.slice(0, TEXT_LIMIT)}\n…` : text);
const encodeLimited = (value) =>
  value === undefined || value === null ? undefined : limit(typeof value === "string" ? value : JSON.stringify(value, null, 2));

export class AcpSession {
  /** `runner`: `{client, command, args, scratchDir, log}`; `session`: Draftet's view of it. */
  constructor(runner, session) {
    this.runner = runner;
    this.client = runner.client;
    this.session = session;
    this.proc = null;
    this.buffer = "";
    this.rpcId = 0;
    this.pending = new Map();
    this.capabilities = {};
    this.phase = "stopped"; // stopped | connecting | ready | prompting
    this.loading = false;
    this.history = null;
    this.items = new Map();
    this.message = null;
    this.thought = null;
    this.tools = new Map();
    this.plan = null;
    this.permission = null;
    this.queue = [];
    this.current = null;
    this.lastPrompt = null;
    this.idleTimer = null;
    this.writes = Promise.resolve();
    this.writing = 0;
    this.streamTimers = new Map();
    // Activities with a stream write that waits or runs.
    this.streaming = new Set();
    // Messages queued or taken: Draftet delivers at least once.
    this.known = new Set();
    this.cancelRequested = false;
  }

  /** Whether it works on a turn, or will: Draftet's state of the session is this runner's. */
  busy() {
    return this.phase === "connecting" || this.phase === "prompting" || this.queue.length > 0 || this.writing > 0;
  }

  log(text) {
    this.runner.log(`[${this.session.title || this.session.id}] ${text}`);
  }

  // Events from Draftet

  handle(event) {
    if (event.data.session) this.session = { ...this.session, ...event.data.session, agentData: this.session.agentData ?? event.data.session.agentData };
    switch (event.type) {
      case "session.created":
        this.enqueue({ messageId: event.data.message.id, text: event.data.text }, "queue");
        break;
      case "session.prompted":
        this.enqueue({ messageId: event.data.message.id, text: event.data.text }, event.data.mode);
        break;
      case "session.stopped":
        this.queue = [];
        if (this.phase === "prompting") this.cancelTurn();
        break;
      case "approval.answered":
        this.answered(event.data.activityId, event.data.optionId);
        break;
      // Over: the process goes; a message reopening it resumes the agent's session.
      case "session.finished":
        this.finished = true;
        this.queue = [];
        if (this.phase === "prompting" && this.current) this.closeTurn("cancelled");
        this.kill();
        break;
    }
  }

  enqueue(entry, mode) {
    this.finished = false;
    if (entry.messageId) {
      if (this.known.has(entry.messageId)) return;
      this.known.add(entry.messageId);
    }
    if (mode === "steer" && this.phase === "prompting") {
      this.queue.unshift(entry);
      this.cancelTurn();
    } else {
      this.queue.push(entry);
    }
    this.start();
  }

  answered(activityId, optionId) {
    if (this.permission?.activityId !== activityId) return;
    this.reply(this.permission.rpcId, { outcome: { outcome: "selected", optionId } });
    const activity = this.items.get(activityId);
    if (activity) activity.status = "completed";
    this.permission = null;
  }

  // The process

  start() {
    clearTimeout(this.idleTimer);
    if (this.queue.length === 0) return;
    if (this.phase === "stopped") this.launch();
    else this.nextPrompt();
  }

  launch() {
    let cwd;
    try {
      cwd = this.workdir();
    } catch (error) {
      this.failStart(error.message);
      return;
    }
    this.cwd = cwd;
    this.phase = "connecting";
    this.buffer = "";
    const proc = spawn(this.runner.command, this.runner.args, { cwd, stdio: ["pipe", "pipe", "inherit"] });
    this.proc = proc;
    proc.on("error", (error) => {
      if (this.proc !== proc) return;
      this.proc = null;
      this.phase = "stopped";
      this.failStart(`Can't start the agent's command \`${this.runner.command}\`: ${error.message}`);
    });
    proc.stdout.on("data", (data) => this.data(proc, data));
    proc.on("exit", (code) => this.exited(proc, code));
    this.request("initialize", {
      protocolVersion: 1,
      clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false },
      clientInfo: { name: "draftet-agent-runner", version: "0.1" },
    }).then((result) => this.initialized(result), (error) => this.failStart(`The agent couldn't start: ${error.message}`));
  }

  workdir() {
    if (this.runner.cwd) {
      if (!existsSync(this.runner.cwd) || !statSync(this.runner.cwd).isDirectory())
        throw new Error(`The configured working folder ${this.runner.cwd} doesn't exist on this machine.`);
      return this.runner.cwd;
    }
    const dir = join(this.runner.scratchDir, this.session.id);
    mkdirSync(dir, { recursive: true });
    return dir;
  }

  kill() {
    clearTimeout(this.idleTimer);
    for (const timer of this.streamTimers.values()) clearTimeout(timer);
    this.streamTimers.clear();
    const proc = this.proc;
    this.proc = null;
    this.phase = "stopped";
    this.pending.clear();
    this.permission = null;
    this.loading = false;
    if (proc) proc.kill();
  }

  exited(proc, code) {
    if (this.proc !== proc) return;
    this.proc = null;
    const was = this.phase;
    this.phase = "stopped";
    for (const { reject } of this.pending.values()) reject(new Error(`The agent stopped (exit status ${code}).`));
    this.pending.clear();
    // While connecting, the failed request says so (`failStart`).
    if (was === "prompting") {
      this.closeTurn("cancelled");
      this.addItem("error", "completed", { message: `The agent stopped unexpectedly (exit status ${code}).` });
      this.endTurn("failed", "error");
    }
  }

  // The agent couldn't start: the first message waiting is taken so the error belongs to its
  // turn, the others stay waiting for the next message to start it again.
  failStart(message) {
    const entry = this.queue.shift();
    if (entry?.messageId) this.write(() => this.take(entry));
    this.addItem("error", "completed", { message });
    this.write(() => this.client.pushReliably("session", { sessionId: this.session.id, state: "failed", stopReason: "error" }));
  }

  // Takes the message from Draftet: its position, or null when it can't be (cancelled, or taken by
  // an earlier run of the runner).
  async take(entry) {
    try {
      const { activity } = await this.client.pushReliably("activity", { sessionId: this.session.id, activity: { id: entry.messageId, status: "completed" } });
      return activity.position;
    } catch (error) {
      // Sent again after the answer was lost: the first one took it.
      if (error instanceof Rejected && error.code === "already_taken" && error.retried) return undefined;
      if (error instanceof Rejected) return null;
      throw error;
    }
  }

  async initialized(result) {
    this.capabilities = result?.agentCapabilities ?? {};
    const params = { cwd: this.cwd, mcpServers: this.mcpServers() };
    const acpSessionId = this.session.agentData?.acpSessionId;

    if (acpSessionId && this.capabilities.loadSession) {
      this.loading = true;
      try {
        const loaded = await this.request("session/load", { ...params, sessionId: acpSessionId });
        this.loading = false;
        this.phase = "ready";
        await this.applyMode(acpSessionId, loaded?.modes?.availableModes ?? []);
        this.nextPrompt();
        return;
      } catch {
        this.loading = false;
      }
    }

    try {
      this.history = await this.historyText();
      const created = await this.request("session/new", params);
      this.setAgentData({ acpSessionId: created.sessionId });
      this.phase = "ready";
      await this.applyMode(created.sessionId, created.modes?.availableModes ?? []);
      this.nextPrompt();
    } catch (error) {
      this.kill();
      this.failStart(`The agent couldn't start: ${error.message}`);
    }
  }

  async applyMode(sessionId, availableModes) {
    const ids = availableModes.map((mode) => mode.id);
    const requested = this.runner.mode;
    let modeId = null;
    if (requested) {
      if (ids.includes(requested)) {
        modeId = requested;
      } else if (ids.length > 0) {
        this.log(`Mode "${requested}" not offered by agent (available: ${ids.join(", ")}); falling back to default.`);
        if (ids.includes("default")) modeId = "default";
      } else {
        modeId = requested;
      }
    } else if (ids.includes("default")) {
      // Without an explicit mode, ask before changing anything so Draftet shows approvals.
      modeId = "default";
    }
    if (!modeId) return;
    await this.request("session/set_mode", { sessionId, modeId }).catch((error) => {
      this.log(`Could not set mode "${modeId}": ${error.message}`);
    });
  }

  mcpServers() {
    const url = this.client.mcpUrl(this.session.id);
    if (this.capabilities.mcpCapabilities?.http) return [{ type: "http", name: "draftet", url, headers: [] }];
    return [{ name: "draftet", command: process.execPath, args: [BRIDGE], env: [{ name: "DRAFTET_MCP_URL", value: url }] }];
  }

  // A new ACP session doesn't know the earlier turns; they go before the next message. A turn
  // asked again after a move is the next message, so it and what followed it are left out.
  async historyText() {
    const { activities } = await this.client.request("GET", `/sessions/${this.session.id}`);
    const before = this.queue[0]?.resendBefore;
    const messages = activities.filter(
      (activity) =>
        (activity.kind === "assistant_message" || (activity.kind === "user_message" && activity.status === "completed")) &&
        (before === undefined || activity.position < before),
    );
    if (messages.length === 0) return null;
    const lines = messages.map((activity) =>
      activity.kind === "user_message" ? `${activity.data.author?.name ?? "User"}: ${activity.data.text}` : `You: ${activity.data.text}`,
    );
    return `Earlier in this conversation (you lost its context when it was resumed):\n\n${lines.join("\n\n")}`;
  }

  setAgentData(changes) {
    this.session.agentData = { ...(this.session.agentData ?? {}), ...changes };
    const agentData = this.session.agentData;
    this.write(() => this.client.pushReliably("session", { sessionId: this.session.id, agentData }));
  }

  // JSON-RPC

  request(method, params) {
    const id = ++this.rpcId;
    this.send({ jsonrpc: "2.0", id, method, params });
    return new Promise((resolve, reject) => this.pending.set(id, { resolve, reject }));
  }

  notify(method, params) {
    this.send({ jsonrpc: "2.0", method, params });
  }

  reply(id, result) {
    this.send({ jsonrpc: "2.0", id, result });
  }

  send(message) {
    if (this.proc?.stdin.writable) this.proc.stdin.write(`${JSON.stringify(message)}\n`);
  }

  data(proc, data) {
    if (this.proc !== proc) return;
    this.buffer += data.toString("utf8");
    const lines = this.buffer.split("\n");
    this.buffer = lines.pop();
    for (const line of lines) {
      if (!line.trim()) continue;
      let message;
      try {
        message = JSON.parse(line);
      } catch {
        continue;
      }
      try {
        this.message_(message);
      } catch (error) {
        this.log(`Handling the agent's message: ${error.stack ?? error}`);
      }
    }
  }

  message_(message) {
    if (message.id !== undefined && message.method) return this.agentRequest(message.id, message.method, message.params ?? {});
    if (message.id !== undefined) {
      const waiting = this.pending.get(message.id);
      this.pending.delete(message.id);
      if (!waiting) return;
      if (message.error) waiting.reject(new Error(message.error.message ?? JSON.stringify(message.error)));
      else waiting.resolve(message.result);
      return;
    }
    if (message.method === "session/update" && !this.loading) this.update(message.params?.update ?? {});
  }

  agentRequest(id, method, params) {
    if (method !== "session/request_permission") {
      this.send({ jsonrpc: "2.0", id, error: { code: -32601, message: `n doesn't provide ${method}` } });
      return;
    }
    const tool = params.toolCall ?? {};
    const title = tool.title ?? this.titleFor(tool.toolCallId);
    const allowOnce = (params.options ?? []).find((option) => option.kind === "allow_once");
    if (READ_ONLY_TOOLS.has(title) && allowOnce) {
      this.reply(id, { outcome: { outcome: "selected", optionId: allowOnce.optionId } });
      return;
    }
    this.closeText();
    const activity = this.addItem("approval", "waiting", {
      toolCallId: tool.toolCallId,
      title,
      kind: tool.kind,
      content: content(tool.content),
      input: encodeLimited(tool.rawInput),
      options: (params.options ?? []).map(({ optionId, name, kind }) => ({ optionId, name, kind })),
    });
    this.permission = { rpcId: id, activityId: activity.id };
  }

  // Turns

  async nextPrompt() {
    if (this.phase !== "ready" || this.queue.length === 0) return;
    clearTimeout(this.idleTimer);
    const entry = this.queue.shift();
    const proc = this.proc;
    this.phase = "prompting";
    this.cancelRequested = false;
    this.plan = null;
    this.tools = new Map();

    // Taking the message makes it the turn: Draftet moves it to the end of the timeline.
    let position;
    if (entry.messageId) {
      position = await this.write(() => this.take(entry));
    } else {
      position = entry.resendBefore;
      await this.write(() => this.client.pushReliably("session", { sessionId: this.session.id, state: "running" }));
    }

    // The process went meanwhile (moved): a message taken is asked in the new one. Finished, it's
    // over: a message reopening it starts again.
    if (this.proc !== proc || this.phase !== "prompting") {
      if (position !== null && !this.finished) {
        this.queue.unshift({ ...entry, messageId: null, resendBefore: position });
        this.start();
      }
      return;
    }
    if (position === null) {
      this.phase = "ready";
      this.nextPrompt();
      if (this.phase === "ready") this.idleTimer = setTimeout(() => this.kill(), IDLE_MS);
      return;
    }
    this.current = { ...entry, position };
    // Stopped, or steered, before it began.
    if (this.cancelRequested) return this.finishTurn("cancelled", null);

    const text = this.history ? `${this.history}\n\n${entry.text}` : entry.text;
    this.history = null;
    this.lastPrompt = text;

    this.request("session/prompt", { sessionId: this.session.agentData.acpSessionId, prompt: [{ type: "text", text }] }).then(
      (result) => this.finishTurn(result?.stopReason ?? "end_turn", null),
      (error) => this.finishTurn("error", error.message),
    );
  }

  cancelTurn() {
    this.cancelRequested = true;
    if (this.permission) {
      this.reply(this.permission.rpcId, { outcome: { outcome: "cancelled" } });
      this.updateItem(this.permission.activityId, "cancelled");
      this.permission = null;
    }
    this.notify("session/cancel", { sessionId: this.session.agentData?.acpSessionId });
  }

  finishTurn(stopReason, error) {
    if (this.phase !== "prompting") return;
    this.closeTurn(stopReason === "end_turn" ? "completed" : "cancelled");
    if (error) this.addItem("error", "completed", { message: error });
    this.phase = "ready";
    this.permission = null;
    this.endTurn(error ? "failed" : "idle", stopReason);
    this.nextPrompt();
    if (this.phase === "ready") this.idleTimer = setTimeout(() => this.kill(), IDLE_MS);
  }

  endTurn(state, stopReason) {
    this.current = null;
    this.write(() => this.client.pushReliably("session", { sessionId: this.session.id, state, stopReason }));
  }

  // Ends the turDraftet's items still open: the text being written, tool calls without a result.
  closeTurn(toolStatus) {
    this.closeText();
    for (const activity of this.items.values()) {
      if (activity.kind === "tool_call" && activity.status === "running") this.updateItem(activity.id, toolStatus);
      if (activity.kind === "approval" && activity.status === "waiting") this.updateItem(activity.id, "cancelled");
    }
    this.items = new Map();
  }

  closeText() {
    if (this.message) this.updateItem(this.message, "completed");
    if (this.thought) this.updateItem(this.thought, "completed");
    this.message = null;
    this.thought = null;
  }

  // session/update

  update(update) {
    switch (update.sessionUpdate) {
      case "agent_message_chunk":
        if (update.content?.type !== "text") return;
        if (this.thought) {
          this.updateItem(this.thought, "completed");
          this.thought = null;
        }
        this.message ??= this.addItem("assistant_message", "running", { text: "" }).id;
        return this.appendText(this.message, update.content.text);

      case "agent_thought_chunk":
        if (update.content?.type !== "text") return;
        if (this.message) {
          this.updateItem(this.message, "completed");
          this.message = null;
        }
        this.thought ??= this.addItem("thought", "running", { text: "" }).id;
        return this.appendText(this.thought, update.content.text);

      case "tool_call": {
        this.closeText();
        const id = this.tools.get(update.toolCallId);
        if (id) return this.updateItem(id, toolStatus(update.status), (data) => toolData(data, update));
        const activity = this.addItem("tool_call", toolStatus(update.status), toolData({ toolCallId: update.toolCallId }, update));
        this.tools.set(update.toolCallId, activity.id);
        return;
      }

      case "tool_call_update": {
        const id = this.tools.get(update.toolCallId);
        if (!id) return this.update({ ...update, sessionUpdate: "tool_call" });
        const status = update.status ? toolStatus(update.status) : this.items.get(id)?.status;
        return this.updateItem(id, status, (data) => toolData(data, update));
      }

      case "plan": {
        const entries = (update.entries ?? []).map(({ content, status, priority }) => ({ content, status, priority }));
        if (this.plan) return this.updateItem(this.plan, "completed", (data) => ({ ...data, entries }));
        this.closeText();
        this.plan = this.addItem("plan", "completed", { entries }).id;
        return;
      }

      // Some agents (Codex) title a session with the start of its first prompt, which is Draftet's
      // instructions; the title Draftet made from the persoDraftet's message is better then.
      case "session_info_update": {
        const title = typeof update.title === "string" ? update.title.trim() : "";
        if (!title) return;
        const start = title.replace(/(…|\.\.\.)$/, "").trim();
        if (this.lastPrompt?.startsWith(start)) return;
        this.write(() => this.client.pushReliably("session", { sessionId: this.session.id, title }));
        return;
      }
    }
  }

  titleFor(toolCallId) {
    const id = this.tools.get(toolCallId);
    return id ? this.items.get(id)?.data.title : undefined;
  }

  // Activities: written to Draftet in order, each until Draftet answers; streamed text only to those who
  // watch, then written. What Draftet refuses is left out.

  write(fn) {
    this.writing++;
    this.writes = this.writes
      .then(fn)
      .catch((error) => this.log(error.message))
      .finally(() => this.writing--);
    return this.writes;
  }

  addItem(kind, status, data) {
    const activity = { id: randomUUID(), kind, status, data };
    this.items.set(activity.id, activity);
    const snapshot = { ...activity, data: { ...data } };
    this.write(() => this.client.pushReliably("activity", { sessionId: this.session.id, activity: snapshot }));
    return activity;
  }

  updateItem(id, status, change = (data) => data) {
    const activity = this.items.get(id);
    if (!activity) return;
    activity.status = status;
    activity.data = change(activity.data);
    clearTimeout(this.streamTimers.get(id));
    this.streamTimers.delete(id);
    const snapshot = { ...activity, data: { ...activity.data } };
    this.write(() => this.client.pushReliably("activity", { sessionId: this.session.id, activity: snapshot }));
  }

  appendText(id, text) {
    const activity = this.items.get(id);
    activity.data = { ...activity.data, text: (activity.data.text ?? "") + text };
    this.streamSoon(activity);
  }

  // One stream write per activity at a time, with the text as it is by then: when Draftet answers
  // slower than STREAM_MS, writes would queue up, each with all the text, and hold up the final one.
  streamSoon(activity) {
    const { id } = activity;
    if (this.streamTimers.has(id) || this.streaming.has(id)) return;
    this.streamTimers.set(
      id,
      setTimeout(() => {
        this.streamTimers.delete(id);
        this.streaming.add(id);
        let data;
        this.write(() => {
          // Finished meanwhile: its final write follows.
          if (activity.status !== "running") return;
          data = activity.data;
          return this.client.push("stream", { sessionId: this.session.id, activityId: id, data }).catch(() => {});
        }).then(() => {
          this.streaming.delete(id);
          if (activity.status === "running" && activity.data !== data) this.streamSoon(activity);
        });
      }, STREAM_MS),
    );
  }
}

function toolStatus(status) {
  return status === "completed" ? "completed" : status === "failed" ? "failed" : "running";
}

function toolData(data, update) {
  const next = { ...data };
  const put = (key, value) => {
    if (value !== undefined && value !== null) next[key] = value;
  };
  put("title", update.title);
  put("kind", update.kind);
  put("content", update.content && content(update.content));
  put("locations", update.locations?.map(({ path, line }) => ({ path, line })));
  put("input", encodeLimited(update.rawInput));
  put("output", encodeLimited(update.rawOutput));
  return next;
}

function content(items) {
  if (!Array.isArray(items)) return [];
  return items.flatMap((item) => {
    if (item.type === "content" && item.content?.type === "text") return [{ type: "text", text: limit(item.content.text) }];
    if (item.type === "diff") return [{ type: "diff", path: item.path, oldText: limit(item.oldText ?? ""), newText: limit(item.newText ?? "") }];
    if (item.type === "terminal") return [{ type: "terminal" }];
    return [];
  });
}
