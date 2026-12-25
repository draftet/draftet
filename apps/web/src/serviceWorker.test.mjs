import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import vm from "node:vm";

const source = await readFile(new URL("../public/sw.js", import.meta.url), "utf8");

/** The service worker with caches in memory and the server's files as given; `server.files = null`: no connection. */
function worker(files) {
  const server = { files };
  const stores = new Map();
  const path = (request) => new URL(typeof request === "string" ? request : request.url, "https://app.test").pathname;
  const open = async (name) => {
    if (!stores.has(name)) stores.set(name, new Map());
    const store = stores.get(name);
    return {
      match: async (request) => store.get(path(request))?.clone(),
      put: async (request, response) => void store.set(path(request), response),
    };
  };
  const listeners = {};
  const context = vm.createContext({
    URL,
    Response,
    setTimeout: (run) => setTimeout(run, 20),
    fetch: async (request) => {
      if (!server.files) throw new TypeError("offline");
      const body = server.files[path(request)];
      return body === undefined ? new Response("", { status: 404 }) : new Response(body);
    },
    caches: {
      open,
      keys: async () => [...stores.keys()],
      delete: async (name) => stores.delete(name),
      match: async (request) => {
        for (const store of stores.values()) if (store.has(path(request))) return store.get(path(request)).clone();
        return undefined;
      },
    },
    self: { location: { origin: "https://app.test" }, addEventListener: (type, listener) => void (listeners[type] = listener) },
  });
  vm.runInContext(source, context);

  return {
    server,
    stores,
    async keep() {
      let done;
      listeners.message({ data: { type: "draftet:keep-app" }, waitUntil: (promise) => void (done = promise) });
      await done;
    },
    async open(url, { mode = "navigate", destination = "document" } = {}) {
      let answer = null;
      listeners.fetch({ request: { method: "GET", url: `https://app.test${url}`, mode, destination }, respondWith: (response) => void (answer = response) });
      return answer && (await answer).text();
    },
  };
}

const version = (n) => ({
  "/": `<script src="/assets/index-${n}.js">`,
  "/p/1": `<script src="/assets/index-${n}.js">`,
  "/precache.json": JSON.stringify({ version: String(n), entry: `assets/index-${n}.js`, files: [`/assets/index-${n}.js`] }),
  [`/assets/index-${n}.js`]: `code ${n}`,
});

test("the app opens without a connection, with the version stored last", async () => {
  const app = worker(version(1));
  await app.keep();
  app.server.files = version(2);
  await app.keep();
  app.server.files = null;
  assert.match(await app.open("/p/1"), /index-2/);
  assert.equal(await app.open("/assets/index-2.js", { mode: "cors", destination: "script" }), "code 2");
  // A tab still on the version before.
  assert.equal(await app.open("/assets/index-1.js", { mode: "cors", destination: "script" }), "code 1");
});

test("a version that couldn't be stored whole isn't used", async () => {
  const app = worker(version(1));
  await app.keep();
  const broken = version(2);
  delete broken["/assets/index-2.js"];
  app.server.files = broken;
  await app.keep();
  app.server.files = null;
  assert.match(await app.open("/"), /index-1/);
});

test("only the last two versions stay", async () => {
  const app = worker(version(1));
  for (const n of [1, 2, 3]) {
    app.server.files = version(n);
    await app.keep();
  }
  assert.deepEqual([...app.stores.keys()].filter((name) => name.startsWith("app-")), ["app-2", "app-3"]);
});

test("after a rollback the version the server has is the one that opens", async () => {
  const app = worker(version(1));
  for (const n of [1, 2, 1]) {
    app.server.files = version(n);
    await app.keep();
  }
  app.server.files = null;
  assert.match(await app.open("/"), /index-1/);
});

test("a version that was never complete goes with the next one", async () => {
  const broken = version(1);
  delete broken["/assets/index-1.js"];
  broken["/precache.json"] = JSON.stringify({ version: "1", entry: "assets/index-1.js", files: ["/precache.json", "/assets/index-1.js"] });
  const app = worker(broken);
  await app.keep();
  app.server.files = version(2);
  await app.keep();
  assert.deepEqual([...app.stores.keys()].filter((name) => name.startsWith("app-")), ["app-2"]);
});

test("the server's page is shown while it answers, and its own pages are left alone", async () => {
  const app = worker(version(1));
  await app.keep();
  app.server.files = version(2);
  assert.match(await app.open("/p/1"), /index-2/);
  assert.equal(await app.open("/auth/oidc/x"), null);
  assert.equal(await app.open("/api/files/1"), null);
});
