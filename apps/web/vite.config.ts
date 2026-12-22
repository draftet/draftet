import { readFileSync } from "node:fs";
import react from "@vitejs/plugin-react";
import { defineConfig } from "vite";

const port = Number(process.env.VITE_PORT ?? 5173);
const backend = `127.0.0.1:${process.env.BACKEND_PORT ?? 4000}`;

// Optional TLS cert/key for serving over HTTPS on non-localhost hosts (needed for OPFS and Web Locks).
const tlsCert = process.env.VITE_TLS_CERT;
const tlsKey = process.env.VITE_TLS_KEY;

export default defineConfig({
  plugins: [react()],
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
