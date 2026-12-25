export type ThemeColors = { background: string; accent: string; contrast: number };
export type StoredTheme = { kind: "system" } | ({ kind: "custom" } & ThemeColors);
export type ThemePreset = ThemeColors & { id: string; name: string };

export const LIGHT_ABOVE: number;
export const DEFAULT_CONTRAST: number;
export const TEXT_CONTRAST: number;
export const THEME_PRESETS: ThemePreset[];
export function hexToLch(hex: string): { l: number; c: number; h: number } | null;
export function contrastOf(a: number, b: number): number;
export function generateTheme(theme: ThemeColors): { mode: "light" | "dark"; vars: Record<string, string> };
export function resolveTheme(workspaceTheme: StoredTheme | null, userTheme: StoredTheme | null, prefersDark: boolean): ThemeColors;
export function presetFor(theme: StoredTheme | null): ThemePreset | null;
