// Runs the agent: connects to Draftet, hands each session's events to its `AcpSession`, and on each
// join takes up what Draftet says waits (`reconcile`).
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DraftetClient } from "./draftet.mjs";
import { AcpSession } from "./session.mjs";

export async function run(profile, config, log) {
  const client = new DraftetClient(profile, config, log);
  const runner = {
    client,
    command: config.command[0],
    args: config.command.slice(1),
    mode: config.mode ?? null,
    cwd: config.cwd ?? null,
    scratchDir: config.scratchDir ?? join(tmpdir(), "draftet-agent-runner", profile),
    log,
  };
  const sessions = new Map();
  const sessionFor = (session) => {
    let acp = sessions.get(session.id);
    if (!acp) {
      acp = new AcpSession(runner, session);
      sessions.set(session.id, acp);
    }
    return acp;
  };

  await client.startMcpProxy();
  const { agent, workspace } = await client.request("GET", "/me");
  const details = [runner.mode ? `mode: ${runner.mode}` : null, runner.cwd ? `cwd: ${runner.cwd}` : null].filter(Boolean);
  log(`${agent.name} in ${workspace.name}: runs \`${config.command.join(" ")}\`${details.length ? ` (${details.join(", ")})` : ""}`);

  // Draftet's state is the truth, its events only say that it changed: on each join the runner
  // queues the messages waiting, and settles turns Draftet thinks run that it doesn't run (a previous
  // run's, lost with its processes). Only once joined, so it is the agent's runner.
  const reconcile = async () => {
    const { sessions: active } = await client.request("GET", "/sessions?active=true");
    for (const session of active) {
      const acp = sessions.get(session.id);
      // Idle sessions are listed too when a message waits: they have no turn to settle.
      if ((session.state === "running" || session.state === "waiting") && !acp?.busy()) {
        await client.request("PATCH", `/sessions/${session.id}`, { state: "failed", stopReason: "runner_restarted" }).catch(() => {});
        log(`Session "${session.title}" was running when the runner stopped; it is marked failed.`);
      }
      for (const { message, text } of session.queue) sessionFor(session).enqueue({ messageId: message.id, text }, "queue");
    }
  };

  await client.connect({
    onEvent: async (event) => {
      if (!event.sessionId || !event.data.session) return;
      if (event.type === "session.finished") {
        const acp = sessions.get(event.sessionId);
        if (acp) {
          acp.handle(event);
          sessions.delete(event.sessionId);
        }
        client.dropMcpSession?.(event.sessionId);
        return;
      }
      sessionFor(event.data.session).handle(event);
    },
    onJoined: reconcile,
    onReplaced: () => {
      log("Another runner connected as this agent; this one stops.");
      process.exit(0);
    },
  });
  log("Connected. Waiting for sessions.");
}
