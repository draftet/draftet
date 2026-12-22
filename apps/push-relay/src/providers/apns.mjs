import crypto from "node:crypto";
import fs from "node:fs";
import http2 from "node:http2";

function b64url(input) {
  return Buffer.from(input).toString("base64url");
}

/**
 * Builds an APNs wakeup payload using `mutable-content: 1` so the iOS Notification Service
 * Extension fetches real content directly from `serverUrl/api/notifications/wakeup/:id`.
 */
export function buildApnsWakeupPayload(wakeup) {
  return {
    aps: {
      "mutable-content": 1,
      "content-available": 1,
      badge: wakeup.badge,
      sound: "default",
      alert: {
        title: "New notification",
        body: "Open to view",
      },
    },
    draftet: {
      mode: "wakeup",
      notificationId: wakeup.notificationId,
      workspaceId: wakeup.workspaceId,
      serverUrl: wakeup.serverUrl,
    },
  };
}

export function createApnsProvider(env = process.env) {
  const keyId = env.APNS_KEY_ID || "";
  const teamId = env.APNS_TEAM_ID || "";
  const bundleId = env.APNS_BUNDLE_ID || "";
  const sandbox = env.APNS_SANDBOX === "true" || env.APNS_SANDBOX === "1";
  let privateKeyPem = env.APNS_KEY_P8 || "";

  if (!privateKeyPem && env.APNS_KEY_PATH) {
    privateKeyPem = fs.readFileSync(env.APNS_KEY_PATH, "utf8");
  }

  if (!keyId || !teamId || !bundleId || !privateKeyPem) {
    return null;
  }

  const host = sandbox ? "https://api.sandbox.push.apple.com" : "https://api.push.apple.com";
  let cachedJwt = null;
  let cachedJwtAt = 0;

  function getAuthToken() {
    const now = Math.floor(Date.now() / 1000);
    if (cachedJwt && now - cachedJwtAt < 45 * 60) {
      return cachedJwt;
    }

    const header = b64url(JSON.stringify({ alg: "ES256", kid: keyId }));
    const claims = b64url(JSON.stringify({ iss: teamId, iat: now }));
    const signingInput = `${header}.${claims}`;
    const sig = crypto.sign("sha256", Buffer.from(signingInput), {
      key: privateKeyPem,
      dsaEncoding: "ieee-p1363",
    });

    cachedJwt = `${signingInput}.${sig.toString("base64url")}`;
    cachedJwtAt = now;
    return cachedJwt;
  }

  return {
    name: sandbox ? "apns-sandbox" : "apns",
    async send(wakeup) {
      const body = JSON.stringify(buildApnsWakeupPayload(wakeup));
      const jwt = getAuthToken();

      return await new Promise((resolve, reject) => {
        const client = http2.connect(host);
        client.on("error", (err) => {
          client.close();
          reject(err);
        });

        const req = client.request({
          ":method": "POST",
          ":path": `/3/device/${encodeURIComponent(wakeup.token)}`,
          authorization: `bearer ${jwt}`,
          "apns-topic": bundleId,
          "apns-push-type": "alert",
          "apns-priority": "10",
          "apns-collapse-id": wakeup.collapseKey.slice(0, 64),
          "content-type": "application/json",
          "content-length": Buffer.byteLength(body),
        });

        let status = 500;
        let responseBody = "";
        req.setEncoding("utf8");
        req.on("response", (headers) => {
          status = Number(headers[":status"] ?? 500);
        });
        req.on("data", (chunk) => {
          responseBody += chunk;
        });
        req.on("end", () => {
          client.close();
          if (status >= 200 && status < 300) {
            resolve({ ok: true, status });
            return;
          }
          let reason = "";
          try {
            reason = JSON.parse(responseBody)?.reason || "";
          } catch {
            reason = responseBody;
          }
          if (status === 410 || reason === "Unregistered" || reason === "BadDeviceToken") {
            resolve({ ok: false, gone: true, status, reason });
            return;
          }
          resolve({ ok: false, gone: false, status, reason });
        });
        req.on("error", (err) => {
          client.close();
          reject(err);
        });

        req.end(body);
      });
    },
  };
}
