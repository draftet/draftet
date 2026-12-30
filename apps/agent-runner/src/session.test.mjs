import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { AcpSession } from "./session.mjs";
import { Rejected } from "./draftet.mjs";

const fakeAgent = fileURLToPath(new URL("./fake-agent.test-helper.mjs", import.meta.url));

// Records what the runner sends Draftet, and answers like Draftet does; `refuse` the message ids Draftet won't
// let it take.
function fakeClient(refuse = new Set()) {
  const pushes = [];
  let position = 10;
  const push = async (event, payload) => {
    pushes.push({ event, payload });
    if (event === "activity" && refuse.has(payload.activity.id)) throw new Rejected(event, "invalid_activity", false);
    if (event === "activity") return { activity: { ...payload.activity, position: ++position } };
    return {};
  };
  return { pushes, mcpUrl: (id) => `http://127.0.0.1:1/x/${id}`, request: async () => ({ activities: [] }), push, pushReliably: push };
}

function runnerWith(client) {
  return { client, command: process.execPath, args: [fakeAgent], scratchDir: mkdtempSync(join(tmpdir(), "runner-test-")), log: () => {} };
}

const session = { id: "s1", title: "Test", state: "pending", agentData: {} };
const event = (type, data) => ({ type, sessionId: "s1", data: { session, ...data } });

