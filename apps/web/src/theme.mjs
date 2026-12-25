// Themes: every color of the app is derived from a background, an accent and a contrast, in CIE LCH
// (perceptually uniform: equal lightness looks equally light across hues). The formulas follow
// Linear's theme generator, measured from its CSS.

/**
 * Backgrounds lighter than this get the light rules (dark text, surfaces stepping darker). Black
 * and white are equally readable on a lightness of 50.
 */
export const LIGHT_ABOVE = 50;
export const DEFAULT_CONTRAST = 30;

export const THEME_PRESETS = [
  { id: "light", name: "Light", background: "#ffffff", accent: "#2563eb", contrast: 30 },
  { id: "dark", name: "Dark", background: "#191919", accent: "#6e9bff", contrast: 30 },
  { id: "paper", name: "Paper", background: "#f7f4ec", accent: "#b4532a", contrast: 30 },
  { id: "rose", name: "Rose", background: "#fbf4f6", accent: "#c0396b", contrast: 30 },
  { id: "midnight", name: "Midnight", background: "#141625", accent: "#c7c1f6", contrast: 30 },
  { id: "forest", name: "Forest", background: "#111a15", accent: "#7dcfa0", contrast: 30 },
  { id: "ocean", name: "Ocean", background: "#0e1a22", accent: "#5bc0eb", contrast: 30 },
  { id: "contrast-light", name: "High contrast light", background: "#ffffff", accent: "#1f4fd1", contrast: 100 },
  { id: "contrast-dark", name: "High contrast dark", background: "#0a0a0a", accent: "#8ab4ff", contrast: 100 },
];

const SYSTEM_LIGHT = THEME_PRESETS[0];
const SYSTEM_DARK = THEME_PRESETS[1];

/** Colors for tags, highlights and statuses: a hue each, their lightness follows the theme. */
const PALETTE = {
  gray: { hue: null, text: 4, bg: 3 },
  brown: { hue: 55, text: 25, bg: 10 },
  orange: { hue: 60, text: 55, bg: 18 },
  yellow: { hue: 85, text: 50, bg: 22 },
  green: { hue: 145, text: 38, bg: 14 },
  blue: { hue: 250, text: 38, bg: 13 },
  purple: { hue: 305, text: 40, bg: 14 },
  pink: { hue: 350, text: 45, bg: 14 },
  red: { hue: 30, text: 52, bg: 18 },
};

const D50 = [0.96422, 1, 0.82521];

/** `#rrggbb` to CIE LCH (D50, as CSS `lch()`), or null. */
export function hexToLch(hex) {
  const match = /^#?([0-9a-f]{6})$/i.exec(String(hex).trim());
  if (!match) return null;
  const n = parseInt(match[1], 16);
  const linear = (c) => ((c /= 255) <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4);
  const [r, g, b] = [n >> 16, (n >> 8) & 255, n & 255].map(linear);
  let x = 0.4124564 * r + 0.3575761 * g + 0.1804375 * b;
  let y = 0.2126729 * r + 0.7151522 * g + 0.072175 * b;
  let z = 0.0193339 * r + 0.119192 * g + 0.9503041 * b;
  [x, y, z] = [
    1.0479298 * x + 0.0229468 * y - 0.0501922 * z,
    0.0296278 * x + 0.9904344 * y - 0.0170738 * z,
    -0.009243 * x + 0.0150552 * y + 0.7518742 * z,
  ];
  const f = (t) => (t > 216 / 24389 ? Math.cbrt(t) : (24389 / 27 * t + 16) / 116);
  const fx = f(x / D50[0]), fy = f(y), fz = f(z / D50[2]);
  const a = 500 * (fx - fy), bb = 200 * (fy - fz);
  const chroma = Math.hypot(a, bb);
  // A gray has no hue; keep it at 0 chroma so no tint creeps in.
  return chroma < 0.5
    ? { l: 116 * fy - 16, c: 0, h: 0 }
    : { l: 116 * fy - 16, c: chroma, h: (Math.atan2(bb, a) * 180 / Math.PI + 360) % 360 };
}

// How far the steps move with the contrast; each is 1 at the default, 30.
const backgroundStep = (c) => (c <= 30 ? c / 30 : 1 + (c - 30) / 120);
const borderStep = (c) => (c <= 30 ? c / 30 : 1 + (c - 30) * 7 / 150);
const textDistance = (c) => 1 - (c - 30) / 280;

/**
 * The least contrast of text on its surface (WCAG AA for small text), and a margin: browsers
 * clip strong colors a screen can't show, which changes their lightness a little. */
