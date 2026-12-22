import http from "node:http";
import { resolveProfile } from "./auth.mjs";
import { bundleUiEntry } from "./bundler.mjs";
import { createClient, createServerClient } from "./client.mjs";
import { loadConfig } from "./config.mjs";

const LIGHT_THEME_CSS = `:root{--color-scheme:light;--background:#ffffff;--foreground:#171717;--muted:#f5f5f5;--muted-foreground:#6b6b6b;--card:#fafafa;--card-foreground:#171717;--popover:#ffffff;--popover-foreground:#171717;--secondary:#f5f5f5;--secondary-foreground:#171717;--hover:rgba(0,0,0,0.04);--active:rgba(0,0,0,0.08);--border:#e5e5e5;--border-subtle:#ececec;--border-faint:#f2f2f2;--input:#e5e5e5;--ring:#2563eb;--selection:rgba(37,99,235,0.16);--primary:#171717;--primary-hover:#333333;--primary-foreground:#ffffff;--accent:#2563eb;--accent-hover:#1d4ed8;--accent-foreground:#ffffff;--accent-surface:#eff6ff;--accent-border:#bfdbfe;--info:#2563eb;--info-foreground:#ffffff;--destructive:#dc2626;--destructive-foreground:#ffffff;--destructive-surface:#fef2f2;--destructive-border:#fecaca;--success:#16a34a;--success-foreground:#ffffff;--success-surface:#f0fdf4;--success-border:#bbf7d0;--warning:#d97706;--warning-foreground:#ffffff;--warning-surface:#fffbeb;--warning-border:#fde68a;--code-background:#f5f5f5;--shadow-focus:0 0 0 3px rgba(37,99,235,0.18);--shadow-sm:0 1px 2px rgba(0,0,0,0.05),0 0 0 1px rgba(0,0,0,0.04);--shadow-md:0 4px 12px rgba(0,0,0,0.08),0 0 0 1px rgba(0,0,0,0.05);--chart-1:#1d4ed8;--chart-2:#0d9488;--chart-3:#d97706;--chart-4:#9333ea;--chart-5:#e11d48;--chart-6:#65a30d;--radius:8px;--radius-sm:6px;--radius-xs:4px;--font-sans:ui-sans-serif,system-ui,-apple-system,Segoe UI,Roboto,sans-serif;--font-mono:ui-monospace,SFMono-Regular,Menlo,monospace;--tone-gray:#525252;--tone-gray-bg:#f5f5f5;--tone-brown:#7c2d12;--tone-brown-bg:#ffedd5;--tone-orange:#c2410c;--tone-orange-bg:#ffedd5;--tone-yellow:#a16207;--tone-yellow-bg:#fef9c3;--tone-green:#15803d;--tone-green-bg:#dcfce7;--tone-blue:#1d4ed8;--tone-blue-bg:#dbeafe;--tone-purple:#7e22ce;--tone-purple-bg:#f3e8ff;--tone-pink:#be185d;--tone-pink-bg:#fce7f3;--tone-red:#b91c1c;--tone-red-bg:#fee2e2;}`;

const DARK_THEME_CSS = `:root{--color-scheme:dark;--background:#141414;--foreground:#ececec;--muted:#1f1f1f;--muted-foreground:#9a9a9a;--card:#1b1b1b;--card-foreground:#ececec;--popover:#1b1b1b;--popover-foreground:#ececec;--secondary:#1f1f1f;--secondary-foreground:#ececec;--hover:rgba(255,255,255,0.06);--active:rgba(255,255,255,0.1);--border:#2e2e2e;--border-subtle:#262626;--border-faint:#202020;--input:#2e2e2e;--ring:#60a5fa;--selection:rgba(96,165,250,0.22);--primary:#ececec;--primary-hover:#d4d4d4;--primary-foreground:#141414;--accent:#60a5fa;--accent-hover:#93c5fd;--accent-foreground:#0a0a0a;--accent-surface:#172554;--accent-border:#1e3a8a;--info:#60a5fa;--info-foreground:#0a0a0a;--destructive:#f87171;--destructive-foreground:#0a0a0a;--destructive-surface:#450a0a;--destructive-border:#7f1d1d;--success:#4ade80;--success-foreground:#0a0a0a;--success-surface:#052e16;--success-border:#14532d;--warning:#fbbf24;--warning-foreground:#0a0a0a;--warning-surface:#451a03;--warning-border:#78350f;--code-background:#1e1e1e;--shadow-focus:0 0 0 3px rgba(96,165,250,0.25);--shadow-sm:0 1px 2px rgba(0,0,0,0.3),inset 0 0 0 1px rgba(255,255,255,0.06);--shadow-md:0 6px 16px rgba(0,0,0,0.4),inset 0 0 0 1px rgba(255,255,255,0.07);--chart-1:#60a5fa;--chart-2:#2dd4bf;--chart-3:#fbbf24;--chart-4:#c084fc;--chart-5:#fb7185;--chart-6:#a3e635;--radius:8px;--radius-sm:6px;--radius-xs:4px;--font-sans:ui-sans-serif,system-ui,-apple-system,Segoe UI,Roboto,sans-serif;--font-mono:ui-monospace,SFMono-Regular,Menlo,monospace;--tone-gray:#a3a3a3;--tone-gray-bg:#262626;--tone-brown:#fdba74;--tone-brown-bg:#431407;--tone-orange:#fb923c;--tone-orange-bg:#431407;--tone-yellow:#fde047;--tone-yellow-bg:#422006;--tone-green:#4ade80;--tone-green-bg:#052e16;--tone-blue:#60a5fa;--tone-blue-bg:#172554;--tone-purple:#c084fc;--tone-purple-bg:#3b0764;--tone-pink:#f472b6;--tone-pink-bg:#500724;--tone-red:#f87171;--tone-red-bg:#450a0a;}`;

