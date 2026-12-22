import { Context, Effect, Layer } from "effect";
import { Api } from "./Api";
import type { ClientError } from "./errors";
import { ThemeSettings, type StoredTheme } from "./schema";

/** The workspace's theme and the user's override (`Backend.Workspaces.Theme`). */
export class Themes extends Context.Service<Themes, {
  get(): Effect.Effect<ThemeSettings, ClientError>;
  /** `null` follows the workspace's theme. */
  setUserTheme(theme: StoredTheme | null): Effect.Effect<ThemeSettings, ClientError>;
  /** `null` follows the device's light or dark setting. */
  setWorkspaceTheme(workspaceId: string, theme: StoredTheme | null): Effect.Effect<ThemeSettings, ClientError>;
}>()("web/client/Themes") {
  static readonly layer = Layer.effect(
    Themes,
    Effect.gen(function* () {
      const api = yield* Api;
      return Themes.of({
        get: () => api.json("GET", "/api/theme", ThemeSettings, { failure: "Failed to load the theme" }),
        setUserTheme: (theme) =>
          api.json("PUT", "/api/theme", ThemeSettings, { body: { theme }, failure: "Failed to save the theme" }),
        setWorkspaceTheme: (workspaceId, theme) =>
          api.json("PUT", `/api/workspaces/${encodeURIComponent(workspaceId)}/theme`, ThemeSettings, {
            body: { theme },
            failure: "Failed to save the workspace's theme",
          }),
      });
    }),
  );
}
