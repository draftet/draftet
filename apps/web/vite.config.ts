import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import react from "@vitejs/plugin-react";
import { defineConfig, type Plugin } from "vite";

const port = Number(process.env.VITE_PORT ?? 5173);
const backend = `127.0.0.1:${process.env.BACKEND_PORT ?? 4000}`;

// Optional TLS cert/key for serving over HTTPS on non-localhost hosts (needed for OPFS and Web Locks).
const tlsCert = process.env.VITE_TLS_CERT;
const tlsKey = process.env.VITE_TLS_KEY;

/** Lists the files the app needs to open without a connection, for the service worker (`public/sw.js`). */
function precacheList(): Plugin {
  return {
    name: "precache-list",
    apply: "build",
    // The build of the database's worker is part of the app's.
    generateBundle(_options, bundle) {
      const files = Object.keys(bundle).filter((name) => /\.(js|css|wasm)$/.test(name)).sort().map((name) => `/${name}`);
      const entry = Object.values(bundle).find((file) => file.type === "chunk" && file.isEntry && file.facadeModuleId?.endsWith("index.html"));
      if (!entry) return;
      const version = createHash("sha256").update(files.join("\n")).digest("hex").slice(0, 16);
      this.emitFile({ type: "asset", fileName: "precache.json", source: JSON.stringify({ version, entry: entry.fileName, files }) });
    },
  };
}

export default defineConfig({
  plugins: [react(), precacheList()],
  // Its wasm is loaded next to the module, which pre-bundling would move.
  optimizeDeps: { exclude: ["@sqlite.org/sqlite-wasm"] },
  worker: { format: "es" },
  server: {
    port,
    strictPort: true,
    https: tlsCert && tlsKey ? { cert: readFileSync(tlsCert), key: readFileSync(tlsKey) } : undefined,
    proxy: {
      "/api": {
        target: `http://${backend}`,
        changeOrigin: true,
      },
      "/auth": {
        target: `http://${backend}`,
        changeOrigin: true,
      },
      "/socket": {
        target: `ws://${backend}`,
        ws: true,
      },
      "/agent-socket": {
        target: `ws://${backend}`,
        ws: true,
      },
      "/.well-known": {
        target: `http://${backend}`,
        changeOrigin: true,
      },
    },
  },
});
