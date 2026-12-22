import { Capacitor } from "@capacitor/core";

/** Running in the mobile app (apps/mobile), not a browser. */
export const isApp = Capacitor.isNativePlatform();

const serverKey = "draftet.server";

/**
 * The server's address, without a trailing slash. The web client is served by its server, so it's
 * empty there (or `VITE_API_URL`); the app is told the address at sign-in.
 */
export function serverUrl(): string {
  const stored = isApp ? localStorage.getItem(serverKey) : null;
  return (stored ?? import.meta.env.VITE_API_URL ?? "").replace(/\/$/, "");
}

/** Sets the app's server; an address without a scheme is taken as https. */
export function setServerUrl(address: string): void {
  const trimmed = address.trim().replace(/\/$/, "");
  localStorage.setItem(serverKey, /^https?:\/\//.test(trimmed) ? trimmed : `https://${trimmed}`);
}

/** The socket's address: absolute in the app, where the page's own origin isn't the server. */
export function socketUrl(): string {
  return `${serverUrl().replace(/^http/, "ws")}/socket`;
}
