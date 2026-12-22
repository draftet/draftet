import crypto from "node:crypto";
import http from "node:http";
import { createApnsProvider } from "./providers/apns.mjs";
import { createFcmProvider } from "./providers/fcm.mjs";
import { validateWakeupRequest } from "./wakeup.mjs";

const MAX_BODY_BYTES = 16 * 1024;

function constantTimeEquals(a, b) {
  const bufA = Buffer.from(a);
  const bufB = Buffer.from(b);
  if (bufA.length !== bufB.length) return false;
  return crypto.timingSafeEqual(bufA, bufB);
}

function sendJson(res, status, payload) {
  const body = JSON.stringify(payload);
  res.writeHead(status, {
    "content-type": "application/json; charset=utf-8",
    "content-length": Buffer.byteLength(body),
    "cache-control": "no-store",
  });
  res.end(body);
}

async function readJsonBody(req) {
  return await new Promise((resolve, reject) => {
    let bytes = 0;
    const chunks = [];
    req.on("data", (chunk) => {
      bytes += chunk.length;
      if (bytes > MAX_BODY_BYTES) {
        reject(Object.assign(new Error("payload_too_large"), { status: 413 }));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => {
      try {
        const text = Buffer.concat(chunks).toString("utf8");
        resolve(text ? JSON.parse(text) : {});
      } catch {
        reject(Object.assign(new Error("invalid_json"), { status: 400 }));
      }
    });
    req.on("error", reject);
  });
}

export function createRelayServer(options = {}) {
  const env = options.env || process.env;
  const authToken = options.authToken ?? (env.RELAY_AUTH_TOKEN || "");
  const dryRun = options.dryRun ?? (env.RELAY_DRY_RUN === "true" || env.RELAY_DRY_RUN === "1");
  const debugSinkEnabled = options.debugSink ?? (env.RELAY_DEBUG_SINK === "true" || env.RELAY_DEBUG_SINK === "1");
  const deliveredLog = [];

  const apns = options.apnsProvider !== undefined ? options.apnsProvider : dryRun ? null : createApnsProvider(env);
  const fcm = options.fcmProvider !== undefined ? options.fcmProvider : dryRun ? null : createFcmProvider(env);

  function authorize(req) {
    if (!authToken) return true;
    const header = req.headers.authorization || "";
    if (!header.startsWith("Bearer ")) return false;
    const provided = header.slice("Bearer ".length).trim();
    return provided.length > 0 && constantTimeEquals(provided, authToken);
  }

  function recordDelivery(entry) {
    if (!debugSinkEnabled) return;
    deliveredLog.push(entry);
    if (deliveredLog.length > 200) deliveredLog.shift();
  }

  const server = http.createServer(async (req, res) => {
    const url = new URL(req.url || "/", "http://localhost");

    if (req.method === "GET" && url.pathname === "/health") {
      sendJson(res, 200, {
        status: "ok",
        mode: "wakeup",
        providers: {
          ios: apns ? apns.name : "dry-run",
          android: fcm ? fcm.name : "dry-run",
        },
      });
      return;
    }

    if (debugSinkEnabled && req.method === "GET" && url.pathname === "/debug/deliveries") {
      if (!authorize(req)) {
        sendJson(res, 401, { status: "error", error: "unauthorized" });
        return;
      }
      sendJson(res, 200, { status: "ok", deliveries: deliveredLog });
      return;
    }

    if (req.method === "POST" && url.pathname === "/v1/push") {
      if (!authorize(req)) {
        sendJson(res, 401, { status: "error", error: "unauthorized" });
        return;
      }

      let rawBody;
      try {
        rawBody = await readJsonBody(req);
      } catch (err) {
        sendJson(res, err.status || 400, { status: "error", error: err.message || "invalid_json" });
        return;
      }

      const validated = validateWakeupRequest(rawBody);
      if (!validated.ok) {
        sendJson(res, validated.status, {
          status: "error",
          error: validated.error,
          detail: validated.detail,
        });
        return;
      }

      const wakeup = validated.value;
      const provider = wakeup.platform === "ios" ? apns : fcm;

      if (!provider) {
        recordDelivery({
          receivedAt: new Date().toISOString(),
          provider: "dry-run",
          wakeup,
        });
        sendJson(res, 200, {
          status: "ok",
          mode: "wakeup",
          provider: "dry-run",
          platform: wakeup.platform,
          notificationId: wakeup.notificationId,
        });
        return;
      }

      try {
        const result = await provider.send(wakeup);
        if (result.ok) {
          recordDelivery({
            receivedAt: new Date().toISOString(),
            provider: provider.name,
            wakeup,
          });
          sendJson(res, 200, {
            status: "ok",
            mode: "wakeup",
            provider: provider.name,
            platform: wakeup.platform,
            notificationId: wakeup.notificationId,
          });
          return;
        }

        if (result.gone) {
          sendJson(res, 410, {
            status: "error",
            error: "unregistered",
            reason: result.reason,
          });
          return;
        }

        sendJson(res, 502, {
          status: "error",
          error: "provider_error",
          upstreamStatus: result.status,
          reason: result.reason,
        });
      } catch (err) {
        sendJson(res, 502, {
          status: "error",
          error: "provider_transport_error",
          detail: err instanceof Error ? err.message : String(err),
        });
      }
      return;
    }

    sendJson(res, 404, { status: "error", error: "not_found" });
  });

  return { server, deliveredLog };
}
