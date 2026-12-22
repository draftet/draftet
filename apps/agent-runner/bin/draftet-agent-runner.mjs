#!/usr/bin/env node
// draftet-agent-runner connect <draftet url> [--profile <name>] [--mode <mode>] [--cwd <dir>] -- <ACP command …>
// draftet-agent-runner start [--profile <name>] [--mode <mode>] [--cwd <dir>]
import { readConfig, writeConfig, configPath } from "../src/config.mjs";
import { signIn } from "../src/oauth.mjs";
import { run } from "../src/runner.mjs";
import { hostname } from "node:os";
import { resolve } from "node:path";

const log = (text) => console.log(`${new Date().toISOString().slice(11, 19)} ${text}`);

function parse(argv) {
  const separator = argv.indexOf("--");
  const own = separator === -1 ? argv : argv.slice(0, separator);
  const command = separator === -1 ? [] : argv.slice(separator + 1);
  const options = { profile: "default", mode: null, cwd: null, positional: [] };
  for (let i = 0; i < own.length; i++) {
    if (own[i] === "--profile") options.profile = own[++i];
    else if (own[i] === "--mode") options.mode = own[++i];
    else if (own[i] === "--cwd") options.cwd = resolve(own[++i]);
    else options.positional.push(own[i]);
  }
  return { ...options, command };
}

const usage = `Usage:
  draftet-agent-runner connect <draftet url> [--profile <name>] [--mode <mode>] [--cwd <dir>] -- <ACP agent command …>
      Signs in to Draftet as an agent (a page opens to allow it) and keeps the command to run.
  draftet-agent-runner start [--profile <name>] [--mode <mode>] [--cwd <dir>]
      Runs the agent's sessions until stopped.
      --mode sets the ACP permission mode (e.g. auto, acceptEdits, bypassPermissions, default).
      --cwd sets a local working directory for the ACP agent (defaults to a per-session scratch folder).`;

const { positional, profile, mode, cwd, command } = parse(process.argv.slice(2));
const [action, url] = positional;

try {
  if (action === "connect" && url && command.length > 0) {
    const tokens = await signIn(url, { clientName: `ACP runner on ${hostname()} (${command.join(" ")})`, log });
    writeConfig(profile, { ...tokens, command, ...(mode ? { mode } : {}), ...(cwd ? { cwd } : {}), lastSequence: 0 });
    log(`Connected. Saved to ${configPath(profile)}. Run \`draftet-agent-runner start${profile === "default" ? "" : ` --profile ${profile}`}\`.`);
  } else if (action === "start") {
    const config = readConfig(profile);
    if (!config) throw new Error(`Not connected yet: run \`draftet-agent-runner connect <draftet url> -- <command>\` first.`);
    await run(profile, { ...config, ...(mode ? { mode } : {}), ...(cwd ? { cwd } : {}) }, log);
  } else {
    console.log(usage);
    process.exitCode = action ? 1 : 0;
  }
} catch (error) {
  console.error(error.message);
  process.exit(1);
}
