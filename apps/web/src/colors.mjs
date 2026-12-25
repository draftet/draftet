// The colors of tags, statuses, text, highlights, callouts and icons, stored as one string:
//   a built-in color's name ("blue"),
//   a color of the workspace's palette as `ws:<id>` (`workspaceColors.ts`),
//   any other color as `#rrggbb`.
// The backend checks the same format (`Backend.Colors`). The theme sets how light they show, so
// each stays readable: of a custom color only the hue and some of the chroma are kept
// (`[data-pick]` in `styles/tokens.css`).

import { hexToLch } from "./theme.mjs";

export const COLOR_NAMES = ["gray", "brown", "orange", "yellow", "green", "blue", "purple", "pink", "red"];

const CUSTOM = /^#[0-9a-f]{6}$/;
const WORKSPACE = /^ws:([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})$/;

/** The stored color as `{ kind, ... }`, or null when it isn't one. */
export function parseColor(value) {
  if (typeof value !== "string") return null;
  if (COLOR_NAMES.includes(value)) return { kind: "named", name: value };
  if (CUSTOM.test(value)) return { kind: "custom", hex: value };
  const id = WORKSPACE.exec(value)?.[1];
  return id ? { kind: "workspace", id } : null;
}

/** What's typed as a color (`E11D48`, `#e11d48`, `#e14`) as `#rrggbb`, or null. */
export function normalizeHex(text) {
  const digits = /^#?([0-9a-f]{6}|[0-9a-f]{3})$/i.exec(text.trim())?.[1].toLowerCase();
  if (!digits) return null;
  return `#${digits.length === 3 ? digits.replace(/./g, "$&$&") : digits}`;
}

/** The variable on <html> that holds a workspace color's value. */
export const workspaceColorVariable = (id) => `--ws-${id}`;

/** What a color is picked from, for CSS: gray for a workspace color that isn't known here. */
function pickOf(color) {
  return color.kind === "custom" ? color.hex : `var(${workspaceColorVariable(color.id)}, #808080)`;
}

/**
 * The attributes that show an element in a stored color: the styles go by `data-color`, a name or
 * "custom". None for no color; something unreadable is gray.
 */
export function colorAttributes(value) {
  if (value === null || value === undefined || value === "") return {};
  const color = parseColor(value);
  if (!color) return { "data-color": "gray" };
  if (color.kind === "named") return { "data-color": color.name };
  return { "data-color": "custom", "data-pick": value, style: { "--pick": pickOf(color) } };
}

/** `colorAttributes` for the DOM, with the style as text. */
export function colorDomAttributes(value) {
  const { style, ...attributes } = colorAttributes(value);
  return style ? { ...attributes, style: `--pick: ${style["--pick"]}` } : attributes;
}

/** The stored color of an element with `colorDomAttributes`, or null. */
export function colorOfElement(element) {
  const value = element.dataset.pick ?? element.dataset.color;
  return parseColor(value) ? value : null;
}

/** LCH hues of strong colors; duller blues, as the theme has them, are less purple. */
const HUES = { brown: 55, orange: 62, yellow: 85, green: 145, blue: 272, purple: 312, pink: 350, red: 30 };

/** The built-in color closest to `hex`, for places that only know those. */
export function nearestColorName(hex) {
  const lch = hexToLch(hex);
  if (!lch || lch.c < 10) return "gray";
  const distance = (hue) => Math.abs(((lch.h - hue + 540) % 360) - 180);
  const [name] = Object.entries(HUES)
    // Brown is a dull, dark orange.
    .filter(([candidate]) => candidate !== "brown" || (lch.c < 45 && lch.l < 60))
    .reduce((best, entry) => (distance(entry[1]) < distance(best[1]) ? entry : best));
  return name;
}
