import type { IconifyJSON } from "@iconify/react";
import type { SkinTonesValue } from "emoji-picker-react/primitives";
import React from "react";
import { create } from "zustand";
import { emojiService, fileService, type CustomEmoji } from "./services";

// Emoji are stored as their Unicode characters; names only find them (emoji-picker-react's English
// data, bundled with the app, so it works offline). The data loads on first use.

/** The picker's dataset; hoisted, since a new loader means a new dataset to the picker. */
export const loadEmojiDataset = () => import("emoji-picker-react/data/emojis-en");
const loadEmojiSearch = () => import("emoji-picker-react/data");

/** `1f44d-1f3fd` → 👍🏽 */
export function unifiedToNative(unified: string): string {
  return String.fromCodePoint(...unified.split("-").map((code) => parseInt(code, 16)));
}

// The skin tone and the frequently used emoji are kept on the device.

const SKIN_TONE_KEY = "draftet-skin-tone";
const FREQUENT_KEY = "draftet-frequent-emoji";

export function preferredSkinTone(): SkinTonesValue {
  const stored = localStorage.getItem(SKIN_TONE_KEY);
  return stored && ["neutral", "1f3fb", "1f3fc", "1f3fd", "1f3fe", "1f3ff"].includes(stored) ? (stored as SkinTonesValue) : "neutral";
}

export function setPreferredSkinTone(tone: SkinTonesValue): void {
  try { localStorage.setItem(SKIN_TONE_KEY, tone); } catch { /* not kept */ }
}

function frequentCounts(): Record<string, number> {
  try {
    const stored = JSON.parse(localStorage.getItem(FREQUENT_KEY) ?? "{}") as unknown;
    return stored && typeof stored === "object" ? (stored as Record<string, number>) : {};
  } catch {
    return {};
  }
}

/** Counts a picked emoji (its unified code, without skin tone) or custom emoji (its id). */
export function rememberEmoji(id: string): void {
  const counts = frequentCounts();
  counts[id] = (counts[id] ?? 0) + 1;
  // Keep the list short: the 60 most used.
  const kept = Object.fromEntries(Object.entries(counts).sort((left, right) => right[1] - left[1]).slice(0, 60));
  try { localStorage.setItem(FREQUENT_KEY, JSON.stringify(kept)); } catch { /* not kept */ }
}

