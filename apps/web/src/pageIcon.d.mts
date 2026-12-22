export type IconColor = "gray" | "brown" | "orange" | "yellow" | "green" | "blue" | "purple" | "pink" | "red";
export type PageIconValue =
  | { kind: "emoji"; emoji: string }
  | { kind: "icon"; name: string; color: IconColor | null }
  | { kind: "file"; fileAssetId: string }
  | { kind: "custom"; id: string };

export const ICON_COLORS: IconColor[];
export function graphemes(text: string): string[];
export function firstGrapheme(text: string): string;
export function truncateGraphemes(text: string, max: number): string;
export function isEmoji(text: unknown): boolean;
export function parseIcon(value: unknown): PageIconValue | null;
export function formatIcon(icon: PageIconValue): string;
export function rememberIcon(recent: string[], value: string, max?: number): string[];
