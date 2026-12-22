// Service Worker for Web Push notifications (`Backend.Notifications.Push.WebPush`)

self.addEventListener("install", (event) => {
  event.waitUntil(self.skipWaiting());
});

self.addEventListener("activate", (event) => {
  event.waitUntil(self.clients.claim());
});

self.addEventListener("push", (event) => {
  let payload = {
    title: "New notification",
    body: "",
    targetUrl: "/inbox",
    tag: "n-notification",
    notificationId: null,
  };

  if (event.data) {
    try {
      const parsed = event.data.json();
      payload = {
        title: parsed.title || payload.title,
        body: parsed.body || "",
        targetUrl: parsed.targetUrl || "/inbox",
        tag: parsed.tag || payload.tag,
        notificationId: parsed.notificationId || null,
      };
    } catch {
      const text = event.data.text();
      if (text) payload.body = text;
    }
  }

  event.waitUntil(
    self.registration.showNotification(payload.title, {
      body: payload.body,
      tag: payload.tag,
      renotify: true,
      data: {
        targetUrl: payload.targetUrl,
        notificationId: payload.notificationId,
      },
    }),
  );
});

self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  const targetUrl = event.notification?.data?.targetUrl || "/inbox";

  event.waitUntil(
    self.clients.matchAll({ type: "window", includeUncontrolled: true }).then((windowClients) => {
      const resolvedUrl = new URL(targetUrl, self.location.origin).href;
      for (const client of windowClients) {
        if ("focus" in client) {
          client.postMessage({ type: "draftet:notification-click", targetUrl });
          return client.focus();
        }
      }
      if (self.clients.openWindow) {
        return self.clients.openWindow(resolvedUrl);
      }
      return undefined;
    }),
  );
});
