import crypto from "node:crypto";
import fs from "node:fs";

function b64url(input) {
  return Buffer.from(input).toString("base64url");
}

/**
 * Builds an FCM HTTP v1 high-priority data-only wakeup message so Android wakes the app's
 * messaging service to fetch the actual notification directly from `serverUrl`.
 */
export function buildFcmWakeupPayload(wakeup) {
  return {
    message: {
      token: wakeup.token,
      android: {
        priority: "HIGH",
        collapse_key: wakeup.collapseKey.slice(0, 64),
      },
      data: {
        mode: "wakeup",
        notificationId: wakeup.notificationId,
        workspaceId: wakeup.workspaceId,
        serverUrl: wakeup.serverUrl,
        badge: String(wakeup.badge),
      },
    },
  };
}

export function createFcmProvider(env = process.env) {
  let rawJson = env.FCM_SERVICE_ACCOUNT_JSON || "";
  if (!rawJson && env.FCM_SERVICE_ACCOUNT_PATH) {
    rawJson = fs.readFileSync(env.FCM_SERVICE_ACCOUNT_PATH, "utf8");
  }
  if (!rawJson) return null;

  const sa = JSON.parse(rawJson);
  const projectId = sa.project_id;
  const clientEmail = sa.client_email;
  const privateKey = sa.private_key;
  const tokenUri = sa.token_uri || "https://oauth2.googleapis.com/token";

  if (!projectId || !clientEmail || !privateKey) {
    return null;
  }

  let cachedToken = null;
  let cachedExpiresAt = 0;

  async function getAccessToken() {
    const now = Math.floor(Date.now() / 1000);
    if (cachedToken && now < cachedExpiresAt - 300) {
      return cachedToken;
    }

    const header = b64url(JSON.stringify({ alg: "RS256", typ: "JWT" }));
    const claims = b64url(
      JSON.stringify({
        iss: clientEmail,
        scope: "https://www.googleapis.com/auth/firebase.messaging",
        aud: tokenUri,
        iat: now,
        exp: now + 3600,
      }),
    );
    const signingInput = `${header}.${claims}`;
    const sig = crypto.sign("RSA-SHA256", Buffer.from(signingInput), privateKey);
    const assertion = `${signingInput}.${sig.toString("base64url")}`;

    const resp = await fetch(tokenUri, {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
        assertion,
      }),
    });

    if (!resp.ok) {
      throw new Error(`FCM OAuth token exchange failed: HTTP ${resp.status}`);
    }
    const json = await resp.json();
    cachedToken = json.access_token;
    cachedExpiresAt = now + Number(json.expires_in || 3600);
    return cachedToken;
  }

  const endpoint = `https://fcm.googleapis.com/v1/projects/${encodeURIComponent(projectId)}/messages:send`;

  return {
    name: "fcm",
    async send(wakeup) {
      const accessToken = await getAccessToken();
      const resp = await fetch(endpoint, {
        method: "POST",
        headers: {
          authorization: `Bearer ${accessToken}`,
          "content-type": "application/json",
        },
        body: JSON.stringify(buildFcmWakeupPayload(wakeup)),
      });

      if (resp.ok) {
        return { ok: true, status: resp.status };
      }

      const text = await resp.text();
      let errorCode = "";
      try {
        const parsed = JSON.parse(text);
        const details = parsed?.error?.details || [];
        const fcmDetail = details.find((d) => typeof d?.errorCode === "string");
        errorCode = fcmDetail?.errorCode || parsed?.error?.status || "";
      } catch {
        errorCode = text;
      }

      if (resp.status === 404 || errorCode === "UNREGISTERED") {
        return { ok: false, gone: true, status: 410, reason: errorCode || "UNREGISTERED" };
      }

      return { ok: false, gone: false, status: resp.status, reason: errorCode || text };
    },
  };
}
