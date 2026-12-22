#!/usr/bin/env node
// Draftet's MCP server over stdio, for ACP agents that only start MCP servers as commands: forwards
// each message to the runner's local MCP proxy (`DRAFTET_MCP_URL`), which adds the runner's token.
import { createInterface } from "node:readline";

const url = process.env.DRAFTET_MCP_URL;
let queue = Promise.resolve();

createInterface({ input: process.stdin }).on("line", (line) => {
  if (!line.trim()) return;
  queue = queue.then(() => forward(line));
});

async function forward(line) {
  let message;
  try {
    message = JSON.parse(line);
  } catch {
    return;
  }
  try {
    const response = await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: line });
    const text = (await response.text()).trim();
    if (text) process.stdout.write(`${text}\n`);
    else if (!response.ok && message.id !== undefined) fail(message.id, `Draftet answered ${response.status}`);
  } catch (error) {
    if (message.id !== undefined) fail(message.id, `Can't reach Draftet: ${error.message}`);
  }
}

function fail(id, text) {
  process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", id, error: { code: -32000, message: text } })}\n`);
}