async function until(test) {
  for (let i = 0; i < 200; i++) {
    if (test()) return;
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  throw new Error("timed out");
}

// The answer comes faster than a stream flush: the final write carries it.
test("a turn: takes the message, writes the answer and ends the turn", async () => {
  const client = fakeClient();
  const acp = new AcpSession(runnerWith(client), session);
  acp.handle(event("session.created", { message: { id: "m1" }, text: "Say hello" }));

  await until(() => client.pushes.some((p) => p.event === "session" && p.payload.state === "idle"));
  acp.kill();

  const kinds = client.pushes.map((p) => `${p.event}:${p.payload.activity?.kind ?? p.payload.activity?.id ?? p.payload.state ?? (p.payload.agentData ? "agentData" : "")}:${p.payload.activity?.status ?? ""}`);
  assert.deepEqual(kinds, [
    "session:agentData:",
    "activity:m1:completed",
    "activity:assistant_message:running",
    "activity:assistant_message:completed",
    "session:idle:",
  ]);
  const final = client.pushes.find((p) => p.payload.activity?.status === "completed" && p.payload.activity.kind === "assistant_message");
  assert.equal(final.payload.activity.data.text, "Hello");
});

test("streamed text doesn't queue up when Draftet answers slowly", async () => {
  const client = fakeClient();
  let running = 0;
  let most = 0;
  const push = client.push;
  client.push = async (event, payload) => {
    most = Math.max(most, (running += 1));
    await new Promise((resolve) => setTimeout(resolve, 250));
    running -= 1;
    return push(event, payload);
  };
  const acp = new AcpSession(runnerWith(client), session);
  const { id } = acp.addItem("assistant_message", "running", { text: "" });
  // A second of text, a piece every 20 ms.
  for (let i = 0; i < 50; i += 1) {
    acp.appendText(id, `${i} `);
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  await new Promise((resolve) => setTimeout(resolve, 700));
  const streamed = client.pushes.filter((p) => p.event === "stream").map((p) => p.payload.data.text);
  const text = Array.from({ length: 50 }, (_, i) => `${i} `).join("");
  assert.equal(most, 1);
  assert.ok(streamed.length >= 2 && streamed.length <= 7, `${streamed.length} writes`);
  // Each has more than the one before; the last, all of it.
  assert.ok(streamed.every((part, i) => i === 0 || part.length > streamed[i - 1].length));
  assert.equal(streamed.at(-1), text);

  // Finished with a write under way: the final one is next.
  acp.appendText(id, "more");
  await new Promise((resolve) => setTimeout(resolve, 120));
  acp.appendText(id, " and more");
  const before = client.pushes.length;
  acp.updateItem(id, "completed");
  await acp.writes;
  assert.deepEqual(client.pushes.slice(before).map((p) => p.event), ["stream", "activity"]);
  assert.equal(client.pushes.at(-1).payload.activity.data.text, `${text}more and more`);
  acp.kill();
});

test("an approval waits for Draftet's answer", async () => {
  const client = fakeClient();
  const acp = new AcpSession(runnerWith(client), session);
  acp.handle(event("session.created", { message: { id: "m1" }, text: "Please ask first" }));

  await until(() => client.pushes.some((p) => p.payload.activity?.kind === "approval"));
  const approval = client.pushes.find((p) => p.payload.activity?.kind === "approval").payload.activity;
  assert.equal(approval.status, "waiting");
  assert.deepEqual(approval.data.options, [{ optionId: "yes", name: "Yes", kind: "allow_once" }]);

  acp.handle(event("approval.answered", { activityId: approval.id, optionId: "yes" }));
  await until(() => client.pushes.some((p) => p.event === "session" && p.payload.state === "idle"));
  acp.kill();
});

test("a message Draftet won't let it take is skipped; one delivered twice is queued once", async () => {
  const client = fakeClient(new Set(["cancelled"]));
  const acp = new AcpSession(runnerWith(client), session);
  acp.handle(event("session.created", { message: { id: "cancelled" }, text: "Never mind" }));
  acp.handle(event("session.prompted", { message: { id: "m2" }, text: "Say hello", mode: "queue" }));
  acp.handle(event("session.prompted", { message: { id: "m2" }, text: "Say hello", mode: "queue" }));

  await until(() => client.pushes.some((p) => p.event === "session" && p.payload.state === "idle"));
  await new Promise((resolve) => setTimeout(resolve, 200));
  acp.kill();

  const takes = client.pushes.filter((p) => p.event === "activity" && !p.payload.activity.kind).map((p) => p.payload.activity.id);
  assert.deepEqual(takes, ["cancelled", "m2"]);
  assert.equal(client.pushes.filter((p) => p.event === "session" && p.payload.state === "idle").length, 1);
});

test("finished while it takes the message: it doesn't start again", async () => {
  const client = fakeClient();
  let release;
  const taken = new Promise((resolve) => (release = resolve));
  const push = client.push;
  client.push = client.pushReliably = async (event, payload) => {
    if (event === "activity" && payload.activity.id === "m1") {
      client.pushes.push({ event, payload });
      await taken;
      return { activity: { ...payload.activity, position: 11 } };
    }
    return push(event, payload);
  };
  const acp = new AcpSession(runnerWith(client), session);
  acp.handle(event("session.created", { message: { id: "m1" }, text: "Say hello" }));

  await until(() => client.pushes.some((p) => p.payload.activity?.id === "m1"));
  acp.handle(event("session.finished", {}));
  release();
  await new Promise((resolve) => setTimeout(resolve, 300));

  assert.equal(acp.proc, null);
  assert.equal(acp.phase, "stopped");
  assert.ok(!client.pushes.some((p) => p.payload.activity?.kind === "assistant_message"));
  acp.kill();
});

test("sets the configured ACP permission mode before prompting, and falls back to default", async () => {
  const n1 = fakeClient();
  const acp1 = new AcpSession({ ...runnerWith(n1), mode: "auto" }, session);
  acp1.handle(event("session.created", { message: { id: "m1" }, text: "what mode?" }));
  await until(() => n1.pushes.some((p) => p.event === "session" && p.payload.state === "idle"));
  acp1.kill();
  const reply1 = n1.pushes.find((p) => p.payload.activity?.kind === "assistant_message" && p.payload.activity.status === "completed");
  assert.equal(reply1.payload.activity.data.text, "mode=auto");

  const n2 = fakeClient();
  const acp2 = new AcpSession({ ...runnerWith(n2), mode: "nonexistent" }, session);
  acp2.handle(event("session.created", { message: { id: "m2" }, text: "what mode?" }));
  await until(() => n2.pushes.some((p) => p.event === "session" && p.payload.state === "idle"));
  acp2.kill();
  const reply2 = n2.pushes.find((p) => p.payload.activity?.kind === "assistant_message" && p.payload.activity.status === "completed");
  assert.equal(reply2.payload.activity.data.text, "mode=default");
});
