import { createRelayServer } from "./server.mjs";

const host = process.env.HOST || "0.0.0.0";
const port = Number(process.env.PORT || 4100);

const { server } = createRelayServer();

server.listen(port, host, () => {
  const mode = process.env.RELAY_DRY_RUN === "true" ? "dry-run" : "live/auto";
  console.log(`[push-relay] listening on http://${host}:${port} (wakeup mode, ${mode})`);
});

for (const signal of ["SIGINT", "SIGTERM"]) {
  process.on(signal, () => {
    server.close(() => process.exit(0));
  });
}
