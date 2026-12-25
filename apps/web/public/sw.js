// Service Worker: opens the app without a connection, and shows Web Push notifications
// (`Backend.Notifications.Push.WebPush`).

// Each version of the app has a cache of its own, `app-<version>`, with the files the build lists
// in `precache.json` and its page. `versions` says which one is current: the one the server had
// last, which after a rollback is an older one. The one before stays for tabs still on it.
const cachePrefix = "app-";
const versionsCache = "draftet-versions";
const navigationTimeoutMs = 5_000;

/** `{current, previous}`: the names of the caches with complete versions; empty before the first. */
async function versions() {
  const stored = await (await caches.open(versionsCache)).match("/versions");
  return stored ? stored.json() : {};
}

let keeping = Promise.resolve();

/** Stores the version the server has now, unless it's stored already. */
async function keepApp() {
  const answer = await fetch("/precache.json", { cache: "no-store" });
  if (!answer.ok) return;
  const { version, entry, files } = await answer.json();
  const name = `${cachePrefix}${version}`;
  const { current } = await versions();
  if (name === current) return;

  // After a rollback it's still here, unless the browser made room. What's there isn't loaded again.
  await storeVersion(name, entry, files);
  await (await caches.open(versionsCache)).put("/versions", new Response(JSON.stringify({ current: name, previous: current })));
  // Older ones, and those that were never complete.
  const unused = (await caches.keys()).filter((key) => key.startsWith(cachePrefix) && key !== name && key !== current);
  await Promise.all(unused.map((key) => caches.delete(key)));
}

async function storeVersion(name, entry, files) {
  const page = await fetch("/", { cache: "no-store" });
  // Another version was deployed in between: the next start stores that one.
  if (!page.ok || !(await page.clone().text()).includes(entry)) throw new Error("The page is of another version");

  const cache = await caches.open(name);
  for (let start = 0; start < files.length; start += 6) {
    await Promise.all(
      files.slice(start, start + 6).map(async (file) => {
        if (await cache.match(file)) return;
        const response = await fetch(file);
        if (!response.ok || response.headers.get("content-type")?.includes("text/html")) throw new Error(`${file} isn't available`);
        await cache.put(file, response);
      }),
    );
  }
  await cache.put("/", page);
}

/** The app's page: the server's while it answers, else the one stored last. */
async function openApp(request) {
  const stored = async () => {
    const { current } = await versions();
    return current ? (await caches.open(current)).match("/") : undefined;
  };
  const online = fetch(request).then((response) => (response.status >= 502 && response.status <= 504 ? Promise.reject(response) : response));
  // It may still fail once the stored page is shown.
  online.catch(() => undefined);
  const late = new Promise((resolve) => setTimeout(resolve, navigationTimeoutMs)).then(stored);
  try {
    return (await Promise.race([online, late])) ?? (await online);
  } catch (failure) {
    const page = await stored();
    if (page) return page;
    if (failure instanceof Response) return failure;
    throw failure;
  }
}

/** A built file: its name changes with its content, so a stored one is always right. */
async function openAsset(request) {
  const stored = await caches.match(request);
  if (stored) return stored;
  const response = await fetch(request);
  // Fonts and images aren't listed: those shown once are there offline too.
  if (response.status === 200 && !response.headers.get("content-type")?.includes("text/html")) {
    const { current } = await versions();
    if (current) await (await caches.open(current)).put(request, response.clone());
  }
  return response;
}

self.addEventListener("message", (event) => {
  if (event.data?.type !== "draftet:keep-app") return;
  keeping = keeping.then(keepApp).catch(() => undefined);
  event.waitUntil(keeping);
});

self.addEventListener("fetch", (event) => {
  const { request } = event;
  const url = new URL(request.url);
  if (request.method !== "GET" || url.origin !== self.location.origin) return;
  // The server's own pages (sign-in, files, OAuth metadata) are never the app's.
  if (/^\/(api|auth|socket|agent-socket|\.well-known)(\/|$)/.test(url.pathname)) return;
  if (request.mode === "navigate" && request.destination === "document") event.respondWith(openApp(request));
  else if (url.pathname.startsWith("/assets/")) event.respondWith(openAsset(request));
});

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
