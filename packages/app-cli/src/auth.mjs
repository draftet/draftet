import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export function normalizeServerUrl(url) {
  return String(url || "").trim().replace(/\/+$/, "");
}

export function profileKey(url, workspaceId) {
  return `${normalizeServerUrl(url)}::${String(workspaceId || "").trim()}`;
}

export function getAuthStorePath() {
  if (process.env.N_APP_AUTH_PATH && process.env.N_APP_AUTH_PATH.trim()) {
    return path.resolve(process.env.N_APP_AUTH_PATH.trim());
  }
  const base = process.env.XDG_CONFIG_HOME
    ? process.env.XDG_CONFIG_HOME
    : path.join(os.homedir(), ".config");
  return path.join(base, "draftet-app", "auth.json");
}

export function readAuthStore() {
  const filePath = getAuthStorePath();
  if (!fs.existsSync(filePath)) {
    return { default: null, profiles: {} };
  }
  try {
    const parsed = JSON.parse(fs.readFileSync(filePath, "utf8"));
    const profiles = parsed && typeof parsed.profiles === "object" && parsed.profiles ? parsed.profiles : {};
    const def = typeof parsed?.default === "string" && profiles[parsed.default] ? parsed.default : null;
    return { default: def, profiles };
  } catch {
    return { default: null, profiles: {} };
  }
}

export function writeAuthStore(store) {
  const filePath = getAuthStorePath();
  fs.mkdirSync(path.dirname(filePath), { recursive: true, mode: 0o700 });
  const payload = JSON.stringify(
    {
      default: store.default ?? null,
      profiles: store.profiles ?? {},
    },
    null,
    2,
  ) + "\n";
  fs.writeFileSync(filePath, payload, { encoding: "utf8", mode: 0o600 });
  try {
    fs.chmodSync(filePath, 0o600);
  } catch {
    // Best-effort on platforms without POSIX chmod.
  }
}

export function saveProfile(profile, { setDefault = true } = {}) {
  const store = readAuthStore();
  const normalizedUrl = normalizeServerUrl(profile.url);
  const key = profileKey(normalizedUrl, profile.workspaceId);
  const entry = {
    ...profile,
    key,
    url: normalizedUrl,
    loggedInAt: profile.loggedInAt || new Date().toISOString(),
  };
  store.profiles[key] = entry;
  if (setDefault || !store.default || !store.profiles[store.default]) {
    store.default = key;
  }
  writeAuthStore(store);
  return entry;
}

export function removeProfile(key) {
  const store = readAuthStore();
  const existing = store.profiles[key] || null;
  if (!existing) return null;
  delete store.profiles[key];
  if (store.default === key) {
    const remaining = Object.keys(store.profiles);
    store.default = remaining[0] ?? null;
  }
  writeAuthStore(store);
  return existing;
}

export function clearAuthStore() {
  const store = readAuthStore();
  const removed = Object.values(store.profiles);
  writeAuthStore({ default: null, profiles: {} });
  return removed;
}

export function listProfiles() {
  const store = readAuthStore();
  return Object.values(store.profiles).map((profile) => ({
    ...profile,
    isDefault: store.default === profile.key,
  }));
}

function matchProfiles(profiles, { url, workspaceId, workspace } = {}) {
  let candidates = profiles;
  if (url) {
    const wantedUrl = normalizeServerUrl(url);
    candidates = candidates.filter((p) => normalizeServerUrl(p.url) === wantedUrl);
  }
  if (workspaceId) {
    const wantedId = String(workspaceId).trim();
    candidates = candidates.filter((p) => p.workspaceId === wantedId);
  }
  if (workspace) {
    const raw = String(workspace).trim();
    const lower = raw.toLowerCase();
    candidates = candidates.filter(
      (p) =>
        p.key === raw ||
        p.workspaceId === raw ||
        String(p.workspaceSlug || "").toLowerCase() === lower ||
        String(p.workspaceName || "").toLowerCase() === lower,
    );
  }
  return candidates;
}

export function setDefaultProfile(selector, { url } = {}) {
  const store = readAuthStore();
  const all = Object.values(store.profiles);
  const matches = matchProfiles(all, { url, workspace: selector });
  if (matches.length === 0) {
    throw new Error(`No logged-in workspace matches "${selector}". Run \`draftet-app workspaces\` to list logins.`);
  }
  if (matches.length > 1) {
    const list = matches.map((m) => `${m.workspaceSlug || m.workspaceName} (${m.url})`).join(", ");
    throw new Error(`Multiple workspaces match "${selector}": ${list}. Pass --url <serverUrl> to disambiguate.`);
  }
  store.default = matches[0].key;
  writeAuthStore(store);
  return matches[0];
}

