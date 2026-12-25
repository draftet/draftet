// An app (`AppFrame`, `Backend.Apps`): its bundled UI runs in a sandboxed frame without
// network access (`htmlFrame.mjs`). All data access goes through the app's Convex-style server
// functions (`window.app` / `window.functions`) over `postMessage`.

import { frameDocument } from "./htmlFrame.mjs";

export const BRIDGE_SOURCE = "draftet-app";

function escapeScriptJson(value) {
  return JSON.stringify(value).replace(/</g, "\\u003c");
}

function buildBridgeScript(context) {
  return `(() => {
  const source = ${JSON.stringify(BRIDGE_SOURCE)};
  const context = ${escapeScriptJson(context)};
  const pending = new Map();
  const subscriptions = new Map();
  let next = 0;
  const send = (message) => parent.postMessage({ source, ...message }, "*");
  const handle = (data) => {
    if (data.subscription !== undefined) {
      const subscription = subscriptions.get(data.subscription);
      if (!subscription) return;
      if (data.error) subscription.onError?.(new Error(data.error));
      else subscription.onResult(data.result);
      return;
    }
    const call = pending.get(data.id);
    if (!call) return;
    pending.delete(data.id);
    if (data.error) call.reject(new Error(data.error));
    else call.resolve(data.result);
  };
  addEventListener("message", (event) => {
    const data = event.data;
    if (event.source !== parent || !data || data.source !== source || !Array.isArray(data.batch)) return;
    for (const message of data.batch) {
      try {
        handle(message);
      } catch (error) {
        setTimeout(() => { throw error; });
      }
    }
  });
  const call = (method, args) => new Promise((resolve, reject) => {
    const id = ++next;
    pending.set(id, { resolve, reject });
    send({ id, method, args });
  });
  const watch = (method, args, onResult, onError) => {
    const id = ++next;
    subscriptions.set(id, { onResult, onError });
    send({ id, method, args });
    return () => {
      subscriptions.delete(id);
      send({ id, method: "unsubscribe", args: {} });
    };
  };
  const fnApi = {
    query: (name, args = {}) => call("fn:query", { name, args }),
    mutation: (name, args = {}, { offline = false } = {}) => call("fn:mutation", offline ? { name, args, offline } : { name, args }),
    action: (name, args = {}) => call("fn:action", { name, args }),
    subscribe: (name, args, onResult, onError) => {
      if (typeof args === "function") {
        onError = onResult;
        onResult = args;
        args = {};
      }
      return watch("fn:subscribe", { name, args: args ?? {} }, onResult, onError);
    },
  };
  const resolvedFiles = new Map();
  const resolveFile = async (fileId) => {
    if (typeof fileId !== "string" || !fileId.trim()) return null;
    const key = fileId.trim();
    if (resolvedFiles.has(key)) return resolvedFiles.get(key);
    const loaded = await call("app:resolveFile", { fileId: key });
    if (!loaded || !loaded.bytes) return null;
    const blob = new Blob([loaded.bytes], { type: loaded.contentType || "application/octet-stream" });
    const url = URL.createObjectURL(blob);
    resolvedFiles.set(key, url);
    return url;
  };
  const uploadFile = async (file, opts) => {
    if (!file || typeof file.arrayBuffer !== "function") {
      throw new TypeError("uploadFile expects a File or Blob");
    }
    const uploadToken =
      typeof opts === "string"
        ? opts
        : opts && typeof opts === "object" && typeof opts.uploadToken === "string"
          ? opts.uploadToken
          : undefined;
    const bytes = await file.arrayBuffer();
    return call("app:uploadFile", {
      name: typeof file.name === "string" && file.name ? file.name : "image",
      type: typeof file.type === "string" ? file.type : "",
      bytes,
      ...(uploadToken ? { uploadToken } : {}),
    });
  };
  window.functions = Object.freeze({ ...fnApi });
  window.app = Object.freeze({
    ...fnApi,
    user: context.user ? Object.freeze({ ...context.user }) : null,
    props: Object.freeze({ ...(context.props || {}) }),
    entry: context.entry || "main",
    get theme() { return window.draftetTheme || "light"; },
    onThemeChange: (cb) => (typeof window.onThemeChange === "function" ? window.onThemeChange(cb) : () => {}),
    openRow: (rowId) => send({ method: "openRow", args: { rowId } }),
    listUsers: (query = "") => call("app:listUsers", { query: String(query || "") }),
    resolveFile,
    uploadFile,
  });
})();`;
}

/**
 * The framed HTML document of an app UI entry, with its theme and `window.app` / `window.functions`
 * bridge injected into the head.
 */
export function appDocument(html, themeCss, context = {}) {
  const bridge = buildBridgeScript({
    user: context.user ?? null,
    props: context.props ?? {},
    entry: context.entry ?? "main",
  });
  return frameDocument(html, {
    theme: themeCss,
    head: `<script>${bridge}</script>`,
    allowExternalImages: Boolean(context.allowExternalImages),
  });
}
