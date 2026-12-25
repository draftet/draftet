import { create } from "zustand";
import { nearestColorName, parseColor, workspaceColorVariable } from "./colors.mjs";
import { colorService, type WorkspaceColor } from "./services";

// The workspace's own colors (`Backend.Workspaces.Palette`). Their values are CSS variables on
// <html>, which what's shown in them refers to (`colors.mjs`): a changed one shows at once.

type WorkspaceColorsState = { workspaceId: string | null; colors: WorkspaceColor[] };

export const useWorkspaceColors = create<WorkspaceColorsState>(() => ({ workspaceId: null, colors: [] }));

const CACHE_KEY = "draftet-workspace-colors";

/** Loads the workspace's colors; they're kept on the device, so they show offline too. */
export async function loadWorkspaceColors(workspaceId: string): Promise<void> {
  if (useWorkspaceColors.getState().workspaceId !== workspaceId) show(workspaceId, cachedColors(workspaceId));
  const { colors } = await colorService.list();
  if (useWorkspaceColors.getState().workspaceId === workspaceId) putWorkspaceColors(workspaceId, colors);
}

/** Shows the palette as the server returned or announced it. */
export function putWorkspaceColors(workspaceId: string, colors: WorkspaceColor[]) {
  show(workspaceId, colors);
  try {
    localStorage.setItem(`${CACHE_KEY}:${workspaceId}`, JSON.stringify(colors));
  } catch {
    // Storage full or unavailable: the colors load again next time.
  }
}

/** The value behind a stored color as `#rrggbb`; null for a built-in or unknown one. */
export function colorHex(value: string, colors: WorkspaceColor[]): string | null {
  const color = parseColor(value);
  if (color?.kind === "custom") return color.hex;
  if (color?.kind === "workspace") return colors.find((known) => known.id === color.id)?.color ?? null;
  return null;
}

/** The built-in color a stored one is or comes closest to, for apps and HTML views. */
export function toneOf(value: string, colors: WorkspaceColor[]): string {
  const color = parseColor(value);
  if (color?.kind === "named") return color.name;
  const hex = colorHex(value, colors);
  return hex ? nearestColorName(hex) : "gray";
}

function show(workspaceId: string, colors: WorkspaceColor[]) {
  const { style } = document.documentElement;
  for (const old of useWorkspaceColors.getState().colors) style.removeProperty(workspaceColorVariable(old.id));
  for (const color of colors) style.setProperty(workspaceColorVariable(color.id), color.color);
  useWorkspaceColors.setState({ workspaceId, colors });
}

function cachedColors(workspaceId: string): WorkspaceColor[] {
  try {
    const stored = JSON.parse(localStorage.getItem(`${CACHE_KEY}:${workspaceId}`) ?? "[]") as unknown;
    return Array.isArray(stored) ? (stored as WorkspaceColor[]) : [];
  } catch {
    return [];
  }
}
