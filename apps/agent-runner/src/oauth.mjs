// Signing in to Draftet as an agent (OAuth 2.1 with PKCE): the runner
// registers itself, opens the browser on Draftet's authorization page and listens on a loopback port
// for the code (RFC 8252).
import { createHash, randomBytes } from "node:crypto";
import { createServer } from "node:http";
import { spawn } from "node:child_process";

const base64url = (buffer) => buffer.toString("base64url");

async function json(response, what) {
  const text = await response.text();
  let body;
  try {
    body = text ? JSON.parse(text) : {};
  } catch {
    body = { error: text };
  }
  if (!response.ok) throw new Error(`${what}: ${response.status} ${body.error_description || body.error || ""}`.trim());
  return body;
}

export async function discover(url) {
  const origin = new URL(url).origin;
  return json(await fetch(`${origin}/.well-known/oauth-authorization-server`), "Draftet's OAuth metadata");
}

function openBrowser(url) {
  const command = process.platform === "darwin" ? "open" : process.platform === "win32" ? "explorer" : "xdg-open";
  try {
    spawn(command, [url], { stdio: "ignore", detached: true }).on("error", () => {}).unref();
  } catch {
    // Printed anyway.
  }
}

/** Registers, has someone allow the runner in the browser, and exchanges the code for tokens. */
export async function signIn(url, { clientName, log }) {
  const metadata = await discover(url);
  const verifier = base64url(randomBytes(32));
  const challenge = base64url(createHash("sha256").update(verifier).digest());
  const state = base64url(randomBytes(16));

  const { server, port, code } = await listenForCode(state);
  const redirectUri = `http://127.0.0.1:${port}/callback`;

  try {
    const client = await json(
      await fetch(metadata.registration_endpoint, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ client_name: clientName, redirect_uris: [redirectUri] }),
      }),
      "Registering with Draftet",
    );

    const authorize = new URL(metadata.authorization_endpoint);
    authorize.search = new URLSearchParams({
      response_type: "code",
      client_id: client.client_id,
      redirect_uri: redirectUri,
      code_challenge: challenge,
      code_challenge_method: "S256",
      state,
    }).toString();

    log(`Allow the runner in your browser:\n\n  ${authorize}\n`);
    openBrowser(authorize.toString());

    const tokens = await exchange(metadata, {
      grant_type: "authorization_code",
      code: await code,
      code_verifier: verifier,
      client_id: client.client_id,
      redirect_uri: redirectUri,
    });

    return { issuer: metadata.issuer, tokenEndpoint: metadata.token_endpoint, clientId: client.client_id, ...tokens };
  } finally {
    server.close();
  }
}

function listenForCode(state) {
  return new Promise((resolveServer, rejectServer) => {
    let resolveCode;
    let rejectCode;
    const code = new Promise((resolve, reject) => {
      resolveCode = resolve;
      rejectCode = reject;
    });

    const server = createServer((request, response) => {
      const url = new URL(request.url, "http://127.0.0.1");
      if (url.pathname !== "/callback") {
        response.writeHead(404).end();
        return;
      }
      const ok = url.searchParams.get("state") === state && url.searchParams.get("code");
      response.writeHead(200, { "content-type": "text/plain; charset=utf-8" });
      response.end(ok ? "The runner is connected to Draftet. You can close this tab." : "The runner wasn't allowed. You can close this tab.");
      if (ok) resolveCode(url.searchParams.get("code"));
      else rejectCode(new Error(`Not allowed: ${url.searchParams.get("error") || "the answer didn't match"}`));
    });

    server.on("error", rejectServer);
    server.listen(0, "127.0.0.1", () => resolveServer({ server, port: server.address().port, code }));
  });
}

async function exchange(metadata, params) {
  const tokens = await json(
    await fetch(metadata.token_endpoint ?? metadata.tokenEndpoint, {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams(params).toString(),
    }),
    "Getting tokens from Draftet",
  );
  return {
    accessToken: tokens.access_token,
    refreshToken: tokens.refresh_token,
    expiresAt: Date.now() + tokens.expires_in * 1000,
  };
}

/** New tokens for the refresh token; Draftet replaces the refresh token too. */
export function refresh(config) {
  return exchange({ token_endpoint: config.tokenEndpoint }, {
    grant_type: "refresh_token",
    refresh_token: config.refreshToken,
    client_id: config.clientId,
  });
}
