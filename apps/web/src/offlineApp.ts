import { isApp } from "./client/server";
import { useAppStore } from "./appStore";
import { keepTypedText } from "./cellDraft";
import { undecidedCount, useUnsentStore } from "./unsentStore";

/**
 * Lets the app open without a connection: the service worker (`public/sw.js`) keeps the files of
 * the version that runs. The mobile app has them with it.
 */
export function registerOfflineApp(): void {
  // Stored data is otherwise the browser's to delete when space runs low.
  void navigator.storage?.persist?.().catch(() => undefined);

  // Text typed a moment ago isn't stored yet; without persistent storage, nothing is.
  window.addEventListener("beforeunload", (event) => {
    const unsent = useUnsentStore.getState();
    const inMemory = unsent.persistent !== true;
    if (keepTypedText(inMemory)) return event.preventDefault();
    if (!inMemory) return;
    if (undecidedCount(unsent) > 0 || (unsent.changes?.waiting ?? 0) > 0 || useAppStore.getState().sync.pendingOutboxCount > 0) event.preventDefault();
  });

  if (!import.meta.env.PROD || isApp || !("serviceWorker" in navigator)) return;
  void navigator.serviceWorker
    .register("/sw.js", { scope: "/" })
    .then(() => navigator.serviceWorker.ready)
    // The worker's own file stays the same from version to version: it's told to look for a new one.
    .then((registration) => registration.active?.postMessage({ type: "draftet:keep-app" }))
    .catch(() => undefined);
}
