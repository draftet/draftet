import React from "react";
import type { ThemeSettings } from "./services";
import { generateTheme, resolveTheme } from "./theme.mjs";

// Applies the theme: its colors as CSS variables on <html>. The last one is kept in localStorage,
// so `index.html` paints it before the app loads and an offline start shows it too.

const CACHE_KEY = "draftet-theme";
const EMPTY: ThemeSettings = { workspace: null, user: null };

type Cached = { settings: ThemeSettings; mode: "light" | "dark"; vars: Record<string, string> };

const prefersDark = window.matchMedia("(prefers-color-scheme: dark)");
let settings: ThemeSettings = readCache()?.settings ?? EMPTY;
let active: { mode: "light" | "dark"; vars: Record<string, string> } = generateTheme(
  resolveTheme(settings.workspace, settings.user, prefersDark.matches),
);
let version = 0;
const listeners = new Set<() => void>();

function notify() {
  version += 1;
  for (const listener of listeners) listener();
}

function readCache(): Cached | null {
  try {
    return JSON.parse(localStorage.getItem(CACHE_KEY) ?? "null") as Cached | null;
  } catch {
    return null;
  }
}

function apply() {
  active = generateTheme(resolveTheme(settings.workspace, settings.user, prefersDark.matches));
  const { mode, vars } = active;
  const root = document.documentElement;
  for (const [name, value] of Object.entries(vars)) root.style.setProperty(name, value);
  root.style.colorScheme = mode;
  root.dataset.theme = mode;
  // The browser's and the phone's bars around the app.
  let meta = document.querySelector<HTMLMetaElement>('meta[name="theme-color"]');
  if (!meta) {
    meta = document.createElement("meta");
    meta.name = "theme-color";
    document.head.append(meta);
  }
  meta.content = vars["--theme-bg-sidebar"];
  try {
    localStorage.setItem(CACHE_KEY, JSON.stringify({ settings, mode, vars } satisfies Cached));
  } catch {
    // Storage full or blocked: the theme still applies, it only isn't painted before the app loads.
  }
}

/** Shows the workspace's theme and the user's override, as `/api/theme` returns them. */
export function applyThemeSettings(next: ThemeSettings) {
  settings = next;
  apply();
  notify();
}

export function useThemeSettings(): ThemeSettings {
  return React.useSyncExternalStore(
    (listener) => {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    () => settings,
  );
}

/** The currently applied theme mode and concrete `--theme-*` CSS values (no `var()` indirection). */
export function getActiveTheme(): { mode: "light" | "dark"; vars: Record<string, string> } {
  return active;
}

/** Increments whenever the active theme changes (settings update or system dark/light change). */
export function useThemeVersion(): number {
  return React.useSyncExternalStore(
    (listener) => {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    () => version,
  );
}

prefersDark.addEventListener("change", () => {
  apply();
  notify();
});
apply();