const BASE_CSS =
  "html{box-sizing:border-box;padding:8px;color:var(--foreground);font-family:var(--font-sans);font-size:14px;line-height:1.5;-webkit-font-smoothing:antialiased;color-scheme:var(--color-scheme,light)}" +
  "*,*::before,*::after{box-sizing:inherit}body{margin:0;display:flow-root}::selection{background:var(--selection)}" +
  ":where(h1){margin:0 0 8px;font-size:20px;font-weight:700;letter-spacing:-.015em;line-height:1.25}" +
  ":where(h2){margin:0 0 6px;font-size:15px;font-weight:600;line-height:1.3}" +
  ":where(h3){margin:0 0 4px;font-size:14px;font-weight:600;line-height:1.35}" +
  ":where(p){margin:0}:where(hr){border:0;border-top:1px solid var(--border-faint);margin:12px 0}" +
  ":where(a){color:var(--accent)}:where(button,input,select,textarea){font:inherit;color:inherit}" +
  ":where(button){border:1px solid var(--border);border-radius:var(--radius-sm,6px);background:var(--background);padding:5px 12px;font-size:13px;font-weight:500;cursor:pointer}" +
  ":where(button[type=submit],button[data-variant=primary]){border-color:var(--primary);background:var(--primary);color:var(--primary-foreground)}" +
  ":where(input,select,textarea){border:1px solid var(--border);border-radius:var(--radius-sm,6px);background:var(--background);padding:5px 10px;font-size:13px}" +
  ":where(table){width:100%;border-collapse:collapse;font-size:13px}" +
  ":where(th){font-size:12px;font-weight:500;color:var(--muted-foreground);text-align:left;padding:6px 8px;border-bottom:1px solid var(--border-subtle)}" +
  ":where(td){padding:8px;border-bottom:1px solid var(--border-faint)}" +
  ":where([data-card]){background:var(--card);border:1px solid var(--border-subtle);border-radius:var(--radius,8px);padding:14px;box-shadow:var(--shadow-sm)}" +
  ":where([data-tabs]){display:flex;gap:4px;flex-wrap:wrap;border-bottom:1px solid var(--border-faint)}" +
  ":where([data-tabs] > button){border:0;border-bottom:2px solid transparent;border-radius:0;background:transparent;padding:6px 10px 8px;color:var(--muted-foreground);font-size:13px;font-weight:500}" +
  ":where([data-tabs] > button[aria-selected=true]){color:var(--foreground);border-bottom-color:var(--foreground)}" +
  ":where([data-badge]){display:inline-flex;align-items:center;gap:4px;padding:1px 8px;border-radius:999px;font-size:11px;font-weight:500;background:var(--muted);color:var(--muted-foreground)}" +
  ":where([data-badge][data-tone=blue]){background:var(--tone-blue-bg);color:var(--tone-blue)}" +
  ":where([data-badge][data-tone=green]){background:var(--tone-green-bg);color:var(--tone-green)}" +
  ":where([data-badge][data-tone=orange]){background:var(--tone-orange-bg);color:var(--tone-orange)}" +
  ":where([data-badge][data-tone=red]){background:var(--tone-red-bg);color:var(--tone-red)}";

