#!/usr/bin/env node
// A minimal ACP agent for tests: answers each prompt with two text chunks, or asks for a
// permission first when the prompt says "ask".
import { createInterface } from "node:readline";

const send = (message) => process.stdout.write(`${JSON.stringify(message)}\n`);
let waiting = null;
let mode = "default";

createInterface({ input: process.stdin }).on("line", (line) => {
  const message = JSON.parse(line);
  if (message.method === "initialize") return send({ jsonrpc: "2.0", id: message.id, result: { agentCapabilities: { mcpCapabilities: { http: true } } } });
  if (message.method === "session/new")
    return send({
      jsonrpc: "2.0",
      id: message.id,
      result: { sessionId: "acp-1", modes: { currentModeId: mode, availableModes: [{ id: "default" }, { id: "auto" }] } },
    });
  if (message.method === "session/set_mode") {
    mode = message.params.modeId;
    return send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
  if (message.method === "session/prompt") {
    const text = message.params.prompt[0].text;
    const answer = () => {
      const reply = text.includes("mode?") ? [`mode=${mode}`] : ["Hel", "lo"];
      for (const chunk of reply) {
        send({ jsonrpc: "2.0", method: "session/update", params: { sessionId: "acp-1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: chunk } } } });
      }
      send({ jsonrpc: "2.0", id: message.id, result: { stopReason: "end_turn" } });
    };
    if (text.includes("ask")) {
      waiting = answer;
      return send({ jsonrpc: "2.0", id: 900, method: "session/request_permission", params: { sessionId: "acp-1", toolCall: { toolCallId: "t1", title: "Edit file" }, options: [{ optionId: "yes", name: "Yes", kind: "allow_once" }] } });
    }
    return answer();
  }
  if (message.id === 900 && waiting) {
    if (message.result?.outcome?.optionId === "yes") waiting();
    waiting = null;
  }
});
