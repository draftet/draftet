import assert from "node:assert/strict";
import test from "node:test";
import { buildApnsWakeupPayload } from "./providers/apns.mjs";
import { buildFcmWakeupPayload } from "./providers/fcm.mjs";
import { createRelayServer } from "./server.mjs";

async function startServer(options) {
  const { server, deliveredLog } = createRelayServer(options);
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const addr = server.address();
  const baseUrl = `http://127.0.0.1:${addr.port}`;
  return {
    baseUrl,
    deliveredLog,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

test("GET /health reports wakeup mode and configured providers", async () => {
  const ctx = await startServer({ dryRun: true });
  try {
    const res = await fetch(`${ctx.baseUrl}/health`);
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.equal(body.status, "ok");
    assert.equal(body.mode, "wakeup");
    assert.deepEqual(body.providers, { ios: "dry-run", android: "dry-run" });
  } finally {
    await ctx.close();
  }
});

test("POST /v1/push enforces bearer auth when RELAY_AUTH_TOKEN is configured", async () => {
  const ctx = await startServer({ dryRun: true, authToken: "secret-relay-token" });
  try {
    const payload = {
      mode: "wakeup",
      platform: "ios",
      token: "apns-device-token-1234",
      notificationId: "notif-1",
      workspaceId: "ws-1",
      serverUrl: "https://app.example.com",
      badge: 2,
    };

    const unauth = await fetch(`${ctx.baseUrl}/v1/push`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(payload),
    });
    assert.equal(unauth.status, 401);

    const ok = await fetch(`${ctx.baseUrl}/v1/push`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        authorization: "Bearer secret-relay-token",
      },
      body: JSON.stringify(payload),
    });
    assert.equal(ok.status, 200);
  } finally {
    await ctx.close();
  }
});

test("POST /v1/push rejects content fields in wakeup mode", async () => {
  const ctx = await startServer({ dryRun: true });
  try {
    for (const forbidden of [
      { title: "Secret page" },
      { body: "Private message text" },
      { snippet: "Confidential" },
      { mode: "content" },
    ]) {
      const res = await fetch(`${ctx.baseUrl}/v1/push`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          mode: "wakeup",
          platform: "android",
          token: "fcm-device-token-1234",
          notificationId: "notif-2",
          workspaceId: "ws-1",
          serverUrl: "https://selfhosted.example.com",
          ...forbidden,
        }),
      });
      assert.equal(res.status, 400);
      const body = await res.json();
      assert.equal(body.error, "wakeup_only_violation");
    }
  } finally {
    await ctx.close();
  }
});

test("POST /v1/push forwards to provider and translates gone token into HTTP 410", async () => {
  const received = [];
  const ctx = await startServer({
    apnsProvider: {
      name: "mock-apns",
      async send(wakeup) {
        received.push(wakeup);
        if (wakeup.token === "stale-token-9999") {
          return { ok: false, gone: true, status: 410, reason: "Unregistered" };
        }
        return { ok: true, status: 200 };
      },
    },
    fcmProvider: null,
  });

  try {
    const okRes = await fetch(`${ctx.baseUrl}/v1/push`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        mode: "wakeup",
        platform: "ios",
        token: "valid-token-1234",
        notificationId: "notif-3",
        workspaceId: "ws-1",
        serverUrl: "https://app.example.com",
        badge: 4,
        collapseKey: "draftet:ws-1:page-1",
      }),
    });
    assert.equal(okRes.status, 200);
    assert.equal(received.length, 1);
    assert.equal(received[0].notificationId, "notif-3");

    const goneRes = await fetch(`${ctx.baseUrl}/v1/push`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        mode: "wakeup",
        platform: "ios",
        token: "stale-token-9999",
        notificationId: "notif-4",
        workspaceId: "ws-1",
        serverUrl: "https://app.example.com",
      }),
    });
    assert.equal(goneRes.status, 410);
    const goneBody = await goneRes.json();
    assert.equal(goneBody.error, "unregistered");
  } finally {
    await ctx.close();
  }
});

test("APNs and FCM builders produce wakeup-only payloads without user content", () => {
  const wakeup = {
    mode: "wakeup",
    platform: "ios",
    token: "tok-1234",
    notificationId: "n-123",
    workspaceId: "w-456",
    serverUrl: "https://my.server.dev",
    badge: 3,
    collapseKey: "draftet:w-456:r-789",
  };

  const apns = buildApnsWakeupPayload(wakeup);
  assert.equal(apns.aps["mutable-content"], 1);
  assert.equal(apns.aps.badge, 3);
  assert.deepEqual(apns.draftet, {
    mode: "wakeup",
    notificationId: "n-123",
    workspaceId: "w-456",
    serverUrl: "https://my.server.dev",
  });

  const fcm = buildFcmWakeupPayload({ ...wakeup, platform: "android" });
  assert.equal(fcm.message.notification, undefined);
  assert.equal(fcm.message.android.priority, "HIGH");
  assert.deepEqual(fcm.message.data, {
    mode: "wakeup",
    notificationId: "n-123",
    workspaceId: "w-456",
    serverUrl: "https://my.server.dev",
    badge: "3",
  });
});