function buildPreviewFrameDoc(html, entry, mode, props = {}) {
  const themeCss = mode === "dark" ? DARK_THEME_CSS : LIGHT_THEME_CSS;
  const safeProps = JSON.stringify(props && typeof props === "object" ? props : {}).replace(/</g, "\\u003c");
  const bridge = `(() => {
    const source = "draftet-app";
    let theme = ${JSON.stringify(mode)};
    const themeListeners = new Set();
    const pending = new Map();
    const subs = new Map();
    let next = 0;
    const send = (msg) => parent.postMessage({ source, ...msg }, "*");
    const setTheme = (nextMode, css) => {
      const s = document.getElementById("draftet-theme");
      if (s && css) s.textContent = css;
      if (nextMode !== theme) {
        theme = nextMode;
        window.draftetTheme = theme;
        for (const cb of themeListeners) { try { cb(theme); } catch {} }
      }
    };
    window.draftetTheme = theme;
    window.onThemeChange = (cb) => { themeListeners.add(cb); return () => themeListeners.delete(cb); };
    addEventListener("message", (event) => {
      const d = event.data;
      if (!d) return;
      if (d.n === "theme" && typeof d.css === "string") {
        setTheme(d.mode === "dark" ? "dark" : "light", d.css);
        return;
      }
      if (d.source !== source || !Array.isArray(d.batch)) return;
      for (const msg of d.batch) {
        if (msg.subscription !== undefined) {
          const sub = subs.get(msg.subscription);
          if (!sub) continue;
          if (msg.error) sub.onError?.(new Error(msg.error));
          else sub.onResult(msg.result);
        } else {
          const call = pending.get(msg.id);
          if (!call) continue;
          pending.delete(msg.id);
          if (msg.error) call.reject(new Error(msg.error));
          else call.resolve(msg.result);
        }
      }
    });
    const call = (method, args) => new Promise((resolve, reject) => {
      const id = ++next;
      pending.set(id, { resolve, reject });
      send({ id, method, args });
    });
    const fnApi = {
      query: (name, args = {}) => call("fn:query", { name, args }),
      mutation: (name, args = {}) => call("fn:mutation", { name, args }),
      action: (name, args = {}) => call("fn:action", { name, args }),
      subscribe: (name, args, onResult, onError) => {
        if (typeof args === "function") { onError = onResult; onResult = args; args = {}; }
        const id = ++next;
        subs.set(id, { onResult, onError });
        send({ id, method: "fn:subscribe", args: { name, args: args ?? {} } });
        return () => { subs.delete(id); };
      },
    };
    window.functions = Object.freeze({ ...fnApi });
    window.app = Object.freeze({
      ...fnApi,
      user: Object.freeze({ id: "preview-user", name: "Preview User", email: "preview@local", avatar: null, canEdit: true, canManage: true, groups: [] }),
      props: Object.freeze(${safeProps}),
      entry: ${JSON.stringify(entry)},
      get theme() { return theme; },
      onThemeChange: window.onThemeChange,
      openRow: (rowId) => send({ method: "openRow", args: { rowId } }),
      listUsers: () => Promise.resolve([{ id: "preview-user", name: "Preview User", avatar: null, agent: false }]),
      resolveFile: () => Promise.resolve(null),
      uploadFile: () => Promise.reject(new Error("File upload is not available in local preview")),
    });
    const reportSize = () => {
      const h = Math.ceil(Math.max(document.body?.scrollHeight || 0, document.documentElement.scrollHeight) + 16);
      parent.postMessage({ draftet: "size", height: h }, "*");
    };
    if (window.ResizeObserver) {
      const ro = new ResizeObserver(reportSize);
      ro.observe(document.documentElement);
      document.addEventListener("DOMContentLoaded", () => { if (document.body) ro.observe(document.body); reportSize(); });
    }
    addEventListener("load", reportSize);
  })();`;
  return `<!doctype html><meta charset="utf-8"><style id="draftet-theme">${themeCss}</style><style>${BASE_CSS}</style><script>${bridge}</script>${html}`;
}