/**
 * Resolves a stored CLI profile from optional `(url, workspaceId, workspace)` hints.
 * Returns `null` if no profile exists (when `required` is false), or throws an actionable error.
 */
export function resolveProfile({ url, workspaceId, workspace, required = true } = {}) {
  const store = readAuthStore();
  const all = Object.values(store.profiles);

  if (all.length === 0) {
    if (!required) return null;
    const hintUrl = url ? ` --url ${normalizeServerUrl(url)}` : " --url <serverUrl>";
    throw new Error(`Not logged in. Run \`draftet-app login${hintUrl}\` first.`);
  }

  // Exact key lookup when both url and workspaceId are known (project-bound).
  if (url && workspaceId && !workspace) {
    const exact = store.profiles[profileKey(url, workspaceId)];
    if (exact) return exact;
    if (!required) return null;
    throw new Error(
      `No CLI login found for workspace ${workspaceId} on ${normalizeServerUrl(url)}. Run \`draftet-app login --url ${normalizeServerUrl(url)}\`.`,
    );
  }

  if (workspace) {
    const matches = matchProfiles(all, { url, workspace });
    if (matches.length === 1) return matches[0];
    if (matches.length > 1) {
      const list = matches.map((m) => `${m.workspaceSlug || m.workspaceName} (${m.url})`).join(", ");
      throw new Error(`Multiple workspaces match "${workspace}": ${list}. Pass --url <serverUrl> to disambiguate.`);
    }
    if (!required) return null;
    throw new Error(`No logged-in workspace matches "${workspace}". Run \`draftet-app workspaces\` to see available logins.`);
  }

  if (url) {
    const matches = matchProfiles(all, { url });
    if (matches.length === 1) return matches[0];
    if (matches.length > 1) {
      const def = store.default ? store.profiles[store.default] : null;
      if (def && normalizeServerUrl(def.url) === normalizeServerUrl(url)) return def;
      const list = matches.map((m) => `${m.workspaceSlug || m.workspaceName} (${m.workspaceId})`).join(", ");
      throw new Error(
        `Multiple workspaces logged in on ${normalizeServerUrl(url)}: ${list}. Pass --workspace <slug> or set DRAFTET_WORKSPACE_ID in .env.local.`,
      );
    }
    if (!required) return null;
    throw new Error(`Not logged in to ${normalizeServerUrl(url)}. Run \`draftet-app login --url ${normalizeServerUrl(url)}\`.`);
  }

  if (store.default && store.profiles[store.default]) {
    return store.profiles[store.default];
  }
  return all[0];
}

/**
 * Resolves the auth token for app deploy / schema / codegen operations:
 *   1. `DRAFTET_DEPLOY_KEY` (`dk_deploy_...`) when configured (CI / single-app override)
 *   2. Matching logged-in CLI profile (`dk_cli_...`) from `~/.config/draftet-app/auth.json`
 */
export function resolveDeployToken(config, { workspace } = {}) {
  if (config.deployKey) {
    return { token: config.deployKey, source: "deploy_key", profile: null };
  }
  const profile = resolveProfile({
    url: config.url,
    workspaceId: config.workspaceId,
    workspace,
    required: false,
  });
  if (profile?.token) {
    return { token: profile.token, source: "cli", profile };
  }
  const urlHint = config.url ? ` --url ${config.url}` : " --url <serverUrl>";
  throw new Error(
    `Not authenticated for ${config.url || "this app"}. Run \`draftet-app login${urlHint}\` or set DRAFTET_DEPLOY_KEY=dk_deploy_... in .env.local.`,
  );
}

/**
 * Resolves the auth token for `draftet-app call` / `draftet-app preview`:
 *   1. Explicit `--key` or `DRAFTET_SERVER_KEY` (`dk_server_...`)
 *   2. Matching logged-in CLI profile (`dk_cli_...`)
 */
export function resolveCallToken(config, { key, workspace } = {}) {
  const explicit = String(key || config.serverKey || "").trim();
  if (explicit) {
    if (explicit.startsWith("dk_server_")) {
      return { token: explicit, kind: "server" };
    }
    if (explicit.startsWith("dk_cli_")) {
      return { token: explicit, kind: "cli" };
    }
    throw new Error(
      'Invalid key: expected a server key ("dk_server_...") or CLI token ("dk_cli_...").',
    );
  }
  const profile = resolveProfile({
    url: config.url,
    workspaceId: config.workspaceId,
    workspace,
    required: false,
  });
  if (profile?.token) {
    return { token: profile.token, kind: "cli", profile };
  }
  const urlHint = config.url ? ` --url ${config.url}` : " --url <serverUrl>";
  throw new Error(
    `Not authenticated to call functions. Run \`draftet-app login${urlHint}\` or set DRAFTET_SERVER_KEY=dk_server_... in .env.local.`,
  );
}
