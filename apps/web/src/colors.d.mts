export type ColorName = "gray" | "brown" | "orange" | "yellow" | "green" | "blue" | "purple" | "pink" | "red";
export type ParsedColor =
  | { kind: "named"; name: ColorName }
  | { kind: "workspace"; id: string }
  | { kind: "custom"; hex: string };
export type ColorAttributes = { "data-color"?: string; "data-pick"?: string; style?: import("react").CSSProperties };

export const COLOR_NAMES: ColorName[];
export function parseColor(value: unknown): ParsedColor | null;
export function normalizeHex(text: string): string | null;
export function workspaceColorVariable(id: string): string;
export function colorAttributes(value: string | null | undefined): ColorAttributes;
export function colorDomAttributes(value: string | null | undefined): Record<string, string>;
export function colorOfElement(element: HTMLElement): string | null;
export function nearestColorName(hex: string): ColorName;