/** The most used emoji and custom emoji ids, most used first. */
export function frequentEmoji(limit = 24): string[] {
  return Object.entries(frequentCounts()).sort((left, right) => right[1] - left[1]).slice(0, limit).map(([id]) => id);
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
let quick: { tone: SkinTonesValue; reactions: Promise<QuickReaction[]> } | null = null;

export type QuickReaction = { emoji: string } | { customEmojiId: string };

/**
 * The most used emoji, `count` of them, to react with in one click: a native one in the preferred
 * skin tone where it has one. Worked out once per skin tone; picking more doesn't reorder them
 * under the pointer.
 */
export function quickReactions(count = 3): Promise<QuickReaction[]> {
  const tone = preferredSkinTone();
  if (quick?.tone === tone) return quick.reactions;
  const reactions = (async () => {
    const ids = [...frequentEmoji(count), "1f44d", "2764-fe0f", "1f602"];
    const dataset = tone === "neutral" ? null : (await loadEmojiDataset()).default;
    const toned = new Map<string, string>();
    for (const emoji of Object.values(dataset?.emojis ?? {}).flat()) {
      const variation = emoji.v?.find((candidate) => candidate.endsWith(tone));
      if (variation) toned.set(emoji.u, variation);
    }
    const picked = ids.map((id): QuickReaction => (UUID.test(id) ? { customEmojiId: id } : { emoji: unifiedToNative(toned.get(id) ?? id) }));
    const seen = new Set<string>();
    return picked.filter((reaction) => {
      const key = "emoji" in reaction ? reaction.emoji : reaction.customEmojiId;
      if (seen.has(key)) return false;
      seen.add(key);
      return true;
    }).slice(0, count);
  })();
  quick = { tone, reactions };
  return reactions;
}

// Custom emoji

type CustomEmojiState = {
  workspaceId: string | null;
  emojis: CustomEmoji[];
  canAdd: boolean;
  /** Images loaded so far, as object URLs by file id. */
  urls: Record<string, string>;
};

export const useCustomEmojis = create<CustomEmojiState>(() => ({ workspaceId: null, emojis: [], canAdd: false, urls: {} }));

const CACHE_KEY = "draftet-custom-emoji";

/**
 * Loads the workspace's custom emoji and their images; the list is kept on the device, so names
 * still resolve offline.
 */
export async function loadCustomEmojis(workspaceId: string): Promise<void> {
  const state = useCustomEmojis.getState();
  if (state.workspaceId !== workspaceId) {
    for (const url of Object.values(state.urls)) URL.revokeObjectURL(url);
    useCustomEmojis.setState({ workspaceId, emojis: cachedList(workspaceId), canAdd: false, urls: {} });
  }

  const list = await emojiService.list();
  if (useCustomEmojis.getState().workspaceId !== workspaceId) return;
  useCustomEmojis.setState({ emojis: list.emojis, canAdd: list.canAdd });
  try {
    localStorage.setItem(`${CACHE_KEY}:${workspaceId}`, JSON.stringify(list.emojis));
  } catch {
    // Storage full or unavailable: the list loads again next time.
  }

  await Promise.all(list.emojis.map((emoji) => loadImage(workspaceId, emoji.fileAssetId)));
}

async function loadImage(workspaceId: string, fileAssetId: string): Promise<void> {
  if (useCustomEmojis.getState().urls[fileAssetId]) return;
  try {
    const blob = await fileService.loadImage(fileAssetId);
    const state = useCustomEmojis.getState();
    if (state.workspaceId !== workspaceId || state.urls[fileAssetId]) return;
    useCustomEmojis.setState({ urls: { ...state.urls, [fileAssetId]: URL.createObjectURL(blob) } });
  } catch {
    // Offline or deleted: the emoji shows as its `:name:`.
  }
}

function cachedList(workspaceId: string): CustomEmoji[] {
  try {
    const stored = JSON.parse(localStorage.getItem(`${CACHE_KEY}:${workspaceId}`) ?? "[]") as unknown;
    return Array.isArray(stored) ? (stored as CustomEmoji[]) : [];
  } catch {
    return [];
  }
}

/** The custom emoji whose images have loaded, as the picker takes them. */
export function pickerCustomEmoji(state: CustomEmojiState) {
  return state.emojis.flatMap((emoji) => {
    const url = state.urls[emoji.fileAssetId];
    return url ? [{ id: emoji.id, names: [emoji.name], imgUrl: url }] : [];
  });
}

/** A custom emoji by id, with its image once loaded. */
export function useCustomEmoji(id: string | null): { emoji: CustomEmoji; url: string | null } | null {
  const emoji = useCustomEmojis((state) => (id ? state.emojis.find((candidate) => candidate.id === id) : undefined));
  const url = useCustomEmojis((state) => (emoji ? state.urls[emoji.fileAssetId] ?? null : null));
  return emoji ? { emoji, url } : null;
}

export function customEmojiByName(name: string): CustomEmoji | undefined {
  return useCustomEmojis.getState().emojis.find((emoji) => emoji.name === name);
}

// The emoji font (Noto, `styles/emoji-font.css`)

function emojiFontStack(): string {
  return getComputedStyle(document.documentElement).getPropertyValue("--font-emoji").trim() || "sans-serif";
}

let wholeFont: Promise<void> | null = null;

/** Loads every slice of the emoji font, e.g. before the picker shows them all. */
export function loadEmojiFont(): Promise<void> {
  wholeFont ??= (async () => {
    const family = getComputedStyle(document.documentElement).getPropertyValue("--font-emoji-noto").trim().replace(/["']/g, "");
    const faces = Array.from(document.fonts).filter((face) => face.family.replace(/["']/g, "") === family);
    await Promise.all(faces.map((face) => face.load().catch(() => undefined)));
  })();
  return wholeFont;
}

/** One emoji per Unicode emoji version, newest first, to find the newest the font draws. */
const VERSION_TESTS: Array<[number, string]> = [
  [16, "🫩"], [15.1, "🐦‍🔥"], [15, "🫨"], [14, "🫠"], [13.1, "😶‍🌫️"], [13, "🥲"], [12.1, "🧑‍🦰"],
  [12, "🥱"], [11, "🥰"], [5, "🤩"], [4, "👱‍♀️"], [3, "🤣"], [2, "👋🏻"],
];
let supportedVersion: Promise<number> | null = null;

/**
 * The newest emoji version drawn, measured once with the emoji font loaded: a drawn emoji has color,
 * a missing one is a monochrome box, and a missing sequence falls apart into several, wider glyphs.
 * Noto draws them all; this matters only if it can't load.
 */
export function supportedEmojiVersion(): Promise<number> {
  supportedVersion ??= (async () => {
    const font = `24px ${emojiFontStack()}`;
    await document.fonts.load(font, VERSION_TESTS.map(([, emoji]) => emoji).join("")).catch(() => undefined);
    const canvas = document.createElement("canvas");
    canvas.width = canvas.height = 32;
    const context = canvas.getContext("2d", { willReadFrequently: true });
    if (!context) return Infinity;
    context.font = font;
    context.textBaseline = "top";
    const single = context.measureText("😃").width;
    const drawn = (emoji: string) => {
      if (context.measureText(emoji).width > single * 1.5) return false;
      context.clearRect(0, 0, 32, 32);
      context.fillStyle = "#000";
      context.fillText(emoji, 0, 0);
      const pixels = context.getImageData(0, 0, 32, 32).data;
      for (let i = 0; i < pixels.length; i += 4) {
        if (pixels[i + 3] > 0 && (pixels[i] !== pixels[i + 1] || pixels[i + 1] !== pixels[i + 2])) return true;
      }
      return false;
    };
    return VERSION_TESTS.find(([, emoji]) => drawn(emoji))?.[0] ?? 1;
  })();
  return supportedVersion;
}

// Search, for `:` autocomplete

export type EmojiSuggestion =
  | { kind: "emoji"; unicode: string; unified: string; name: string }
  | { kind: "custom"; id: string; name: string; url: string };

/**
 * Emoji whose names match `query`: custom ones first, then the most used, then those whose name
 * starts with it; native ones in the preferred skin tone, and only those the device draws.
 */
export async function searchEmoji(query: string, limit = 12): Promise<EmojiSuggestion[]> {
  const text = query.trim().toLowerCase().replace(/_/g, " ");
  if (!text) return [];
  const custom = useCustomEmojis.getState();
  const customs: EmojiSuggestion[] = custom.emojis
    .filter((emoji) => emoji.name.replace(/_/g, " ").includes(text) && custom.urls[emoji.fileAssetId])
    .map((emoji) => ({ kind: "custom", id: emoji.id, name: emoji.name, url: custom.urls[emoji.fileAssetId] }));

  const { searchEmojis } = await loadEmojiSearch();
  const counts = frequentCounts();
  const version = await supportedEmojiVersion();
  const tone = preferredSkinTone();
  // How well it matches: the name starts with the text, a word of the name does, a keyword does,
  // or it's anywhere. Use only orders emoji that match equally well.
  const match = (emoji: { name: string; names: readonly string[] }) =>
    emoji.name.startsWith(text) ? 3
      : emoji.name.split(" ").some((word) => word.startsWith(text)) ? 2
      : emoji.names.some((name) => name.startsWith(text)) ? 1
      : 0;
  const natives: EmojiSuggestion[] = searchEmojis(text)
    .filter((emoji) => parseFloat(emoji.addedIn) <= version)
    .map((emoji) => ({ emoji, match: match(emoji), used: counts[emoji.unified] ?? 0 }))
    .sort((left, right) => right.match - left.match || right.used - left.used)
    .map(({ emoji }) => {
      const toned = tone !== "neutral" ? emoji.variations.find((variation) => variation.endsWith(tone)) : undefined;
      return { kind: "emoji", unicode: toned ? unifiedToNative(toned) : emoji.emoji, unified: emoji.unified, name: emoji.name };
    });
  return [...customs, ...natives].slice(0, limit);
}

// The picker's icons: Majesticons' filled ones, loaded on first use.

let iconSet: IconifyJSON | null = null;
let iconSetLoading: Promise<void> | null = null;
const iconSetListeners = new Set<() => void>();

function subscribeIconSet(listener: () => void) {
  iconSetListeners.add(listener);
  if (!iconSet && !iconSetLoading) {
    iconSetLoading = import("@iconify-json/majesticons/icons.json").then((module) => {
      iconSet = (module as { default: IconifyJSON }).default;
      for (const notify of iconSetListeners) notify();
    });
  }
  return () => iconSetListeners.delete(listener);
}

/** The icon set, or null until it has loaded. */
export function useIconSet(): IconifyJSON | null {
  return React.useSyncExternalStore(subscribeIconSet, () => iconSet);
}

/** The names of the icons the picker offers: the filled ones. */
export function pickerIconNames(set: IconifyJSON): string[] {
  return Object.keys(set.icons).filter((name) => !name.endsWith("-line")).sort();
}

/** One icon's data for `<Icon>`, or null if the set has no such icon. */
export function iconData(set: IconifyJSON, name: string): { body: string; width: number; height: number } | null {
  const icon = set.icons[name];
  return icon ? { body: icon.body, width: icon.width ?? set.width ?? 24, height: icon.height ?? set.height ?? 24 } : null;
}