export const TEXT_CONTRAST = 4.5;
const TARGET = TEXT_CONTRAST + 0.35;

/** The luminance of an LCH lightness: whatever its hue and chroma. */
const luminance = (l) => (l > 8 ? ((l + 16) / 116) ** 3 : (l * 27) / 24389);
const lightnessOf = (y) => (y > 216 / 24389 ? 116 * Math.cbrt(y) - 16 : (y * 24389) / 27);

/** The WCAG contrast of two LCH lightnesses. */
export function contrastOf(a, b) {
  const [dark, light] = [luminance(a), luminance(b)].sort((x, y) => x - y);
  return (light + 0.05) / (dark + 0.05);
}

/**
 * The lightness closest to `wanted` that is readable on all `surfaces`: darker in a light theme,
 * lighter in a dark one. Black or white where even that isn't enough.
 */
function readable(wanted, surfaces, light, target = TARGET) {
  if (light) {
    const limit = (luminance(Math.min(...surfaces)) + 0.05) / target - 0.05;
    return Math.min(wanted, limit > 0 ? lightnessOf(limit) : 0);
  }
  const limit = (luminance(Math.max(...surfaces)) + 0.05) * target - 0.05;
  return Math.max(wanted, limit < 1 ? lightnessOf(limit) : 100);
}

const clamp = (value) => Math.min(100, Math.max(0, value));
const round = (value) => Math.round(value * 1000) / 1000;

function lch(l, c, h, alpha) {
  const color = `lch(${round(clamp(l))}% ${round(Math.max(0, c))} ${round(h)}`;
  return alpha === undefined ? `${color})` : `${color} / ${alpha})`;
}

/**
 * The CSS variables of a theme (`--theme-*`) and whether it is light or dark.
 * `theme`: `{ background, accent, contrast }`, colors as `#rrggbb`.
 */
