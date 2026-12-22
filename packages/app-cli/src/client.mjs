/**
 * Universal client SDK for Draftet Apps:
 *   - `createClient({ url, appId, accessToken })` for external OAuth 2.1 clients (Next.js,
 *     React, mobile): authenticates as the consenting workspace user and calls `public` functions.
 *   - `createServerClient({ url, appId, key })` for trusted backend servers (`dk_server_...`):
 *     full access to `public`, `app`, and `internal` functions (`ctx.auth === null`).
 *   - `getEmbeddedApp()` for in-workspace sandboxed UIs running inside `AppFrame`.
 */
function makeRpcClient(url, appId, bearerToken) {
  const base = `${String(url).replace(/\/+$/, "")}/api/app/v1/${encodeURIComponent(appId)}`;

  async function post(path, body) {
    const token = typeof bearerToken === "function" ? await bearerToken() : bearerToken;
    const res = await fetch(`${base}${path}`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify(body),
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok || data.status === "error") {
      throw new Error(data.error || `Request failed (${res.status})`);
    }
    return data.result;
  }

  return {
    query: (name, args = {}) => post("/query", { name, args }),
    mutation: (name, args = {}, opts = {}) =>
      post("/mutation", {
        name,
        args,
        requestId:
          opts.requestId ??
          (typeof crypto !== "undefined" && crypto.randomUUID ? crypto.randomUUID() : undefined),
      }),
    action: (name, args = {}) => post("/action", { name, args }),
  };
}

export function createClient({ url, appId, accessToken }) {
  return makeRpcClient(url, appId, accessToken);
}

export function createServerClient({ url, appId, key }) {
  if (typeof key !== "string" || !key.startsWith("dk_server_")) {
    throw new Error('createServerClient requires a server key starting with "dk_server_"');
  }
  return makeRpcClient(url, appId, key);
}

function base64Url(bytes) {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export async function createPkceChallenge() {
  const bytes = new Uint8Array(32);
  crypto.getRandomValues(bytes);
  const verifier = base64Url(bytes);
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(verifier));
  const challenge = base64Url(new Uint8Array(digest));
  return { verifier, challenge, method: "S256" };
}

export function buildAppAuthorizeUrl({ url, clientId, redirectUri, codeChallenge, state }) {
  const base = `${String(url).replace(/\/+$/, "")}/oauth/app/authorize`;
  const params = new URLSearchParams({
    response_type: "code",
    client_id: clientId,
    redirect_uri: redirectUri,
    code_challenge: codeChallenge,
    code_challenge_method: "S256",
    ...(state ? { state } : {}),
  });
  return `${base}?${params.toString()}`;
}

export async function exchangeAppCode({ url, clientId, redirectUri, code, codeVerifier }) {
  const res = await fetch(`${String(url).replace(/\/+$/, "")}/api/app/oauth/token`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      grant_type: "authorization_code",
      client_id: clientId,
      redirect_uri: redirectUri,
      code,
      code_verifier: codeVerifier,
    }),
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `Token exchange failed (${res.status})`);
  return data;
}

export async function refreshAppToken({ url, clientId, refreshToken }) {
  const res = await fetch(`${String(url).replace(/\/+$/, "")}/api/app/oauth/token`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      grant_type: "refresh_token",
      client_id: clientId,
      refresh_token: refreshToken,
    }),
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `Token refresh failed (${res.status})`);
  return data;
}

export async function revokeAppToken({ url, token }) {
  await fetch(`${String(url).replace(/\/+$/, "")}/api/app/oauth/revoke`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token }),
  });
}

export function getEmbeddedApp() {
  if (typeof window === "undefined" || !window.app) {
    throw new Error("window.app is only available inside an embedded Draftet App UI");
  }
  return window.app;
}
