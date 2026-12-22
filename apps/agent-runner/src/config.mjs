// Where the runner keeps what it needs between runs: Draftet's address, its OAuth client and tokens,
// the ACP command, and the last event it handled. One file per profile, so a machine can run
// several agents (`--profile`).
import { mkdirSync, readFileSync, writeFileSync, renameSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

export function configDir() {
  const base = process.env.XDG_CONFIG_HOME || join(homedir(), ".config");
  return join(base, "draftet-agent-runner");
}

export function configPath(profile) {
  if (!/^[\w.-]+$/.test(profile)) throw new Error(`A profile name is letters, digits, ".", "-" and "_": ${profile}`);
  return join(configDir(), `${profile}.json`);
}

export function readConfig(profile) {
  try {
    return JSON.parse(readFileSync(configPath(profile), "utf8"));
  } catch (error) {
    if (error.code === "ENOENT") return null;
    throw error;
  }
}

/** Written whole and renamed into place, readable only by the user: it holds tokens. */
export function writeConfig(profile, config) {
  mkdirSync(configDir(), { recursive: true, mode: 0o700 });
  const path = configPath(profile);
  const temporary = `${path}.${process.pid}.tmp`;
  writeFileSync(temporary, JSON.stringify(config, null, 2), { mode: 0o600 });
  renameSync(temporary, path);
}