function buildShellHtml({ entries, activeEntry, initialProps, hasLiveBackend }) {
  const initialPropsJson = JSON.stringify(initialProps ?? {});
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>draftet-app preview — ${activeEntry}</title>
<style>
  * { box-sizing: border-box; }
  body { margin: 0; font-family: ui-sans-serif, system-ui, -apple-system, sans-serif; background: #f5f5f5; color: #171717; }
  body.dark { background: #0c0c0c; color: #ececec; }
  .bar { display: flex; align-items: center; gap: 10px; padding: 10px 16px; border-bottom: 1px solid rgba(128,128,128,.2); font-size: 13px; flex-wrap: wrap; }
  .bar strong { font-size: 13px; margin-right: 4px; }
  .bar select, .bar button, .bar input { font: inherit; padding: 4px 10px; border-radius: 6px; border: 1px solid rgba(128,128,128,.3); background: transparent; color: inherit; }
  .bar select, .bar button { cursor: pointer; }
  .bar input { min-width: 160px; font-family: ui-monospace, monospace; font-size: 12px; }
  .bar .pill { margin-left: auto; font-size: 12px; opacity: .75; }
  .stage { display: flex; justify-content: center; padding: 24px 16px; }
  .card { width: 720px; max-width: 100%; background: #ffffff; border: 1px solid rgba(128,128,128,.2); border-radius: 10px; overflow: hidden; }
  body.dark .card { background: #141414; }
  iframe { width: 100%; min-height: 220px; border: 0; display: block; }
  .log { max-width: 720px; margin: 0 auto 24px; font-family: ui-monospace, monospace; font-size: 12px; opacity: .75; padding: 0 16px; white-space: pre-wrap; }
</style>
</head>
<body>
  <div class="bar">
    <strong>draftet-app preview</strong>
    <select id="entry">${entries.map((e) => `<option value="${e}"${e === activeEntry ? " selected" : ""}>${e}</option>`).join("")}</select>
    <select id="width">
      <option value="720px">Column (720px)</option>
      <option value="1040px">Wide (1040px)</option>
      <option value="380px">Mobile (380px)</option>
      <option value="100%">Full width</option>
    </select>
    <input id="props" placeholder='props JSON e.g. {"tab":"plan"}' value=${JSON.stringify(initialPropsJson)} title="Embed props passed as window.app.props" />
    <button id="theme">Dark mode</button>
    <button id="reload">Reload</button>
    <span class="pill">${hasLiveBackend ? "Live RPC via DRAFTET_SERVER_KEY" : "Offline preview (set DRAFTET_SERVER_KEY for live RPC)"}</span>
  </div>
  <div class="stage"><div id="card" class="card"><iframe id="frame"></iframe></div></div>
  <div id="log" class="log"></div>
<script>
  const LIGHT = ${JSON.stringify(LIGHT_THEME_CSS)};
  const DARK = ${JSON.stringify(DARK_THEME_CSS)};
  const frame = document.getElementById("frame");
  const card = document.getElementById("card");
  const logEl = document.getElementById("log");
  const entrySel = document.getElementById("entry");
  const widthSel = document.getElementById("width");
  const propsInput = document.getElementById("props");
  const themeBtn = document.getElementById("theme");
  const params = new URLSearchParams(location.search);
  if (params.get("entry") && [...entrySel.options].some((o) => o.value === params.get("entry"))) {
    entrySel.value = params.get("entry");
  }
  if (params.get("props")) propsInput.value = params.get("props");
  let mode = params.get("mode") === "dark" ? "dark" : "light";
  if (mode === "dark") {
    document.body.classList.add("dark");
    themeBtn.textContent = "Light mode";
  }
  const log = (msg) => { logEl.textContent = (logEl.textContent ? logEl.textContent + "\\n" : "") + msg; };

  function loadFrame() {
    const propsParam = encodeURIComponent(propsInput.value.trim() || "{}");
    frame.src = "/frame?entry=" + encodeURIComponent(entrySel.value) + "&mode=" + mode + "&props=" + propsParam + "&t=" + Date.now();
  }

  entrySel.addEventListener("change", loadFrame);
  propsInput.addEventListener("change", loadFrame);
  document.getElementById("reload").addEventListener("click", loadFrame);
  widthSel.addEventListener("change", () => { card.style.width = widthSel.value; });
  themeBtn.addEventListener("click", () => {
    mode = mode === "light" ? "dark" : "light";
    document.body.classList.toggle("dark", mode === "dark");
    themeBtn.textContent = mode === "light" ? "Dark mode" : "Light mode";
    frame.contentWindow?.postMessage({ draftet: "theme", mode, css: mode === "dark" ? DARK : LIGHT }, "*");
  });

  window.addEventListener("message", async (event) => {
    if (event.source !== frame.contentWindow || !event.data) return;
    if (event.data.draftet === "size" && typeof event.data.height === "number") {
      frame.style.height = Math.max(120, Math.min(4000, event.data.height)) + "px";
      return;
    }
    if (event.data.source !== "draftet-app") return;
    const { id, method, args } = event.data;
    if (method === "openRow") { log("[openRow] " + args?.rowId); return; }
    if (method === "fn:query" || method === "fn:mutation" || method === "fn:action" || method === "fn:subscribe") {
      const kind = method === "fn:mutation" ? "mutation" : method === "fn:action" ? "action" : "query";
      try {
        const res = await fetch("/api/rpc", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ kind, name: args?.name, args: args?.args || {} }),
        });
        const data = await res.json();
        const key = method === "fn:subscribe" ? "subscription" : "id";
        if (!res.ok || data.error) {
          frame.contentWindow.postMessage({ source: "draftet-app", batch: [{ [key]: id, error: data.error || "RPC failed" }] }, "*");
        } else {
          frame.contentWindow.postMessage({ source: "draftet-app", batch: [{ [key]: id, result: data.result }] }, "*");
        }
      } catch (err) {
        const key = method === "fn:subscribe" ? "subscription" : "id";
        frame.contentWindow.postMessage({ source: "draftet-app", batch: [{ [key]: id, error: String(err) }] }, "*");
      }
    }
  });

  loadFrame();
</script>
</body>
</html>`;
}

export async function startPreviewServer({ rootDir, entry, props = {}, port = 4321, host = "127.0.0.1" }) {
  const config = await loadConfig(rootDir, { requireRemote: false });
  const entries = Object.keys(config.ui ?? {});
  if (entries.length === 0) {
    throw new Error("No UI entries found in ui/ to preview.");
  }
  const activeEntry = entry && config.ui[entry] ? entry : entries[0];
  const cliProfile =
    config.url && config.appId && !config.serverKey
      ? resolveProfile({ url: config.url, workspaceId: config.workspaceId, required: false })
      : null;
  const hasLiveBackend = Boolean(
    config.url && config.appId && (config.serverKey?.startsWith("dk_server_") || cliProfile?.token),
  );
  const client =
    config.url && config.appId && config.serverKey?.startsWith("dk_server_")
      ? createServerClient({ url: config.url, appId: config.appId, key: config.serverKey })
      : config.url && config.appId && cliProfile?.token
        ? createClient({ url: config.url, appId: config.appId, accessToken: cliProfile.token })
        : null;

  const server = http.createServer(async (req, res) => {
    try {
      const reqUrl = new URL(req.url || "/", `http://${host}:${port}`);
      if (reqUrl.pathname === "/") {
        const fresh = await loadConfig(rootDir, { requireRemote: false });
        const freshEntries = Object.keys(fresh.ui ?? {});
        res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
        res.end(
          buildShellHtml({
            entries: freshEntries.length ? freshEntries : entries,
            activeEntry,
            initialProps: props,
            hasLiveBackend,
          }),
        );
        return;
      }

      if (reqUrl.pathname === "/frame") {
        const fresh = await loadConfig(rootDir, { requireRemote: false });
        const reqEntry = reqUrl.searchParams.get("entry") || activeEntry;
        const mode = reqUrl.searchParams.get("mode") === "dark" ? "dark" : "light";
        let frameProps = props;
        const rawProps = reqUrl.searchParams.get("props");
        if (rawProps) {
          try {
            const parsed = JSON.parse(rawProps);
            if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) frameProps = parsed;
          } catch {
            // keep default props if invalid JSON while typing
          }
        }
        const filePath = fresh.ui?.[reqEntry];
        if (!filePath) {
          res.writeHead(404, { "Content-Type": "text/plain" });
          res.end(`Unknown UI entry: ${reqEntry}`);
          return;
        }
        const html = await bundleUiEntry(rootDir, filePath);
        res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
        res.end(buildPreviewFrameDoc(html, reqEntry, mode, frameProps));
        return;
      }

      if (reqUrl.pathname === "/api/rpc" && req.method === "POST") {
        const chunks = [];
        for await (const chunk of req) chunks.push(chunk);
        const body = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}");
        if (!client) {
          res.writeHead(400, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ error: "Set DRAFTET_URL, DRAFTET_APP_ID, and DRAFTET_SERVER_KEY in .env.local for live RPC in preview." }));
          return;
        }
        const result =
          body.kind === "mutation"
            ? await client.mutation(body.name, body.args || {})
            : body.kind === "action"
              ? await client.action(body.name, body.args || {})
              : await client.query(body.name, body.args || {});
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ result }));
        return;
      }

      res.writeHead(404, { "Content-Type": "text/plain" });
      res.end("Not found");
    } catch (err) {
      res.writeHead(500, { "Content-Type": "text/plain; charset=utf-8" });
      res.end(err instanceof Error ? err.stack || err.message : String(err));
    }
  });

  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(port, host, () => resolve());
  });

  const addr = server.address();
  const actualPort = typeof addr === "object" && addr ? addr.port : port;
  return {
    server,
    url: `http://${host}:${actualPort}`,
    entries,
    activeEntry,
    hasLiveBackend,
  };
}