export function generateTheme(theme) {
  const bg = hexToLch(theme.background) ?? hexToLch(SYSTEM_LIGHT.background);
  const accent = hexToLch(theme.accent) ?? hexToLch(SYSTEM_LIGHT.accent);
  const contrast = Number.isFinite(theme.contrast) ? Math.min(100, Math.max(0, theme.contrast)) : DEFAULT_CONTRAST;
  const s = backgroundStep(contrast), t = borderStep(contrast), m = textDistance(contrast);
  const { l, c, h } = bg;
  const light = l > LIGHT_ABOVE;
  const textChroma = c === 0 ? 0 : c / 2 + 1;
  // Tags step off the page, but never so far that no text is readable on them.
  const tagBg = light ? Math.max(l - 8 * s, 50) : Math.min(l + 9 * s, 49);
  const surfaces = light ? [l, l - 7 * s, tagBg] : [l, l + 4.25 * s, tagBg];
  const text = (wanted) => readable(wanted, surfaces, light);
  const vars = {};
  const set = (name, value) => { vars[`--theme-${name}`] = value; };

  if (light) {
    set("bg-primary", lch(l, c, h));
    set("bg-secondary", lch(l - 5.5 * s, c, h));
    set("bg-tertiary", lch(l - 7 * s, c, h));
    set("bg-quaternary", lch(l - 3.5 * s, c, h));
    set("bg-sidebar", lch(l - 3.5 * s, c, h));
    // Not Linear's: the workspace rail, a step beyond the sidebar.
    set("bg-rail", lch(l - 8 * s, c, h));
    set("border-primary", lch(l - 2.7 * t, c - 2.7 * t, h));
    set("border-secondary", lch(l - 9.45 * t, c - 2.7 * t, h));
    set("border-tertiary", lch(l - 13.5 * t, c - 2.7 * t, h));
    set("text-primary", lch(text(l * 0.1 * m), 0, h));
    set("text-secondary", lch(text(l * 0.2 * m), textChroma, h));
    set("text-tertiary", lch(text(l * 0.4 * m), textChroma, h));
    set("text-quaternary", lch(l * 0.66 * m, textChroma, h));
  } else {
    // Linear adds chroma to the steps; a gray background stays gray.
    const tint = (extra) => (c === 0 ? 0 : c + extra);
    set("bg-primary", lch(l, c, h));
    set("bg-secondary", lch(l + 2 * s, tint(0.5 * s), h));
    set("bg-tertiary", lch(l + 3 * s, tint(s), h));
    set("bg-quaternary", lch(l + 4.25 * s, tint(0.5 * s), h));
    set("bg-sidebar", lch(l - 3.25 * s, c, h));
    set("bg-rail", lch(l - 5.5 * s, c, h));
    set("border-primary", lch(l + 4.8 * t, tint(1.2 * t), h));
    set("border-secondary", lch(l + 9.6 * t, tint(1.2 * t), h));
    set("border-tertiary", lch(l + 12 * t, tint(1.2 * t), h));
    set("text-primary", lch(100, 0, h));
    set("text-secondary", lch(text(100 - (100 - l) * 0.1 * m), textChroma, h));
    set("text-tertiary", lch(text(100 - (100 - l) * 0.4 * m), textChroma, h));
    set("text-quaternary", lch(100 - (100 - l) * 0.66 * m, textChroma, h));
  }

  // Translucent states, so they work on any surface.
  const ink = light ? 0 : 100;
  set("hover", lch(ink, 0, h, light ? 0.05 : 0.07));
  set("active", lch(ink, 0, h, light ? 0.09 : 0.12));
  set("shadow", light ? "rgb(15 15 15 / 0.12)" : "rgb(0 0 0 / 0.5)");
  set("backdrop", light ? "rgb(15 15 15 / 0.28)" : "rgb(0 0 0 / 0.55)");

  set("accent", lch(accent.l, accent.c, accent.h));
  set("accent-hover", lch(accent.l + (light ? -6 : 6), accent.c, accent.h));
  // Text on the accent: a dark tint of it or white, black where neither is readable.
  if (contrastOf(12, accent.l) >= TEXT_CONTRAST) set("accent-text", lch(12, Math.min(accent.c, 12), accent.h));
  else set("accent-text", lch(contrastOf(100, accent.l) >= TEXT_CONTRAST ? 100 : 0, 0, accent.h));
  // The accent as text: the accent itself unless it's too close to the page.
  const inkL = readable(accent.l, [l, light ? l - 5.5 * s : l + 2 * s], light, TEXT_CONTRAST + 0.05);
  set("accent-ink", lch(inkL, accent.c, accent.h));
  set("accent-surface", lch(accent.l, accent.c, accent.h, light ? 0.12 : 0.2));
  set("accent-border", lch(accent.l, accent.c, accent.h, 0.45));
  set("focus-ring", lch(accent.l, accent.c, accent.h, 0.35));
  set("selection", lch(accent.l, accent.c, accent.h, light ? 0.22 : 0.35));

  // Custom colors take these too (`[data-pick]` in `styles/tokens.css`).
  const tagText = readable(light ? 48 : 74, surfaces, light);
  set("tag-text-l", String(round(tagText)));
  set("tag-bg-l", String(round(tagBg)));
  // Close to black or white there's little room for chroma.
  set("tag-text-c", String(round(Math.min(42, light ? tagText : (100 - tagText) * 1.6))));
  for (const [name, color] of Object.entries(PALETTE)) {
    // Gray takes the background's hue and a little of its chroma.
    const gray = color.hue === null;
    const hue = gray ? h : color.hue;
    const textChromaOf = gray ? (c === 0 ? 0 : Math.min(color.text, c + 2)) : color.text;
    const bgChroma = gray ? (c === 0 ? 0 : Math.min(color.bg, c + 1)) : color.bg;
    set(`${name}-text`, lch(tagText, textChromaOf, hue));
    set(`${name}-bg`, lch(tagBg, bgChroma, hue));
    set(`${name}-border`, lch(tagText, textChromaOf, hue, 0.35));
  }

  return { mode: light ? "light" : "dark", vars };
}

/**
 * The theme to show: the user's override, else the workspace's, else the device's light or dark one.
 * Stored themes are `{ kind: "system" }` or `{ kind: "custom", background, accent, contrast }`.
 */
export function resolveTheme(workspaceTheme, userTheme, prefersDark) {
  const chosen = userTheme ?? workspaceTheme;
  if (chosen?.kind === "custom") {
    return { background: chosen.background, accent: chosen.accent, contrast: chosen.contrast ?? DEFAULT_CONTRAST };
  }
  const system = prefersDark ? SYSTEM_DARK : SYSTEM_LIGHT;
  return { background: system.background, accent: system.accent, contrast: system.contrast };
}

/** The preset a custom theme matches, if any. */
export function presetFor(theme) {
  if (theme?.kind !== "custom") return null;
  return THEME_PRESETS.find((preset) =>
    preset.background === theme.background.toLowerCase()
    && preset.accent === theme.accent.toLowerCase()
    && preset.contrast === theme.contrast) ?? null;
}
