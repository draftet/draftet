// Page and callout icons, stored as one string in the block's `icon` property:
//   an emoji as itself ("🚀"),
//   an icon of the picker's set as `icon:<name>` or `icon:<name>:<color>` ("icon:rocket:blue"),
//   with the color as in `colors.mjs`,
//   an uploaded image as `file:<fileAssetId>`,
//   a workspace's custom emoji as `emoji:<customEmojiId>`.
// "info" is a callout's default: the light bulb.

import { parseColor } from "./colors.mjs";

const segmenter = new Intl.Segmenter(undefined, { granularity: "grapheme" });

/** The text's user-perceived characters: a flag or a family emoji is one. */
export function graphemes(text) {
  return Array.from(segmenter.segment(text), (part) => part.segment);
}

/** The first user-perceived character, e.g. for initials. */
export function firstGrapheme(text) {
  const first = segmenter.segment(text)[Symbol.iterator]().next();
  return first.done ? "" : first.value.segment;
}

/** At most `max` characters of `text`, without splitting an emoji. */
export function truncateGraphemes(text, max) {
  const parts = graphemes(text);
  return parts.length <= max ? text : parts.slice(0, max).join("");
}

const PICTOGRAPHIC = /\p{Extended_Pictographic}|\p{Regional_Indicator}|⃣/u;

/** Whether `text` is exactly one emoji. */
export function isEmoji(text) {
  return typeof text === "string" && graphemes(text).length === 1 && PICTOGRAPHIC.test(text);
}

/** The stored icon as `{ kind, ... }`, or null when there's none or it isn't readable. */
export function parseIcon(value) {
  if (typeof value !== "string" || value === "") return null;
  if (value === "info") return { kind: "icon", name: "light-bulb", color: null };
  if (value.startsWith("icon:")) {
    // A workspace color has a colon itself.
    const [, name, color] = /^icon:([^:]*)(?::(.*))?$/.exec(value) ?? [];
    if (!name) return null;
    return { kind: "icon", name, color: parseColor(color) ? color : null };
  }
  if (value.startsWith("file:")) return value.length > 5 ? { kind: "file", fileAssetId: value.slice(5) } : null;
  if (value.startsWith("emoji:")) return value.length > 6 ? { kind: "custom", id: value.slice(6) } : null;
  return isEmoji(value) ? { kind: "emoji", emoji: value } : null;
}

/** The icon as it's stored. */
export function formatIcon(icon) {
  switch (icon.kind) {
    case "emoji":
      return icon.emoji;
    case "icon":
      return icon.color ? `icon:${icon.name}:${icon.color}` : `icon:${icon.name}`;
    case "file":
      return `file:${icon.fileAssetId}`;
    case "custom":
      return `emoji:${icon.id}`;
  }
}

/** The last `max` icons picked, newest first, with `value` added. */
export function rememberIcon(recent, value, max = 16) {
  return [value, ...recent.filter((other) => other !== value)].slice(0, max);
}
